--!nonstrict

local PREFIX = "esper."

local status = noctalia.state.get(PREFIX .. "status") or "idle"

local glyphs = {
  idle = "sparkles",
  -- "refresh" (not "loader"): the panel rejected loader because its 8-fold
  -- symmetry makes rotation look like flicker; refresh is asymmetric, and
  -- the widget is static per state anyway - this keeps the status language
  -- identical across surfaces
  thinking = "refresh",
  streaming = "refresh",
  searching = "refresh",
  fetching = "refresh",
  speaking = "volume-2",
  listening = "microphone",
  error = "alert-circle",
}

local colors = {
  idle = "on_surface",
  thinking = "primary",
  streaming = "primary",
  searching = "primary",
  fetching = "primary",
  speaking = "primary",
  listening = "error",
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
-- nikitapz/esper:chat" already owns the click, so a global onClick would be shadowed

noctalia.state.watch(PREFIX .. "status", function(newStatus)
  status = newStatus or "idle"
  apply()
end)
