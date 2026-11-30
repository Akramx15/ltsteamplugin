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

-- The background cmd only ever writes a status word, so a window the user closed (or a reboot)
-- leaves {"status":"downloading"} behind forever: the UI keeps polling a dead job and the
-- in-flight guard then swallows every new click. Anything older than this is a dead attempt.
local STALE_DOWNLOAD_SECONDS = 180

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
    local state_file = fs.join(dest_root, tostring(appid) .. "_state.json")
    local dest_path = fs.join(dest_root, tostring(appid) .. ".zip")
    local extract_dir = fs.join(dest_root, "extracted_" .. tostring(appid))

    if fs.exists(state_file) then
        local content = m_utils.read_file(state_file)
        if content and content ~= "" then
            if utils.looks_like_json(content) then
                local success, data = pcall(cjson.decode, content)
                if success and type(data) == "table" and data.status then
                    if (data.status == "downloading" or data.status == "extracting")
                        and _state_file_age(state_file) > STALE_DOWNLOAD_SECONDS then
                        pcall(fs.remove, state_file)
                        pcall(fs.remove, dest_path)
                        pcall(fs.remove_all, extract_dir)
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
                            _set_download_state(appid, { status = "failed", error = tostring(res) })
                        end

                        -- Cleanup background script files
                        pcall(fs.remove, state_file)
                        pcall(fs.remove, fs.join(dest_root, tostring(appid) .. "_dl.ps1"))
                        pcall(fs.remove, fs.join(dest_root, tostring(appid) .. "_dl.sh"))
                    elseif data.status == "failed" then
                        pcall(fs.remove, state_file)
                        pcall(fs.remove, dest_path)
                        pcall(fs.remove_all, extract_dir)
                        _set_download_state(appid, {
                            status = "failed",
                            success = false,
                            error = data.error or "فشل التنزيل أو فك الضغط من المصدر",
                        })
                    end
                end
            elseif _state_file_age(state_file) > 5 then
                pcall(fs.remove, state_file)
                pcall(fs.remove, dest_path)
                pcall(fs.remove_all, extract_dir)
                _set_download_state(appid, {
                    status = "failed",
                    success = false,
                    error = "تعذّرت قراءة حالة التنزيل، جرّب مرة ثانية",
                })
            end
        elseif _state_file_age(state_file) > STALE_DOWNLOAD_SECONDS then
            pcall(fs.remove, state_file)
            pcall(fs.remove, dest_path)
            pcall(fs.remove_all, extract_dir)
            _set_download_state(appid, { status = "failed", success = false,
                errorCode = "timeout",
                error = "timeout: انتهت مهلة التنزيل - اغلقت النافذة او تعطلت، جرّب مرة ثانية" })
        end
    end

    return { success = true, state = _get_download_state(appid) }
end

local function _match_set_manifest_id(line)
    if type(line) ~= "string" then return nil end
    local lower = line:lower()
    return lower:match('^%s*setmanifestid%s*%(%s*(%d+)%s*,%s*["\'](%d+)["\']')
end

-- Verifies a provider bundle before anything is written: the .lua must exist and every
-- setManifestid(depot,id) must have its <depot>_<id>.manifest in the bundle.
local function _verify_bundle(appid, extract_dir)
    local lua_path, manifests = nil, {}
    local ok, files = pcall(fs.list_recursive, extract_dir)
    if ok and files then
        for _, e in ipairs(files) do
            if not e.is_directory then
                if e.name == tostring(appid) .. ".lua" then
                    lua_path = e.path
                elseif not lua_path and e.name:match("^%d+%.lua$") then
                    lua_path = e.path
                end
                local d, mid = e.name:match("^(%d+)_(%d+)%.manifest$")
                if d then manifests[d .. "_" .. mid] = true end
            end
        end
    end
    if not lua_path then return { ok = false, code = "no_lua" } end
    local text = (m_utils.read_file(lua_path) or ""):gsub("\r\n", "\n"):gsub("\r", "\n")
    local need, have = 0, 0
    for line in text:gmatch("[^\n]+") do
        local depot, mid = _match_set_manifest_id(line)
        if depot then
            need = need + 1
            if manifests[depot .. "_" .. mid] then have = have + 1 end
        end
    end
    -- Measured on real bundles: ManifestHub3's lua references more depots than it ships manifests for
    -- (2211170: 3/5, 730: 14/16) yet installs fine, so a missing pair is not a failure. Only a bundle
    -- with a lua and ZERO manifests is the broken case (it looks owned but never installs).
    if need > 0 and have == 0 then
        return { ok = false, code = "missing_manifests", have = have, need = need }
    end
    return { ok = true, code = "ok", have = have, need = need, lua_path = lua_path }
end

function downloads._finalize_install_lua(appid, extract_dir, dest_path, api_name)
    _set_download_state(appid, { status = "processing" })

    local check = _verify_bundle(appid, extract_dir)
    if not check.ok then
        local msg
        if check.code == "no_lua" then
            msg = "no_lua: حزمة المصدر لا تحتوي على ملف تفعيل (.lua)"
        else
            msg = "missing_manifests: الحزمة فيها ملف تفعيل لكن بدون أي مانيفست (" .. tostring(check.need) .. " مطلوب)"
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
            if not entry.is_directory and entry.name:match("%.manifest$") then
                local dest_man = fs.join(depot_cache, entry.name)
                local content = m_utils.read_file(entry.path)
                if content then
                    local wrote = m_utils.write_file(dest_man, content)
                    if not wrote then
                        logger.warn("LuaTools: Failed to write manifest " .. tostring(dest_man))
                    end
                end
            end
        end
    end

    if extracted_lua_path and fs.exists(extracted_lua_path) then
        local text = m_utils.read_file(extracted_lua_path)
        if text then
            text = text:gsub("\r\n", "\n"):gsub("\r", "\n")
            local new_lines = {}
            for source_line in (text .. "\n"):gmatch("([^\n]*)\n") do
                local line = source_line
                -- Pin a depot only when its manifest is really in depotcache. A commented
                -- setManifestid makes Steam fetch that depot from its servers, which a
                -- licence-less app cannot do: "Failed building depot dependency
                -- (Invalid content configuration)".
                local depot, gid = _match_set_manifest_id(line)
                if depot and not fs.exists(fs.join(depot_cache, depot .. "_" .. gid .. ".manifest")) then
                    line = line:gsub("^(%s*)(%a+)", "%1-- %2", 1)
                end
                table.insert(new_lines, line)
            end
            if new_lines[#new_lines] == "" then table.remove(new_lines) end
            text = table.concat(new_lines, "\n")
            m_utils.write_file(target_lua, text)
            _set_download_state(appid, { installedPath = target_lua })
        end
    end

    pcall(fs.remove_all, extract_dir)
    pcall(fs.remove, dest_path)
    if not fs.exists(target_lua) then
        _set_download_state(appid, { status = "failed", success = false,
            errorCode = "write_failed", error = "write_failed: تعذّر كتابة ملف التفعيل في مجلد Steam" })
        return false
    end
    _set_download_state(appid, { status = "done", success = true, api = api_name })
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
    local text = (m_utils.read_file(lua_path) or ""):gsub("\r\n", "\n"):gsub("\r", "\n")
    local need, have, missing = 0, 0, {}
    for line in text:gmatch("[^\n]+") do
        local depot, mid = _match_set_manifest_id(line)
        if depot then
            need = need + 1
            if fs.exists(fs.join(depot_cache, depot .. "_" .. mid .. ".manifest")) then
                have = have + 1
            else
                table.insert(missing, tonumber(depot))
            end
        end
    end
    return { success = true, installed = true,
             checks = { lua = true, luaPath = lua_path,
                        manifests = { have = have, need = need, missing = missing } } }
end

local function _is_download_in_flight(appid)
    local dest_root = utils.ensure_temp_download_dir()
    local state_file = fs.join(dest_root, tostring(appid) .. "_state.json")
    if not fs.exists(state_file) then return false end
    local prev = utils.decode_json(m_utils.read_file(state_file) or "") or {}
    return (prev.status == "downloading" or prev.status == "extracting")
        and _state_file_age(state_file) < STALE_DOWNLOAD_SECONDS
end

local function _launch_async_download(appid, url, dest_path, extract_dir)
    if type(url) ~= "string" or not (url:sub(1, 7) == "http://" or url:sub(1, 8) == "https://") or url:find('["\r\n]') then
        error("Invalid download URL")
    end

    local is_windows = m_utils.getenv("OS") == "Windows_NT"
    local dest_root = utils.ensure_temp_download_dir()
    local state_file = fs.join(dest_root, tostring(appid) .. "_state.json")

    pcall(fs.remove, dest_path)
    pcall(fs.remove_all, extract_dir)
    fs.create_directories(extract_dir)
    m_utils.write_file(state_file, '{"status": "downloading"}')

    if is_windows then
        local cmd = string.format(
            'cmd.exe /C start "Akram\'s Downloader" cmd.exe /C "color 0B && echo Akram\'s is downloading the requested files... && echo Please keep this window open until it closes automatically. && echo. && (echo {"status": "downloading"} > "%s" && "%%SystemRoot%%/System32/curl.exe" -f -# -L -A "discord(dot)gg/luatools" "%s" -o "%s" && echo {"status": "extracting"} > "%s" && echo. && echo Extracting files... && "%%SystemRoot%%/System32/tar.exe" -xf "%s" -C "%s" && echo {"status": "extracted"} > "%s") || (echo. && echo ERROR: Download or extraction failed! && echo {"status": "failed"} > "%s" && "%%SystemRoot%%/System32/timeout.exe" /t 5)"',
            state_file, url, dest_path, state_file, dest_path, extract_dir, state_file, state_file
        )
        m_utils.exec(cmd)
    else
        local sh_path = fs.join(paths.get_plugin_dir(), "backend", "scripts", "downloader.sh")
        m_utils.exec('chmod +x "' .. sh_path .. '"')
        local cmd = string.format(
            'nohup bash "%s" "%s" "%s" "%s" "%s" > /dev/null 2>&1 &',
            sh_path, url, dest_path, extract_dir, state_file
        )
        m_utils.exec(cmd)
    end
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

    if string.lower(name) == "morrenus" then
        local status_url = "https://hubcapmanifest.com/api/v1/status/" .. tostring(appid) .. "?api_key=" .. tostring(morrenus_api_key)
        local resp = http_client.get(status_url, { headers = { ["User-Agent"] = config.USER_AGENT }, timeout = 5 })
        if resp and resp.status == success_code then
            if resp.body and utils.looks_like_json(resp.body) then
                local st = utils.decode_json(resp.body)
                available = st.manifest_file_exists ~= false and st.available ~= false
            else
                available = true
            end
        end
    else
        local resp = http_client.head(url, { headers = { ["User-Agent"] = config.USER_AGENT }, timeout = 5 })
        if resp and resp.status == success_code then
            available = true
        elseif not resp or (resp.status ~= unavailable_code and resp.status ~= 401 and resp.status ~= 403) then
            local get_resp = http_client.get(url, {
                headers = { ["User-Agent"] = config.USER_AGENT, ["Range"] = "bytes=0-0" },
                timeout = 5,
            })
            if get_resp and (get_resp.status == success_code or get_resp.status == 206) then
                available = true
            end
        end
    end

    return { name = name, available = available, url = url }
end

function downloads.start_add_via_luatools_from_url(appid, url, apiName)
    if type(appid) == "string" then appid = tonumber(appid) end
    if not appid then return { success = false, error = "Invalid appid" } end

    logger.log("LuaTools: StartAddViaLuaToolsFromUrl appid=" .. tostring(appid) .. " api=" .. tostring(apiName))

    if _is_download_in_flight(appid) then
        logger.log("LuaTools: add already running for " .. tostring(appid) .. "; ignoring duplicate click")
        return { success = true, already = true }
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
    _set_download_state(appid, { status = "queued", bytesRead = 0, totalBytes = 0 })

    local apis = api_manifest.load_api_manifest()
    if not apis or #apis == 0 then
        _set_download_state(appid, { status = "failed", error = "No APIs available" })
        return { success = true }
    end

    local dest_root = utils.ensure_temp_download_dir()
    local dest_path = fs.join(dest_root, tostring(appid) .. ".zip")
    local extract_dir = fs.join(dest_root, "extracted_" .. tostring(appid))
    local morrenus_api_key = settings_manager.get_morrenus_api_key()

    local ok, res = pcall(function()
        local target_url = nil
        local target_name = nil
        for _, api in ipairs(apis) do
            local checked = _check_api_available(api, appid, morrenus_api_key)
            if checked and checked.available then
                target_url = checked.url
                target_name = checked.name
                break
            end
        end
        if not target_url then error("Not available on any API") end

        _set_download_state(appid, { status = "downloading", currentApi = target_name })
        _launch_async_download(appid, target_url, dest_path, extract_dir)
    end)

    if not ok then
        logger.warn("LuaTools: start_add_via_luatools crashed - " .. tostring(res))
        _set_download_state(appid, { status = "failed", error = tostring(res) })
        return { success = false, error = tostring(res) }
    end

    return { success = true }
end

function downloads.check_apis_for_app(appid)
    if type(appid) == "string" then appid = tonumber(appid) end
    if not appid then return { success = false, error = "Invalid appid" } end

    local apis = api_manifest.load_api_manifest()
    if not apis or #apis == 0 then
        return { success = true, results = {} }
    end

    local results = {}
    local morrenus_api_key = settings_manager.get_morrenus_api_key()

    for _, api in ipairs(apis) do
        local checked = _check_api_available(api, appid, morrenus_api_key)
        if checked then
            table.insert(results, {
                name = checked.name,
                available = checked.available,
                url = checked.available and checked.url or nil,
            })
        end
    end

    return { success = true, results = results }
end

return downloads
