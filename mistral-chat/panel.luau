--!nonstrict

local PREFIX = "mchat."

local userName = noctalia.getenv("USER") or ""
if userName == "" then userName = "You" end

local inputText = ""
local inputKey = 0
local modelIdx = 0
local atBottom = true
local scrollRev = 0
local showHistory = false
local showMemory = false
local showTools = false

local statusTexts = {
  idle = "Ready",
  thinking = "Thinking...",
  streaming = "Typing...",
  searching = "Searching the web...",
  fetching = "Fetching page...",
  speaking = "Speaking...",
  recording = "Recording... (tap mic to stop)",
  transcribing = "Transcribing...",
  error = "Error",
}

local statusColors = {
  idle = "on_surface/0.5",
  thinking = "primary",
  streaming = "primary",
  searching = "primary",
  fetching = "primary",
  speaking = "primary",
  recording = "error",
  transcribing = "primary",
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
    add((u:gsub("[.,;:!?)%]*`\"']+$", "")), "")
  end
  return out
end

local function stripLinks(text)
  local s = text:gsub("%[([^%]]*)%]%((https?://[^%)]+)%)", "%1")
  s = s:gsub("https?://[%w%.%-%_~:/?#@!$&'()*+,;=%%]+", "")
  return s
end

local function splitSegments(content)
  local segments = {}
  local buf = {}
  local inCode = false
  local lang = ""
  local function flush(kind)
    local t = table.concat(buf, "\n")
    buf = {}
    if t:match("%S") then
      table.insert(segments, { kind = kind, lang = lang, text = t })
    end
    lang = ""
  end
  for line in (content .. "\n"):gmatch("(.-)\n") do
    local fence = line:match("^%s*```(.*)$")
    if fence ~= nil then
      if inCode then
        flush("code")
        inCode = false
      else
        flush("text")
        inCode = true
        lang = fence:match("^%s*(%S*)") or ""
      end
    else
      table.insert(buf, line)
    end
  end
  flush(inCode and "code" or "text")
  return segments
end

local function renderHistory()
  local convs = noctalia.state.get(PREFIX .. "conversations") or {}
  local children = {}
  table.insert(children, ui.label({
    text = "Saved conversations (" .. #convs .. ") - chats are saved automatically on New chat",
    fontSize = 12, color = "on_surface/0.6", maxWidth = 400,
    padding = { left = 12, right = 12, top = 4, bottom = 8 },
  }))
  if #convs == 0 then
    table.insert(children, ui.label({ text = "No archived conversations yet.", fontSize = 12, color = "on_surface/0.5", padding = { left = 12, top = 8 } }))
  end
  for _, c in ipairs(convs) do
    local date = c.created_at > 0 and os.date("%Y-%m-%d %H:%M", c.created_at) or ""
    local meta = date .. " · " .. tostring(c.count or 0) .. " msgs"
    if type(c.model) == "string" and c.model ~= "" then meta = meta .. " · " .. c.model end
    table.insert(children, ui.column({
      key = "conv-" .. tostring(c.id), gap = 4, padding = 8,
      fill = "surface_container_high", radius = 8,
    }, {
      ui.label({ text = tostring(c.title), fontSize = 13, color = "on_surface", maxWidth = 384 }),
      ui.row({ gap = 8, align = "center" }, {
        ui.label({ text = meta, fontSize = 11, color = "on_surface/0.5", flexGrow = 1 }),
        ui.button({
          text = "Load", glyph = "upload", variant = "ghost", controlSize = "sm",
          onClick = function()
            noctalia.state.set(PREFIX .. "load_conv", tostring(c.id))
            showHistory = false
            render()
          end,
        }),
        ui.button({
          glyph = "trash", variant = "ghost", controlSize = "sm", tooltip = "Delete conversation",
          onClick = function() noctalia.state.set(PREFIX .. "delete_conv", tostring(c.id)) end,
        }),
      }),
    }))
  end
  return ui.scroll({ flexGrow = 1, gap = 8, padding = 12 }, children)
end

local function renderMemory()
  local mem = noctalia.state.get(PREFIX .. "memory") or {}
  local children = {}
  table.insert(children, ui.label({
    text = "Remembered facts (" .. #mem .. ") - the model saves and recalls these across chats via memory tools.",
    fontSize = 12, color = "on_surface/0.6", maxWidth = 400,
    padding = { left = 12, right = 12, top = 4, bottom = 8 },
  }))
  if #mem == 0 then
    table.insert(children, ui.label({ text = "No memories yet. Tell the model 'remember this: ...'.", fontSize = 12, color = "on_surface/0.5", padding = { left = 12, top = 8 } }))
  end
  for _, e in ipairs(mem) do
    table.insert(children, ui.column({
      key = "mem-" .. tostring(e.key), gap = 2, padding = 8,
      fill = "surface_container_high", radius = 8,
    }, {
      ui.row({ gap = 6, align = "center" }, {
        ui.label({ text = tostring(e.key), fontSize = 12, color = "primary", fontWeight = "semibold", flexGrow = 1 }),
        ui.button({
          glyph = "trash", variant = "ghost", controlSize = "sm", tooltip = "Forget this fact",
          onClick = function() noctalia.state.set(PREFIX .. "forget_memory", tostring(e.key)) end,
        }),
      }),
      ui.label({ text = tostring(e.content), fontSize = 12, color = "on_surface/0.8", maxWidth = 384 }),
    }))
  end
  return ui.scroll({ flexGrow = 1, gap = 8, padding = 12 }, children)
end

local function renderTools()
  local tools = noctalia.state.get(PREFIX .. "tools") or {}
  local sources = noctalia.state.get(PREFIX .. "sources") or {}
  local currentSrc = noctalia.state.get(PREFIX .. "stt_source") or ""
  local children = {}
  table.insert(children, ui.label({
    text = "Microphone (voice input)",
    fontSize = 12, color = "on_surface/0.6",
    padding = { left = 12, right = 12, top = 4, bottom = 4 },
  }))
  local srcLabels = {}
  local srcSel = 0
  for i, s in ipairs(sources) do
    srcLabels[#srcLabels + 1] = s.label
    if s.value == currentSrc then srcSel = i - 1 end
  end
  if #srcLabels > 0 then
    table.insert(children, ui.row({ gap = 8, padding = { left = 12, right = 12, top = 0, bottom = 4 }, align = "center" }, {
      ui.select({ options = srcLabels, selectedIndex = srcSel, flexGrow = 1, onChange = "onSourceChange" }),
      ui.button({
        glyph = "refresh", variant = "ghost", controlSize = "sm", tooltip = "Rescan audio sources",
        onClick = function() noctalia.state.set(PREFIX .. "refresh_sources", true) end,
      }),
    }))
  end
  table.insert(children, ui.separator({ thickness = 1, color = "surface_container" }))
  table.insert(children, ui.label({
    text = "Tools the model can call - tap to toggle on/off",
    fontSize = 12, color = "on_surface/0.6", maxWidth = 400,
    padding = { left = 12, right = 12, top = 8, bottom = 8 },
  }))
  for _, t in ipairs(tools) do
    local enabled = t.enabled ~= false
    table.insert(children, ui.row({
      key = "tool-" .. tostring(t.id), gap = 8, padding = { left = 12, right = 12, top = 8, bottom = 8 }, align = "center",
      tooltip = tostring(t.desc or t.id),
    }, {
      ui.label({ text = tostring(t.id), fontSize = 13, color = "on_surface", flexGrow = 1, maxWidth = 300 }),
      ui.toggle({
        checked = enabled,
        onChange = function(v)
          noctalia.state.set(PREFIX .. "set_tool", { id = t.id, enabled = v == "true" })
        end,
      }),
    }))
  end
  return ui.scroll({ flexGrow = 1, gap = 8, padding = 12 }, children)
end

function render()
  local messages = noctalia.state.get(PREFIX .. "messages") or {}
  local models = noctalia.state.get(PREFIX .. "models") or {}
  local status = noctalia.state.get(PREFIX .. "status") or "idle"
  local recording = noctalia.state.get(PREFIX .. "recording") == true
  local stream = noctalia.state.get(PREFIX .. "stream")
  local currentTool = noctalia.state.get(PREFIX .. "current_tool")

  local chatChildren = {}
  for i, msg in ipairs(messages) do
    if type(msg) == "table" and (msg.role == "user" or msg.role == "assistant") then
      local isUser = msg.role == "user"
      local content = type(msg.content) == "string" and msg.content or ""
      local nodes = {}
      if content:match("%S") then
        for si, seg in ipairs(splitSegments(content)) do
          if seg.kind == "code" then
            local code = seg.text
            table.insert(nodes, ui.column({
              key = "c" .. i .. "-" .. si, gap = 4, padding = 8,
              fill = "surface_container_high", radius = 8,
              border = "outline_variant", borderWidth = 1,
            }, {
              ui.row({ gap = 6, align = "center" }, {
                ui.glyph({ name = "code", size = 14, color = "on_surface/0.5" }),
                ui.label({
                  text = #seg.lang > 0 and seg.lang or "code",
                  fontSize = 11, color = "on_surface/0.5", flexGrow = 1,
                }),
                ui.button({
                  glyph = "copy", variant = "ghost", controlSize = "sm",
                  tooltip = "Copy this code block",
                  onClick = function() copyText(code, "Code block") end,
                }),
              }),
              ui.label({
                text = code, fontSize = 12, fontFamily = "monospace",
                color = "on_surface_variant", maxWidth = 384,
              }),
            }))
          else
            local plain = stripLinks(seg.text)
            if plain:match("%S") then
              table.insert(nodes, ui.markdown({ key = "c" .. i .. "-" .. si, text = plain, width = 400 }))
            end
          end
        end
        local links = linkSpans(content)
        if #links > 0 then
          local chipRows = {}
          local cur, curW = {}, 0
          for li, u in ipairs(links) do
            local label = u.label
            if #label > 22 then label = label:sub(1, 19) .. "..." end
            local w = 34 + #label * 7
            if #cur > 0 and curW + w > 380 then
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
          table.insert(nodes, ui.column({ gap = 4, align = "start" }, chipRows))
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
            gap = 4, padding = 8, fill = "surface_container_high", radius = 8,
            border = "outline_variant", borderWidth = 1,
          }, {
            ui.row({ gap = 6, align = "center" }, {
              ui.glyph({ name = icon, size = 14, color = "primary" }),
              ui.label({ text = tname, fontSize = 12, color = "primary", fontWeight = "semibold" }),
            }),
            ui.label({ text = args, fontSize = 11, color = "on_surface/0.6", maxWidth = 392 }),
          }))
        end
      end
      if #nodes > 0 then
        local headerBtns = {
          ui.button({ glyph = "copy", variant = "ghost", tooltip = "Copy message", onClick = function() copyMessage(i) end }),
        }
        if not isUser then
          table.insert(headerBtns, ui.button({
            glyph = "volume-2", variant = "ghost", tooltip = "Speak this message (Voxtral TTS)",
            onClick = function() noctalia.state.set(PREFIX .. "speak", content) end,
          }))
        end
        table.insert(chatChildren, ui.column({
          key = "m" .. i, gap = 6, paddingH = 4, paddingV = 8,
        }, {
          ui.row({ gap = 6, align = "center" }, {
            ui.label({ text = isUser and userName or "Mistral", fontSize = 11, color = "on_surface/0.5" }),
            table.unpack(headerBtns),
          }),
          table.unpack(nodes),
        }))
      end
    end
  end

  if status == "streaming" and type(stream) == "string" and stream:match("%S") then
    table.insert(chatChildren, ui.column({ key = "stream", gap = 6, paddingH = 4, paddingV = 8, align = "start" }, {
      ui.label({ text = "Mistral", fontSize = 11, color = "on_surface/0.5" }),
      ui.markdown({ text = stream, width = 400 }),
    }))
  end

  local statusLabel = statusTexts[status] or "Ready"
  if type(currentTool) == "string" and currentTool ~= "" then
    statusLabel = statusLabel .. " - " .. currentTool
  end

  local layout = {
    ui.row({ gap = 8, padding = 12, align = "center" }, {
      ui.select({ options = models, selectedIndex = modelIdx, flexGrow = 1, placeholder = "No models - set API key", onChange = "onModelChange" }),
      ui.button({
        glyph = "history", variant = showHistory and "primary" or "ghost", tooltip = "Conversation history",
        onClick = function() showHistory = not showHistory; showMemory = false; showTools = false; render() end,
      }),
      ui.button({
        glyph = "notes", variant = showMemory and "primary" or "ghost", tooltip = "Remembered facts (memory)",
        onClick = function() showMemory = not showMemory; showHistory = false; showTools = false; render() end,
      }),
      ui.button({
        glyph = "adjustments", variant = showTools and "primary" or "ghost", tooltip = "Toggle tools",
        onClick = function() showTools = not showTools; showHistory = false; showMemory = false; render() end,
      }),
      ui.button({
        glyph = "message-plus", variant = "ghost", tooltip = "New chat (current chat is saved to history)",
        onClick = function() noctalia.state.set(PREFIX .. "new_chat", true) end,
      }),
    }),
    showHistory and renderHistory() or (showMemory and renderMemory() or (showTools and renderTools() or ui.scroll({ flexGrow = 1, gap = 8, padding = { left = 12, right = 12, top = 4, bottom = 12 }, stickToBottom = true, onScroll = "onChatScroll", scrollToBottomRev = atBottom and scrollRev or nil }, chatChildren))),
    ui.separator({ thickness = 1, color = "surface_container" }),
    ui.row({ gap = 8, padding = { left = 12, right = 12, top = 12, bottom = 12 }, align = "center" }, {
      ui.input({ key = "chat-input-" .. inputKey, value = inputText, placeholder = "Ask Mistral...", multiline = true, submitOnEnter = true, flexGrow = 1, focus = true, onChange = "onInputChange", onSubmit = "onSubmit" }),
      ui.button({
        glyph = "microphone", variant = recording and "destructive" or "ghost",
        tooltip = recording and "Stop recording and send" or "Record a voice message",
        onClick = function() noctalia.state.set(PREFIX .. "record", recording and "stop" or "start") end,
      }),
      ui.button({ glyph = "player-stop", variant = "destructive", tooltip = "Stop", visible = status ~= "idle" and status ~= "error", onClick = "onStop" }),
      ui.button({ glyph = "send", variant = "primary", tooltip = "Send", visible = status == "idle" or status == "error", onClick = "onSubmit" }),
    }),
    ui.separator({ thickness = 1, color = "outline_variant" }),
    ui.row({ height = 12 }, {}),
    ui.row({ gap = 8, padding = { left = 12, right = 12, top = 0, bottom = 12 }, align = "center" }, {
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
noctalia.state.watch(PREFIX .. "conversations", function() render() end)
noctalia.state.watch(PREFIX .. "memory", function() render() end)
noctalia.state.watch(PREFIX .. "tools", function() render() end)
noctalia.state.watch(PREFIX .. "recording", function() render() end)
noctalia.state.watch(PREFIX .. "sources", function() render() end)
noctalia.state.watch(PREFIX .. "stt_source", function() render() end)

function onSourceChange(index, text)
  local sources = noctalia.state.get(PREFIX .. "sources") or {}
  local idx = tonumber(index)
  if idx == nil and type(text) == "string" then
    for i, s in ipairs(sources) do
      if s.label == text then
        idx = i - 1
        break
      end
    end
  end
  if idx ~= nil and sources[idx + 1] then
    noctalia.state.set(PREFIX .. "set_stt_source", sources[idx + 1].value)
  end
end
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
