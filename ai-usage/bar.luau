--!nonstrict

local shared = require("./shared.luau")
local triage = require("./triage.luau")

local providerGlyph, baseProvider = shared.providerGlyph, shared.baseProvider
local fixedCountdown = shared.fixedCountdown
local ratio, headline, severityRole = shared.ratio, shared.headline, shared.severityRole
local isCritical, dualMetrics = shared.isCritical, shared.dualMetrics
local NO_FAILURE, asFailure = shared.NO_FAILURE, shared.asFailure
local unavailable = shared.unavailable

local vendor = tostring(noctalia.getConfig("vendor") or "auto")
local account = noctalia.string.trim(tostring(noctalia.getConfig("account") or ""))
local visualization = tostring(noctalia.getConfig("visualization") or "rings")
local showName = visualization == "named"
local limit = math.max(1, math.min(8, tonumber(noctalia.getConfig("provider_limit")) or 6))
local showLocal = noctalia.getConfig("show_local_endpoints") ~= false

local quotaWindow = tostring(noctalia.getConfig("quota_window") or "auto")
if quotaWindow ~= "session" and quotaWindow ~= "weekly" and quotaWindow ~= "monthly" then quotaWindow = "auto" end
local usageDisplay = tostring(noctalia.getConfig("usage_display") or "used")
if usageDisplay ~= "remaining" then usageDisplay = "used" end
local autoProviders = noctalia.getConfig("auto_providers")

local MAX_TOOLTIP_ROWS = 14
local isVertical = type(barWidget.isVertical) == "function" and barWidget.isVertical() or false

local report = nil
local failure = NO_FAILURE
local polling = false
local providerOrder = noctalia.state.get("provider_order") or {}
local sortMode = noctalia.state.get("sort_mode") or "custom"
local localEndpoints = noctalia.state.get("local_endpoints") or {}
local scrollOffset = 0
local scrollTargetId = nil

local filteredEntriesCache = nil
local readyEntriesCache = nil
local barQuotaEntriesCache = {}
local modelHeadlinesCache = {}

local function sleepHours()
    return tonumber(noctalia.getConfig("sleep_start_hour")) or 0,
           tonumber(noctalia.getConfig("sleep_end_hour")) or 8
end

local function invalidateCaches()
    filteredEntriesCache = nil
    readyEntriesCache = nil
    barQuotaEntriesCache = {}
    modelHeadlinesCache = {}
end

local function modelHeadlines(entry)
    if modelHeadlinesCache[entry] == nil then modelHeadlinesCache[entry] = shared.modelHeadlines(entry) end
    return modelHeadlinesCache[entry]
end

local function filteredEntries()
    if filteredEntriesCache ~= nil then return filteredEntriesCache end
    local all = shared.entries(report)
    if vendor ~= "auto" or autoProviders == nil
        or (type(autoProviders) == "table" and next(autoProviders) == nil) then
        filteredEntriesCache = all
        return all
    end
    local filtered = {}
    for _, entry in ipairs(all) do
        if type(autoProviders) == "table" then
            for _, id in ipairs(autoProviders) do
                if type(id) == "string" and (entry.id == id or baseProvider(entry.id) == id) then
                    filtered[#filtered + 1] = entry
                    break
                end
            end
        end
    end
    filteredEntriesCache = filtered
    return filtered
end

local function barQuotaEntry(entry)
    if baseProvider(entry.id) ~= "antigravity" then return entry end
    if barQuotaEntriesCache[entry] ~= nil then return barQuotaEntriesCache[entry] end
    local visible = {}
    for key, value in pairs(entry) do visible[key] = value end
    visible.metrics = {}
    for _, metric in ipairs(type(entry.metrics) == "table" and entry.metrics or {}) do
        if type(metric) == "table" and metric.model_pool ~= true and metric.label == "Gemini" then
            visible.metrics[#visible.metrics + 1] = metric
        end
    end
    barQuotaEntriesCache[entry] = visible
    return visible
end

local function capsuleMetric(entry) return shared.capsuleMetric(barQuotaEntry(entry), quotaWindow) end
local function gaugeMetrics(metrics, selected)
    if quotaWindow ~= "auto" then return selected, nil end
    return dualMetrics(metrics)
end

local function pinnedEntryId()
    if vendor == "auto" or account == "" then return vendor end
    return vendor .. "@" .. account
end

local function orderedReadyEntries()
    if readyEntriesCache ~= nil then return readyEntriesCache end
    local sleepStart, sleepEnd = sleepHours()
    readyEntriesCache = triage.orderEntries(filteredEntries(), providerOrder, sortMode, report, sleepStart, sleepEnd)
    return readyEntriesCache
end

local function displayedEntries()
    if vendor ~= "auto" then
        local all = filteredEntries()
        local wanted = pinnedEntryId()
        for _, entry in ipairs(all) do
            if entry.id == wanted then return { entry }, 0 end
        end
        return {}, 0
    end

    local ready = orderedReadyEntries()
    if scrollTargetId ~= nil then
        local found = false
        for index, entry in ipairs(ready) do
            if entry.id == scrollTargetId then
                scrollOffset = index - 1
                found = true
                break
            end
        end
        if not found then scrollTargetId = nil end
    end

    local picked = {}
    for i = 1, math.min(limit, #ready) do
        picked[i] = ready[(i - 1 + scrollOffset) % #ready + 1]
    end
    if #picked == 0 then return {}, 0 end
    if limit == 1 then return picked, 0 end
    return picked, #ready - #picked
end

local function providerLabel(entry)
    local name = tostring(entry.display_name or entry.name or entry.id or "")
    local short = name:match("^([^·]+)") or name
    return noctalia.string.trim(short)
end

local function pinnedAccountLabel(entry)
    local display = tostring(entry.display_name or "")
    local label = display:match("·%s*(.+)$")
    if label ~= nil then return noctalia.string.trim(label) end
    return tostring(entry.id or ""):match("@(.+)$") or ""
end

local function quotaBar(metric, width, height)
    if type(metric) ~= "table" then return nil end
    local percent = shared.displayPercent(metric, usageDisplay)
    if percent == nil then return nil end
    return ui.progress({
        progress = ratio(percent),
        width = width,
        height = height,
        radius = shared.cornerRadius(2),
        fill = severityRole(metric, "primary"),
        track = "on_surface/0.16",
    })
end

local function quotaGauges(shortMetric, weeklyMetric, width)
    local primary = quotaBar(shortMetric, width, weeklyMetric ~= nil and 3 or 4)
    local secondary = quotaBar(weeklyMetric, width, 3)
    if primary ~= nil and secondary ~= nil then
        return ui.column({ gap = 2, width = width, justify = "center" }, { primary, secondary })
    end
    return primary or secondary
end

local function miniGauge(percent, tint)
    local w, h = 4, 14
    local filled = math.max(0, math.min(h, math.floor(ratio(percent) * h + 0.5)))
    if percent > 0 and filled == 0 then filled = 1 end
    return ui.column({
        width = w, height = h, radius = shared.cornerRadius(2),
        fill = "on_surface/0.16", justify = "end", align = "stretch",
    }, {
        ui.box({ key = "level", width = w, height = filled, radius = shared.cornerRadius(2), fill = tint }),
    })
end

local function hideExhaustedValue(metric)
    return type(metric) == "table" and (tonumber(metric.percent) or 0) >= 100
        and fixedCountdown(metric) ~= ""
end

local function withCountdown(value, metric, vert)
    local usedPercent = type(metric) == "table" and tonumber(metric.percent) or 0
    if not isCritical(metric) and usedPercent < 90 then return value end
    local left = fixedCountdown(metric)
    if left == "" then return value end
    if vert then left = left:gsub(" ", "\n") end
    if value == nil then
        return ui.label({ text = left, maxLines = vert and 2 or 1,
            fontSize = vert and 10 or nil, textAlign = vert and "center" or nil,
            color = usedPercent >= 100 and "error" or "on_surface" })
    end
    local countdown = ui.label({ text = left, fontSize = 10,
        color = "on_surface_variant", maxLines = vert and 2 or 1, textAlign = vert and "center" or nil })
    return vert and ui.column({ gap = 2, align = "center" }, { value, countdown })
        or ui.row({ gap = 6, align = "center" }, { value, countdown })
end

local function openDetail(id, model)
    noctalia.state.set("selected", id)
    local detail = noctalia.getConfig("panel_view") == "provider"
    noctalia.state.set("bar_model", detail and model or nil)
    noctalia.state.set("bar_detail", detail)
    noctalia.togglePanel("magus/ai-usage:panel")
end

-- Ultra-compact ring chip: provider brand glyph + Tabler percentage-N ring.
local function ringChip(entry, refreshFailed, vert)
    local clean = barQuotaEntry(entry)
    local stale = clean.stale == true or (report ~= nil and report.stale == true)
    local identityColor = refreshFailed and "error" or stale and "secondary" or "on_surface"
    local glyph = ui.glyph({ name = providerGlyph(clean.id, clean.brand), size = 14, color = identityColor })

    if shared.readFailure(clean) then
        local nodes = { glyph, ui.glyph({ name = "alert-triangle", size = 13, color = "error" }) }
        return vert and ui.column({ gap = 2, align = "center" }, nodes)
            or ui.row({ gap = 3, align = "center" }, nodes)
    end

    local metric = shared.capsuleMetric(clean, quotaWindow)
    local displayPct = metric ~= nil and shared.displayPercent(metric, usageDisplay) or nil
    local usedPct = metric ~= nil and tonumber(metric.percent) or nil
    local ringColor = severityRole(metric, "primary")

    local nodes = { glyph }
    if displayPct ~= nil then
        nodes[#nodes + 1] = ui.glyph({
            name = triage.ringGlyph(displayPct),
            size = 15,
            color = ringColor,
            opacity = stale and 0.65 or 1,
        })
        if usedPct ~= nil and usedPct >= 100 then
            local left = fixedCountdown(metric)
            if left ~= "" then
                nodes[#nodes + 1] = ui.label({ text = left, fontSize = 10, color = "error", maxLines = 1 })
            end
        end
    else
        local bal = shared.balanceText(clean)
        nodes[#nodes + 1] = ui.label({ text = bal or "—", fontSize = 11, color = "on_surface_variant", maxLines = 1 })
    end

    return vert and ui.column({ gap = 2, align = "center" }, nodes)
        or ui.row({ gap = 3, align = "center" }, nodes)
end

local function providerChip(entry, refreshFailed, vert)
    if visualization == "rings" then
        return ringChip(entry, refreshFailed, vert), false
    end

    entry = barQuotaEntry(entry)
    local stale = entry.stale == true or (report ~= nil and report.stale == true)
    local identityColor = refreshFailed and "error" or stale and "secondary" or nil
    if shared.readFailure(entry) then
        local nodes = {
            ui.glyph({ name = providerGlyph(entry.id, entry.brand), color = "error" }),
            ui.label({ text = "—", color = "on_surface_variant" }),
        }
        return vert and ui.column({ gap = 2, align = "center" }, nodes)
            or ui.row({ gap = 4, align = "center" }, nodes), false
    end

    local metric = shared.capsuleMetric(entry, quotaWindow)
    local balance = metric == nil and shared.balanceText(entry) or nil
    local tint = severityRole(metric)
    local percent = shared.displayPercent(metric, usageDisplay)
    local text = metric ~= nil and shared.metricText(metric, usageDisplay) or (balance or "—")
    local fill = severityRole(metric, "primary")
    local glyph = ui.glyph({ name = providerGlyph(entry.id, entry.brand), color = identityColor })
    local valueNode = not hideExhaustedValue(metric) and ui.label({ text = text, color = tint, maxLines = 1 }) or nil

    if vert then
        local vertNodes = { glyph }
        if percent ~= nil and visualization == "gauge" then
            vertNodes[#vertNodes + 1] = miniGauge(percent, fill)
        end
        local reading = withCountdown(valueNode, metric, true)
        if reading ~= nil then vertNodes[#vertNodes + 1] = reading end
        return ui.column({ gap = 2, align = "center" }, vertNodes), false
    end

    local nameText = providerLabel(entry)
    local name = showName and nameText ~= "" and ui.label({
        text = nameText, color = "on_surface_variant", maxLines = 1, maxWidth = 120,
    }) or nil

    local nodes = { glyph }
    if name ~= nil then nodes[#nodes + 1] = name end
    local reading = withCountdown(valueNode, metric, false)
    if reading ~= nil then nodes[#nodes + 1] = reading end
    if visualization == "gauge" then
        local shortMetric, weeklyMetric = gaugeMetrics(entry.metrics, metric)
        local barNode = quotaGauges(shortMetric, weeklyMetric, 28)
        if barNode == nil and percent ~= nil then barNode = quotaGauges(metric, nil, 28) end
        if barNode ~= nil then nodes[#nodes + 1] = barNode end
    end
    return ui.row({ gap = 5, align = "center" }, nodes), false
end

local function localEndpointsIndicator()
    if not showLocal or type(localEndpoints) ~= "table" or #localEndpoints == 0 then return nil end
    local serving, online = 0, 0
    for _, ep in ipairs(localEndpoints) do
        if type(ep) == "table" then
            if ep.state == "serving" then serving = serving + 1; online = online + 1
            elseif ep.state == "stopped" or ep.state == "voice" then online = online + 1 end
        end
    end
    local color = serving > 0 and "primary" or (online > 0 and "on_surface_variant" or "error")
    return ui.glyph({ name = "server", size = 14, color = color })
end

local function formatMetric(metric)
    if metric == nil then return "" end
    local value = shared.metricText(metric, usageDisplay)
    local left = shared.resetDescription(metric, true)
    if left ~= "" then value = value .. " · " .. left end
    return value
end

local function tooltipSummary(allOrdered)
    local rows = {}
    local sleepStart, sleepEnd = sleepHours()
    if noctalia.getConfig("show_priorities") ~= false and #allOrdered > 1 then
        local _, best = triage.rankEntries(report, allOrdered, sleepStart, sleepEnd)
        if best ~= nil then
            local rec = best.name .. (best.detail ~= "" and (" · " .. best.detail) or "")
            rows[#rows + 1] = { key = noctalia.tr("ui.use_now"), value = rec }
        end
    end

    for _, entry in ipairs(allOrdered) do
        if #rows >= MAX_TOOLTIP_ROWS then break end
        local title = tostring(entry.display_name or entry.name or entry.id or "")
        local clean = barQuotaEntry(entry)
        local shortM, longM = dualMetrics(clean.metrics)
        if shortM ~= nil and longM ~= nil then
            local summary = shared.metricText(shortM, usageDisplay) .. " (5h) · " .. shared.metricText(longM, usageDisplay) .. " (7d)"
            local left = shared.countdown(shortM)
            if left ~= "" then summary = summary .. " · " .. left end
            rows[#rows + 1] = { key = title, value = summary }
        else
            local m = capsuleMetric(entry)
            local text = m ~= nil and formatMetric(m) or (shared.balanceText(clean) or noctalia.tr("ui.no_usage"))
            rows[#rows + 1] = { key = title, value = text }
        end
    end

    if type(localEndpoints) == "table" and #localEndpoints > 0 then
        for _, ep in ipairs(localEndpoints) do
            if #rows >= MAX_TOOLTIP_ROWS then break end
            if type(ep) == "table" then
                rows[#rows + 1] = {
                    key = tostring(ep.name or "Local"),
                    value = tostring(ep.state or "offline") .. (ep.detail ~= "" and (" · " .. tostring(ep.detail)) or ""),
                }
            end
        end
    end

    if #rows == 0 then return noctalia.tr("ui.title") end
    return rows
end

local function render()
    if report == nil and failure.code ~= "" then
        barWidget.render(ui.row({ gap = 4, align = "center" }, {
            ui.glyph({ name = "brain", size = 14, color = "error" }),
            ui.label({ text = "!", color = "error" }),
        }))
        barWidget.setTooltip(noctalia.tr("ui.error." .. failure.code))
        return
    end

    local picked, hidden = displayedEntries()
    if #picked == 0 then
        local localNode = localEndpointsIndicator()
        if localNode ~= nil then
            barWidget.render(ui.row({ gap = 4, align = "center" }, { localNode }))
            barWidget.setTooltip(tooltipSummary({}))
            return
        end
        barWidget.render(ui.row({ gap = 4, align = "center" }, {
            ui.glyph({ name = polling and "loader-2" or "brain", size = 14, color = "on_surface_variant" }),
            ui.label({ text = "—", color = "on_surface_variant" }),
        }))
        barWidget.setTooltip(noctalia.tr(polling and "ui.refreshing" or "ui.waiting"))
        return
    end

    local refreshFailed = failure.code ~= ""
    local children = {}
    for _, entry in ipairs(picked) do
        local chip = providerChip(entry, refreshFailed, isVertical)
        children[#children + 1] = ui.row({
            key = "chip-" .. tostring(entry.id),
            align = "center",
            onClick = function() openDetail(entry.id, nil) end,
        }, { chip })
    end

    if hidden > 0 then
        children[#children + 1] = ui.label({
            text = "+" .. tostring(hidden),
            fontSize = 10,
            color = "on_surface_variant",
            maxLines = 1,
        })
    end

    local localNode = localEndpointsIndicator()
    if localNode ~= nil then
        children[#children + 1] = ui.box({
            width = isVertical and 12 or 1,
            height = isVertical and 1 or 12,
            fill = "outline_variant/0.30",
        })
        children[#children + 1] = localNode
    end

    local container = isVertical and ui.column or ui.row
    local gap = visualization == "rings" and (isVertical and 6 or 9) or (isVertical and 6 or 10)
    barWidget.render(container({ gap = gap, align = "center" }, children))
    barWidget.setTooltip(tooltipSummary(orderedReadyEntries()))
end

noctalia.state.watch("report", function(value)
    if type(value) == "table" then
        report = value
        failure = NO_FAILURE
        invalidateCaches()
        render()
    end
end)

noctalia.state.watch("error", function(value)
    failure = asFailure(value)
    render()
end)

noctalia.state.watch("polling", function(value)
    polling = value == true
    render()
end)

noctalia.state.watch("provider_order", function(value)
    if type(value) == "table" then
        providerOrder = value
        invalidateCaches()
        render()
    end
end)

noctalia.state.watch("sort_mode", function(value)
    if value == "custom" or value == "smart" then
        sortMode = value
        invalidateCaches()
        render()
    end
end)

noctalia.state.watch("local_endpoints", function(value)
    if type(value) == "table" then
        localEndpoints = value
        render()
    end
end)

function onClick()
    noctalia.state.set("bar_detail", false)
    noctalia.togglePanel("magus/ai-usage:panel")
end

function onConfigChanged()
    vendor = tostring(noctalia.getConfig("vendor") or "auto")
    account = noctalia.string.trim(tostring(noctalia.getConfig("account") or ""))
    visualization = tostring(noctalia.getConfig("visualization") or "rings")
    showName = visualization == "named"
    limit = math.max(1, math.min(8, tonumber(noctalia.getConfig("provider_limit")) or 6))
    showLocal = noctalia.getConfig("show_local_endpoints") ~= false
    quotaWindow = tostring(noctalia.getConfig("quota_window") or "auto")
    if quotaWindow ~= "session" and quotaWindow ~= "weekly" and quotaWindow ~= "monthly" then quotaWindow = "auto" end
    usageDisplay = tostring(noctalia.getConfig("usage_display") or "used")
    if usageDisplay ~= "remaining" then usageDisplay = "used" end
    autoProviders = noctalia.getConfig("auto_providers")
    invalidateCaches()
    render()
end

function onOrientationChanged(vertical)
    isVertical = vertical == true
    render()
end

function update()
    render()
end

report = noctalia.state.get("report")
failure = asFailure(noctalia.state.get("error"))
polling = noctalia.state.get("polling") == true
noctalia.setUpdateInterval(30000)
render()
