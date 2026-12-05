--!nonstrict

-- The status visual language (glyph + color per state) is shared with the
-- panel via defs.STATUS_LANGUAGE; only the idle glyph differs here (the bar
-- keeps the brand sparkles). Per-surface exceptions are documented in defs.luau.

local SK = require("./state_keys.luau")

local defs = require("./defs.luau")
local safe = require("./safe.luau")(noctalia)

local status = noctalia.state.get(SK.status) or "idle"
-- A3/B4 indicator state: pending reminders + notifications delivered while no
-- panel was open (the bar widget API has no dot, so this rides the tooltip)
local remindersPending = tonumber(noctalia.state.get(SK.reminders_pending)) or 0
local noticesUnseen = tonumber(noctalia.state.get(SK.notices_unseen)) or 0

-- derived from the shared table so the two surfaces cannot drift apart; busy
-- states without their own glyph fall back to the busy glyph so unseen busy
-- states still read as activity
local glyphs = { idle = defs.STATUS_IDLE_GLYPH_WIDGET }
for st, spec in pairs(defs.STATUS_LANGUAGE) do
  if spec.glyph then glyphs[st] = spec.glyph end
end

local colors = {}
for st, spec in pairs(defs.STATUS_LANGUAGE) do
  colors[st] = spec.color or "on_surface"
end

local function apply()
  barWidget.setGlyph(glyphs[status] or defs.STATUS_BUSY_GLYPH)
  barWidget.setGlyphColor(colors[status] or "on_surface")
  -- minimal reflection of reminder/notice state: tooltip suffix only (the
  -- widget API exposes glyph/color/tooltip, no dot)
  local suffix = ""
  if remindersPending > 0 then
    suffix = suffix .. " · " .. remindersPending .. " reminder" .. (remindersPending == 1 and "" or "s")
  end
  if noticesUnseen > 0 then
    suffix = suffix .. " · " .. noticesUnseen .. " new notice" .. (noticesUnseen == 1 and "" or "s")
  end
  barWidget.setTooltip("Esper - " .. status .. suffix)
end

-- the watches below keep the three locals current (watches deliver every set,
-- own sets included), so update() must NOT re-read them: state.get re-parses
-- the value's JSON on every call, and a shell-called update runs on the bar's
-- tick - three parses per tick for values the watches already hold
function update()
  apply()
end

-- no onClick here: the manifest's [widget.actions] left = "panel-toggle
-- nikitapz/esper:chat" already owns the click, so a global onClick would be shadowed

safe.watch("status", SK.status, function(newStatus)
  status = newStatus or "idle"
  apply()
end)

safe.watch("reminders_pending", SK.reminders_pending, function(v)
  remindersPending = tonumber(v) or 0
  apply()
end)

safe.watch("notices_unseen", SK.notices_unseen, function(v)
  noticesUnseen = tonumber(v) or 0
  apply()
end)

-- budget-guard the shell-called update (safe.luau)
update = safe.guard("update", update)
