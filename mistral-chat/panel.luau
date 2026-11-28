--!nonstrict

local PREFIX = "mchat."

local inputText = ""
local inputKey = 0
local modelIdx = 0
local atBottom = true
local scrollRev = 0

local statusTexts = {
  idle = "Ready",
  thinking = "Thinking...",
  streaming = "Typing...",
  searching = "Searching the web...",
  fetching = "Fetching page...",
  error = "Error",
}

local statusColors = {
  idle = "on_surface/0.5",
  thinking = "primary",
  streaming = "primary",
  searching = "primary",
  fetching = "primary",
  error = "error",
}

local function copyMessage(idx)
  local messages = noctalia.state.get(PREFIX .. "messages") or {}
  local msg = messages[idx]
  local content = type(msg) == "table" and msg.content or nil
  if type(content) ~= "string" or content == "" then return end
  if noctalia.copyToClipboard(content, "text/plain;charset=utf-8") then
    noctalia.notify("Mistral Chat", "Message copied to clipboard.")
  else
    noctalia.notifyError("Mistral Chat", "Failed to copy message.")
  end
end

local function openUrl(url)
  if type(url) ~= "string" or not url:match("^https?://") then return end
  if noctalia.commandExists("xdg-open") then
    noctalia.runAsync({ "xdg-open", url }, nil, 10000)
  elseif noctalia.copyToClipboard(url, "text/plain") then
    noctalia.notify("Mistral Chat", "xdg-open not found, link copied to clipboard instead.")
  else
    noctalia.notifyError("Mistral Chat", "Could not open or copy the link.")
  end
end

local function linkSpans(text)
  local spans = {}
  local function scan(pat, isMd)
    local init = 1
    while true do
      local s, e = text:find(pat, init)
      if not s then break end
      local cap = text:sub(s, e)
      local url, label
      if isMd then
        local inner = cap:match("%b()$")
        url = inner and inner:sub(2, -2) or ""
        label = cap:match("^%[(.-)%]") or url
      else
        url = cap:gsub("[.,;:!?]+$", "")
        label = url
      end
      if url:match("^https?://") then
        table.insert(spans, { s = s, e = e, url = url, label = label })
      end
      init = e + 1
    end
  end
  scan("()%b[]%b()", true)
  scan("()https?://[%w%.%-%_~:/?#@!$&'()*+,;=%%]+", false)
  table.sort(spans, function(a, b) return a.s < b.s end)
  local out = {}
  local lastE = 0
  for _, sp in ipairs(spans) do
    if sp.s > lastE then
      table.insert(out, sp)
      lastE = sp.e
    end
  end
  return out
end

local function contentNodes(content, keyPrefix)
  local spans = linkSpans(content)
  if #spans == 0 then
    return { ui.markdown({ key = keyPrefix, text = content, width = 360 }) }
  end
  local nodes = {}
  local pos = 1
  local n = 0
  for _, sp in ipairs(spans) do
    if sp.s > pos then
      n = n + 1
      table.insert(nodes, ui.markdown({ key = keyPrefix .. "-t" .. n, text = content:sub(pos, sp.s - 1), width = 360 }))
    end
    n = n + 1
    local label = sp.label
    if #label > 40 then label = label:sub(1, 37) .. "..." end
    local u = sp.url
    table.insert(nodes, ui.button({
      key = keyPrefix .. "-l" .. n,
      text = label,
      glyph = "link",
      variant = "ghost",
      fontSize = 13,
      tooltip = u,
      onClick = function() openUrl(u) end,
    }))
    pos = sp.e + 1
  end
  if pos <= #content then
    n = n + 1
    table.insert(nodes, ui.markdown({ key = keyPrefix .. "-t" .. n, text = content:sub(pos), width = 360 }))
  end
  return nodes
end

local function toolLabel(tc)
  local fn = type(tc) == "table" and tc["function"] or nil
  if type(fn) ~= "table" then return "tool" end
  local args = tostring(fn.arguments or "")
  if #args > 120 then args = args:sub(1, 120) .. "..." end
  return tostring(fn.name or "tool") .. "(" .. args .. ")"
end

function render()
  local messages = noctalia.state.get(PREFIX .. "messages") or {}
  local models = noctalia.state.get(PREFIX .. "models") or {}
  local status = noctalia.state.get(PREFIX .. "status") or "idle"
  local stream = noctalia.state.get(PREFIX .. "stream")
  local currentTool = noctalia.state.get(PREFIX .. "current_tool")

  local chatChildren = {}
  for i, msg in ipairs(messages) do
    if type(msg) == "table" and (msg.role == "user" or msg.role == "assistant") then
      local isUser = msg.role == "user"
      local content = type(msg.content) == "string" and msg.content or ""
      local nodes = {}
      if content:match("%S") then
        for _, cn in ipairs(contentNodes(content, "c" .. i)) do
          table.insert(nodes, cn)
        end
      end
      if type(msg.tool_calls) == "table" then
        for _, tc in ipairs(msg.tool_calls) do
          table.insert(nodes, ui.column({ gap = 2, padding = 8, fill = "surface_container", radius = 6 }, {
            ui.label({ text = "Tool call", fontSize = 11, color = "on_surface/0.5" }),
            ui.label({ text = toolLabel(tc), fontSize = 12, color = "primary", maxWidth = 360 }),
          }))
        end
      end
      if #nodes > 0 then
        table.insert(chatChildren, ui.column({ key = "m" .. i, gap = 4, paddingH = 4, align = isUser and "end" or "start" }, {
          ui.row({ gap = 4, align = "center" }, {
            ui.label({ text = isUser and "You" or "Mistral", fontSize = 11, color = "on_surface/0.5" }),
            ui.button({ glyph = "copy", variant = "ghost", tooltip = "Copy message", onClick = function() copyMessage(i) end }),
          }),
          table.unpack(nodes),
        }))
      end
    end
  end

  if status == "streaming" and type(stream) == "string" and stream:match("%S") then
    table.insert(chatChildren, ui.column({ key = "stream", gap = 4, paddingH = 4, align = "start" }, {
      ui.label({ text = "Mistral", fontSize = 11, color = "on_surface/0.5" }),
      ui.markdown({ text = stream, width = 360 }),
    }))
  end

  local statusLabel = statusTexts[status] or "Ready"
  if type(currentTool) == "string" and currentTool ~= "" then
    statusLabel = statusLabel .. " - " .. currentTool
  end

  local layout = {
    ui.row({ gap = 6, padding = 12, align = "center" }, {
      ui.button({ glyph = "refresh", variant = "ghost", tooltip = "Reload model list", onClick = "onRefreshModels" }),
      ui.select({ options = models, selectedIndex = modelIdx, flexGrow = 1, placeholder = "No models - set API key", onChange = "onModelChange" }),
      ui.button({ glyph = "eraser", variant = "ghost", tooltip = "Clear conversation", onClick = "onClear" }),
    }),
    ui.separator({ thickness = 1, color = "surface_container" }),
    ui.scroll({ flexGrow = 1, gap = 8, padding = 12, stickToBottom = true, onScroll = "onChatScroll", scrollToBottomRev = atBottom and scrollRev or nil }, chatChildren),
    ui.separator({ thickness = 1, color = "surface_container" }),
    ui.row({ gap = 8, padding = { left = 12, right = 12, top = 8, bottom = 4 }, align = "center" }, {
      ui.input({ key = "chat-input-" .. inputKey, value = inputText, placeholder = "Ask Mistral...", multiline = true, submitOnEnter = true, flexGrow = 1, focus = true, onChange = "onInputChange", onSubmit = "onSubmit" }),
      ui.button({ glyph = "player-stop", variant = "destructive", tooltip = "Stop generating", visible = status ~= "idle" and status ~= "error", onClick = "onStop" }),
      ui.button({ glyph = "send", variant = "primary", tooltip = "Send", onClick = "onSubmit" }),
    }),
    ui.row({ gap = 12, padding = { left = 12, right = 12, top = 4, bottom = 12 }, align = "center" }, {
      ui.label({ text = statusLabel, fontSize = 11, color = statusColors[status] or "on_surface/0.5", maxWidth = 380 }),
    }),
  }
  panel.render(ui.column({ flexGrow = 1, gap = 0, align = "stretch" }, layout))
end

function onModelChange(index, text)
  local models = noctalia.state.get(PREFIX .. "models") or {}
  local idx = tonumber(index)
  if idx == nil and type(text) == "string" then
    for i, m in ipairs(models) do
      if m == text then
        idx = i - 1
        break
      end
    end
  end
  if idx ~= nil and models[idx + 1] then
    modelIdx = idx
    noctalia.state.set(PREFIX .. "model", models[idx + 1])
    render()
  end
end

function onClear()
  noctalia.state.set(PREFIX .. "clear", true)
end

function onStop()
  noctalia.state.set(PREFIX .. "stop", true)
end

function onRefreshModels()
  noctalia.state.set(PREFIX .. "refresh_models", true)
end

function onInputChange(v)
  if type(v) == "table" then
    inputText = v.value or ""
  else
    inputText = tostring(v or "")
  end
end

function onSubmit(v)
  local text = v
  if type(text) == "table" then text = text.value end
  if type(text) ~= "string" or text == "" then text = inputText end
  if type(text) == "string" then
    text = text:gsub("^%s+", ""):gsub("%s+$", "")
  end
  if type(text) ~= "string" or text == "" then return end
  inputText = ""
  inputKey = inputKey + 1
  atBottom = true
  scrollRev = scrollRev + 1
  noctalia.state.set(PREFIX .. "send", { text = text, n = inputKey })
  render()
end

function onChatScroll(offset, maxOffset)
  local o = tonumber(offset) or 0
  local m = tonumber(maxOffset) or 0
  atBottom = (m == 0) or (o >= m - 2)
end

function onOpen()
  atBottom = true
  scrollRev = scrollRev + 1
  noctalia.state.set(PREFIX .. "refresh_models", true)
  render()
end

noctalia.state.watch(PREFIX .. "messages", function() render() end)
noctalia.state.watch(PREFIX .. "status", function() render() end)
noctalia.state.watch(PREFIX .. "stream", function() render() end)
noctalia.state.watch(PREFIX .. "current_tool", function() render() end)
noctalia.state.watch(PREFIX .. "models", function()
  local models = noctalia.state.get(PREFIX .. "models") or {}
  local current = noctalia.state.get(PREFIX .. "model") or ""
  modelIdx = 0
  for i, m in ipairs(models) do
    if m == current then
      modelIdx = i - 1
      break
    end
  end
  render()
end)
