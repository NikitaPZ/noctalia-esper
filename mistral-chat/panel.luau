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

local function copyText(text, what)
  if type(text) ~= "string" or text == "" then return end
  if noctalia.copyToClipboard(text, "text/plain;charset=utf-8") then
    noctalia.notify("Mistral Chat", (what or "Text") .. " copied to clipboard.")
  else
    noctalia.notifyError("Mistral Chat", "Failed to copy.")
  end
end

local function copyMessage(idx)
  local messages = noctalia.state.get(PREFIX .. "messages") or {}
  local msg = messages[idx]
  local content = type(msg) == "table" and msg.content or nil
  copyText(content, "Message")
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
  local out = {}
  local seen = {}
  local function add(url, label)
    if type(url) == "string" and url:match("^https?://") and not seen[url] and #out < 6 then
      seen[url] = true
      table.insert(out, { url = url, label = label ~= "" and label or url })
    end
  end
  for pair in text:gmatch("%b[]%b()") do
    local inner = pair:match("%b()$")
    local url = inner and inner:sub(2, -2) or ""
    local label = pair:match("^%[(.-)%]") or url
    add(url, label)
  end
  for u in text:gmatch("https?://[%w%.%-%_~:/?#@!$&'()*+,;=%%]+") do
    add((u:gsub("[.,;:!?)%]]+$", "")), "")
  end
  return out
end

local function contentNodes(content, keyPrefix)
  local nodes = {}
  local buf = {}
  local n = 0
  local function flush()
    local t = table.concat(buf, "\n")
    buf = {}
    if t:match("%S") then
      n = n + 1
      table.insert(nodes, ui.markdown({ key = keyPrefix .. "-t" .. n, text = t, width = 360 }))
    end
  end
  local function dedent(lines, indent)
    local out = {}
    for _, l in ipairs(lines) do
      if l:sub(1, #indent) == indent then l = l:sub(#indent + 1) end
      table.insert(out, l)
    end
    return table.concat(out, "\n")
  end
  local function stripComments(code)
    local lines = {}
    for line in (code .. "\n"):gmatch("(.-)\n") do
      if not line:match("^%s*#") or line:match("^#!") then
        table.insert(lines, line)
      end
    end
    local out = table.concat(lines, "\n"):gsub("\n+$", "")
    if out:match("%S") then return out end
    return code:gsub("\n+$", "")
  end
  local function emitFence(code)
    code = code:gsub("\n+$", "")
    local copyable = stripComments(code)
    n = n + 1
    local codeLines = {}
    for line in (code .. "\n"):gmatch("(.-)\n") do
      table.insert(codeLines, ui.label({ text = line, fontSize = 12, color = "on_surface/0.85", maxLines = 1, maxWidth = 336 }))
    end
    local box = {}
    if code:match("%S") then
      table.insert(box, ui.row({ align = "end" }, {
        ui.button({
          glyph = "copy",
          variant = "ghost",
          controlSize = "sm",
          tooltip = "Copy code block",
          onClick = function() copyText(copyable, "Code block") end,
        }),
      }))
    end
    table.insert(box, ui.column({ gap = 2 }, codeLines))
    table.insert(nodes, ui.column({
      key = keyPrefix .. "-f" .. n,
      fill = "surface_container_high", radius = 8, border = "outline_variant", borderWidth = 1,
      padding = 8, gap = 6, align = "start",
    }, box))
  end
  local inFence = false
  local fenceStart = ""
  local fenceLines = {}
  for line in (content .. "\n"):gmatch("(.-)\n") do
    if line:match("^%s*```") then
      if inFence then
        local indent = fenceStart:match("^%s*") or ""
        emitFence(dedent(fenceLines, indent))
        inFence = false
        fenceLines = {}
      else
        flush()
        inFence = true
        fenceStart = line
        fenceLines = {}
      end
    elseif inFence then
      table.insert(fenceLines, line)
    else
      table.insert(buf, line)
    end
  end
  flush()
  if inFence then
    local indent = fenceStart:match("^%s*") or ""
    emitFence(dedent(fenceLines, indent))
  end
  return nodes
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
        local links = linkSpans(content)
        if #links > 0 then
          local chipRows = {}
          local cur, curW = {}, 0
          for li, u in ipairs(links) do
            local label = u.label
            if #label > 22 then label = label:sub(1, 19) .. "..." end
            local w = 34 + #label * 7
            if #cur > 0 and curW + w > 340 then
              table.insert(chipRows, ui.row({ gap = 4, align = "start" }, cur))
              cur, curW = {}, 0
            end
            table.insert(cur, ui.button({
              key = "src" .. i .. "-" .. li,
              text = label,
              glyph = "link",
              variant = "ghost",
              controlSize = "sm",
              tooltip = u.url,
              onClick = function() openUrl(u.url) end,
            }))
            curW = curW + w
          end
          if #cur > 0 then table.insert(chipRows, ui.row({ gap = 4, align = "start" }, cur)) end
          table.insert(nodes, ui.column({ gap = 4, align = isUser and "end" or "start" }, chipRows))
        end
      end
      if type(msg.tool_calls) == "table" then
        for _, tc in ipairs(msg.tool_calls) do
          local fn = type(tc) == "table" and tc["function"] or {}
          local tname = tostring(fn.name or "tool")
          local icon = tname == "web_search" and "search"
            or (tname == "web_fetch" and "world"
            or (tname == "get_current_time" and "clock" or "wrench"))
          local args = tostring(fn.arguments or "")
          if #args > 100 then args = args:sub(1, 100) .. "..." end
          table.insert(nodes, ui.column({
            gap = 3, padding = 8, fill = "surface_container_high", radius = 8,
            border = "outline_variant", borderWidth = 1,
          }, {
            ui.row({ gap = 6, align = "center" }, {
              ui.glyph({ name = icon, size = 14, color = "primary" }),
              ui.label({ text = tname, fontSize = 12, color = "primary", fontWeight = "semibold" }),
            }),
            ui.label({ text = args, fontSize = 11, color = "on_surface/0.6", maxWidth = 360 }),
          }))
        end
      end
      if #nodes > 0 then
        table.insert(chatChildren, ui.column({
          key = "m" .. i, gap = 4, paddingH = 8, paddingV = 6, align = isUser and "end" or "start",
          fill = isUser and "surface_container_high" or nil,
          radius = isUser and 10 or nil,
        }, {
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
    local snodes = { ui.label({ text = "Mistral", fontSize = 11, color = "on_surface/0.5" }) }
    for _, cn in ipairs(contentNodes(stream, "s")) do
      table.insert(snodes, cn)
    end
    table.insert(chatChildren, ui.column({ key = "stream", gap = 4, paddingH = 4, align = "start" }, snodes))
  end

  local statusLabel = statusTexts[status] or "Ready"
  if type(currentTool) == "string" and currentTool ~= "" then
    statusLabel = statusLabel .. " - " .. currentTool
  end

  local layout = {
    ui.row({ gap = 6, padding = 12, align = "center" }, {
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
