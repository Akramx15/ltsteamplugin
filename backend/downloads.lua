local m_utils = require("utils")
local fs = require("fs")
local http_client = require("http_client")
local config = require("config")
local logger = require("plugin_logger")
local paths = require("paths")
local steam_utils = require("steam_utils")
local utils = require("plugin_utils")
local api_manifest = require("api_manifest")
local settings_manager = require("settings.manager")
local cjson = require("json")

local downloads = {}
local DOWNLOAD_STATE = {}
local SESSION_DELETED_APPS = {}
local SESSION_REPAIRED_APPS = {}

function downloads.mark_session_deleted(appid)
    appid = tonumber(appid)
    if not appid then return false end
    SESSION_DELETED_APPS[appid] = true
    return true
end

function downloads.needs_restart_for_app(appid)
    appid = tonumber(appid)
    if not appid then return false end
    return SESSION_DELETED_APPS[appid] == true or SESSION_REPAIRED_APPS[appid] == true
end

-- The background cmd only ever writes a status word, so a window the user closed (or a reboot)
-- leaves {"status":"downloading"} behind forever: the UI keeps polling a dead job and the
-- in-flight guard then swallows every new click. Anything older than this is a dead attempt.
local STALE_DOWNLOAD_SECONDS = 180
local STALE_LATEST_SECONDS = 120

local function _set_download_state(appid, update)
    if type(appid) == "string" then appid = tonumber(appid) end
    if not DOWNLOAD_STATE[appid] then DOWNLOAD_STATE[appid] = {} end
    for k, v in pairs(update) do
        DOWNLOAD_STATE[appid][k] = v
    end
end

local function _state_file_age(state_file)
    local ts = fs.last_write_time(state_file)
    if type(ts) ~= "number" then return math.huge end
    return os.time() - ts
end

local function _get_download_state(appid)
    if type(appid) == "string" then appid = tonumber(appid) end
    local state = DOWNLOAD_STATE[appid] or {}
    local copy = {}
    for k, v in pairs(state) do copy[k] = v end
    return copy
end

function downloads.get_add_status(appid)
    if type(appid) == "string" then appid = tonumber(appid) end
    if not appid then return { success = false, error = "Invalid appid" } end

    local dest_root = utils.ensure_temp_download_dir()
    local prefix = tostring(appid)
    local state_file = fs.join(dest_root, prefix .. "_state.json")
    local dest_path = fs.join(dest_root, prefix .. ".zip")
    local extract_dir = fs.join(dest_root, "extracted_" .. prefix)
    local job_file = fs.join(dest_root, prefix .. "_job.txt")
    local err_log = fs.join(dest_root, prefix .. "_err.log")
    local latest_state_file = fs.join(dest_root, prefix .. "_latest_state.json")

    local function cleanup_artifacts(keep_latest)
        pcall(fs.remove, state_file)
        pcall(fs.remove, job_file)
        pcall(fs.remove, err_log)
        pcall(fs.remove, dest_path)
        pcall(fs.remove_all, extract_dir)
        pcall(fs.remove, fs.join(dest_root, prefix .. "_dl.ps1"))
        pcall(fs.remove, fs.join(dest_root, prefix .. "_dl.sh"))
        if not keep_latest then
            pcall(fs.remove, latest_state_file)
            pcall(fs.remove, latest_state_file .. ".tmp")
        end
    end

    if fs.exists(state_file) then
        local content = utils.strip_bom(m_utils.read_file(state_file) or "")
        if content ~= "" then
            if utils.looks_like_json(content) then
                local success, data = pcall(cjson.decode, content)
                if success and type(data) == "table" and data.status then
                    if (data.status == "downloading" or data.status == "extracting")
                        and _state_file_age(state_file) > STALE_DOWNLOAD_SECONDS then
                        cleanup_artifacts()
                        _set_download_state(appid, { status = "failed", success = false,
                            errorCode = "timeout",
                            error = "timeout: انتهت مهلة التنزيل - اغلقت النافذة او تعطلت، جرّب مرة ثانية" })
                    else
                        _set_download_state(appid, { status = data.status, error = data.error })
                    end

                    if data.status == "extracted" then
                        -- Background script finished! Complete the installation synchronously.
                        local apiName = _get_download_state(appid).currentApi or "Unknown"

                        local ok, res = pcall(downloads._finalize_install_lua, appid, extract_dir, dest_path, apiName)
                        if not ok then
                            logger.warn("LuaTools: _finalize_install_lua crashed appid=" .. prefix .. ": " .. tostring(res))
                            _set_download_state(appid, { status = "failed", success = false, error = tostring(res) })
                        end

                        cleanup_artifacts(ok and res == true)
                    elseif data.status == "failed" then
                        local err_detail = utils.read_clean_error_log(err_log)
                        logger.warn(string.format(
                            "LuaTools: Download failed appid=%s stage=%s code=%s detail=%s",
                            prefix, tostring(data.stage or "unknown"), tostring(data.code or "?"), err_detail
                        ))
                        local err_code, err_msg = utils.format_downloader_error(data.stage, data.code, err_detail)
                        if type(data.error) == "string" and data.error ~= "" then
                            err_msg = data.error
                        end
                        cleanup_artifacts()
                        _set_download_state(appid, {
                            status = "failed",
                            success = false,
                            errorCode = err_code,
                            error = err_msg,
                        })
                    end
                end
            elseif _state_file_age(state_file) > 5 then
                cleanup_artifacts()
                _set_download_state(appid, {
                    status = "failed",
                    success = false,
                    error = "تعذّرت قراءة حالة التنزيل، جرّب مرة ثانية",
                })
            end
        elseif _state_file_age(state_file) > STALE_DOWNLOAD_SECONDS then
            cleanup_artifacts()
            _set_download_state(appid, { status = "failed", success = false,
                errorCode = "timeout",
                error = "timeout: انتهت مهلة التنزيل - اغلقت النافذة او تعطلت، جرّب مرة ثانية" })
        end
    end

    if fs.exists(latest_state_file) then
        local lcontent = utils.strip_bom(m_utils.read_file(latest_state_file) or "")
        if lcontent ~= "" and utils.looks_like_json(lcontent) then
            local ok_l, ldata = pcall(cjson.decode, lcontent)
            if ok_l and type(ldata) == "table" and ldata.status then
                if ldata.status == "updating_manifests" then
                    if _state_file_age(latest_state_file) > STALE_LATEST_SECONDS then
                        pcall(fs.remove, latest_state_file)
                        pcall(fs.remove, latest_state_file .. ".tmp")
                        _set_download_state(appid, { status = "done", success = true })
                    else
                        _set_download_state(appid, {
                            status = "updating_manifests",
                            latestProgress = {
                                buildId = tostring(ldata.buildId or ""),
                                done = tonumber(ldata.done) or 0,
                                total = tonumber(ldata.total) or 0,
                            },
                        })
                    end
                elseif ldata.status == "done" then
                    pcall(fs.remove, latest_state_file)
                    pcall(fs.remove, latest_state_file .. ".tmp")
                    _set_download_state(appid, {
                        status = "done",
                        success = true,
                        latestManifest = {
                            buildId = tostring(ldata.buildId or ""),
                            timeUpdated = tonumber(ldata.timeUpdated) or 0,
                            totalDepots = tonumber(ldata.totalDepots) or 0,
                            upgraded = tonumber(ldata.upgraded) or 0,
                            alreadyLatest = tonumber(ldata.alreadyLatest) or 0,
                            fallbackKept = tonumber(ldata.fallbackKept) or 0,
                            skipped = ldata.skipped == true,
                        },
                    })
                end
            end
        elseif _state_file_age(latest_state_file) > 5 then
            pcall(fs.remove, latest_state_file)
            pcall(fs.remove, latest_state_file .. ".tmp")
            _set_download_state(appid, { status = "done", success = true })
        end
    end

    local state_out = _get_download_state(appid)
    if state_out.status == "done" then
        state_out.needsRestart = downloads.needs_restart_for_app(appid)
    end
    return { success = true, state = state_out }
end

local function _clean_lua_text(raw)
    return utils.strip_bom(tostring(raw or "")):gsub("\r\n", "\n"):gsub("\r", "\n")
end

local function _is_shared_redist_depot(depot)
    local n = tonumber(depot)
    return n ~= nil and n >= 228980 and n <= 228990
end

local function _match_add_appid_with_key(line)
    if type(line) ~= "string" then return nil end
    local lower = line:lower()
    local depot, key = lower:match('^%s*addappid%s*%(%s*(%d+)%s*,%s*%d+%s*,%s*["\']([0-9a-f]+)["\']')
    if depot and key and #key == 64 then
        return depot
    end
    return nil
end

local function _match_add_appid_for_app(line, appid_str)
    if type(line) ~= "string" then return false end
    local target = tostring(appid_str or "")
    if target == "" then return false end
    local lower = line:lower()
    local matched = lower:match('^%s*addappid%s*%(%s*(%d+)%s*[,%)]')
    return matched == target
end

local function _match_add_token(line)
    if type(line) ~= "string" then return false end
    local lower = line:lower()
    return lower:match('^%s*addtoken%s*%(%s*%d+%s*,%s*["\']%d+["\']') ~= nil
end

local function _existing_lua_needs_restart_on_overwrite(lua_path, appid)
    if not fs.exists(lua_path) then return false end
    local ok_r, raw = pcall(m_utils.read_file, lua_path)
    if not ok_r or type(raw) ~= "string" or raw == "" then return true end
    local text = _clean_lua_text(raw)
    local appid_str = tostring(appid)
    local has_main = false
    local has_key_or_token = false
    for line in text:gmatch("[^\n]+") do
        if _match_add_appid_for_app(line, appid_str) then has_main = true end
        if _match_add_appid_with_key(line) or _match_add_token(line) then
            has_key_or_token = true
        end
    end
    return (not has_main) or (not has_key_or_token)
end

local function _match_set_manifest_id(line)
    if type(line) ~= "string" then return nil end
    local lower = line:lower()
    local depot, mid = lower:match('^%s*setmanifestid%s*%(%s*(%d+)%s*,%s*["\'](%d+)["\']')
    if depot then return depot, mid end
    return lower:match('^%s*setmanifestid%s*%(%s*(%d+)%s*,%s*(%d+)%s*[,)]')
end

-- Verifies a provider bundle before anything is written: the .lua must exist and every
-- primary keyed game depot's setManifestid(depot,id) must have its <depot>_<id>.manifest
-- in the bundle, while shared Steamworks redist (228980-228990 / unkeyed) can be commented.
local function _verify_bundle(appid, extract_dir)
    local lua_path, manifests = nil, {}
    local expected_lua = tostring(appid):lower() .. ".lua"
    local ok, files = pcall(fs.list_recursive, extract_dir)
    if ok and files then
        for _, e in ipairs(files) do
            if not e.is_directory then
                local lname = tostring(e.name or ""):lower()
                if lname == expected_lua then
                    lua_path = e.path
                elseif not lua_path and lname:match("^%d+%.lua$") then
                    lua_path = e.path
                end
                local d, mid = lname:match("^(%d+)_(%d+)%.manifest$")
                if d then manifests[d .. "_" .. mid] = true end
            end
        end
    end
    if not lua_path then return { ok = false, code = "no_lua" } end
    local text = _clean_lua_text(m_utils.read_file(lua_path))
    local appid_str = tostring(appid)
    local has_main_app = false
    local has_addtoken = false
    local keyed_depots = {}
    for line in text:gmatch("[^\n]+") do
        if _match_add_appid_for_app(line, appid_str) then has_main_app = true end
        if _match_add_token(line) then has_addtoken = true end
        local kd = _match_add_appid_with_key(line)
        if kd then keyed_depots[kd] = true end
    end
    local has_keyed_list = next(keyed_depots) ~= nil
    if not has_main_app then
        return { ok = false, code = "missing_appid" }
    end
    if not has_keyed_list and not has_addtoken then
        return { ok = false, code = "missing_keys" }
    end
    local need, have = 0, 0
    for line in text:gmatch("[^\n]+") do
        local depot, mid = _match_set_manifest_id(line)
        if depot and not _is_shared_redist_depot(depot) then
            if (not has_keyed_list) or keyed_depots[depot] then
                need = need + 1
                if manifests[depot .. "_" .. mid] then have = have + 1 end
            end
        end
    end
    if need > 0 and have < need then
        return { ok = false, code = "missing_manifests", have = have, need = need }
    end
    return { ok = true, code = "ok", have = have, need = need, lua_path = lua_path }
end

function downloads._launch_latest_manifest_sync(appid, api_name, installed_path)
    local enabled = true
    if type(settings_manager.get_auto_latest_manifest) == "function" then
        local ok_en, val = pcall(settings_manager.get_auto_latest_manifest)
        if ok_en and val == false then enabled = false end
    end
    local script_path = fs.join(paths.get_plugin_dir(), "backend", "scripts", "fetch_latest_manifests.ps1")
    if not enabled or m_utils.getenv("OS") ~= "Windows_NT" or not fs.exists(script_path) then
        DOWNLOAD_STATE[appid] = { status = "done", success = true, api = api_name, installedPath = installed_path }
        return false
    end

    local steam_dir = tostring(steam_utils.detect_steam_install_path() or ""):gsub("/", "\\")
    local dest_root = utils.ensure_temp_download_dir()
    local latest_state = fs.join(dest_root, tostring(appid) .. "_latest_state.json")
    for _, v in ipairs({ steam_dir, script_path, latest_state }) do
        if v == "" or v:find('["\r\n]') then
            DOWNLOAD_STATE[appid] = { status = "done", success = true, api = api_name, installedPath = installed_path }
            return false
        end
    end

    pcall(fs.remove, latest_state)
    pcall(fs.remove, latest_state .. ".tmp")
    local wrote = pcall(m_utils.write_file, latest_state, '{"status":"updating_manifests","done":0,"total":0}')
    if not wrote or not fs.exists(latest_state) then
        DOWNLOAD_STATE[appid] = { status = "done", success = true, api = api_name, installedPath = installed_path }
        return false
    end

    DOWNLOAD_STATE[appid] = {
        status = "updating_manifests",
        currentApi = api_name,
        installedPath = installed_path,
        latestProgress = { buildId = "", done = 0, total = 0 },
    }
    local cmd = string.format(
        'cmd.exe /C start "" /B powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "%s" -AppId "%s" -SteamDir "%s" -StateFile "%s"',
        script_path, tostring(appid), steam_dir, latest_state
    )
    local ok_exec = pcall(m_utils.exec, cmd)
    if not ok_exec then
        pcall(fs.remove, latest_state)
        pcall(fs.remove, latest_state .. ".tmp")
        DOWNLOAD_STATE[appid] = { status = "done", success = true, api = api_name, installedPath = installed_path }
        return false
    end
    logger.log("LatestManifest: launched async sync for appid=" .. tostring(appid))
    return true
end

function downloads._finalize_install_lua(appid, extract_dir, dest_path, api_name)
    _set_download_state(appid, { status = "processing" })

    local check = _verify_bundle(appid, extract_dir)
    if not check.ok then
        local msg
        if check.code == "no_lua" then
            msg = "no_lua: حزمة المصدر لا تحتوي على ملف تفعيل (.lua)"
        elseif check.code == "missing_appid" then
            msg = "missing_appid: ملف التفعيل لا يحتوي على addappid للعبة — سيتم تجربة مصدر آخر"
        elseif check.code == "missing_keys" then
            msg = "missing_keys: حزمة المصدر بدون مفاتيح فك تشفير (has_key=false) — سيتم تجربة مصدر آخر"
        else
            msg = string.format(
                "missing_manifests: حزمة المصدر تنقصها ملفات مانيفست أساسية (%d من %d متوفرة)",
                tonumber(check.have) or 0, tonumber(check.need) or 0
            )
        end
        pcall(fs.remove_all, extract_dir)
        pcall(fs.remove, dest_path)
        _set_download_state(appid, { status = "failed", success = false, errorCode = check.code, error = msg })
        return false
    end

    local base_path = steam_utils.detect_steam_install_path()
    local target_dir = fs.join(base_path, "config", "stplug-in")
    if not fs.exists(target_dir) then fs.create_directories(target_dir) end

    local depot_cache = fs.join(base_path, "depotcache")
    if not fs.exists(depot_cache) then fs.create_directories(depot_cache) end

    local target_lua = fs.join(target_dir, tostring(appid) .. ".lua")
    local extracted_lua_path = check.lua_path

    local success_list, files = pcall(fs.list_recursive, extract_dir)
    if success_list and files then
        for _, entry in ipairs(files) do
            if not entry.is_directory and tostring(entry.name or ""):lower():match("%.manifest$") then
                local dest_man = fs.join(depot_cache, tostring(entry.name):lower())
                local content = m_utils.read_file(entry.path)
                local wrote = content and m_utils.write_file(dest_man, content) or false
                if not wrote or not fs.exists(dest_man) then
                    logger.warn("LuaTools: Failed to write manifest " .. tostring(dest_man))
                    pcall(fs.remove_all, extract_dir)
                    pcall(fs.remove, dest_path)
                    _set_download_state(appid, {
                        status = "failed",
                        success = false,
                        errorCode = "write_failed",
                        error = "write_failed: تعذّر كتابة ملفات المانيفست في depotcache (تحقق من أذونات Steam أو مكافح الفيروسات)",
                    })
                    return false
                end
            end
        end
    end

    local wrote_lua = false
    if extracted_lua_path and fs.exists(extracted_lua_path) then
        local text = _clean_lua_text(m_utils.read_file(extracted_lua_path))
        if text ~= "" then
            local new_lines = {}
            for source_line in (text .. "\n"):gmatch("([^\n]*)\n") do
                local line = source_line
                -- Pin a depot only when its manifest is really in depotcache; shared Steamworks
                -- redist lines (228980-228990) without a local manifest are commented out cleanly.
                local depot, gid = _match_set_manifest_id(line)
                if depot and not fs.exists(fs.join(depot_cache, depot .. "_" .. gid .. ".manifest")) then
                    line = line:gsub("^(%s*)(%a+)", "%1-- %2", 1)
                end
                table.insert(new_lines, line)
            end
            if new_lines[#new_lines] == "" then table.remove(new_lines) end
            text = table.concat(new_lines, "\n")
            if _existing_lua_needs_restart_on_overwrite(target_lua, appid) then
                SESSION_REPAIRED_APPS[tonumber(appid)] = true
            end
            wrote_lua = m_utils.write_file(target_lua, text) == true
            if wrote_lua then
                _set_download_state(appid, { installedPath = target_lua })
            end
        end
    end

    pcall(fs.remove_all, extract_dir)
    pcall(fs.remove, dest_path)
    if not wrote_lua or not fs.exists(target_lua) then
        logger.warn("LuaTools: Failed to write lua file " .. tostring(target_lua))
        _set_download_state(appid, { status = "failed", success = false,
            errorCode = "write_failed", error = "write_failed: تعذّر كتابة ملف التفعيل في مجلد Steam" })
        return false
    end
    downloads._launch_latest_manifest_sync(appid, api_name, target_lua)
    return true
end

-- Post-install audit: what the activated app actually has on disk (read-only).
function downloads.get_activation_checks(appid)
    if type(appid) == "string" then appid = tonumber(appid) end
    if not appid then return { success = false, error = "Invalid appid" } end
    local base = steam_utils.detect_steam_install_path()
    local lua_path = fs.join(base, "config", "stplug-in", tostring(appid) .. ".lua")
    if not fs.exists(lua_path) then
        return { success = true, installed = false, checks = { lua = false } }
    end
    local depot_cache = fs.join(base, "depotcache")
    local text = _clean_lua_text(m_utils.read_file(lua_path))
    local appid_str = tostring(appid)
    local has_main_app = false
    local has_addtoken = false
    local keyed_depots = {}
    local keyed_count = 0
    local need, have, missing = 0, 0, {}
    for line in text:gmatch("[^\n]+") do
        if _match_add_appid_for_app(line, appid_str) then has_main_app = true end
        if _match_add_token(line) then has_addtoken = true end
        local kd = _match_add_appid_with_key(line)
        if kd and not keyed_depots[kd] then
            keyed_depots[kd] = true
            keyed_count = keyed_count + 1
        end
        local depot, mid = _match_set_manifest_id(line)
        if depot and not _is_shared_redist_depot(depot) then
            need = need + 1
            if fs.exists(fs.join(depot_cache, depot .. "_" .. mid .. ".manifest")) then
                have = have + 1
            else
                table.insert(missing, tonumber(depot))
            end
        end
    end
    local valid_lua = has_main_app and (keyed_count > 0 or has_addtoken)
    return { success = true, installed = true,
             checks = { lua = true, luaPath = lua_path,
                        hasAppId = has_main_app,
                        keyedDepots = keyed_count,
                        validLua = valid_lua,
                        manifests = { have = have, need = need, missing = missing } } }
end

function downloads.clear_app_state(appid)
    if type(appid) == "string" then appid = tonumber(appid) end
    if not appid then return false end
    DOWNLOAD_STATE[appid] = nil
    local dest_root = utils.ensure_temp_download_dir()
    local prefix = tostring(appid)
    local files = {
        prefix .. "_state.json",
        prefix .. "_latest_state.json",
        prefix .. "_latest_state.json.tmp",
        prefix .. "_job.txt",
        prefix .. "_err.log",
        prefix .. ".zip",
        prefix .. "_dl.ps1",
        prefix .. "_dl.sh",
    }
    for _, name in ipairs(files) do
        pcall(fs.remove, fs.join(dest_root, name))
    end
    pcall(fs.remove_all, fs.join(dest_root, "extracted_" .. prefix))
    return true
end

local function _is_download_in_flight(appid)
    local dest_root = utils.ensure_temp_download_dir()
    local state_file = fs.join(dest_root, tostring(appid) .. "_state.json")
    if fs.exists(state_file) then
        local prev = utils.decode_json(m_utils.read_file(state_file) or "") or {}
        if (prev.status == "downloading" or prev.status == "extracting")
            and _state_file_age(state_file) < STALE_DOWNLOAD_SECONDS then
            return true
        end
    end
    local latest_state = fs.join(dest_root, tostring(appid) .. "_latest_state.json")
    if fs.exists(latest_state) then
        local lprev = utils.decode_json(m_utils.read_file(latest_state) or "") or {}
        if lprev.status == "updating_manifests" and _state_file_age(latest_state) < STALE_LATEST_SECONDS then
            return true
        end
    end
    return false
end

local function _launch_async_download(appid, url, dest_path, extract_dir)
    local dest_root = utils.ensure_temp_download_dir()
    local prefix = tostring(appid)
    local state_file = fs.join(dest_root, prefix .. "_state.json")

    pcall(fs.remove, dest_path)
    pcall(fs.remove_all, extract_dir)
    fs.create_directories(extract_dir)
    m_utils.write_file(state_file, '{"status":"downloading"}')

    utils.launch_downloader_job(prefix, url, dest_path, extract_dir, state_file)
end

local function _classify_http_status(status, unavailable_code, success_code)
    if type(status) ~= "number" or status == 0 then
        return false, "network_error", 0
    elseif status == success_code or status == 206 then
        return true, "ok", status
    elseif status == unavailable_code then
        return false, "not_found", status
    elseif status == 401 or status == 403 then
        return false, "blocked_or_auth", status
    elseif status == 429 then
        return false, "rate_limited", status
    end
    return false, "network_error", status
end

local function _probe_http_endpoint(probe_url, unavailable_code, success_code)
    local resp = http_client.head(probe_url, { headers = { ["User-Agent"] = config.USER_AGENT }, timeout = 5 })
    local head_code = resp and tonumber(resp.status) or 0
    if not resp or head_code == 0 then
        return false, "network_error", 0
    elseif head_code == 405 or head_code == 501 then
        local get_resp = http_client.get(probe_url, {
            headers = { ["User-Agent"] = config.USER_AGENT, ["Range"] = "bytes=0-0" },
            timeout = 5,
        })
        local get_code = get_resp and tonumber(get_resp.status) or 0
        return _classify_http_status(get_code, unavailable_code, success_code)
    end
    return _classify_http_status(head_code, unavailable_code, success_code)
end

local function _check_api_available(api, appid, morrenus_api_key)
    local name = api.name or "Unknown"
    local template = api.url or ""
    local success_code = tonumber(api.success_code) or 200
    local unavailable_code = tonumber(api.unavailable_code) or 404

    if string.find(template, "<moapikey>") then
        if not morrenus_api_key or morrenus_api_key == "" then return nil end
        template = template:gsub("<moapikey>", morrenus_api_key)
    end
    if string.find(template, "<apikey>") then
        if not api.api_key or api.api_key == "" then return nil end
        template = template:gsub("<apikey>", api.api_key)
    end

    local url = template:gsub("<appid>", tostring(appid))
    local available = false
    local reason = "not_found"
    local http_status = 0

    if string.lower(name) == "morrenus" then
        local status_url = "https://hubcapmanifest.com/api/v1/status/" .. tostring(appid) .. "?api_key=" .. tostring(morrenus_api_key)
        local resp = http_client.get(status_url, { headers = { ["User-Agent"] = config.USER_AGENT }, timeout = 5 })
        local st_code = resp and tonumber(resp.status) or 0
        if resp and st_code == success_code then
            http_status = st_code
            if resp.body and utils.looks_like_json(resp.body) then
                local st = utils.decode_json(resp.body)
                available = st.manifest_file_exists ~= false and st.available ~= false
            else
                available = true
            end
            reason = available and "ok" or "not_found"
        else
            available, reason, http_status = _classify_http_status(st_code, unavailable_code, success_code)
        end
    else
        available, reason, http_status = _probe_http_endpoint(url, unavailable_code, success_code)
        if not available and ((reason == "network_error" and http_status == 0) or (reason == "blocked_or_auth" and http_status == 403)) then
            local mirror_url = utils.get_github_mirror_url(url)
            if mirror_url then
                local m_avail, m_reason, m_status = _probe_http_endpoint(mirror_url, unavailable_code, success_code)
                if m_avail or m_reason == "not_found" then
                    available, reason, http_status = m_avail, m_reason, m_status
                    if m_avail then url = mirror_url end
                end
            end
        end
    end

    return { name = name, available = available, url = url, reason = reason, httpStatus = http_status }
end

local DEPOTKEYS_CACHE_TTL_SECONDS = 24 * 60 * 60
local DEPOTKEYS_MIN_BYTES = 100001

local function _valid_depotkeys_cache_size(path)
    if not fs.exists(path) then return false end
    if type(fs.file_size) == "function" then
        local ok_s, sz = pcall(fs.file_size, path)
        return ok_s and type(sz) == "number" and sz >= DEPOTKEYS_MIN_BYTES
    end
    local raw = m_utils.read_file(path)
    return type(raw) == "string" and #raw >= DEPOTKEYS_MIN_BYTES
end

function downloads._ensure_depotkeys_cache()
    local dest_root = utils.ensure_temp_download_dir()
    local cache_path = fs.join(dest_root, "depotkeys_cache.json")
    if _valid_depotkeys_cache_size(cache_path) then
        local ts = fs.last_write_time(cache_path)
        if type(ts) == "number" and (os.time() - ts) < DEPOTKEYS_CACHE_TTL_SECONDS then
            return cache_path
        end
    end

    local urls = type(config.DEPOTKEYS_URLS) == "table" and config.DEPOTKEYS_URLS or {
        "https://api.993499094.xyz/depotkeys.json",
        "https://raw.githubusercontent.com/dc190/ManifestHub/main/depotkeys.json",
        "https://cdn.jsdelivr.net/gh/dc190/ManifestHub@main/depotkeys.json",
        "https://raw.githubusercontent.com/SteamAutoCracks/ManifestHub/main/depotkeys.json",
        "https://gh-proxy.org/https://raw.githubusercontent.com/dc190/ManifestHub/main/depotkeys.json",
        "https://gh-proxy.com/https://raw.githubusercontent.com/dc190/ManifestHub/main/depotkeys.json",
        "https://ghproxy.net/https://raw.githubusercontent.com/dc190/ManifestHub/main/depotkeys.json",
    }
    local tmp_path = cache_path .. ".tmp"
    local is_windows = m_utils.getenv("OS") == "Windows_NT"

    for _, url in ipairs(urls) do
        if type(url) == "string" and (url:sub(1, 7) == "http://" or url:sub(1, 8) == "https://") and not url:find('["\r\n]') then
            pcall(fs.remove, tmp_path)
            local cmd
            if is_windows then
                cmd = string.format(
                    '%%SystemRoot%%\\System32\\curl.exe -fsSL --connect-timeout 10 --max-time 45 -A "%s" "%s" -o "%s"',
                    config.USER_AGENT, url, tmp_path
                )
            else
                cmd = string.format(
                    'curl -fsSL --connect-timeout 10 --max-time 45 -A "%s" "%s" -o "%s"',
                    config.USER_AGENT, url, tmp_path
                )
            end
            local out, status = m_utils.exec(cmd)
            if out ~= nil and (status == nil or tonumber(status) == 0) and _valid_depotkeys_cache_size(tmp_path) then
                pcall(fs.remove, cache_path)
                local moved = type(os) == "table" and type(os.rename) == "function" and os.rename(tmp_path, cache_path)
                if not moved and type(fs.copy) == "function" then
                    local ok_cp, cp_res = pcall(fs.copy, tmp_path, cache_path, true)
                    moved = ok_cp and cp_res ~= false and fs.exists(cache_path)
                    pcall(fs.remove, tmp_path)
                end
                if moved or fs.exists(cache_path) then
                    logger.log("DepotKeys: Refreshed depotkeys_cache.json from " .. url)
                    return cache_path
                end
            end
        end
    end

    pcall(fs.remove, tmp_path)
    if _valid_depotkeys_cache_size(cache_path) then
        return cache_path
    end
    return nil
end

function downloads._lookup_depot_keys(cache_path, depot_ids)
    local out = {}
    if type(cache_path) ~= "string" or type(depot_ids) ~= "table" or #depot_ids == 0 then
        return out
    end
    local raw = m_utils.read_file(cache_path)
    if type(raw) ~= "string" or #raw < 100 then
        return out
    end
    local raw_len = #raw
    for _, did_val in ipairs(depot_ids) do
        local did = tostring(did_val or "")
        if did:match("^%d+$") then
            local token = '"' .. did .. '"'
            local search_from = 1
            while search_from <= raw_len do
                local s, e = raw:find(token, search_from, true)
                if not s then break end
                local tail = raw:sub(e + 1, math.min(raw_len, e + 128))
                local key_hex = tail:match('^%s*:%s*"([0-9a-fA-F]+)"')
                if key_hex then
                    out[did] = key_hex:lower()
                    break
                end
                search_from = e + 1
            end
        end
    end
    return out
end

function downloads._resolve_depotkeys_fallback(appid)
    local aid = tostring(appid or "")
    if not aid:match("^%d+$") then return nil end
    local info_base = config.STEAMCMD_INFO_URL or "https://api.steamcmd.net/v1/info/"
    local ok_req, resp = pcall(http_client.get, info_base .. aid, { timeout = 8 })
    if not ok_req or not resp or tonumber(resp.status) ~= 200 or type(resp.body) ~= "string" then
        return nil
    end
    local clean_body = utils.strip_bom(resp.body)
    if not utils.looks_like_json(clean_body) then return nil end
    local data = utils.decode_json(clean_body)
    local app_info = type(data) == "table" and type(data.data) == "table" and data.data[aid] or nil
    local depots = type(app_info) == "table" and app_info.depots or nil
    if type(depots) ~= "table" then return nil end

    local depot_ids = {}
    for k, _ in pairs(depots) do
        local sk = tostring(k)
        if sk:match("^%d+$") and not _is_shared_redist_depot(sk) then
            table.insert(depot_ids, sk)
        end
    end
    if #depot_ids == 0 then return nil end

    local cache_path = downloads._ensure_depotkeys_cache()
    if not cache_path then return nil end

    local found = downloads._lookup_depot_keys(cache_path, depot_ids)
    local pairs_list = {}
    for _, did in ipairs(depot_ids) do
        local key_hex = found[did]
        if type(key_hex) == "string" and key_hex ~= "" then
            table.insert(pairs_list, { depot = did, key = key_hex })
        end
    end
    if #pairs_list == 0 then return nil end
    table.sort(pairs_list, function(a, b) return tonumber(a.depot) < tonumber(b.depot) end)
    return pairs_list
end

function downloads._install_from_depotkeys(appid, apiName)
    local pairs_list = downloads._resolve_depotkeys_fallback(appid)
    if not pairs_list or #pairs_list == 0 then
        local msg = "depotkeys_unavailable: تعذّر العثور على مفاتيح فك التشفير عبر DepotKeys + SteamCMD"
        _set_download_state(appid, { status = "failed", success = false, errorCode = "depotkeys_unavailable", error = msg })
        return false, msg
    end

    local base_path = steam_utils.detect_steam_install_path()
    local target_dir = fs.join(base_path, "config", "stplug-in")
    if not fs.exists(target_dir) then fs.create_directories(target_dir) end
    local target_lua = fs.join(target_dir, tostring(appid) .. ".lua")

    local lines = {
        "-- Generated by Akram's v" .. utils.get_plugin_version() .. " DepotKeys + SteamCMD Fallback (BetterSteamTools MRC)",
        "addappid(" .. tostring(appid) .. ")",
    }
    for _, item in ipairs(pairs_list) do
        table.insert(lines, string.format('addappid(%s, 1, "%s")', item.depot, item.key))
    end
    local lua_text = table.concat(lines, "\n") .. "\n"

    if _existing_lua_needs_restart_on_overwrite(target_lua, appid) then
        SESSION_REPAIRED_APPS[tonumber(appid)] = true
    end
    local wrote = m_utils.write_file(target_lua, lua_text) == true
    if not wrote or not fs.exists(target_lua) then
        local msg = "write_failed: تعذّر كتابة ملف التفعيل في مجلد Steam"
        _set_download_state(appid, { status = "failed", success = false, errorCode = "write_failed", error = msg })
        return false, msg
    end

    downloads._launch_latest_manifest_sync(appid, apiName or "DepotKeys + SteamCMD (Fallback)", target_lua)
    logger.log("DepotKeys: Generated fallback lua -> " .. target_lua .. " (" .. tostring(#pairs_list) .. " depots)")
    return true
end

function downloads.start_add_via_luatools_from_url(appid, url, apiName)
    if type(appid) == "string" then appid = tonumber(appid) end
    if not appid then return { success = false, error = "Invalid appid" } end

    logger.log("LuaTools: StartAddViaLuaToolsFromUrl appid=" .. tostring(appid) .. " api=" .. tostring(apiName))

    if _is_download_in_flight(appid) then
        logger.log("LuaTools: add already running for " .. tostring(appid) .. "; ignoring duplicate click")
        return { success = true, already = true }
    end
    local prev_latest = fs.join(utils.ensure_temp_download_dir(), tostring(appid) .. "_latest_state.json")
    pcall(fs.remove, prev_latest)
    pcall(fs.remove, prev_latest .. ".tmp")
    DOWNLOAD_STATE[appid] = {}

    if type(url) == "string" and url:sub(1, 12) == "depotkeys://" then
        _set_download_state(appid, { status = "processing", currentApi = apiName or "DepotKeys + SteamCMD (Fallback)" })
        local ok_dk, installed, err_dk = pcall(downloads._install_from_depotkeys, appid, apiName)
        if not ok_dk then
            local msg = tostring(installed)
            _set_download_state(appid, { status = "failed", success = false, error = msg })
            return { success = false, error = msg }
        end
        if not installed then
            return { success = false, error = err_dk or "DepotKeys fallback failed" }
        end
        return { success = true }
    end

    _set_download_state(appid, { status = "downloading", currentApi = apiName, bytesRead = 0, totalBytes = 0 })

    local ok, res = pcall(function()
        if not url or url == "" then error("Invalid URL provided") end
        local dest_root = utils.ensure_temp_download_dir()
        local dest_path = fs.join(dest_root, tostring(appid) .. ".zip")
        local extract_dir = fs.join(dest_root, "extracted_" .. tostring(appid))
        _launch_async_download(appid, url, dest_path, extract_dir)
    end)

    if not ok then
        logger.warn("LuaTools: Async Download crashed - " .. tostring(res))
        _set_download_state(appid, { status = "failed", error = tostring(res) })
        return { success = false, error = tostring(res) }
    end

    return { success = true }
end

function downloads.start_add_via_luatools(appid)
    if type(appid) == "string" then appid = tonumber(appid) end
    if not appid then return { success = false, error = "Invalid appid" } end

    logger.log("LuaTools: StartAddViaLuaTools appid=" .. tostring(appid))
    if _is_download_in_flight(appid) then
        logger.log("LuaTools: add already running for " .. tostring(appid) .. "; ignoring duplicate click")
        return { success = true, already = true }
    end
    local prev_latest = fs.join(utils.ensure_temp_download_dir(), tostring(appid) .. "_latest_state.json")
    pcall(fs.remove, prev_latest)
    pcall(fs.remove, prev_latest .. ".tmp")
    DOWNLOAD_STATE[appid] = {}
    _set_download_state(appid, { status = "queued", bytesRead = 0, totalBytes = 0 })

    local apis = api_manifest.load_api_manifest()
    if not apis then apis = {} end

    local dest_root = utils.ensure_temp_download_dir()
    local dest_path = fs.join(dest_root, tostring(appid) .. ".zip")
    local extract_dir = fs.join(dest_root, "extracted_" .. tostring(appid))
    local morrenus_api_key = settings_manager.get_morrenus_api_key()

    local ok, res = pcall(function()
        local target_url = nil
        local target_name = nil
        local blocked_count, not_found_count = 0, 0
        for _, api in ipairs(apis) do
            local checked = _check_api_available(api, appid, morrenus_api_key)
            if checked then
                if checked.available then
                    target_url = checked.url
                    target_name = checked.name
                    break
                elseif checked.reason == "network_error" or checked.reason == "blocked_or_auth" or checked.reason == "rate_limited" then
                    blocked_count = blocked_count + 1
                elseif checked.reason == "not_found" then
                    not_found_count = not_found_count + 1
                end
            end
        end
        if not target_url then
            local ok_dk, installed = pcall(downloads._install_from_depotkeys, appid, "DepotKeys + SteamCMD (Fallback)")
            if ok_dk and installed then
                return
            end
            if blocked_count > 0 and blocked_count >= not_found_count then
                error("network: تعذّر الوصول إلى المصادر (قد يكون محجوبًا من مزود الإنترنت أو برنامج الحماية)")
            end
            error("Not available on any API")
        end

        _set_download_state(appid, { status = "downloading", currentApi = target_name })
        _launch_async_download(appid, target_url, dest_path, extract_dir)
    end)

    if not ok then
        logger.warn("LuaTools: start_add_via_luatools crashed - " .. tostring(res))
        local err_str = tostring(res)
        local err_code = err_str:find("^network:") and "network_blocked" or nil
        _set_download_state(appid, { status = "failed", success = false, errorCode = err_code, error = err_str })
        return { success = false, errorCode = err_code, error = err_str }
    end

    return { success = true }
end

function downloads.check_apis_for_app(appid)
    if type(appid) == "string" then appid = tonumber(appid) end
    if not appid then return { success = false, error = "Invalid appid" } end

    local apis = api_manifest.load_api_manifest()
    if not apis then apis = {} end

    local results = {}
    local morrenus_api_key = settings_manager.get_morrenus_api_key()
    local any_available = false
    local blocked_count, not_found_count = 0, 0

    for _, api in ipairs(apis) do
        local checked = _check_api_available(api, appid, morrenus_api_key)
        if checked then
            if checked.available then
                any_available = true
            elseif checked.reason == "network_error" or checked.reason == "blocked_or_auth" or checked.reason == "rate_limited" then
                blocked_count = blocked_count + 1
            elseif checked.reason == "not_found" then
                not_found_count = not_found_count + 1
            end
            table.insert(results, {
                name = checked.name,
                available = checked.available,
                url = checked.available and checked.url or nil,
                reason = checked.reason,
                httpStatus = checked.httpStatus,
            })
        end
    end

    if not any_available then
        local ok_dk, dk_pairs = pcall(downloads._resolve_depotkeys_fallback, appid)
        if ok_dk and type(dk_pairs) == "table" and #dk_pairs > 0 then
            any_available = true
            table.insert(results, {
                name = "DepotKeys + SteamCMD (Fallback)",
                available = true,
                url = "depotkeys://" .. tostring(appid),
                reason = "ok",
                httpStatus = 200,
            })
        end
    end

    local network_blocked = (not any_available) and blocked_count > 0 and blocked_count >= not_found_count
    return { success = true, results = results, networkBlocked = network_blocked }
end

return downloads
