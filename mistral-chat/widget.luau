--!nonstrict

local PREFIX = "mchat."

local status = noctalia.state.get(PREFIX .. "status") or "idle"

-- white variant: bar icons are monochrome, and images can't be tinted at runtime
local logoPath = noctalia.pluginDir() .. "/assets/logo-white-64.png"

local glyphs = {
  thinking = "loader",
  streaming = "loader",
  searching = "loader",
  fetching = "loader",
  error = "alert-circle",
}

local colors = {
  thinking = "primary",
  streaming = "primary",
  searching = "primary",
  fetching = "primary",
  error = "error",
}

local function apply()
  if status == "idle" then
    -- brand mark when idle; loader glyph with status color while busy
    barWidget.setImage(logoPath, false, 18, 18)
  else
    barWidget.setGlyph(glyphs[status] or "loader")
    barWidget.setGlyphColor(colors[status] or "primary")
  end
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
