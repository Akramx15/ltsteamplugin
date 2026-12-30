local m_utils = require("utils")
local fs = require("fs")
local config = require("config")
local http_client = require("http_client")
local logger = require("plugin_logger")
local utils = require("plugin_utils")
local paths = require("paths")

local api_manifest = {}

local _APIS_INIT_DONE = false
local _INIT_APIS_LAST_MESSAGE = ""
local API_SYNC_STAMP_FILE = "api_sync_last_check.txt"

local function clone_api_entry(src)
    local item = {
        name = tostring(src.name or "Unknown"),
        url = tostring(src.url or ""),
        success_code = tonumber(src.success_code) or 200,
        unavailable_code = tonumber(src.unavailable_code) or 404,
        enabled = src.enabled ~= false,
    }
    if src.api_key ~= nil then
        item.api_key = tostring(src.api_key)
    end
    return item
end

function api_manifest.fetch_remote_manifest()
    local urls = {
        config.API_MANIFEST_URL,
        config.API_MANIFEST_PROXY_URL,
        config.API_MANIFEST_MIRROR_URL,
        config.API_MANIFEST_MIRROR2_URL,
        config.API_MANIFEST_MIRROR3_URL,
    }
    for _, url in ipairs(urls) do
        if type(url) == "string" and url ~= "" then
            local ok_req, resp = pcall(http_client.get, url, { timeout = 6 })
            if ok_req and resp and tonumber(resp.status) == 200 and type(resp.body) == "string" and resp.body ~= "" then
                local normalized = utils.normalize_manifest_text(resp.body)
                local clean = utils.strip_bom(normalized ~= "" and normalized or resp.body)
                if utils.looks_like_json(clean) then
                    local data = utils.decode_json(clean)
                    if type(data) == "table" and type(data.api_list) == "table" and #data.api_list > 0 then
                        logger.log("ApiManifest: Fetched remote api.json (" .. tostring(#data.api_list) .. " entries) from " .. url)
                        return data, clean
                    end
                end
            end
        end
    end
    return nil
end

local function _api_entries_equal(a, b)
    if type(a) ~= "table" or type(b) ~= "table" then return false end
    local key_a = a.api_key ~= nil and tostring(a.api_key) or nil
    local key_b = b.api_key ~= nil and tostring(b.api_key) or nil
    return tostring(a.name or "Unknown") == tostring(b.name or "Unknown")
        and tostring(a.url or "") == tostring(b.url or "")
        and (tonumber(a.success_code) or 200) == (tonumber(b.success_code) or 200)
        and (tonumber(a.unavailable_code) or 404) == (tonumber(b.unavailable_code) or 404)
        and key_a == key_b
        and (a.enabled ~= false) == (b.enabled ~= false)
end

function api_manifest.merge_remote_apis(local_data, remote_data)
    local out = { api_list = {} }
    local local_list = (type(local_data) == "table" and type(local_data.api_list) == "table") and local_data.api_list or {}
    local remote_list = (type(remote_data) == "table" and type(remote_data.api_list) == "table") and remote_data.api_list or {}

    local remote_keys = {}
    for _, r in ipairs(remote_list) do
        if type(r) == "table" and type(r.name) == "string" and r.name ~= "" then
            remote_keys[r.name:lower()] = true
        end
    end

    local local_by_key = {}
    local seen_custom = {}
    for _, item in ipairs(local_list) do
        if type(item) == "table" and type(item.name) == "string" and item.name ~= "" then
            local key = item.name:lower()
            if not local_by_key[key] then
                local_by_key[key] = item
            end
            if not remote_keys[key] and not seen_custom[key] then
                seen_custom[key] = true
                table.insert(out.api_list, clone_api_entry(item))
            end
        end
    end

    local seen_remote = {}
    for _, r in ipairs(remote_list) do
        if type(r) == "table" and type(r.name) == "string" and r.name ~= "" then
            local key = r.name:lower()
            if not seen_remote[key] then
                seen_remote[key] = true
                local local_match = local_by_key[key]
                if local_match then
                    local merged_item = clone_api_entry(local_match)
                    local r_url = tostring(r.url or "")
                    if r_url ~= "" then merged_item.url = r_url end
                    local r_ok = tonumber(r.success_code)
                    if r_ok then merged_item.success_code = r_ok end
                    local r_unavail = tonumber(r.unavailable_code)
                    if r_unavail then merged_item.unavailable_code = r_unavail end
                    if r.api_key ~= nil and merged_item.api_key == nil then
                        merged_item.api_key = tostring(r.api_key)
                    end
                    table.insert(out.api_list, merged_item)
                else
                    table.insert(out.api_list, clone_api_entry(r))
                end
            end
        end
    end

    local changed = (#out.api_list ~= #local_list)
    if not changed then
        for i = 1, #out.api_list do
            if not _api_entries_equal(out.api_list[i], local_list[i]) then
                changed = true
                break
            end
        end
    end

    return out, changed
end

function api_manifest.init_apis()
    logger.log("InitApis: invoked")
    if _APIS_INIT_DONE then
        logger.log("InitApis: already completed this session, skipping")
        return { success = true, message = _INIT_APIS_LAST_MESSAGE }
    end

    local api_json_path = paths.backend_path(config.API_JSON_FILE)
    local sync_stamp_path = paths.backend_path(API_SYNC_STAMP_FILE)
    local message = ""

    if fs.exists(api_json_path) then
        logger.log("InitApis: Local file exists -> " .. api_json_path)
        local last_sync = tonumber(m_utils.read_file(sync_stamp_path) or "") or 0
        local interval = tonumber(config.API_SYNC_INTERVAL_SECONDS) or (6 * 60 * 60)
        if os.time() - last_sync >= interval then
            local remote_data = api_manifest.fetch_remote_manifest()
            if remote_data then
                local local_data = utils.read_json(api_json_path)
                local merged, changed = api_manifest.merge_remote_apis(local_data, remote_data)
                if changed and type(merged.api_list) == "table" and #merged.api_list > 0 then
                    local formatted = utils.normalize_manifest_text(utils.encode_json(merged))
                    utils.write_text(api_json_path, formatted)
                    logger.log("InitApis: Merged remote api.json (" .. tostring(#merged.api_list) .. " entries)")
                end
                pcall(m_utils.write_file, sync_stamp_path, tostring(os.time()))
            else
                logger.warn("InitApis: Remote api.json sync failed (fail-open, keeping local api.json)")
            end
        end
    else
        logger.log("InitApis: Local file not found -> " .. api_json_path)
        local remote_data, raw_normalized = api_manifest.fetch_remote_manifest()
        if remote_data and raw_normalized then
            local formatted = utils.normalize_manifest_text(utils.encode_json(remote_data))
            utils.write_text(api_json_path, formatted)
            local count = #remote_data.api_list
            message = "No API's Configured, Loaded " .. tostring(count) .. " Free Ones :D"
            logger.log("InitApis: Wrote new api.json with " .. tostring(count) .. " entries")
            pcall(m_utils.write_file, sync_stamp_path, tostring(os.time()))
        else
            message = "No API's Configured and failed to load free ones"
            logger.warn("InitApis: Manifest empty, nothing written")
        end
    end

    _APIS_INIT_DONE = true
    _INIT_APIS_LAST_MESSAGE = message
    logger.log("InitApis: completed message=" .. tostring(message))
    return { success = true, message = message }
end

function api_manifest.get_init_apis_message()
    logger.log("InitApis: GetInitApisMessage invoked")
    local msg = _INIT_APIS_LAST_MESSAGE or ""
    if msg ~= "" then
        logger.log("InitApis: delivering queued message -> " .. msg)
    end
    _INIT_APIS_LAST_MESSAGE = ""
    return { success = true, message = msg }
end

function api_manifest.store_last_message(message)
    _INIT_APIS_LAST_MESSAGE = message or ""
end

function api_manifest.fetch_free_apis_now()
    logger.log("LuaTools: FetchFreeApisNow invoked")
    local remote_data = api_manifest.fetch_remote_manifest()
    if not remote_data or type(remote_data.api_list) ~= "table" or #remote_data.api_list == 0 then
        logger.warn("LuaTools: All remote api.json URLs failed")
        return { success = false, error = "All manifest URLs failed" }
    end

    local api_json_path = paths.backend_path(config.API_JSON_FILE)
    local local_data = fs.exists(api_json_path) and utils.read_json(api_json_path) or { api_list = {} }
    local merged = api_manifest.merge_remote_apis(local_data, remote_data)
    local formatted = utils.normalize_manifest_text(utils.encode_json(merged))
    utils.write_text(api_json_path, formatted)
    pcall(m_utils.write_file, paths.backend_path(API_SYNC_STAMP_FILE), tostring(os.time()))

    return { success = true, count = #merged.api_list }
end

function api_manifest.load_api_manifest()
    local path = paths.backend_path(config.API_JSON_FILE)
    local text = utils.read_text(path)

    local normalized = utils.normalize_manifest_text(text)
    if normalized and normalized ~= text and normalized ~= "" then
        utils.write_text(path, normalized)
        logger.log("LuaTools: Normalized api.json")
        text = normalized
    end

    local data = utils.read_json(path)
    local apis = {}
    if data and type(data.api_list) == "table" then
        for _, api in ipairs(data.api_list) do
            if api.enabled then
                table.insert(apis, api)
            end
        end
    end
    return apis
end

function api_manifest.add_custom_api(payload)
    if not payload or type(payload.name) ~= "string" or type(payload.url) ~= "string" then
        return { success = false, error = "Invalid payload: name and url are required" }
    end

    local path = paths.backend_path(config.API_JSON_FILE)
    local text = ""
    if fs.exists(path) then
        text = utils.read_text(path)
    end

    local data = { api_list = {} }
    if text ~= "" then
        local ok, parsed = pcall(utils.decode_json, text)
        if ok and type(parsed) == "table" and type(parsed.api_list) == "table" then
            data = parsed
        end
    end

    local new_api = {
        name = payload.name,
        url = payload.url,
        success_code = payload.success_code or 200,
        unavailable_code = payload.unavailable_code or 404,
        enabled = true
    }
    
    if payload.api_key and payload.api_key ~= "" then
        new_api.api_key = payload.api_key
    end

    table.insert(data.api_list, new_api)

    local new_text = utils.encode_json(data)
    local formatted = utils.normalize_manifest_text(new_text)
    utils.write_text(path, formatted)
    
    logger.log("LuaTools: Added custom API: " .. payload.name)
    return { success = true }
end

function api_manifest.get_api_list()
    local success, apis = pcall(api_manifest.load_api_manifest)
    if not success then
        return { success = false, error = tostring(apis), apis = {} }
    end

    local morrenus_api_key = ""
    local ok, sm = pcall(require, "settings.manager")
    if ok and sm and sm.get_morrenus_api_key then
        morrenus_api_key = sm.get_morrenus_api_key() or ""
    end

    local api_names = {}
    for i, api in ipairs(apis) do
        local url = api.url or ""
        if not (string.find(url, "<moapikey>") and (not morrenus_api_key or morrenus_api_key == "")) then
            table.insert(api_names, { name = api.name or "Unknown", index = i - 1 })
        end
    end

    return { success = true, apis = api_names }
end

function api_manifest.get_all_apis()
    local path = paths.backend_path(config.API_JSON_FILE)
    local data = utils.read_json(path)
    local apis = {}
    if data and type(data.api_list) == "table" then
        for _, api in ipairs(data.api_list) do
            table.insert(apis, {
                name    = api.name or "Unknown",
                url     = api.url or "",
                enabled = api.enabled ~= false  -- default true
            })
        end
    end
    return { success = true, apis = apis }
end

function api_manifest.toggle_api(name)
    if not name or type(name) ~= "string" or name == "" then
        return { success = false, error = "name is required" }
    end

    local path = paths.backend_path(config.API_JSON_FILE)
    local data = utils.read_json(path)
    if not data or type(data.api_list) ~= "table" then
        return { success = false, error = "Failed to load api.json" }
    end

    local found = false
    local new_state = false
    for _, api in ipairs(data.api_list) do
        if api.name == name then
            api.enabled = not (api.enabled ~= false)
            new_state = api.enabled
            found = true
            break
        end
    end

    if not found then
        return { success = false, error = "API not found: " .. name }
    end

    local new_text = utils.encode_json(data)
    local formatted = utils.normalize_manifest_text(new_text)
    utils.write_text(path, formatted)

    logger.log("LuaTools: Toggled API '" .. name .. "' -> " .. tostring(new_state))
    return { success = true, enabled = new_state }
end

function api_manifest.remove_api(name)
    if not name or type(name) ~= "string" or name == "" then
        return { success = false, error = "name is required" }
    end

    local path = paths.backend_path(config.API_JSON_FILE)
    local data = utils.read_json(path)
    if not data or type(data.api_list) ~= "table" then
        return { success = false, error = "Failed to load api.json" }
    end

    local new_list = {}
    local found = false
    for _, api in ipairs(data.api_list) do
        if api.name == name then
            found = true
        else
            table.insert(new_list, api)
        end
    end

    if not found then
        return { success = false, error = "API not found: " .. name }
    end

    data.api_list = new_list
    local new_text = utils.encode_json(data)
    local formatted = utils.normalize_manifest_text(new_text)
    utils.write_text(path, formatted)

    logger.log("LuaTools: Removed API '" .. name .. "'")
    return { success = true }
end

function api_manifest.rename_api(old_name, new_name)
    if not old_name or old_name == "" or not new_name or new_name == "" then
        return { success = false, error = "old_name and new_name are required" }
    end

    local path = paths.backend_path(config.API_JSON_FILE)
    local data = utils.read_json(path)
    if not data or type(data.api_list) ~= "table" then
        return { success = false, error = "Failed to load api.json" }
    end

    local found = false
    for _, api in ipairs(data.api_list) do
        if api.name == old_name then
            api.name = new_name
            found = true
            break
        end
    end

    if not found then
        return { success = false, error = "API not found: " .. old_name }
    end

    local new_text = utils.encode_json(data)
    local formatted = utils.normalize_manifest_text(new_text)
    utils.write_text(path, formatted)

    logger.log("LuaTools: Renamed API '" .. old_name .. "' -> '" .. new_name .. "'")
    return { success = true }
end

function api_manifest.set_api_order(ordered_names)
    if type(ordered_names) ~= "table" then
        return { success = false, error = "ordered_names must be a table" }
    end

    local path = paths.backend_path(config.API_JSON_FILE)
    local data = utils.read_json(path)
    if not data or type(data.api_list) ~= "table" then
        return { success = false, error = "Failed to load api.json" }
    end

    local new_list = {}
    local added = {}

    -- Add items in the requested order
    for _, name in ipairs(ordered_names) do
        for _, api in ipairs(data.api_list) do
            if api.name == name and not added[name] then
                table.insert(new_list, api)
                added[name] = true
                break
            end
        end
    end

    -- Add any items that were left out of the ordered list (safeguard)
    for _, api in ipairs(data.api_list) do
        if not added[api.name] then
            table.insert(new_list, api)
        end
    end

    data.api_list = new_list
    local new_text = utils.encode_json(data)
    local formatted = utils.normalize_manifest_text(new_text)
    utils.write_text(path, formatted)

    logger.log("LuaTools: Reordered APIs")
    return { success = true }
end

return api_manifest
