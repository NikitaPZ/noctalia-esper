--!nonstrict

-- The status visual language (glyph + color per state) is shared with the
-- panel via defs.STATUS_LANGUAGE; only the idle glyph differs here (the bar
-- keeps the brand sparkles). Per-surface exceptions are documented in defs.luau.

local PREFIX = "esper."

local defs = require("./defs.luau")

local status = noctalia.state.get(PREFIX .. "status") or "idle"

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
  barWidget.setTooltip("Esper - " .. status)
end

function update()
  status = noctalia.state.get(PREFIX .. "status") or "idle"
  apply()
end

-- no onClick here: the manifest's [widget.actions] left = "panel-toggle
-- nikitapz/esper:chat" already owns the click, so a global onClick would be shadowed

noctalia.state.watch(PREFIX .. "status", function(newStatus)
  status = newStatus or "idle"
  apply()
end)
