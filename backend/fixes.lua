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
    local dest_zip = fs.join(dest_root, "fix_" .. tostring(appid) .. ".zip")
    local state_file = fs.join(dest_root, "fix_" .. tostring(appid) .. "_state.json")

    if fs.exists(state_file) then
        local prev = utils.decode_json(m_utils.read_file(state_file) or "") or {}
        if (prev.status == "downloading" or prev.status == "extracting")
            and _state_file_age(state_file) < STALE_FIX_SECONDS then
            logger.log("LuaTools: fix apply already running for " .. tostring(appid) .. "; ignoring duplicate click")
            return { success = true, already = true }
        end
    end

    pcall(fs.remove, dest_zip)
    logger.log("LuaTools: Applying fix to " .. tostring(install_path))
    m_utils.write_file(state_file, '{"status": "downloading"}')

    local is_windows = m_utils.getenv("OS") == "Windows_NT"
    if is_windows then
        local cmd = string.format(
            'cmd.exe /C start "Akram\'s Downloader" cmd.exe /C "color 0B && echo Akram\'s is downloading the requested files... && echo Please keep this window open until it closes automatically. && echo. && (echo {"status": "downloading"} > "%s" && "%%SystemRoot%%/System32/curl.exe" -f -# -L -A "discord(dot)gg/luatools" "%s" -o "%s" && echo {"status": "extracting"} > "%s" && echo. && echo Extracting files... && "%%SystemRoot%%/System32/tar.exe" -xf "%s" -C "%s" && echo {"status": "extracted"} > "%s") || (echo. && echo ERROR: Download or extraction failed! && echo {"status": "failed"} > "%s" && "%%SystemRoot%%/System32/timeout.exe" /t 5)"',
            state_file, download_url, dest_zip, state_file, dest_zip, install_path, state_file, state_file
        )
        m_utils.exec(cmd)
    else
        local sh_path = fs.join(paths.get_plugin_dir(), "backend", "scripts", "downloader.sh")
        m_utils.exec('chmod +x "' .. sh_path .. '"')
        local cmd = string.format(
            'nohup bash "%s" "%s" "%s" "%s" "%s" > /dev/null 2>&1 &',
            sh_path, download_url, dest_zip, install_path, state_file
        )
        m_utils.exec(cmd)
    end

    return { success = true }
end

function fixes.get_apply_status(appid)
    appid = tonumber(appid)
    if not appid then return { success = false, error = "Invalid appid" } end

    local dest_root = utils.ensure_temp_download_dir()
    local state_file = fs.join(dest_root, "fix_" .. tostring(appid) .. "_state.json")
    local dest_zip = fs.join(dest_root, "fix_" .. tostring(appid) .. ".zip")

    if not fs.exists(state_file) then
        return { success = true, state = { status = "done" } }
    end

    local content = m_utils.read_file(state_file)
    if content and content ~= "" then
        if utils.looks_like_json(content) then
            local success, data = pcall(cjson.decode, content)
            if success and type(data) == "table" and data.status then
                if (data.status == "downloading" or data.status == "extracting")
                    and _state_file_age(state_file) > STALE_FIX_SECONDS then
                    pcall(fs.remove, state_file)
                    pcall(fs.remove, dest_zip)
                    return {
                        success = true,
                        state = {
                            status = "failed",
                            success = false,
                            errorCode = "timeout",
                            error = "انتهت مهلة تنزيل الإصلاح — أُغلقت النافذة أو تعذّر الاتصال",
                        },
                    }
                end
                if data.status == "extracted" then
                    data.status = "done"
                    pcall(fs.remove, state_file)
                    pcall(fs.remove, dest_zip)
                elseif data.status == "failed" then
                    pcall(fs.remove, state_file)
                    pcall(fs.remove, dest_zip)
                    data.error = data.error or "فشل تنزيل أو فك ضغط ملفات الإصلاح"
                end
                return { success = true, state = data }
            end
        elseif _state_file_age(state_file) > 5 then
            pcall(fs.remove, state_file)
            pcall(fs.remove, dest_zip)
            return { success = true, state = { status = "failed", error = "تعذّرت قراءة حالة تنزيل الإصلاح" } }
        end
    end

    if _state_file_age(state_file) > STALE_FIX_SECONDS then
        pcall(fs.remove, state_file)
        pcall(fs.remove, dest_zip)
        return { success = true, state = { status = "failed", error = "انتهت مهلة تنزيل الإصلاح" } }
    end

    return { success = true, state = { status = "downloading" } }
end

return fixes
