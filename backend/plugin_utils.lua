local m_utils = require("utils")
local fs = require("fs")
local cjson = require("json")
local paths = require("paths")
local logger = require("plugin_logger")

local utils = {}

function utils.read_text(path)
    local content = m_utils.read_file(path)
    if content ~= nil then return content end

    -- Complete an interrupted journal commit.  `.pending` was fully written
    -- and verified before the old target moved to `.backup`, so prefer it.
    for _, recovery in ipairs({ tostring(path) .. ".pending", tostring(path) .. ".backup" }) do
        local recovered = m_utils.read_file(recovery)
        if recovered ~= nil then
            local moved = type(os) == "table" and type(os.rename) == "function" and os.rename(recovery, path)
            if not moved and type(fs.copy) == "function" then
                local ok, result = pcall(fs.copy, recovery, path, true)
                moved = ok and result ~= false
                if moved then pcall(fs.remove, recovery) end
            end
            if moved then return recovered end
        end
    end
    return ""
end

function utils.write_text(path, text)
    local ok, result = pcall(m_utils.write_file, path, text)
    if not ok then return false, tostring(result) end
    local verify_ok, written = pcall(m_utils.read_file, path)
    if not verify_ok or written ~= text then
        return false, "write verification failed"
    end
    return true
end

function utils.strip_bom(text)
    if type(text) == "string" and text:sub(1, 3) == "\239\187\191" then
        return text:sub(4)
    end
    return text
end

function utils.read_json(path)
    local content = utils.strip_bom(utils.read_text(path))
    if content == "" then return {} end
    if utils.looks_like_json(content) then
        local success, data = pcall(cjson.decode, content)
        if success then
            return data
        end
    end
    local backup_path = tostring(path) .. ".backup"
    local backup = utils.strip_bom(m_utils.read_file(backup_path))
    if backup and backup ~= "" and utils.looks_like_json(backup) then
        local backup_ok, backup_data = pcall(cjson.decode, backup)
        if backup_ok then
            pcall(fs.remove, path)
            local moved = type(os) == "table" and type(os.rename) == "function" and os.rename(backup_path, path)
            if not moved and type(fs.copy) == "function" then pcall(fs.copy, backup_path, path, true) end
            return backup_data
        end
    end
    return {}
end

-- Millennium 3.6.3's cjson binding raises through a native error path that leaves the
-- Lua state corrupted: the next RPC return crashes the host with 0xC0000005. Validate the
-- full RFC-8259 JSON token/grammar in pure Lua before ever calling cjson.decode.
local function _json_skip_ws(s, i, len)
    while i <= len do
        local b = s:byte(i)
        if b ~= 32 and b ~= 9 and b ~= 10 and b ~= 13 then break end
        i = i + 1
    end
    return i
end

local function _json_is_hex(b)
    return (b >= 48 and b <= 57) or (b >= 65 and b <= 70) or (b >= 97 and b <= 102)
end

local function _json_parse_string(s, i, len)
    if s:byte(i) ~= 34 then return nil end
    i = i + 1
    while i <= len do
        local b = s:byte(i)
        if b == 34 then
            return i + 1
        elseif b < 32 then
            return nil
        elseif b == 92 then
            i = i + 1
            if i > len then return nil end
            local esc = s:byte(i)
            if esc == 34 or esc == 92 or esc == 47 or esc == 98 or esc == 102
                or esc == 110 or esc == 114 or esc == 116 then
                i = i + 1
            elseif esc == 117 then
                if i + 4 > len then return nil end
                for k = 1, 4 do
                    if not _json_is_hex(s:byte(i + k)) then return nil end
                end
                i = i + 5
            else
                return nil
            end
        else
            i = i + 1
        end
    end
    return nil
end

local function _json_parse_number(s, i, len)
    if s:byte(i) == 45 then
        i = i + 1
        if i > len then return nil end
    end
    local d = s:byte(i)
    if not d then return nil end
    if d == 48 then
        i = i + 1
    elseif d >= 49 and d <= 57 then
        i = i + 1
        while i <= len do
            local nb = s:byte(i)
            if nb < 48 or nb > 57 then break end
            i = i + 1
        end
    else
        return nil
    end
    if i <= len and s:byte(i) == 46 then
        i = i + 1
        if i > len or s:byte(i) < 48 or s:byte(i) > 57 then return nil end
        while i <= len and s:byte(i) >= 48 and s:byte(i) <= 57 do i = i + 1 end
    end
    if i <= len and (s:byte(i) == 101 or s:byte(i) == 69) then
        i = i + 1
        if i <= len and (s:byte(i) == 43 or s:byte(i) == 45) then i = i + 1 end
        if i > len or s:byte(i) < 48 or s:byte(i) > 57 then return nil end
        while i <= len and s:byte(i) >= 48 and s:byte(i) <= 57 do i = i + 1 end
    end
    return i
end

local _json_parse_value

local function _json_parse_array(s, i, len, depth)
    if depth > 64 then return nil end
    i = _json_skip_ws(s, i + 1, len)
    if i > len then return nil end
    if s:byte(i) == 93 then return i + 1 end
    while true do
        i = _json_parse_value(s, i, len, depth + 1)
        if not i then return nil end
        i = _json_skip_ws(s, i, len)
        if i > len then return nil end
        local b = s:byte(i)
        if b == 93 then return i + 1 end
        if b ~= 44 then return nil end
        i = _json_skip_ws(s, i + 1, len)
        if i > len then return nil end
    end
end

local function _json_parse_object(s, i, len, depth)
    if depth > 64 then return nil end
    i = _json_skip_ws(s, i + 1, len)
    if i > len then return nil end
    if s:byte(i) == 125 then return i + 1 end
    while true do
        i = _json_parse_string(s, i, len)
        if not i then return nil end
        i = _json_skip_ws(s, i, len)
        if i > len or s:byte(i) ~= 58 then return nil end
        i = _json_skip_ws(s, i + 1, len)
        if i > len then return nil end
        i = _json_parse_value(s, i, len, depth + 1)
        if not i then return nil end
        i = _json_skip_ws(s, i, len)
        if i > len then return nil end
        local b = s:byte(i)
        if b == 125 then return i + 1 end
        if b ~= 44 then return nil end
        i = _json_skip_ws(s, i + 1, len)
        if i > len then return nil end
    end
end

_json_parse_value = function(s, i, len, depth)
    if i > len then return nil end
    local b = s:byte(i)
    if b == 123 then
        return _json_parse_object(s, i, len, depth)
    elseif b == 91 then
        return _json_parse_array(s, i, len, depth)
    elseif b == 34 then
        return _json_parse_string(s, i, len)
    elseif b == 116 and s:sub(i, i + 3) == "true" then
        return i + 4
    elseif b == 102 and s:sub(i, i + 4) == "false" then
        return i + 5
    elseif b == 110 and s:sub(i, i + 3) == "null" then
        return i + 4
    elseif b == 45 or (b >= 48 and b <= 57) then
        return _json_parse_number(s, i, len)
    end
    return nil
end

function utils.looks_like_json(text)
    if type(text) ~= "string" then return false end
    local s = utils.strip_bom(text)
    local len = #s
    local i = _json_skip_ws(s, 1, len)
    if i > len then return false end
    local b = s:byte(i)
    local next_i
    if b == 123 then
        next_i = _json_parse_object(s, i, len, 1)
    elseif b == 91 then
        next_i = _json_parse_array(s, i, len, 1)
    else
        return false
    end
    if not next_i then return false end
    next_i = _json_skip_ws(s, next_i, len)
    return next_i == len + 1
end

function utils.is_mock_json_token(json_mod, text, is_cache)
    if type(text) ~= "string" then return false end
    if is_cache then
        if not text:match("^ENCODED_CACHE_%d+$") then return false end
    else
        if not text:match("^[A-Z][A-Z0-9_]*$") then return false end
    end
    if type(json_mod) ~= "table" or type(json_mod.encode) ~= "function" then return false end
    local ok_enc, probe = pcall(json_mod.encode, {})
    return ok_enc and type(probe) == "string" and probe:match("^ENCODED_CACHE_%d+$") ~= nil
end

function utils.decode_json(text)
    if type(text) ~= "string" or text == "" then return {} end
    text = utils.strip_bom(text)
    if not utils.looks_like_json(text) then return {} end
    local success, data = pcall(cjson.decode, text)
    if success then return data else return {} end
end

function utils.encode_json(data)
    -- If it's the api_manifest table structure, use a custom strict formatter
    if type(data) == "table" and data.api_list and type(data.api_list) == "table" then
        local lines = {}
        table.insert(lines, '{"api_list": [')
        
        for i, api in ipairs(data.api_list) do
            table.insert(lines, '        {')
            -- Ensure "name" is always first
            table.insert(lines, '            "name": ' .. cjson.encode(api.name or "") .. ',')
            table.insert(lines, '            "url": ' .. cjson.encode(api.url or ""):gsub("\\/", "/") .. ',')
            table.insert(lines, '            "success_code": ' .. tostring(api.success_code or 200) .. ',')
            table.insert(lines, '            "unavailable_code": ' .. tostring(api.unavailable_code or 404) .. ',')
            if api.api_key ~= nil then
                table.insert(lines, '            "api_key": ' .. cjson.encode(tostring(api.api_key)) .. ',')
            end
            table.insert(lines, '            "enabled": ' .. tostring(api.enabled ~= false))
            
            if i == #data.api_list then
                table.insert(lines, '        }')
            else
                table.insert(lines, '        },')
            end
        end
        
        table.insert(lines, '    ]}')
        return table.concat(lines, "\n")
    end

    -- Fallback for all other normal JSON serializations
    local success, content = pcall(cjson.encode, data)
    if success then
        return content
    else 
        return "{}" 
    end
end

function utils.write_json(path, data)
    local success, content = pcall(cjson.encode, data)
    if not success then
        logger.warn("write_json failed to encode JSON for " .. tostring(path))
        return false
    end

    -- State files are used to recover interrupted downgrade jobs.  Never
    -- overwrite one in place: a Steam/plugin crash in the middle of a write
    -- would otherwise turn a recoverable job into invalid JSON.  Keep a very
    -- small journal next to the target and verify every filesystem operation.
    local pending = tostring(path) .. ".pending"
    local backup = tostring(path) .. ".backup"
    pcall(fs.remove, pending)

    local wrote, write_error = utils.write_text(pending, content)
    if not wrote then
        logger.warn("write_json failed to stage " .. tostring(path) .. ": " .. tostring(write_error))
        pcall(fs.remove, pending)
        return false
    end

    local had_target = fs.exists(path)
    if had_target then
        pcall(fs.remove, backup)
        local moved = type(os) == "table" and type(os.rename) == "function" and os.rename(path, backup)
        if not moved and type(fs.copy) == "function" then
            local copy_ok, copy_result = pcall(fs.copy, path, backup, true)
            moved = copy_ok and copy_result ~= false and fs.exists(backup)
            if moved then pcall(fs.remove, path) end
        end
        if not moved then
            logger.warn("write_json could not journal " .. tostring(path))
            pcall(fs.remove, pending)
            return false
        end
    end

    local installed = type(os) == "table" and type(os.rename) == "function" and os.rename(pending, path)
    if not installed and type(fs.copy) == "function" then
        local copy_ok, copy_result = pcall(fs.copy, pending, path, true)
        installed = copy_ok and copy_result ~= false and fs.exists(path)
        if installed then pcall(fs.remove, pending) end
    end

    local verify_ok, verify_content = pcall(m_utils.read_file, path)
    installed = installed and verify_ok and verify_content == content
    if not installed then
        pcall(fs.remove, path)
        if had_target and fs.exists(backup) then
            local restored = type(os) == "table" and type(os.rename) == "function" and os.rename(backup, path)
            if not restored and type(fs.copy) == "function" then
                pcall(fs.copy, backup, path, true)
            end
        end
        pcall(fs.remove, pending)
        logger.warn("write_json failed to commit " .. tostring(path))
        return false
    end

    pcall(fs.remove, backup)
    return true
end

function utils.count_apis(text)
    if not text or text == "" then return 0 end
    text = utils.strip_bom(text)
    if utils.looks_like_json(text) then
        local success, data = pcall(cjson.decode, text)
        if success and type(data) == "table" and type(data.api_list) == "table" then
            local count = 0
            for _ in pairs(data.api_list) do count = count + 1 end
            return count
        end
    end
    -- Fallback simple string match count for '"name"'
    local _, count = text:gsub('"name"', '"name"')
    return count
end

function utils.normalize_manifest_text(text)
    local content = utils.strip_bom(text or "")
    -- remove whitespace
    content = content:match("^%s*(.-)%s*$")
    if content == "" then return content end

    content = content:gsub(",%s*%]", "]")
    content = content:gsub(",%s*}%s*$", "}")

    if content:sub(1, 10) == '"api_list"' or content:sub(1, 10) == "'api_list'" or content:sub(1, 8) == "api_list" then
        if content:sub(1, 1) ~= "{" then
            content = "{" .. content
        end
        if content:sub(-1) ~= "}" then
            -- remove trailing commas
            content = content:gsub(",$", "") .. "}"
        end
    end

    if utils.looks_like_json(content) then
        local success = pcall(cjson.decode, content)
        if success then
            return content
        end
    end
    return text
end

function utils.parse_version(version)
    local parts = {}
    for part in string.gmatch(tostring(version), "%d+") do
        table.insert(parts, tonumber(part))
    end
    if #parts == 0 then return {0} end
    return parts
end

function utils.get_plugin_version()
    local plugin_json_path = fs.join(paths.get_plugin_dir(), "plugin.json")
    local data = utils.read_json(plugin_json_path)
    return tostring(data.version or "0")
end

function utils.ensure_temp_download_dir()
    local root = paths.backend_path("temp_dl")
    if not fs.exists(root) then
        fs.create_directories(root)
    end
    return root
end

function utils.read_clean_error_log(err_log_path)
    if type(err_log_path) ~= "string" or err_log_path == "" or not fs.exists(err_log_path) then
        return ""
    end
    local raw = m_utils.read_file(err_log_path)
    if type(raw) ~= "string" or raw == "" then return "" end
    local text = raw:gsub("\r\n", "\n"):gsub("\r", "\n")
    local best = ""
    local fallback = ""
    for line in text:gmatch("[^\n]+") do
        local clean = line:gsub("[%c]", " "):match("^%s*(.-)%s*$") or ""
        if clean ~= "" and not clean:match("^%% Total") and not clean:match("^Dload%s+Upload") then
            fallback = clean
            if clean:find("curl:", 1, true) or clean:find("tar", 1, true)
                or clean:lower():find("error") or clean:lower():find("failed") then
                best = clean
            end
        end
    end
    local picked = best ~= "" and best or fallback
    if #picked > 240 then picked = picked:sub(1, 237) .. "..." end
    return picked
end

function utils.format_downloader_error(stage, code, detail)
    local c = tonumber(code)
    local d = tostring(detail or "")
    local dl = d:lower()
    if stage == "extract" then
        return "extract_failed", "extract_failed: فشل فك ضغط الحزمة (tar " .. tostring(c or "?") .. ") — قد تكون الحزمة تالفة أو محجوبة"
    end
    if c == 6 then
        return "download_dns", "network: تعذّر الوصول إلى الخادم (DNS - curl 6). جرّب Cloudflare WARP أو تحقّق من الإنترنت"
    elseif c == 28 then
        return "download_timeout", "network: انتهت مهلة الاتصال بالمصدر (curl 28) — قد يكون المصدر محجوبًا أو بطيئًا"
    elseif c == 35 or c == 56 or c == 60 then
        return "download_tls_blocked", "network: تم قطع الاتصال المشفر SSL/TLS (curl " .. tostring(c) .. ") — غالبًا حجب مزود الإنترنت أو مكافح الفيروسات"
    elseif c == 23 or c == 26 then
        return "download_write", "write_failed: تعذّر حفظ ملف التنزيل على القرص (curl " .. tostring(c) .. ")"
    elseif c == 22 then
        if dl:find("404", 1, true) then
            return "download_http_404", "http_404: الملف غير موجود على هذا المصدر (404)"
        elseif dl:find("403", 1, true) or dl:find("401", 1, true) then
            return "download_http_403", "http_403: رفض المصدر الطلب أو تم حجبه (HTTP 403)"
        elseif dl:find("429", 1, true) then
            return "download_http_429", "http_429: تم تجاوز حد الطلبات مؤقتًا (HTTP 429)"
        end
        return "download_http", "http_error: أرجع المصدر خطأ HTTP أثناء التنزيل (curl 22)"
    elseif c ~= nil then
        return "download_failed", "download_failed: فشل التنزيل من المصدر (curl " .. tostring(c) .. ")"
    end
    return "download_failed", "فشل التنزيل أو فك الضغط من المصدر"
end

function utils.get_github_mirror_url(url)
    if type(url) ~= "string" then return nil end
    local owner, repo, branch = url:match("^https://codeload%.github%.com/([^/]+)/([^/]+)/zip/refs/heads/(.+)$")
    if owner and repo and branch then
        return "https://gh-proxy.org/https://github.com/" .. owner .. "/" .. repo .. "/archive/refs/heads/" .. branch .. ".zip"
    end
    if url:sub(1, 19) == "https://github.com/" or url:sub(1, 34) == "https://raw.githubusercontent.com/" then
        return "https://gh-proxy.org/" .. url
    end
    return nil
end

function utils.launch_downloader_job(job_prefix, url, dest_path, extract_dir, state_file)
    if type(url) ~= "string" or not (url:sub(1, 7) == "http://" or url:sub(1, 8) == "https://") or url:find('["\r\n]') then
        error("Invalid download URL")
    end
    for _, v in ipairs({ dest_path, extract_dir, state_file }) do
        if type(v) ~= "string" or v == "" or v:find('["\r\n]') then
            error("Unsafe downloader path")
        end
    end

    local dest_root = utils.ensure_temp_download_dir()
    local job_file = fs.join(dest_root, tostring(job_prefix) .. "_job.txt")
    local err_log = fs.join(dest_root, tostring(job_prefix) .. "_err.log")
    pcall(fs.remove, job_file)
    pcall(fs.remove, err_log)

    if m_utils.getenv("OS") == "Windows_NT" then
        local script_path = fs.join(paths.get_plugin_dir(), "backend", "scripts", "downloader.cmd")
        if not fs.exists(script_path) then
            error("Missing downloader.cmd helper")
        end
        local job_lines = { url, dest_path, extract_dir, state_file, err_log }
        local fallback_url = utils.get_github_mirror_url(url)
        if type(fallback_url) == "string" and fallback_url:sub(1, 8) == "https://" and not fallback_url:find('["\r\n]') then
            table.insert(job_lines, fallback_url)
        end
        local job_body = table.concat(job_lines, "\n") .. "\n"
        local wrote_job, werr = utils.write_text(job_file, job_body)
        if not wrote_job then
            error("Failed to write downloader job: " .. tostring(werr))
        end
        local cmd = string.format('cmd.exe /C start "Akram\'s Downloader" cmd.exe /S /C ""%s" "%s""', script_path, job_file)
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
    return job_file, err_log
end

return utils
