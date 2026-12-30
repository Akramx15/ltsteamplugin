local config = {
    WEBKIT_DIR_NAME = "LuaTools",
    WEB_UI_JS_FILE = "luatools.js",
    WEB_UI_ICON_FILE = "luatools-icon.png",

    DEFAULT_HEADERS = {
        ["Accept"] = "application/json",
        ["X-Requested-With"] = "SteamDB",
        ["User-Agent"] = "https://github.com/BossSloth/Steam-SteamDB-extension",
        ["Origin"] = "https://github.com/BossSloth/Steam-SteamDB-extension",
        ["Sec-Fetch-Dest"] = "empty",
        ["Sec-Fetch-Mode"] = "cors",
        ["Sec-Fetch-Site"] = "cross-site",
    },

    API_MANIFEST_URL = "https://raw.githubusercontent.com/Akramx15/ltsteamplugin/main/backend/api.json",
    API_MANIFEST_PROXY_URL = "https://cdn.jsdelivr.net/gh/Akramx15/ltsteamplugin@main/backend/api.json",
    API_MANIFEST_MIRROR_URL = "https://gh-proxy.org/https://raw.githubusercontent.com/Akramx15/ltsteamplugin/main/backend/api.json",
    API_MANIFEST_MIRROR2_URL = "https://gh-proxy.com/https://raw.githubusercontent.com/Akramx15/ltsteamplugin/main/backend/api.json",
    API_MANIFEST_MIRROR3_URL = "https://ghproxy.net/https://raw.githubusercontent.com/Akramx15/ltsteamplugin/main/backend/api.json",
    API_SYNC_INTERVAL_SECONDS = 6 * 60 * 60,
    DEPOTKEYS_URLS = {
        "https://api.993499094.xyz/depotkeys.json",
        "https://raw.githubusercontent.com/dc190/ManifestHub/main/depotkeys.json",
        "https://cdn.jsdelivr.net/gh/dc190/ManifestHub@main/depotkeys.json",
        "https://raw.githubusercontent.com/SteamAutoCracks/ManifestHub/main/depotkeys.json",
        "https://gh-proxy.org/https://raw.githubusercontent.com/dc190/ManifestHub/main/depotkeys.json",
        "https://gh-proxy.com/https://raw.githubusercontent.com/dc190/ManifestHub/main/depotkeys.json",
        "https://ghproxy.net/https://raw.githubusercontent.com/dc190/ManifestHub/main/depotkeys.json",
    },
    STEAMCMD_INFO_URL = "https://api.steamcmd.net/v1/info/",
    API_JSON_FILE = "api.json",

    UPDATE_CONFIG_FILE = "update.json",
    UPDATE_PENDING_ZIP = "update_pending.zip",
    UPDATE_PENDING_INFO = "update_pending.json",

    HTTP_TIMEOUT_SECONDS = 15,
    HTTP_PROXY_TIMEOUT_SECONDS = 15,

    UPDATE_CHECK_INTERVAL_SECONDS = 2 * 60 * 60, -- 2 hours

    USER_AGENT = "discord(dot)gg/luatools",

    LOADED_APPS_FILE = "loadedappids.txt",
    APPID_LOG_FILE = "appidlogs.txt",
}

return config
