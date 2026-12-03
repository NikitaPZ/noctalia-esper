--!nonstrict

local PREFIX = "esper."

-- ── Design tokens ────────────────────────────────────────────────────────────
-- The whole panel's visual language lives in this one block:
--   spacing scale, corner radii, a small color-role palette, a type scale and
--   glyph sizes. Components below only ever reference these tokens, so every
--   screen (chat, history, memory, settings) shares one margin, one card style
--   and one set of text colors.

-- spacing scale: one value per role
local EDGE = 12 -- screen edge margin (header row, scrolls, input, status)
local GAP = 8 -- between sibling blocks/controls
local GAP_NONE = 0 -- explicit "flush" gap (root column, switcher container)
local INSET = 4 -- padding/gap inside a container or group
local CARD_PAD = GAP -- padding inside filled cards
local GAP_MSG = GAP * 3 -- between chat message blocks (intra-message gap is
-- GAP; the wider scroll gap gives each message room to read as one unit
-- instead of a cramped run of blocks)
local GAP_LG = GAP * 2 -- spacer between major stacked blocks; together with the
-- lower block's own top = GAP it delivers the standard 3*GAP stack clearance
-- (header -> view, chips/notice/live-caption -> input row)

-- ui.scroll adds an internal viewport padding (Style::spaceXs=4 horizontal,
-- Style::spaceSm=8 vertical) ON TOP of its padding prop, so scroll padding is
-- reduced by 4 to make rendered content align exactly at EDGE, same as the
-- header row and every other non-scroll row
local SCROLL_H = EDGE - 4
local SCROLL_V = 0

-- corner radii: one per role (the plugin API has a single uniform radius per
-- node), snapped to the shell ladder 3/6/9/12 (Style::radiusSm/Md/Lg/Xl)
local R_CARD = 9 -- cards and section containers (Style::radiusLg)
local R_SEG = 6 -- header switcher (Style::radiusMd)
local R_HAIR = 1 -- 1px hairline dividers
local BORDER_W = 1 -- hairline border width on cards/banners

-- color roles
local C = {
  text = "on_surface",
  soft = "on_surface/0.8",
  dim = "on_surface/0.6",
  faint = "on_surface/0.4",
  accent = "primary",
  danger = "error",
  code = "on_surface_variant",
  chrome = "surface_container_low/0.5", -- group containers: switcher, section bodies
  card = "surface_container_high", -- content cards: code blocks, list entries
  hover = "surface_container_highest/0.6", -- hover highlight on clickable cards
  hover_border = "hover", -- card hover border: the shell's dedicated hover palette role
  hairline = "outline_variant", -- 1px switcher dividers and card borders
}

-- type scale snapped to the shell scale (fontSizeCaption/Body/Title = 13/14/16,
-- brand stays 16): chat content renders through ui.markdown at the host default
-- (14), so chrome labels now match the message text next to them
local T_CAP = 13
local T_BODY = 14
local T_TITLE = 16
local T_BRAND = 16
-- root text family: "inherit" keeps the shell default (zero behavior change).
-- ui.label/ui.markdown accept a fontFamily prop (the "monospace" precedent in
-- the code blocks), so to give the whole panel a family set this to an
-- installed family name, e.g. T_FONT = "Merriweather". Probed 2026-12-01:
-- family names are accepted by the text node, but the panel sets no single
-- root text style (per-label fontSize only), so the token stays inert until a
-- root style exists to attach it to.
local T_FONT = "inherit"

-- glyph sizes
local G_SM = 14
local G_MD = 16
local G_LG = 18 -- brand glyph
local G_XL = 40 -- empty-state glyph

-- avatar chips (message headers + live preview): circle = square with
-- radius = half the size
local AVATAR = 20
local R_AVATAR = AVATAR / 2
local G_AVATAR = 10 -- glyph inside a 20px chip: 5px fill rim, never cramped

-- animation phases (ms per step / cycle), all driven by noctalia.nowMs()
local SPIN_STEP_MS = 60    -- spinner: 15 deg per step, 16.7 fps (was 120/30 deg)
local BLINK_MS = 500       -- streaming cursor on/off phase
local STREAM_PREVIEW_MAX_CHARS = 4000 -- live preview input cap; per-tick cost must not grow with stream length
local PULSE_MS = 600       -- brand glyph accent/dim flip while busy
local COPY_FLASH_MS = 1400 -- inline "copied" check glyph lifetime
local VIEW_FLIP_MS = 160 -- segment flip transition
-- approval banner pulse (C2): border alpha = base + amp * (0.5 + 0.5*sin(2*pi*t/period))
local PULSE_PERIOD_MS = 1600 -- ~1.6s period
local PULSE_ALPHA_BASE = 0.8 -- subtle: amplitude is only ~0.15 of the base
local PULSE_ALPHA_AMP = 0.15

-- content width budget: the host insets plugin panels by Style::panelPadding
-- (14 logical px, PluginPanel decoration) per side, so the ui tree width is the
-- manifest width (440) minus 28. Plain text blocks use W_CONTENT, text inside
-- a card (CARD_PAD each side) uses W_CARD.
local W_INNER = 412
local W_VIEW = W_INNER -- the flip viewport is the ui tree width; the flip pair row is 2x this
local W_CONTENT = W_INNER - 2 * EDGE -- 388: the scroll renders content at SCROLL_H + 4 = EDGE per side
local W_CARD = W_CONTENT - 2 * CARD_PAD -- 372
local W_DESC = 360 -- settings-row description wrap width (under W_CONTENT)
local W_EMPTY = 300 -- empty-state subtitle wrap width (under W_CONTENT)
local W_STATUS = W_INNER - 2 * EDGE - G_SM - GAP -- 366: status row spans EDGE margins and holds the fixed G_SM glyph slot plus one GAP before the status label; the label's maxWidth cap keeps long status text from ever reshaping the row
-- switcher divider (a bare separator renders 0px tall under align="center",
-- so it needs an explicit height)
local DIV_W = 1
local DIV_H = 18

local ROW_PAD = 12 -- vertical padding of a settings row (rows size to their
-- content: a fixed height let wrapped descriptions spill over the dividers)
local STATUS_H = 38 -- fixed height of the bottom status strip

-- chip width estimate: fixed chrome (glyph + buttons + padding) plus per-char
-- text at T_CAP; used only to wrap chip rows under W_CONTENT so they never clip
local CHIP_CHAR_W = 7 -- approx px per label char at T_CAP
local CHIP_FIXED_LINK = 40 -- glyph + padding on a source link chip
local CHIP_FIXED_FILE = 70 -- glyph + name + size + remove button on an attach chip

local userName = noctalia.getenv("USER") or ""
if userName == "" then userName = "You" end

-- the unsent draft (text + attach chips) is restored from host-held state at
-- plugin (re)load (the entry top level runs once, not per open; onOpen re-seeds
-- the draft on every panel open); setDraft below is the only writer, so the
-- local and the persisted draft can never drift apart.
-- Legacy drafts were a plain string; a table carries { text, chips }
local draftState = noctalia.state.get(PREFIX .. "draft")
local inputText = ""
local chips = {} -- attach chips riding the next send: { path, name, size, kind }
if type(draftState) == "table" then
  if type(draftState.text) == "string" then inputText = draftState.text end
  if type(draftState.chips) == "table" then chips = draftState.chips end
elseif type(draftState) == "string" then
  inputText = draftState
end
local function setDraft(text, chipList)
  inputText = text
  chips = chipList
  noctalia.state.set(PREFIX .. "draft", { text = text, chips = chipList })
end
local function setInput(text)
  setDraft(text, chips)
end
local function setChips(list)
  setDraft(inputText, list)
end
-- attach state (A2): both attach paths report through a short inline notice
local attachNotice = nil -- { text = ..., untilMs = ... } short inline notice
local function showAttachNotice(text)
  attachNotice = { text = text, untilMs = (noctalia.nowMs() or 0) + COPY_FLASH_MS * 2 }
  render()
end
-- history search state (A4): query + debounced spawned search
local histQuery = ""
local histMatch = nil -- nil = no filter; else map conv-id -> match snippet
local histSearchPending = nil -- { q = ..., at = ms } debounce (~250ms)
-- panel-local UI strings live in translations/en.json (the shell only resolves
-- settings label_key/description_key itself, so the panel loads the file for
-- its own strings; the English literal at each call site is the fallback)
local TR = {}
do
  local pd = type(noctalia.pluginDir) == "function" and noctalia.pluginDir() or nil
  if type(pd) == "string" and pd ~= "" then
    local raw = noctalia.readFile(pd .. "/translations/en.json")
    if type(raw) == "string" then
      local ok, data = pcall(noctalia.json.decode, raw)
      if ok and type(data) == "table" then TR = data end
    end
  end
end
local function tr(key, fallback)
  local s = TR.panel
  if type(s) == "table" and type(s[key]) == "string" then return s[key] end
  return fallback
end
local expandedThought = {} -- per-message expand state for the reasoning block
local expandedMsg = {} -- per-message expand state for collapsed long user messages
local inputKey = 0
local lastOpenMs = 0 -- set in onOpen; onInputChange logs if an empty change event lands right after it
local modelIdx = 0
local atBottom = true
local scrollRev = 0
local showHistory = false
local showMemory = false
local showProviders = false
local histSel = nil -- 1-based index into flatHistoryConvs() (the expanded,
-- newest-first conversations in render order) while the history view is
-- shown; nil = nothing selected
local histSelFromKeys = false -- true when the last selection change came from
-- the keyboard; only then does the scroll reveal the selected chip (a hover
-- landing on a partially visible chip must not yank the scroll position)
local memSel = nil -- 1-based index into flatMemoryEntries() (the expanded
-- memory entries in render order) while the memory view is shown; nil = none
local memSelFromKeys = false -- same keyboard-vs-hover reveal rule as history
local memEditKey = nil -- key of the memory entry currently being edited inline
local memEditDraft = "" -- the edit input's live text
local memEditInputKey = 0 -- bumped on edit start so the input re-creates with focus
local closeButton = true -- shell close-button setting, read once in onOpen
local cornerRadiusScale = 1.0 -- shell corner-radius setting, read once in onOpen
local statusSince = nil -- os.time() when the current busy status began
local rateChars = nil -- EMA of stream chars per second
local rateCharsAt, rateCharsN = nil, nil -- last rate sample point

-- per-message render memo: link/segment extraction (splitSegments/stripLinks/
-- linkSpans/chipLabel) runs over full message text and used to re-run on EVERY
-- render, while state watchers call render() per change - a burst re-did all
-- of it over the whole conversation until the callback blew its CPU budget.
-- Keyed by a cheap message identity (role|at|#content|tool_call_id), wiped
-- when the conversation root changes (new chat / load / front-trim)
local msgMemo = {}
local msgMemoCount = 0
local msgMemoRoot = nil
local MSG_MEMO_MAX = 512 -- hard cap so a long-lived session cannot grow it unbounded
local MSG_MEMO_BUILD_PER_RENDER = 6 -- new memo entries per render; leftovers
-- render via the cheap path and are upgraded on later frame ticks
local memoPending = false -- true while some visible message is not yet memoized

-- segment flip transition state: set by the header view switcher when the view
-- changes, cleared when the flip completes; nil while idle (no frame ticks)
local viewFlip = nil -- { from = "chat"|"history"|"memory"|"providers", startedAt = ms }

-- flag-derived id of the view the header segments currently point at
local function currentViewId()
  if showHistory then return "history" end
  if showMemory then return "memory" end
  if showProviders then return "providers" end
  return "chat"
end

-- header segment order: chat = 0, history = 1, memory = 2, settings = 3;
-- the flip direction follows it (forward = toward a higher index)
local function viewIndex(id)
  if id == "history" then return 1 end
  if id == "memory" then return 2 end
  if id == "providers" then return 3 end
  return 0
end

-- Alt+N jumps straight to a view (no toggle semantics); flags match the
-- switcher click paths
local ALT_VIEW_FLAGS = {
  [1] = function() showHistory = false; showMemory = false; showProviders = false end,
  [2] = function() showHistory = true; showMemory = false; showProviders = false end,
  [3] = function() showMemory = true; showHistory = false; showProviders = false end,
  [4] = function() showProviders = true; showHistory = false; showMemory = false end,
}

-- header view switcher: the flag flip per view id. The closures are
-- toggle-style exactly as the old per-segment buttons were: clicking the
-- already-active segment flips nothing (flipView only starts a transition when
-- currentViewId() actually moved).
local VIEW_FLAG_SETTERS = {
  chat = function() showHistory = false; showMemory = false; showProviders = false end,
  history = function() showHistory = not showHistory; showMemory = false; showProviders = false end,
  memory = function() showMemory = not showMemory; showHistory = false; showProviders = false end,
  providers = function() showProviders = not showProviders; showHistory = false; showMemory = false end,
}

-- switcher click path: flip the flags, start the flip transition when the view
-- actually changed (a re-click mid-flip simply replaces the running flip),
-- then render as before
local function flipView(setFlags)
  local prev = currentViewId()
  setFlags()
  local nextId = currentViewId()
  if nextId ~= prev then
    viewFlip = { from = prev, startedAt = (noctalia.nowMs() or 0) }
  end
  -- entering history (from any other view) parks the selection on the newest
  -- conversation so Enter immediately loads it; re-entering history while
  -- already there (Alt+2 on history) is a no-op and keeps the selection
  if nextId == "history" and prev ~= "history" then
    histSel = 1
    histSelFromKeys = true -- park counts as a deliberate selection: reveal it
    -- refresh the published list so the live chat appears as a chip with a
    -- current count/title (it only re-publishes on this, not per message)
    noctalia.state.set(PREFIX .. "refresh_conversations", true)
  end
  -- same parking for the memory view: Enter edits the top entry immediately
  if nextId == "memory" and prev ~= "memory" then
    memSel = 1
    memSelFromKeys = true
  end
  render()
end

-- shared pure data (tool/provider defs with labels+glyphs+descriptions);
-- order/enabled/keys for providers and on/off for tools live in the
-- panel-view JSON files (providers.json / tools.json)
local defs = require("./defs.luau")
local PROVIDER_DEFS = defs.PROVIDER_DEFS
local TOOL_DEFS = defs.TOOL_DEFS
local truncUtf8 = defs.truncUtf8
-- message-text extraction lives in textrender.luau (pure, unit-tested); the
-- memo block calls textrender.buildMemo/cheapMemo, only the stream preview
-- still needs a local alias
local textrender = require("./textrender.luau")
local stripEmotionTags = textrender.stripEmotionTags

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

-- display form of the user-tool manifest dir (~ for the home prefix keeps it
-- short enough to read in a hint line); the SERVICE owns the actual scan
local function userToolsDir()
  local dir = noctalia.pluginDataDir()
  if type(dir) ~= "string" or dir == "" then return defs.USER_TOOLS_DIR_NAME end
  local p = dir .. "/" .. defs.USER_TOOLS_DIR_NAME
  local home = noctalia.getenv("HOME") or ""
  if home ~= "" and p:sub(1, #home) == home then p = "~" .. p:sub(#home + 1) end
  return p
end

local function getProviders()
  local p = noctalia.state.get(PREFIX .. "providers")
  if type(p) == "table" and type(p.order) == "table" then return p end
  -- fallback before the service publishes state: the def order (keyless first)
  local order = {}
  for _, d in ipairs(PROVIDER_DEFS) do table.insert(order, d.id) end
  return { order = order, enabled = {}, keys = {}, deepFetch = "off" }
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

-- deep fetch failover: off (default) or a keyed provider whose extract API is
-- used for bot-blocked/empty pages (sends the URL to that provider)
local function setDeepFetch(id)
  local p = getProviders()
  p.deepFetch = (id == "tavily" or id == "exa") and id or "off"
  sendProviders(p)
end

local editingKeyFor = nil
local keyDraft = ""
local keyDraftKey = 0 -- bumped on paste so the key input re-creates with the appended text
-- note: handlers are inline closures (the tree stores function values directly);
-- _G is readonly in the plugin sandbox, so no dynamic global names

-- ── Components ────────────────────────────────────────────────────────────────

-- content card: elevated fill + hairline border + one radius — used for code
-- blocks, conversation and memory entries (pass fill = C.chrome
-- for the half-transparent variant)
local function card(key, children, fill, extra)
  local props = {
    key = key, gap = INSET, padding = CARD_PAD,
    fill = fill or C.card, radius = R_CARD * cornerRadiusScale, border = C.hairline, borderWidth = BORDER_W,
  }
  if type(extra) == "table" then for k, v in pairs(extra) do props[k] = v end end
  return ui.column(props, children)
end

-- small caption line (section hints, intro text) — no own margin, the scroll's
-- padding + gap already place it at EDGE like everything else
local function hint(text)
  return ui.label({ text = text, fontSize = T_CAP, color = C.dim, maxWidth = W_CONTENT })
end

-- icon-only action button: always ghost + sm, everywhere in the panel
local function iconBtn(key, glyph, tooltip, onClick, variant)
  return ui.button({
    key = key, glyph = glyph, variant = variant or "ghost", controlSize = "sm",
    tooltip = tooltip, onClick = onClick,
  })
end

-- round avatar chip: neutral chrome fill for both roles; the glyph color
-- carries the role (accent = user, dim = assistant). ui.box is a leaf, so
-- the chip must be a row; an accent-filled chip needs an on-accent glyph
-- token, and with a light accent the theme's on_primary washes out, so
-- fill-based role coding is dropped.
local function avatarChip(kind)
  local isUser = kind == "user"
  return ui.row({
    key = "avatar-" .. kind, width = AVATAR, height = AVATAR,
    fill = C.chrome, radius = R_AVATAR, align = "center", justify = "center",
  }, {
    ui.glyph({ name = isUser and "user" or "robot", size = G_AVATAR, color = isUser and C.accent or C.dim }),
  })
end

-- one settings row like Noctalia's own settings pages: glyph + label + description
-- on the left, controls on the right, no card background. Natural height with
-- symmetric vertical padding, so wrapped descriptions never overflow the row.
local function settingRow(key, glyph, label, desc, enabled, onToggle, extras)
  local textChildren = {
    ui.label({ text = label, fontSize = T_BODY, color = enabled and C.text or C.faint }),
  }
  if desc ~= nil then
    table.insert(textChildren, ui.label({ text = desc, fontSize = T_CAP, color = C.dim, maxWidth = W_DESC }))
  end
  local rowChildren = {
    ui.glyph({ name = glyph, size = G_MD, color = enabled and C.accent or C.faint }),
    ui.column({ gap = INSET, flexGrow = 1 }, textChildren),
  }
  for _, e in ipairs(extras or {}) do table.insert(rowChildren, e) end
  table.insert(rowChildren, ui.toggle({ checked = enabled, onChange = function(v) onToggle(v == true or v == "true") end }))
  return ui.row({ key = key, gap = GAP, align = "center", padding = { left = 0, right = 0, top = ROW_PAD, bottom = ROW_PAD } }, rowChildren)
end

local collapsedSections = { providers = false, tools = false, voice = false, sidecar = false }

-- clickable disclosure header: chevron + title; clicking toggles the section body
local function sectionHeader(key, text)
  local collapsed = collapsedSections[key] == true
  return ui.row({
    key = "sec-" .. key, gap = GAP, align = "center",
    padding = { left = 0, right = 0, top = GAP, bottom = 0 },
    onClick = function() collapsedSections[key] = not collapsedSections[key] render() end,
    tooltip = collapsed and "Expand" or "Collapse",
  }, {
    ui.glyph({ name = collapsed and "chevron-right" or "chevron-down", size = G_MD, color = C.dim }),
    ui.label({ text = text, fontSize = T_TITLE, color = C.text }),
  })
end

-- one section body: a chrome container holding the rows (no dividers —
-- plain gap spacing reads cleaner here)
local function sectionBody(key, rows)
  return ui.column({
    key = key, gap = INSET, padding = CARD_PAD,
    fill = C.chrome, radius = R_CARD * cornerRadiusScale,
  }, rows)
end

-- one segment of the header switcher: a plain button, primary (filled pill,
-- on_primary glyph, native hover) when its view is active, ghost otherwise.
-- The plugin UI API has no per-corner radius, and ui.button takes no radius
-- prop at all: ui.button ignores radius (probed 2026-11-30 - unknown props
-- are logged and skipped, so the pill stays uniformly rounded). The
-- launcher's exact per-side shaping needs an upstream per-corner radius
-- (noctalia-dev/noctalia#4389) or a button radius prop; until then it lives
-- in the native-only Segmented widget.
-- thin vertical divider between switcher segments (explicit height: a bare
-- separator renders 0px tall under align="center")
local function segDivider()
  return ui.box({ width = DIV_W, height = DIV_H, fill = C.hairline, radius = R_HAIR })
end

local function segBtn(id, glyph, active, tooltip, onClick)
  return ui.button({
    key = "seg-" .. id, glyph = glyph, variant = active and "primary" or "ghost",
    tooltip = tooltip, onClick = onClick,
  })
end

-- shared scroll chrome: padding is reduced by the scroll's internal 4px
-- viewport padding so content renders exactly at EDGE
local function scrollProps()
  return { flexGrow = 1, gap = GAP, padding = { left = SCROLL_H, right = SCROLL_H, top = SCROLL_V, bottom = GAP } }
end

local function renderProviders()
  local p = getProviders()
  local tools = getTools()
  local defById = {}
  for _, d in ipairs(PROVIDER_DEFS) do defById[d.id] = d end
  local children = { sectionHeader("providers", "Search providers") }
  if not collapsedSections.providers then
    table.insert(children, hint("Tried in order. Cog = key, arrows = reorder."))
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
        table.insert(extras, iconBtn("key-" .. id, "tool", "Key" .. (keyIsOptional and " (optional)" or "") .. (hasKey and " (set)" or ""), function()
          if editingKeyFor == id then
            editingKeyFor = nil -- toggle: second click closes the key field
          else
            editingKeyFor = id
            keyDraft = hasKey and tostring(p.keys[id]) or ""
          end
          render()
        end))
      end
      table.insert(extras, ui.button({
        key = "up-" .. id, glyph = "chevron-up", variant = "ghost", controlSize = "sm", tooltip = "Move up", enabled = idx > 1,
        onClick = function() moveProvider(id, -1) end,
      }))
      table.insert(extras, ui.button({
        key = "down-" .. id, glyph = "chevron-down", variant = "ghost", controlSize = "sm", tooltip = "Move down", enabled = idx < #p.order,
        onClick = function() moveProvider(id, 1) end,
      }))
      local row = settingRow("prov-" .. id, def.glyph, def.label, def.desc, enabled, function(on) setProviderEnabled(id, on) end, extras)
      table.insert(provRows, row)
      if editingKeyFor == id then
        table.insert(provRows, ui.row({ key = "keyrow-" .. id, gap = GAP, align = "center", padding = { left = 0, right = 0, top = 0, bottom = INSET } }, {
          ui.input({
            key = "key-" .. id .. "-" .. keyDraftKey, value = keyDraft, placeholder = keyIsOptional and "API key (optional)" or "API key", flexGrow = 1, focus = true,
            onChange = function(v) if type(v) == "table" then keyDraft = tostring(v.value or "") else keyDraft = tostring(v or "") end end,
            onSubmit = function() setProviderKey(id, keyDraft) editingKeyFor = nil render() end,
          }),
          ui.button({
            text = "Save", glyph = "check", variant = "primary", controlSize = "sm",
            onClick = function() setProviderKey(id, keyDraft) editingKeyFor = nil render() end,
          }),
          iconBtn("cancel-" .. id, "x", "Cancel", function() editingKeyFor = nil render() end),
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
    table.insert(provRows, ui.row({ key = "deepfetch", gap = GAP, align = "center", padding = { left = 0, right = 0, top = ROW_PAD, bottom = ROW_PAD } }, {
      ui.glyph({ name = "world-download", size = G_MD, color = deep ~= "off" and C.accent or C.faint }),
      ui.column({ gap = INSET, flexGrow = 1 }, {
        ui.label({ text = "Deep fetch failover", fontSize = T_BODY, color = deep ~= "off" and C.text or C.faint }),
        ui.label({ text = desc, fontSize = T_CAP, color = C.dim, maxWidth = W_DESC }),
      }),
      ui.select({
        key = "deepfetch-select", options = deepOpts, selectedIndex = deepIdx, controlSize = "sm",
        onChange = function(idx)
          local id = deepIds[(tonumber(idx) or 0) + 1]
          if type(id) == "string" then setDeepFetch(id) end
        end,
      }),
    }))
  end
  if not collapsedSections.providers then
    table.insert(children, sectionBody("provsec", provRows))
  end
  table.insert(children, sectionHeader("tools", "Tools"))
  if not collapsedSections.tools then
    table.insert(children, hint("Tools the model may call on its own."))
    local toolRows = {}
    for _, def in ipairs(TOOL_DEFS) do
      local enabled = tools[def.id] ~= false
      table.insert(toolRows, settingRow("tool-" .. def.id, def.glyph, def.label, def.desc, enabled, function(on) setToolEnabled(def.id, on) end))
    end
    table.insert(children, sectionBody("toolsec", toolRows))

    -- user-defined manifest tools: the service scans <pluginDataDir>/tools and
    -- publishes this state key, so the panel only renders (one scan code path,
    -- shared with plugin start). Refresh writes a NONCE, not a bare true.
    local uts = noctalia.state.get(PREFIX .. "tools_user")
    if type(uts) ~= "table" then uts = {} end
    local utRows = type(uts.tools) == "table" and uts.tools or {}
    local utErrors = type(uts.errors) == "table" and uts.errors or {}
    local userRows = {
      ui.row({ key = "usertools-head", gap = GAP, align = "center", padding = { left = 0, right = 0, top = INSET, bottom = INSET } }, {
        ui.label({
          text = "User tools - drop a JSON manifest into " .. userToolsDir(),
          fontSize = T_CAP, color = C.dim, flexGrow = 1,
        }),
        iconBtn("user-tools-refresh", "refresh", "Rescan the manifest dir", function()
          noctalia.state.set(PREFIX .. "tools_rescan", os.time())
        end),
      }),
    }
    for _, def in ipairs(utRows) do
      local id = tostring(def.id or "")
      if id ~= "" then
        table.insert(userRows, settingRow(
          "usertool-" .. id, tostring(def.glyph or "terminal"), tostring(def.label or id), tostring(def.desc or ""),
          tools[id] ~= false, function(on) setToolEnabled(id, on) end))
      end
    end
    for _, e in ipairs(utErrors) do
      if type(e) == "table" then
        table.insert(userRows, ui.label({
          text = truncUtf8(tostring(e.file or "?") .. ": " .. tostring(e.message or "invalid manifest"), 140),
          fontSize = T_CAP, color = C.danger, maxWidth = W_CONTENT,
        }))
      end
    end
    table.insert(userRows, ui.label({
      text = tostring(#utRows) .. " user tool" .. (#utRows == 1 and "" or "s") .. " · " .. tostring(#utErrors) .. " invalid",
      fontSize = T_CAP, color = C.faint,
    }))
    table.insert(children, sectionBody("usertools", userRows))
  end

  -- load-bearing loopback sidecar (esper/sidecar/; policy amended 2026-12-03):
  -- the service owns the probe, the boot auto-install and the one-shot install
  -- spawn, so this row only reads the published verdict and writes a NONCE
  -- (os.time(), never a bare true - the state layer swallows identical sets,
  -- so pressing install twice must differ)
  local sc = noctalia.state.get(PREFIX .. "sidecar")
  if type(sc) ~= "table" then sc = {} end
  local scStatus = tostring(sc.status or "unknown")
  local scVersion = tostring(sc.version or "")
  local scText
  if scStatus == "live" then
    scText = (tr("sidecar_status_live", "Sidecar v{v} · loopback")):gsub("{v}", scVersion)
  elseif scStatus == "stale" then
    scText = (tr("sidecar_status_stale", "Sidecar v{v} · update needed")):gsub("{v}", scVersion)
  elseif scStatus == "down" then
    scText = tr("sidecar_status_down", "Sidecar not running · chat/search/fetch down")
  elseif scStatus == "not-installed" then
    scText = tr("sidecar_status_not_installed", "Sidecar not installed · auto-install at boot")
  elseif scStatus == "absent" then
    scText = tr("sidecar_status_absent", "Sidecar not shipped in this build")
  else
    scText = tr("sidecar_status_down", "Sidecar not running · chat/search/fetch down")
  end
  table.insert(children, sectionHeader("sidecar", "Sidecar"))
  if not collapsedSections.sidecar then
    table.insert(children, hint("Required: chat, search and fetch ride the daemon. Boot auto-installs / restarts it."))
    table.insert(children, sectionBody("sidecarsec", {
      ui.row({ key = "sidecar-row", gap = GAP, align = "center", padding = { left = 0, right = 0, top = ROW_PAD, bottom = ROW_PAD } }, {
        ui.label({
          text = scText, fontSize = T_BODY,
          color = scStatus == "live" and C.text or C.dim, flexGrow = 1,
        }),
        iconBtn("sidecar-install", "refresh", "Install or restart the sidecar", function()
          noctalia.state.set(PREFIX .. "sidecar_install", os.time())
        end),
      }),
    }))
  end

  -- voice (TTS) quick controls; persisted by the service to tts.json
  -- (collected separately so the Voxtral section renders at the top)
  local voiceChildren = { sectionHeader("voice", "Voxtral") }
  if not collapsedSections.voice then
    local tp = noctalia.state.get(PREFIX .. "tts_prefs")
    if type(tp) ~= "table" then tp = {} end
    local function setPrefs(patch)
      local merged = {
        auto = tp.auto == true,
        volumeDb = tonumber(tp.volumeDb) or 0,
        voice = type(tp.voice) == "string" and tp.voice or "",
        voiceName = type(tp.voiceName) == "string" and tp.voiceName or "",
        liveMic = tp.liveMic == true,
        liveAutoSend = true, -- always on; the panel no longer exposes the toggle
      }
      for k, v in pairs(patch) do merged[k] = v end
      noctalia.state.set(PREFIX .. "tts_prefs", merged)
    end
    local rowPad = { left = 0, right = 0, top = INSET, bottom = INSET }
    local voiceRows = {
      -- preset dropdown of saved voices (clones first, then presets)
      (function()
        local vlist = noctalia.state.get(PREFIX .. "voice_list")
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
        return ui.row({ gap = GAP, align = "center", padding = rowPad }, {
          ui.select({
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
            local st = noctalia.state.get(PREFIX .. "status") or "idle"
            if st == "speaking" then
              return ui.button({
                glyph = "player-stop", variant = "destructive", controlSize = "sm", tooltip = "Stop",
                onClick = function() noctalia.state.set(PREFIX .. "stop", true) end,
              })
            end
            return iconBtn("voice-preview", "volume-2", "Preview", function()
              noctalia.state.set(PREFIX .. "speak", "Hello! This is how I sound with the current voice and volume.")
            end)
          end)(),
          iconBtn("voice-list-refresh", "refresh", "Refresh", function()
            noctalia.state.set(PREFIX .. "refresh_voices", true)
          end),
          ui.button({
            key = "voice-delete", glyph = "trash", variant = "ghost", controlSize = "sm",
            visible = canDelete, tooltip = "Delete the selected cloned voice",
            onClick = function()
              noctalia.state.set(PREFIX .. "delete_voice", { id = selEntry.id, name = selEntry.name })
            end,
          }),
        })
      end)(),
      -- clone: any audio file (max 10 MiB) becomes a saved voice and the TTS
      -- voice; sits right under the preset dropdown it feeds
      ui.label({
        text = "Clone any audio file (max 10 MiB) into a saved voice - it becomes the TTS voice and appears in the list above.",
        fontSize = T_CAP, color = C.dim, maxWidth = W_CONTENT,
      }),
      ui.row({ gap = GAP, align = "center", padding = rowPad }, {
        ui.button({
          text = "Pick audio file & clone", glyph = "folder-open", variant = "primary", controlSize = "sm", flexGrow = 1,
          tooltip = "Summon a file picker; the chosen audio file is cloned into a saved voice",
          onClick = function()
            noctalia.state.set(PREFIX .. "pick_voice_file", true)
          end,
        }),
      }),
      ui.row({ gap = GAP, align = "center", padding = rowPad }, {
        ui.label({ text = "Volume", fontSize = T_BODY, color = C.text, flexGrow = 1 }),
        ui.label({ text = tostring(tonumber(tp.volumeDb) or 0) .. " dB", fontSize = T_CAP, color = C.dim }),
      }),
      ui.slider({
        min = 0, max = 12, step = 1, value = tonumber(tp.volumeDb) or 0, flexGrow = 1,
        onChange = function(v) setPrefs({ volumeDb = tonumber(v) or 0 }) end,
      }),
      -- live mic: the mic button then starts a realtime STT session (the
      -- service dispatches on the record key); the transcript is always
      -- auto-sent at the end of the turn
      settingRow("live-mic", "microphone", "Live mic", "Mic button starts a realtime voice session; the transcript is sent automatically at the end of the turn.", tp.liveMic == true, function(on) setPrefs({ liveMic = on }) end),
      settingRow("auto-speak", "volume-2", "Auto speak", "Read every reply aloud automatically.", tp.auto == true, function(on) setPrefs({ auto = on }) end),
    }
    table.insert(voiceChildren, sectionBody("voicesec", voiceRows))
  end
  -- Voxtral first, then the providers/tools sections
  local ordered = {}
  for _, c in ipairs(voiceChildren) do table.insert(ordered, c) end
  for _, c in ipairs(children) do table.insert(ordered, c) end
  return ui.scroll(scrollProps(), ordered)
end

local statusTexts = {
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
local statusColors = {}
for st, spec in pairs(defs.STATUS_LANGUAGE) do
  local role = spec.color or "on_surface"
  statusColors[st] = st == "idle" and C.faint
    or (role == "error" and C.danger or (role == "primary" and C.accent or C.text))
end

-- fixed glyph slot per state so the status text never shifts sideways; busy
-- states without their own glyph spin defs.STATUS_BUSY_GLYPH
local statusGlyphs = { idle = defs.STATUS_IDLE_GLYPH_PANEL }
for st, spec in pairs(defs.STATUS_LANGUAGE) do
  if spec.glyph then statusGlyphs[st] = spec.glyph end
end

-- ("untilMs", not "until": until is a reserved word and not a valid field name)
local copyFlash = nil -- { key = "copy3", untilMs = ms } inline "copied" confirmation
local function flashCopy(key)
  copyFlash = { key = key, untilMs = (noctalia.nowMs() or 0) + COPY_FLASH_MS }
end

-- quiet: success is confirmed inline via flashCopy instead of a toast;
-- failures still toast, and copies without a button keep the toast
local function copyText(text, what, quiet)
  if type(text) ~= "string" or text == "" then return end
  if noctalia.copyToClipboard(text, "text/plain;charset=utf-8") then
    if not quiet then noctalia.notify("Esper", (what or "Text") .. " copied to clipboard.") end
  else
    noctalia.notifyError("Esper", "Failed to copy.")
  end
end

local function copyMessage(idx)
  local messages = noctalia.state.get(PREFIX .. "messages") or {}
  local msg = messages[idx]
  local content = type(msg) == "table" and msg.content or nil
  copyText(content, "Message", true)
end

local function openUrl(url)
  if type(url) ~= "string" or not url:match("^https?://") then return end
  if noctalia.commandExists("xdg-open") then
    noctalia.runAsync({ "xdg-open", url }, nil, 10000)
  elseif noctalia.copyToClipboard(url, "text/plain") then
    noctalia.notify("Esper", "xdg-open not found, link copied to clipboard instead.")
  else
    noctalia.notifyError("Esper", "Could not open or copy the link.")
  end
end

-- local-file variant of the open path (attachment chips): same xdg-open spawn
local function openFile(path)
  if type(path) ~= "string" or path == "" then return end
  if noctalia.commandExists("xdg-open") then
    noctalia.runAsync({ "xdg-open", path }, nil, 10000)
  else
    noctalia.notifyError("Esper", "xdg-open not found, cannot open " .. path)
  end
end

local function basename(p)
  return tostring(p or ""):match("([^/]+)$") or tostring(p or "")
end

local function fmtSize(n)
  n = tonumber(n) or 0
  if n >= 1048576 then return string.format("%.1f MB", n / 1048576) end
  if n >= 1024 then return string.format("%.1f KB", n / 1024) end
  return tostring(n) .. " B"
end

-- token count formatting for the context counter: 950 -> "950", 1234 -> "1.2k"
local function fmtTok(n)
  n = tonumber(n) or 0
  if n >= 1000000 then return string.format("%.1fM", n / 1000000) end
  if n >= 1000 then return string.format("%.1fk", n / 1000) end
  return tostring(math.floor(n + 0.5))
end

-- fallback labels for the context tooltip's per-segment breakdown; the
-- service publishes segments as { id = ..., tok = ... }
local CTX_PART_LABELS = {
  system = "System",
  messages = "Messages",
  tool_results = "Tool results",
  tool_schemas = "Tool schemas",
}

-- A1: only presets verified vision-capable accept image attachments
local function visionOk(model)
  return defs.visionFor(model) == true
end

-- friendly relative time; the exact timestamp stays in the card tooltip
local function relTime(ts, now)
  local d = now - (tonumber(ts) or 0)
  if d < 60 then return "just now" end
  if d < 3600 then return math.floor(d / 60) .. "m ago" end
  if d < 86400 then return math.floor(d / 3600) .. "h ago" end
  if d < 172800 then return "Yesterday" end
  if d < 604800 then return math.floor(d / 86400) .. "d ago" end
  return os.date("%b %d", ts)
end

-- local calendar-day key (via os.date("*t"), not integer day division, so DST
-- never shifts a boundary)
local function dayKey(ts)
  local t = os.date("*t", ts)
  return string.format("%04d-%02d-%02d", t.year, t.month, t.day)
end

-- flat conversations list the history view and the keyboard selection share
local function histConvs()
  return noctalia.state.get(PREFIX .. "conversations") or {}
end

-- group the flat newest-first conversations into local calendar day groups,
-- newest day first (the first sighting of a day key fixes the group order).
-- Shared by the render and the flat-list builder so the two can never
-- disagree about which conversations are visible and in what order.
local function dayGroups(convs, now)
  local todayT = os.date("*t", now)
  local todayKey = dayKey(now)
  -- yesterday via normalized date math (day - 1), not now - 86400 (DST-safe)
  local yesterdayKey = dayKey(os.time({ year = todayT.year, month = todayT.month, day = todayT.day - 1, hour = 12 }))
  local groups = {}
  local byKey = {}
  for _, c in ipairs(convs) do
    local ts = tonumber(c.created_at) or 0
    local dk = dayKey(ts)
    local g = byKey[dk]
    if not g then
      g = {
        key = dk,
        title = dk == todayKey and "Today" or (dk == yesterdayKey and "Yesterday" or os.date("%b %d", ts)),
        convs = {},
      }
      byKey[dk] = g
      table.insert(groups, g)
    end
    table.insert(g.convs, c)
  end
  return groups
end

-- the conversations the history view shows: the published list, filtered by
-- the A4 search when a query is active (match map from the spawned search)
local function visibleHistConvs()
  local convs = histConvs()
  if histQuery ~= "" and type(histMatch) == "table" then
    local out = {}
    for _, c in ipairs(convs) do
      if histMatch[tostring(c.id)] ~= nil then table.insert(out, c) end
    end
    return out
  end
  return convs
end

-- THE flat index space of the history view: the conversations the view
-- actually renders, in render order (day groups newest-first, skipping
-- conversations inside collapsed groups). render, keyboard movement, scroll
-- reveal, hover, and Enter all resolve histSel through this list, so a
-- collapsed day group can never desync them from each other.
local function flatHistoryConvs()
  local flat = {}
  for _, g in ipairs(dayGroups(visibleHistConvs(), os.time())) do
    if collapsedSections["day-" .. g.key] ~= true then
      for _, c in ipairs(g.convs) do
        table.insert(flat, c)
      end
    end
  end
  return flat
end

-- move the history selection by step within the flat expanded list; wrap
-- only on a discrete press (a held repeat stops at the ends, file-search
-- semantics). Un-collapsing the target's day group is kept as a defensive
-- measure for a stale selection: the selection must never point at a chip
-- that is not rendered.
local function moveHistSel(step, wrap)
  if not showHistory then return false end
  local convs = flatHistoryConvs()
  if #convs == 0 then return false end
  -- clamp a stale selection (a collapsed group or a delete shrinks the list)
  if histSel ~= nil then histSel = math.max(1, math.min(histSel, #convs)) end
  local target
  if histSel == nil then
    target = step > 0 and 1 or #convs -- first press selects from the near end
  else
    target = histSel + step
    if target < 1 or target > #convs then
      if not wrap then return false end
      target = target < 1 and #convs or 1
    end
  end
  if target == histSel then return false end
  histSel = target
  histSelFromKeys = true
  local c = convs[target]
  collapsedSections["day-" .. dayKey(tonumber(c.created_at) or 0)] = nil
  return true
end

-- THE topic grouping of the memory view, shared by renderMemory and
-- flatMemoryEntries so the selection index space is exactly the render order
-- (groups sorted like renderMemory sorts them: Other bucket pinned last,
-- otherwise newest-touched group first; entries within a group by updated_at)
local function memoryGroups(mem)
  local groups, byTopic = {}, {}
  for _, e in ipairs(mem) do
    local topic = type(e.topic) == "string" and e.topic ~= "" and e.topic or defs.MEMORY_TOPIC_OTHER
    local g = byTopic[topic]
    if not g then
      g = { topic = topic, entries = {}, last = 0 }
      byTopic[topic] = g
      table.insert(groups, g)
    end
    table.insert(g.entries, e)
    local ts = tonumber(e.updated_at) or 0
    if ts > g.last then g.last = ts end
  end
  table.sort(groups, function(a, b)
    local aOther = a.topic == defs.MEMORY_TOPIC_OTHER
    local bOther = b.topic == defs.MEMORY_TOPIC_OTHER
    if aOther ~= bOther then return bOther end -- the fallback bucket pins last
    if a.last ~= b.last then return a.last > b.last end -- newest-touched group first
    return a.topic < b.topic -- deterministic tie-break
  end)
  for _, g in ipairs(groups) do
    table.sort(g.entries, function(a, b) return (tonumber(a.updated_at) or 0) > (tonumber(b.updated_at) or 0) end)
  end
  return groups
end

-- THE flat index space of the memory view: the entries the view actually
-- renders, in render order (skipping entries inside collapsed topic groups).
-- render, keyboard movement, scroll reveal, hover, and Enter all resolve
-- memSel through this list, so a collapsed section can never desync them.
local function flatMemoryEntries()
  local mem = noctalia.state.get(PREFIX .. "memory") or {}
  local flat = {}
  for _, g in ipairs(memoryGroups(mem)) do
    if collapsedSections["memsec-" .. g.topic] ~= true then
      for _, e in ipairs(g.entries) do
        table.insert(flat, e)
      end
    end
  end
  return flat
end

-- move the memory selection by step within the flat expanded list; same
-- wrap/stale-clamp semantics as moveHistSel
local function moveMemSel(step, wrap)
  if not showMemory then return false end
  local flat = flatMemoryEntries()
  if #flat == 0 then return false end
  if memSel ~= nil then memSel = math.max(1, math.min(memSel, #flat)) end
  local target
  if memSel == nil then
    target = step > 0 and 1 or #flat -- first press selects from the near end
  else
    target = memSel + step
    if target < 1 or target > #flat then
      if not wrap then return false end
      target = target < 1 and #flat or 1
    end
  end
  if target == memSel then return false end
  memSel = target
  memSelFromKeys = true
  -- un-collapsing the target's topic group is kept as a defensive measure for
  -- a stale selection: the selection must never point at a chip not rendered
  local e = flat[target]
  local topic = type(e.topic) == "string" and e.topic ~= "" and e.topic or defs.MEMORY_TOPIC_OTHER
  collapsedSections["memsec-" .. topic] = nil
  return true
end

-- start inline editing of a memory entry: the card click path and the Enter
-- key share it
local function startMemEdit(e)
  memEditKey = tostring(e.key)
  memEditDraft = tostring(e.content or "")
  memEditInputKey = memEditInputKey + 1 -- re-create the input node with focus = true
  render()
end

-- commit the inline edit through the service; memorySave upserts by key and
-- keeps the existing topic on update
local function submitMemEdit()
  if memEditKey == nil then return end
  local key, content = memEditKey, memEditDraft
  memEditKey = nil
  -- the entry may have been forgotten while its edit was open: never resurrect it
  local stillThere = false
  for _, e in ipairs(noctalia.state.get(PREFIX .. "memory") or {}) do
    if tostring(e.key) == key then stillThere = true break end
  end
  if stillThere and content:gsub("^%s+", ""):gsub("%s+$", "") ~= "" then
    noctalia.state.set(PREFIX .. "edit_memory", { key = key, content = content })
  end
  render()
end

-- load a conversation by id: the card click path and the Enter key share it
local function loadConversation(id)
  -- the live chip IS the current chat: flip back to it, no round-trip (the
  -- load_conv watch would archive the live chat first and wipe it)
  if id == defs.LIVE_CONV_ID then
    showHistory = false
    render()
    return
  end
  noctalia.state.set(PREFIX .. "load_conv", tostring(id))
  showHistory = false
  render()
end

-- ===== Attach chips (A2) =====
-- Two attach paths, no mini-card: the paperclip opens the system file picker
-- via the xdg-desktop-portal FileChooser (openSystemPicker below), and Ctrl+V
-- is a smart paste that triages the clipboard offers (smartPaste below).
-- Staged files live under <dataDir>/attachments/staging until send; the service
-- moves them into attachments/<conv-id>/ and (for images) base64-encodes them
-- in a spawned python3. The panel only ever ships file REFERENCES to the service.
-- normalizeToolPath is reused from tools.luau (same zone logic as read_file);
-- the service re-validates authoritatively on send anyway
local normalizeToolPath
do
  -- same require trick as textrender.luau: CLI wants extensionless, Noctalia literal
  local mod
  local ok1, m1 = pcall(require, "./tools")
  if ok1 and type(m1) == "function" then mod = m1 else
    local ok2, m2 = pcall(require, "./tools.luau")
    if ok2 and type(m2) == "function" then mod = m2 end
  end
  if type(mod) == "function" then
    local t = mod(noctalia, { M = {}, PREFIX = PREFIX, defs = defs })
    if type(t) == "table" and type(t.normalizeToolPath) == "function" then
      normalizeToolPath = t.normalizeToolPath
    end
  end
end

local function attachmentsStagingDir()
  local dir = noctalia.pluginDataDir()
  if type(dir) ~= "string" or dir == "" then return nil end
  return dir .. "/attachments/staging"
end

local function imageMimeFor(path)
  local ext = tostring(path):lower():match("%.([%w]+)$") or ""
  return defs.IMAGE_MIME[ext]
end

local function chipImageCount()
  local n = 0
  for _, c in ipairs(chips) do if type(c) == "table" and c.kind == "image" then n = n + 1 end end
  return n
end

local function addChip(chip)
  table.insert(chips, chip)
  setChips(chips)
  render()
end

local function removeChipAt(idx)
  table.remove(chips, idx)
  setChips(chips)
  render()
end

-- paste an image from the clipboard into the staging dir via wl-paste. The
-- spawned command is a constant sh -c script with mime and destination as
-- positional parameters (never interpolated into the shell string), so the
-- binary image never crosses the callback as a Luau string
local function pasteClipboardImage()
  if not noctalia.commandExists("wl-paste") then
    showAttachNotice(tr("attach_no_wlpaste", "wl-paste is not installed - cannot read a clipboard image."))
    return
  end
  local stage = attachmentsStagingDir()
  if not stage then return end
  noctalia.runAsync({ "mkdir", "-p", "--", stage }, function()
    local dest = stage .. "/clipboard-" .. tostring(math.floor(noctalia.nowMs() or os.time())) .. ".png"
    noctalia.runAsync({ "sh", "-c",
      'wl-paste --type "$1" > "$2" 2>/dev/null || exit 1; s=$(wc -c < "$2"); [ "$s" -gt 0 ] || exit 2; printf "%s" "$s"',
      "wl-paste", "image/png", dest }, function(res)
      local size = tonumber(res.stdout or "")
      if res.exitCode == 0 and size then
        if size > defs.IMAGE_MAX_BYTES then
          pcall(noctalia.removeFile, dest)
          showAttachNotice(tr("attach_too_big", "Image skipped: over the 4 MiB per-image cap.") .. " (" .. fmtSize(size) .. ")")
          return
        end
        if chipImageCount() >= defs.IMAGE_KIND_MAX then
          pcall(noctalia.removeFile, dest)
          showAttachNotice(tr("attach_too_many", "Image skipped: max 2 images per message."))
          return
        end
        addChip({ path = dest, name = "clipboard.png", size = size, kind = "image" })
        return
      end
      pcall(noctalia.removeFile, dest)
      -- no image offer: report the available types so the user knows why
      noctalia.runAsync({ "wl-paste", "--list-types" }, function(lres)
        local types = tostring(lres.stdout or ""):gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
        if #types > 120 then types = types:sub(1, 120) .. "..." end
        showAttachNotice(tr("attach_no_image", "No image in the clipboard.") .. (types ~= "" and (" " .. tr("attach_clipboard_types", "Offers: ") .. types) or ""))
      end, 5000)
    end, 10000)
  end, 5000)
end

-- attach a file by path: image extensions route to the A1 image chip path,
-- anything else is a text chip (zone rules + 20 KiB cap, stat'd in a spawn)
local function attachFilePath(path)
  if type(path) ~= "string" or path == "" then return end
  local mime = imageMimeFor(path)
  local norm, err
  if mime and attachmentsStagingDir() and path:sub(1, #attachmentsStagingDir()) == attachmentsStagingDir() then
    norm = path -- our own staged clipboard image
  elseif type(normalizeToolPath) == "function" then
    norm, err = normalizeToolPath(path)
  else
    norm, err = path, nil
  end
  if not norm then
    showAttachNotice(tr("attach_refused", "Refused (outside $HOME or /etc, or sensitive): ") .. tostring(err or path))
    return
  end
  noctalia.runAsync({ "stat", "-c", "%s", "--", norm }, function(res)
    local size = tonumber(res.stdout or "")
    if res.exitCode ~= 0 or not size then
      showAttachNotice(tr("attach_not_file", "Not a readable file: ") .. path)
      return
    end
    if mime then
      if size > defs.IMAGE_MAX_BYTES then
        showAttachNotice(tr("attach_too_big", "Image skipped: over the 4 MiB per-image cap.") .. " (" .. fmtSize(size) .. ")")
        return
      end
      if chipImageCount() >= defs.IMAGE_KIND_MAX then
        showAttachNotice(tr("attach_too_many", "Image skipped: max 2 images per message."))
        return
      end
      -- same gate as the clipboard paste path: an image chip on a non-vision
      -- model would be silently stripped at send time, so refuse at attach
      local modelNow = noctalia.state.get(PREFIX .. "model") or ""
      if not visionOk(modelNow) then
        showAttachNotice(tr("attach_no_vision", "The current model can't read images"))
        return
      end
      addChip({ path = norm, name = basename(norm), size = size, kind = "image" })
      return
    end
    if size > defs.ATTACH_FILE_MAX_BYTES then
      showAttachNotice(tr("attach_file_too_big", "File skipped: text attachments are capped at ") .. fmtSize(defs.ATTACH_FILE_MAX_BYTES) .. ".")
      return
    end
    addChip({ path = norm, name = basename(norm), size = size, kind = "file" })
  end, 5000)
end

-- ===== System file picker (xdg-desktop-portal FileChooser) =====
-- The shared portal picker script lives in defs.luau next to
-- PICKER_TIMEOUT_MS, together with its why-comments (the impl-interface
-- trick that keeps the dialog alive, the gdbus <...> variant reply note);
-- the paperclip spawns it here in multiple mode.
local function openSystemPicker()
  if not noctalia.commandExists("gdbus") or not noctalia.commandExists("python3") then
    showAttachNotice(tr("attach_no_portal", "No file-chooser portal available: install xdg-desktop-portal and a FileChooser backend (Luciole)."))
    return
  end
  -- second positional arg is the gdbus --timeout, derived from the kill-switch
  -- below so gdbus always gives up just before runAsync kills it (clean
  -- nonzero exit for the callback, not a timeout kill); the last arg selects
  -- multi-select for attachments
  noctalia.runAsync({ "python3", "-c", defs.PICKER_SCRIPT, "--", tr("attach", "Attach a file or clipboard image to the next message"), tostring(math.floor(defs.PICKER_TIMEOUT_MS / 1000) - 5), "multiple" }, function(res)
    if res.exitCode == 3 then
      showAttachNotice(tr("attach_no_portal", "No file-chooser portal available: install xdg-desktop-portal and a FileChooser backend (Luciole)."))
      return
    end
    -- other nonzero / timeout: a picker is dismissible by design, silent no-op
    if res.exitCode ~= 0 or res.timedOut then return end
    -- exit 0 with empty stdout = cancelled; otherwise one absolute path per
    -- line, each through the same zone/kind/cap pipeline as a typed path
    for line in tostring(res.stdout or ""):gmatch("[^\r\n]+") do
      line = line:gsub("^%s+", ""):gsub("%s+$", "")
      if line ~= "" then attachFilePath(line) end
    end
  end, defs.PICKER_TIMEOUT_MS)
end

-- ===== Ctrl+V smart paste =====
-- The chord is captured (manifest capture_keys), so it is delivered to onKey
-- INSTEAD of the native input paste and never falls through: every branch is
-- implemented here. Decode and caps happen in the spawned processes, so the
-- callbacks only ever see plain paths or capped text
local PASTE_URIS_SCRIPT = table.concat({
  "import sys, os, urllib.parse",
  "for line in sys.stdin.read().splitlines():",
  "    line = line.strip()",
  '    if not line.startswith("file://"):',
  "        continue",
  "    p = urllib.parse.unquote(line[7:])",
  '    if p.startswith("/") and os.path.isfile(p):',
  "        print(p)",
}, "\n")
-- constant sh -c scripts; the offer type / cap / python body are positional
-- parameters ($1..$3), never interpolated into the shell string
local PASTE_FILES_SH = 'wl-paste --type "$1" 2>/dev/null | python3 -c "$2"'
local PASTE_TEXT_SH = 'wl-paste --type "$1" 2>/dev/null | python3 -c "$3" "$2"'
local PASTE_TRUNC_SENT = "\n__esper_paste_truncated__\n"
local PASTE_CAP_SCRIPT = table.concat({
  "import sys",
  "cap = int(sys.argv[1])",
  "data = sys.stdin.buffer.read()",
  "if len(data) > cap:",
  "    sys.stdout.buffer.write(data[:cap])",
  '    sys.stdout.buffer.write(b"\\n__esper_paste_truncated__\\n")',
  "else:",
  "    sys.stdout.buffer.write(data)",
}, "\n")

-- long text paste: stage the clipboard text as a .txt chip under
-- attachments/staging (the service moves it into the conversation's dir at
-- send). The spawned writer caps the FILE at ATTACH_FILE_MAX_BYTES - the
-- send-time text-attachment cap, so the chip always survives prepareChips -
-- and appends an in-file sentinel when it truncates; the callback only ever
-- sees a tiny "size truncated" line, never the pasted text itself
local PASTE_FILE_WRITE_SH = 'wl-paste --type "$1" 2>/dev/null | python3 -c "$2" "$3" "$4"'
local PASTE_FILE_CAP_SCRIPT = table.concat({
  "import sys",
  "cap = int(sys.argv[1]); dest = sys.argv[2]",
  "data = sys.stdin.buffer.read()",
  "trunc = len(data) > cap",
  "if trunc: data = data[:cap]",
  "with open(dest, 'wb') as f:",
  "    f.write(data)",
  "    if trunc: f.write(b'\\n__esper_paste_truncated__\\n')",
  "print('%d %d' % (len(data), 1 if trunc else 0))",
}, "\n")
local function pasteTextAsFile(want)
  local stage = attachmentsStagingDir()
  if not stage then return end
  noctalia.runAsync({ "mkdir", "-p", "--", stage }, function()
    local name = "paste-" .. tostring(math.floor(noctalia.nowMs() or os.time())) .. ".txt"
    local dest = stage .. "/" .. name
    noctalia.runAsync({ "sh", "-c", PASTE_FILE_WRITE_SH, "wl-paste", want, PASTE_FILE_CAP_SCRIPT, tostring(defs.ATTACH_FILE_MAX_BYTES), dest }, function(res)
      if res.exitCode ~= 0 or res.timedOut then
        pcall(noctalia.removeFile, dest)
        return
      end
      -- python's print() adds a trailing newline; strip it before the anchored match
      local out = (res.stdout or ""):gsub("%s+$", "")
      local size, trunc = out:match("^(%d+)%s+(%d+)$")
      size = tonumber(size)
      if not size or size == 0 then
        pcall(noctalia.removeFile, dest)
        return
      end
      addChip({ path = dest, name = name, size = size, kind = "file" })
      local note = tr("paste_as_file", "Long paste added as an attachment chip") .. " (" .. fmtSize(size) .. ")"
      if trunc == "1" then
        note = note .. " - " .. (tr("paste_truncated", "Pasted text capped at NN KiB.")):gsub("NN", tostring(math.floor(defs.ATTACH_FILE_MAX_BYTES / 1024)))
      end
      showAttachNotice(note)
    end, 15000)
  end, 5000)
end

-- text branch: paste the best offered text type. Small pastes append to the
-- draft (capped in the process at PASTE_MAX_BYTES, sentinel line marks a
-- cap); pastes above PASTE_AS_FILE_BYTES become a staged .txt chip instead
local function pasteClipboardText(types)
  local function offers(want)
    for _, t in ipairs(types) do if t == want then return true end end
    return false
  end
  local want = nil
  if offers("text/plain") then
    want = "text/plain"
  else
    for _, t in ipairs(types) do
      if t:match("^text/") and t ~= "text/uri-list" then want = t break end
    end
  end
  if not want then want = "UTF8_STRING" end
  -- size probe first: only a byte count crosses the callback, so the
  -- composer-vs-chip decision never reads a big string into the VM
  noctalia.runAsync({ "sh", "-c", 'wl-paste --type "$1" 2>/dev/null | wc -c', "wl-paste", want }, function(sres)
    if sres.exitCode ~= 0 or sres.timedOut then return end
    local size = tonumber((sres.stdout or ""):match("^(%d+)")) or 0
    if size > defs.PASTE_AS_FILE_BYTES then
      pasteTextAsFile(want)
      return
    end
    noctalia.runAsync({ "sh", "-c", PASTE_TEXT_SH, "wl-paste", want, tostring(defs.PASTE_MAX_BYTES), PASTE_CAP_SCRIPT }, function(res)
      if res.exitCode ~= 0 or res.timedOut then return end
      local pasted = tostring(res.stdout or "")
      local truncated = false
      if pasted:sub(-#PASTE_TRUNC_SENT) == PASTE_TRUNC_SENT then
        truncated = true
        pasted = pasted:sub(1, #pasted - #PASTE_TRUNC_SENT)
      end
      if pasted == "" then return end
      setInput(inputText .. pasted) -- newlines kept: the composer is multiline
      inputKey = inputKey + 1 -- rebuild the input node with the appended text
      render()
      if truncated then
        showAttachNotice((tr("paste_truncated", "Pasted text capped at NN KiB.")):gsub("NN", tostring(math.floor(defs.PASTE_MAX_BYTES / 1024))))
      end
    end, 15000)
  end, 15000)
end

-- Ctrl+V while a single-line edit field is open (provider API key, memory
-- edit): the chord is captured, so the native input paste never fires and the
-- onKey branch routes here instead. Paste plain text only (no image/uri
-- triage - those make no sense in a key field), capped in the spawned
-- process exactly like the composer path, so the callback never sees a big
-- string. apply(pasted) updates the field's draft; the caller bumps the
-- input's key so the node re-creates with the appended text.
local function pasteTextIntoDraft(apply)
  if not noctalia.commandExists("wl-paste") then return end
  noctalia.runAsync({ "wl-paste", "--list-types" }, function(res)
    if res.exitCode ~= 0 or res.timedOut then return end -- empty clipboard: silent
    local types = {}
    for t in tostring(res.stdout or ""):gmatch("[^\r\n]+") do
      t = t:gsub("^%s+", ""):gsub("%s+$", "")
      if t ~= "" then types[#types + 1] = t end
    end
    local want = nil
    for _, t in ipairs(types) do if t == "text/plain" then want = t break end end
    if not want then
      for _, t in ipairs(types) do
        if t:match("^text/") and t ~= "text/uri-list" then want = t break end
      end
    end
    if not want then
      for _, t in ipairs(types) do if t == "UTF8_STRING" then want = t break end end
    end
    if not want then return end
    noctalia.runAsync({ "sh", "-c", PASTE_TEXT_SH, "wl-paste", want, tostring(defs.PASTE_MAX_BYTES), PASTE_CAP_SCRIPT }, function(pres)
      if pres.exitCode ~= 0 or pres.timedOut then return end
      local pasted = tostring(pres.stdout or "")
      if pasted:sub(-#PASTE_TRUNC_SENT) == PASTE_TRUNC_SENT then
        pasted = pasted:sub(1, #pasted - #PASTE_TRUNC_SENT)
      end
      if pasted == "" then return end
      apply(pasted)
    end, 15000)
  end, 15000)
end

-- triage what the clipboard offers, in priority order: image/png -> image
-- chip, file uri-lists -> file chips, everything else -> text into the draft
local function smartPaste()
  if not noctalia.commandExists("wl-paste") then
    showAttachNotice(tr("attach_no_wlpaste", "wl-paste is not installed - cannot read a clipboard image."))
    return
  end
  noctalia.runAsync({ "wl-paste", "--list-types" }, function(res)
    if res.exitCode ~= 0 or res.timedOut then return end -- empty clipboard: silent
    local types = {}
    for t in tostring(res.stdout or ""):gmatch("[^\r\n]+") do
      t = t:gsub("^%s+", ""):gsub("%s+$", "")
      if t ~= "" then types[#types + 1] = t end
    end
    if #types == 0 then return end
    local function offers(want)
      for _, t in ipairs(types) do if t == want then return true end end
      return false
    end
    if offers("image/png") then
      local modelNow = noctalia.state.get(PREFIX .. "model") or ""
      if visionOk(modelNow) then
        pasteClipboardImage()
      else
        showAttachNotice(tr("attach_no_vision", "The current model can't read images"))
      end
      return
    end
    local fileType = offers("text/uri-list") and "text/uri-list"
      or (offers("x-special/gnome-copied-files") and "x-special/gnome-copied-files" or nil)
    if fileType then
      noctalia.runAsync({ "sh", "-c", PASTE_FILES_SH, "wl-paste", fileType, PASTE_URIS_SCRIPT }, function(fres)
        local n = 0
        if fres.exitCode == 0 and not fres.timedOut then
          for line in tostring(fres.stdout or ""):gmatch("[^\r\n]+") do
            line = line:gsub("^%s+", ""):gsub("%s+$", "")
            if line ~= "" then n = n + 1 attachFilePath(line) end
          end
        end
        if n == 0 then pasteClipboardText(types) end -- nothing usable decoded: fall through to text
      end, 10000)
      return
    end
    pasteClipboardText(types)
  end, 5000)
end

-- ===== History search (A4) =====
-- spawned python3 reads the per-conversation archive files
-- (<dir>/conversations/*.json, index.json skipped, newest mtime first, capped
-- at 50; legacy monolithic <dir>/conversations.json as fallback for a
-- not-yet-migrated state) and prints ranked ids + snippets, so the callback
-- never scans a big JSON; ~250ms debounce via the frame tick
local HIST_SEARCH_SCRIPT = table.concat({
  "import glob,json,os,sys",
  "q=sys.argv[1].lower(); d=sys.argv[2]",
  "files=[p for p in glob.glob(os.path.join(d,'conversations','*.json')) if os.path.basename(p)!='index.json']",
  "files.sort(key=lambda p: os.path.getmtime(p), reverse=True)",
  "items=[]",
  "if files:",
  "  for p in files[:50]:",
  "    try: c=json.load(open(p))",
  "    except Exception: continue",
  "    if isinstance(c,dict): items.append(c)",
  "else:",
  "  try:",
  "    data=json.load(open(os.path.join(d,'conversations.json')))",
  "    items=data.get('items') or [] if isinstance(data,dict) else []",
  "  except Exception: items=[]",
  "for c in items[:50]:",
  "  if not isinstance(c,dict): continue",
  "  cid=c.get('id'); title=c.get('title') or ''",
  "  if not isinstance(cid,str): continue",
  "  if q in title.lower():",
  "    print(json.dumps({'id':cid,'rank':0,'snippet':title[:120]})); continue",
  "  for m in (c.get('messages') or [])[:200]:",
  "    content=m.get('content') if isinstance(m,dict) else None",
  "    if isinstance(content,str) and q in content.lower():",
  "      i=content.lower().find(q)",
  "      sn=content[max(0,i-40):i+80].replace('\\n',' ')",
  "      print(json.dumps({'id':cid,'rank':1,'snippet':sn[:120]})); break",
}, "\n")

local function runHistorySearch(q)
  local dir = noctalia.pluginDataDir()
  if type(dir) ~= "string" or dir == "" then return end
  noctalia.runAsync({ "python3", "-c", HIST_SEARCH_SCRIPT, q, dir }, function(res)
    local matches = {}
    if res.exitCode == 0 and not res.timedOut then
      for line in tostring(res.stdout or ""):gmatch("[^\n]+") do
        local ok, r = pcall(noctalia.json.decode, line)
        if ok and type(r) == "table" and type(r.id) == "string" then
          matches[r.id] = type(r.snippet) == "string" and r.snippet or ""
        end
      end
    end
    histMatch = matches
    render()
  end, 10000)
end

-- time-of-day greeting for the empty chat state; returns title, subtitle.
-- The item pick is seeded by day-of-year so it is stable across renders within
-- one calendar day and rotates daily; pure local computation via os.date, well
-- inside the async callback CPU budget.
local function emptyGreeting()
  local t = os.date("*t")
  local h = t.hour
  for _, b in ipairs(defs.GREETINGS) do
    local wraps = b.fromHour >= b.toHour -- night bucket wraps midnight
    local inBucket = wraps and (h >= b.fromHour or h < b.toHour) or (h >= b.fromHour and h < b.toHour)
    if inBucket and #b.items > 0 then
      local item = b.items[(t.yday + b.fromHour) % #b.items + 1]
      return item.title, item.subtitle
    end
  end
  return "Ask anything", "Search, files, memory, or just chat."
end

local function renderHistory()
  local convs = visibleHistConvs()
  -- the flat expanded list is the histSel index space; clamp a stale
  -- selection against it (deletes or a collapsed group shrink the list)
  local flat = flatHistoryConvs()
  if histSel ~= nil then histSel = math.max(1, math.min(histSel, #flat)) end
  local children = {}
  table.insert(children, hint("Saved conversations (" .. #convs .. ")" .. (#convs > 0 and " · Up/Down to select, Enter to open" or "")))
  if #convs == 0 then
    table.insert(children, ui.label({
      text = histQuery ~= "" and type(histMatch) == "table"
        and tr("history_no_match", "No conversations match.")
        or "No conversations yet.",
      fontSize = T_CAP, color = C.faint,
    }))
  end
  local now = os.time()
  -- one collapsible day-group header per group, reusing the settings
  -- disclosure pattern; the cards render only while the group is expanded
  local groups = dayGroups(convs, now)
  -- card key -> flat index, resolved through the same list the selection
  -- lives in, so the highlight can never disagree with moveHistSel/reveal
  local flatPos = {}
  for i, c in ipairs(flat) do flatPos["conv-" .. tostring(c.id)] = i end
  for _, g in ipairs(groups) do
    local hkey = "day-" .. g.key
    table.insert(children, sectionHeader(hkey, g.title .. " (" .. #g.convs .. ")"))
    if collapsedSections[hkey] ~= true then
      for _, c in ipairs(g.convs) do
        local ts = tonumber(c.created_at) or 0
        local date = ts > 0 and relTime(ts, now) or ""
        local meta = date .. " · " .. tostring(c.count or 0) .. " msgs"
        if type(c.model) == "string" and c.model ~= "" then meta = meta .. " · " .. c.model end
        local ckey = "conv-" .. tostring(c.id)
        -- the selection IS the highlight: hover sets the selection itself
        -- (onCardHover), so exactly one chip is highlighted at any time
        local sel = histSel == flatPos[ckey]
        local cardChildren = {
          ui.label({ text = tostring(c.title) .. (c.id == defs.LIVE_CONV_ID and " (current)" or ""), fontSize = T_BODY, color = C.text, maxWidth = W_CARD }),
          ui.row({ gap = GAP, align = "center" }, {
            ui.label({ text = meta, fontSize = T_CAP, color = C.dim, flexGrow = 1 }),
            iconBtn("exp-" .. tostring(c.id), "download", tr("export_md", "Export as Markdown"), function()
              noctalia.state.set(PREFIX .. "export_conv", tostring(c.id))
            end),
            iconBtn("del-" .. tostring(c.id), "trash", "Delete", function()
              noctalia.state.set(PREFIX .. "delete_conv", tostring(c.id))
            end),
          }),
        }
        -- A4: while a search is active, show the one-line match snippet
        local snippet = type(histMatch) == "table" and histMatch[tostring(c.id)] or nil
        if histQuery ~= "" and type(snippet) == "string" and snippet ~= "" then
          table.insert(cardChildren, ui.label({ text = snippet, fontSize = T_CAP, color = C.faint, maxWidth = W_CARD }))
        end
        table.insert(children, card(ckey, cardChildren, sel and C.hover or C.chrome, {
          border = sel and C.hover_border or C.hairline,
          onClick = function() loadConversation(c.id) end,
          onHover = "onCardHover", -- stable name: inline fns re-register per render and would drop hover
          tooltip = "Load this conversation" .. (ts > 0 and (" · " .. os.date("%Y-%m-%d %H:%M", ts)) or ""),
        }))
      end
    end
  end
  local sp = scrollProps()
  -- reveal the selected chip only when the selection moved by keyboard (or by
  -- parking on view entry); a hover-driven selection must not yank the scroll
  if histSelFromKeys and histSel ~= nil and flat[histSel] then
    sp.revealKey = "conv-" .. tostring(flat[histSel].id)
  end
  -- A4 filter input pinned above the day groups (empty query = full list).
  -- The header's segmented row contributes bottom = GAP and the spacer above
  -- the view adds another GAP, so this row's own top = GAP brings the
  -- header -> search clearance to 3*GAP, matching every other tab
  local filterRow = ui.row({ key = "hist-filter-row", gap = GAP, padding = { left = EDGE, right = EDGE, top = GAP, bottom = GAP }, align = "center" }, {
    ui.input({
      key = "hist-filter", value = histQuery, flexGrow = 1, fontSize = T_CAP,
      placeholder = tr("history_search_ph", "Search history..."),
      onChange = function(v)
        local q = type(v) == "table" and tostring(v.value or "") or tostring(v or "")
        histQuery = q
        if q == "" then
          histMatch = nil
          histSearchPending = nil
        else
          histSearchPending = { q = q, at = (noctalia.nowMs() or 0) + 250 } -- ~250ms debounce
        end
        render()
      end,
    }),
    histQuery ~= "" and iconBtn("hist-clear", "x", tr("history_clear", "Clear search"), function()
      histQuery = ""
      histMatch = nil
      histSearchPending = nil
      render()
    end) or nil,
  })
  return ui.column({ key = "hist-view", flexGrow = 1, gap = GAP_NONE, align = "stretch" }, {
    filterRow,
    ui.scroll(sp, children),
  })
end

local function renderMemory()
  local mem = noctalia.state.get(PREFIX .. "memory") or {}
  -- group by topic for display only (recall/eviction stay flat): entries with
  -- a nil/empty topic land in the MEMORY_TOPIC_OTHER bucket, pinned last
  local groups = memoryGroups(mem)
  -- the flat expanded list is the memSel index space; clamp a stale selection
  -- (forgets or a collapsed section shrink the list)
  local flat = flatMemoryEntries()
  if memSel ~= nil then memSel = math.max(1, math.min(memSel, #flat)) end
  local flatPos = {}
  for i, e in ipairs(flat) do flatPos["mem-" .. tostring(e.key)] = i end
  local children = {}
  table.insert(children, hint("Remembered facts (" .. #mem .. ")" .. (#mem > 0 and " · Up/Down to select, Enter to edit" or "")))
  if #mem == 0 then
    table.insert(children, ui.label({ text = "No memories yet.", fontSize = T_CAP, color = C.faint }))
  end
  for _, g in ipairs(groups) do
    if #g.entries > 0 then
      -- collapsible topic section, same disclosure pattern as the history day groups
      local skey = "memsec-" .. g.topic
      table.insert(children, sectionHeader(skey, g.topic .. " (" .. #g.entries .. ")"))
      if collapsedSections[skey] ~= true then
        for _, e in ipairs(g.entries) do
          local mkey = "mem-" .. tostring(e.key)
          -- the selection IS the highlight: hover sets the selection itself
          -- (onCardHover), so exactly one chip is highlighted at any time
          local sel = memSel == flatPos[mkey]
          local editing = memEditKey ~= nil and memEditKey == tostring(e.key)
          local cardChildren = {
            ui.row({ gap = GAP, align = "center" }, {
              ui.label({ text = tostring(e.key), fontSize = T_CAP, color = C.accent, fontWeight = "semibold", flexGrow = 1 }),
              iconBtn("forget-" .. tostring(e.key), "trash", "Forget", function()
                if memEditKey == tostring(e.key) then memEditKey = nil end
                noctalia.state.set(PREFIX .. "forget_memory", tostring(e.key))
              end),
            }),
          }
          if editing then
            -- inline edit: same pattern as the provider API-key field; the
            -- input's onSubmit and the captured Enter chord share submitMemEdit
            table.insert(cardChildren, ui.row({ gap = GAP, align = "center" }, {
              ui.input({
                key = "mem-edit-" .. memEditInputKey, value = memEditDraft, flexGrow = 1, fontSize = T_CAP, focus = true,
                placeholder = tr("memory_edit_ph", "Memory text..."),
                onChange = function(v)
                  if type(v) == "table" then memEditDraft = tostring(v.value or "") else memEditDraft = tostring(v or "") end
                end,
                onSubmit = function() submitMemEdit() end,
              }),
              iconBtn("mem-save-" .. tostring(e.key), "check", tr("memory_save_btn", "Save"), function() submitMemEdit() end, "primary"),
              iconBtn("mem-cancel-" .. tostring(e.key), "x", tr("memory_cancel_btn", "Cancel"), function() memEditKey = nil render() end),
            }))
          else
            table.insert(cardChildren, ui.label({ text = tostring(e.content), fontSize = T_CAP, color = C.soft, maxWidth = W_CARD }))
          end
          table.insert(children, card(mkey, cardChildren, sel and C.hover or C.chrome, {
            border = sel and C.hover_border or C.hairline,
            onClick = function() startMemEdit(e) end,
            onHover = "onCardHover", -- stable name: inline fns re-register per render and would drop hover
            tooltip = "Edit this memory",
          }))
        end
      end
    end
  end
  local sp = scrollProps()
  -- reveal the selected chip only when the selection moved by keyboard (or by
  -- parking on view entry); a hover-driven selection must not yank the scroll
  if memSelFromKeys and memSel ~= nil and flat[memSel] then
    sp.revealKey = "mem-" .. tostring(flat[memSel].key)
  end
  return ui.scroll(sp, children)
end

-- reasoning effort dropdown lives in the header row, to the right of the
-- model select (not in the chat input row). The service keeps the
-- reasoning_effort state pointed at the CURRENT model's own effort (persisted
-- per model, defaulting to the preset recommendation; the model watch re-renders
-- this dropdown on every model switch). Options follow the selected model: the
-- defs preset ladder for its id, minus the values the service has learned this
-- model rejects; "default" (omit the parameter) is always first.
local function effortSelect()
  local effort = noctalia.state.get(PREFIX .. "reasoning_effort") or "default"
  local model = noctalia.state.get(PREFIX .. "model") or ""
  local profile = defs.effortProfileFor(model)
  local learned = noctalia.state.get(PREFIX .. "effort_learned")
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
    local er = defs.EFFORT_RANK[effort] or 0
    local best, bestDist = "default", math.abs(er - defs.EFFORT_RANK.default)
    for _, o in ipairs(effortOptions) do
      local r = defs.EFFORT_RANK[o] or 0
      local d = math.abs(er - r)
      if d < bestDist or (d == bestDist and r > (defs.EFFORT_RANK[best] or 0)) then
        best, bestDist = o, d
      end
    end
    noctalia.state.set(PREFIX .. "reasoning_effort", best)
    effort = best
  end
  local effortIdx = 0
  for i, e in ipairs(effortOptions) do
    if e == effort then effortIdx = i - 1 break end
  end
  -- default control size: matches the model select it sits next to in the header
  return ui.select({
    key = "effort", options = effortOptions, selectedIndex = effortIdx,
    onChange = function(idx, text)
      local v = effortOptions[(tonumber(idx) or 0) + 1] or tostring(text or "") or "default"
      if not offered[v] then v = "default" end
      noctalia.state.set(PREFIX .. "reasoning_effort", v)
    end,
  })
end


function render()
  local messages = noctalia.state.get(PREFIX .. "messages") or {}
  -- memo invalidation: the first message's identity changes on new chat /
  -- conversation load / front-trim, so a switch wipes the cache
  local rootMsg = messages[1]
  local rootKey = "empty"
  if type(rootMsg) == "table" then
    local rootLen = -1
    if type(rootMsg.content) == "string" then rootLen = #rootMsg.content end
    rootKey = tostring(rootMsg.at) .. "|" .. tostring(rootLen)
  end
  if rootKey ~= msgMemoRoot then
    msgMemo, msgMemoCount, msgMemoRoot = {}, 0, rootKey
  end
  -- models state is a display list of { id = raw id, label = picker label }
  -- (one labeled entry per preset, unknown models by raw id); tolerate a plain
  -- id array. modelIdx: exact id match first; if the persisted model id is not
  -- an entry id (e.g. a version-pinned id whose preset row resolves to the
  -- family's -latest alias), highlight the first entry of the same preset
  -- family - only the selection, the stored model is never rewritten
  local models = noctalia.state.get(PREFIX .. "models") or {}
  local currentModel = noctalia.state.get(PREFIX .. "model") or ""
  local modelOptions = {}
  modelIdx = 0
  local function entryIdOf(entry)
    if type(entry) == "table" then return entry.id end
    return entry
  end
  for i, entry in ipairs(models) do
    local id, label
    if type(entry) == "table" then id, label = entry.id, entry.label else id, label = entry, entry end
    if type(id) == "string" and id ~= "" then
      table.insert(modelOptions, type(label) == "string" and label or id)
      if id == currentModel then modelIdx = i - 1 end
    end
  end
  if modelIdx == 0 and currentModel ~= "" then
    local curPreset = defs.presetFor(currentModel)
    if curPreset then
      for i, entry in ipairs(models) do
        local p = defs.presetFor(entryIdOf(entry))
        if p and p.id == curPreset.id then modelIdx = i - 1 break end
      end
    end
  end
  local status = noctalia.state.get(PREFIX .. "status") or "idle"
  local recording = noctalia.state.get(PREFIX .. "recording") == true
  local liveSess = noctalia.state.get(PREFIX .. "stt_live_session") == true
  local micActive = recording or liveSess -- either input mode makes the mic button "stop"
  local ttsPrefs = noctalia.state.get(PREFIX .. "tts_prefs")
  local liveMicPref = type(ttsPrefs) == "table" and ttsPrefs.liveMic == true
  local stream = noctalia.state.get(PREFIX .. "stream")
  local currentTool = noctalia.state.get(PREFIX .. "current_tool")

  -- live stream char-rate sample (EMA over >=100ms intervals, weight 0.3);
  -- token rate is rateChars/4. SSE streams only report token counts in the
  -- final chunk, so the live tok/s is an estimate (exact totals already show
  -- per message via usage)
  if status == "streaming" and type(stream) == "string" and #stream > 0 then
    local nowMs = noctalia.nowMs() or 0
    if rateCharsAt == nil or nowMs - rateCharsAt >= 100 then
      if rateCharsAt ~= nil then
        local sample = (#stream - rateCharsN) / ((nowMs - rateCharsAt) / 1000)
        rateChars = rateChars == nil and sample or rateChars * 0.7 + sample * 0.3
      end
      rateCharsAt, rateCharsN = nowMs, #stream
    end
  end

  local chatChildren = {}
  -- tool approval banner (run_command / write_file), appended at the BOTTOM of
  -- the message list below: the chat scroll sticks to the bottom, so a card at
  -- the top of the list would be scrolled out of view when a proposal arrives.
  local banner
  local proposal = noctalia.state.get(PREFIX .. "tool_proposal")
  if type(proposal) == "table" and type(proposal.id) == "string" then
    local kind = tostring(proposal.kind or "run")
    local isWrite = kind == "write"
    local isEdit = kind == "edit"
    local isFile = isWrite or isEdit
    local isUserTool = kind == "user_tool"
    local detail = isFile
      and (tostring(proposal.path) .. (isWrite and ("  (" .. tostring(proposal.size or "?") .. " bytes" .. (proposal.overwrite == true and ", overwrites existing" or "") .. ")") or ""))
      or tostring(proposal.cmd)
    local bannerChildren = {
      ui.row({ gap = GAP, align = "center" }, {
        ui.glyph({
          name = isEdit and "edit" or (isWrite and "file-plus" or (isUserTool and tostring(proposal.glyph or "terminal") or "terminal")),
          size = G_MD, color = C.accent,
        }),
        ui.label({
          text = isEdit and "File edit approval requested"
            or (isWrite and "File write approval requested"
            or (isUserTool and "Tool approval requested"
            or "Command approval requested")),
          fontSize = T_BODY, color = C.text, flexGrow = 1,
        }),
      }),
      ui.label({ text = detail, fontSize = T_CAP, fontFamily = "monospace", color = C.soft, maxWidth = W_CONTENT }),
    }
    if isFile and type(proposal.preview) == "string" and proposal.preview:match("%S") then
      table.insert(bannerChildren, ui.label({ text = truncUtf8(proposal.preview, 300), fontSize = T_CAP, fontFamily = "monospace", color = C.faint, maxWidth = W_CONTENT }))
    end
    table.insert(bannerChildren, ui.row({ gap = GAP }, {
      ui.button({
        text = isEdit and "Apply edit" or (isWrite and "Write file" or "Run"), glyph = "check", variant = "primary", controlSize = "sm",
        tooltip = "Ctrl+Enter",
        onClick = function() noctalia.state.set(PREFIX .. "tool_approve", { id = proposal.id, approve = true }) end,
      }),
      ui.button({
        text = "Reject", glyph = "x", variant = "ghost", controlSize = "sm",
        tooltip = "Ctrl+Q",
        onClick = function() noctalia.state.set(PREFIX .. "tool_approve", { id = proposal.id, approve = false }) end,
      }),
    }))
    -- the same two chords are captured by the manifest, so spell them out:
    -- Ctrl+Backspace is not captured, so it still reaches the composer
    table.insert(bannerChildren, ui.label({ text = "Ctrl+Enter approves · Ctrl+Q rejects", fontSize = T_CAP, color = C.faint }))
    -- C2: while this (the oldest pending) proposal waits, its border alpha
    -- pulses subtly: base + amp * (0.5 + 0.5*sin(2*pi*t/period)), driven by the
    -- existing frame tick - no new timers
    local bannerNowMs = noctalia.nowMs() or 0
    local pulseAlpha = PULSE_ALPHA_BASE + PULSE_ALPHA_AMP * (0.5 + 0.5 * math.sin(2 * math.pi * bannerNowMs / PULSE_PERIOD_MS))
    banner = ui.column({
      key = "toolprop", gap = INSET, padding = CARD_PAD,
      fill = C.card, radius = R_CARD * cornerRadiusScale,
      border = C.accent .. "/" .. string.format("%.2f", pulseAlpha), borderWidth = BORDER_W,
    }, bannerChildren)
  end
  -- tool result messages carry meta.backend (which search provider answered);
  -- map it by tool_call_id so the call chip can show it
  local backendByCallId = {}
  for _, msg in ipairs(messages) do
    if type(msg) == "table" and msg.role == "tool" and type(msg.backend) == "string" and msg.backend ~= "" then
      backendByCallId[tostring(msg.tool_call_id or "")] = msg.backend
    end
  end
  local builtThisRender = 0 -- memo build budget for this render
  memoPending = false
  for i, msg in ipairs(messages) do
    if type(msg) == "table" and (msg.role == "user" or msg.role == "assistant") then
      local isUser = msg.role == "user"
      local content = type(msg.content) == "string" and msg.content or ""
      if msg.notice == true then
        -- display-only notice (errors etc.): dim plain label, never a full card
        if content:match("%S") then
          table.insert(chatChildren, ui.column({ key = "m" .. i, gap = GAP }, {
            ui.label({ text = content, fontSize = T_CAP, color = C.faint, maxWidth = W_CONTENT }),
          }))
        end
      else
      -- content objects (markdown, code-block cards, link chips) vs tool
      -- events: the caption belongs to content only, tool-call-only rounds
      -- render as their tool-event group box alone
      local contentNodes = {}
      local toolNodes = {}
      local attCount = type(msg.attachments) == "table" and #msg.attachments or 0
      -- long user messages render collapsed (short preview + show-more
      -- toggle); display-only - the stored/sent text stays full, and copy
      -- still copies the full message
      local collapsible = isUser and #content > defs.MSG_COLLAPSE_CHARS
      local clpsKey = "clps" .. i
      local clpsExpanded = collapsible and expandedMsg[clpsKey] == true
      local display = (collapsible and not clpsExpanded)
        and (truncUtf8(content, defs.MSG_COLLAPSE_PREVIEW_CHARS) .. "…")
        or content
      if content:match("%S") then
        -- memoized per message: segments (with their link-stripped plain text)
        -- and link chips are computed once per message identity, not per render
        -- (the key covers the collapsed/expanded display variant too)
        local mkey = msg.role .. "|" .. tostring(msg.at) .. "|" .. #display .. "|" .. tostring(collapsible and not clpsExpanded) .. "|" .. tostring(msg.tool_call_id or "")
        local memo = msgMemo[mkey]
        if memo == nil and builtThisRender < MSG_MEMO_BUILD_PER_RENDER then
          if msgMemoCount >= MSG_MEMO_MAX then
            msgMemo, msgMemoCount = {}, 0
          end
          memo = textrender.buildMemo(display)
          msgMemo[mkey] = memo
          msgMemoCount = msgMemoCount + 1
          builtThisRender = builtThisRender + 1
        elseif memo == nil then
          -- build budget exhausted for this render: render via the cheap path
          -- but NEVER store it in the memo (a cached cheapMemo would stick on
          -- the cheap path forever); frame ticks keep running until the next
          -- render upgrades it through buildMemo
          memo = textrender.cheapMemo(display)
          memoPending = true
        end
        for si, seg in ipairs(memo.segs) do
          if seg.kind == "code" then
            local code = seg.text
            local ckey = "copyc" .. i .. "-" .. si
            table.insert(contentNodes, card("c" .. i .. "-" .. si, {
              ui.row({ gap = GAP, align = "center" }, {
                ui.glyph({ name = "code", size = G_SM, color = C.faint }),
                ui.label({
                  text = #seg.lang > 0 and seg.lang or "code",
                  fontSize = T_CAP, color = C.dim, flexGrow = 1,
                }),
                iconBtn(ckey, (copyFlash and copyFlash.key == ckey) and "check" or "copy", "Copy", function()
                  flashCopy(ckey)
                  copyText(code, "Code block", true)
                  render()
                end),
              }),
              ui.label({
                text = code, fontSize = T_CAP, fontFamily = "monospace",
                color = C.code, maxWidth = W_CARD,
              }),
            }))
          else
            if seg.plain:match("%S") then
              table.insert(contentNodes, ui.markdown({ key = "c" .. i .. "-" .. si, text = seg.plain, width = W_CONTENT }))
            end
          end
        end
        local links = memo.chips
        if #links > 0 then
          local chipRows = {}
          local cur, curW = {}, 0
          for li, u in ipairs(links) do
            local label = u.label
            -- budget stays under the usable message width so rows never clip
            local w = CHIP_FIXED_LINK + math.ceil(#label * CHIP_CHAR_W)
            if #cur > 0 and curW + w > W_CONTENT then
              table.insert(chipRows, ui.row({ gap = INSET, align = "start" }, cur))
              cur, curW = {}, 0
            end
            table.insert(cur, ui.button({
              key = "src" .. i .. "-" .. li,
              text = label,
              glyph = u.glyph or "link",
              variant = "outline",
              controlSize = "sm",
              tooltip = u.url,
              onClick = function() openUrl(u.url) end,
            }))
            curW = curW + w
          end
          if #cur > 0 then table.insert(chipRows, ui.row({ gap = INSET, align = "start" }, cur)) end
          table.insert(contentNodes, ui.column({ gap = INSET, align = "start" }, chipRows))
        end
      end
      if type(msg.tool_calls) == "table" then
        for ti, tc in ipairs(msg.tool_calls) do
          local fn = type(tc) == "table" and tc["function"] or {}
          local tname = tostring(fn.name or "tool")
          local icon = "tool" -- fallback; per-tool glyphs come from TOOL_DEFS below
          for _, d in ipairs(TOOL_DEFS) do
            if d.id == tname then icon = d.glyph break end
          end
          local args = tostring(fn.arguments or "")
          if #args > 100 then args = truncUtf8(args, 100) .. "..." end
          local backend = backendByCallId[tostring(tc.id or "")]
          -- a tool call is an event, not content: a plain two-liner (header
          -- row + args preview) inside its group box — the boxed elements in
          -- the chat are code blocks, reasoning panels, the approval banner
          -- and the tool-event group (fill C.chrome, semi-transparent)
          local evChildren = {
            ui.row({ key = "tc" .. i .. "-" .. ti, gap = INSET, align = "center", tooltip = args }, {
              ui.glyph({ name = icon, size = G_SM, color = C.accent }),
              ui.label({ text = tname, fontSize = T_CAP, color = C.accent, fontWeight = "semibold" }),
              backend and ui.label({ text = "· " .. backend, fontSize = T_CAP, color = C.dim, flexGrow = 1 }) or nil,
            }),
          }
          if args:match("%S") then
            table.insert(evChildren, ui.label({
              text = args, fontSize = T_CAP, color = C.dim, maxWidth = W_CONTENT,
            }))
          end
          table.insert(toolNodes, ui.column({ key = "tc" .. i .. "-" .. ti .. "c", gap = INSET }, evChildren))
        end
      end
      -- chip-only sends (a long paste staged as a file with empty text) render
      -- their attachment chips without content/tool nodes
      if #contentNodes > 0 or #toolNodes > 0 or attCount > 0 then
        local msgChildren = {}
        -- caption only on content- or attachment-bearing messages: tool-call-
        -- only assistant rounds render as their event rows alone, no caption
        if #contentNodes > 0 or attCount > 0 then
          local headerBtns = {}
          -- per-message actions (regenerate reply / delete message+replies) go
          -- through the service, which refuses them while a turn is live; the
          -- buttons only show when idle so the tap is never silently dropped
          local actionsAllowed = status == "idle" or status == "error"
          if not isUser and actionsAllowed then
            table.insert(headerBtns, iconBtn("regen" .. i, "refresh", tr("msg_regenerate", "Regenerate response"), function()
              noctalia.state.set(PREFIX .. "regen_msg", i)
            end))
          end
          if isUser and actionsAllowed then
            table.insert(headerBtns, iconBtn("del" .. i, "trash", tr("msg_delete", "Delete message and its replies"), function()
              noctalia.state.set(PREFIX .. "del_msg", i)
            end))
          end
          -- speak before copy on assistant replies (user rows only have copy)
          if not isUser and content:match("%S") then
            table.insert(headerBtns, iconBtn("speak" .. i, "volume-2", "Speak", function()
              noctalia.state.set(PREFIX .. "speak", content)
            end))
          end
          if content:match("%S") then
            local ckey = "copy" .. i
            table.insert(headerBtns, iconBtn(ckey, (copyFlash and copyFlash.key == ckey) and "check" or "copy", "Copy", function()
              flashCopy(ckey)
              copyMessage(i)
              render()
            end))
          end
          -- name keeps the role emphasis; time/tokens are a separate dim label,
          -- so metadata never inherits the user's accent+semibold
          -- role at a glance: the user's name is accent + semibold with a user
          -- glyph leading the row; the assistant stays dim with the robot glyph
          local roleColor = isUser and C.accent or C.dim
          local metaParts = {}
          if type(msg.at) == "number" then table.insert(metaParts, os.date("%H:%M", msg.at)) end
          if type(msg.usage) == "table" and type(msg.usage.total) == "number" and msg.usage.total > 0 then
            local t = msg.usage.total
            table.insert(metaParts, (t >= 1000 and string.format("%.1fk", t / 1000) or tostring(t)) .. " tok")
          end
          local headerRow = {
            avatarChip(isUser and "user" or "assistant"),
            ui.label({
              text = isUser and userName or "Esper", fontSize = T_CAP, color = roleColor,
              fontWeight = isUser and "semibold" or nil,
            }),
          }
          if #metaParts > 0 then
            table.insert(headerRow, ui.label({
              -- two labels at the same fontSize replace the old single label; if the
              -- two visibly baseline-misalign, fall back to one label in roleColor
              text = " · " .. table.concat(metaParts, " · "),
              fontSize = T_CAP, color = C.dim,
            }))
          end
          -- icon couples tightly to its label (INSET row gap); the spacer pins
          -- the trailing buttons to the right edge, same x on every message
          table.insert(headerRow, ui.spacer({ flexGrow = 1 }))
          for _, b in ipairs(headerBtns) do table.insert(headerRow, b) end
          table.insert(msgChildren, ui.row({ gap = INSET, align = "center" }, headerRow))
        end
        local reasoning = type(msg.reasoning) == "string" and msg.reasoning or ""
        if not isUser and (type(msg.thinkSecs) == "number" or reasoning:match("%S")) then
          -- thinkSecs only exists on final replies; tool-call rounds carry
          -- reasoning without it, so key the row off reasoning too
          local thoughtLabel = type(msg.thinkSecs) == "number"
            and ("Thought for " .. tostring(math.floor(msg.thinkSecs + 0.5)) .. " s")
            or "Reasoning"
          if reasoning:match("%S") then
            -- clickable chevron row: expands the model's chain-of-thought below
            local tkey = "th" .. i
            local expanded = expandedThought[tkey] == true
            table.insert(msgChildren, ui.row({
              key = tkey, gap = GAP, align = "center",
              onClick = function() expandedThought[tkey] = not expandedThought[tkey] render() end,
              tooltip = expanded and "Hide" or "Show",
            }, {
              ui.glyph({ name = expanded and "chevron-down" or "chevron-right", size = G_SM, color = C.dim }),
              ui.label({ text = thoughtLabel, fontSize = T_CAP, color = C.dim }),
            }))
            if expanded then
              table.insert(msgChildren, ui.column({
                key = tkey .. "-body", gap = INSET, padding = CARD_PAD,
                fill = C.chrome, radius = R_CARD * cornerRadiusScale,
              }, {
                ui.label({ text = "Reasoning", fontSize = T_CAP, color = C.faint }),
                ui.markdown({ text = reasoning, width = W_CARD }),
              }))
            end
          else
            table.insert(msgChildren, ui.label({
              text = thoughtLabel,
              fontSize = T_CAP, color = C.faint,
            }))
          end
        end
        -- A1: attachments render as chips (glyph + filename + size); clicking a
        -- chip opens the file via the xdg-open path. (The ui tree has no image
        -- node at plugin_api 57, so chips stand in for thumbnails.)
        if attCount > 0 then
          local attNodes = {}
          for ai, a in ipairs(msg.attachments) do
            if type(a) == "table" and type(a.path) == "string" then
              local isImg = a.kind == "image"
              table.insert(attNodes, card("att" .. i .. "-" .. ai, {
                ui.row({ gap = INSET, align = "center" }, {
                  ui.glyph({ name = isImg and "photo" or "file", size = G_SM, color = C.dim }),
                  ui.label({ text = truncUtf8(tostring(a.name or basename(a.path)), 32), fontSize = T_CAP, color = C.soft }),
                  ui.label({ text = fmtSize(a.size), fontSize = T_CAP, color = C.faint }),
                }),
              }, C.chrome, {
                onClick = function() openFile(a.path) end,
                tooltip = tostring(a.path),
              }))
            end
          end
          if #attNodes > 0 then
            table.insert(msgChildren, ui.row({ key = "atts" .. i, gap = INSET, align = "start" }, attNodes))
          end
        end
        -- content nodes render bare for both roles; attribution comes from
        -- the caption row (avatar chip + accent semibold name for the user),
        -- not from a leading bar or a surface fill
        if #contentNodes > 0 then
          for _, n in ipairs(contentNodes) do table.insert(msgChildren, n) end
        end
        -- collapsed long user message: chevron row under the preview, same
        -- interaction as the reasoning expand row
        if collapsible then
          table.insert(msgChildren, ui.row({
            key = clpsKey, gap = GAP, align = "center",
            onClick = function() expandedMsg[clpsKey] = not clpsExpanded render() end,
            tooltip = clpsExpanded and tr("msg_show_less", "Show less") or tr("msg_show_more", "Show more"),
          }, {
            ui.glyph({ name = clpsExpanded and "chevron-down" or "chevron-right", size = G_SM, color = C.dim }),
            ui.label({
              text = clpsExpanded and tr("msg_show_less", "Show less")
                or (tr("msg_show_more", "Show more") .. " · " .. fmtSize(#content)),
              fontSize = T_CAP, color = C.dim,
            }),
          }))
        end
        if #toolNodes > 0 then
          -- the message's tool events group into one semi-transparent box,
          -- indented EDGE from the message's left edge (padding on the wrapper,
          -- not the box) so tool activity reads as subordinate to the turn
          table.insert(msgChildren, ui.column({
            key = "tools" .. i, padding = { left = EDGE, right = 0, top = 0, bottom = 0 },
          }, {
            ui.column({
              key = "toolsbox" .. i, gap = INSET, padding = CARD_PAD,
              fill = C.chrome, radius = R_CARD * cornerRadiusScale,
            }, toolNodes),
          }))
        end
        table.insert(chatChildren, ui.column({
          -- intra-message gap GAP (tighter than the scroll's GAP_MSG between
          -- blocks): each message reads as one unit; attribution comes from the
          -- caption recipe, not from a surface fill (chrome is the grouping
          -- token)
          key = "m" .. i, gap = GAP,
        }, msgChildren))
      end
      end
    end
  end

  -- live preview while the model thinks/streams: reasoning card (if any) +
  -- stream text with a blinking cursor
  local reasoning = noctalia.state.get(PREFIX .. "reasoning")
  local hasStream = type(stream) == "string" and stream:match("%S")
  local hasReasoning = type(reasoning) == "string" and reasoning:match("%S")
  if status == "thinking" or (status == "streaming" and (hasStream or hasReasoning)) then
    local preview = {
      ui.row({ gap = INSET, align = "center" }, {
        avatarChip("assistant"),
        ui.label({ text = "Esper", fontSize = T_CAP, color = C.dim }),
        ui.label({ text = " · " .. os.date("%H:%M"), fontSize = T_CAP, color = C.dim }),
      }),
    }
    if hasReasoning then
      table.insert(preview, ui.column({
        key = "reasoning", gap = INSET, padding = CARD_PAD,
        fill = C.chrome, radius = R_CARD * cornerRadiusScale,
      }, {
        ui.label({ text = "Reasoning", fontSize = T_CAP, color = C.faint }),
        ui.markdown({ text = reasoning, width = W_CARD }),
      }))
    elseif not hasStream then
      -- nothing streamed yet: before the first token, and for the whole silent
      -- non-streamed retry (service.luau chatPass). The caption alone would read
      -- as an empty reply from Esper, so say what is happening
      table.insert(preview, ui.label({
        text = tr("status_thinking", "Thinking") .. "…",
        fontSize = T_CAP, color = C.faint,
      }))
    end
    if hasStream then
      -- blinking cursor appended to the stream text itself so it lands at the
      -- true end of the text (U+258D; fall back to " |" if the host font
      -- lacks the glyph); it inherits the markdown text color
      local blinkOn = math.floor((noctalia.nowMs() or 0) / BLINK_MS) % 2 == 0
      -- cap the preview input before stripping so per-tick cost stays flat;
      -- the completed message renders through the normal memoized path later
      local previewText = stream
      if #previewText > STREAM_PREVIEW_MAX_CHARS then
        previewText = truncUtf8(previewText, STREAM_PREVIEW_MAX_CHARS) .. "…"
      end
      table.insert(preview, ui.markdown({ text = stripEmotionTags(previewText) .. (blinkOn and " ▍" or ""), width = W_CONTENT }))
    end
    table.insert(chatChildren, ui.column({ key = "stream", gap = INSET, align = "start" }, preview))
  end

  -- pending tool proposal (run_command / write_file) as the LAST card of the
  -- conversation: the scroll sticks to the bottom, so this is always in view
  if banner then table.insert(chatChildren, banner) end

  local statusLabel = statusTexts[status] or "Ready"
  -- C1: the service publishes throttled per-turn stream stats while busy;
  -- pre-first-token reads "Thinking, 12s", after tokens "Typing, ~31 tok/s"
  -- (tok/s is the service's chars/4 estimate until real usage lands)
  local stats = noctalia.state.get(PREFIX .. "stream_stats")
  local busy0 = status ~= "idle" and status ~= "error"
  if type(stats) == "table" and busy0 then
    if stats.phase == "typing" and type(stats.tokPerSec) == "number" then
      statusLabel = tr("status_typing", "Typing") .. ", ~" .. tostring(stats.tokPerSec) .. " tok/s"
    else
      statusLabel = tr("status_thinking", "Thinking") .. ", " .. tostring(math.floor(tonumber(stats.elapsed) or 0)) .. "s"
    end
  else
    if statusSince ~= nil then
      statusLabel = statusLabel .. " · " .. (os.time() - statusSince) .. "s"
    end
    if status == "streaming" and rateChars ~= nil then
      statusLabel = statusLabel .. " · ~" .. math.floor(rateChars / 4) .. " tok/s" -- tilde marks the estimate
    end
  end
  if type(currentTool) == "string" and currentTool ~= "" then
    statusLabel = statusLabel .. " - " .. currentTool
  end
  -- keep the status line on one line so the layout never jumps when it gets
  -- long; counters may push a long tool label over the cap, the cap keeps the
  -- strip one line
  if #statusLabel > 58 then statusLabel = truncUtf8(statusLabel, 55) .. "..." end
  -- context counter (bottom-right of the status strip): the service publishes
  -- per-segment char/4 estimates plus the real total of the last API round;
  -- the unsent draft is added here (text only - attached files/images are not
  -- token-estimated) and the sum is divided by the model's context window
  local ctxState = noctalia.state.get(PREFIX .. "ctx")
  local ctxText, ctxTip, ctxColor = nil, nil, C.dim
  if type(ctxState) == "table" then
    local window = defs.contextWindowFor(noctalia.state.get(PREFIX .. "model") or "")
    local used = tonumber(ctxState.used) or tonumber(ctxState.est) or 0
    local draftTok = math.ceil(#inputText / 4)
    local total = used + draftTok
    local pct = window > 0 and total / window or 0
    ctxText = tostring(math.floor(pct * 100 + 0.5)) .. "%"
    ctxColor = pct >= 0.95 and C.danger or (pct >= 0.8 and C.accent or C.dim)
    local segs = {}
    if type(ctxState.parts) == "table" then
      for _, p in ipairs(ctxState.parts) do
        local tok = tonumber(p.tok) or 0
        if tok > 0 then
          local id = tostring(p.id)
          table.insert(segs, tr("ctx_" .. id, CTX_PART_LABELS[id] or id) .. " " .. fmtTok(tok))
        end
      end
    end
    if draftTok > 0 then table.insert(segs, tr("ctx_draft", "Draft") .. " " .. fmtTok(draftTok)) end
    ctxTip = tr("ctx_tooltip", "Context") .. " " .. fmtTok(total) .. " / " .. fmtTok(window) .. " (" .. ctxText .. ")"
      .. (#segs > 0 and (": " .. table.concat(segs, " · ")) or "")
  end
  local busy = status ~= "idle" and status ~= "error"
  -- busy states without their own glyph spin the shared busy glyph; "refresh"
  -- is asymmetric, so rotation is actually visible (the 8-fold-symmetric
  -- "loader" glyph maps onto itself at 45° steps and just looks like flicker)
  local statusGlyph = statusGlyphs[status] or defs.STATUS_BUSY_GLYPH
  -- recording/listening keep a static mic glyph, speaking a static volume
  -- glyph (a rotating volume icon would read as wrong)
  local spinning = busy and status ~= "recording" and status ~= "listening" and status ~= "speaking"
  -- every animated visual is a pure function of noctalia.nowMs() computed here
  -- in render(); the frame tick only decides WHEN to re-render, never what the
  -- frame looks like
  local spinDeg = spinning and (math.floor((noctalia.nowMs() or 0) / SPIN_STEP_MS) % 24) * 15 or 0
  -- brand glyph pulses accent/dim while busy (the sparkles glyph is 4-fold
  -- symmetric, so rotation would flicker exactly like the old "loader")
  local busyPulse = busy and (math.floor((noctalia.nowMs() or 0) / PULSE_MS) % 2 == 0)

  -- the input row only exists on the chat tab; history/memory/providers are read-only views
  local showingChat = not showHistory and not showMemory and not showProviders
  -- the chat middle branch (empty-state placeholder AND the chat scroll) lives
  -- in its own builder so buildViewById can rebuild ANY view fresh on demand;
  -- trees are never cached across renders
  local function chatMiddle()
    if #chatChildren == 0 then
      -- empty new chat: time-of-day greeting instead of a blank scroll area
      local greetTitle, greetSubtitle = emptyGreeting()
      return ui.column({ flexGrow = 1, gap = GAP, padding = EDGE, align = "center", justify = "center" }, {
        ui.glyph({ name = "sparkles", size = G_XL, color = C.faint }),
        ui.label({ text = greetTitle, fontSize = T_TITLE, color = C.dim }),
        ui.label({
          text = greetSubtitle,
          fontSize = T_CAP, color = C.faint, maxWidth = W_EMPTY, textAlign = "center",
        }),
      })
    end
    local sp = scrollProps()
    sp.gap = GAP_MSG -- chat view only: inter-message gap, wider than intra-message GAP
    sp.stickToBottom = true
    sp.onScroll = "onChatScroll"
    sp.scrollToBottomRev = atBottom and scrollRev or nil
    return ui.scroll(sp, chatChildren)
  end
  -- flag-independent builders keyed by view id; this is what lets the LEAVING
  -- view be rebuilt fresh during a flip even while the flags already point at
  -- the entering view
  local function buildViewById(id)
    if id == "history" then return renderHistory() end
    if id == "memory" then return renderMemory() end
    if id == "providers" then return renderProviders() end
    return chatMiddle()
  end
  local middle
  local nowMs = noctalia.nowMs() or 0
  if viewFlip ~= nil and nowMs - viewFlip.startedAt < VIEW_FLIP_MS then
    -- HORIZONTAL slide between segment views, matching the horizontal header
    -- segments, via the documented clipped-viewport pattern: middle stays a
    -- ui.COLUMN with flexGrow=1 + clip (a ui.row as the middle lost the
    -- vertical fill after the flip, and flexGrow is a sticky prop, so the
    -- animated wrapper weights leaked into the resting tree). Inside it, a
    -- fixed-width pair row holds both views side by side, each at its natural
    -- full width (flexGrow halves the constant 2*W_VIEW layout, so nothing
    -- ever rewraps or squeezes). The slide itself is the row's translateX -
    -- a PAINT-ONLY prop that never changes layout - so the visible window
    -- glides across the fixed pair: a true slide with zero layout animation.
    -- Direction follows the segment order (chat 0, history 1, memory 2,
    -- settings 3): forward = leaving exits LEFT, entering from the RIGHT
    -- (dx 0 -> -W_VIEW); reverse = pair mirrored, dx -W_VIEW -> 0.
    -- t is a pure function of nowMs (smoothstep, clamped: a negative elapsed
    -- from clock skew would glitch the offset); the frame tick only decides
    -- WHEN to re-render.
    local raw = math.max(0, math.min((nowMs - viewFlip.startedAt) / VIEW_FLIP_MS, 1))
    local t = raw * raw * (3 - 2 * raw)
    local fromIdx, toIdx = viewIndex(viewFlip.from), viewIndex(currentViewId())
    local forward = toIdx > fromIdx
    local leaving, entering = buildViewById(viewFlip.from), buildViewById(currentViewId())
    local dx = (forward and -t or (t - 1)) * W_VIEW
    middle = ui.column({ flexGrow = 1, clip = true, gap = GAP_NONE, align = "stretch" }, {
      ui.row({ width = 2 * W_VIEW, flexGrow = 1, gap = GAP_NONE, align = "stretch", translateX = dx }, {
        forward and leaving or entering,
        forward and entering or leaving,
      }),
    })
  else
    if viewFlip ~= nil then viewFlip = nil end -- flip finished: clean single view
    middle = buildViewById(currentViewId())
  end
  -- tick while anything animates: the busy spinner/pulse/dots/cursor, an
  -- active inline copy flash (so the check glyph clears even when idle), a
  -- running segment flip (so an idle flip still animates frame by frame), or
  -- a memo catch-up still in progress (cheap-path messages waiting to be
  -- upgraded, so a cold open converges within a few hundred ms).
  -- Computed AFTER the middle dispatch so a flip this render just expired and
  -- cleared no longer requests ticks on the final frame.
  -- "recording" keeps the tick even though its mic glyph does not spin: the
  -- status strip's elapsed-seconds counter only advances on re-render;
  -- "listening" likewise for the live-caption blink cursor; "speaking" likewise,
  -- because the brand glyph keeps pulsing while busy
  -- tick while anything animates or waits: the busy spinner/pulse/dots/cursor,
  -- an active inline copy flash or attach notice (so the glyph clears even
  -- when idle), a running segment flip, a memo catch-up, the C2 approval
  -- banner pulse (proposals pending), or an A4 history-search debounce
  local attachNoticeActive = attachNotice ~= nil and (noctalia.nowMs() or 0) < attachNotice.untilMs
  panel.setNeedsFrameTick(spinning or status == "recording" or status == "listening" or status == "speaking" or copyFlash ~= nil or viewFlip ~= nil or memoPending
    or proposal ~= nil or histSearchPending ~= nil or attachNoticeActive)

  -- line 1 trailing buttons: cog / new chat always, close only when the shell
  -- shows close buttons on plugin panels
  local hdrBtns = {
    iconBtn("hdr-settings", "settings", "Plugin settings", function() noctalia.openSettings() end),
    ui.button({
      glyph = "plus", variant = "primary", controlSize = "sm", tooltip = "New chat (Ctrl+T)",
      onClick = function()
        showHistory = false; showMemory = false; showProviders = false
        noctalia.state.set(PREFIX .. "new_chat", true)
        render()
      end,
    }),
  }
  if closeButton then
    table.insert(hdrBtns, iconBtn("close", "close", "Close", function() panel.close() end))
  end
  local hdrRow = {
    -- solid accent when idle, accent/dim pulse while busy
    ui.glyph({ name = "sparkles", size = G_LG, color = busy and (busyPulse and C.accent or C.dim) or C.accent }),
    -- brand name with the version tucked beside it, dot-separated; the snug
    -- INSET-gap sub-row reads as one lockup instead of two header blocks.
    -- The brand name keeps T_BRAND; the dot + version deliberately drop to
    -- T_CAP so the version reads as a small tag, not a co-equal label. ui.row
    -- only offers start/center/end cross-axis alignment, so mixed sizes do
    -- not share a baseline - with align = "center" the tag stays optically
    -- centered on the brand instead of drifting (same pattern as the message
    -- header's name + meta labels)
    ui.row({ gap = INSET, align = "center" }, {
      ui.label({ text = "Esper", fontSize = T_BRAND, fontWeight = "semibold", color = C.text }),
      ui.label({ text = "·", fontSize = T_CAP, color = C.dim }),
      ui.label({ text = "v" .. tostring(defs.PLUGIN_VERSION), fontSize = T_CAP, color = C.faint, maxLines = 1 }),
    }),
    ui.spacer({ flexGrow = 1 }),
  }
  for _, b in ipairs(hdrBtns) do table.insert(hdrRow, b) end
  -- the view switcher: the classic launcher-style pill row of glyph buttons +
  -- hairline dividers. Known-good on every shell (Alt+1..4 flip the same
  -- flags); the native segmented widget that replaced it in 1.49.0 never
  -- flipped the view here and is gone for good.
  local switcher = ui.row({ gap = GAP_NONE, padding = INSET, fill = C.chrome, radius = R_SEG * cornerRadiusScale, align = "center" }, {
    -- current chat first: always one click back to the live conversation
    -- (the stop button for TTS/streaming lives in the chat input row)
    segBtn("chat", "message", showingChat, "Chat (Alt+1)", function()
      flipView(VIEW_FLAG_SETTERS.chat)
    end),
    segDivider(),
    segBtn("history", "history", showHistory, "History (Alt+2)", function()
      flipView(VIEW_FLAG_SETTERS.history)
    end),
    segDivider(),
    segBtn("notes", "notes", showMemory, "Memory (Alt+3)", function()
      flipView(VIEW_FLAG_SETTERS.memory)
    end),
    segDivider(),
    segBtn("settings", "tool", showProviders, "Settings (Alt+4)", function()
      flipView(VIEW_FLAG_SETTERS.providers)
    end),
  })
  local layout = {
    -- line 1: brand left (accent sparkles glyph + name); trailing buttons pinned right
    ui.row({ gap = GAP, padding = { left = EDGE, right = EDGE, top = EDGE, bottom = 0 }, align = "center" }, hdrRow),
    -- explicit spacer: guarantees visible separation between the two header lines
    ui.box({ height = GAP + INSET }),
    -- line 2: view switcher (left) - the classic pill row: glyph-only buttons
    -- with hairline dividers, Alt+1..4 flipping exactly the same view flags
    ui.row({ gap = GAP, padding = { left = EDGE, right = EDGE, top = 0, bottom = GAP }, align = "center" }, {
      switcher,
      -- dropdown takes the remaining space on the second line; the clipped
      -- wrapper lets it shrink below its natural width instead of overflowing
      ui.row({ flexGrow = 1, clip = true }, {
        ui.select({
          options = modelOptions, selectedIndex = modelIdx, flexGrow = 1, placeholder = "No models",
          onChange = "onModelChange",
        }),
      }),
      -- effort select to the right of the model select, same default control size
      effortSelect(),
    }),
    -- header -> view clearance: the switcher row's bottom = GAP plus this
    -- spacer plus the view's own top GAP (the history filter row's top, or
    -- the scroll's internal viewport padding on the other tabs) totals 3*GAP
    -- on every tab
    ui.box({ height = GAP }),
    middle,
  }
  if showingChat then
    -- A2 attach notice: short inline notice above the input (wl-paste missing /
    -- no clipboard image / refused path); cleared by the frame tick
    if attachNotice ~= nil and (noctalia.nowMs() or 0) < attachNotice.untilMs then
      table.insert(layout, ui.row({ key = "attach-notice-wrap", padding = { left = EDGE, right = EDGE, top = GAP, bottom = 0 } }, {
        ui.label({ text = attachNotice.text, fontSize = T_CAP, color = C.dim, maxWidth = W_CONTENT }),
      }))
      -- standard 3*GAP stack clearance to the input row (spacer + its top GAP)
      table.insert(layout, ui.box({ key = "notice-clear", height = GAP_LG }))
    end
    -- A2 chips row: files/images pinned to the next message, above the input
    if #chips > 0 then
      local chipNodes, cur, curW = {}, {}, 0
      for ci, chip in ipairs(chips) do
        if type(chip) == "table" and type(chip.path) == "string" then
          local isImg = chip.kind == "image"
          local name = truncUtf8(tostring(chip.name or basename(chip.path)), 24)
          local w = CHIP_FIXED_FILE + math.ceil(#name * CHIP_CHAR_W) -- same per-char estimate as link chips
          if #cur > 0 and curW + w > W_CONTENT then
            table.insert(chipNodes, ui.row({ key = "chiprow" .. #chipNodes, gap = INSET, align = "start" }, cur))
            cur, curW = {}, 0
          end
          table.insert(cur, card("chip" .. ci, {
            ui.row({ gap = INSET, align = "center" }, {
              ui.glyph({ name = isImg and "photo" or "file", size = G_SM, color = C.accent }),
              ui.label({ text = name, fontSize = T_CAP, color = C.text }),
              ui.label({ text = fmtSize(chip.size), fontSize = T_CAP, color = C.faint }),
              iconBtn("chip-x-" .. ci, "x", tr("chip_remove", "Remove"), function() removeChipAt(ci) end),
            }),
          }, C.chrome, {
            onClick = function() openFile(chip.path) end,
            tooltip = tostring(chip.path),
          }))
          curW = curW + w
        end
      end
      if #cur > 0 then table.insert(chipNodes, ui.row({ key = "chiprow-last", gap = INSET, align = "start" }, cur)) end
      table.insert(layout, ui.row({ key = "chips-wrap", padding = { left = EDGE, right = EDGE, top = GAP, bottom = 0 } }, {
        ui.column({ key = "chips", gap = INSET, align = "start" }, chipNodes),
      }))
      -- explicit spacer, not row padding: chip -> input = this GAP_LG plus
      -- the input row's own top = GAP, i.e. the standard 3*GAP stack clearance
      -- (a padding-only gap here did not visibly register)
      table.insert(layout, ui.box({ key = "chips-clear", height = GAP_LG }))
    end
    -- live-mic caption: while a realtime STT session is open, the accumulated
    -- transcript streams into a compact bubble above the input row (streaming
    -- preview card styling, tokens only); cleared when the session key flips
    local sttLive = noctalia.state.get(PREFIX .. "stt_live")
    if liveSess and type(sttLive) == "string" and sttLive:match("%S") then
      local blinkOn = math.floor((noctalia.nowMs() or 0) / BLINK_MS) % 2 == 0
      local cap = sttLive
      if #cap > STREAM_PREVIEW_MAX_CHARS then cap = truncUtf8(cap, STREAM_PREVIEW_MAX_CHARS) .. "…" end
      table.insert(layout, ui.row({ key = "stt-live-wrap", padding = { left = EDGE, right = EDGE, top = GAP, bottom = 0 } }, {
        ui.column({ key = "stt-live", gap = INSET, padding = CARD_PAD, fill = C.chrome, radius = R_CARD * cornerRadiusScale, border = C.hairline, borderWidth = BORDER_W }, {
          ui.row({ gap = GAP, align = "center" }, {
            ui.glyph({ name = "microphone", size = G_SM, color = C.danger }),
            ui.label({ text = "Listening", fontSize = T_CAP, color = C.dim, flexGrow = 1 }),
          }),
          ui.label({ text = cap .. (blinkOn and " ▍" or ""), fontSize = T_BODY, color = C.text, maxWidth = W_CARD }),
        }),
      }))
      -- standard 3*GAP stack clearance to the input row (spacer + its top GAP)
      table.insert(layout, ui.box({ key = "stt-clear", height = GAP_LG }))
    end
    -- bottom padding 0: the status strip contributes 12px above its text and
    -- 12px below, so input->status and status->panel-bottom are both 12px.
    -- the row aligns end so the icon buttons line up with the input's bottom edge
    table.insert(layout, ui.row({ gap = GAP, padding = { left = EDGE, right = EDGE, top = GAP, bottom = 0 }, align = "end" }, {
      ui.input({ key = "chat-input-" .. inputKey, value = inputText, placeholder = "Ask...", multiline = true, submitOnEnter = true, flexGrow = 1, focus = true, onChange = "onInputChange", onSubmit = "onSubmit" }),
      ui.button({
        key = "attach", glyph = "paperclip", variant = "ghost",
        tooltip = tr("attach", "Attach a file or clipboard image to the next message"),
        onClick = function() openSystemPicker() end,
      }),
      ui.button({
        glyph = "microphone", variant = micActive and "destructive" or "ghost",
        -- the service dispatches start/stop to the live bridge or the recorder
        -- based on the liveMic pref, so the button only reports the toggle
        tooltip = micActive and "Stop" or (liveMicPref and "Start live mic" or "Record"),
        onClick = function() noctalia.state.set(PREFIX .. "record", micActive and "stop" or "start") end,
      }),
      ui.button({ glyph = "player-stop", variant = "destructive", tooltip = "Stop", visible = status ~= "idle" and status ~= "error", onClick = "onStop" }),
      ui.button({ glyph = "send", variant = "primary", tooltip = "Send", visible = status == "idle" or status == "error", onClick = "onSubmit" }),
    }))
  end
  -- fixed height + fixed glyph slot: the status line never changes shape between
  -- states; EDGE top/bottom padding keeps it equidistant from the input row
  -- above (whose bottom padding is 0) and the panel bottom
  table.insert(layout, ui.row({ height = STATUS_H, gap = GAP, padding = { left = EDGE, right = EDGE, top = EDGE, bottom = EDGE }, align = "center" }, {
    ui.row({ width = G_SM, height = G_SM, align = "center", justify = "center", rotation = spinDeg }, {
      ui.glyph({ name = statusGlyph, size = G_SM, color = statusColors[status] or C.accent }),
    }),
    -- the counter's own width shrinks the label cap so the strip stays one line
    ui.label({ text = statusLabel, fontSize = T_CAP, color = statusColors[status] or C.faint, maxWidth = W_STATUS - (ctxText ~= nil and (#ctxText * CHIP_CHAR_W + GAP) or 0), maxLines = 1 }),
    ui.spacer({ flexGrow = 1 }),
    ui.row({ key = "ctx", visible = ctxText ~= nil, tooltip = ctxTip, align = "center" }, {
      ui.label({ text = ctxText or "", fontSize = T_CAP, color = ctxColor, maxLines = 1 }),
    }),
  }))
  -- root text style: T_FONT stays nil (= shell default) while it is "inherit",
  -- so the token defaults to zero behavior change; set a family name in the
  -- token block to apply it panel-wide
  panel.render(ui.column({
    flexGrow = 1, gap = GAP_NONE, align = "stretch",
    fontFamily = T_FONT ~= "inherit" and T_FONT or nil,
  }, layout))
end

function onCardHover(h, key)
  -- hover IS the selection: a conversation card under the pointer becomes the
  -- selected chip, so exactly one chip is highlighted at any time, Enter loads
  -- what is under the pointer, and arrows continue from the mouse position.
  -- Keys that are not conversation cards are ignored defensively - the
  -- callback name is shared and other views may adopt it later. Hover end
  -- (h false / no card) leaves histSel as is: the selection and its single
  -- highlight persist.
  local k = tostring(key or "")
  if tostring(h) == "true" and k:sub(1, 5) == "conv-" then
    for i, c in ipairs(flatHistoryConvs()) do
      if "conv-" .. tostring(c.id) == k then
        histSel = i
        histSelFromKeys = false -- mouse-driven: no scroll reveal on hover
        break
      end
    end
  elseif tostring(h) == "true" and k:sub(1, 4) == "mem-" then
    for i, e in ipairs(flatMemoryEntries()) do
      if "mem-" .. tostring(e.key) == k then
        memSel = i
        memSelFromKeys = false -- mouse-driven: no scroll reveal on hover
        break
      end
    end
  end
  render()
end

-- models state entries are { id = raw model id, label = picker label }; the
-- select reports the chosen index (preferred) or the displayed text, which is
-- a preset label for known models or a raw id for unknown ones. Labels are
-- unique in the display list (one entry per preset), so the first label match
-- below is unambiguous
function onModelChange(index, text)
  local models = noctalia.state.get(PREFIX .. "models") or {}
  local function entryId(e)
    if type(e) == "table" then return e.id end
    return e
  end
  local function entryLabel(e)
    if type(e) == "table" then return e.label end
    return e
  end
  local id = nil
  local idx = tonumber(index)
  if idx ~= nil and type(entryId(models[idx + 1])) == "string" then
    id = entryId(models[idx + 1])
  elseif type(text) == "string" and text ~= "" then
    -- resolve the displayed text: a raw id first, then a preset label
    for _, e in ipairs(models) do
      if entryId(e) == text then id = text break end
    end
    if id == nil then
      for _, e in ipairs(models) do
        if entryLabel(e) == text then id = entryId(e) break end
      end
    end
    -- fall back to treating the text as a raw id
    if id == nil then id = text end
  end
  if type(id) == "string" and id ~= "" then
    noctalia.state.set(PREFIX .. "model", id)
    render()
  end
end

function onStop()
  noctalia.state.set(PREFIX .. "stop", true)
end

function onInputChange(v)
  local newText
  if type(v) == "table" then
    newText = v.value or ""
  else
    newText = tostring(v or "")
  end
  -- diagnostic for the draft-vanish bug: an empty change event right after
  -- open means a synthetic teardown event clobbered the re-seeded draft
  if newText == "" and (noctalia.nowMs() or 0) - lastOpenMs < 500 then
    noctalia.log("esper: draft cleared right after open (synthetic teardown event?)")
  end
  setInput(newText)
  -- the input is uncontrolled: typing stays render-free
end

function onSubmit(v)
  local text = v
  if type(text) == "table" then text = text.value end
  if type(text) ~= "string" or text == "" then text = inputText end
  if type(text) == "string" then
    text = text:gsub("^%s+", ""):gsub("%s+$", "")
  end
  -- empty text still sends when attach chips ride along (a long paste staged
  -- as a file chip with nothing typed next to it)
  if type(text) ~= "string" or (text == "" and #chips == 0) then return end
  -- A2: the attach chips ride the send event to the service, then clear
  local chipSnapshot = {}
  for _, c in ipairs(chips) do table.insert(chipSnapshot, c) end
  setInput("")
  setChips({})
  inputKey = inputKey + 1
  atBottom = true
  scrollRev = scrollRev + 1
  noctalia.state.set(PREFIX .. "send", { text = text, n = inputKey, chips = chipSnapshot })
  render()
end

function onChatScroll(offset, maxOffset)
  local o = tonumber(offset) or 0
  local m = tonumber(maxOffset) or 0
  local was = atBottom
  atBottom = (m == 0) or (o >= m - 2)
  if was ~= atBottom then render() end -- edge-triggered, not per scroll event
end

function onOpen()
  atBottom = true
  scrollRev = scrollRev + 1
  -- shell chrome settings are read once per open (not live), matching the
  -- notes plugin: close-button visibility and the corner radius scale
  closeButton = noctalia.getSetting("shell.show_close_buttons") ~= false
  local s = tonumber(noctalia.getSetting("shell.corner_radius_scale")) or 1.0
  cornerRadiusScale = math.max(0, s)
  noctalia.state.set(PREFIX .. "refresh_models", true)
  -- the panel can reopen straight into the history view; the state key is
  -- cheap and idempotent
  noctalia.state.set(PREFIX .. "refresh_conversations", true)
  -- notifications that fired while the panel was closed are now seen (widget)
  noctalia.state.set(PREFIX .. "notices_seen", true)
  -- the service toasts terminal turn ends only while the panel is closed
  noctalia.state.set(PREFIX .. "panel_open", true)
  -- draft re-seed on every open: the panel VM survives close/reopen, so the
  -- top-level restore ran only at plugin load, and the uncontrolled input
  -- only takes its value when its control is created. Re-read the persisted
  -- draft and heal drift in both directions (it is the source of truth),
  -- then force a re-create via a fresh key so value + focus re-apply
  local persisted = noctalia.state.get(PREFIX .. "draft")
  local pText, pChips = "", {}
  if type(persisted) == "table" then
    if type(persisted.text) == "string" then pText = persisted.text end
    if type(persisted.chips) == "table" then pChips = persisted.chips end
  elseif type(persisted) == "string" then
    pText = persisted
  end
  if (pText ~= "" or #pChips > 0) and (pText ~= inputText or pChips ~= chips) then
    setDraft(pText, pChips)
  elseif pText == "" and #pChips == 0 and (inputText ~= "" or #chips > 0) then
    setDraft(inputText, chips) -- heal the opposite drift: publish the VM copy back
  end
  inputKey = inputKey + 1 -- rebuild the input node with the re-seeded value + focus = true
  lastOpenMs = noctalia.nowMs() or 0
  render()
end

function onClose()
  noctalia.state.set(PREFIX .. "panel_open", false)
end

-- called every animation frame while panel.setNeedsFrameTick(true); one render
-- per SPIN_STEP_MS while busy — the tick only decides WHEN to re-render, all
-- animation state is derived from noctalia.nowMs() inside render()
local spinnerAccum = 0
function onFrameTick(deltaMs)
  -- a running segment flip re-renders every frame (before the status gate, so
  -- an idle flip animates too); once it expires, clear it and render the final
  -- clean single view once
  if viewFlip then
    if (noctalia.nowMs() or 0) - viewFlip.startedAt >= VIEW_FLIP_MS then viewFlip = nil end
    render()
    return
  end
  -- an expired inline copy flash clears even when idle, before the status gate
  if copyFlash and (noctalia.nowMs() or 0) > copyFlash.untilMs then
    copyFlash = nil
    render()
    return
  end
  -- an expired attach notice clears the same way
  if attachNotice and (noctalia.nowMs() or 0) > attachNotice.untilMs then
    attachNotice = nil
    render()
    return
  end
  -- A4 debounce: when the deadline passes, fire the spawned history search
  -- (the tick condition keeps this callback coming back until then)
  if histSearchPending then
    if (noctalia.nowMs() or 0) >= histSearchPending.at then
      local q = histSearchPending.q
      histSearchPending = nil
      runHistorySearch(q) -- renders from its own callback
    end
    return
  end
  local status = noctalia.state.get(PREFIX .. "status") or "idle"
  -- memo catch-up progresses even while idle, so a cold open with a large
  -- history converges instead of stalling at the status gate; the C2 approval
  -- banner pulse also needs frames while idle
  local proposalPending = type(noctalia.state.get(PREFIX .. "tool_proposal")) == "table"
  -- "recording" stays out of the gate: the strip's elapsed-seconds counter is
  -- computed at render time, so without periodic frames it would stick at 0s
  -- for the whole recording (nothing else re-renders mid-recording)
  if (status == "idle" or status == "error" or status == "listening") and not memoPending and not proposalPending then return end
  spinnerAccum = spinnerAccum + (tonumber(deltaMs) or 16)
  if spinnerAccum >= SPIN_STEP_MS then
    spinnerAccum = 0
    render()
  end
end

function onConfigChanged()
  render()
end

noctalia.state.watch(PREFIX .. "messages", function() render() end)
noctalia.state.watch(PREFIX .. "ctx", function() render() end)
-- status transitions also drive the elapsed/rate counters in the status strip
local prevStatus = "idle"
noctalia.state.watch(PREFIX .. "status", function()
  local status = noctalia.state.get(PREFIX .. "status") or "idle"
  if status ~= prevStatus then
    if status ~= "idle" and status ~= "error" then statusSince = os.time() else statusSince = nil end
    if prevStatus == "streaming" then rateChars, rateCharsAt, rateCharsN = nil, nil, nil end -- new stream: reset the rate samples
    prevStatus = status
  end
  render()
end)
noctalia.state.watch(PREFIX .. "stream", function() render() end)
noctalia.state.watch(PREFIX .. "reasoning", function() render() end)
noctalia.state.watch(PREFIX .. "current_tool", function() render() end)
noctalia.state.watch(PREFIX .. "conversations", function() render() end)
noctalia.state.watch(PREFIX .. "memory", function() render() end)
noctalia.state.watch(PREFIX .. "recording", function() render() end)
noctalia.state.watch(PREFIX .. "stt_live", function() render() end)
noctalia.state.watch(PREFIX .. "stt_live_session", function() render() end)
noctalia.state.watch(PREFIX .. "stt_live_phase", function() render() end)
-- a finished live-mic transcript lands here: put it in the input box for editing
noctalia.state.watch(PREFIX .. "stt_input", function(v)
  if type(v) == "string" and v ~= "" then
    setInput(v)
    inputKey = inputKey + 1 -- rebuild the input node with the new text
    noctalia.state.set(PREFIX .. "stt_input", "") -- consume the payload
    render()
  end
end)
noctalia.state.watch(PREFIX .. "providers", function() render() end)
noctalia.state.watch(PREFIX .. "tools", function() render() end)
-- the service republishes this after every manifest scan (start, Refresh)
noctalia.state.watch(PREFIX .. "tools_user", function() render() end)
noctalia.state.watch(PREFIX .. "tts_prefs", function() render() end)
noctalia.state.watch(PREFIX .. "reasoning_effort", function() render() end)
noctalia.state.watch(PREFIX .. "effort_learned", function() render() end)
noctalia.state.watch(PREFIX .. "model", function() render() end)
noctalia.state.watch(PREFIX .. "voice_list", function() render() end)
noctalia.state.watch(PREFIX .. "tool_proposal", function() render() end)
noctalia.state.watch(PREFIX .. "stream_stats", function() render() end)
-- service-published loopback sidecar verdict (Settings > Sidecar row)
noctalia.state.watch(PREFIX .. "sidecar", function() render() end)

noctalia.state.watch(PREFIX .. "models", function() render() end)

-- the verdict the banner buttons write; the service pops the entry from
-- tool_proposal once it has recorded it, so a stale press finds nothing
local function answerProposal(approve)
  local proposal = noctalia.state.get(PREFIX .. "tool_proposal")
  if type(proposal) == "table" and type(proposal.id) == "string" then
    noctalia.state.set(PREFIX .. "tool_approve", { id = proposal.id, approve = approve })
  end
end

-- panel keyboard flow (manifest capture_keys): Alt+1-4 switch straight to
-- the chat/history/memory/settings views, Up/Down move the selection through
-- the history chips in the history view and the memory chips in the memory
-- view, Enter sends the draft in the chat view, loads the selected
-- conversation in the history view, and edits the selected memory in the
-- memory view, Ctrl+T starts a
-- new chat (archives the current one), Ctrl+L refocuses the input, Ctrl+Up
-- loads the last user message back into the input for editing, Ctrl+R
-- toggles the mic (same as the mic button), Ctrl+P plays/stops TTS of the
-- most recent reply, Ctrl+V smart-pastes the clipboard into the draft in the
-- chat view, Ctrl+Enter (or Ctrl+KP_Enter) approves the pending tool
-- proposal and Ctrl+Q rejects it - chat view only, the same state writes as
-- the banner buttons (Ctrl+Backspace stays uncaptured, so the composer keeps
-- its native delete-word: captured chords never fall through), Delete
-- removes the highlighted history chip
function onKey(chord, pressed, repeated)
  local c = tostring(chord or ""):lower()
  -- arrows: shells with held-key repeats (a level-57 extra, above Esper's
  -- declared floor) deliver repeated = true while held; a repeat parks at
  -- the list end instead of wrapping, a discrete press wraps. On shells
  -- without repeats (plugin_api <= 56, e.g. release v5.6.0) repeated is nil
  -- and every press is discrete + wrapping - the guards below cover both.
  -- The release (real or synthetic on panel close) needs no cleanup - there
  -- is no manual repeat state.
  if c == "up" or c == "down" then
    if pressed ~= "true" and pressed ~= true then return end
    local step = c == "down" and 1 or -1
    local wrap = repeated ~= "true" and repeated ~= true
    if showHistory then
      if moveHistSel(step, wrap) then render() end
    elseif showMemory then
      if moveMemSel(step, wrap) then render() end
    end
    return
  end
  if pressed ~= "true" and pressed ~= true then return end
  if c == "alt+1" or c == "alt+2" or c == "alt+3" or c == "alt+4" then
    flipView(ALT_VIEW_FLAGS[tonumber(c:sub(-1))])
  elseif c == "return" or c == "kp_enter" then
    -- captured chords are delivered here INSTEAD of being handled by the
    -- host and never fall through, so the chat view must drive the
    -- composer's submit itself; the history view loads the selection.
    -- Native held-key repeats are ignored so a held Enter sends once.
    if repeated == "true" or repeated == true then return end
    if showHistory then
      if histSel ~= nil then
        local sel = flatHistoryConvs()[histSel]
        if sel then loadConversation(sel.id) end
      end
    elseif showMemory then
      -- memory view: Enter commits an open inline edit, otherwise starts
      -- editing the selected memory chip
      if memEditKey ~= nil then
        submitMemEdit()
      elseif memSel ~= nil then
        local sel = flatMemoryEntries()[memSel]
        if sel then startMemEdit(sel) end
      end
    elseif not showProviders then
      onSubmit() -- chat view: same path as the send button (empty draft no-ops)
    end
  elseif c == "delete" then
    -- history view only: delete the highlighted chip through the same
    -- delete_conv path as the trash button; native held-key repeats are
    -- ignored so a held Delete cannot chain-delete chips
    if repeated == "true" or repeated == true then return end
    if showHistory and histSel ~= nil then
      local sel = flatHistoryConvs()[histSel]
      if sel then
        noctalia.state.set(PREFIX .. "delete_conv", tostring(sel.id))
      end
    end
  elseif c == "ctrl+t" then
    showHistory = false; showMemory = false; showProviders = false
    noctalia.state.set(PREFIX .. "new_chat", true)
    render()
  elseif c == "ctrl+r" then
    local active = noctalia.state.get(PREFIX .. "recording") == true or noctalia.state.get(PREFIX .. "stt_live_session") == true
    noctalia.state.set(PREFIX .. "record", active and "stop" or "start")
  elseif c == "ctrl+l" then
    inputKey = inputKey + 1 -- rebuild the input node with focus = true
    render()
  elseif c == "ctrl+up" then
    local msgs = noctalia.state.get(PREFIX .. "messages") or {}
    for i = #msgs, 1, -1 do
      local m = msgs[i]
      if type(m) == "table" and m.role == "user" and type(m.content) == "string" and m.content ~= "" then
        setInput(m.content)
        inputKey = inputKey + 1
        render()
        return
      end
    end
  elseif c == "ctrl+v" then
    -- captured chords arrive INSTEAD of the native input paste and never
    -- fall through, so every view implements its own paste branch: an open
    -- edit field (provider key / memory edit) takes plain text, the chat
    -- view smart-pastes into the composer, other views ignore the chord
    if editingKeyFor ~= nil then
      pasteTextIntoDraft(function(pasted)
        keyDraft = keyDraft .. pasted
        keyDraftKey = keyDraftKey + 1
        render()
      end)
    elseif memEditKey ~= nil then
      pasteTextIntoDraft(function(pasted)
        memEditDraft = memEditDraft .. pasted
        memEditInputKey = memEditInputKey + 1
        render()
      end)
    elseif not showHistory and not showMemory and not showProviders then
      smartPaste()
    end
  elseif c == "ctrl+p" then
    -- same affordance as the per-message Speak button, aimed at the latest
    -- reply; pressing again while speaking stops playback
    if noctalia.state.get(PREFIX .. "status") == "speaking" then
      noctalia.state.set(PREFIX .. "stop", true)
    else
      local msgs = noctalia.state.get(PREFIX .. "messages") or {}
      for i = #msgs, 1, -1 do
        local m = msgs[i]
        -- notices are display-only and never spoken; tool-call-only rounds
        -- have empty content and fall through the %S check
        if type(m) == "table" and m.role == "assistant" and m.notice ~= true and type(m.content) == "string" and m.content:match("%S") then
          noctalia.state.set(PREFIX .. "speak", m.content)
          return
        end
      end
    end
  elseif c == "ctrl+return" or c == "ctrl+kp_enter" then
    -- approve the pending proposal from the keyboard; native held-key
    -- repeats are ignored so one press casts one verdict
    if repeated == "true" or repeated == true then return end
    if not showHistory and not showMemory and not showProviders then answerProposal(true) end
  elseif c == "ctrl+q" then
    -- reject the pending proposal (the Reject button's state write)
    if repeated == "true" or repeated == true then return end
    if not showHistory and not showMemory and not showProviders then answerProposal(false) end
  end
end
