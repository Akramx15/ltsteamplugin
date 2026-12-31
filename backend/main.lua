-- LuaTools backend main.lua
-- All exported functions return JSON-encoded strings, mirroring the Python backend's json.dumps() returns.
-- This is required because Millennium's Lua bridge does not deep-serialize nested Lua tables.

local cjson            = require("json")
local m_utils          = require("utils")
local logger           = require("plugin_logger")
local millennium       = require("millennium")
local fs               = require("fs")
local http_client      = require("http_client")
local paths            = require("paths")
local steam_utils      = require("steam_utils")
local utils            = require("plugin_utils")
local locales_mod      = require("locales.manager")

local api_manifest     = require("api_manifest")
local downloads        = require("downloads")
local downgrade        = require("downgrade")
local fixes            = require("fixes")
local settings_manager = require("settings.manager")
local auto_update      = require("auto_update")
local license          = require("license")
local doctor           = require("doctor")

-- ── Helpers ──────────────────────────────────────────────────────────────────

--- Safely encode a Lua table to a JSON string (same as Python json.dumps).
local function json_ok(data)
    local ok, s = pcall(cjson.encode, data)
    if ok then return s end
    logger.warn("json_ok encode failed: " .. tostring(s))
    return '{"success":false,"error":"serialization error"}'
end

local function json_err(msg)
    return json_ok({ success = false, error = tostring(msg) })
end

-- Blocks the write actions (add game, downgrade, apply fix) until the licence key in
-- Settings is valid. Read-only RPCs stay open so the UI can render and show the message.
local function license_guard()
    local ok, reason = license.is_active()
    if ok then return nil end
    if reason == "missing" then
        return json_ok({ success = false, errorCode = "license_missing",
            error = "license: الإضافة مقفلة — أدخل كود التفعيل في الإعدادات" })
    elseif reason == "mismatch" then
        return json_ok({ success = false, errorCode = "license_mismatch",
            error = "license: كود التفعيل لا يطابق هذا الجهاز" })
    elseif reason == "error" then
        return json_ok({ success = false, errorCode = "license_error",
            error = "license: تعذّر التحقق من كود التفعيل" })
    end
    return json_ok({ success = false, errorCode = "license_invalid",
        error = "license: كود التفعيل غير صحيح" })
end

-- ── Webkit file management ───────────────────────────────────────────────────

local function copy_webkit_files()
    local steam_dir = steam_utils.detect_steam_install_path()
    if not steam_dir or steam_dir == "" then return end

    local target_webkit_dir = fs.join(steam_dir, "steamui", "webkit")
    if not fs.exists(target_webkit_dir) then
        fs.create_directories(target_webkit_dir)
    end

    local public_dir = fs.join(paths.get_plugin_dir(), "public")

    -- .millennium/Dist/webkit.js carries the bundled browser UI; only CSS needs steamui/webkit sync.
    local src_css = fs.join(public_dir, "steamdb-webkit.css")
    local dst_css = fs.join(target_webkit_dir, "steamdb-webkit.css")
    if fs.exists(src_css) then
        local content = m_utils.read_file(src_css)
        if content then m_utils.write_file(dst_css, content) end
    end
end

local function inject_webkit_files()
    millennium.add_browser_css("webkit/steamdb-webkit.css")
    -- LuaTools is bundled into .millennium/Dist/webkit.js because Steam's
    -- current CSP blocks Millennium's externally hosted browser script.
end

-- ── Lifecycle ────────────────────────────────────────────────────────────────

local function on_load()
    logger.log("Bootstrapping LuaTools plugin, millennium " .. millennium.version())
    steam_utils.detect_steam_install_path()
    utils.ensure_temp_download_dir()

    local ok_s, err_s = pcall(settings_manager.init_settings)
    if not ok_s then logger.warn("settings init failed: " .. tostring(err_s)) end

    local has_update_banner = false
    local ok_u, upd_msg = pcall(auto_update.apply_pending_update_if_any)
    if ok_u and type(upd_msg) == "string" and upd_msg ~= "" then
        has_update_banner = true
        api_manifest.store_last_message(upd_msg)
    end

    copy_webkit_files()
    inject_webkit_files()

    local res = api_manifest.init_apis()
    logger.log("InitApis (boot) result: " .. tostring(res.message or ""))

    millennium.ready()

    -- Boot-time update check, throttled: a cold check can block ~3 min (GitHub + download) and
    -- this backend is single-threaded, so it runs at most once per UPDATE_CHECK_INTERVAL_SECONDS
    -- and stamps update_last_check.txt ONLY when the check actually succeeded.
    local config = require("config")
    local stamp = paths.backend_path("update_last_check.txt")
    local last = tonumber(m_utils.read_file(stamp) or "") or 0
    if os.time() - last >= config.UPDATE_CHECK_INTERVAL_SECONDS then
        local ok_c, upd_res = pcall(auto_update.check_for_updates_now)
        if ok_c and type(upd_res) == "table" and upd_res.success == true then
            pcall(m_utils.write_file, stamp, tostring(os.time()))
            if upd_res.updated or (type(upd_res.message) == "string" and upd_res.message:find("^LuaTools updated")) then
                has_update_banner = true
                api_manifest.store_last_message(upd_res.message)
                copy_webkit_files()
            end
        elseif ok_c and type(upd_res) == "table" and type(upd_res.error) == "string" then
            logger.warn("Update check: " .. upd_res.error)
        elseif not ok_c then
            logger.warn("Update check failed: " .. tostring(upd_res))
        end
    end

    local lic_ok, lic_reason = license.is_active()
    if not lic_ok then
        local lic_err = license.last_error()
        logger.warn("License inactive: " .. tostring(lic_reason) .. " | err=" .. tostring(lic_err) .. " | hwid=" .. tostring(license.hwid()))
        if not has_update_banner then
            local lic_msg = "الإضافة مقفلة — كود التفعيل غير صحيح"
            if lic_reason == "missing" then
                lic_msg = "الإضافة مقفلة — أدخل كود التفعيل في الإعدادات"
            elseif lic_reason == "mismatch" then
                lic_msg = "الإضافة مقفلة — كود التفعيل لا يطابق هذا الجهاز"
            elseif lic_reason == "error" then
                lic_msg = "الإضافة مقفلة — تعذّر التحقق من كود التفعيل (" .. tostring(lic_err ~= "" and lic_err or "PowerShell/WMI") .. ")"
            end
            api_manifest.store_last_message(lic_msg)
        end
    end

    local keys = {}
    for k, v in pairs(millennium) do table.insert(keys, k .. ":" .. type(v)) end
    logger.log("MILLENNIUM KEYS: " .. table.concat(keys, ", "))
end

local function on_unload()
    logger.log("unloading LuaTools plugin")
end

local function on_frontend_loaded()
    logger.log("Frontend loaded")
    copy_webkit_files()
end

-- ── Logger (called as "Logger.log" from JS) ──────────────────────────────────

Logger = {}

function Logger.log(message)
    local msg = type(message) == "table" and tostring(message.message or "") or tostring(message or "")
    logger.log("[Frontend] " .. msg)
    return json_ok({ success = true })
end

function Logger.warn(message)
    local msg = type(message) == "table" and tostring(message.message or "") or tostring(message or "")
    logger.warn("[Frontend] " .. msg)
    return json_ok({ success = true })
end

function Logger.error(message)
    local msg = type(message) == "table" and tostring(message.message or "") or tostring(message or "")
    logger.error("[Frontend] " .. msg)
    return json_ok({ success = true })
end

-- Millennium looks up "Logger.log" as a dotted global key
_G["Logger.log"]   = Logger.log
_G["Logger.warn"]  = Logger.warn
_G["Logger.error"] = Logger.error

-- ── Exported API Methods ─────────────────────────────────────────────────────
-- Every function returns a JSON string, matching the Python backend exactly.

-- Millennium sorts object keys alphabetically before calling Lua.  The public
-- bridge therefore sends { contentScriptQuery, payloadJson }, which maps to
-- these exact positional signatures.  The fallback keeps direct/legacy calls
-- with only payloadJson working without weakening downgrade's own validation.
local function downgrade_payload(content_script_query, payload_json)
    if payload_json ~= nil then return payload_json end
    if type(content_script_query) == "table" and content_script_query.payloadJson ~= nil then
        return content_script_query.payloadJson
    end
    return content_script_query
end

function StartDowngrade(contentScriptQuery, payloadJson)
    local deny = license_guard()
    if deny then return deny end
    local ok, res = pcall(downgrade.start, downgrade_payload(contentScriptQuery, payloadJson))
    if not ok then return json_err(res) end
    return json_ok(res)
end

function GetDowngradeStatus(contentScriptQuery, payloadJson)
    local ok, res = pcall(downgrade.get_status, downgrade_payload(contentScriptQuery, payloadJson))
    if not ok then return json_err(res) end
    return json_ok(res)
end

function GetDowngradeVersions(contentScriptQuery, payloadJson)
    local ok, res = pcall(downgrade.get_versions, downgrade_payload(contentScriptQuery, payloadJson))
    if not ok then return json_err(res) end
    return json_ok(res)
end

function CancelDowngrade(contentScriptQuery, payloadJson)
    local ok, res = pcall(downgrade.cancel, downgrade_payload(contentScriptQuery, payloadJson))
    if not ok then return json_err(res) end
    return json_ok(res)
end

function GetDowngradeClientAction(contentScriptQuery)
    local ok, res = pcall(downgrade.get_client_action)
    if not ok then return json_err(res) end
    return json_ok(res)
end

function ReportDowngradeClientEvent(contentScriptQuery, payloadJson)
    local ok, res = pcall(downgrade.report_client_event, downgrade_payload(contentScriptQuery, payloadJson))
    if not ok then return json_err(res) end
    return json_ok(res)
end

function GetPluginDir()
    return paths.get_plugin_dir() -- plain string, matches Python
end

function InitApis()
    local ok, res = pcall(api_manifest.init_apis)
    if not ok then return json_err(res) end
    return json_ok(res)
end

function GetInitApisMessage()
    local ok, res = pcall(api_manifest.get_init_apis_message)
    if not ok then return json_err(res) end
    return json_ok(res)
end

function FetchFreeApisNow()
    local ok, res = pcall(api_manifest.fetch_free_apis_now)
    if not ok then return json_err(res) end
    return json_ok(res)
end

function CheckForUpdatesNow()
    local ok, res = pcall(auto_update.check_for_updates_now)
    if not ok then
        logger.warn("CheckForUpdatesNow failed: " .. tostring(res))
        return json_err(res)
    end
    return json_ok(res)
end

function RestartSteam()
    local ok, success = pcall(auto_update.restart_steam)
    if ok and success then
        return json_ok({ success = true })
    end
    return json_ok({ success = false, error = "Failed to restart Steam" })
end

function HasLuaToolsForApp(appid)
    if type(appid) == "table" then appid = appid.appid end
    local ok, exists = pcall(steam_utils.has_lua_for_app, tonumber(appid))
    if not ok then return json_err(exists) end
    return json_ok({ success = true, exists = exists == true })
end

function StartAddViaLuaTools(appid)
    local deny = license_guard()
    if deny then return deny end
    if type(appid) == "table" then appid = appid.appid end
    local ok, res = pcall(downloads.start_add_via_luatools, tonumber(appid))
    if not ok then return json_err(res) end
    return json_ok(res)
end

function GetActivationChecks(appid)
    if type(appid) == "table" then appid = appid.appid end
    local ok, res = pcall(downloads.get_activation_checks, tonumber(appid))
    if not ok then return json_err(res) end
    return json_ok(res)
end

function GetLicenseStatus()
    local ok, reason = license.is_active()
    return json_ok({ success = true, active = ok, reason = reason,
                     hwid = license.hwid(), hasKey = license.current_key() ~= "" })
end

function GetAddViaLuaToolsStatus(appid)
    if type(appid) == "table" then appid = appid.appid end
    local ok, res = pcall(downloads.get_add_status, tonumber(appid))
    if not ok then return json_err(res) end
    return json_ok(res)
end

function GetApiList()
    local ok, res = pcall(api_manifest.get_api_list)
    if not ok then return json_err(res) end
    return json_ok(res)
end

function AddCustomApi(api_key, contentScriptQuery, name, url)
    -- JS passes: { api_key, contentScriptQuery, name, url }
    -- Reconstruct the payload object for api_manifest
    local payload = {
        name = tostring(name or ""),
        url = tostring(url or ""),
        api_key = tostring(api_key or "")
    }
    local ok, res = pcall(api_manifest.add_custom_api, payload)
    if not ok then return json_err(res) end
    return json_ok(res)
end

function GetAllApis()
    local ok, res = pcall(api_manifest.get_all_apis)
    if not ok then return json_err(res) end
    return json_ok(res)
end

function ToggleApi(params, contentScriptQuery)
    local apiName = params
    if type(params) == "table" then apiName = params.apiName or params.name end
    local ok, res = pcall(api_manifest.toggle_api, tostring(apiName or ""))
    if not ok then return json_err(res) end
    return json_ok(res)
end

function RemoveApi(params, contentScriptQuery)
    local apiName = params
    if type(params) == "table" then apiName = params.apiName or params.name end
    local ok, res = pcall(api_manifest.remove_api, tostring(apiName or ""))
    if not ok then return json_err(res) end
    return json_ok(res)
end

function RenameApi(arg1, arg2, arg3)
    local old_name, new_name
    if type(arg1) == "table" then
        new_name = arg1.new_name
        old_name = arg1.old_name or arg1.apiName or arg1.name
    elseif arg3 ~= nil then
        -- JS passes { old_name, new_name, contentScriptQuery } -> alphabetical: (contentScriptQuery, new_name, old_name)
        new_name = arg2
        old_name = arg3
    else
        old_name = arg1
        new_name = arg2
    end
    local ok, res = pcall(api_manifest.rename_api, tostring(old_name or ""), tostring(new_name or ""))
    if not ok then return json_err(res) end
    return json_ok(res)
end

function ReorderApis(params, contentScriptQuery)
    local names = params
    if type(params) == "table" and params.apiNames then
        names = params.apiNames
    end
    -- Millennium's Lua bridge doesn't deep-deserialize nested JSON arrays/objects
    if type(names) == "string" then
        names = utils.strip_bom(names)
        if utils.looks_like_json(names) then
            local ok, parsed = pcall(cjson.decode, names)
            if ok and type(parsed) == "table" then
                names = parsed
            end
        end
    end
    if type(names) ~= "table" then
        return json_ok({ success = false, error = "Invalid argument, got type: " .. type(names) })
    end
    local ok, res = pcall(api_manifest.set_api_order, names)
    if not ok then return json_err(res) end
    return json_ok(res)
end

function CancelAddViaLuaTools(appid)
    -- No-op cancel stub; download is synchronous in Lua
    return json_ok({ success = true })
end

function CheckApisForApp(appid)
    if type(appid) == "table" then appid = appid.appid end
    local ok, res = pcall(downloads.check_apis_for_app, tonumber(appid))
    if not ok then return json_err(res) end

    -- Ensure empty arrays encode as [] and not {}
    if res and type(res.results) == "table" and #res.results == 0 then
        local success_json = res.success and "true" or "false"
        local nb_json = res.networkBlocked and "true" or "false"
        return '{"success":' .. success_json .. ',"results":[],"networkBlocked":' .. nb_json .. '}'
    end

    return json_ok(res)
end

function GetMorrenusStats(api_key, contentScriptQuery, force_refresh)
    if type(api_key) == "table" then
        force_refresh = api_key.force_refresh
        api_key = api_key.api_key
    end
    api_key = tostring(api_key or ""):gsub("%s+", "")
    if api_key == "" then return json_err("api_key required") end
    if api_key:find("[^%w_%-]") then return json_err("invalid api_key format") end
    local endpoint = "https://hubcapmanifest.com/api/v1/user/stats?api_key=" .. api_key
    local ok, resp = pcall(http_client.get, endpoint, { timeout = 10 })
    if ok and resp and resp.status == 200 and type(resp.body) == "string" and utils.looks_like_json(resp.body) then
        return resp.body -- already JSON string
    end
    return json_err("request failed")
end

function StartAddViaLuaToolsFromUrl(apiName, appid, contentScriptQuery, url)
    local deny = license_guard()
    if deny then return deny end
    -- Millennium's IPC bridge sorts JS object keys alphabetically and passes their values as positional arguments.
    -- The JS passes: { apiName: ..., appid: ..., contentScriptQuery: "", url: ... }
    -- So the Lua signature MUST be (apiName, appid, contentScriptQuery, url)

    logger.log("StartAddViaLuaToolsFromUrl CALLED: appid=" ..
    tostring(appid) .. ", url=" .. tostring(url) .. ", apiName=" .. tostring(apiName))

    local ok, res = pcall(downloads.start_add_via_luatools_from_url, appid, url, apiName)
    if not ok then
        logger.warn("StartAddViaLuaToolsFromUrl CRASHED inside pcall: " .. tostring(res))
        return json_err(res)
    end

    return json_ok(res)
end

local _ICON_DATA_URL_CACHE = nil

local function _base64_encode_lua(data)
    local b = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
    local out = {}
    local len = #data
    for i = 1, len, 3 do
        local c1, c2, c3 = data:byte(i, i + 2)
        local n = c1 * 65536 + (c2 or 0) * 256 + (c3 or 0)
        local b1 = math.floor(n / 262144) % 64 + 1
        local b2 = math.floor(n / 4096) % 64 + 1
        local b3 = math.floor(n / 64) % 64 + 1
        local b4 = n % 64 + 1
        out[#out + 1] = b:sub(b1, b1)
        out[#out + 1] = b:sub(b2, b2)
        out[#out + 1] = c2 and b:sub(b3, b3) or "="
        out[#out + 1] = c3 and b:sub(b4, b4) or "="
    end
    return table.concat(out)
end

function GetIconDataUrl()
    if _ICON_DATA_URL_CACHE then
        return json_ok({ success = true, dataUrl = _ICON_DATA_URL_CACHE })
    end
    local icon_path = fs.join(paths.get_plugin_dir(), "public", "luatools-icon.png")
    if not fs.exists(icon_path) then
        return json_ok({ success = false, error = "icon not found" })
    end
    local ok_read, content = pcall(m_utils.read_file, icon_path)
    if not ok_read or type(content) ~= "string" or content == "" then
        return json_ok({ success = false, error = "icon read failed" })
    end
    local b64 = ""
    if type(m_utils.base64_encode) == "function" then
        local ok_enc, encoded = pcall(m_utils.base64_encode, content)
        if ok_enc and type(encoded) == "string" then b64 = encoded end
    end
    if b64 == "" then
        b64 = _base64_encode_lua(content)
    end
    if b64 == "" then
        return json_ok({ success = false, error = "icon encode failed" })
    end
    _ICON_DATA_URL_CACHE = "data:image/png;base64," .. b64
    return json_ok({ success = true, dataUrl = _ICON_DATA_URL_CACHE })
end

function GetGamesDatabase()
    local ok, res = pcall(function()
        local db_path = paths.backend_path("data/applist.json")
        if fs.exists(db_path) then
            local data = utils.read_json(db_path)
            return { success = true, apps = data.apps or data or {} }
        end
        return { success = true, apps = {} }
    end)
    if not ok then return json_err(res) end
    return json_ok(res)
end

function ReadLoadedApps()
    local ok, res = pcall(function()
        local log_path = paths.backend_path("loadedappids.txt")
        local apps = {}
        if fs.exists(log_path) then
            local text = utils.read_text(log_path)
            for line in (text .. "\n"):gmatch("([^\n]*)\n") do
                local appid = tonumber(line:match("^%s*(%d+)%s*$"))
                if appid then table.insert(apps, appid) end
            end
        end
        return { success = true, apps = apps }
    end)
    if not ok then return json_err(res) end
    return json_ok(res)
end

function DismissLoadedApps()
    local ok, err = pcall(function()
        local log_path = paths.backend_path("loadedappids.txt")
        if fs.exists(log_path) then
            m_utils.write_file(log_path, "")
        end
    end)
    if not ok then return json_err(err) end
    return json_ok({ success = true })
end

function DeleteLuaToolsForApp(appid)
    if type(appid) == "table" then appid = appid.appid end
    appid = tonumber(appid)
    if not appid or appid < 1 or appid ~= math.floor(appid) then
        return json_err("Invalid appid")
    end
    pcall(downloads.clear_app_state, appid)
    local base = steam_utils.detect_steam_install_path()
    local target_dir = fs.join(base, "config", "stplug-in")
    local depot_cache = fs.join(base, "depotcache")
    local candidates = {
        fs.join(target_dir, tostring(appid) .. ".lua"),
        fs.join(target_dir, tostring(appid) .. ".lua.disabled"),
    }
    local function collect_manifest_refs(path, out_set)
        if not fs.exists(path) then return end
        local ok_r, raw = pcall(m_utils.read_file, path)
        if not ok_r or type(raw) ~= "string" then return end
        local text = utils.strip_bom(raw):gsub("\r\n", "\n"):gsub("\r", "\n")
        for line in text:gmatch("[^\n]+") do
            local lower = line:lower()
            local depot, gid = lower:match('^%s*%-?%-?%s*setmanifestid%s*%(%s*(%d+)%s*,%s*["\'](%d+)["\']')
            if not depot then
                depot, gid = lower:match('^%s*%-?%-?%s*setmanifestid%s*%(%s*(%d+)%s*,%s*(%d+)%s*[,%)]')
            end
            if depot and gid then
                local dnum = tonumber(depot)
                if dnum and not (dnum >= 228980 and dnum <= 228990) then
                    out_set[depot .. "_" .. gid] = true
                end
            end
        end
    end
    local app_manifests = {}
    for _, p in ipairs(candidates) do
        collect_manifest_refs(p, app_manifests)
    end
    table.insert(candidates, fs.join(target_dir, tostring(appid) .. ".lua.tmp"))

    local deleted = {}
    local failed_paths = {}
    for _, p in ipairs(candidates) do
        if fs.exists(p) then
            pcall(fs.remove, p)
            if fs.exists(p) then
                table.insert(failed_paths, p)
            else
                table.insert(deleted, p)
            end
        end
    end
    if #failed_paths > 0 then
        logger.warn("DeleteLuaToolsForApp: failed to remove " .. table.concat(failed_paths, ", "))
        return json_ok({
            success = false,
            error = "Failed to remove: " .. table.concat(failed_paths, ", "),
            deleted = deleted,
            count = #deleted,
        })
    end

    local cleaned_manifests = 0
    if next(app_manifests) ~= nil then
        local still_referenced = {}
        local ok_list, entries = pcall(fs.list, target_dir)
        if ok_list and type(entries) == "table" then
            for _, entry in ipairs(entries) do
                local name = tostring(entry.name or "")
                if name:match("%.lua$") or name:match("%.lua%.disabled$") then
                    local fpath = entry.path or fs.join(target_dir, name)
                    collect_manifest_refs(fpath, still_referenced)
                end
            end
        end
        for key, _ in pairs(app_manifests) do
            if not still_referenced[key] then
                local mf_path = fs.join(depot_cache, key .. ".manifest")
                if fs.exists(mf_path) then
                    pcall(fs.remove, mf_path)
                    if not fs.exists(mf_path) then
                        cleaned_manifests = cleaned_manifests + 1
                    end
                end
            end
        end
    end

    if #deleted > 0 then
        pcall(downloads.mark_session_deleted, appid)
    end
    logger.log(string.format("DeleteLuaToolsForApp: appid=%d deleted=%d manifests_cleaned=%d", appid, #deleted, cleaned_manifests))
    return json_ok({
        success = true,
        deleted = deleted,
        count = #deleted,
        manifestsCleaned = cleaned_manifests,
        requiresRestartToReadd = (#deleted > 0),
    })
end

function CheckForFixes(appid)
    if type(appid) == "table" then appid = appid.appid end
    local ok, res = pcall(fixes.check_for_fixes, tonumber(appid))
    if not ok then return json_err(res) end
    return json_ok(res)
end

function ApplyGameFix(appid, contentScriptQuery, downloadUrl, fixType, gameName, installPath)
    local deny = license_guard()
    if deny then return deny end
    -- Millennium's IPC bridge sorts JS object keys alphabetically and passes their values as positional arguments.
    -- The JS passes: { appid, contentScriptQuery, downloadUrl, fixType, gameName, installPath }
    -- So the Lua signature MUST be (appid, contentScriptQuery, downloadUrl, fixType, gameName, installPath)

    local ok, res = pcall(fixes.apply_game_fix,
        tonumber(appid), tostring(downloadUrl or ""),
        tostring(installPath or ""), tostring(fixType or ""), tostring(gameName or ""))
    if not ok then
        logger.warn("ApplyGameFix CRASHED: " .. tostring(res))
        return json_err(res)
    end
    return json_ok(res)
end

function GetApplyFixStatus(appid)
    if type(appid) == "table" then appid = appid.appid end
    local ok, res = pcall(fixes.get_apply_status, tonumber(appid))
    if not ok then return json_err(res) end
    return json_ok(res)
end

function CancelApplyFix(appid)
    return json_ok({ success = true })
end

function UninstallFix(appid)
    if type(appid) == "table" then appid = appid.appid end
    if type(fixes.uninstall_fix) ~= "function" then
        return json_ok({ success = false, error = "Not yet implemented" })
    end
    local ok, res = pcall(fixes.uninstall_fix, tonumber(appid))
    if not ok then return json_err(res) end
    return json_ok(res)
end

function UnFixGame(appid, contentScriptQuery, arg3, arg4)
    local installPath, fixDate
    if type(appid) == "table" then
        installPath = appid.installPath; fixDate = appid.fixDate; appid = appid.appid
    elseif arg4 ~= nil then
        -- { appid, installPath, fixDate, contentScriptQuery } -> (appid, contentScriptQuery, fixDate, installPath)
        fixDate = arg3; installPath = arg4
    else
        installPath = arg3
    end
    -- Stub - unfix logic not yet ported
    return json_ok({ success = false, error = "Not yet implemented" })
end

function GetUnfixStatus(appid)
    return json_ok({ success = true, state = { status = "done" } })
end

function GetInstalledFixes()
    return json_ok({ success = true, fixes = {} })
end

function GetInstalledLuaScripts()
    local ok, res = pcall(function()
        local base = steam_utils.detect_steam_install_path()
        local target_dir = fs.join(base, "config", "stplug-in")
        local scripts = {}
        local ok2, files = pcall(fs.list, target_dir)
        if ok2 and files then
            for _, entry in ipairs(files) do
                local name = entry.name or ""
                if name:match("%.lua$") or name:match("%.lua%.disabled$") then
                    local aid = name:match("^(%d+)%.")
                    if aid then
                        table.insert(scripts, {
                            appid      = tonumber(aid),
                            gameName   = "Unknown Game (" .. aid .. ")",
                            filename   = name,
                            isDisabled = name:match("%.disabled$") ~= nil,
                            path       = entry.path or ""
                        })
                    end
                end
            end
        end
        return { success = true, scripts = scripts }
    end)
    if not ok then return json_err(res) end
    return json_ok(res)
end

function GetGameInstallPath(appid)
    if type(appid) == "table" then appid = appid.appid end
    local ok, res = pcall(steam_utils.get_game_install_path_response, tonumber(appid))
    if not ok then return json_err(res) end
    return json_ok(res)
end

function GetInstalledSteamGames(contentScriptQuery)
    local ok, res = pcall(steam_utils.list_installed_games)
    if not ok then return json_err(res) end
    return json_ok(res)
end

function OpenGameFolder(arg1, arg2)
    -- JS passes { path, contentScriptQuery } -> alphabetical: (contentScriptQuery, path)
    local path = arg2 ~= nil and arg2 or arg1
    if type(arg1) == "table" then path = arg1.path end
    local ok, success = pcall(steam_utils.open_game_folder, tostring(path or ""))
    if ok and success then
        return json_ok({ success = true })
    end
    return json_ok({ success = false, error = "Failed to open path" })
end

function OpenExternalUrl(arg1, arg2)
    -- JS passes { url, contentScriptQuery } -> alphabetical: (contentScriptQuery, url)
    local url = arg2 ~= nil and arg2 or arg1
    if type(arg1) == "table" then url = arg1.url end
    url = tostring(url or "")
    if not (url:sub(1, 7) == "http://" or url:sub(1, 8) == "https://") or url:find('["\r\n%s]') then
        return json_err("Invalid URL")
    end
    local is_win = (m_utils.getenv("OS") or ""):find("Windows") ~= nil
    if is_win then
        pcall(m_utils.exec, 'start "" "' .. url .. '"')
    else
        pcall(m_utils.exec, 'xdg-open "' .. url .. '"')
    end
    return json_ok({ success = true })
end

function OpenSteamApp(appid, contentScriptQuery, mode)
    -- JS passes { appid, contentScriptQuery, mode } -> alphabetical: (appid, contentScriptQuery, mode)
    local raw_appid = appid
    local raw_mode = mode
    if type(appid) == "table" then
        raw_appid = appid.appid
        raw_mode = appid.mode
    elseif raw_mode == nil and contentScriptQuery ~= nil then
        local second = tostring(contentScriptQuery):match("^%s*(.-)%s*$"):lower()
        if second == "details" or second == "install" or second == "library" then
            raw_mode = second
        end
    end

    local appid_str
    if type(raw_appid) == "number" then
        if raw_appid < 1 or raw_appid > 4294967295 or raw_appid ~= math.floor(raw_appid) then
            return json_err("Invalid AppID")
        end
        appid_str = string.format("%.0f", raw_appid)
    else
        appid_str = tostring(raw_appid or ""):match("^%s*(.-)%s*$")
        local numeric_appid = tonumber(appid_str)
        if not appid_str:match("^[1-9][0-9]*$") or not numeric_appid or numeric_appid > 4294967295 then
            return json_err("Invalid AppID")
        end
    end

    local mode_str = tostring(raw_mode ~= nil and raw_mode or "details"):match("^%s*(.-)%s*$"):lower()
    if mode_str == "" then mode_str = "details" end

    local steam_url
    if mode_str == "details" then
        steam_url = "steam://nav/games/details/" .. appid_str
    elseif mode_str == "install" then
        steam_url = "steam://install/" .. appid_str
    elseif mode_str == "library" then
        steam_url = "steam://open/games"
    else
        return json_err("Invalid mode")
    end

    if type(m_utils) ~= "table" or type(m_utils.exec) ~= "function" then
        return json_err("m_utils.exec unavailable")
    end

    local is_win = (m_utils.getenv("OS") or ""):find("Windows") ~= nil
    local ok, out
    if is_win then
        local cmd = 'start "" "' .. steam_url .. '"'
        local ok_dir, steam_dir = pcall(steam_utils.detect_steam_install_path)
        if ok_dir and type(steam_dir) == "string" and steam_dir ~= "" and not steam_dir:find('["\r\n]') then
            local steam_exe = fs.join(steam_dir, "steam.exe"):gsub("/", "\\")
            if fs.exists(steam_exe) and not steam_exe:find('["\r\n]') then
                cmd = 'start "" "' .. steam_exe .. '" -- "' .. steam_url .. '"'
            end
        end
        logger.log("OpenSteamApp: executing " .. steam_url)
        ok, out = pcall(m_utils.exec, cmd)
    else
        logger.log("OpenSteamApp: executing " .. steam_url)
        ok, out = pcall(m_utils.exec, 'xdg-open "' .. steam_url .. '"')
    end

    if not ok then
        logger.warn("OpenSteamApp failed: " .. tostring(out))
        return json_err("Failed to launch Steam protocol")
    end
    return json_ok({ success = true, url = steam_url, mode = mode_str })
end

function OpenResourceSite(appid, contentScriptQuery, site)
    if type(appid) == "table" then
        site = appid.site
        appid = appid.appid
    end
    site = tostring(site or "")
    local urls = {
        ["online-fix"] = "https://online-fix.me/",
        ["game3rb"] = "https://game3rb.com/category/games-online/",
    }
    local url = urls[site]
    if site == "steamdb" then
        appid = tonumber(appid)
        if not appid or appid < 1 or appid > 4294967295 or appid ~= math.floor(appid) then
            return json_err("Invalid Steam AppID")
        end
        url = "https://steamdb.info/app/" .. tostring(appid) .. "/"
    end
    if not url then
        return json_err("Unknown resource site")
    end

    local ok, output, status = pcall(
        m_utils.exec,
        'rundll32.exe url.dll,FileProtocolHandler "' .. url .. '"'
    )
    if not ok then
        logger.warn("OpenResourceSite failed: " .. tostring(output))
        return json_err("Could not open the external browser")
    end
    if status ~= nil and tonumber(status) ~= 0 then
        logger.warn("OpenResourceSite exited with status " .. tostring(status))
        return json_err("Could not open the external browser")
    end
    return json_ok({ success = true, site = site })
end

function GetSettingsConfig()
    local ok, payload = pcall(settings_manager.get_settings_payload)
    if not ok then
        logger.warn("GetSettingsConfig failed: " .. tostring(payload))
        return json_err(payload)
    end
    return json_ok({
        success       = true,
        pluginVersion = utils.get_plugin_version(),
        schemaVersion = payload.version,
        schema        = payload.schema or {},
        values        = payload.values or {},
        language      = payload.language,
        locales       = payload.locales or {},
        translations  = payload.translations or {}
    })
end

local function _scrub_secrets(text)
    local s = tostring(text or "")
    for _, field in ipairs({
        "morrenus_?api_?key",
        "license_?key",
        "auth_?key",
        "api_?key",
        "token",
        "key",
    }) do
        s = s:gsub("(" .. field:gsub("%a", function(c)
            return "[" .. c:upper() .. c:lower() .. "]"
        end) .. "%s*[:=]%s*)%S+", "%1[RED]")
    end
    s = s:gsub("([Aa][Kk]%-[%w%-]+)", "[ID-RED]")
    s = s:gsub("(%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x)", "[HWID-RED]")
    return s
end

local function _detect_bst_diagnostics(steam_dir)
    local dll_exists = false
    local dll_size = 0
    local loaders = {}
    local legacy_dlls = {}
    local toml_status = "missing"

    if steam_dir ~= "" then
        local dll_path = fs.join(steam_dir, "OpenSteamTool.dll")
        if fs.exists(dll_path) then
            dll_exists = true
            if type(fs.file_size) == "function" then
                local sz_ok, sz = pcall(fs.file_size, dll_path)
                if sz_ok and type(sz) == "number" then dll_size = sz end
            end
        end
        for _, name in ipairs({ "xinput1_4.dll", "dwmapi.dll" }) do
            if fs.exists(fs.join(steam_dir, name)) then
                table.insert(loaders, name)
            end
        end
        for _, name in ipairs({ "winmm.dll", "winmm_real.dll", "hid.dll" }) do
            if fs.exists(fs.join(steam_dir, name)) then
                table.insert(legacy_dlls, name)
            end
        end
        local toml_path = fs.join(steam_dir, "opensteamtool.toml")
        if fs.exists(toml_path) then
            local raw_toml = (m_utils.read_file(toml_path) or ""):gsub("\r\n", "\n"):gsub("\r", "\n")
            local active_lines = {}
            for line in raw_toml:gmatch("[^\n]+") do
                if not line:match("^%s*#") then
                    table.insert(active_lines, line:lower())
                end
            end
            local norm = table.concat(active_lines, "\n")
            if norm:find("stplug%-in", 1, false) then
                toml_status = "ok"
            elseif norm:find("scripts_dir", 1, true) then
                toml_status = "legacy_scripts_dir"
            else
                toml_status = "mismatch"
            end
        end
    end

    local has_loader = #loaders > 0
    local healthy = dll_exists and has_loader and (#legacy_dlls == 0)
        and (toml_status == "ok" or toml_status == "missing")
    return {
        dllExists = dll_exists,
        dllSize = dll_size,
        hasLoader = has_loader,
        loaders = (#loaders > 0) and loaders or "__EMPTY_ARRAY__",
        legacyDlls = (#legacy_dlls > 0) and legacy_dlls or "__EMPTY_ARRAY__",
        tomlStatus = toml_status,
        healthy = healthy,
    }, loaders, legacy_dlls
end

local function _detect_conflicting_plugins(steam_dir)
    local conflicts = {}
    if type(steam_dir) ~= "string" or steam_dir == "" then return conflicts end
    local plugins_dir = fs.join(steam_dir, "millennium", "plugins")
    if not fs.exists(plugins_dir) then return conflicts end
    local ok_list, entries = pcall(fs.list, plugins_dir)
    if not ok_list or type(entries) ~= "table" then return conflicts end
    for _, entry in ipairs(entries) do
        local name = type(entry) == "table" and tostring(entry.name or "") or ""
        if name ~= "" then
            local entry_path = entry.path or fs.join(plugins_dir, name)
            local is_dir = entry.is_directory
            if is_dir == nil and type(fs.is_directory) == "function" then
                local ok_d, d = pcall(fs.is_directory, entry_path)
                is_dir = ok_d and d == true
            end
            if is_dir ~= false then
                local lname = name:lower()
                if lname ~= "luatools" then
                    local matched = lname:find("ltsteamplugin", 1, true) ~= nil
                        or lname:find("luatools", 1, true) ~= nil
                    if not matched then
                        local pj_path = fs.join(plugins_dir, name, "plugin.json")
                        if fs.exists(pj_path) then
                            local ok_j, pj = pcall(utils.read_json, pj_path)
                            if ok_j and type(pj) == "table" then
                                local pn = tostring(pj.name or ""):lower()
                                local cn = tostring(pj.common_name or ""):lower()
                                if pn == "luatools"
                                    or cn:find("luatools", 1, true)
                                    or cn:find("akram", 1, true) then
                                    matched = true
                                end
                            end
                        end
                    end
                    if matched then
                        table.insert(conflicts, name)
                    end
                end
            end
        end
    end
    table.sort(conflicts)
    return conflicts
end

local function _has_vcredist_dlls(dir)
    if type(dir) ~= "string" or dir == "" then return false end
    return fs.exists(fs.join(dir, "vcruntime140.dll"))
        and fs.exists(fs.join(dir, "msvcp140.dll"))
end

local function _detect_vcredist()
    local x64_ok, x86_ok = true, true
    if m_utils.getenv("OS") == "Windows_NT" then
        local sys_root = m_utils.getenv("SystemRoot") or m_utils.getenv("windir") or "C:\\Windows"
        local is_64 = ((m_utils.getenv("PROCESSOR_ARCHITEW6432") or "") ~= "")
            or fs.exists(fs.join(sys_root, "SysWOW64"))
            or fs.exists(fs.join(sys_root, "Sysnative", "kernel32.dll"))
        if is_64 then
            local sys64 = fs.exists(fs.join(sys_root, "Sysnative", "kernel32.dll"))
                and fs.join(sys_root, "Sysnative")
                or fs.join(sys_root, "System32")
            local sys32 = fs.join(sys_root, "SysWOW64")
            x64_ok = _has_vcredist_dlls(sys64)
            x86_ok = _has_vcredist_dlls(sys32)
        else
            x64_ok = true
            x86_ok = _has_vcredist_dlls(fs.join(sys_root, "System32"))
        end
    end
    return {
        x64 = x64_ok,
        x86 = x86_ok,
        healthy = (x64_ok and x86_ok),
    }
end

local function _count_stale_temp_dl()
    local temp_dir = paths.backend_path("temp_dl")
    if not fs.exists(temp_dir) then return 0 end
    local ok_list, entries = pcall(fs.list, temp_dir)
    if not ok_list or type(entries) ~= "table" then return 0 end
    local now = os.time()
    local stale = 0
    for _, entry in ipairs(entries) do
        local name = tostring(entry.name or "")
        local lname = name:lower()
        local is_dl_artifact = lname:match("_state%.json$")
            or lname:match("_job%.txt$")
            or lname:match("_err%.log$")
            or lname:match("%.zip$")
            or lname:match("^extracted_")
        if is_dl_artifact then
            local ts = entry.path and fs.last_write_time(entry.path) or nil
            if lname:match("_state%.json$") or type(ts) ~= "number" or (now - ts) > 180 then
                stale = stale + 1
            end
        end
    end
    return stale
end

local function _safe_arr(t)
    return (type(t) == "table" and #t > 0) and t or "__EMPTY_ARRAY__"
end

local function _encode_with_empty_arrays(payload)
    local encoded = json_ok(payload)
    return encoded:gsub('"__EMPTY_ARRAY__"', '[]')
end

function GetDiagnosticsSummary()
    local ok, payload = pcall(function()
        local plugin_ver = utils.get_plugin_version()
        local ok_mv, mv = pcall(millennium.version)
        local mill_ver = ok_mv and tostring(mv or "") or "unknown"
        local steam_dir = steam_utils.detect_steam_install_path() or ""

        local lic_ok, lic_reason = license.is_active()
        local raw_hw = license.hwid()
        local hwid_hint = ""
        if type(raw_hw) == "string" and #raw_hw >= 4 and raw_hw ~= "UNKNOWN" then
            hwid_hint = "****-****-****-" .. raw_hw:sub(-4)
        end
        local lic_err = license.last_error()

        local bst, loaders, legacy_dlls = _detect_bst_diagnostics(steam_dir)
        local conflicts = _detect_conflicting_plugins(steam_dir)
        local vc = _detect_vcredist()
        local stale_count = _count_stale_temp_dl()

        local doc_ok, doc = pcall(doctor.quick_audit, steam_dir)
        if not doc_ok or type(doc) ~= "table" then
            doc = {
                writable = { stplugin = false, depotcache = false },
                luas = { total = 0, pinned = 0, unpinned = 0, syntaxErrorCount = 0, syntaxErrors = {} },
                brokenApps = {},
                healthy = false,
            }
        end
        local broken_ids = {}
        for _, b in ipairs(doc.brokenApps or {}) do
            broken_ids[#broken_ids + 1] = tostring(b.appid)
        end
        local doc_json = {
            writable = doc.writable,
            luas = {
                total = doc.luas and doc.luas.total or 0,
                pinned = doc.luas and doc.luas.pinned or 0,
                unpinned = doc.luas and doc.luas.unpinned or 0,
                syntaxErrorCount = doc.luas and doc.luas.syntaxErrorCount or 0,
                syntaxErrors = _safe_arr(doc.luas and doc.luas.syntaxErrors),
            },
            brokenApps = _safe_arr(doc.brokenApps),
            healthy = doc.healthy == true,
        }

        local summary_lines = {
            string.format("Plugin: Akram's v%s | Millennium: %s", plugin_ver, mill_ver),
            string.format("Steam: %s", steam_dir ~= "" and steam_dir or "NOT_FOUND"),
            string.format("License: active=%s reason=%s%s hwid=%s",
                tostring(lic_ok), tostring(lic_reason),
                lic_err ~= "" and (" err=" .. lic_err) or "",
                hwid_hint ~= "" and hwid_hint or "UNKNOWN"),
            string.format("BST: dll=%s (%dB) loaders=[%s] legacy=[%s] toml=%s healthy=%s",
                tostring(bst.dllExists), bst.dllSize,
                table.concat(loaders, ","), table.concat(legacy_dlls, ","),
                bst.tomlStatus, tostring(bst.healthy)),
            string.format("Env: vcredist(x64=%s,x86=%s) conflicts=[%s]",
                tostring(vc.x64), tostring(vc.x86), table.concat(conflicts, ",")),
            string.format("TempDL stale artifacts: %d", stale_count),
            string.format("Doctor: write(st=%s,dc=%s) luas(total=%d,pin=%d,unpin=%d,synErr=%d) accessDenied=[%s]",
                tostring(doc_json.writable and doc_json.writable.stplugin),
                tostring(doc_json.writable and doc_json.writable.depotcache),
                doc_json.luas.total, doc_json.luas.pinned, doc_json.luas.unpinned, doc_json.luas.syntaxErrorCount,
                table.concat(broken_ids, ",")),
        }
        local summary_text = _scrub_secrets(table.concat(summary_lines, "\n"))

        return {
            success = true,
            pluginVersion = plugin_ver,
            millenniumVersion = mill_ver,
            steamPath = steam_dir,
            license = {
                active = lic_ok == true,
                reason = tostring(lic_reason or ""),
                hasKey = license.current_key() ~= "",
                hwidHint = hwid_hint,
            },
            betterSteamTools = bst,
            vcRedist = vc,
            conflictingPlugins = _safe_arr(conflicts),
            tempDlStaleCount = stale_count,
            doctor = doc_json,
            summaryText = summary_text,
        }
    end)
    if not ok then
        logger.warn("GetDiagnosticsSummary failed: " .. tostring(payload))
        return json_err(payload)
    end
    return _encode_with_empty_arrays(payload)
end

function RunSystemDoctor()
    local ok, payload = pcall(function()
        local steam_dir = steam_utils.detect_steam_install_path() or ""
        local res = doctor.run_full_doctor(steam_dir)
        local plugin_ver = utils.get_plugin_version()
        local ok_mv, mv = pcall(millennium.version)
        local mill_ver = ok_mv and tostring(mv or "") or "unknown"
        local bst, loaders, legacy_dlls = _detect_bst_diagnostics(steam_dir)
        local conflicts = _detect_conflicting_plugins(steam_dir)
        local vc = _detect_vcredist()
        local stale_count = _count_stale_temp_dl()
        local lic_ok, lic_reason = license.is_active()
        local raw_hw = license.hwid()
        local hwid_hint = ""
        if type(raw_hw) == "string" and #raw_hw >= 4 and raw_hw ~= "UNKNOWN" then
            hwid_hint = "****-****-****-" .. raw_hw:sub(-4)
        end

        local header_lines = {
            string.format("Plugin: Akram's v%s | Millennium: %s", plugin_ver, mill_ver),
            string.format("Steam: %s", steam_dir ~= "" and steam_dir or "NOT_FOUND"),
            string.format("License: active=%s reason=%s hwid=%s",
                tostring(lic_ok), tostring(lic_reason), hwid_hint ~= "" and hwid_hint or "UNKNOWN"),
            string.format("BST: dll=%s (%dB) loaders=[%s] legacy=[%s] toml=%s healthy=%s",
                tostring(bst.dllExists), bst.dllSize,
                table.concat(loaders, ","), table.concat(legacy_dlls, ","),
                bst.tomlStatus, tostring(bst.healthy)),
            string.format("Env: vcredist(x64=%s,x86=%s) conflicts=[%s] tempDlStale=%d",
                tostring(vc.x64), tostring(vc.x86), table.concat(conflicts, ","), stale_count),
            tostring(res.summaryText or ""),
        }
        local combined_summary = _scrub_secrets(table.concat(header_lines, "\n"))

        local audit_src = res.audit or {}
        local luas_src = audit_src.luas or {}
        return {
            success = true,
            pluginVersion = plugin_ver,
            millenniumVersion = mill_ver,
            verdict = tostring(res.verdict or "ok"),
            audit = {
                writable = audit_src.writable or { stplugin = false, depotcache = false },
                luas = {
                    total = luas_src.total or 0,
                    pinned = luas_src.pinned or 0,
                    unpinned = luas_src.unpinned or 0,
                    syntaxErrorCount = luas_src.syntaxErrorCount or 0,
                    syntaxErrors = _safe_arr(luas_src.syntaxErrors),
                },
                brokenApps = _safe_arr(audit_src.brokenApps),
                healthy = audit_src.healthy == true,
            },
            proxy = res.proxy or { enabled = false, server = "", autoConfigUrl = "" },
            vpnProcesses = _safe_arr(res.vpnProcesses),
            disk = res.disk or { drive = "", freeGb = -1, lowDisk = false },
            hosts = _safe_arr(res.hosts),
            unreachableHosts = _safe_arr(res.unreachableHosts),
            clock = res.clock or { warn = false, sourceHost = "" },
            summaryText = combined_summary,
        }
    end)
    if not ok then
        logger.warn("RunSystemDoctor failed: " .. tostring(payload))
        return json_err(payload)
    end
    return _encode_with_empty_arrays(payload)
end

function PinBrokenApps(appids, contentScriptQuery)
    local deny = license_guard()
    if deny then return deny end

    local ok, payload = pcall(function()
        local raw = appids
        if type(appids) == "table" and appids.appids ~= nil then
            raw = appids.appids
        end
        local list = {}
        if type(raw) == "string" then
            local clean = utils.strip_bom(raw)
            if utils.looks_like_json(clean) then
                local ok_j, decoded = pcall(cjson.decode, clean)
                if ok_j and type(decoded) == "table" then
                    list = decoded
                end
            else
                for id in clean:gmatch("%d+") do
                    list[#list + 1] = id
                end
            end
        elseif type(raw) == "table" then
            list = raw
        end
        local steam_dir = steam_utils.detect_steam_install_path() or ""
        local res = doctor.pin_broken_apps(steam_dir, list)
        return {
            success = res.success == true,
            error = res.error,
            fixed = _safe_arr(res.fixed),
            skipped = _safe_arr(res.skipped),
            backupDir = res.backupDir or "",
        }
    end)
    if not ok then
        logger.warn("PinBrokenApps failed: " .. tostring(payload))
        return json_err(payload)
    end
    return _encode_with_empty_arrays(payload)
end

function GetThemes()
    local themes_json_path = fs.join(paths.get_plugin_dir(), "public", "themes", "themes.json")
    local themes_array = {}

    if fs.exists(themes_json_path) then
        local text = utils.strip_bom(utils.read_text(themes_json_path))
        if utils.looks_like_json(text) then
            local success, data = pcall(cjson.decode, text)
            if success and type(data) == "table" then
                themes_array = data
            else
                logger.warn("GetThemes failed to decode themes.json")
            end
        else
            logger.warn("GetThemes: themes.json is not valid JSON")
        end
    else
        logger.warn("GetThemes: themes.json not found")
    end

    return json_ok({ success = true, themes = themes_array })
end

function ApplySettingsChanges(changes)
    -- Millennium may pass the argument as a JSON string rather than a decoded table.
    -- Mirror the Python version's parsing logic exactly.
    local payload = nil

    if type(changes) == "string" and changes ~= "" then
        changes = utils.strip_bom(changes)
        if not utils.looks_like_json(changes) then
            logger.warn("ApplySettingsChanges: changes string is not JSON")
            return json_err("Invalid JSON payload")
        end
        -- Try to decode the JSON string
        local ok, decoded = pcall(cjson.decode, changes)
        if not ok then
            logger.warn("ApplySettingsChanges: failed to parse changes string")
            return json_err("Invalid JSON payload")
        end
        -- Unwrap nested wrappers the JS bridge sometimes adds
        if type(decoded) == "table" and decoded.changes then
            payload = decoded.changes
        elseif type(decoded) == "table" and type(decoded.changesJson) == "string" then
            local inner_json = utils.strip_bom(decoded.changesJson)
            if not utils.looks_like_json(inner_json) then return json_err("Invalid JSON payload") end
            local ok2, inner = pcall(cjson.decode, inner_json)
            if ok2 then payload = inner else return json_err("Invalid JSON payload") end
        else
            payload = decoded
        end
    elseif type(changes) == "table" then
        -- Already a decoded table – handle wrapper keys
        if changes.changes then
            payload = changes.changes
        elseif type(changes.changesJson) == "string" then
            local inner_json = utils.strip_bom(changes.changesJson)
            if not utils.looks_like_json(inner_json) then return json_err("Invalid JSON payload") end
            local ok2, inner = pcall(cjson.decode, inner_json)
            if ok2 then payload = inner else return json_err("Invalid JSON payload") end
        else
            payload = changes
        end
    else
        payload = {}
    end

    if payload == nil then payload = {} end

    if type(payload) ~= "table" then
        logger.warn("ApplySettingsChanges: payload is not a table: " .. tostring(payload))
        return json_err("Invalid payload format")
    end

    logger.log("ApplySettingsChanges payload: " .. (pcall(cjson.encode, payload) and cjson.encode(payload) or "?"))

    local ok, res = pcall(settings_manager.apply_settings_changes, payload)
    if not ok then
        logger.warn("ApplySettingsChanges failed: " .. tostring(res))
        return json_err(res)
    end
    return json_ok(res)
end

function GetAvailableLocales()
    local ok, locs = pcall(settings_manager.get_available_locales)
    if not ok then return json_err(locs) end
    return json_ok({ success = true, locales = locs })
end

function GetTranslations(arg1, arg2)
    -- JS passes { language, contentScriptQuery } -> alphabetical: (contentScriptQuery, language)
    local language = arg2 ~= nil and arg2 or arg1
    if type(arg1) == "table" then
        language = arg1.language or arg1.lang
    end
    language = tostring(language or "")
    if language == "" then language = locales_mod.DEFAULT_LOCALE end

    local ok, strings = pcall(function()
        return locales_mod.get_locale_manager():get_locale_strings(language)
    end)
    if not ok then
        logger.warn("GetTranslations failed: " .. tostring(strings))
        return json_err(strings)
    end

    -- Frontend expects: { success, strings:{...}, language, locales:[...] }
    local ok2, locs = pcall(settings_manager.get_available_locales)
    return json_ok({
        success  = true,
        strings  = strings or {},
        language = language,
        locales  = ok2 and locs or {}
    })
end

function GetAvailableThemes()
    return json_ok({ success = true, themes = {} })
end

-- ── Return lifecycle table ────────────────────────────────────────────────────

return {
    on_load            = on_load,
    on_unload          = on_unload,
    on_frontend_loaded = on_frontend_loaded,
}
