--!nonstrict
-- Safe, argv-only 5-hour rolling window priming.
-- Never uses `--dangerously-skip-permissions`, never interpolates shell strings,
-- refuses to prime already-active windows or weekly/monthly-capped accounts.

local shared = require("./shared.luau")

local M = {}

M.COOLDOWN_SECONDS = 15 * 60

local function validModelId(value)
    if type(value) ~= "string" then return nil end
    local trimmed = noctalia.string.trim(value)
    if trimmed == "" or #trimmed > 120 then return nil end
    if not trimmed:match("^[A-Za-z0-9][A-Za-z0-9._:/@#%-]*$") then return nil end
    return trimmed
end

local function isAntigravityGeminiLabel(label)
    return tostring(label or ""):lower():find("gemini", 1, true) ~= nil
end

-- Inspect report entries and return all known 5h prime targets with eligibility.
-- Each candidate:
--   { target = "anthropic"|"antigravity:gemini"|"antigravity:third_party"|"opencode-go"|"openai",
--     entryId = string, label = string, idle = bool, capped = bool,
--     eligible = bool, reason = string }
function M.candidates(entries, maxWeeklyPct, now)
    now = now or os.time()
    maxWeeklyPct = tonumber(maxWeeklyPct) or 95
    local list = {}
    local byTarget = {}

    local function push(item)
        list[#list + 1] = item
        byTarget[item.target] = item
    end

    for _, entry in ipairs(entries or {}) do
        if type(entry) == "table" and not shared.unavailable(entry) then
            local base = shared.baseProvider(entry.id)
            local metrics = type(entry.metrics) == "table" and entry.metrics or {}

            if base == "antigravity" then
                local families = {
                    { target = "antigravity:gemini", label = "Antigravity · Gemini", matchGemini = true },
                    { target = "antigravity:third_party", label = "Antigravity · Third-party", matchGemini = false },
                }
                for _, fam in ipairs(families) do
                    local shortM, longM = nil, nil
                    for _, m in ipairs(metrics) do
                        if type(m) == "table" and m.model_pool ~= true then
                            local isGem = isAntigravityGeminiLabel(m.label)
                            if isGem == fam.matchGemini then
                                local kind = shared.metricWindow(m)
                                if kind == "session" then shortM = m
                                elseif kind == "weekly" or kind == "monthly" then longM = m end
                            end
                        end
                    end
                    if shortM ~= nil then
                        local pct = tonumber(shortM.percent) or 0
                        local resetAt = shared.parseIso(shortM.reset_at)
                        local idle = pct <= 0 and (resetAt == nil or resetAt <= now)
                        local longPct = longM and tonumber(longM.percent) or 0
                        local capped = longPct >= maxWeeklyPct
                        local reason = capped and "capped" or (not idle and "active" or "ready")
                        push({
                            target = fam.target,
                            entryId = tostring(entry.id),
                            label = fam.label,
                            idle = idle,
                            capped = capped,
                            eligible = idle and not capped,
                            reason = reason,
                        })
                    end
                end
            elseif base == "anthropic" or base == "opencode-go" or base == "openai" then
                local shortM, worstLongPct = nil, 0
                for _, m in ipairs(metrics) do
                    if type(m) == "table" and m.model_pool ~= true then
                        local kind = shared.metricWindow(m)
                        if kind == "session" then
                            shortM = m
                        elseif kind == "weekly" or kind == "monthly" then
                            local lp = tonumber(m.percent) or 0
                            if lp > worstLongPct then worstLongPct = lp end
                        end
                    end
                end
                if shortM ~= nil then
                    local pct = tonumber(shortM.percent) or 0
                    local resetAt = shared.parseIso(shortM.reset_at)
                    local idle = pct <= 0 and (resetAt == nil or resetAt <= now)
                    local capped = worstLongPct >= maxWeeklyPct
                    local reason = capped and "capped" or (not idle and "active" or "ready")
                    push({
                        target = base,
                        entryId = tostring(entry.id),
                        label = tostring(entry.display_name or entry.name or base),
                        idle = idle,
                        capped = capped,
                        eligible = idle and not capped,
                        reason = reason,
                    })
                end
            end
        end
    end

    return list, byTarget
end

-- Build a safe argv array for the given target. Returns (argv, err).
function M.buildCommand(target, models)
    models = type(models) == "table" and models or {}
    if target == "anthropic" or target == "claude" then
        local argv = {
            "claude", "-p", "1",
            "--tools", "",
            "--strict-mcp-config",
            "--no-session-persistence",
            "--disable-slash-commands",
        }
        local m = validModelId(models.claude)
        if m ~= nil then
            argv[#argv + 1] = "--model"
            argv[#argv + 1] = m
        end
        return argv, nil
    end

    if target == "antigravity" or target == "antigravity:gemini" or target == "gemini" then
        local argv = {
            "agy", "--mode", "plan",
            "--disable-slash-commands",
            "--print-timeout", "30s",
            "-p", "1",
        }
        local m = validModelId(models.agy_gemini)
        if m ~= nil then
            argv[#argv + 1] = "--model"
            argv[#argv + 1] = m
        end
        return argv, nil
    end

    if target == "antigravity:third_party" or target == "claude-oss" then
        local m = validModelId(models.agy_third_party)
        if m == nil then
            return nil, "Set `prime_agy_third_party_model` in plugin settings to prime Antigravity third-party models."
        end
        return {
            "agy", "--mode", "plan",
            "--disable-slash-commands",
            "--print-timeout", "30s",
            "--model", m,
            "-p", "1",
        }, nil
    end

    if target == "opencode-go" or target == "opencode" then
        local argv = { "opencode", "run", "--archived" }
        local m = validModelId(models.opencode)
        if m ~= nil then
            argv[#argv + 1] = "--model"
            argv[#argv + 1] = m
        end
        argv[#argv + 1] = "1"
        return argv, nil
    end

    if target == "openai" or target == "codex" then
        local argv = {
            "codex", "exec",
            "-C", "/tmp",
            "--skip-git-repo-check",
            "--ephemeral",
            "-s", "read-only",
        }
        local m = validModelId(models.codex)
        if m ~= nil then
            argv[#argv + 1] = "-m"
            argv[#argv + 1] = m
        end
        argv[#argv + 1] = "1"
        return argv, nil
    end

    return nil, "Unknown prime target: " .. tostring(target)
end

-- Normalize aliases (e.g. "claude" -> "anthropic", "codex" -> "openai").
function M.normalizeTarget(raw)
    local s = noctalia.string.trim(tostring(raw or "")):lower()
    if s == "claude" then return "anthropic" end
    if s == "codex" then return "openai" end
    if s == "opencode" then return "opencode-go" end
    if s == "gemini" or s == "antigravity" then return "antigravity:gemini" end
    if s == "claude-oss" or s == "third_party" then return "antigravity:third_party" end
    return s
end

return M
