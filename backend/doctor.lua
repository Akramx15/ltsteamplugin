-- Akram's System Doctor backend module.
-- Diagnostics & offline build-pinning logic adapted from DeMoN288/LuaToolsDoctor (MIT License):
-- https://github.com/DeMoN288/LuaToolsDoctor

local m_utils     = require("utils")
local fs          = require("fs")
local cjson       = require("json")
local paths       = require("paths")
local utils       = require("plugin_utils")
local steam_utils = require("steam_utils")
local logger      = require("plugin_logger")

local doctor = {}

local LOG_TAIL_BYTES = 262144
local MAX_SYNTAX_ERRORS = 5

local function _trim(s)
    return tostring(s or ""):match("^%s*(.-)%s*$") or ""
end

local function _normalize_path_key(p)
    return tostring(p or ""):gsub("\\", "/"):gsub("/+", "/"):gsub("/$", ""):lower()
end

local function _read_tail(path, max_bytes)
    if type(path) ~= "string" or path == "" or not fs.exists(path) then
        return ""
    end
    if type(io) == "table" and type(io.open) == "function" then
        local ok_open, fh = pcall(io.open, path, "rb")
        if ok_open and fh then
            local sz = fh:seek("end") or 0
            if sz > max_bytes then
                fh:seek("set", sz - max_bytes)
            else
                fh:seek("set", 0)
            end
            local data = fh:read("*a") or ""
            fh:close()
            return data
        end
    end
    local raw = m_utils.read_file(path)
    if type(raw) ~= "string" then return "" end
    if #raw > max_bytes then
        return raw:sub(-max_bytes)
    end
    return raw
end

local function _quoted_scalar(text, key)
    if type(text) ~= "string" or type(key) ~= "string" then return nil end
    local token = '"' .. key .. '"'
    local s, e = text:find(token, 1, true)
    if not s then return nil end
    local i = e + 1
    local len = #text
    while i <= len and text:sub(i, i):match("%s") do i = i + 1 end
    if text:sub(i, i) ~= '"' then return nil end
    i = i + 1
    local out = {}
    while i <= len do
        local ch = text:sub(i, i)
        if ch == '"' then
            return table.concat(out)
        elseif ch == "\\" and i < len then
            local nxt = text:sub(i + 1, i + 1)
            out[#out + 1] = nxt
            i = i + 2
        else
            out[#out + 1] = ch
            i = i + 1
        end
    end
    return nil
end

local function _get_library_roots(steam_dir)
    local roots, seen = {}, {}
    local function add(p)
        p = _trim(p)
        if p == "" then return end
        local k = _normalize_path_key(p)
        if k ~= "" and not seen[k] then
            seen[k] = true
            roots[#roots + 1] = p
        end
    end
    add(steam_dir)
    for _, rel in ipairs({
        fs.join(steam_dir, "steamapps", "libraryfolders.vdf"),
        fs.join(steam_dir, "config", "libraryfolders.vdf"),
    }) do
        if fs.exists(rel) then
            local content = m_utils.read_file(rel) or ""
            local pos = 1
            while pos <= #content do
                local ks, ke = content:find('"path"', pos, true)
                if not ks then break end
                local i = ke + 1
                while i <= #content and content:sub(i, i):match("%s") do i = i + 1 end
                if content:sub(i, i) == '"' then
                    i = i + 1
                    local buf = {}
                    while i <= #content do
                        local ch = content:sub(i, i)
                        if ch == '"' then
                            i = i + 1
                            break
                        elseif ch == "\\" and i < #content then
                            buf[#buf + 1] = content:sub(i + 1, i + 1)
                            i = i + 2
                        else
                            buf[#buf + 1] = ch
                            i = i + 1
                        end
                    end
                    add(table.concat(buf))
                end
                pos = math.max(ke + 1, i)
            end
        end
    end
    return roots
end

function doctor.check_dir_writable(dir)
    if type(dir) ~= "string" or dir == "" then return false end
    if not fs.exists(dir) then
        local ok_mk = pcall(fs.create_directories, dir)
        if not ok_mk or not fs.exists(dir) then return false end
    end
    local probe = fs.join(dir, ".akrams_doctor_probe_" .. tostring(os.time()))
    local ok_w, res_w = pcall(m_utils.write_file, probe, "ok")
    local exists_after = ok_w and res_w ~= false and fs.exists(probe)
    pcall(fs.remove, probe)
    return exists_after == true
end

function doctor.check_lua_syntax_simple(text)
    if type(text) ~= "string" then return true, "" end
    local clean = utils.strip_bom(text):gsub("\r\n", "\n"):gsub("\r", "\n")
    local parens = 0
    local line_no = 0
    for line in (clean .. "\n"):gmatch("([^\n]*)\n") do
        line_no = line_no + 1
        local in_str = false
        local quote = nil
        local i, n = 1, #line
        while i <= n do
            local ch = line:sub(i, i)
            if in_str then
                if ch == "\\" and i < n then
                    i = i + 2
                elseif ch == quote then
                    in_str = false
                    quote = nil
                    i = i + 1
                else
                    i = i + 1
                end
            else
                if ch == "-" and i < n and line:sub(i + 1, i + 1) == "-" then
                    break
                elseif ch == '"' or ch == "'" then
                    in_str = true
                    quote = ch
                    i = i + 1
                elseif ch == "(" then
                    parens = parens + 1
                    i = i + 1
                elseif ch == ")" then
                    parens = parens - 1
                    i = i + 1
                else
                    i = i + 1
                end
            end
        end
        if in_str then
            return false, "unclosed quote at line " .. tostring(line_no)
        end
        if parens < 0 then
            return false, "extra ')' at line " .. tostring(line_no)
        end
    end
    if parens ~= 0 then
        return false, "unbalanced parens (diff=" .. tostring(parens) .. ")"
    end
    return true, ""
end

function doctor.parse_installed_depots(acf_text)
    local out = {}
    if type(acf_text) ~= "string" or acf_text == "" then return out end
    local s, e = acf_text:find('"InstalledDepots"%s*{')
    if not s then return out end
    local open_pos = acf_text:find("{", s, true)
    if not open_pos then return out end
    local depth = 0
    local close_pos = nil
    for i = open_pos, #acf_text do
        local ch = acf_text:sub(i, i)
        if ch == "{" then
            depth = depth + 1
        elseif ch == "}" then
            depth = depth - 1
            if depth == 0 then
                close_pos = i
                break
            end
        end
    end
    if not close_pos then return out end
    local block = acf_text:sub(open_pos + 1, close_pos - 1)
    for depot_id, inner in block:gmatch('"(%d+)"%s*(%b{})') do
        local manifest = _quoted_scalar(inner, "manifest")
        local size = _quoted_scalar(inner, "size") or ""
        if manifest and manifest:match("^%d+$") then
            out[depot_id] = { manifest = manifest, size = size:match("^%d+$") and size or "" }
        end
    end
    return out
end

function doctor.find_app_manifest(steam_dir, appid)
    local aid = tostring(appid or "")
    if not aid:match("^%d+$") then return nil, nil end
    local ok_su, rec = pcall(steam_utils.get_game_install_path_response, aid)
    if ok_su and type(rec) == "table" and rec.success and type(rec.manifestPath) == "string" and fs.exists(rec.manifestPath) then
        local txt = m_utils.read_file(rec.manifestPath) or ""
        local name = (type(rec.name) == "string" and rec.name ~= "") and rec.name or _quoted_scalar(txt, "name") or ("App " .. aid)
        return rec.manifestPath, name, txt
    end
    if type(steam_dir) ~= "string" or steam_dir == "" then return nil, nil end
    for _, root in ipairs(_get_library_roots(steam_dir)) do
        local candidate = fs.join(root, "steamapps", "appmanifest_" .. aid .. ".acf")
        if fs.exists(candidate) then
            local txt = m_utils.read_file(candidate) or ""
            local name = _quoted_scalar(txt, "name") or ("App " .. aid)
            return candidate, name, txt
        end
    end
    return nil, nil
end

local function _check_can_pin(steam_dir, depot_cache, appid)
    local acf_path, app_name, acf_text = doctor.find_app_manifest(steam_dir, appid)
    if not acf_path then return false, app_name or ("App " .. tostring(appid)), 0 end
    local depots = doctor.parse_installed_depots(acf_text)
    local avail = 0
    for depot_id, info in pairs(depots) do
        local mf = fs.join(depot_cache, depot_id .. "_" .. info.manifest .. ".manifest")
        if fs.exists(mf) then
            avail = avail + 1
        end
    end
    return avail > 0, app_name or ("App " .. tostring(appid)), avail
end

function doctor.scan_content_logs(steam_dir, deep)
    local broken = {}
    if type(steam_dir) ~= "string" or steam_dir == "" then return broken end
    local plug_dir = fs.join(steam_dir, "config", "stplug-in")
    local depot_cache = fs.join(steam_dir, "depotcache")
    local log_cur = fs.join(steam_dir, "logs", "content_log.txt")
    local log_prev = fs.join(steam_dir, "logs", "content_log.previous.txt")

    local files = {}
    if deep and fs.exists(log_prev) then
        files[#files + 1] = { path = log_prev, cur = false }
    end
    if fs.exists(log_cur) then
        files[#files + 1] = { path = log_cur, cur = true }
    end

    local seen = {}
    for _, item in ipairs(files) do
        local raw = _read_tail(item.path, LOG_TAIL_BYTES)
        if raw ~= "" then
            local text = raw:gsub("\r\n", "\n"):gsub("\r", "\n")
            local start_pos = 1
            if item.cur or not deep then
                local last_marker = nil
                local s = 1
                while true do
                    local ms = text:find("] Client version:", s, true)
                    if not ms then break end
                    last_marker = ms
                    s = ms + 1
                end
                if last_marker then start_pos = last_marker end
            end
            local slice = text:sub(start_pos)
            for line in slice:gmatch("[^\n]+") do
                local appid = line:match("BYldRequestDepotManifest%(App:%s*(%d+),.*Failed to get manifest request code")
                if appid and not seen[appid] then
                    seen[appid] = true
                    local lua_path = fs.join(plug_dir, appid .. ".lua")
                    if fs.exists(lua_path) then
                        local can_pin, app_name, avail = _check_can_pin(steam_dir, depot_cache, appid)
                        broken[#broken + 1] = {
                            appid = appid,
                            name = app_name,
                            canPin = can_pin,
                            availableManifests = avail,
                        }
                    end
                end
            end
        end
    end
    table.sort(broken, function(a, b) return tonumber(a.appid) < tonumber(b.appid) end)
    return broken
end

function doctor.quick_audit(steam_dir)
    if type(steam_dir) ~= "string" or steam_dir == "" then
        return {
            writable = { stplugin = false, depotcache = false },
            luas = { total = 0, pinned = 0, unpinned = 0, syntaxErrorCount = 0, syntaxErrors = {} },
            brokenApps = {},
            healthy = false,
        }
    end
    local plug_dir = fs.join(steam_dir, "config", "stplug-in")
    local depot_cache = fs.join(steam_dir, "depotcache")
    local st_ok = doctor.check_dir_writable(plug_dir)
    local dc_ok = doctor.check_dir_writable(depot_cache)

    local total, pinned, unpinned, syn_count = 0, 0, 0, 0
    local syn_errors = {}
    if fs.exists(plug_dir) then
        local ok_l, entries = pcall(fs.list, plug_dir)
        if ok_l and type(entries) == "table" then
            for _, entry in ipairs(entries) do
                local name = tostring(entry.name or "")
                if not entry.is_directory and name:lower():match("%.lua$") then
                    total = total + 1
                    local fpath = entry.path or fs.join(plug_dir, name)
                    local raw = m_utils.read_file(fpath) or ""
                    local clean = utils.strip_bom(raw):gsub("\r\n", "\n"):gsub("\r", "\n")
                    local is_pinned = false
                    for line in clean:gmatch("[^\n]+") do
                        if line:match("^%s*setManifestid%s*%(") then
                            is_pinned = true
                            break
                        end
                    end
                    if is_pinned then
                        pinned = pinned + 1
                    else
                        unpinned = unpinned + 1
                    end
                    local syn_ok, syn_reason = doctor.check_lua_syntax_simple(clean)
                    if not syn_ok then
                        syn_count = syn_count + 1
                        if #syn_errors < MAX_SYNTAX_ERRORS then
                            syn_errors[#syn_errors + 1] = name .. ": " .. syn_reason
                        end
                    end
                end
            end
        end
    end

    local broken = doctor.scan_content_logs(steam_dir, false)
    local healthy = st_ok and dc_ok and (syn_count == 0) and (#broken == 0)
    return {
        writable = { stplugin = st_ok, depotcache = dc_ok },
        luas = {
            total = total,
            pinned = pinned,
            unpinned = unpinned,
            syntaxErrorCount = syn_count,
            syntaxErrors = syn_errors,
        },
        brokenApps = broken,
        healthy = healthy,
    }
end

local function _run_network_probe(steam_dir)
    if m_utils.getenv("OS") ~= "Windows_NT" then
        return nil
    end
    local script_path = fs.join(paths.get_plugin_dir(), "backend", "scripts", "doctor_probe.ps1")
    if not fs.exists(script_path) then
        return nil
    end
    local safe_steam = tostring(steam_dir or ""):gsub('["\r\n]', "")
    local cmd = string.format(
        'powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "%s" -SteamDir "%s"',
        script_path, safe_steam
    )
    local ok_exec, out = pcall(m_utils.exec, cmd)
    if not ok_exec or type(out) ~= "string" or out == "" then
        return nil
    end
    local clean = utils.strip_bom(out):gsub("\r\n", "\n"):gsub("\r", "\n")
    local json_line = nil
    for line in clean:gmatch("[^\n]+") do
        local t = _trim(line)
        if t:sub(1, 1) == "{" and utils.looks_like_json(t) then
            json_line = t
        end
    end
    if not json_line then return nil end
    local ok_d, parsed = pcall(cjson.decode, json_line)
    if ok_d and type(parsed) == "table" and parsed.success then
        return parsed
    end
    return nil
end

function doctor.run_full_doctor(steam_dir)
    local audit = doctor.quick_audit(steam_dir)
    local deep_broken = doctor.scan_content_logs(steam_dir, true)
    audit.brokenApps = deep_broken
    audit.healthy = audit.writable.stplugin and audit.writable.depotcache
        and audit.luas.syntaxErrorCount == 0 and (#deep_broken == 0)

    local probe = _run_network_probe(steam_dir)
    local unreachable = {}
    local vpn_procs = {}
    local proxy = { enabled = false, server = "", autoConfigUrl = "" }
    local disk = { drive = "", freeGb = -1, lowDisk = false }
    local clock = { skewMinutes = nil, warn = false, sourceHost = "" }
    local hosts = {}

    if type(probe) == "table" then
        if type(probe.proxy) == "table" then proxy = probe.proxy end
        if type(probe.vpnProcesses) == "table" then vpn_procs = probe.vpnProcesses end
        if type(probe.disk) == "table" then disk = probe.disk end
        if type(probe.hosts) == "table" then hosts = probe.hosts end
        if type(probe.unreachableHosts) == "table" then unreachable = probe.unreachableHosts end
        if type(probe.clock) == "table" then clock = probe.clock end
    end

    local verdict = "ok"
    if not audit.writable.stplugin or not audit.writable.depotcache then
        verdict = "permission_error"
    elseif #deep_broken > 0 then
        verdict = "access_denied"
    elseif disk.lowDisk then
        verdict = "low_disk"
    elseif #unreachable > 0 then
        verdict = "network_blocked"
    elseif clock.warn then
        verdict = "clock_skew"
    elseif audit.luas.syntaxErrorCount > 0 then
        verdict = "syntax_error"
    elseif proxy.enabled then
        verdict = "proxy_active"
    end

    local broken_ids = {}
    for _, b in ipairs(deep_broken) do
        broken_ids[#broken_ids + 1] = tostring(b.appid) .. (b.canPin and "(pin)" or "")
    end

    local lines = {
        string.format("Doctor Verdict: %s", verdict),
        string.format("Permissions: stplug-in=%s depotcache=%s",
            tostring(audit.writable.stplugin), tostring(audit.writable.depotcache)),
        string.format("Luas: total=%d pinned=%d unpinned=%d syntaxErrors=%d",
            audit.luas.total, audit.luas.pinned, audit.luas.unpinned, audit.luas.syntaxErrorCount),
        string.format("AccessDenied (deep): [%s]", table.concat(broken_ids, ",")),
        string.format("Disk: %s free=%.1fGB low=%s",
            tostring(disk.drive or ""), tonumber(disk.freeGb) or -1, tostring(disk.lowDisk == true)),
        string.format("Proxy: enabled=%s server=%s auto=%s",
            tostring(proxy.enabled == true), tostring(proxy.server or ""), tostring(proxy.autoConfigUrl or "")),
        string.format("VPN/DPI: [%s]", table.concat(vpn_procs, ",")),
        string.format("Hosts unreachable: [%s]", table.concat(unreachable, ",")),
        string.format("Clock skew: %s min (warn=%s)",
            clock.skewMinutes ~= nil and tostring(clock.skewMinutes) or "unknown",
            tostring(clock.warn == true)),
    }
    if #audit.luas.syntaxErrors > 0 then
        lines[#lines + 1] = "Lua syntax warnings: " .. table.concat(audit.luas.syntaxErrors, " | ")
    end

    return {
        success = true,
        verdict = verdict,
        audit = audit,
        proxy = proxy,
        vpnProcesses = vpn_procs,
        disk = disk,
        hosts = hosts,
        unreachableHosts = unreachable,
        clock = clock,
        summaryText = table.concat(lines, "\n"),
    }
end

local function _update_lua_set_manifest(lua_text, depot_id, manifest_id, size_str)
    local new_line = 'setManifestid(' .. depot_id .. ', "' .. manifest_id .. '"'
        .. (size_str ~= "" and (", " .. size_str) or "") .. ')'
    local lines = {}
    local norm = utils.strip_bom(lua_text):gsub("\r\n", "\n"):gsub("\r", "\n")
    for line in (norm .. "\n"):gmatch("([^\n]*)\n") do
        lines[#lines + 1] = line
    end
    if #lines > 0 and lines[#lines] == "" then table.remove(lines) end

    local replaced = false
    local add_idx = nil
    for i = 1, #lines do
        local line = lines[i]
        local c_indent, c_dep = line:match("^(%s*)%-%-%s*setManifestid%s*%(%s*(%d+)%s*,")
        if c_dep == depot_id then
            lines[i] = c_indent .. new_line
            replaced = true
            break
        end
        local a_indent, a_dep = line:match("^(%s*)setManifestid%s*%(%s*(%d+)%s*,")
        if a_dep == depot_id then
            lines[i] = a_indent .. new_line
            replaced = true
            break
        end
        local add_dep = line:match("^%s*addappid%s*%(%s*(%d+)%s*,")
        if not add_idx and add_dep == depot_id then
            add_idx = i
        end
    end

    if not replaced then
        if add_idx then
            table.insert(lines, add_idx + 1, new_line)
        else
            table.insert(lines, new_line)
        end
    end
    return table.concat(lines, "\n") .. "\n"
end

function doctor.pin_broken_apps(steam_dir, target_appids)
    if type(steam_dir) ~= "string" or steam_dir == "" then
        return { success = false, error = "Steam directory not found", fixed = {}, skipped = {} }
    end
    local plug_dir = fs.join(steam_dir, "config", "stplug-in")
    local depot_cache = fs.join(steam_dir, "depotcache")
    local backup_dir = paths.backend_path("data/doctor_backups")

    local appids = {}
    local seen = {}
    if type(target_appids) == "table" and #target_appids > 0 then
        for _, v in ipairs(target_appids) do
            local aid = _trim(v)
            if aid:match("^%d+$") and not seen[aid] then
                seen[aid] = true
                appids[#appids + 1] = aid
            end
        end
    else
        for _, item in ipairs(doctor.scan_content_logs(steam_dir, true)) do
            if not seen[item.appid] then
                seen[item.appid] = true
                appids[#appids + 1] = item.appid
            end
        end
    end

    local fixed = {}
    local skipped = {}
    local stamp = tostring(os.time())

    for _, aid in ipairs(appids) do
        local lua_path = fs.join(plug_dir, aid .. ".lua")
        if not fs.exists(lua_path) then
            skipped[#skipped + 1] = { appid = aid, reason = "missing_lua" }
        else
            local acf_path, app_name, acf_text = doctor.find_app_manifest(steam_dir, aid)
            if not acf_path then
                skipped[#skipped + 1] = { appid = aid, reason = "missing_appmanifest" }
            else
                local depots = doctor.parse_installed_depots(acf_text)
                local orig = utils.strip_bom(m_utils.read_file(lua_path) or "")
                local updated = orig
                local depot_keys = {}
                for k, _ in pairs(depots) do depot_keys[#depot_keys + 1] = k end
                table.sort(depot_keys, function(a, b) return tonumber(a) < tonumber(b) end)

                local pinned_count = 0
                for _, dep_id in ipairs(depot_keys) do
                    local info = depots[dep_id]
                    local mf = fs.join(depot_cache, dep_id .. "_" .. info.manifest .. ".manifest")
                    if fs.exists(mf) then
                        updated = _update_lua_set_manifest(updated, dep_id, info.manifest, info.size)
                        pinned_count = pinned_count + 1
                    end
                end

                if pinned_count == 0 then
                    skipped[#skipped + 1] = { appid = aid, reason = "no_cached_manifest" }
                elseif updated == orig then
                    fixed[#fixed + 1] = { appid = aid, name = app_name, depotsPinned = pinned_count, alreadyPinned = true }
                else
                    if not fs.exists(backup_dir) then
                        pcall(fs.create_directories, backup_dir)
                    end
                    local bak_path = fs.join(backup_dir, aid .. "_" .. stamp .. ".lua")
                    pcall(m_utils.write_file, bak_path, orig)
                    local ok_w = m_utils.write_file(lua_path, updated)
                    if ok_w then
                        logger.log("Doctor: pinned installed build for appid=" .. aid .. " (" .. tostring(pinned_count) .. " depots)")
                        fixed[#fixed + 1] = { appid = aid, name = app_name, depotsPinned = pinned_count }
                    else
                        skipped[#skipped + 1] = { appid = aid, reason = "write_failed" }
                    end
                end
            end
        end
    end

    return {
        success = true,
        fixed = fixed,
        skipped = skipped,
        backupDir = backup_dir,
    }
end

return doctor
