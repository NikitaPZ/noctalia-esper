--!nonstrict

local PREFIX = "mchat."

local status = noctalia.state.get(PREFIX .. "status") or "idle"

local glyphs = {
  idle = "brain",
  thinking = "loader",
  streaming = "loader",
  searching = "loader",
  fetching = "loader",
  error = "alert-circle",
}

local colors = {
  idle = "on_surface",
  thinking = "primary",
  streaming = "primary",
  searching = "primary",
  fetching = "primary",
  error = "error",
}

local function apply()
  barWidget.setGlyph(glyphs[status] or "brain")
  barWidget.setGlyphColor(colors[status] or "on_surface")
  barWidget.setTooltip("Mistral Chat - " .. status)
end

function update()
  status = noctalia.state.get(PREFIX .. "status") or "idle"
  apply()
end

function onClick()
  noctalia.togglePanel("me/mistral-chat:chat")
end

noctalia.state.watch(PREFIX .. "status", function(newStatus)
  status = newStatus or "idle"
  apply()
end)
