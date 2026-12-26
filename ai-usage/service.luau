--!nonstrict

local USAGE_COMMAND = "ai-usagebar usage --json"
local shared = require("./shared.luau")
local prime = require("./prime.luau")
local endpoints = require("./endpoints.luau")

local prioritiesUnsupported = false

local function refreshIntervalMs()
    local minutes = tonumber(noctalia.getConfig("refresh_minutes")) or 5
    if minutes ~= minutes or minutes == math.huge or minutes == -math.huge then minutes = 5 end
    minutes = math.max(1, math.min(120, minutes))
    return math.floor(minutes * 60 * 1000)
end

-- ── Persistent user preferences (provider order & sort mode) ──────────────────

local prefsPath = nil
do
    local dir = type(noctalia.pluginDataDir) == "function" and noctalia.pluginDataDir() or nil
    if type(dir) == "string" and dir ~= "" then
        prefsPath = dir .. "/prefs.json"
    end
end

local providerOrder = {}
local sortMode = "custom"

local function loadPrefs()
    if prefsPath == nil or not noctalia.fileExists(prefsPath) then return end
    local raw = noctalia.readFile(prefsPath)
    if type(raw) ~= "string" or raw == "" or #raw > 65536 then return end
    local ok, data = pcall(noctalia.json.decode, raw)
    if not ok or type(data) ~= "table" then return end
    if type(data.provider_order) == "table" then
        local clean = {}
        for _, id in ipairs(data.provider_order) do
            if type(id) == "string" and id ~= "" and #id <= 120 then
                clean[#clean + 1] = id
            end
        end
        providerOrder = clean
    end
    if data.sort_mode == "smart" or data.sort_mode == "custom" then
        sortMode = data.sort_mode
    end
end

local function savePrefs()
    noctalia.state.set("provider_order", providerOrder)
    noctalia.state.set("sort_mode", sortMode)
    if prefsPath == nil then return end
    local encoded = noctalia.json.encode({
        provider_order = providerOrder,
        sort_mode = sortMode,
    })
    if type(encoded) ~= "string" or #encoded > 65536 then return end
    local tmp = prefsPath .. ".tmp"
    if noctalia.writeFile(tmp, encoded) then
        if type(noctalia.renameFile) == "function" then
            noctalia.renameFile(tmp, prefsPath)
        else
            noctalia.writeFile(prefsPath, encoded)
        end
    end
end

-- ── Secret scrubbing (preserved from felipeartur/ai-usagebar) ─────────────────

local SECRET_VALUE = "[^%s\"',}]+"
local SECRET_PATTERNS = {}
local function caseInsensitivePattern(word)
    return (word:gsub("%a", function(c) return "[" .. c:upper() .. c .. "]" end))
end
for _, word in ipairs({ "key", "token", "secret", "password" }) do
    local name = "[%w_%-]*" .. caseInsensitivePattern(word) .. "[%w_%-]*"
    SECRET_PATTERNS[#SECRET_PATTERNS + 1] = {
        word = word,
        keepsReadings = word == "token",
        quoted = "(" .. name .. "[\"']?%s*[:=]%s*)[\"'].*",
        assign = "(" .. name .. "%s*=%s*[\"']?)" .. SECRET_VALUE,
        colon = "(" .. name .. "[\"']?%s*:%s*[\"']?)(" .. SECRET_VALUE .. ")",
    }
end
local HEADER_PATTERNS = {}
for _, word in ipairs({ "authorization", "cookie" }) do
    HEADER_PATTERNS[word] = "(" .. caseInsensitivePattern(word) .. "[\"']?%s*[:=]%s*).*"
end

local function isTokenCounter(prefix, value)
    local label = prefix:lower():match("([%w_%-]+)[\"']?%s*:%s*[\"']?$")
    local metric = label ~= nil and (label == "token" or label:find("tokens", 1, true) ~= nil)
    return metric and #value <= 9 and value:match("^%d[%d%.,]*%%?$") ~= nil
end

local function redactColonCredential(prefix, value)
    if isTokenCounter(prefix, value) then return prefix .. value end
    return prefix .. "<redacted>"
end
local KEY_TAIL = string.rep("[%w_%-]", 9)

local function safeText(value)
    local text = noctalia.string.trim(tostring(value or ""))
    if text:find("  ", 1, true) or text:find("[%c]") then
        text = text:gsub("%s+", " ")
    end
    if #text > 200 then
        local boundary = 200
        while boundary > 0 and text:byte(boundary + 1) >= 128 and text:byte(boundary + 1) < 192 do
            boundary = boundary - 1
        end
        text = string.sub(text, 1, boundary) .. "..."
    end

    local hasColon = text:find(":", 1, true) ~= nil
    local hasEquals = text:find("=", 1, true) ~= nil
    local hasSep = hasColon or hasEquals
    local hasSk = text:find("sk-", 1, true) ~= nil
    local hasBearer = text:find("[Bb][Ee][Aa][Rr][Ee][Rr]") ~= nil
    if not hasSep and not hasSk and not hasBearer then return text end

    local lower = text:lower()
    if hasSep then
        local hasQuote = text:find('"', 1, true) ~= nil or text:find("'", 1, true) ~= nil
        for _, secret in ipairs(SECRET_PATTERNS) do
            if lower:find(secret.word, 1, true) then
                if hasQuote then text = text:gsub(secret.quoted, "%1<redacted>") end
                if hasEquals then text = text:gsub(secret.assign, "%1<redacted>") end
                if hasColon then
                    text = text:gsub(secret.colon, secret.keepsReadings and redactColonCredential or "%1<redacted>")
                end
            end
        end
        for word, pattern in pairs(HEADER_PATTERNS) do
            if lower:find(word, 1, true) then text = text:gsub(pattern, "%1<redacted>") end
        end
        if hasColon and lower:find("://", 1, true) then
            text = text:gsub("(://)[^%s/@]+:[^%s/@]+(@)", "%1<redacted>%2")
        end
    end
    if hasBearer then
        text = text:gsub("([Bb][Ee][Aa][Rr][Ee][Rr]%s+)" .. SECRET_VALUE, "%1<redacted>")
    end
    if hasSk then
        text = text:gsub("%f[%w](sk%-)" .. KEY_TAIL .. "[%w_%-]*", "%1<redacted>")
    end
    return text
end

local KEY_CLASS_LIMIT = 256
local keyClassCache = {}
local keyClassCount = 0

local function classifyKey(key)
    local cached = keyClassCache[key]
    if cached ~= nil then return cached end
    local lower = key:lower()
    local kind = "safe"
    if lower:find("authorization", 1, true) ~= nil or lower:find("cookie", 1, true) ~= nil then
        kind = "redact"
    else
        for _, secret in ipairs(SECRET_PATTERNS) do
            if lower:find(secret.word, 1, true) then
                if secret.keepsReadings then
                    kind = "token"
                else
                    kind = "redact"
                    break
                end
            end
        end
    end
    if keyClassCount >= KEY_CLASS_LIMIT then
        keyClassCache = {}
        keyClassCount = 0
    end
    keyClassCache[key] = kind
    keyClassCount = keyClassCount + 1
    return kind
end

local function scrub(value, cache)
    cache = cache or {}
    if type(value) == "string" then
        if cache[value] == nil then cache[value] = safeText(value) end
        return cache[value]
    end
    if type(value) ~= "table" then return value end
    for key, inner in pairs(value) do
        local sensitive = false
        if type(key) == "string" then
            local kind = classifyKey(key)
            if kind == "redact" then
                sensitive = true
            elseif kind == "token" then
                sensitive = not isTokenCounter(key .. ":", tostring(inner))
            end
        end
        if sensitive then value[key] = "<redacted>" else value[key] = scrub(inner, cache) end
    end
    return value
end

local function failure(code, detail)
    return { code = code, detail = safeText(detail) }
end

local function processFailure(result)
    if result == nil then return failure("spawn_failed") end
    if result.timedOut then return failure("timed_out") end
    local stderr = tostring(result.stderr or "")
    if result.exitCode == 127 then return failure("not_installed", stderr) end
    if result.exitCode ~= 0 then
        return failure("failed", stderr:find("%S") and stderr
            or ("ai-usagebar exited with code " .. tostring(result.exitCode)))
    end
    return failure("no_data", stderr)
end

local MAX_JSON_BYTES = 1024 * 1024
local MAX_DOCUMENT_DEPTH = 32
local MAX_DOCUMENT_NODES = 20000
local MAX_REPORT_ACCOUNTS = 128

local function remainingDocumentBudget(value, depth, remaining)
    if depth > MAX_DOCUMENT_DEPTH or remaining < 1 then return nil end
    remaining = remaining - 1
    if type(value) == "table" then
        for _, inner in pairs(value) do
            remaining = remainingDocumentBudget(inner, depth + 1, remaining)
            if remaining == nil then return nil end
        end
    end
    return remaining
end

local function decodeDocument(stdout)
    if #stdout > MAX_JSON_BYTES then return nil, true end
    local ok, decoded = pcall(noctalia.json.decode, stdout)
    if not ok or decoded == nil then return nil, false end
    if remainingDocumentBudget(decoded, 1, MAX_DOCUMENT_NODES) == nil then return nil, true end
    return decoded, false
end

-- ── Optional generic local/self-hosted inference endpoints ────────────────────

local endpointsGen = 0

local function refreshEndpoints()
    local specs = endpoints.loadConfig(noctalia.getConfig("endpoints_file"))
    if #specs == 0 then
        noctalia.state.set("local_endpoints", {})
        return
    end
    endpointsGen = endpointsGen + 1
    local myGen = endpointsGen
    local results = {}
    local pending = #specs

    local function finishOne(index, rec)
        if myGen ~= endpointsGen then return end
        rec.detail = safeText(rec.detail)
        rec.profile = safeText(rec.profile)
        results[index] = rec
        pending = pending - 1
        if pending <= 0 then
            noctalia.state.set("local_endpoints", results)
        end
    end

    for idx, spec in ipairs(specs) do
        local headers = { "Accept: application/json" }
        if spec.token_file ~= "" then
            local token = endpoints.readToken(spec.token_file)
            if token ~= nil then
                local value = spec.scheme ~= "" and (spec.scheme .. " " .. token) or token
                headers[#headers + 1] = spec.header .. ": " .. value
            end
        end
        local started = noctalia.http({
            url = spec.url,
            method = "GET",
            headers = headers,
            timeout = 4000,
        }, function(res)
            finishOne(idx, endpoints.parseResponse(spec, res, os.time()))
        end)
        if started == false then
            finishOne(idx, endpoints.parseResponse(spec, nil, os.time()))
        end
    end
end

-- ── Catalog & usage polling ───────────────────────────────────────────────────

local catalogInFlight = false
local lastCatalogStartMs = nil

local function catalogPublicFields(document)
    if type(document) ~= "table" or type(document.vendors) ~= "table" then return nil end
    local vendors, count = {}, 0
    for key, vendor in pairs(document.vendors) do
        if type(key) ~= "number" or key % 1 ~= 0 or key < 1 or key > #document.vendors
            or type(vendor) ~= "table" then return nil end
        count = count + 1
    end
    if count ~= #document.vendors then return nil end
    for _, vendor in ipairs(document.vendors) do
        if type(vendor.id) ~= "string" or #vendor.id > 80
            or not vendor.id:match("^[a-z0-9][a-z0-9_%-]*$")
            or type(vendor.name) ~= "string"
            or type(vendor.enabled) ~= "boolean"
            or type(vendor.configured) ~= "boolean"
            or type(vendor.needs_credential) ~= "boolean" then return nil end
        vendors[#vendors + 1] = {
            id = vendor.id,
            name = safeText(vendor.name),
            enabled = vendor.enabled,
            configured = vendor.configured,
            needs_credential = vendor.needs_credential,
        }
    end
    return { vendors = vendors }
end

local function loadCatalog()
    local now = noctalia.nowMs()
    if catalogInFlight or (lastCatalogStartMs ~= nil and now - lastCatalogStartMs < 2000) then return end
    catalogInFlight = true
    lastCatalogStartMs = now
    noctalia.state.set("catalog_loading", true)
    local started = noctalia.runAsync({ "ai-usagebar", "vendors", "--json" }, function(result)
        local decoded
        if result ~= nil and not result.timedOut and result.exitCode == 0 then
            decoded = decodeDocument(result.stdout or "")
        end
        local catalog = catalogPublicFields(decoded)
        if catalog ~= nil then noctalia.state.set("catalog", catalog) end
        noctalia.state.set("catalog_error", catalog == nil)
        catalogInFlight = false
        noctalia.state.set("catalog_loading", false)
    end, 5000)
    if not started then
        catalogInFlight = false
        noctalia.state.set("catalog_error", true)
        noctalia.state.set("catalog_loading", false)
    end
end

local usageInFlight = false
local refreshPending = false
local pendingPrimeRequest = nil

local MIN_GAP_MS = 2000
local lastUsageStartMs = 0

local function queueRefresh()
    refreshPending = true
    noctalia.state.set("refresh_queued", true)
    noctalia.setUpdateInterval(250)
end

local function retainAntigravityReading(report)
    local previous = nil
    for index, entry in ipairs(report.entries) do
        if type(entry) == "table" and shared.baseProvider(entry.id) == "antigravity"
            and shared.warning(entry):lower():find("no local server found", 1, true) then
            if previous == nil then previous = noctalia.state.get("report") end
            if type(previous) ~= "table" or type(previous.entries) ~= "table" then return end
            for _, old in ipairs(previous.entries) do
                if type(old) == "table" and old.id == entry.id
                    and not shared.unavailable(old) and type(old.metrics) == "table"
                    and #old.metrics > 0 then
                    local cached = {}
                    for key, value in pairs(old) do cached[key] = value end
                    cached.stale = true
                    report.entries[index] = cached
                    break
                end
            end
        end
    end
end

-- ── Safe 5h window priming (manual UI + single IPC entry point) ───────────────

local primingMap = {}
local lastPrimeAt = {}

local function publishPriming()
    local copy = {}
    for k, v in pairs(primingMap) do copy[k] = v end
    noctalia.state.set("priming", copy)
end

local function primeModelsConfig()
    return {
        claude = noctalia.getConfig("prime_claude_model"),
        agy_gemini = noctalia.getConfig("prime_agy_gemini_model"),
        agy_third_party = noctalia.getConfig("prime_agy_third_party_model"),
        opencode = noctalia.getConfig("prime_opencode_model"),
        codex = noctalia.getConfig("prime_codex_model"),
    }
end

local function primeSingleTarget(rawTarget, forceIfMissingCandidate)
    local target = prime.normalizeTarget(rawTarget)
    if target == "" then return end
    if primingMap[target] then return end

    local now = os.time()
    if lastPrimeAt[target] ~= nil and (now - lastPrimeAt[target]) < prime.COOLDOWN_SECONDS then
        noctalia.state.set("prime_notice", {
            target = target, ok = false,
            message = "Cooldown active for " .. target,
            at = now,
        })
        return
    end

    local report = noctalia.state.get("report")
    local maxPct = tonumber(noctalia.getConfig("prime_max_weekly_pct")) or 95
    local _, byTarget = prime.candidates(shared.entries(report), maxPct, now)
    local cand = byTarget[target]
    if cand ~= nil and not cand.eligible then
        local reason = cand.capped and "weekly/monthly cap reached" or "5h window already active"
        noctalia.log("ai-usage prime skipped " .. target .. ": " .. reason)
        noctalia.state.set("prime_notice", {
            target = target, ok = false,
            message = target .. ": " .. reason,
            at = now,
        })
        return
    end
    if cand == nil and not forceIfMissingCandidate then
        noctalia.log("ai-usage prime skipped " .. target .. ": not reported or no 5h window")
        return
    end

    local argv, cmdErr = prime.buildCommand(target, primeModelsConfig())
    if argv == nil then
        noctalia.log("ai-usage prime error " .. target .. ": " .. tostring(cmdErr))
        noctalia.state.set("prime_notice", {
            target = target, ok = false,
            message = safeText(cmdErr),
            at = now,
        })
        return
    end

    primingMap[target] = true
    publishPriming()
    noctalia.log("ai-usage priming 5h window: " .. target)

    local started = noctalia.runAsync(argv, function(result)
        primingMap[target] = nil
        publishPriming()
        local ok = result ~= nil and not result.timedOut and result.exitCode == 0
        if ok then
            lastPrimeAt[target] = os.time()
            noctalia.state.set("prime_notice", {
                target = target, ok = true,
                message = "Started 5h window for " .. target,
                at = os.time(),
            })
            queueRefresh()
        else
            local errMsg = result == nil and "spawn failed"
                or result.timedOut and "timed out"
                or safeText(result.stderr or ("exit " .. tostring(result.exitCode)))
            noctalia.log("ai-usage prime failed " .. target .. ": " .. errMsg)
            noctalia.state.set("prime_notice", {
                target = target, ok = false,
                message = target .. ": " .. errMsg,
                at = os.time(),
            })
        end
    end, 45000)

    if not started then
        primingMap[target] = nil
        publishPriming()
        noctalia.state.set("prime_notice", {
            target = target, ok = false,
            message = "Could not start CLI for " .. target,
            at = os.time(),
        })
    end
end

local function primeTargets(spec)
    local report = noctalia.state.get("report")
    if type(report) ~= "table" or type(report.entries) ~= "table" then
        -- Wait for a fresh usage report before priming so we never prime an active window.
        pendingPrimeRequest = spec or "all"
        queueRefresh()
        return
    end

    local wanted = {}
    if type(spec) == "string" and noctalia.string.trim(spec) ~= "" and spec ~= "all" then
        for token in spec:gmatch("[^,]+") do
            local t = prime.normalizeTarget(token)
            if t ~= "" then wanted[#wanted + 1] = t end
        end
    else
        local configured = noctalia.getConfig("prime_targets")
        if type(configured) == "table" and #configured > 0 then
            for _, raw in ipairs(configured) do
                local t = prime.normalizeTarget(raw)
                if t ~= "" then wanted[#wanted + 1] = t end
            end
        else
            wanted = { "anthropic", "antigravity:gemini", "antigravity:third_party", "opencode-go" }
        end
    end

    for _, target in ipairs(wanted) do
        primeSingleTarget(target, false)
    end
end

-- ── Main refresh loop ─────────────────────────────────────────────────────────

local function refresh()
    if usageInFlight then
        queueRefresh()
        return
    end
    local now = noctalia.nowMs()
    if MIN_GAP_MS - (now - lastUsageStartMs) > 0 then
        queueRefresh()
        return
    end
    lastUsageStartMs = now
    refreshPending = false
    noctalia.setUpdateInterval(refreshIntervalMs())
    usageInFlight = true
    noctalia.state.set("refresh_queued", false)
    noctalia.state.set("polling", true)

    refreshEndpoints()

    local priorities = noctalia.getConfig("show_priorities") ~= false and not prioritiesUnsupported
    local argv = priorities
        and { "ai-usagebar", "usage", "--json", "--priorities" }
        or { "ai-usagebar", "usage", "--json" }

    local started = noctalia.runAsync(argv, function(result)
        usageInFlight = false
        noctalia.state.set("polling", false)

        local stderr = priorities and tostring(result and result.stderr or ""):lower() or ""
        if priorities and result ~= nil and not result.timedOut and result.exitCode ~= 0
            and stderr:find("--priorities", 1, true)
            and (stderr:find("unexpected argument", 1, true)
                or stderr:find("unrecognized option", 1, true) or stderr:find("unknown option", 1, true)) then
            prioritiesUnsupported = true
            noctalia.state.set("priorities_supported", false)
            queueRefresh()
            return
        end

        local decoded, tooLarge
        if result ~= nil and not result.timedOut then
            decoded, tooLarge = decodeDocument(result.stdout or "")
        end
        if type(decoded) == "table" and type(decoded.entries) == "table"
            and #decoded.entries > MAX_REPORT_ACCOUNTS then decoded, tooLarge = nil, true end
        if type(decoded) == "table" and type(decoded.entries) == "table" then
            local safeReport = scrub(decoded)
            retainAntigravityReading(safeReport)
            noctalia.state.set("report", safeReport)
            noctalia.state.set("error", failure(""))
            if pendingPrimeRequest ~= nil then
                local req = pendingPrimeRequest
                pendingPrimeRequest = nil
                primeTargets(req)
            end
        else
            noctalia.state.set("error", tooLarge and failure("too_large") or processFailure(result))
        end

        if refreshPending then refresh() end
    end, 60000)

    if not started then
        usageInFlight = false
        refreshPending = false
        noctalia.state.set("refresh_queued", false)
        noctalia.state.set("polling", false)
        noctalia.state.set("error", failure("spawn_failed"))
    end
end

noctalia.state.watch("command", function(value)
    if type(value) ~= "table" then return end
    if value.action == "refresh" then
        refresh()
    elseif value.action == "catalog" then
        loadCatalog()
    elseif value.action == "diagnostics" then
        loadCatalog()
        refresh()
    elseif value.action == "prime" and type(value.target) == "string" then
        primeSingleTarget(value.target, true)
    elseif value.action == "prime_idle" then
        primeTargets("all")
    elseif value.action == "set_order" and type(value.order) == "table" then
        providerOrder = value.order
        savePrefs()
    elseif value.action == "set_sort_mode" and (value.mode == "custom" or value.mode == "smart") then
        sortMode = value.mode
        savePrefs()
    end
end)

function update()
    if usageInFlight then return end
    refresh()
end

function onConfigChanged()
    prioritiesUnsupported = false
    noctalia.state.set("priorities_supported", nil)
    noctalia.setUpdateInterval(refreshIntervalMs())
    refresh()
end

-- IPC commands (also usable directly from a user systemd timer):
--   noctalia msg plugin magus/ai-usage:poller all refresh
--   noctalia msg plugin magus/ai-usage:poller all prime
--   noctalia msg plugin magus/ai-usage:poller all prime anthropic,antigravity:gemini
function onIpc(event, payload)
    if event == "refresh" then
        refresh()
    elseif event == "catalog" then
        loadCatalog()
    elseif event == "select" and type(payload) == "string" and payload ~= "" then
        noctalia.state.set("selected", payload)
    elseif event == "prime" then
        primeTargets(type(payload) == "string" and payload or "all")
    end
end

loadPrefs()
noctalia.state.set("provider_order", providerOrder)
noctalia.state.set("sort_mode", sortMode)
noctalia.state.set("priming", {})
noctalia.setUpdateInterval(refreshIntervalMs())
refresh()
