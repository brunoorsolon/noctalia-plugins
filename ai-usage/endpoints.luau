--!nonstrict
-- Generic optional local/self-hosted inference endpoint reader.
-- Supports OpenAI-compatible `/v1/models`, Ollama `/api/ps` & `/api/tags`,
-- and generic discovery JSON (`{ serving = { state, loaded, available }, models = [...] }`).
-- Never logs or exposes bearer tokens; HTTPS required for non-loopback hosts.

local M = {}

local MAX_ENDPOINTS = 12
local MAX_CONFIG_BYTES = 65536
local MAX_TOKEN_BYTES = 4096

local function isLoopbackHost(host)
    local lower = tostring(host or ""):lower()
    return lower == "127.0.0.1" or lower == "localhost" or lower == "::1" or lower == "[::1]"
end

-- Validate URL: https:// anywhere, http:// strictly on loopback, no embedded credentials.
function M.validateUrl(raw)
    if type(raw) ~= "string" then return nil end
    local url = noctalia.string.trim(raw)
    if url == "" or #url > 512 or url:find("[%s%c]") then return nil end
    local scheme, authority = url:match("^(https?)://([^/?#]+)")
    if not scheme or not authority then return nil end
    if authority:find("@", 1, true) then return nil end
    local host = authority:match("^%[([^%]]+)%]") or authority:match("^([^:]+)")
    if not host or host == "" then return nil end
    if scheme == "http" and not isLoopbackHost(host) then return nil end
    return url
end

-- Load endpoint definitions from a user-owned JSON file. Missing file = empty list.
function M.loadConfig(pathSetting)
    local rawPath = noctalia.string.trim(tostring(pathSetting or ""))
    if rawPath == "" then return {} end
    local path = noctalia.expandPath(rawPath)
    if not noctalia.fileExists(path) then return {} end
    local info = type(noctalia.fileInfo) == "function" and noctalia.fileInfo(path) or nil
    if info ~= nil and tonumber(info.size) ~= nil and info.size > MAX_CONFIG_BYTES then
        return {}
    end
    local content = noctalia.readFile(path)
    if type(content) ~= "string" or content == "" or #content > MAX_CONFIG_BYTES then return {} end
    local ok, decoded = pcall(noctalia.json.decode, content)
    if not ok or type(decoded) ~= "table" then return {} end

    local source = type(decoded.endpoints) == "table" and decoded.endpoints or decoded
    local out = {}
    for _, item in ipairs(source) do
        if #out >= MAX_ENDPOINTS then break end
        if type(item) == "table" and item.enabled ~= false then
            local url = M.validateUrl(item.url)
            local name = noctalia.string.trim(tostring(item.name or ""))
            if url ~= nil and name ~= "" then
                out[#out + 1] = {
                    name = name:sub(1, 48),
                    url = url,
                    token_file = type(item.token_file) == "string" and noctalia.string.trim(item.token_file) or "",
                    header = type(item.header) == "string" and noctalia.string.trim(item.header) ~= ""
                        and noctalia.string.trim(item.header) or "Authorization",
                    scheme = item.scheme ~= nil and tostring(item.scheme) or "Bearer",
                }
            end
        end
    end
    return out
end

-- Read a bearer/API token strictly read-only; returns nil on missing/invalid token.
function M.readToken(tokenFile)
    if type(tokenFile) ~= "string" or tokenFile == "" then return nil end
    local path = noctalia.expandPath(tokenFile)
    if not noctalia.fileExists(path) then return nil end
    local content = noctalia.readFile(path)
    if type(content) ~= "string" or #content > MAX_TOKEN_BYTES then return nil end
    local token = noctalia.string.trim(content)
    if token == "" or token:find("[\r\n%z]") then return nil end
    return token
end

-- Normalize any supported inference endpoint JSON into a small display record.
function M.parseResponse(spec, res, now)
    now = now or os.time()
    local base = {
        name = spec.name,
        state = "offline",
        loaded = {},
        available = 0,
        profile = "",
        detail = "",
        checked_at = now,
    }
    if type(res) ~= "table" or not res.ok then
        base.detail = "Unreachable"
        return base
    end
    local status = tonumber(res.status) or 0
    if status == 401 or status == 403 then
        base.state = "auth_error"
        base.detail = "Auth rejected (HTTP " .. tostring(status) .. ")"
        return base
    end
    if status < 200 or status >= 300 then
        base.state = "offline"
        base.detail = "HTTP " .. tostring(status)
        return base
    end
    local ok, data = pcall(noctalia.json.decode, tostring(res.body or ""))
    if not ok or type(data) ~= "table" then
        base.state = "error"
        base.detail = "Invalid JSON response"
        return base
    end

    -- 1. Generic discovery JSON ({ serving = { state, loaded, available, profile }, models = [...] })
    if type(data.serving) == "table" then
        local srv = data.serving
        local state = tostring(srv.state or "unknown"):lower()
        local loaded = {}
        if type(srv.loaded) == "table" then
            for _, m in ipairs(srv.loaded) do
                if type(m) == "string" and m ~= "" then loaded[#loaded + 1] = m end
            end
        end
        local avail = type(srv.available) == "table" and #srv.available
            or (type(data.models) == "table" and #data.models or 0)
        base.state = (state == "running" or state == "ready" or state == "serving" or state == "active" or #loaded > 0)
            and "serving" or (state == "stopped" and "stopped" or state)
        base.loaded = loaded
        base.available = avail
        base.profile = type(srv.profile) == "string" and srv.profile or ""
        if #loaded > 0 then
            base.detail = table.concat(loaded, ", ")
        elseif type(srv.reason) == "string" and srv.reason ~= "" then
            base.detail = srv.reason
        elseif avail > 0 then
            base.detail = tostring(avail) .. " model" .. (avail == 1 and "" or "s") .. " available"
        else
            base.detail = state
        end
        return base
    end

    -- 2. OpenAI-compatible `/v1/models` ({ data = [ { id = "..." } ] })
    if type(data.data) == "table" then
        local names = {}
        for _, m in ipairs(data.data) do
            if type(m) == "table" and type(m.id) == "string" and m.id ~= "" then
                names[#names + 1] = m.id
            end
        end
        base.available = #names
        base.loaded = names
        base.state = #names > 0 and "serving" or "stopped"
        base.detail = #names > 0 and table.concat(names, ", ") or "No models loaded"
        return base
    end

    -- 3. Ollama `/api/ps` or `/api/tags` ({ models = [ { name = "..." } ] })
    if type(data.models) == "table" then
        local names = {}
        for _, m in ipairs(data.models) do
            if type(m) == "table" then
                local id = type(m.name) == "string" and m.name or (type(m.id) == "string" and m.id or "")
                if id ~= "" then names[#names + 1] = id end
            end
        end
        base.available = #names
        base.loaded = names
        base.state = #names > 0 and "serving" or "stopped"
        base.detail = #names > 0 and table.concat(names, ", ") or "No models loaded"
        return base
    end

    base.state = "serving"
    base.detail = "Online"
    return base
end

return M
