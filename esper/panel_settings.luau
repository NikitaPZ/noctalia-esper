-- panel_settings.luau - the settings view (providers/tools rows,
-- TTS / voice rows, effort dropdown) + its state helpers, extracted from
-- panel.luau. Shares tokens/primitives/state through P; panel.luau calls
-- P.renderProviders / P.effortSelect. The daemon has no section here any more:
-- the service owns probe + boot auto-install, and the status strip's health
-- dot (panel.luau) is the only daemon status surface.
return function(noctalia, P)

local function getTools()
  local t = noctalia.state.get(P.SK.tools)
  if type(t) == "table" then return t end
  local d = {}
  for _, def in ipairs(P.TOOL_DEFS) do d[def.id] = true end
  return d
end

local function setToolEnabled(id, on)
  local t = getTools()
  t[id] = on and true or false
  noctalia.state.set(P.SK.tools, t)
  P.render()
end

-- display form of the user-tool manifest dir (~ for the home prefix keeps it
-- short enough to read in a hint line); the SERVICE owns the actual scan
local function userToolsDir()
  local dir = P.defs.userConfigDir(noctalia)
  if type(dir) ~= "string" or dir == "" then return P.defs.USER_TOOLS_DIR_NAME end
  local p = dir .. "/" .. P.defs.USER_TOOLS_DIR_NAME
  local home = noctalia.getenv("HOME") or ""
  if home ~= "" and p:sub(1, #home) == home then p = "~" .. p:sub(#home + 1) end
  return p
end

-- display form of the user SKILLS dir (phase 3); builtins ship inside the
-- plugin dir and are not shown here
local function skillsDir()
  local dir = P.defs.userConfigDir(noctalia)
  if type(dir) ~= "string" or dir == "" then return P.defs.SKILLS_DIR_NAME end
  local p = dir .. "/" .. P.defs.SKILLS_DIR_NAME
  local home = noctalia.getenv("HOME") or ""
  if home ~= "" and p:sub(1, #home) == home then p = "~" .. p:sub(#home + 1) end
  return p
end

-- MCP servers: per-server enabled toggles ride the mcp_servers state key
-- (write: panel, read: service at scan time); the scan report rides mcp_status
local function getMcpServers()
  local t = noctalia.state.get(P.SK.mcp_servers)
  if type(t) == "table" then return t end
  return {}
end

local function setMcpServerEnabled(name, on)
  local t = getMcpServers()
  t[name] = on and true or false
  noctalia.state.set(P.SK.mcp_servers, t)
  -- the toggle only takes effect at the next scan, so fire the rescan nonce too
  noctalia.state.set(P.SK.tools_rescan, os.time())
  P.render()
end

local function mcpServersDir()
  local dir = P.defs.userConfigDir(noctalia)
  if type(dir) ~= "string" or dir == "" then return P.defs.MCP_DIR_NAME end
  local p = dir .. "/" .. P.defs.MCP_DIR_NAME
  local home = noctalia.getenv("HOME") or ""
  if home ~= "" and p:sub(1, #home) == home then p = "~" .. p:sub(#home + 1) end
  return p
end

local function getProviders()
  local p = noctalia.state.get(P.SK.providers)
  if type(p) == "table" and type(p.order) == "table" then return p end
  -- fallback before the service publishes state: the def order (keyless first)
  local order = {}
  for _, d in ipairs(P.PROVIDER_DEFS) do table.insert(order, d.id) end
  return { order = order, enabled = {}, keys = {}, deepFetch = "off" }
end

local function sendProviders(p)
  noctalia.state.set(P.SK.providers, p)
  P.render()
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

-- deep fetch failover: off (default) or a keyed provider whose extract API is
-- used for bot-blocked/empty pages (sends the URL to that provider)
local function setDeepFetch(id)
  local p = getProviders()
  p.deepFetch = (id == "tavily" or id == "exa") and id or "off"
  sendProviders(p)
end

P.editingKeyFor = nil
P.keyDraft = ""
P.keyDraftKey = 0 -- bumped on paste so the key input re-creates with the appended text
-- note: handlers are inline closures (the tree stores function values directly);
-- _G is readonly in the plugin sandbox, so no dynamic global names

-- ── Components ────────────────────────────────────────────────────────────────

-- content card: elevated fill + hairline border + one radius — used for code
-- blocks, conversation and memory entries (pass fill = C.chrome
-- for the half-transparent variant)

local function renderProviders()
  local p = getProviders()
  local tools = getTools()
  local defById = {}
  for _, d in ipairs(P.PROVIDER_DEFS) do defById[d.id] = d end
  local children = { P.sectionHeader("providers", "Search providers") }
  if not P.collapsedSections.providers then
    table.insert(children, P.hint("Tried in order. Cog = key, arrows = reorder."))
  end
  local provRows = {}
  for idx, id in ipairs(p.order) do
    local def = defById[id]
    if def then
      local enabled = type(p.enabled) ~= "table" or p.enabled[id] ~= false
      -- cog (API key) goes left of the reorder arrows; optionalKey providers
      -- (key field marked optional) get the same field
      local extras = {}
      local keyIsOptional = def.optionalKey == true and def.needsKey ~= true
      if def.needsKey or keyIsOptional then
        local hasKey = type(p.keys) == "table" and type(p.keys[id]) == "string" and p.keys[id] ~= ""
        table.insert(extras, P.iconBtn("key-" .. id, "tool", "Key" .. (keyIsOptional and " (optional)" or "") .. (hasKey and " (set)" or ""), function()
          if P.editingKeyFor == id then
            P.editingKeyFor = nil -- toggle: second click closes the key field
          else
            P.editingKeyFor = id
            P.keyDraft = hasKey and tostring(p.keys[id]) or ""
          end
          P.render()
        end))
      end
      table.insert(extras, P.ui.button({
        key = "up-" .. id, glyph = "chevron-up", variant = "ghost", controlSize = "sm", tooltip = "Move up", enabled = idx > 1,
        onClick = function() moveProvider(id, -1) end,
      }))
      table.insert(extras, P.ui.button({
        key = "down-" .. id, glyph = "chevron-down", variant = "ghost", controlSize = "sm", tooltip = "Move down", enabled = idx < #p.order,
        onClick = function() moveProvider(id, 1) end,
      }))
      local row = P.settingRow("prov-" .. id, def.glyph, def.label, def.desc, enabled, function(on) setProviderEnabled(id, on) end, extras)
      table.insert(provRows, row)
      if P.editingKeyFor == id then
        table.insert(provRows, P.ui.row({ key = "keyrow-" .. id, gap = P.GAP, align = "center", padding = { left = 0, right = 0, top = 0, bottom = P.INSET } }, {
          P.ui.input({
            key = "key-" .. id .. "-" .. P.keyDraftKey, value = P.keyDraft, placeholder = keyIsOptional and "API key (optional)" or "API key", flexGrow = 1, focus = true,
            onChange = function(v) if type(v) == "table" then P.keyDraft = tostring(v.value or "") else P.keyDraft = tostring(v or "") end end,
            onSubmit = function() setProviderKey(id, P.keyDraft) P.editingKeyFor = nil P.render() end,
          }),
          P.ui.button({
            text = "Save", glyph = "check", variant = "primary", controlSize = "sm",
            onClick = function() setProviderKey(id, P.keyDraft) P.editingKeyFor = nil P.render() end,
          }),
          P.iconBtn("cancel-" .. id, "x", "Cancel", function() P.editingKeyFor = nil P.render() end),
        }))
      end
    end
  end
  -- deep fetch failover row (opt-in, off by default): on bot-blocked or empty
  -- pages the URL is sent to the chosen provider's extract API
  do
    local deep = type(p.deepFetch) == "string" and p.deepFetch or "off"
    if deep ~= "off" and deep ~= "tavily" and deep ~= "exa" then deep = "off" end
    local deepIds = { "off", "tavily", "exa" }
    local deepOpts = { "Off", "Tavily", "Exa" }
    local deepIdx = 0
    for i, id in ipairs(deepIds) do
      if id == deep then deepIdx = i - 1 end
    end
    local deepKeySet = deep ~= "off" and type(p.keys) == "table"
      and type(p.keys[deep]) == "string" and p.keys[deep] ~= ""
    local desc = "On bot-blocked or empty pages, fetch through the provider's extract API (sends the URL to the provider)."
    if deep ~= "off" and not deepKeySet then
      desc = desc .. " No " .. (deep == "tavily" and "Tavily" or "Exa") .. " key set - set it above."
    end
    table.insert(provRows, P.ui.row({ key = "deepfetch", gap = P.GAP, align = "center", padding = { left = 0, right = 0, top = P.ROW_PAD, bottom = P.ROW_PAD } }, {
      P.ui.glyph({ name = "world-download", size = P.G_MD, color = deep ~= "off" and P.C.accent or P.C.faint }),
      P.ui.column({ gap = P.INSET, flexGrow = 1 }, {
        P.ui.label({ text = "Deep fetch failover", fontSize = P.T_BODY, color = deep ~= "off" and P.C.text or P.C.faint }),
        P.ui.label({ text = desc, fontSize = P.T_CAP, color = P.C.dim, maxWidth = P.W_DESC }),
      }),
      P.ui.select({
        key = "deepfetch-select", options = deepOpts, selectedIndex = deepIdx, controlSize = "sm",
        onChange = function(idx)
          local id = deepIds[(tonumber(idx) or 0) + 1]
          if type(id) == "string" then setDeepFetch(id) end
        end,
      }),
    }))
  end
  if not P.collapsedSections.providers then
    table.insert(children, P.sectionBody("provsec", provRows))
  end
  table.insert(children, P.sectionHeader("tools", "Tools"))
  if not P.collapsedSections.tools then
    table.insert(children, P.hint("Tools the model may call on its own."))
    local toolRows = {}
    for _, def in ipairs(P.TOOL_DEFS) do
      local enabled = tools[def.id] ~= false
      table.insert(toolRows, P.settingRow("tool-" .. def.id, def.glyph, def.label, def.desc, enabled, function(on) setToolEnabled(def.id, on) end))
    end
    table.insert(children, P.sectionBody("toolsec", toolRows))

    -- user-defined manifest tools: the service scans <userConfigDir>/tools and
    -- publishes this state key, so the panel only renders (one scan code path,
    -- shared with plugin start). Refresh writes a NONCE, not a bare true.
    local uts = noctalia.state.get(P.SK.tools_user)
    if type(uts) ~= "table" then uts = {} end
    local utRows = type(uts.tools) == "table" and uts.tools or {}
    local utErrors = type(uts.errors) == "table" and uts.errors or {}
    local userRows = {
      P.ui.row({ key = "usertools-head", gap = P.GAP, align = "center", padding = { left = 0, right = 0, top = P.INSET, bottom = P.INSET } }, {
        P.ui.label({
          text = "User tools - drop a JSON manifest into " .. userToolsDir(),
          fontSize = P.T_CAP, color = P.C.dim, flexGrow = 1,
        }),
        P.iconBtn("user-tools-refresh", "refresh", "Rescan the manifest dir", function()
          noctalia.state.set(P.SK.tools_rescan, os.time())
        end),
      }),
    }
    for _, def in ipairs(utRows) do
      local id = tostring(def.id or "")
      if id ~= "" then
        table.insert(userRows, P.settingRow(
          "usertool-" .. id, tostring(def.glyph or "terminal"), tostring(def.label or id), tostring(def.desc or ""),
          tools[id] ~= false, function(on) setToolEnabled(id, on) end))
      end
    end
    for _, e in ipairs(utErrors) do
      if type(e) == "table" then
        table.insert(userRows, P.ui.label({
          text = P.truncUtf8(tostring(e.file or "?") .. ": " .. tostring(e.message or "invalid manifest"), 140),
          fontSize = P.T_CAP, color = P.C.danger, maxWidth = P.W_CONTENT,
        }))
      end
    end
    table.insert(userRows, P.ui.label({
      text = tostring(#utRows) .. " user tool" .. (#utRows == 1 and "" or "s") .. " · " .. tostring(#utErrors) .. " invalid",
      fontSize = P.T_CAP, color = P.C.faint,
    }))
    table.insert(children, P.sectionBody("usertools", userRows))

    -- Skills (phase 3): the service scans builtin <pluginDir>/skills.d + user
    -- <userConfigDir>/skills and publishes this state key; per-skill toggles
    -- ride the SAME tools map as tool ids (one toggle machinery). Refresh
    -- rides the same tools_rescan nonce (one scan path).
    local ss = noctalia.state.get(P.SK.skills)
    if type(ss) ~= "table" then ss = {} end
    local ssRows = type(ss.skills) == "table" and ss.skills or {}
    local ssErrors = type(ss.errors) == "table" and ss.errors or {}
    local skillRows = {
      P.ui.row({ key = "skills-head", gap = P.GAP, align = "center", padding = { left = 0, right = 0, top = P.INSET, bottom = P.INSET } }, {
        P.ui.label({
          text = "Skills - drop a .md file into " .. skillsDir() .. " (builtins ship with the plugin)",
          fontSize = P.T_CAP, color = P.C.dim, flexGrow = 1,
        }),
        P.iconBtn("skills-refresh", "refresh", "Rescan the skills dirs", function()
          noctalia.state.set(P.SK.tools_rescan, os.time())
        end),
      }),
    }
    for _, def in ipairs(ssRows) do
      local id = tostring(def.id or "")
      if id ~= "" then
        table.insert(skillRows, P.settingRow(
          "skill-" .. id, tostring(def.glyph or "book"), tostring(def.label or id), tostring(def.desc or ""),
          tools[id] ~= false, function(on) setToolEnabled(id, on) end))
      end
    end
    for _, e in ipairs(ssErrors) do
      if type(e) == "table" then
        table.insert(skillRows, P.ui.label({
          text = P.truncUtf8(tostring(e.file or "?") .. ": " .. tostring(e.message or "invalid skill file"), 140),
          fontSize = P.T_CAP, color = P.C.danger, maxWidth = P.W_CONTENT,
        }))
      end
    end
    table.insert(skillRows, P.ui.label({
      text = tostring(#ssRows) .. " skill" .. (#ssRows == 1 and "" or "s") .. " · " .. tostring(#ssErrors) .. " invalid",
      fontSize = P.T_CAP, color = P.C.faint,
    }))
    table.insert(children, P.sectionBody("skills", skillRows))

    -- MCP servers (PROTOCOL 16): the service scans <userConfigDir>/mcp/
    -- servers.json through the daemon's /mcp/call and publishes mcp_status;
    -- this section only renders the report + the per-server toggles. Refresh
    -- rides the same tools_rescan nonce as the manifest tools (one scan path).
    local ms = noctalia.state.get(P.SK.mcp_status)
    if type(ms) ~= "table" then ms = {} end
    local msServers = type(ms.servers) == "table" and ms.servers or {}
    local msToggles = getMcpServers()
    local mcpRows = {
      P.ui.row({ key = "mcp-head", gap = P.GAP, align = "center", padding = { left = 0, right = 0, top = P.INSET, bottom = P.INSET } }, {
        P.ui.label({
          text = "MCP servers - drop a servers.json into " .. mcpServersDir(),
          fontSize = P.T_CAP, color = P.C.dim, flexGrow = 1,
        }),
        P.iconBtn("mcp-refresh", "refresh", "Rescan the MCP servers", function()
          noctalia.state.set(P.SK.tools_rescan, os.time())
        end),
      }),
    }
    -- sorted server names for a stable render
    local mcpNames = {}
    for name in pairs(msServers) do
      if type(name) == "string" then table.insert(mcpNames, name) end
    end
    table.sort(mcpNames)
    for _, name in ipairs(mcpNames) do
      local st = msServers[name]
      if type(st) == "table" then
        local statusText
        if st.skipped == true or st.enabled == false then
          statusText = "disabled"
        elseif st.ok == true then
          statusText = "ok · " .. tostring(tonumber(st.tools) or 0) .. " tool" .. ((tonumber(st.tools) or 0) == 1 and "" or "s")
        else
          statusText = "error: " .. P.truncUtf8(tostring(st.error or "unknown"), 120)
        end
        table.insert(mcpRows, P.settingRow(
          "mcpserver-" .. name, "plug", name, statusText,
          msToggles[name] ~= false, function(on) setMcpServerEnabled(name, on) end))
      end
    end
    if type(ms.configError) == "string" and ms.configError ~= "" then
      table.insert(mcpRows, P.ui.label({
        text = P.truncUtf8("servers.json: " .. ms.configError, 160),
        fontSize = P.T_CAP, color = P.C.danger, maxWidth = P.W_CONTENT,
      }))
    elseif type(ms.gate) == "string" and ms.gate ~= "" then
      table.insert(mcpRows, P.ui.label({
        text = P.truncUtf8("MCP gated: " .. ms.gate, 160),
        fontSize = P.T_CAP, color = P.C.danger, maxWidth = P.W_CONTENT,
      }))
    end
    table.insert(mcpRows, P.ui.label({
      text = tostring(tonumber(ms.count) or 0) .. " MCP tool" .. ((tonumber(ms.count) or 0) == 1 and "" or "s")
        .. (#mcpNames > 0 and (" · " .. #mcpNames .. " server" .. (#mcpNames == 1 and "" or "s")) or "")
        .. (#mcpNames == 0 and ms.servers == nil and " (not scanned yet)" or ""),
      fontSize = P.T_CAP, color = P.C.faint,
    }))
    table.insert(children, P.sectionBody("mcpservers", mcpRows))
  end

  -- voice (TTS) quick controls; persisted by the service to tts.json
  -- (collected separately so the Voice section renders at the top)
  local voiceChildren = { P.sectionHeader("voice", "Voice") }
  if not P.collapsedSections.voice then
    local tp = noctalia.state.get(P.SK.tts_prefs)
    if type(tp) ~= "table" then tp = {} end
    -- voice_extras off: the Voxtral-only controls (clone/list, expressiveness,
    -- live mic) are hidden; only the portable voice id / volume / auto-speak
    -- rows remain
    local voiceExtras = noctalia.getConfig("voice_extras") ~= false
    local function setPrefs(patch)
      local merged = {
        auto = tp.auto == true,
        volumeDb = tonumber(tp.volumeDb) or 0,
        expressiveness = tonumber(tp.expressiveness) or 0,
        voice = type(tp.voice) == "string" and tp.voice or "",
        voiceName = type(tp.voiceName) == "string" and tp.voiceName or "",
        liveMic = tp.liveMic == true,
        liveAutoSend = true, -- always on; the panel no longer exposes the toggle
      }
      for k, v in pairs(patch) do merged[k] = v end
      noctalia.state.set(P.SK.tts_prefs, merged)
    end
    local rowPad = { left = 0, right = 0, top = P.INSET, bottom = P.INSET }
    local voiceRows = {
      -- preset dropdown of saved voices (clones first, then presets)
      (function()
        local vlist = noctalia.state.get(P.SK.voice_list)
        if type(vlist) ~= "table" then vlist = {} end
        local cur = type(tp.voice) == "string" and tp.voice or ""
        local sel, opts, ids = 0, {}, {}
        for i, v in ipairs(vlist) do
          table.insert(opts, tostring(v.label or v.id))
          table.insert(ids, v.id)
          if v.id == cur then sel = i - 1 end
        end
        -- only cloned voices (custom=true) are deletable; presets are
        -- server-managed, so the trash button only shows for a clone selection
        local selEntry = vlist[sel + 1]
        local canDelete = type(selEntry) == "table" and selEntry.custom == true and type(selEntry.id) == "string"
        return P.ui.row({ gap = P.GAP, align = "center", padding = rowPad }, {
          P.ui.select({
            key = "voice-preset", options = opts, selectedIndex = sel, controlSize = "sm", flexGrow = 1,
            placeholder = "no saved voices - hit refresh",
            onChange = function(idx)
              local i = (tonumber(idx) or 0) + 1
              if type(ids[i]) == "string" then
                -- voiceName is only for cloned voices (custom=true); presets
                -- have a display name but must not be labeled "cloned voice"
                local vn = ""
                if vlist[i].custom == true and type(vlist[i].name) == "string" then vn = vlist[i].name end
                setPrefs({ voice = ids[i], voiceName = vn })
              end
            end,
          }),
          -- preview while idle, stop while a sample (or any TTS) is playing
          (function()
            local st = noctalia.state.get(P.SK.status) or "idle"
            if st == "speaking" then
              return P.ui.button({
                glyph = "player-stop", variant = "destructive", controlSize = "sm", tooltip = "Stop",
                onClick = function() noctalia.state.set(P.SK.stop, true) end,
              })
            end
            return P.iconBtn("voice-preview", "volume-2", "Preview", function()
              noctalia.state.set(P.SK.speak, "Hello! This is how I sound with the current voice and volume.")
            end)
          end)(),
          P.iconBtn("voice-list-refresh", "refresh", "Refresh", function()
            noctalia.state.set(P.SK.refresh_voices, true)
          end),
          P.ui.button({
            key = "voice-delete", glyph = "trash", variant = "ghost", controlSize = "sm",
            visible = canDelete, tooltip = "Delete the selected cloned voice",
            onClick = function()
              noctalia.state.set(P.SK.delete_voice, { id = selEntry.id, name = selEntry.name })
            end,
          }),
        })
      end)(),
      -- free-text voice id: providers without /audio/voices leave the dropdown
      -- above empty, so the voice is typed here (Enter applies); the tts_voice
      -- setting is the seed default
      P.ui.row({ key = "voice-id-row", gap = P.GAP, align = "center", padding = rowPad }, {
        P.ui.label({ text = "Voice id", fontSize = P.T_BODY, color = P.C.text }),
        P.ui.input({
          key = "voice-id", value = type(tp.voice) == "string" and tp.voice or "",
          placeholder = "voice id (Enter applies)", flexGrow = 1,
          onSubmit = function(v)
            local val = type(v) == "table" and tostring(v.value or "") or tostring(v or "")
            val = val:gsub("^%s+", ""):gsub("%s+$", "")
            if val ~= "" then setPrefs({ voice = val, voiceName = "" }) end
          end,
        }),
      }),
    }
    if voiceExtras then
      -- clone: any audio file (max 10 MiB) becomes a saved voice and the TTS
      -- voice; sits right under the preset dropdown it feeds (needs the
      -- provider's /audio/voices API, so it is part of the speech extras)
      table.insert(voiceRows, P.ui.label({
        text = "Clone any audio file (max 10 MiB) into a saved voice - it becomes the TTS voice and appears in the list above.",
        fontSize = P.T_CAP, color = P.C.dim, maxWidth = P.W_CONTENT,
      }))
      table.insert(voiceRows, P.ui.row({ gap = P.GAP, align = "center", padding = rowPad }, {
        P.ui.button({
          text = "Pick audio file & clone", glyph = "folder-open", variant = "primary", controlSize = "sm", flexGrow = 1,
          tooltip = "Summon a file picker; the chosen audio file is cloned into a saved voice",
          onClick = function()
            noctalia.state.set(P.SK.pick_voice_file, true)
          end,
        }),
      }))
    end
    table.insert(voiceRows, P.ui.row({ gap = P.GAP, align = "center", padding = rowPad }, {
      P.ui.label({ text = "Volume", fontSize = P.T_BODY, color = P.C.text, flexGrow = 1 }),
      P.ui.label({ text = tostring(tonumber(tp.volumeDb) or 0) .. " dB", fontSize = P.T_CAP, color = P.C.dim }),
    }))
    table.insert(voiceRows, P.ui.slider({
      min = 0, max = 12, step = 1, value = tonumber(tp.volumeDb) or 0, flexGrow = 1,
      onChange = function(v) setPrefs({ volumeDb = tonumber(v) or 0 }) end,
    }))
    if voiceExtras then
      table.insert(voiceRows, (function()
        -- 0 = omit the request field = the provider's default
        local ex = tonumber(tp.expressiveness) or 0
        return P.ui.row({ gap = P.GAP, align = "center", padding = rowPad }, {
          P.ui.label({ text = "Expressiveness", fontSize = P.T_BODY, color = P.C.text, flexGrow = 1 }),
          P.ui.label({ text = ex > 0 and string.format("%.1f", ex) or "default", fontSize = P.T_CAP, color = P.C.dim }),
        })
      end)())
      table.insert(voiceRows, P.ui.slider({
        min = 0, max = 5, step = 0.5, value = tonumber(tp.expressiveness) or 0, flexGrow = 1,
        onChange = function(v) setPrefs({ expressiveness = tonumber(v) or 0 }) end,
      }))
      -- live mic: the mic button then starts a realtime STT session (the
      -- service dispatches on the record key); the transcript is always
      -- auto-sent at the end of the turn
      table.insert(voiceRows, P.settingRow("live-mic", "microphone", "Live mic", "Mic button starts a realtime voice session; the transcript is sent automatically at the end of the turn.", tp.liveMic == true, function(on) setPrefs({ liveMic = on }) end))
    else
      table.insert(voiceRows, P.ui.label({
        text = "Speech extras are off (the voice_extras setting): voice list/cloning, expressiveness, pronunciation hints and live mic are disabled - only the portable voice id and volume above are sent.",
        fontSize = P.T_CAP, color = P.C.dim, maxWidth = P.W_CONTENT,
      }))
    end
    table.insert(voiceRows, P.settingRow("auto-speak", "volume-2", "Auto speak", "Read every reply aloud automatically.", tp.auto == true, function(on) setPrefs({ auto = on }) end))
    table.insert(voiceChildren, P.sectionBody("voicesec", voiceRows))
  end
  -- Voice first, then the providers/tools sections
  local ordered = {}
  for _, c in ipairs(voiceChildren) do table.insert(ordered, c) end
  for _, c in ipairs(children) do table.insert(ordered, c) end
  return P.ui.scroll(P.scrollProps(), ordered)
end

P.statusTexts = {
  idle = "Ready",
  thinking = "Thinking...",
  streaming = "Typing...",
  searching = "Searching the web...",
  fetching = "Fetching page...",
  speaking = "Speaking...",
  recording = "Recording... (tap mic to stop)",
  listening = "Listening... (tap mic to stop)",
  transcribing = "Transcribing...",
  error = "Error",
}

-- status colors/glyphs derive from the shared status language in defs.luau so
-- the panel strip and the bar widget cannot drift apart; the panel maps the
-- role names onto its own C tokens and dims the idle text (C.faint)
P.statusColors = {}
for st, spec in pairs(P.defs.STATUS_LANGUAGE) do
  local role = spec.color or "on_surface"
  P.statusColors[st] = st == "idle" and P.C.faint
    or (role == "error" and P.C.danger or (role == "primary" and P.C.accent or P.C.text))
end

-- fixed glyph slot per state so the status text never shifts sideways; busy
-- states without their own glyph spin defs.STATUS_BUSY_GLYPH
P.statusGlyphs = { idle = P.defs.STATUS_IDLE_GLYPH_PANEL }
for st, spec in pairs(P.defs.STATUS_LANGUAGE) do
  if spec.glyph then P.statusGlyphs[st] = spec.glyph end
end

-- ("untilMs", not "until": until is a reserved word and not a valid field name)

local function effortSelect()
  local effort = noctalia.state.get(P.SK.reasoning_effort) or "default"
  local model = noctalia.state.get(P.SK.model) or ""
  local profile = P.defs.effortProfileFor(model)
  local learned = noctalia.state.get(P.SK.effort_learned)
  local learnedSet = type(learned) == "table" and type(learned.unsupported) == "table"
    and learned.unsupported[model] or nil
  local effortOptions = { "default" }
  for _, o in ipairs(profile.options) do
    if not (type(learnedSet) == "table" and learnedSet[o]) then table.insert(effortOptions, o) end
  end
  local offered = {}
  for _, o in ipairs(effortOptions) do offered[o] = true end
  -- snap on model change (or after a learned rejection): a persisted effort
  -- the model no longer offers moves to the nearest rank (ties go up, so a
  -- legacy medium on a GLM model lands on high), written through the
  -- existing reasoning_effort watch chain so it persists and re-renders
  -- an effort outside the model's offered ladder - including one hand-written
  -- into effort.json - is snapped on the next render and persisted back, so
  -- effort.json is NOT an override surface for values the panel does not offer
  if not offered[effort] then
    local er = P.defs.EFFORT_RANK[effort] or 0
    local best, bestDist = "default", math.abs(er - P.defs.EFFORT_RANK.default)
    for _, o in ipairs(effortOptions) do
      local r = P.defs.EFFORT_RANK[o] or 0
      local d = math.abs(er - r)
      if d < bestDist or (d == bestDist and r > (P.defs.EFFORT_RANK[best] or 0)) then
        best, bestDist = o, d
      end
    end
    noctalia.state.set(P.SK.reasoning_effort, best)
    effort = best
  end
  local effortIdx = 0
  for i, e in ipairs(effortOptions) do
    if e == effort then effortIdx = i - 1 break end
  end
  -- default control size: matches the model select it sits next to in the header
  return P.ui.select({
    key = "effort", options = effortOptions, selectedIndex = effortIdx,
    onChange = function(idx, text)
      local v = effortOptions[(tonumber(idx) or 0) + 1] or tostring(text or "") or "default"
      if not offered[v] then v = "default" end
      noctalia.state.set(P.SK.reasoning_effort, v)
    end,
  })
end

return {
  effortSelect = effortSelect,
  getProviders = getProviders,
  getTools = getTools,
  moveProvider = moveProvider,
  renderProviders = renderProviders,
  sendProviders = sendProviders,
  setDeepFetch = setDeepFetch,
  setProviderEnabled = setProviderEnabled,
  setProviderKey = setProviderKey,
  setToolEnabled = setToolEnabled,
  skillsDir = skillsDir,
  userToolsDir = userToolsDir,
}
end
