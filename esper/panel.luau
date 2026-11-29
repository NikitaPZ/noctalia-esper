--!nonstrict

local PREFIX = "esper."

-- layout tokens: every screen (chat, history, memory, settings) uses these
-- so margins, cards and rhythm feel like one application
-- spacing scale: 4/8/12 - one value per role, used everywhere
local GUTTER = 12 -- screen edge margin
local GAP = 8 -- between sibling blocks/controls (horizontal and vertical)
local INSET = 4 -- padding/gap inside a container or group
local CARD_PAD = GAP -- padding inside filled cards
local CARD_RADIUS = 10 -- corner radius of cards and containers
local SEG_RADIUS = 6 -- launcher's Style::radiusMd, used by its native segmented control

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
  { id = "mojeek", label = "Mojeek", glyph = "world", needsKey = false, desc = "Keyless HTML search. First in the default order." },
  { id = "duckduckgo", label = "DuckDuckGo", glyph = "search", needsKey = false, desc = "Keyless HTML search; rate-limits quickly (HTTP 202)." },
  { id = "brave", label = "Brave Search", glyph = "bolt", needsKey = true, desc = "Brave Search API; needs an API key (cog). ~$5/month credit." },
  { id = "tavily", label = "Tavily", glyph = "sparkles", needsKey = true, desc = "Tavily API; needs a key (cog). Free tier: 1,000 searches/month." },
  { id = "exa", label = "Exa", glyph = "compass", needsKey = true, desc = "Exa API; needs a key (cog). $10/month free credit." },
}

local TOOL_DEFS = {
  { id = "web_search", label = "web_search", glyph = "world", desc = "Search the web via the enabled providers (in panel order); results are reranked with embeddings and the model cites URLs." },
  { id = "web_fetch", label = "web_fetch", glyph = "file-text", desc = "Fetch and read a specific public HTTPS page (private/loopback IPs refused)." },
  { id = "get_current_time", label = "get_current_time", glyph = "clock", desc = "Read the machine's local date and time." },
  { id = "memory_save", label = "memory_save", glyph = "device-floppy", desc = "Remember a fact about you across chats (stored locally in memory.json)." },
  { id = "memory_recall", label = "memory_recall", glyph = "notes", desc = "Recall remembered facts; the most recent ones are also auto-injected into the system prompt." },
  { id = "memory_forget", label = "memory_forget", glyph = "trash", desc = "Delete a remembered fact." },
  { id = "get_system_info", label = "get_system_info", glyph = "info-circle", desc = "Read-only hardware/OS summary (CPU, RAM, disks, OS)." },
  { id = "list_dir", label = "list_dir", glyph = "folder", desc = "List directory contents under the home dir or /etc (read-only)." },
  { id = "read_file", label = "read_file", glyph = "file", desc = "Read config/text files under the home dir or /etc (read-only; sensitive paths like .ssh or .env are refused)." },
}

local function getTools()
  local t = noctalia.state.get(PREFIX .. "tools")
  if type(t) == "table" then return t end
  local d = {}
  for _, def in ipairs(TOOL_DEFS) do d[def.id] = true end
  return d
end

local function setToolEnabled(id, on)
  local t = getTools()
  t[id] = on and true or false
  noctalia.state.set(PREFIX .. "tools", t)
  render()
end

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
-- note: handlers are inline closures (the tree stores function values directly);
-- _G is readonly in the plugin sandbox, so no dynamic global names

-- one settings row like Noctalia's own settings pages: glyph + label + description
-- on the left, controls on the right, no card background. Fixed height so the
-- vertical distance between rows (and their toggles) is uniform in a section.
local ROW_HEIGHT = 56
local function settingRow(key, glyph, label, desc, enabled, onToggle, extras)
  local textChildren = {
    ui.label({ text = label, fontSize = 13, color = enabled and "on_surface" or "on_surface/0.4" }),
  }
  if desc ~= nil then
    table.insert(textChildren, ui.label({ text = desc, fontSize = 12, color = "on_surface/0.5", maxWidth = 360 }))
  end
  local rowChildren = {
    ui.glyph({ name = glyph, size = 16, color = enabled and "primary" or "on_surface/0.4" }),
    ui.column({ gap = INSET, flexGrow = 1 }, textChildren),
  }
  for _, e in ipairs(extras or {}) do table.insert(rowChildren, e) end
  table.insert(rowChildren, ui.toggle({ checked = enabled, onChange = function(v) onToggle(v == true or v == "true") end }))
  return ui.row({ key = key, height = ROW_HEIGHT, gap = GAP, align = "center" }, rowChildren)
end

local collapsedSections = { providers = false, tools = false }

-- clickable disclosure header: chevron + title; clicking toggles the section body
local function sectionHeader(key, text)
  local collapsed = collapsedSections[key] == true
  return ui.row({
    key = "sec-" .. key, gap = GAP, align = "center",
    padding = { left = GUTTER, right = GUTTER, top = GUTTER, bottom = INSET },
    onClick = function() collapsedSections[key] = not collapsedSections[key] render() end,
    tooltip = collapsed and "Expand" or "Collapse",
  }, {
    ui.glyph({ name = collapsed and "chevron-right" or "chevron-down", size = 16, color = "on_surface/0.5" }),
    ui.label({ text = text, fontSize = 15, color = "on_surface" }),
  })
end

-- one section body: a single subtle rounded container holding plain rows
local function sectionBody(key, rows)
  return ui.column({
    key = key, gap = INSET, padding = CARD_PAD,
    fill = "surface_container_low/0.5", radius = CARD_RADIUS,
  }, rows)
end

-- one segment of the header switcher: a plain button, primary (filled pill,
-- on_primary glyph, native hover) when its view is active, ghost otherwise.
-- The plugin UI API has no per-corner radius, so the pill is uniformly
-- rounded; the launcher's exact per-side shaping lives in the native-only
-- Segmented widget.
local function segBtn(id, glyph, active, pos, tooltip, onClick)
  return ui.button({
    key = "seg-" .. id, glyph = glyph, variant = active and "primary" or "ghost",
    tooltip = tooltip, onClick = onClick,
  })
end

local function renderProviders()
  local p = getProviders()
  local tools = getTools()
  local defById = {}
  for _, d in ipairs(PROVIDER_DEFS) do defById[d.id] = d end
  local children = { sectionHeader("providers", "Search providers") }
  if not collapsedSections.providers then
    table.insert(children, ui.label({
      text = "Tried top to bottom when web_search runs. Cog = API key, arrows = reorder.",
      fontSize = 12, color = "on_surface/0.5", maxWidth = 400,
      padding = { left = GUTTER, right = GUTTER, bottom = INSET },
    }))
  end
  local provRows = {}
  for idx, id in ipairs(p.order) do
    local def = defById[id]
    if def then
      local enabled = type(p.enabled) ~= "table" or p.enabled[id] ~= false
      -- cog (API key) goes left of the reorder arrows
      local extras = {}
      if def.needsKey then
        local hasKey = type(p.keys) == "table" and type(p.keys[id]) == "string" and p.keys[id] ~= ""
        table.insert(extras, ui.button({
          glyph = "settings", variant = "ghost", controlSize = "sm",
          tooltip = "API key" .. (hasKey and " (set)" or ""),
          onClick = function()
            editingKeyFor = id
            keyDraft = hasKey and tostring(p.keys[id]) or ""
            render()
          end,
        }))
      end
      table.insert(extras, ui.button({
        glyph = "chevron-up", variant = "ghost", controlSize = "sm", tooltip = "Move up", enabled = idx > 1,
        onClick = function() moveProvider(id, -1) end,
      }))
      table.insert(extras, ui.button({
        glyph = "chevron-down", variant = "ghost", controlSize = "sm", tooltip = "Move down", enabled = idx < #p.order,
        onClick = function() moveProvider(id, 1) end,
      }))
      local row = settingRow("prov-" .. id, def.glyph, def.label, def.desc, enabled, function(on) setProviderEnabled(id, on) end, extras)
      table.insert(provRows, row)
      if editingKeyFor == id then
        table.insert(provRows, ui.row({ key = "keyrow-" .. id, gap = GAP, align = "center", padding = { left = GUTTER, bottom = INSET } }, {
          ui.input({
            key = "key-" .. id, value = keyDraft, placeholder = "API key", flexGrow = 1,
            onChange = function(v) if type(v) == "table" then keyDraft = tostring(v.value or "") else keyDraft = tostring(v or "") end end,
            onSubmit = function() setProviderKey(id, keyDraft) editingKeyFor = nil render() end,
          }),
          ui.button({
            text = "Save", glyph = "check", variant = "primary", controlSize = "sm",
            onClick = function() setProviderKey(id, keyDraft) editingKeyFor = nil render() end,
          }),
          ui.button({
            glyph = "x", variant = "ghost", controlSize = "sm", tooltip = "Cancel",
            onClick = function() editingKeyFor = nil render() end,
          }),
        }))
      end
    end
  end
  if not collapsedSections.providers then
    table.insert(children, sectionBody("provsec", provRows))
  end
  table.insert(children, sectionHeader("tools", "Tools"))
  if not collapsedSections.tools then
    table.insert(children, ui.label({
      text = "What the model may call on its own while answering.",
      fontSize = 12, color = "on_surface/0.5", maxWidth = 400,
      padding = { left = GUTTER, right = GUTTER, bottom = INSET },
    }))
    local toolRows = {}
    for _, def in ipairs(TOOL_DEFS) do
      local enabled = tools[def.id] ~= false
      table.insert(toolRows, settingRow("tool-" .. def.id, def.glyph, def.label, def.desc, enabled, function(on) setToolEnabled(def.id, on) end))
    end
    table.insert(children, sectionBody("toolsec", toolRows))
  end

  -- voice (TTS) quick controls; persisted by the service to tts.json
  table.insert(children, sectionHeader("voice", "Voice (TTS)"))
  if not collapsedSections.voice then
    local tp = noctalia.state.get(PREFIX .. "tts_prefs")
    if type(tp) ~= "table" then tp = {} end
    local function setPrefs(patch)
      local merged = {
        auto = tp.auto == true,
        volumeDb = tonumber(tp.volumeDb) or 0,
        voice = type(tp.voice) == "string" and tp.voice or "",
      }
      for k, v in pairs(patch) do merged[k] = v end
      noctalia.state.set(PREFIX .. "tts_prefs", merged)
    end
    local voiceRows = {
      ui.row({ gap = GAP, align = "center" }, {
        ui.label({ text = "Speak every reply automatically", fontSize = 13, color = "on_surface", flexGrow = 1 }),
        ui.toggle({ checked = tp.auto == true, onChange = function(v) setPrefs({ auto = v == "true" or v == true }) end }),
      }),
      ui.row({ gap = GAP, align = "center" }, {
        ui.label({ text = "Volume", fontSize = 13, color = "on_surface", flexGrow = 1 }),
        ui.label({ text = tostring(tonumber(tp.volumeDb) or 0) .. " dB", fontSize = 12, color = "on_surface/0.6" }),
      }),
      ui.slider({
        min = 0, max = 24, step = 1, value = tonumber(tp.volumeDb) or 0, flexGrow = 1,
        onChange = function(v) setPrefs({ volumeDb = tonumber(v) or 0 }) end,
      }),
      ui.row({ gap = GAP, align = "center" }, {
        ui.input({
          key = "voice-input", value = type(tp.voice) == "string" and tp.voice or "", placeholder = "voice id (e.g. gb_jane_neutral)",
          fontSize = 12, flexGrow = 1, onChange = function(v) setPrefs({ voice = v }) end,
        }),
        ui.button({
          glyph = "volume-2", variant = "ghost", controlSize = "sm", tooltip = "Preview voice",
          onClick = function() noctalia.state.set(PREFIX .. "speak", "Hello! This is how I sound with the current voice and volume.") end,
        }),
      }),
    }
    table.insert(children, sectionBody("voicesec", voiceRows))
  end
  return ui.scroll({ flexGrow = 1, gap = INSET, padding = { left = GUTTER, right = GUTTER, top = INSET, bottom = GAP } }, children)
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

-- Voxtral TTS emotion/pace tags ([emotion=happy], [pace=slow]) affect speech only,
-- never the chat display
local function stripEmotionTags(text)
  return (text:gsub("%[emotion=[^%]]-%]%s*", ""):gsub("%[pace=[^%]]-%]%s*", ""))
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
    padding = { left = GUTTER, right = GUTTER, top = GAP, bottom = GAP },
  }))
  if #convs == 0 then
    table.insert(children, ui.label({ text = "No archived conversations yet.", fontSize = 12, color = "on_surface/0.5", padding = { left = GUTTER, top = GAP } }))
  end
  for _, c in ipairs(convs) do
    local date = c.created_at > 0 and os.date("%Y-%m-%d %H:%M", c.created_at) or ""
    local meta = date .. " · " .. tostring(c.count or 0) .. " msgs"
    if type(c.model) == "string" and c.model ~= "" then meta = meta .. " · " .. c.model end
    table.insert(children, ui.column({
      key = "conv-" .. tostring(c.id), gap = INSET, padding = CARD_PAD,
      fill = "surface_container_high", radius = CARD_RADIUS,
    }, {
      ui.label({ text = tostring(c.title), fontSize = 13, color = "on_surface", maxWidth = 384 }),
      ui.row({ gap = GAP, align = "center" }, {
        ui.label({ text = meta, fontSize = 12, color = "on_surface/0.5", flexGrow = 1 }),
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
  return ui.scroll({ flexGrow = 1, gap = GAP, padding = { left = GUTTER, right = GUTTER, top = GAP, bottom = GUTTER } }, children)
end

local function renderMemory()
  local mem = noctalia.state.get(PREFIX .. "memory") or {}
  local children = {}
  table.insert(children, ui.label({
    text = "Remembered facts (" .. #mem .. ") - the model saves and recalls these across chats via memory tools.",
    fontSize = 12, color = "on_surface/0.6", maxWidth = 400,
    padding = { left = GUTTER, right = GUTTER, top = GAP, bottom = GAP },
  }))
  if #mem == 0 then
    table.insert(children, ui.label({ text = "No memories yet. Tell the model 'remember this: ...'.", fontSize = 12, color = "on_surface/0.5", padding = { left = GUTTER, top = GAP } }))
  end
  for _, e in ipairs(mem) do
    table.insert(children, ui.column({
      key = "mem-" .. tostring(e.key), gap = INSET, padding = CARD_PAD,
      fill = "surface_container_high", radius = CARD_RADIUS,
    }, {
      ui.row({ gap = GAP, align = "center" }, {
        ui.label({ text = tostring(e.key), fontSize = 12, color = "primary", fontWeight = "semibold", flexGrow = 1 }),
        ui.button({
          glyph = "trash", variant = "ghost", controlSize = "sm", tooltip = "Forget this fact",
          onClick = function() noctalia.state.set(PREFIX .. "forget_memory", tostring(e.key)) end,
        }),
      }),
      ui.label({ text = tostring(e.content), fontSize = 12, color = "on_surface/0.8", maxWidth = 384 }),
    }))
  end
  return ui.scroll({ flexGrow = 1, gap = GAP, padding = { left = GUTTER, right = GUTTER, top = GAP, bottom = GUTTER } }, children)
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
      if msg.notice == true then
        -- display-only notice (errors etc.): dim plain label, never a full card
        if content:match("%S") then
          table.insert(chatChildren, ui.column({ key = "m" .. i, gap = GAP, paddingV = GAP }, {
            ui.label({ text = content, fontSize = 12, color = "on_surface/0.45", maxWidth = 400 }),
          }))
        end
      else
      local nodes = {}
      if content:match("%S") then
        for si, seg in ipairs(splitSegments(content)) do
          if seg.kind == "code" then
            local code = seg.text
            table.insert(nodes, ui.column({
              key = "c" .. i .. "-" .. si, gap = INSET, padding = CARD_PAD,
              fill = "surface_container_high", radius = CARD_RADIUS,
              border = "outline_variant", borderWidth = 1,
            }, {
              ui.row({ gap = GAP, align = "center" }, {
                ui.glyph({ name = "code", size = 14, color = "on_surface/0.5" }),
                ui.label({
                  text = #seg.lang > 0 and seg.lang or "code",
                  fontSize = 12, color = "on_surface/0.5", flexGrow = 1,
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
            local plain = stripEmotionTags(stripLinks(seg.text))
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
              table.insert(chipRows, ui.row({ gap = INSET, align = "start" }, cur))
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
          if #cur > 0 then table.insert(chipRows, ui.row({ gap = INSET, align = "start" }, cur)) end
          table.insert(nodes, ui.column({ gap = INSET, align = "start" }, chipRows))
        end
      end
      if type(msg.tool_calls) == "table" then
        for _, tc in ipairs(msg.tool_calls) do
          local fn = type(tc) == "table" and tc["function"] or {}
          local tname = tostring(fn.name or "tool")
          local icon = "tool" -- fallback; per-tool glyphs come from TOOL_DEFS below
          for _, d in ipairs(TOOL_DEFS) do
            if d.id == tname then icon = d.glyph break end
          end
          local args = tostring(fn.arguments or "")
          if #args > 100 then args = args:sub(1, 100) .. "..." end
          table.insert(nodes, ui.column({
            gap = INSET, padding = CARD_PAD, fill = "surface_container_high", radius = CARD_RADIUS,
            border = "outline_variant", borderWidth = 1,
          }, {
            ui.row({ gap = GAP, align = "center" }, {
              ui.glyph({ name = icon, size = 14, color = "primary" }),
              ui.label({ text = tname, fontSize = 12, color = "primary", fontWeight = "semibold" }),
            }),
            ui.label({ text = args, fontSize = 12, color = "on_surface/0.6", maxWidth = 392 }),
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
        -- one label for name + timecode so the baseline can't misalign
        local nameText = isUser and userName or "Assistant"
        if type(msg.at) == "number" then nameText = nameText .. " · " .. os.date("%H:%M", msg.at) end
        if type(msg.usage) == "table" and type(msg.usage.total) == "number" and msg.usage.total > 0 then
          local t = msg.usage.total
          nameText = nameText .. " · " .. (t >= 1000 and string.format("%.1fk", t / 1000) or tostring(t)) .. " tok"
        end
        local headerRow = {
          ui.label({ text = nameText, fontSize = 12, color = "on_surface/0.5" }),
        }
        for _, b in ipairs(headerBtns) do table.insert(headerRow, b) end
        local msgChildren = { ui.row({ gap = GAP, align = "center" }, headerRow) }
        if type(msg.thinkSecs) == "number" and not isUser then
          table.insert(msgChildren, ui.label({
            text = "Thought for " .. tostring(math.floor(msg.thinkSecs + 0.5)) .. " s",
            fontSize = 12, color = "on_surface/0.4",
          }))
        end
        for _, n in ipairs(nodes) do table.insert(msgChildren, n) end
        table.insert(chatChildren, ui.column({
          key = "m" .. i, gap = GAP, paddingV = GAP,
        }, msgChildren))
      end
      end
    end
  end

  if status == "streaming" and type(stream) == "string" and stream:match("%S") then
    table.insert(chatChildren, ui.column({ key = "stream", gap = GAP, paddingV = GAP, align = "start" }, {
      ui.row({ gap = GAP, align = "center" }, {
        ui.label({ text = "Assistant · " .. os.date("%H:%M"), fontSize = 12, color = "on_surface/0.5" }),
      }),
      ui.markdown({ text = stripEmotionTags(stream), width = 400 }),
    }))
  end

  -- streaming per-tool cards: running tools spin, finished ones keep a record
  local toolActivity = noctalia.state.get(PREFIX .. "tool_activity")
  if type(toolActivity) == "table" then
    for ai, a in ipairs(toolActivity) do
      if type(a) == "table" and type(a.name) == "string" then
        local st = tostring(a.state or "running")
        local icon = st == "done" and "circle-check" or (st == "error" and "circle-x" or "refresh")
        local iconColor = st == "done" and "on_surface/0.5" or (st == "error" and "error" or "primary")
        local args = tostring(a.args or "")
        if #args > 100 then args = args:sub(1, 100) .. "..." end
        table.insert(chatChildren, ui.column({
          key = "act" .. ai, gap = INSET, padding = CARD_PAD,
          fill = "surface_container_high", radius = CARD_RADIUS,
          border = "outline_variant", borderWidth = 1,
        }, {
          ui.row({ gap = GAP, align = "center" }, {
            ui.row({
              width = 14, height = 14, align = "center", justify = "center",
              rotation = st == "running" and ((math.floor((noctalia.nowMs() or 0) / 120) % 12) * 30) or 0,
            }, {
              ui.glyph({ name = icon, size = 14, color = iconColor }),
            }),
            ui.label({ text = a.name, fontSize = 12, color = "primary", fontWeight = "semibold" }),
          }),
          ui.label({ text = args, fontSize = 12, color = "on_surface/0.6", maxWidth = 392 }),
        }))
      end
    end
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
    middle = ui.column({ flexGrow = 1, gap = GAP, padding = GUTTER, align = "center", justify = "center" }, {
      ui.glyph({ name = "sparkles", size = 40, color = "on_surface/0.3" }),
      ui.label({ text = "Ask anything", fontSize = 15, color = "on_surface/0.4" }),
      ui.label({
        text = "Web search, your files and memory, or just a chat - the model picks the tools.",
        fontSize = 12, color = "on_surface/0.3", maxWidth = 300, textAlign = "center",
      }),
    })
  else
    middle = ui.scroll({ flexGrow = 1, gap = GAP, padding = { left = GUTTER, right = GUTTER, top = GAP, bottom = GUTTER }, stickToBottom = true, onScroll = "onChatScroll", scrollToBottomRev = atBottom and scrollRev or nil }, chatChildren)
  end

  local layout = {
    ui.row({ gap = GAP, padding = { left = GUTTER, right = GUTTER, top = GUTTER, bottom = GAP }, align = "center" }, {
      -- segmented view switcher first (left), launcher-style: one filled pill
      -- for the active view in a shared container, thin vertical dividers
      ui.row({ gap = 0, padding = INSET, fill = "surface_container_low/0.5", radius = SEG_RADIUS, align = "center" }, {
        segBtn("history", "history", showHistory, "first", "Conversation history", function()
          showHistory = not showHistory; showMemory = false; showProviders = false; render()
        end),
        -- explicit-height box: a separator does not stretch under align="center" and renders 0px tall
        ui.box({ width = 1, height = 18, fill = "outline_variant", radius = 1 }),
        segBtn("notes", "notes", showMemory, "mid", "Remembered facts (memory)", function()
          showMemory = not showMemory; showHistory = false; showProviders = false; render()
        end),
        ui.box({ width = 1, height = 18, fill = "outline_variant", radius = 1 }),
        segBtn("settings", "settings", showProviders, "last", "Tools & search providers", function()
          showProviders = not showProviders; showHistory = false; showMemory = false; render()
        end),
      }),
      -- dropdown takes all space between the switcher and the right buttons
      -- (row gap=GAP provides the margins); the clipped wrapper lets it shrink
      -- below its natural width instead of overflowing the 440px panel
      ui.row({ flexGrow = 1, clip = true }, {
        ui.select({ options = models, selectedIndex = modelIdx, flexGrow = 1, placeholder = "No models - set API key", onChange = "onModelChange" }),
      }),
      ui.button({
        glyph = "plus", variant = "primary", controlSize = "sm", tooltip = "New chat (current chat is saved to history)",
        onClick = function()
          showHistory = false; showMemory = false; showProviders = false
          noctalia.state.set(PREFIX .. "new_chat", true)
          render()
        end,
      }),
      ui.button({
        glyph = "x", variant = "ghost", controlSize = "sm", tooltip = "Close",
        onClick = function() panel.close() end,
      }),
    }),
    middle,
  }
  if showingChat then
    -- bottom padding 0: the status strip contributes 12px above its text and
    -- 12px below, so input->status and status->panel-bottom are both 12px
    table.insert(layout, ui.row({ gap = GAP, padding = { left = GUTTER, right = GUTTER, top = GAP, bottom = 0 }, align = "center" }, {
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
  -- fixed height + fixed glyph slot: the status line never changes shape between
  -- states; 12px top/bottom padding keeps it equidistant from the input row
  -- above (whose bottom padding is 0) and the panel bottom
  table.insert(layout, ui.row({ height = 38, gap = GAP, padding = { left = GUTTER, right = GUTTER, top = 12, bottom = 12 }, align = "center" }, {
    ui.row({ width = 14, height = 14, align = "center", justify = "center", rotation = spinDeg }, {
      ui.glyph({ name = statusGlyph, size = 14, color = statusColors[status] or "primary" }),
    }),
    ui.label({ text = statusLabel, fontSize = 12, color = statusColors[status] or "on_surface/0.5", maxWidth = 356, maxLines = 1 }),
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
noctalia.state.watch(PREFIX .. "tools", function() render() end)
noctalia.state.watch(PREFIX .. "tool_activity", function() render() end)
noctalia.state.watch(PREFIX .. "tts_prefs", function() render() end)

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

-- panel keyboard flow (manifest capture_keys): Ctrl+L refocuses the input,
-- Ctrl+Up loads the last user message back into the input for editing
function onKey(chord, pressed)
  if pressed ~= "true" and pressed ~= true then return end
  local c = tostring(chord or ""):lower()
  if c == "ctrl+l" then
    inputKey = inputKey + 1 -- rebuild the input node with focus = true
    render()
  elseif c == "ctrl+up" then
    local msgs = noctalia.state.get(PREFIX .. "messages") or {}
    for i = #msgs, 1, -1 do
      local m = msgs[i]
      if type(m) == "table" and m.role == "user" and type(m.content) == "string" and m.content ~= "" then
        inputText = m.content
        inputKey = inputKey + 1
        render()
        return
      end
    end
  end
end
