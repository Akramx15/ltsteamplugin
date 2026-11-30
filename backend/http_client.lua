local m_http = require("http")
local config = require("config")

local http_client = {}

local function copy_options(options)
    local copy = {}
    if type(options) == "table" then
        for k, v in pairs(options) do
            copy[k] = v
        end
    end
    copy.timeout = copy.timeout or config.HTTP_TIMEOUT_SECONDS
    return copy
end

function http_client.get(url, options)
    return m_http.get(url, copy_options(options))
end

function http_client.head(url, options)
    local opts = copy_options(options)
    if type(m_http.head) == "function" then
        return m_http.head(url, opts)
    end
    opts.method = "HEAD"
    if type(m_http.request) == "function" then
        return m_http.request(url, opts)
    end
    return m_http.get(url, opts)
end

function http_client.post(url, options)
    local opts = copy_options(options)
    local data = opts.data
    opts.data = nil
    return m_http.post(url, data, opts)
end

return http_client
