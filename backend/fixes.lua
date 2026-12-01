local m_utils = require("utils")
local fs = require("fs")
local http_client = require("http_client")
local logger = require("plugin_logger")
local utils = require("plugin_utils")
local paths = require("paths")
local cjson = require("json")

local fixes = {}

local FIXES_API_BASE = "https://lua.tools/api/denuvo/fixes?appid="
local FIXES_WEB_PAGE = "https://lua.tools/fixes"
local FIXES_CACHE_TTL_SECONDS = 600
local STALE_FIX_SECONDS = 180
local _FIXES_CACHE = {}
local FIX_STATE = {}

local function _set_fix_state(appid, state)
    FIX_STATE[appid] = state
end

local function _copy_fix_state(appid)
    local s = FIX_STATE[appid]
    if type(s) ~= "table" then return nil end
    local copy = {}
    for k, v in pairs(s) do copy[k] = v end
    return copy
end

local function _state_file_age(state_file)
    local ts = fs.last_write_time(state_file)
    if type(ts) ~= "number" then return math.huge end
    return os.time() - ts
end

local function _clone_fix_result(src)
    return {
        success = src.success,
        appid = src.appid,
        gameName = src.gameName,
        genericFix = {
            status = src.genericFix.status,
            available = src.genericFix.available,
            url = src.genericFix.url,
            requiresAuth = src.genericFix.requiresAuth,
        },
        onlineFix = {
            status = src.onlineFix.status,
            available = src.onlineFix.available,
            url = src.onlineFix.url,
            requiresAuth = src.onlineFix.requiresAuth,
        },
    }
end

function fixes.check_for_fixes(appid)
    appid = tonumber(appid)
    if not appid or appid < 1 or appid ~= math.floor(appid) then
        return { success = false, error = "Invalid appid" }
    end

    local now = os.time()
    local cached = _FIXES_CACHE[appid]
    if cached and (now - cached.at) < FIXES_CACHE_TTL_SECONDS then
        return _clone_fix_result(cached.result)
    end

    local result = {
        success = true,
        appid = appid,
        gameName = "Unknown Game (" .. tostring(appid) .. ")",
        genericFix = { status = 0, available = false },
        onlineFix = { status = 0, available = false },
    }

    local resp = http_client.get(FIXES_API_BASE .. tostring(appid), {
        headers = {
            ["Accept"] = "application/json",
            ["User-Agent"] = "discord(dot)gg/luatools",
        },
        timeout = 10,
    })

    if resp and resp.status == 200 and resp.body and utils.looks_like_json(resp.body) then
        local data = utils.decode_json(resp.body)
        if type(data) == "table" then
            if type(data.name) == "string" and data.name ~= "" then
                result.gameName = data.name
            end
            local has_generic = false
            local has_online = false
            for _, fix_item in ipairs(data.fixes or {}) do
                if type(fix_item) == "table" and fix_item.hasFix == true then
                    local is_online_fix = false
                    for _, tag in ipairs(fix_item.tags or {}) do
                        if type(tag) == "table" and tag.slug == "online-fix" then
                            is_online_fix = true
                            break
                        end
                    end
                    if is_online_fix then
                        has_online = true
                    else
                        has_generic = true
                    end
                end
            end

            if has_generic then
                result.genericFix.status = 200
                result.genericFix.available = true
                result.genericFix.requiresAuth = true
                result.genericFix.url = FIXES_WEB_PAGE
            else
                result.genericFix.status = 404
            end

            if has_online then
                result.onlineFix.status = 200
                result.onlineFix.available = true
                result.onlineFix.requiresAuth = true
                result.onlineFix.url = FIXES_WEB_PAGE
            else
                result.onlineFix.status = 404
            end
            _FIXES_CACHE[appid] = { at = now, result = _clone_fix_result(result) }
        end
    elseif resp and resp.status == 404 then
        result.genericFix.status = 404
        result.onlineFix.status = 404
        _FIXES_CACHE[appid] = { at = now, result = _clone_fix_result(result) }
    end

    return result
end

function fixes.apply_game_fix(appid, download_url, install_path, fix_type, game_name)
    appid = tonumber(appid)
    if not appid or appid < 1 or appid ~= math.floor(appid) then
        return { success = false, error = "Invalid appid" }
    end

    download_url = tostring(download_url or "")
    install_path = tostring(install_path or "")
    if download_url == "" or not (download_url:sub(1, 7) == "http://" or download_url:sub(1, 8) == "https://") then
        return { success = false, error = "Invalid download URL" }
    end
    if download_url:find('["\r\n]') then
        return { success = false, error = "Unsafe characters in download URL" }
    end
    if download_url:find("^https?://files%.luatools%.work/")
        or download_url:find("^https?://lua%.tools/fixes")
        or download_url:find("^https?://lua%.tools/api/denuvo/download") then
        return {
            success = false,
            error = "هذا الإصلاح يتطلب تسجيل الدخول عبر موقع https://lua.tools/fixes أو تطبيق LuaTools الرسمي",
        }
    end
    if install_path == "" or install_path:find('["\r\n]') or not fs.exists(install_path) or not fs.is_directory(install_path) then
        return { success = false, error = "menu.error.noInstall" }
    end

    local dest_root = utils.ensure_temp_download_dir()
    local prefix = "fix_" .. tostring(appid)
    local dest_zip = fs.join(dest_root, prefix .. ".zip")
    local state_file = fs.join(dest_root, prefix .. "_state.json")
    local job_file = fs.join(dest_root, prefix .. "_job.txt")
    local err_log = fs.join(dest_root, prefix .. "_err.log")

    if fs.exists(state_file) then
        local prev = utils.decode_json(m_utils.read_file(state_file) or "") or {}
        if (prev.status == "downloading" or prev.status == "extracting")
            and _state_file_age(state_file) < STALE_FIX_SECONDS then
            logger.log("LuaTools: fix apply already running for " .. tostring(appid) .. "; ignoring duplicate click")
            return { success = true, already = true }
        end
    end

    pcall(fs.remove, dest_zip)
    pcall(fs.remove, job_file)
    pcall(fs.remove, err_log)
    logger.log("LuaTools: Applying fix to " .. tostring(install_path))
    m_utils.write_file(state_file, '{"status":"downloading"}')
    _set_fix_state(appid, { status = "downloading" })

    local ok_launch, launch_err = pcall(
        utils.launch_downloader_job,
        prefix, download_url, dest_zip, install_path, state_file
    )
    if not ok_launch then
        pcall(fs.remove, state_file)
        pcall(fs.remove, job_file)
        pcall(fs.remove, err_log)
        local msg = tostring(launch_err)
        _set_fix_state(appid, { status = "failed", success = false, error = msg })
        return { success = false, error = msg }
    end

    return { success = true }
end

function fixes.get_apply_status(appid)
    appid = tonumber(appid)
    if not appid then return { success = false, error = "Invalid appid" } end

    local dest_root = utils.ensure_temp_download_dir()
    local prefix = "fix_" .. tostring(appid)
    local state_file = fs.join(dest_root, prefix .. "_state.json")
    local dest_zip = fs.join(dest_root, prefix .. ".zip")
    local job_file = fs.join(dest_root, prefix .. "_job.txt")
    local err_log = fs.join(dest_root, prefix .. "_err.log")

    local function cleanup_fix_temps()
        pcall(fs.remove, state_file)
        pcall(fs.remove, dest_zip)
        pcall(fs.remove, job_file)
        pcall(fs.remove, err_log)
    end

    if not fs.exists(state_file) then
        local prev = _copy_fix_state(appid)
        if prev then
            if prev.status == "downloading" or prev.status == "extracting" then
                cleanup_fix_temps()
                local lost = {
                    status = "failed",
                    success = false,
                    errorCode = "missing_state",
                    error = "تعذّرت متابعة حالة تنزيل الإصلاح — فُقد ملف الحالة",
                }
                _set_fix_state(appid, lost)
                return { success = true, state = lost }
            end
            return { success = true, state = prev }
        end
        return { success = true, state = { status = "done" } }
    end

    local content = utils.strip_bom(m_utils.read_file(state_file) or "")
    if content ~= "" then
        if utils.looks_like_json(content) then
            local success, data = pcall(cjson.decode, content)
            if success and type(data) == "table" and data.status then
                if (data.status == "downloading" or data.status == "extracting")
                    and _state_file_age(state_file) > STALE_FIX_SECONDS then
                    cleanup_fix_temps()
                    local stale = {
                        status = "failed",
                        success = false,
                        errorCode = "timeout",
                        error = "انتهت مهلة تنزيل الإصلاح — أُغلقت النافذة أو تعذّر الاتصال",
                    }
                    _set_fix_state(appid, stale)
                    return { success = true, state = stale }
                end
                if data.status == "extracted" then
                    data.status = "done"
                    data.success = true
                    cleanup_fix_temps()
                    _set_fix_state(appid, { status = "done", success = true })
                elseif data.status == "failed" then
                    local err_detail = utils.read_clean_error_log(err_log)
                    logger.warn(string.format(
                        "LuaTools: Fix failed appid=%s stage=%s code=%s detail=%s",
                        tostring(appid), tostring(data.stage or "unknown"), tostring(data.code or "?"), err_detail
                    ))
                    local err_code, err_msg = utils.format_downloader_error(data.stage, data.code, err_detail)
                    if type(data.error) == "string" and data.error ~= "" then
                        err_msg = data.error
                    end
                    cleanup_fix_temps()
                    data.errorCode = err_code
                    data.error = err_msg
                    data.success = false
                    _set_fix_state(appid, { status = "failed", success = false, errorCode = err_code, error = err_msg })
                else
                    _set_fix_state(appid, { status = data.status, error = data.error })
                end
                return { success = true, state = data }
            end
        elseif _state_file_age(state_file) > 5 then
            cleanup_fix_temps()
            local corrupt = { status = "failed", success = false, error = "تعذّرت قراءة حالة تنزيل الإصلاح" }
            _set_fix_state(appid, corrupt)
            return { success = true, state = corrupt }
        end
    end

    if _state_file_age(state_file) > STALE_FIX_SECONDS then
        cleanup_fix_temps()
        local expired = { status = "failed", success = false, errorCode = "timeout", error = "انتهت مهلة تنزيل الإصلاح" }
        _set_fix_state(appid, expired)
        return { success = true, state = expired }
    end

    return { success = true, state = { status = "downloading" } }
end

return fixes
