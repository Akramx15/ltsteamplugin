-- Machine-bound activation gate.
-- HWID = SHA256(lower(guid):lower(uuid):lower(drive serial)) -> first 16 hex, shown XXXX-XXXX-XXXX-XXXX.
-- key  = Crockford(HMAC-SHA256(SECRET, lower(hwid16))[0..10]) -- computed and checked by license.ps1,
-- because Lua has no SHA-256. One process spawn per distinct key, cached afterwards.
local license = {}

local m_utils = require("utils")
local paths   = require("paths")
local logger  = require("plugin_logger")

local _cache = {}

local function read_key()
    local ok, manager = pcall(require, "settings.manager")
    if not ok or not manager or not manager.get_license_key then return "" end
    return tostring(manager.get_license_key()):upper():gsub("%s", "")
end

local function run_ps(args)
    local script = paths.backend_path("license.ps1")
    local cmd = string.format('powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "%s" %s 2>&1', script, args)
    local out, status = m_utils.exec(cmd)
    if type(out) ~= "string" then return nil, status end
    return out, status
end

function license.last_error()
    return _cache.last_err or ""
end

function license.current_key()
    return read_key()
end

-- "9043-844F-B85C-3A31" for this machine, or "" when PowerShell failed.
function license.hwid()
    if _cache.hwid then return _cache.hwid end
    local out, status = run_ps("-PrintHwid")
    if out then
        local upper = out:upper()
        local hw = upper:match("HWID=(%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x)")
        if hw then
            _cache.hwid = hw
        else
            local err = upper:match("ERR=([%w_%-]+)")
            _cache.last_err = err or (out:find("ConstrainedLanguage", 1, true) and "CONSTRAINED_LANGUAGE") or ("PS_EXIT_" .. tostring(status or "?"))
            logger.warn("License HWID check failed: " .. tostring(_cache.last_err))
        end
    else
        _cache.last_err = "PS_EXEC_FAILED"
        logger.warn("License HWID PowerShell launch failed")
    end
    return _cache.hwid or ""
end

-- returns ok:boolean, reason:string
function license.is_active()
    local key = read_key()
    if key == "" then return false, "missing" end
    -- settings.json is user-writable and this string lands on a command line: charset gate first
    if #key < 16 or #key > 19 or not key:match("^[0-9A-Z%-]+$") then return false, "format" end
    if _cache[key] ~= nil then
        if _cache[key] then return true, "ok" end
        return false, "mismatch"
    end
    local out, status = run_ps(string.format('-Key "%s"', key))
    if not out then
        _cache.last_err = "PS_EXEC_FAILED"
        logger.warn("License verification PowerShell launch failed")
        return false, "error"
    end
    local upper = out:upper()
    if upper:find("RESULT=OK", 1, true) then
        _cache.last_err = ""
        _cache[key] = true
        return true, "ok"
    end
    if upper:find("RESULT=BAD", 1, true) then
        _cache.last_err = ""
        _cache[key] = false
        return false, "mismatch"
    end
    local err = upper:match("ERR=([%w_%-]+)")
    _cache.last_err = err or (out:find("ConstrainedLanguage", 1, true) and "CONSTRAINED_LANGUAGE") or ("PS_EXIT_" .. tostring(status or "?"))
    logger.warn("License verification error: " .. tostring(_cache.last_err))
    return false, "error"
end

return license
