-- panel_history.luau - the history view + its helpers, extracted from
-- panel.luau. Shares the panel's design tokens, primitives and mutable UI state
-- through the P context table (ui included as P.ui). render() in panel.luau
-- calls P.renderHistory; keyboard paths call P.loadConversation / P.moveHistSel /
-- P.runHistorySearch / P.flatHistoryConvs / P.emptyGreeting.
return function(noctalia, P)

-- flat conversations list the history view and the keyboard selection share
local function histConvs()
  return P.sget(P.SK.conversations) or {}
end

-- group the flat newest-first conversations into local calendar day groups,
-- newest day first (the first sighting of a day key fixes the group order).
-- Shared by the render and the flat-list builder so the two can never
-- disagree about which conversations are visible and in what order.
local function dayGroups(convs, now)
  local todayT = os.date("*t", now)
  local todayKey = P.dayKey(now)
  -- yesterday via normalized date math (day - 1), not now - 86400 (DST-safe)
  local yesterdayKey = P.dayKey(os.time({ year = todayT.year, month = todayT.month, day = todayT.day - 1, hour = 12 }))
  local groups = {}
  local byKey = {}
  for _, c in ipairs(convs) do
    local ts = tonumber(c.created_at) or 0
    local dk = P.dayKey(ts)
    local g = byKey[dk]
    if not g then
      g = {
        key = dk,
        title = dk == todayKey and "Today" or (dk == yesterdayKey and "Yesterday" or os.date("%b %d", ts)),
        convs = {},
      }
      byKey[dk] = g
      table.insert(groups, g)
    end
    table.insert(g.convs, c)
  end
  return groups
end

-- the conversations the history view shows: the published list, filtered by
-- the A4 search when a query is active (match map from the spawned search)
local function visibleHistConvs()
  local convs = histConvs()
  if P.histQuery ~= "" and type(P.histMatch) == "table" then
    local out = {}
    for _, c in ipairs(convs) do
      if P.histMatch[tostring(c.id)] ~= nil then table.insert(out, c) end
    end
    return out
  end
  return convs
end

-- the pinned/rest split behind both the render and the selection space: pinned
-- chips live in their own section above the day groups, newest-first within it
local function splitPinned(convs)
  local pinned, rest = {}, {}
  for _, c in ipairs(convs) do
    if c.pinned == true then table.insert(pinned, c) else table.insert(rest, c) end
  end
  return pinned, rest
end

-- THE flat index space of the history view: the conversations the view
-- actually renders, in render order (pinned section first, then day groups,
-- skipping conversations inside collapsed sections). render, keyboard
-- movement, scroll reveal, hover, and Enter all resolve histSel through this
-- list, so a collapsed day group can never desync them from each other.
local function flatHistoryConvs()
  local flat = {}
  local pinned, rest = splitPinned(visibleHistConvs())
  if P.collapsedSections["pinned"] ~= true then
    for _, c in ipairs(pinned) do
      table.insert(flat, c)
    end
  end
  for _, g in ipairs(dayGroups(rest, os.time())) do
    if P.collapsedSections["day-" .. g.key] ~= true then
      for _, c in ipairs(g.convs) do
        table.insert(flat, c)
      end
    end
  end
  return flat
end

-- move the history selection by step within the flat expanded list; wrap
-- only on a discrete press (a held repeat stops at the ends, file-search
-- semantics). Un-collapsing the target's day group is kept as a defensive
-- measure for a stale selection: the selection must never point at a chip
-- that is not rendered.
local function moveHistSel(step, wrap)
  if not P.showHistory then return false end
  local convs = flatHistoryConvs()
  if #convs == 0 then return false end
  -- clamp a stale selection (a collapsed group or a delete shrinks the list)
  if P.histSel ~= nil then P.histSel = math.max(1, math.min(P.histSel, #convs)) end
  local target
  if P.histSel == nil then
    target = step > 0 and 1 or #convs -- first press selects from the near end
  else
    target = P.histSel + step
    if target < 1 or target > #convs then
      if not wrap then return false end
      target = target < 1 and #convs or 1
    end
  end
  if target == P.histSel then return false end
  P.histSel = target
  P.histSelFromKeys = true
  -- un-collapse the section the target lives in: pinned chips sit in their
  -- own "pinned" section, everything else in its created-at day group
  local c = convs[target]
  if c.pinned == true then
    P.collapsedSections["pinned"] = nil
  else
    P.collapsedSections["day-" .. P.dayKey(tonumber(c.created_at) or 0)] = nil
  end
  return true
end

-- THE topic grouping of the memory view, shared by renderMemory and
-- flatMemoryEntries so the selection index space is exactly the render order
-- (groups sorted like renderMemory sorts them: Other bucket pinned last,
-- otherwise newest-touched group first; entries within a group by updated_at)

-- load a conversation by id: the card click path and the Enter key share it
local function loadConversation(id)
  -- the live chip IS the current chat: flip back to it, no round-trip (the
  -- load_conv watch would archive the live chat first and wipe it)
  if id == P.defs.LIVE_CONV_ID then
    P.showHistory = false
    P.render()
    return
  end
  noctalia.state.set(P.SK.load_conv, tostring(id))
  P.showHistory = false
  P.render()
end

-- ===== Attach chips (A2) =====
-- Two attach paths, no mini-card: the paperclip opens the system file picker
-- via the xdg-desktop-portal FileChooser (openSystemPicker below), and Ctrl+V
-- is a smart paste that triages the clipboard offers (smartPaste below).
-- Staged files live under <dataDir>/attachments/staging until send; the service
-- moves them into attachments/<conv-id>/ and the daemon base64-encodes images
-- at compose time (POST /chat/compose). The panel only ever ships file
-- REFERENCES to the service.
-- P.normalizeToolPath is reused from tools.luau (same zone logic as read_file);
-- the service re-validates authoritatively on send anyway. The probe below
-- assigns P.normalizeToolPath directly (panel.luau wires its own probe first).
do
  -- same require trick as textrender.luau: CLI wants extensionless, Noctalia literal
  local mod
  local ok1, m1 = pcall(require, "./tools")
  if ok1 and type(m1) == "function" then mod = m1 else
    local ok2, m2 = pcall(require, "./tools.luau")
    if ok2 and type(m2) == "function" then mod = m2 end
  end
  if type(mod) == "function" then
    local t = mod(noctalia, { M = {}, PREFIX = P.PREFIX, defs = P.defs })
    if type(t) == "table" and type(t.normalizeToolPath) == "function" then
      P.normalizeToolPath = t.normalizeToolPath
    end
  end
end

-- PROTOCOL 13 - the old spawned HIST_SEARCH_SCRIPT) and answers NDJSON
-- {id, rank, snippet} lines, so the callback never scans a big JSON;
-- ~250ms debounce via the frame tick
local function runHistorySearch(q)
  local outName = "hist-search-" .. tostring(math.floor(noctalia.nowMs() or os.time())) .. ".tmp"
  P.fsReq("/fs/search-history", { q = q, out = outName }, function(status, body)
    local matches = {}
    if status == 200 then
      local ok, res = pcall(noctalia.json.decode, body or "")
      local file = ok and type(res) == "table" and type(res.file) == "string" and res.file or nil
      local text = ""
      if file then
        local dir = noctalia.pluginDataDir()
        if type(dir) == "string" and dir ~= "" then
          text = noctalia.readFile(dir .. "/" .. file) or ""
          pcall(noctalia.removeFile, dir .. "/" .. file)
        end
      else
        text = body or ""
      end
      for line in text:gmatch("[^\n]+") do
        local ok2, r = pcall(noctalia.json.decode, line)
        if ok2 and type(r) == "table" and type(r.id) == "string" then
          matches[r.id] = type(r.snippet) == "string" and r.snippet or ""
        end
      end
    end
    P.histMatch = matches
    P.render()
  end)
end

-- time-of-day greeting for the empty chat state; returns title, subtitle.
-- The item pick is seeded by day-of-year so it is stable across renders within
-- one calendar day and rotates daily; pure local computation via os.date, well
-- inside the async callback CPU budget.
local function emptyGreeting()
  local t = os.date("*t")
  local h = t.hour
  for _, b in ipairs(P.defs.GREETINGS) do
    local wraps = b.fromHour >= b.toHour -- night bucket wraps midnight
    local inBucket = wraps and (h >= b.fromHour or h < b.toHour) or (h >= b.fromHour and h < b.toHour)
    if inBucket and #b.items > 0 then
      local item = b.items[(t.yday + b.fromHour) % #b.items + 1]
      return item.title, item.subtitle
    end
  end
  return "Ask anything", "Search, files, memory, or just chat."
end

local function renderHistory()
  local convs = visibleHistConvs()
  -- the flat expanded list is the histSel index space; clamp a stale
  -- selection against it (deletes or a collapsed group shrink the list)
  local flat = flatHistoryConvs()
  if P.histSel ~= nil then P.histSel = math.max(1, math.min(P.histSel, #flat)) end
  local children = {}
  table.insert(children, P.hint("Saved conversations (" .. #convs .. ")" .. (#convs > 0 and " · Up/Down to select, Enter to open" or "")))
  if #convs == 0 then
    table.insert(children, P.ui.label({
      text = P.histQuery ~= "" and type(P.histMatch) == "table"
        and P.tr("history_no_match", "No conversations match.")
        or "No conversations yet.",
      fontSize = P.T_CAP, color = P.C.faint,
    }))
  end
  local now = os.time()
  -- card key -> flat index, resolved through the same list the selection
  -- lives in, so the highlight can never disagree with moveHistSel/reveal
  local flatPos = {}
  for i, c in ipairs(flat) do flatPos["conv-" .. tostring(c.id)] = i end
  -- pinned chips render in their own section above the day groups; both
  -- sections share one card builder so the selection highlight (resolved
  -- through flatPos) can never disagree with what the render actually shows
  local pinned, rest = splitPinned(convs)
  local function convCard(c)
    local ts = tonumber(c.created_at) or 0
    local date = ts > 0 and P.relTime(ts, now) or ""
    local meta = date .. " · " .. tostring(c.count or 0) .. " msgs"
    if type(c.model) == "string" and c.model ~= "" then meta = meta .. " · " .. c.model end
    local ckey = "conv-" .. tostring(c.id)
    -- the selection IS the highlight: hover sets the selection itself
    -- (onCardHover), so exactly one chip is highlighted at any time
    local sel = P.histSel == flatPos[ckey]
    local cardChildren = {
      P.ui.label({ text = tostring(c.title) .. (c.id == P.defs.LIVE_CONV_ID and " (current)" or ""), fontSize = P.T_BODY, color = P.C.text, maxWidth = P.W_CARD }),
      P.ui.row({ gap = P.GAP, align = "center" }, {
        P.ui.label({ text = meta, fontSize = P.T_CAP, color = P.C.dim, flexGrow = 1 }),
        -- the live chip is not archived yet, so there is nothing to pin onto
        c.id ~= P.defs.LIVE_CONV_ID and P.iconBtn("pin-" .. tostring(c.id),
          c.pinned == true and "pinned-off" or "pin", -- pin-off is not a Tabler icon (renders the missing-glyph skull)
          c.pinned == true and P.tr("history_unpin", "Unpin") or P.tr("history_pin", "Pin to top"),
          function() noctalia.state.set(P.SK.pin_conv, tostring(c.id)) end) or nil,
        P.iconBtn("exp-" .. tostring(c.id), "download", P.tr("export_md", "Export as Markdown"), function()
          noctalia.state.set(P.SK.export_conv, tostring(c.id))
        end),
        P.iconBtn("del-" .. tostring(c.id), "trash", "Delete", function()
          noctalia.state.set(P.SK.delete_conv, tostring(c.id))
        end),
      }),
    }
    -- A4: while a search is active, show the one-line match snippet
    local snippet = type(P.histMatch) == "table" and P.histMatch[tostring(c.id)] or nil
    if P.histQuery ~= "" and type(snippet) == "string" and snippet ~= "" then
      table.insert(cardChildren, P.ui.label({ text = snippet, fontSize = P.T_CAP, color = P.C.faint, maxWidth = P.W_CARD }))
    end
    table.insert(children, P.card(ckey, cardChildren, sel and P.C.hover or P.C.chrome, {
      border = sel and P.C.hover_border or P.C.hairline,
      onClick = function() loadConversation(c.id) end,
      onHover = "onCardHover", -- stable name: inline fns re-register per render and would drop hover
      tooltip = "Load this conversation" .. (ts > 0 and (" · " .. os.date("%Y-%m-%d %H:%M", ts)) or ""),
    }))
  end
  -- pinned chips in their own collapsible section above the day groups; the
  -- header carries its own count and dayGroups runs on the rest only, so a
  -- pinned chip never double-lists inside its old day group
  local groups = dayGroups(rest, now)
  if #pinned > 0 then
    table.insert(children, P.sectionHeader("pinned", P.tr("history_pinned", "Pinned") .. " (" .. #pinned .. ")"))
    if P.collapsedSections["pinned"] ~= true then
      for _, c in ipairs(pinned) do convCard(c) end
    end
  end
  for _, g in ipairs(groups) do
    local hkey = "day-" .. g.key
    table.insert(children, P.sectionHeader(hkey, g.title .. " (" .. #g.convs .. ")"))
    if P.collapsedSections[hkey] ~= true then
      for _, c in ipairs(g.convs) do convCard(c) end
    end
  end
  local sp = P.scrollProps()
  -- reveal the selected chip only when the selection moved by keyboard (or by
  -- parking on view entry); a hover-driven selection must not yank the scroll
  if P.histSelFromKeys and P.histSel ~= nil and flat[P.histSel] then
    sp.revealKey = "conv-" .. tostring(flat[P.histSel].id)
  end
  -- A4 filter input pinned above the day groups (empty query = full list).
  -- The header's segmented row contributes bottom = GAP and the spacer above
  -- the view adds another GAP, so this row's own top = GAP brings the
  -- header -> search clearance to 3*GAP, matching every other tab
  local filterRow = P.ui.row({ key = "hist-filter-row", gap = P.GAP, padding = { left = P.EDGE, right = P.EDGE, top = P.GAP, bottom = P.GAP }, align = "center" }, {
    P.ui.input({
      key = "hist-filter", value = P.histQuery, flexGrow = 1, fontSize = P.T_CAP,
      placeholder = P.tr("history_search_ph", "Search history..."),
      onChange = function(v)
        local q = type(v) == "table" and tostring(v.value or "") or tostring(v or "")
        P.histQuery = q
        if q == "" then
          P.histMatch = nil
          P.histSearchPending = nil
        else
          P.histSearchPending = { q = q, at = (noctalia.nowMs() or 0) + 250 } -- ~250ms debounce
        end
        P.render()
      end,
    }),
    P.histQuery ~= "" and P.iconBtn("hist-clear", "x", P.tr("history_clear", "Clear search"), function()
      P.histQuery = ""
      P.histMatch = nil
      P.histSearchPending = nil
      P.render()
    end) or nil,
  })
  return P.ui.column({ key = "hist-view", flexGrow = 1, gap = P.GAP_NONE, align = "stretch" }, {
    filterRow,
    P.ui.scroll(sp, children),
  })
end

return {
  dayGroups = dayGroups,
  emptyGreeting = emptyGreeting,
  flatHistoryConvs = flatHistoryConvs,
  histConvs = histConvs,
  loadConversation = loadConversation,
  moveHistSel = moveHistSel,
  renderHistory = renderHistory,
  runHistorySearch = runHistorySearch,
  visibleHistConvs = visibleHistConvs,
}
end
