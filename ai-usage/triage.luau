--!nonstrict
-- Smart quota pacing, waking-hours recommendation ranking, custom ordering,
-- and Tabler ring-glyph mapping.

local shared = require("./shared.luau")

local M = {}

local RING_STEPS = { 0, 10, 20, 25, 30, 33, 40, 50, 60, 66, 70, 75, 80, 90, 100 }

-- Map 0..100 percent to the closest Tabler `percentage-N` glyph without
-- rounding a real partial value down to 0 or up to 100.
function M.ringGlyph(percent)
    local p = tonumber(percent)
    if p == nil then return "circle-dashed" end
    p = math.max(0, math.min(100, p))
    local best = 0
    for _, step in ipairs(RING_STEPS) do
        if math.abs(step - p) < math.abs(best - p) then
            best = step
        end
    end
    if p > 0 and best == 0 then
        best = 10
    elseif p < 100 and best == 100 then
        best = 90
    end
    return "percentage-" .. tostring(best)
end

local function isSleepHour(hour, sleepStart, sleepEnd)
    if sleepStart == sleepEnd then return false end
    if sleepStart < sleepEnd then
        return hour >= sleepStart and hour < sleepEnd
    end
    return hour >= sleepStart or hour < sleepEnd
end

-- Estimate waking hours between `now` and `resetEpoch`, capped at 7 days.
function M.activeHoursUntil(resetEpoch, now, sleepStart, sleepEnd)
    if resetEpoch == nil or resetEpoch <= now then return 0 end
    local remainingSecs = math.min(resetEpoch - now, 7 * 86400)
    if sleepStart == nil or sleepEnd == nil or sleepStart == sleepEnd then
        return remainingSecs / 3600
    end
    local totalHours = remainingSecs / 3600
    local wholeHours = math.floor(totalHours)
    local frac = totalHours - wholeHours
    local active = 0
    for i = 0, wholeHours - 1 do
        local t = os.date("*t", now + i * 3600)
        if not isSleepHour(t.hour, sleepStart, sleepEnd) then
            active = active + 1
        end
    end
    if frac > 0 then
        local t = os.date("*t", now + wholeHours * 3600)
        if not isSleepHour(t.hour, sleepStart, sleepEnd) then
            active = active + frac
        end
    end
    return active
end

local function findWindows(entry, now)
    local session, weekly, monthly = nil, nil, nil
    local metrics = type(entry) == "table" and type(entry.metrics) == "table" and entry.metrics or {}
    for _, m in ipairs(metrics) do
        if type(m) == "table" and m.model_pool ~= true then
            local kind = shared.metricWindow(m)
            local pct = tonumber(m.percent)
            if kind == "session" then
                if session == nil or (pct or -1) > (tonumber(session.percent) or -1) then
                    session = m
                end
            elseif kind == "weekly" then
                if weekly == nil or (pct or -1) > (tonumber(weekly.percent) or -1) then
                    weekly = m
                end
            elseif kind == "monthly" then
                if monthly == nil or (pct or -1) > (tonumber(monthly.percent) or -1) then
                    monthly = m
                end
            end
        end
    end
    local sessionReset = session and shared.parseIso(session.reset_at) or nil
    local sessionActive = session ~= nil and (
        (tonumber(session.percent) or 0) > 0 or (sessionReset ~= nil and sessionReset > now)
    )
    return session, weekly, monthly, sessionActive
end

local function rankingRowFor(report, entryId)
    local rows = type(report) == "table" and type(report.ranking) == "table" and report.ranking or nil
    if rows == nil then return nil end
    for _, row in ipairs(rows) do
        if type(row) == "table" and tostring(row.entry_id or "") == tostring(entryId) then
            return row
        end
    end
    return nil
end

-- Score every entry to recommend which provider to use right now.
function M.rankEntries(report, entries, sleepStart, sleepEnd, now)
    now = now or os.time()
    local scored = {}
    for idx, entry in ipairs(entries) do
        local name = tostring(entry.display_name or entry.name or entry.id or "")
        if shared.unavailable(entry) then
            scored[#scored + 1] = {
                entry = entry,
                id = tostring(entry.id),
                name = name,
                score = -1000 - idx,
                blocked = true,
                reason = "unavailable",
                detail = "",
            }
        else
            local session, weekly, monthly, sessionActive = findWindows(entry, now)
            local sessionPct = session and tonumber(session.percent) or nil
            local weeklyPct = weekly and tonumber(weekly.percent) or nil
            local monthlyPct = monthly and tonumber(monthly.percent) or nil
            local longWindow = weekly or monthly
            local longPct = weeklyPct or monthlyPct

            local exhausted = (sessionPct ~= nil and sessionPct >= 100)
                or (weeklyPct ~= nil and weeklyPct >= 100)
                or (monthlyPct ~= nil and monthlyPct >= 100)

            if exhausted then
                scored[#scored + 1] = {
                    entry = entry,
                    id = tostring(entry.id),
                    name = name,
                    score = -500 - idx,
                    blocked = true,
                    reason = "exhausted",
                    detail = "",
                }
            else
                local longRem = longPct ~= nil and math.max(0, 100 - longPct) or nil
                local sessionRem = sessionPct ~= nil and math.max(0, 100 - sessionPct) or nil
                local baseHeadroom = longRem or sessionRem or 50
                local score = baseHeadroom
                local reason = "headroom"
                local detail = ""

                -- Boost expiring weekly/monthly quotas with unused capacity.
                local longReset = longWindow and shared.parseIso(longWindow.reset_at) or nil
                local longActiveHrs = M.activeHoursUntil(longReset, now, sleepStart, sleepEnd)
                if longRem ~= nil and longRem >= 10 and longReset ~= nil and longReset > now then
                    if longActiveHrs <= 24 then
                        local urgency = (24 - longActiveHrs) / 24
                        score = score + 35 + longRem * 0.65 * (0.4 + urgency)
                        reason = "expiring_long"
                        detail = string.format("%d%% left · resets %s", math.floor(longRem + 0.5), shared.countdown(longWindow))
                    elseif longPct ~= nil and longPct >= 70 then
                        -- Conserve tight long-term budgets when plenty of waking time remains.
                        score = score - (longPct - 65) * 1.1
                        reason = "conserve"
                        detail = string.format("%d%% long-window used", math.floor(longPct + 0.5))
                    end
                end

                -- Factor in ai-usagebar's own --priorities projection when present.
                local cliRow = rankingRowFor(report, entry.id)
                if cliRow ~= nil and cliRow.status == "priority" then
                    local unused = tonumber(cliRow.unused_percent) or 0
                    score = score + math.min(45, unused * 0.45) + (cliRow.urgent and 25 or 0)
                    if reason == "headroom" then
                        reason = "priority"
                        local rem = tonumber(cliRow.remaining_percent) or longRem or 0
                        detail = string.format("%d%% left before reset", math.floor(rem + 0.5))
                    end
                end

                -- Prefer finishing an active 5h window that resets soon over leaving it unused.
                local sessionReset = session and shared.parseIso(session.reset_at) or nil
                if sessionActive and sessionRem ~= nil and sessionRem >= 10 and sessionReset ~= nil and sessionReset > now then
                    local sessHrs = M.activeHoursUntil(sessionReset, now, sleepStart, sleepEnd)
                    if sessHrs <= 3.5 then
                        score = score + 18 + (3.5 - sessHrs) * 6
                        if reason == "headroom" then
                            reason = "active_session"
                            detail = string.format("%d%% 5h left · resets %s", math.floor(sessionRem + 0.5), shared.countdown(session))
                        end
                    end
                elseif session ~= nil and not sessionActive then
                    -- Slight discount for unstarted 5h window when another active window has room.
                    score = score - 5
                end

                if detail == "" then
                    if longRem ~= nil then
                        detail = string.format("%d%% long-window left", math.floor(longRem + 0.5))
                    elseif sessionRem ~= nil then
                        detail = string.format("%d%% session left", math.floor(sessionRem + 0.5))
                    end
                end

                scored[#scored + 1] = {
                    entry = entry,
                    id = tostring(entry.id),
                    name = name,
                    score = score,
                    blocked = false,
                    reason = reason,
                    detail = detail,
                }
            end
        end
    end

    table.sort(scored, function(a, b)
        if a.score ~= b.score then return a.score > b.score end
        return a.id < b.id
    end)

    local best = nil
    for _, item in ipairs(scored) do
        if not item.blocked then
            best = item
            break
        end
    end
    return scored, best
end

-- Apply either the user's custom order or smart triage order.
function M.orderEntries(entries, customOrder, sortMode, report, sleepStart, sleepEnd, now)
    local copy = {}
    for i, entry in ipairs(entries) do copy[i] = entry end
    if #copy <= 1 then return copy end

    if sortMode == "smart" then
        local ranked = M.rankEntries(report, copy, sleepStart, sleepEnd, now)
        local out = {}
        for i, item in ipairs(ranked) do out[i] = item.entry end
        return out
    end

    local pos = {}
    if type(customOrder) == "table" then
        for i, id in ipairs(customOrder) do
            if type(id) == "string" and pos[id] == nil then pos[id] = i end
        end
    end
    local originalIndex = {}
    for i, entry in ipairs(copy) do originalIndex[entry] = i end

    table.sort(copy, function(a, b)
        local pa = pos[tostring(a.id)]
        local pb = pos[tostring(b.id)]
        if pa ~= nil and pb ~= nil then return pa < pb end
        if pa ~= nil then return true end
        if pb ~= nil then return false end
        return originalIndex[a] < originalIndex[b]
    end)
    return copy
end

-- Move `entryId` by `delta` (-1 up, +1 down) within the currently ordered list
-- and return a clean persisted order array.
function M.moveInOrder(orderedEntries, entryId, delta)
    local ids = {}
    local idx = nil
    for i, entry in ipairs(orderedEntries) do
        local id = tostring(entry.id)
        ids[i] = id
        if id == entryId then idx = i end
    end
    if idx == nil then return ids end
    local target = idx + delta
    if target < 1 or target > #ids then return ids end
    ids[idx], ids[target] = ids[target], ids[idx]
    return ids
end

return M
