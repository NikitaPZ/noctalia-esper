--!nonstrict

local PREFIX = "esper."

local status = noctalia.state.get(PREFIX .. "status") or "idle"

local glyphs = {
  idle = "sparkles",
  thinking = "loader",
  streaming = "loader",
  searching = "loader",
  fetching = "loader",
  speaking = "volume-2",
  error = "alert-circle",
}

local colors = {
  idle = "on_surface",
  thinking = "primary",
  streaming = "primary",
  searching = "primary",
  fetching = "primary",
  speaking = "primary",
  error = "error",
}

local function apply()
  barWidget.setGlyph(glyphs[status] or "sparkles")
  barWidget.setGlyphColor(colors[status] or "on_surface")
  barWidget.setTooltip("Esper - " .. status)
end

function update()
  status = noctalia.state.get(PREFIX .. "status") or "idle"
  apply()
end

-- no onClick here: the manifest's [widget.actions] left = "panel-toggle
-- me/esper:chat" already owns the click, so a global onClick would be shadowed

noctalia.state.watch(PREFIX .. "status", function(newStatus)
  status = newStatus or "idle"
  apply()
end)
