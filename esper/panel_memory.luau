-- panel_memory.luau - the memory view + its helpers, extracted from
-- panel.luau. Shares tokens/primitives/state through P; panel.luau calls
-- P.renderMemory / P.moveMemSel / P.startMemEdit / P.submitMemEdit /
-- P.flatMemoryEntries.
return function(noctalia, P)

-- flatMemoryEntries so the selection index space is exactly the render order
-- (groups sorted like renderMemory sorts them: Other bucket pinned last,
-- otherwise newest-touched group first; entries within a group by updated_at)
local function memoryGroups(mem)
  local groups, byTopic = {}, {}
  for _, e in ipairs(mem) do
    local topic = type(e.topic) == "string" and e.topic ~= "" and e.topic or P.defs.MEMORY_TOPIC_OTHER
    local g = byTopic[topic]
    if not g then
      g = { topic = topic, entries = {}, last = 0 }
      byTopic[topic] = g
      table.insert(groups, g)
    end
    table.insert(g.entries, e)
    local ts = tonumber(e.updated_at) or 0
    if ts > g.last then g.last = ts end
  end
  table.sort(groups, function(a, b)
    local aOther = a.topic == P.defs.MEMORY_TOPIC_OTHER
    local bOther = b.topic == P.defs.MEMORY_TOPIC_OTHER
    if aOther ~= bOther then return bOther end -- the fallback bucket pins last
    if a.last ~= b.last then return a.last > b.last end -- newest-touched group first
    return a.topic < b.topic -- deterministic tie-break
  end)
  for _, g in ipairs(groups) do
    table.sort(g.entries, function(a, b) return (tonumber(a.updated_at) or 0) > (tonumber(b.updated_at) or 0) end)
  end
  return groups
end

-- THE flat index space of the memory view: the entries the view actually
-- renders, in render order (skipping entries inside collapsed topic groups).
-- render, keyboard movement, scroll reveal, hover, and Enter all resolve
-- memSel through this list, so a collapsed section can never desync them.
local function flatMemoryEntries()
  local mem = noctalia.state.get(P.SK.memory) or {}
  local flat = {}
  for _, g in ipairs(memoryGroups(mem)) do
    if P.collapsedSections["memsec-" .. g.topic] ~= true then
      for _, e in ipairs(g.entries) do
        table.insert(flat, e)
      end
    end
  end
  return flat
end

-- move the memory selection by step within the flat expanded list; same
-- wrap/stale-clamp semantics as moveHistSel
local function moveMemSel(step, wrap)
  if not P.showMemory then return false end
  local flat = flatMemoryEntries()
  if #flat == 0 then return false end
  if P.memSel ~= nil then P.memSel = math.max(1, math.min(P.memSel, #flat)) end
  local target
  if P.memSel == nil then
    target = step > 0 and 1 or #flat -- first press selects from the near end
  else
    target = P.memSel + step
    if target < 1 or target > #flat then
      if not wrap then return false end
      target = target < 1 and #flat or 1
    end
  end
  if target == P.memSel then return false end
  P.memSel = target
  P.memSelFromKeys = true
  -- un-collapsing the target's topic group is kept as a defensive measure for
  -- a stale selection: the selection must never point at a chip not rendered
  local e = flat[target]
  local topic = type(e.topic) == "string" and e.topic ~= "" and e.topic or P.defs.MEMORY_TOPIC_OTHER
  P.collapsedSections["memsec-" .. topic] = nil
  return true
end

-- start inline editing of a memory entry: the card click path and the Enter
-- key share it
local function startMemEdit(e)
  P.memEditKey = tostring(e.key)
  P.memEditDraft = tostring(e.content or "")
  P.memEditInputKey = P.memEditInputKey + 1 -- re-create the input node with focus = true
  P.render()
end

-- commit the inline edit through the service; memorySave upserts by key and
-- keeps the existing topic on update
local function submitMemEdit()
  if P.memEditKey == nil then return end
  local key, content = P.memEditKey, P.memEditDraft
  P.memEditKey = nil
  -- the entry may have been forgotten while its edit was open: never resurrect it
  local stillThere = false
  for _, e in ipairs(noctalia.state.get(P.SK.memory) or {}) do
    if tostring(e.key) == key then stillThere = true break end
  end
  if stillThere and content:gsub("^%s+", ""):gsub("%s+$", "") ~= "" then
    noctalia.state.set(P.SK.edit_memory, { key = key, content = content })
  end
  P.render()
end

local function renderMemory()
  local mem = noctalia.state.get(P.SK.memory) or {}
  -- group by topic for display only (recall/eviction stay flat): entries with
  -- a nil/empty topic land in the MEMORY_TOPIC_OTHER bucket, pinned last
  local groups = memoryGroups(mem)
  -- the flat expanded list is the memSel index space; clamp a stale selection
  -- (forgets or a collapsed section shrink the list)
  local flat = flatMemoryEntries()
  if P.memSel ~= nil then P.memSel = math.max(1, math.min(P.memSel, #flat)) end
  local flatPos = {}
  for i, e in ipairs(flat) do flatPos["mem-" .. tostring(e.key)] = i end
  local children = {}
  table.insert(children, P.hint("Remembered facts (" .. #mem .. ")" .. (#mem > 0 and " · Up/Down to select, Enter to edit" or "")))
  if #mem == 0 then
    table.insert(children, P.ui.label({ text = "No memories yet.", fontSize = P.T_CAP, color = P.C.faint }))
  end
  for _, g in ipairs(groups) do
    if #g.entries > 0 then
      -- collapsible topic section, same disclosure pattern as the history day groups
      local skey = "memsec-" .. g.topic
      table.insert(children, P.sectionHeader(skey, g.topic .. " (" .. #g.entries .. ")"))
      if P.collapsedSections[skey] ~= true then
        for _, e in ipairs(g.entries) do
          local mkey = "mem-" .. tostring(e.key)
          -- the selection IS the highlight: hover sets the selection itself
          -- (onCardHover), so exactly one chip is highlighted at any time
          local sel = P.memSel == flatPos[mkey]
          local editing = P.memEditKey ~= nil and P.memEditKey == tostring(e.key)
          local cardChildren = {
            P.ui.row({ gap = P.GAP, align = "center" }, {
              P.ui.label({ text = tostring(e.key), fontSize = P.T_CAP, color = P.C.accent, fontWeight = "semibold", flexGrow = 1 }),
              P.iconBtn("forget-" .. tostring(e.key), "trash", "Forget", function()
                if P.memEditKey == tostring(e.key) then P.memEditKey = nil end
                noctalia.state.set(P.SK.forget_memory, tostring(e.key))
              end),
            }),
          }
          if editing then
            -- inline edit: same pattern as the provider API-key field; the
            -- input's onSubmit and the captured Enter chord share submitMemEdit
            table.insert(cardChildren, P.ui.row({ gap = P.GAP, align = "center" }, {
              P.ui.input({
                key = "mem-edit-" .. P.memEditInputKey, value = P.memEditDraft, flexGrow = 1, fontSize = P.T_CAP, focus = true,
                placeholder = P.tr("memory_edit_ph", "Memory text..."),
                onChange = function(v)
                  if type(v) == "table" then P.memEditDraft = tostring(v.value or "") else P.memEditDraft = tostring(v or "") end
                end,
                onSubmit = function() submitMemEdit() end,
              }),
              P.iconBtn("mem-save-" .. tostring(e.key), "check", P.tr("memory_save_btn", "Save"), function() submitMemEdit() end, "primary"),
              P.iconBtn("mem-cancel-" .. tostring(e.key), "x", P.tr("memory_cancel_btn", "Cancel"), function() P.memEditKey = nil P.render() end),
            }))
          else
            table.insert(cardChildren, P.ui.label({ text = tostring(e.content), fontSize = P.T_CAP, color = P.C.soft, maxWidth = P.W_CARD }))
          end
          table.insert(children, P.card(mkey, cardChildren, sel and P.C.hover or P.C.chrome, {
            border = sel and P.C.hover_border or P.C.hairline,
            onClick = function() startMemEdit(e) end,
            onHover = "onCardHover", -- stable name: inline fns re-register per render and would drop hover
            tooltip = "Edit this memory",
          }))
        end
      end
    end
  end
  local sp = P.scrollProps()
  -- reveal the selected chip only when the selection moved by keyboard (or by
  -- parking on view entry); a hover-driven selection must not yank the scroll
  if P.memSelFromKeys and P.memSel ~= nil and flat[P.memSel] then
    sp.revealKey = "mem-" .. tostring(flat[P.memSel].key)
  end
  return P.ui.scroll(sp, children)
end

-- reasoning effort dropdown lives in the header row, to the right of the
-- model select (not in the chat input row). The service keeps the
-- reasoning_effort state pointed at the CURRENT model's own effort (persisted
-- per model, defaulting to the preset recommendation; the model watch re-renders
-- this dropdown on every model switch). Options follow the selected model: the
-- defs preset ladder for its id, minus the values the service has learned this
-- model rejects; "default" (omit the parameter) is always first.

return {
  flatMemoryEntries = flatMemoryEntries,
  memoryGroups = memoryGroups,
  moveMemSel = moveMemSel,
  renderMemory = renderMemory,
  startMemEdit = startMemEdit,
  submitMemEdit = submitMemEdit,
}
end
