--!nonstrict

local PREFIX = "esper."

local userName = noctalia.getenv("USER") or ""
if userName == "" then userName = "You" end

local inputText = ""
local inputKey = 0
local modelIdx = 0
local atBottom = true
local scrollRev = 0
local showHistory = false
local showMemory = false
local showProviders = false

-- search provider list (mirrors PROVIDER_DEFS in service.luau; order/enabled/keys live in providers.json)
local PROVIDER_DEFS = {
  { id = "mojeek", label = "Mojeek", glyph = "world", needsKey = false },
  { id = "duckduckgo", label = "DuckDuckGo", glyph = "duck", needsKey = false },
  { id = "brave", label = "Brave Search", glyph = "search", needsKey = true },
  { id = "tavily", label = "Tavily", glyph = "sparkles", needsKey = true },
  { id = "exa", label = "Exa", glyph = "compass", needsKey = true },
}

local function getProviders()
  local p = noctalia.state.get(PREFIX .. "providers")
  if type(p) == "table" and type(p.order) == "table" then return p end
  return { order = { "mojeek", "duckduckgo", "brave", "tavily", "exa" }, enabled = {}, keys = {} }
end

local function sendProviders(p)
  noctalia.state.set(PREFIX .. "providers", p)
  render()
end

local function setProviderEnabled(id, on)
  local p = getProviders()
  if type(p.enabled) ~= "table" then p.enabled = {} end
  p.enabled[id] = on and true or false
  sendProviders(p)
end

local function moveProvider(id, dir)
  local p = getProviders()
  for i, v in ipairs(p.order) do
    if v == id then
      local j = i + dir
      if j >= 1 and j <= #p.order then
        p.order[i], p.order[j] = p.order[j], p.order[i]
      end
      break
    end
  end
  sendProviders(p)
end

local function setProviderKey(id, key)
  local p = getProviders()
  if type(p.keys) ~= "table" then p.keys = {} end
  p.keys[id] = key
  if key ~= "" then
    if type(p.enabled) ~= "table" then p.enabled = {} end
    p.enabled[id] = true -- setting a key implies enabling the provider
  end
  sendProviders(p)
end

local editingKeyFor = nil
local keyDraft = ""
for _, def in ipairs(PROVIDER_DEFS) do
  _G["onProvToggle_" .. def.id] = function(v) setProviderEnabled(def.id, v == true or v == "true") end
  _G["onProvUp_" .. def.id] = function() moveProvider(def.id, -1) end
  _G["onProvDown_" .. def.id] = function() moveProvider(def.id, 1) end
  _G["onProvKeyEdit_" .. def.id] = function()
    local p = getProviders()
    editingKeyFor = def.id
    keyDraft = type(p.keys) == "table" and tostring(p.keys[def.id] or "") or ""
    render()
  end
  _G["onProvKeyInput_" .. def.id] = function(v)
    if type(v) == "table" then keyDraft = tostring(v.value or "") else keyDraft = tostring(v or "") end
  end
  _G["onProvKeySave_" .. def.id] = function()
    setProviderKey(def.id, keyDraft)
    editingKeyFor = nil
    render()
  end
  _G["onProvKeyCancel_" .. def.id] = function()
    editingKeyFor = nil
    render()
  end
end

local function renderProviders()
  local p = getProviders()
  local defById = {}
  for _, d in ipairs(PROVIDER_DEFS) do defById[d.id] = d end
  local children = {}
  table.insert(children, ui.label({
    text = "Search providers - tried top to bottom. Use the arrows to reorder, the toggle to enable/disable, and the cog to set an API key.",
    fontSize = 12, color = "on_surface/0.6", maxWidth = 400,
    padding = { left = 12, right = 12, top = 4, bottom = 8 },
  }))
  for idx, id in ipairs(p.order) do
    local def = defById[id]
    if def then
      local enabled = type(p.enabled) ~= "table" or p.enabled[id] ~= false
      local rowChildren = {
        ui.glyph({ name = "grip-vertical", size = 16, color = "on_surface/0.4" }),
        ui.glyph({ name = def.glyph, size = 16, color = enabled and "primary" or "on_surface/0.4" }),
        ui.label({ text = def.label, fontSize = 13, color = enabled and "on_surface" or "on_surface/0.4", flexGrow = 1 }),
        ui.button({ glyph = "chevron-up", variant = "ghost", controlSize = "sm", tooltip = "Move up", enabled = idx > 1, onClick = "onProvUp_" .. id }),
        ui.button({ glyph = "chevron-down", variant = "ghost", controlSize = "sm", tooltip = "Move down", enabled = idx < #p.order, onClick = "onProvDown_" .. id }),
      }
      if def.needsKey then
        table.insert(rowChildren, ui.button({
          glyph = "settings", variant = "ghost", controlSize = "sm",
          tooltip = "API key" .. (type(p.keys) == "table" and type(p.keys[id]) == "string" and p.keys[id] ~= "" and " (set)" or ""),
          onClick = "onProvKeyEdit_" .. id,
        }))
      end
      table.insert(rowChildren, ui.toggle({ checked = enabled, onChange = "onProvToggle_" .. id }))
      local colChildren = { ui.row({ gap = 8, align = "center" }, rowChildren) }
      if editingKeyFor == id then
        table.insert(colChildren, ui.row({ gap = 6, align = "center" }, {
          ui.input({ key = "key-" .. id, value = keyDraft, placeholder = "API key", flexGrow = 1, onChange = "onProvKeyInput_" .. id, onSubmit = "onProvKeySave_" .. id }),
          ui.button({ text = "Save", glyph = "check", variant = "primary", controlSize = "sm", onClick = "onProvKeySave_" .. id }),
          ui.button({ glyph = "x", variant = "ghost", controlSize = "sm", tooltip = "Cancel", onClick = "onProvKeyCancel_" .. id }),
        }))
      end
      table.insert(children, ui.column({ key = "prov-" .. id, gap = 4, padding = 8, fill = "surface_container_high", radius = 8 }, colChildren))
    end
  end
  return ui.scroll({ flexGrow = 1, gap = 8, padding = 12 }, children)
end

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

-- fixed glyph slot per state so the status text never shifts sideways; busy states spin the loader
local statusGlyphs = {
  idle = "circle-check",
  recording = "microphone",
  error = "circle-x",
}

local function copyText(text, what)
  if type(text) ~= "string" or text == "" then return end
  if noctalia.copyToClipboard(text, "text/plain;charset=utf-8") then
    noctalia.notify("AI Chat", (what or "Text") .. " copied to clipboard.")
  else
    noctalia.notifyError("AI Chat", "Failed to copy.")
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
    noctalia.notify("AI Chat", "xdg-open not found, link copied to clipboard instead.")
  else
    noctalia.notifyError("AI Chat", "Could not open or copy the link.")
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

-- short chip label: URLs compress to host/first-path-segment so several chips fit per row
local function chipLabel(label)
  local l = label
  if l:match("^https?://") then
    l = l:gsub("^https?://", ""):gsub("[?#].*$", ""):gsub("/+$", "")
    local host, rest = l:match("^([^/]+)/?(.*)$")
    if host and rest ~= "" then
      local seg = rest:match("^([^/]+)")
      l = host .. "/" .. (seg or "")
    end
  end
  if #l > 20 then l = l:sub(1, 17) .. "..." end
  return l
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
            local label = chipLabel(u.label)
            -- realistic chip width: ~40px fixed (glyph + padding) + ~7px per char;
            -- budget stays under the ~408px usable message width so rows never clip
            local w = 40 + math.ceil(#label * 7)
            if #cur > 0 and curW + w > 396 then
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
        local headerBtns = {}
        if content:match("%S") then
          table.insert(headerBtns, ui.button({ glyph = "copy", variant = "ghost", tooltip = "Copy message", onClick = function() copyMessage(i) end }))
        end
        if not isUser and content:match("%S") then
          table.insert(headerBtns, ui.button({
            glyph = "volume-2", variant = "ghost", tooltip = "Speak this message (TTS)",
            onClick = function() noctalia.state.set(PREFIX .. "speak", content) end,
          }))
        end
        table.insert(chatChildren, ui.column({
          key = "m" .. i, gap = 6, paddingH = 4, paddingV = 8,
        }, {
          ui.row({ gap = 6, align = "center" }, {
            ui.label({ text = isUser and userName or "Assistant", fontSize = 11, color = "on_surface/0.5" }),
            table.unpack(headerBtns),
          }),
          table.unpack(nodes),
        }))
      end
    end
  end

  if status == "streaming" and type(stream) == "string" and stream:match("%S") then
    table.insert(chatChildren, ui.column({ key = "stream", gap = 6, paddingH = 4, paddingV = 8, align = "start" }, {
      ui.label({ text = "Assistant", fontSize = 11, color = "on_surface/0.5" }),
      ui.markdown({ text = stream, width = 400 }),
    }))
  end

  local statusLabel = statusTexts[status] or "Ready"
  if type(currentTool) == "string" and currentTool ~= "" then
    statusLabel = statusLabel .. " - " .. currentTool
  end
  -- keep the status line on one line so the layout never jumps when it gets long
  if #statusLabel > 58 then statusLabel = statusLabel:sub(1, 55) .. "..." end
  local busy = status ~= "idle" and status ~= "error"
  -- "refresh" is asymmetric, so rotation is actually visible (the 8-fold-symmetric
  -- "loader" glyph maps onto itself at 45° steps and just looks like flicker)
  local statusGlyph = statusGlyphs[status] or "refresh"
  local spinning = busy and status ~= "recording"
  -- drive the spinner via frame ticks while spinning
  panel.setNeedsFrameTick(spinning)
  local spinDeg = spinning and (math.floor((noctalia.nowMs() or 0) / 120) % 12) * 30 or 0

  -- the input row only exists on the chat tab; history/memory/providers are read-only views
  local showingChat = not showHistory and not showMemory and not showProviders
  local middle
  if showHistory then
    middle = renderHistory()
  elseif showMemory then
    middle = renderMemory()
  elseif showProviders then
    middle = renderProviders()
  elseif #chatChildren == 0 then
    -- empty new chat: greyed-out placeholder instead of a blank scroll area
    middle = ui.column({ flexGrow = 1, gap = 6, padding = 24, align = "center", justify = "center" }, {
      ui.glyph({ name = "sparkles", size = 40, color = "on_surface/0.3" }),
      ui.label({ text = "Ask anything", fontSize = 15, color = "on_surface/0.4" }),
      ui.label({
        text = "Web search, your files and memory, or just a chat - the model picks the tools.",
        fontSize = 11, color = "on_surface/0.3", maxWidth = 300, textAlign = "center",
      }),
    })
  else
    middle = ui.scroll({ flexGrow = 1, gap = 8, padding = { left = 12, right = 12, top = 4, bottom = 12 }, stickToBottom = true, onScroll = "onChatScroll", scrollToBottomRev = atBottom and scrollRev or nil }, chatChildren)
  end

  local layout = {
    ui.row({ gap = 8, padding = 12, align = "center" }, {
      ui.select({ options = models, selectedIndex = modelIdx, flexGrow = 1, placeholder = "No models - set API key", onChange = "onModelChange" }),
      ui.button({
        glyph = "history", variant = showHistory and "primary" or "ghost", tooltip = "Conversation history",
        onClick = function() showHistory = not showHistory; showMemory = false; showProviders = false; render() end,
      }),
      ui.button({
        glyph = "notes", variant = showMemory and "primary" or "ghost", tooltip = "Remembered facts (memory)",
        onClick = function() showMemory = not showMemory; showHistory = false; showProviders = false; render() end,
      }),
      ui.button({
        glyph = "settings", variant = showProviders and "primary" or "ghost", tooltip = "Search providers (order, on/off, API keys)",
        onClick = function() showProviders = not showProviders; showHistory = false; showMemory = false; render() end,
      }),
      ui.button({
        glyph = "message-plus", variant = "ghost", tooltip = "New chat (current chat is saved to history)",
        onClick = function() noctalia.state.set(PREFIX .. "new_chat", true) end,
      }),
    }),
    middle,
  }
  if showingChat then
    table.insert(layout, ui.row({ gap = 8, padding = { left = 12, right = 12, top = 12, bottom = 12 }, align = "center" }, {
      ui.input({ key = "chat-input-" .. inputKey, value = inputText, placeholder = "Ask...", multiline = true, submitOnEnter = true, flexGrow = 1, focus = true, onChange = "onInputChange", onSubmit = "onSubmit" }),
      ui.button({
        glyph = "microphone", variant = recording and "destructive" or "ghost",
        tooltip = recording and "Stop recording and send" or "Record a voice message",
        visible = noctalia.getConfig("show_mic_button") ~= false,
        onClick = function() noctalia.state.set(PREFIX .. "record", recording and "stop" or "start") end,
      }),
      ui.button({ glyph = "player-stop", variant = "destructive", tooltip = "Stop", visible = status ~= "idle" and status ~= "error", onClick = "onStop" }),
      ui.button({ glyph = "send", variant = "primary", tooltip = "Send", visible = status == "idle" or status == "error", onClick = "onSubmit" }),
    }))
  end
  -- fixed height + fixed glyph slot: the status line never changes shape between states
  table.insert(layout, ui.row({ height = 38, gap = 8, padding = { left = 12, right = 12, top = 12, bottom = 12 }, align = "center" }, {
    ui.row({ width = 14, height = 14, rotation = spinDeg }, {
      ui.glyph({ name = statusGlyph, size = 14, color = statusColors[status] or "primary" }),
    }),
    ui.label({ text = statusLabel, fontSize = 11, color = statusColors[status] or "on_surface/0.5", maxWidth = 356, maxLines = 1 }),
  }))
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

-- called every animation frame while panel.setNeedsFrameTick(true); throttled to ~11fps for the spinner
local spinnerAccum = 0
function onFrameTick(deltaMs)
  local status = noctalia.state.get(PREFIX .. "status") or "idle"
  if status == "idle" or status == "error" or status == "recording" then return end
  spinnerAccum = spinnerAccum + (tonumber(deltaMs) or 16)
  if spinnerAccum >= 120 then
    spinnerAccum = 0
    render()
  end
end

function onConfigChanged()
  render()
end

noctalia.state.watch(PREFIX .. "messages", function() render() end)
noctalia.state.watch(PREFIX .. "status", function() render() end)
noctalia.state.watch(PREFIX .. "stream", function() render() end)
noctalia.state.watch(PREFIX .. "current_tool", function() render() end)
noctalia.state.watch(PREFIX .. "conversations", function() render() end)
noctalia.state.watch(PREFIX .. "memory", function() render() end)
noctalia.state.watch(PREFIX .. "recording", function() render() end)
noctalia.state.watch(PREFIX .. "providers", function() render() end)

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
