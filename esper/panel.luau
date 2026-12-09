--!nonstrict

local PREFIX = "esper." -- kept for the tools.luau probe below (D.PREFIX slot)
local SK = require("./state_keys.luau")
-- P is the shared panel context table: mutable UI state lives as P.* fields
-- (so the extracted panel_* view modules share it) and the design tokens /
-- primitives are attached at the bottom of this file, before the requires.
local P = {}
-- the ONE CPU-budget guard for every callback this VM answers (watches,
-- on* handlers, render): a caught kill retries with the budget disarmed and
-- no error ever escapes to the shell's auto-disable counter (see safe.luau)
local safe = require("./safe.luau")(noctalia)
P.safe = safe

-- VM-local state cache (S). noctalia.state.get(key) re-parses the value's JSON
-- on EVERY call, inside the callback's 25ms thread-CPU budget (shell
-- luau_state_get: nlohmann parse + jsonToLua per get), so a render reading
-- esper.messages several times pays several full parses of a 200KB+ payload
-- and gets budget-killed. The shell counts EVERY budget crossing toward
-- auto-disable - even one safe.guard's pcall catches (script_runtime
-- updateHealth reads lastCallTimedOut, set on the interrupt itself; 3
-- consecutive timed-out calls mark the runtime unhealthy) - so the only real
-- protection is keeping callbacks under budget. Watches deliver each new
-- value exactly once per set (own sets loop back too), so cache the value in
-- the watch and read the cache afterwards: sget() falls back to one real get
-- (which primes the cache) only until the first watch fires.
local S = { has = {} }
local function sget(key)
  if S.has[key] then return S[key] end
  local v = noctalia.state.get(key)
  S[key], S.has[key] = v, true
  return v
end
local function swatch(name, key, fn)
  safe.watch(name, key, function(v)
    S[key], S.has[key] = v, true
    if fn then fn(v) end
  end)
end
P.S, P.sget, P.swatch = S, sget, swatch

-- forward declarations for the extracted panel_* modules (assigned at the
-- bottom of this file, before the shell can call render/on*):
local emptyGreeting
local flatHistoryConvs
local loadConversation
local moveHistSel
local renderHistory
local runHistorySearch
local flatMemoryEntries
local moveMemSel
local renderMemory
local startMemEdit
local submitMemEdit
local openSystemPicker
local pasteTextIntoDraft
local pollPortalPick
local removeChipAt
local smartPaste
local effortSelect
local panelAttachments
local renderProviders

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

-- operational status dot (right of the context counter): the plugin-facing
-- palette roles are the 28 M3 tokens (primary..on_hover) - there is no
-- success/warning role - so the traffic-light dot is the documented
-- intentional fixed-hex case; picked to read on both dark and light surfaces
local C_DOT = {
  ok = "#4caf50", -- green: daemon live and models loaded
  warn = "#ffb300", -- amber: degraded (still probing, refresh pending, or no models = no API key)
  down = "#f44336", -- red: daemon down/absent/not installed - chat/search/fetch down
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
local G_DOT = 8 -- operational status dot diameter (circle: radius = half the size, same as the avatar chips)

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
local SHELL_INSET = 14 -- host PluginPanel decoration (Style::panelPadding) per side; the W_INNER budget above assumes 2x this
local STATUS_H = G_SM + SHELL_INSET -- fixed height of the bottom status strip: with align=end the clearance above the line = STATUS_H - G_SM = SHELL_INSET, matching the shell inset below it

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
local draftState = sget(SK.draft)
P.inputText = ""
P.chips = {} -- attach chips riding the next send: { path, name, size, kind }
if type(draftState) == "table" then
  if type(draftState.text) == "string" then P.inputText = draftState.text end
  if type(draftState.chips) == "table" then P.chips = draftState.chips end
elseif type(draftState) == "string" then
  P.inputText = draftState
end
local function setDraft(text, chipList)
  P.inputText = text
  P.chips = chipList
  noctalia.state.set(SK.draft, { text = text, chips = chipList })
end
local function setInput(text)
  setDraft(text, P.chips)
end
local function setChips(list)
  setDraft(P.inputText, list)
end
-- attach state (A2): both attach paths report through a short inline notice
P.attachNotice = nil -- { text = ..., untilMs = ... } short inline notice
local function showAttachNotice(text)
  P.attachNotice = { text = text, untilMs = (noctalia.nowMs() or 0) + COPY_FLASH_MS * 2 }
  render()
end
-- history search state (A4): query + debounced spawned search
P.histQuery = ""
P.histMatch = nil -- nil = no filter; else map conv-id -> match snippet
P.histSearchPending = nil -- { q = ..., at = ms } debounce (~250ms)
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
P.expandedThought = {} -- per-message expand state for the reasoning block
P.expandedMsg = {} -- per-message expand state for collapsed long user messages
P.inputKey = 0
P.lastOpenMs = 0 -- set in onOpen; onInputChange logs if an empty change event lands right after it
P.modelIdx = 0
-- rendered chat window: panel.render(tree) deep-reads the whole ui tree in C++
-- INSIDE the callback's 25ms budget (readUiTreeNode per node + a handler-name
-- string per function prop), so a 257-message conversation is a ~2000-node /
-- ~7500-prop tree and gets budget-killed on every render. Only the last
-- CHAT_WINDOW_MSGS messages render; scrolling to the top grows the window.
local CHAT_WINDOW_MSGS = 50
local CHAT_WINDOW_GROW = 50

P.atBottom = true
P.atTop = false
P.chatWindow = CHAT_WINDOW_MSGS -- rendered message window, grows on scroll-to-top
P.scrollRev = 0
P.jumpPending = false -- one-shot turn-end jump: the status swatch arms it when
-- a generating status lands on idle/error; chatMiddle consumes it into the
-- chat scroll's revealKey so the viewport parks on the final message's top
P.isOpen = false -- set in onOpen, cleared in onClose: the turn-end jump arms
-- only while the user can actually see the chat
P.showHistory = false
P.showMemory = false
P.showProviders = false
P.histSel = nil -- 1-based index into flatHistoryConvs() (the expanded,
-- newest-first conversations in render order) while the history view is
-- shown; nil = nothing selected
P.histSelFromKeys = false -- true when the last selection change came from
-- the keyboard; only then does the scroll reveal the selected chip (a hover
-- landing on a partially visible chip must not yank the scroll position)
P.memSel = nil -- 1-based index into flatMemoryEntries() (the expanded
-- memory entries in render order) while the memory view is shown; nil = none
P.memSelFromKeys = false -- same keyboard-vs-hover reveal rule as history
P.memEditKey = nil -- key of the memory entry currently being edited inline
P.memEditDraft = "" -- the edit input's live text
P.memEditInputKey = 0 -- bumped on edit start so the input re-creates with focus
P.closeButton = true -- shell close-button setting, read once in onOpen
P.cornerRadiusScale = 1.0 -- shell corner-radius setting, read once in onOpen
P.statusSince = nil -- os.time() when the current busy status began
P.rateChars = nil -- EMA of stream chars per second
P.rateCharsAt, P.rateCharsN = nil, nil -- last rate sample point

-- per-message render memo: link/segment extraction (splitSegments/stripLinks/
-- linkSpans/chipLabel) runs over full message text and used to re-run on EVERY
-- render, while state watchers call render() per change - a burst re-did all
-- of it over the whole conversation until the callback blew its CPU budget.
-- Keyed by a cheap message identity (role|at|#content|tool_call_id), wiped
-- when the conversation root changes (new chat / load / front-trim)
P.msgMemo = {}
P.msgMemoCount = 0
P.msgMemoRoot = nil
local MSG_MEMO_MAX = 512 -- hard cap so a long-lived session cannot grow it unbounded
-- rendered message-card cache: once a message's full card node is built it is
-- reused verbatim on every later render, so a repeat render of a big
-- conversation costs ~nothing Luau-side and a cold render spreads the build
-- over frame ticks instead of blowing the callback's ~25ms CPU budget
P.cardMemo = {} -- cardKey -> built ui node
P.cardMemoOrder = {} -- insertion order, LRU eviction at CARD_MEMO_MAX
local CARD_MEMO_MAX = 1024 -- hard cap so a huge conversation cannot grow it unbounded
local CARD_BUILD_PER_RENDER = 8 -- max full cards built per render; the rest
-- render as one-node placeholders and are upgraded on later frame ticks
P.memoPending = false -- true while some visible message is not yet fully rendered

-- segment flip transition state: set by the header view switcher when the view
-- changes, cleared when the flip completes; nil while idle (no frame ticks)
P.viewFlip = nil -- { from = "chat"|"history"|"memory"|"providers", startedAt = ms }

-- flag-derived id of the view the header segments currently point at
local function currentViewId()
  if P.showHistory then return "history" end
  if P.showMemory then return "memory" end
  if P.showProviders then return "providers" end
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
  [1] = function() P.showHistory = false; P.showMemory = false; P.showProviders = false end,
  [2] = function() P.showHistory = true; P.showMemory = false; P.showProviders = false end,
  [3] = function() P.showMemory = true; P.showHistory = false; P.showProviders = false end,
  [4] = function() P.showProviders = true; P.showHistory = false; P.showMemory = false end,
}

-- header view switcher: the flag flip per view id. The closures are
-- toggle-style exactly as the old per-segment buttons were: clicking the
-- already-active segment flips nothing (flipView only starts a transition when
-- currentViewId() actually moved).
local VIEW_FLAG_SETTERS = {
  chat = function() P.showHistory = false; P.showMemory = false; P.showProviders = false end,
  history = function() P.showHistory = not P.showHistory; P.showMemory = false; P.showProviders = false end,
  memory = function() P.showMemory = not P.showMemory; P.showHistory = false; P.showProviders = false end,
  providers = function() P.showProviders = not P.showProviders; P.showHistory = false; P.showMemory = false end,
}

-- switcher click path: flip the flags, start the flip transition when the view
-- actually changed (a re-click mid-flip simply replaces the running flip),
-- then render as before
local function flipView(setFlags)
  local prev = currentViewId()
  setFlags()
  local nextId = currentViewId()
  if nextId ~= prev then
    P.viewFlip = { from = prev, startedAt = (noctalia.nowMs() or 0) }
  end
  -- entering history (from any other view) parks the selection on the newest
  -- conversation so Enter immediately loads it; re-entering history while
  -- already there (Alt+2 on history) is a no-op and keeps the selection
  if nextId == "history" and prev ~= "history" then
    P.histSel = 1
    P.histSelFromKeys = true -- park counts as a deliberate selection: reveal it
    -- refresh the published list so the live chat appears as a chip with a
    -- current count/title (it only re-publishes on this, not per message)
    noctalia.state.set(SK.refresh_conversations, true)
  end
  -- same parking for the memory view: Enter edits the top entry immediately
  if nextId == "memory" and prev ~= "memory" then
    P.memSel = 1
    P.memSelFromKeys = true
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

local function card(key, children, fill, extra)
  local props = {
    key = key, gap = INSET, padding = CARD_PAD,
    fill = fill or C.card, radius = R_CARD * P.cornerRadiusScale, border = C.hairline, borderWidth = BORDER_W,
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

P.collapsedSections = { providers = false, tools = false, voice = false }

-- clickable disclosure header: chevron + title; clicking toggles the section body
local function sectionHeader(key, text)
  local collapsed = P.collapsedSections[key] == true
  return ui.row({
    key = "sec-" .. key, gap = GAP, align = "center",
    padding = { left = 0, right = 0, top = GAP, bottom = 0 },
    onClick = function() P.collapsedSections[key] = not P.collapsedSections[key] render() end,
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
    fill = C.chrome, radius = R_CARD * P.cornerRadiusScale,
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

-- inline "copied" confirmation; one slot at a time. `msg` is the owner
-- message index, parsed once here so the card memo can invalidate the whole
-- card (header button "copy<i>" and in-card code-block buttons "copyc<i>-<si>")
local copyFlash = nil -- { key = "copy3", msg = 3, untilMs = ms }
local function flashCopy(key)
  copyFlash = { key = key, msg = tonumber(key:match("^copyc?(%d+)")), untilMs = (noctalia.nowMs() or 0) + COPY_FLASH_MS }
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
  local messages = sget(SK.messages) or {}
  local msg = messages[idx]
  local content = type(msg) == "table" and (msg.display or msg.content) or nil
  copyText(content, "Message", true)
end

local function openUrl(url)
  if type(url) ~= "string" or not url:match("^https?://") then return end
  if noctalia.commandExists("xdg-open") then
    -- PROTOCOL 18: xdg-open rides POST /fs/xdg-open on the daemon (fire and forget)
    panelAttachments.fsReq("/fs/xdg-open", { target = url }, function() end)
  elseif noctalia.copyToClipboard(url, "text/plain") then
    noctalia.notify("Esper", "xdg-open not found, link copied to clipboard instead.")
  else
    noctalia.notifyError("Esper", "Could not open or copy the link.")
  end
end

-- local-file variant of the open path (attachment chips): same daemon route
local function openFile(path)
  if type(path) ~= "string" or path == "" then return end
  if noctalia.commandExists("xdg-open") then
    panelAttachments.fsReq("/fs/xdg-open", { target = path }, function() end)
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



function render()
  local renderStartMs = noctalia.nowMs() or 0 -- soft-budget clock (safe.left)
  local messages = sget(SK.messages) or {}
  -- memo invalidation: the first message's identity changes on new chat /
  -- conversation load / front-trim, so a switch wipes the cache
  local rootMsg = messages[1]
  local rootKey = "empty"
  if type(rootMsg) == "table" then
    local rootLen = -1
    if type(rootMsg.content) == "string" then rootLen = #rootMsg.content end
    rootKey = tostring(rootMsg.at) .. "|" .. tostring(rootLen)
  end
  if rootKey ~= P.msgMemoRoot then
    P.msgMemo, P.msgMemoCount, P.msgMemoRoot = {}, 0, rootKey
    P.cardMemo, P.cardMemoOrder = {}, {}
    P.chatWindow = CHAT_WINDOW_MSGS -- fresh conversation: back to the small window
  end
  -- models state is a display list of { id = raw id, label = picker label }
  -- (one labeled entry per preset, unknown models by raw id); tolerate a plain
  -- id array. modelIdx: exact id match first; if the persisted model id is not
  -- an entry id (e.g. a version-pinned id whose preset row resolves to the
  -- family's -latest alias), highlight the first entry of the same preset
  -- family - only the selection, the stored model is never rewritten
  local models = sget(SK.models) or {}
  local currentModel = sget(SK.model) or ""
  local modelOptions = {}
  P.modelIdx = 0
  local function entryIdOf(entry)
    if type(entry) == "table" then return entry.id end
    return entry
  end
  for i, entry in ipairs(models) do
    local id, label
    if type(entry) == "table" then id, label = entry.id, entry.label else id, label = entry, entry end
    if type(id) == "string" and id ~= "" then
      table.insert(modelOptions, type(label) == "string" and label or id)
      if id == currentModel then P.modelIdx = i - 1 end
    end
  end
  if P.modelIdx == 0 and currentModel ~= "" then
    local curPreset = defs.presetFor(currentModel)
    if curPreset then
      for i, entry in ipairs(models) do
        local p = defs.presetFor(entryIdOf(entry))
        if p and p.id == curPreset.id then P.modelIdx = i - 1 break end
      end
    end
  end
  local status = sget(SK.status) or "idle"
  local recording = sget(SK.recording) == true
  local liveSess = sget(SK.stt_live_session) == true
  local micActive = recording or liveSess -- either input mode makes the mic button "stop"
  local ttsPrefs = sget(SK.tts_prefs)
  local liveMicPref = type(ttsPrefs) == "table" and ttsPrefs.liveMic == true
  local stream = sget(SK.stream)
  local currentTool = sget(SK.current_tool)

  -- live stream char-rate sample (EMA over >=100ms intervals, weight 0.3);
  -- token rate is rateChars/4. SSE streams only report token counts in the
  -- final chunk, so the live tok/s is an estimate (exact totals already show
  -- per message via usage)
  if status == "streaming" and type(stream) == "string" and #stream > 0 then
    local nowMs = noctalia.nowMs() or 0
    if P.rateCharsAt == nil or nowMs - P.rateCharsAt >= 100 then
      if P.rateCharsAt ~= nil then
        local sample = (#stream - P.rateCharsN) / ((nowMs - P.rateCharsAt) / 1000)
        P.rateChars = P.rateChars == nil and sample or P.rateChars * 0.7 + sample * 0.3
      end
      P.rateCharsAt, P.rateCharsN = nowMs, #stream
    end
  end

  local chatChildren = {}
  -- tool approval banner (run_command / write_file), appended at the BOTTOM of
  -- the message list below: the chat scroll sticks to the bottom, so a card at
  -- the top of the list would be scrolled out of view when a proposal arrives.
  local banner
  local proposal = sget(SK.tool_proposal)
  if type(proposal) == "table" and type(proposal.id) == "string" then
    local kind = tostring(proposal.kind or "run")
    local isWrite = kind == "write"
    local isEdit = kind == "edit"
    local isFile = isWrite or isEdit
    local isUserTool = kind == "user_tool"
    local isMcp = kind == "mcp"
    local queueN = tonumber(proposal.queue) or 1 -- total pending proposals
    local detail = isFile
      and (tostring(proposal.path)
        .. (isWrite and ("  (" .. tostring(proposal.size or "?") .. " bytes" .. (proposal.overwrite == true and ", overwrites existing" or "") .. ")") or "")
        .. (isEdit and type(proposal.editsCount) == "number" and ("  (" .. tostring(proposal.editsCount) .. " edits in one batch)") or ""))
      or tostring(proposal.cmd)
    local bannerChildren = {
      ui.row({ gap = GAP, align = "center" }, {
        ui.glyph({
          name = isEdit and "edit" or (isWrite and "file-plus" or (isMcp and tostring(proposal.glyph or "plug") or (isUserTool and tostring(proposal.glyph or "terminal") or "terminal"))),
          size = G_MD, color = C.accent,
        }),
        ui.label({
          text = (isEdit and "File edit approval requested"
            or (isWrite and "File write approval requested"
            or (isMcp and "MCP tool approval requested"
            or (isUserTool and "Tool approval requested"
            or "Command approval requested"))))
            .. (queueN > 1 and ("  (" .. queueN .. " pending)") or ""),
          fontSize = T_BODY, color = C.text, flexGrow = 1,
        }),
      }),
      ui.label({ text = detail, fontSize = T_CAP, fontFamily = "monospace", color = C.soft, maxWidth = W_CONTENT }),
    }
    if isFile and type(proposal.preview) == "string" and proposal.preview:match("%S") then
      table.insert(bannerChildren, ui.label({ text = truncUtf8(proposal.preview, 300), fontSize = T_CAP, fontFamily = "monospace", color = C.faint, maxWidth = W_CONTENT }))
    end
    local bannerBtns = {
      ui.button({
        text = isEdit and "Apply edit" or (isWrite and "Write file" or (isMcp and "Run tool" or "Run")), glyph = "check", variant = "primary", controlSize = "sm",
        tooltip = "Ctrl+Enter",
        onClick = function() noctalia.state.set(SK.tool_approve, { id = proposal.id, approve = true }) end,
      }),
      ui.button({
        text = "Reject", glyph = "x", variant = "ghost", controlSize = "sm",
        tooltip = "Ctrl+Q",
        onClick = function() noctalia.state.set(SK.tool_approve, { id = proposal.id, approve = false }) end,
      }),
    }
    -- more proposals queued behind this one: one click resolves the whole
    -- queue (the service drains the batch into a single chat pass)
    if queueN > 1 then
      table.insert(bannerBtns, ui.button({
        text = "Approve all (" .. queueN .. ")", glyph = "check", variant = "outline", controlSize = "sm",
        onClick = function() noctalia.state.set(SK.tool_approve, { all = true, approve = true }) end,
      }))
      table.insert(bannerBtns, ui.button({
        text = "Reject all", glyph = "x", variant = "ghost", controlSize = "sm",
        onClick = function() noctalia.state.set(SK.tool_approve, { all = true, approve = false }) end,
      }))
    end
    table.insert(bannerChildren, ui.row({ gap = GAP }, bannerBtns))
    -- the same two chords are captured by the manifest, so spell them out:
    -- Ctrl+Backspace is not captured, so it still reaches the composer
    table.insert(bannerChildren, ui.label({ text = "Ctrl+Enter approves · Ctrl+Q rejects", fontSize = T_CAP, color = C.faint }))
    -- the round completes at queue time, so the turn keeps answering while the
    -- banner waits; say so, or "asks then keeps typing" reads as the banner
    -- being ignored
    table.insert(bannerChildren, ui.label({ text = "No rush - Esper may keep answering meanwhile; the result is sent once you decide.", fontSize = T_CAP, color = C.faint, maxWidth = W_CONTENT }))
    -- C2: while this (the oldest pending) proposal waits, its border alpha
    -- pulses subtly: base + amp * (0.5 + 0.5*sin(2*pi*t/period)), driven by the
    -- existing frame tick - no new timers
    local bannerNowMs = noctalia.nowMs() or 0
    local pulseAlpha = PULSE_ALPHA_BASE + PULSE_ALPHA_AMP * (0.5 + 0.5 * math.sin(2 * math.pi * bannerNowMs / PULSE_PERIOD_MS))
    banner = ui.column({
      key = "toolprop", gap = INSET, padding = CARD_PAD,
      fill = C.card, radius = R_CARD * P.cornerRadiusScale,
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
  local builtThisRender = 0 -- full-card build budget for this render
  P.memoPending = false
  local actionsAllowed = status == "idle" or status == "error"
  -- build one full message card node; called only on a card-cache miss
  -- while the per-render build budget lasts, so a cold render of a big
  -- conversation spreads the work over frame ticks instead of blowing the
  -- callback's ~25ms CPU budget (each finished card is checkpointed in
  -- P.cardMemo, so even a killed callback loses nothing)
  local function buildMessageCard(i, msg, content, isUser, attCount, collapsible, clpsKey, clpsExpanded, display, mkey)
      local contentNodes = {}
      local toolNodes = {}
      if content:match("%S") then
        -- memoized per message: segments (with their link-stripped plain text)
        -- and link chips are computed once per message identity, not per render
        -- (the key covers the collapsed/expanded display variant too). The
        -- memo is only needed while building the card; the card itself is
        -- cached in P.cardMemo above.
        local memo = P.msgMemo[mkey]
        if memo == nil then
          if P.msgMemoCount >= MSG_MEMO_MAX then
            P.msgMemo, P.msgMemoCount = {}, 0
          end
          memo = textrender.buildMemo(display)
          P.msgMemo[mkey] = memo
          P.msgMemoCount = P.msgMemoCount + 1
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
          -- (actionsAllowed itself is hoisted above the loop for the card key)
          if not isUser and actionsAllowed then
            table.insert(headerBtns, iconBtn("regen" .. i, "refresh", tr("msg_regenerate", "Regenerate response"), function()
              noctalia.state.set(SK.regen_msg, i)
            end))
          end
          if isUser and actionsAllowed then
            table.insert(headerBtns, iconBtn("del" .. i, "trash", tr("msg_delete", "Delete message and its replies"), function()
              noctalia.state.set(SK.del_msg, i)
            end))
          end
          -- speak before copy on assistant replies (user rows only have copy)
          if not isUser and content:match("%S") then
            table.insert(headerBtns, iconBtn("speak" .. i, "volume-2", "Speak", function()
              noctalia.state.set(SK.speak, content)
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
            local expanded = P.expandedThought[tkey] == true
            table.insert(msgChildren, ui.row({
              key = tkey, gap = GAP, align = "center",
              onClick = function() P.expandedThought[tkey] = not P.expandedThought[tkey] render() end,
              tooltip = expanded and "Hide" or "Show",
            }, {
              ui.glyph({ name = expanded and "chevron-down" or "chevron-right", size = G_SM, color = C.dim }),
              ui.label({ text = thoughtLabel, fontSize = T_CAP, color = C.dim }),
            }))
            if expanded then
              table.insert(msgChildren, ui.column({
                key = tkey .. "-body", gap = INSET, padding = CARD_PAD,
                fill = C.chrome, radius = R_CARD * P.cornerRadiusScale,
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
        -- node as of shell 5.7.0 / plugin_api 60, so chips stand in for
        -- thumbnails.)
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
            onClick = function() P.expandedMsg[clpsKey] = not clpsExpanded render() end,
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
              fill = C.chrome, radius = R_CARD * P.cornerRadiusScale,
            }, toolNodes),
          }))
        end
        -- intra-message gap GAP (tighter than the scroll's GAP_MSG between
        -- blocks): each message reads as one unit; attribution comes from the
        -- caption recipe, not from a surface fill (chrome is the grouping
        -- token)
        return ui.column({ key = "m" .. i, gap = GAP }, msgChildren)
      end
      return nil -- empty message (no content, tools or attachments): no card
  end
  -- windowed loop (see CHAT_WINDOW_MSGS above): absolute i keeps the card-memo
  -- keys stable when the window grows
  local firstIdx = math.max(1, #messages - P.chatWindow + 1)
  -- the last "m<i>" child inserted below, refreshed every render; the turn-end
  -- jump reveals it (see chatMiddle) so the final message's top parks the view
  local lastCardKey = nil
  if firstIdx > 1 then
    table.insert(chatChildren, ui.row({ key = "older", gap = GAP, align = "center" }, {
      ui.glyph({ name = "chevron-up", size = G_SM, color = C.dim }),
      ui.label({
        text = (firstIdx - 1) .. " earlier messages - scroll up to load more",
        fontSize = T_CAP, color = C.dim,
      }),
    }))
  end
  for i = firstIdx, #messages do
    local msg = messages[i]
    if type(msg) == "table" and (msg.role == "user" or msg.role == "assistant") then
      local isUser = msg.role == "user"
      -- a user turn with file attachments carries the UNTRUSTED attachment
      -- block in `content` (API only); the bubble renders `display` instead
      local content = (type(msg.display) == "string" and msg.display or nil)
        or (type(msg.content) == "string" and msg.content or "")
      if msg.notice == true then
        -- display-only notice (errors etc.): dim plain label, never a full card
        if content:match("%S") then
          table.insert(chatChildren, ui.column({ key = "m" .. i, gap = GAP }, {
            ui.label({ text = content, fontSize = T_CAP, color = C.faint, maxWidth = W_CONTENT }),
          }))
          lastCardKey = "m" .. i
        end
      else
      -- cheap per-message prep first; the expensive card is built only on a
      -- cache miss AND while the per-render build budget lasts, otherwise a
      -- one-node placeholder rides this render and a later frame tick
      -- upgrades it (P.memoPending keeps the ticks coming)
      local attCount = type(msg.attachments) == "table" and #msg.attachments or 0
      -- long user messages render collapsed (short preview + show-more
      -- toggle); display-only - the stored/sent text stays full, and copy
      -- still copies the full message
      local collapsible = isUser and #content > defs.MSG_COLLAPSE_CHARS
      local clpsKey = "clps" .. i
      local clpsExpanded = collapsible and P.expandedMsg[clpsKey] == true
      local display = (collapsible and not clpsExpanded)
        and (truncUtf8(content, defs.MSG_COLLAPSE_PREVIEW_CHARS) .. "…")
        or content
      local mkey = msg.role .. "|" .. tostring(msg.at) .. "|" .. #display .. "|" .. tostring(collapsible and not clpsExpanded) .. "|" .. tostring(msg.tool_call_id or "")
      -- the card also depends on status-gated action buttons, the reasoning
      -- expand toggle, any copy flash it owns (header button or an in-card
      -- code-block button) and the corner-radius scale
      local cardKey = i .. "|" .. mkey .. "|a" .. tostring(actionsAllowed)
        .. "|t" .. tostring(P.expandedThought["th" .. i] == true)
        .. "|f" .. tostring(copyFlash ~= nil and copyFlash.msg == i)
        .. "|r" .. tostring(P.cornerRadiusScale)
      local card = P.cardMemo[cardKey]
      if card == nil then
        if builtThisRender < CARD_BUILD_PER_RENDER and safe.left(renderStartMs) > 0 then
          builtThisRender = builtThisRender + 1
          -- false = known-empty message (renders nothing), cached as a hit
          card = buildMessageCard(i, msg, content, isUser, attCount, collapsible, clpsKey, clpsExpanded, display, mkey) or false
          -- checkpoint the built card: repeat renders insert the same node
          -- table, so the reconciler fast-path sees an unchanged sequence
          P.cardMemo[cardKey] = card
          table.insert(P.cardMemoOrder, cardKey)
          if #P.cardMemoOrder > CARD_MEMO_MAX then
            P.cardMemo[table.remove(P.cardMemoOrder, 1)] = nil
          end
        else
          P.memoPending = true
          -- truncate BEFORE stripping: stripEmotionTags loops gsubs over the
          -- text, and an unbounded message would eat the render budget here
          local preview = content:match("%S")
            and truncUtf8(stripEmotionTags(truncUtf8(display, 600)), 600)
            or "(tool activity)"
          card = ui.markdown({ key = "m" .. i, text = preview })
        end
      end
      if card ~= false then
        table.insert(chatChildren, card)
        lastCardKey = "m" .. i
      end
      end
    end
  end

  -- live preview while the model thinks/streams: reasoning card (if any) +
  -- stream text with a blinking cursor
  local reasoning = sget(SK.reasoning)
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
        fill = C.chrome, radius = R_CARD * P.cornerRadiusScale,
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

  local statusLabel = P.statusTexts[status] or "Ready"
  -- C1: the service publishes throttled per-turn stream stats while busy;
  -- pre-first-token reads "Thinking, 12s", after tokens "Typing, ~31 tok/s"
  -- (tok/s is the service's chars/4 estimate until real usage lands)
  local stats = sget(SK.stream_stats)
  local busy0 = status ~= "idle" and status ~= "error"
  if type(stats) == "table" and busy0 then
    if stats.phase == "typing" and type(stats.tokPerSec) == "number" then
      statusLabel = tr("status_typing", "Typing") .. ", ~" .. tostring(stats.tokPerSec) .. " tok/s"
    else
      statusLabel = tr("status_thinking", "Thinking") .. ", " .. tostring(math.floor(tonumber(stats.elapsed) or 0)) .. "s"
    end
  else
    if P.statusSince ~= nil then
      statusLabel = statusLabel .. " · " .. (os.time() - P.statusSince) .. "s"
    end
    if status == "streaming" and P.rateChars ~= nil then
      statusLabel = statusLabel .. " · ~" .. math.floor(P.rateChars / 4) .. " tok/s" -- tilde marks the estimate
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
  local ctxState = sget(SK.ctx)
  local ctxText, ctxTip, ctxColor = nil, nil, C.dim
  if type(ctxState) == "table" then
    local window = defs.contextWindowFor(sget(SK.model) or "")
    local used = tonumber(ctxState.used) or tonumber(ctxState.est) or 0
    local draftTok = math.ceil(#P.inputText / 4)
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
  -- operational status dot (rendered right of the context counter below):
  -- health = the daemon probe verdict (chat/search/fetch are load-bearing on
  -- it) crossed with the model list (empty means no API key or a failed
  -- models fetch). A transient turn error (SK.status == "error") is NOT
  -- health - the status line already shows it - so it never paints the dot.
  -- green = live + models; amber = probing, stale/protocol refresh pending,
  -- or live without models; red = down/not-installed/absent.
  local daemonState = sget(SK.daemon)
  local dStatus = type(daemonState) == "table" and tostring(daemonState.status or "") or ""
  -- `models` is the display list read near the top of render(): empty means no API key or a failed fetch
  local hasModels = type(models) == "table" and #models > 0
  local dotColor, dotTip
  if dStatus == "live" and hasModels then
    dotColor = C_DOT.ok
    dotTip = tr("op_dot_ok", "Operational - daemon live, models loaded")
  elseif dStatus == "live" then
    dotColor = C_DOT.warn
    dotTip = tr("op_dot_no_models", "Daemon live, but the model list is empty - set an API key in Settings")
  elseif dStatus == "stale" or dStatus == "protocol" then
    dotColor = C_DOT.warn
    dotTip = (tr("op_dot_refresh", "Daemon {s} - update in progress")):gsub("{s}", dStatus)
  elseif dStatus == "" then
    dotColor = C_DOT.warn -- not probed yet (boot); the probe publishes a verdict shortly
    dotTip = tr("op_dot_probing", "Probing the daemon...")
  else -- down / not-installed / absent
    dotColor = C_DOT.down
    dotTip = (tr("op_dot_down", "Daemon {s} - chat, search and fetch are down")):gsub("{s}", dStatus)
  end
  local busy = status ~= "idle" and status ~= "error"
  -- busy states without their own glyph spin the shared busy glyph; "refresh"
  -- is asymmetric, so rotation is actually visible (the 8-fold-symmetric
  -- "loader" glyph maps onto itself at 45° steps and just looks like flicker)
  local statusGlyph = P.statusGlyphs[status] or defs.STATUS_BUSY_GLYPH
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
  local showingChat = not P.showHistory and not P.showMemory and not P.showProviders
  -- the chat middle branch (empty-state placeholder AND the chat scroll) lives
  -- in its own builder so buildViewById can rebuild ANY view fresh on demand;
  -- trees are never cached across renders
  local function chatMiddle()
    if #chatChildren == 0 then
      P.jumpPending = false -- fresh/cleared chat: nothing to reveal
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
    sp.scrollToBottomRev = P.atBottom and P.scrollRev or nil
    -- turn-end jump (armed by the status swatch when a generating status lands
    -- on idle/error): reveal the TOP of the final message instead of staying
    -- pinned to its tail. One-shot, consumed HERE so no later idle render ever
    -- re-yanks the scroll. The reveal is applied last in the shell's layout
    -- pass and wins over the stick; dropping stickToBottom for this render is
    -- belt-and-braces. Skipped while an approval banner is up: the banner is
    -- the bottom card and must stay pinned in view.
    if P.jumpPending then
      P.jumpPending = false
      if lastCardKey and not banner then
        sp.revealKey = lastCardKey
        sp.stickToBottom = false
      end
    end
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
  if P.viewFlip ~= nil and nowMs - P.viewFlip.startedAt < VIEW_FLIP_MS then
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
    local raw = math.max(0, math.min((nowMs - P.viewFlip.startedAt) / VIEW_FLIP_MS, 1))
    local t = raw * raw * (3 - 2 * raw)
    local fromIdx, toIdx = viewIndex(P.viewFlip.from), viewIndex(currentViewId())
    local forward = toIdx > fromIdx
    local leaving, entering = buildViewById(P.viewFlip.from), buildViewById(currentViewId())
    local dx = (forward and -t or (t - 1)) * W_VIEW
    middle = ui.column({ flexGrow = 1, clip = true, gap = GAP_NONE, align = "stretch" }, {
      ui.row({ width = 2 * W_VIEW, flexGrow = 1, gap = GAP_NONE, align = "stretch", translateX = dx }, {
        forward and leaving or entering,
        forward and entering or leaving,
      }),
    })
  else
    if P.viewFlip ~= nil then P.viewFlip = nil end -- flip finished: clean single view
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
  local attachNoticeActive = P.attachNotice ~= nil and (noctalia.nowMs() or 0) < P.attachNotice.untilMs
  -- NB: a state key set to false reads back as false, NOT nil - `proposal ~= nil`
  -- is true in the idle state and pinned the frame tick on forever (8-20% CPU
  -- whenever the panel was open); the banner is live only while the value is a
  -- table, same as proposalPending in onFrameTick below
  panel.setNeedsFrameTick(spinning or status == "recording" or status == "listening" or status == "speaking" or copyFlash ~= nil or P.viewFlip ~= nil or P.memoPending
    or type(proposal) == "table" or P.histSearchPending ~= nil or attachNoticeActive)

  -- line 1 trailing buttons: cog / new chat always, close only when the shell
  -- shows close buttons on plugin panels
  local hdrBtns = {
    iconBtn("hdr-settings", "settings", "Plugin settings", function() noctalia.openSettings() end),
    ui.button({
      glyph = "plus", variant = "primary", controlSize = "sm", tooltip = "New chat (Ctrl+T)",
      onClick = function()
        P.showHistory = false; P.showMemory = false; P.showProviders = false
        noctalia.state.set(SK.new_chat, true)
        render()
      end,
    }),
  }
  if P.closeButton then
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
  local switcher = ui.row({ gap = GAP_NONE, padding = INSET, fill = C.chrome, radius = R_SEG * P.cornerRadiusScale, align = "center" }, {
    -- current chat first: always one click back to the live conversation
    -- (the stop button for TTS/streaming lives in the chat input row)
    segBtn("chat", "message", showingChat, "Chat (Alt+1)", function()
      flipView(VIEW_FLAG_SETTERS.chat)
    end),
    segDivider(),
    segBtn("history", "history", P.showHistory, "History (Alt+2)", function()
      flipView(VIEW_FLAG_SETTERS.history)
    end),
    segDivider(),
    segBtn("notes", "notes", P.showMemory, "Memory (Alt+3)", function()
      flipView(VIEW_FLAG_SETTERS.memory)
    end),
    segDivider(),
    segBtn("settings", "tool", P.showProviders, "Settings (Alt+4)", function()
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
          options = modelOptions, selectedIndex = P.modelIdx, flexGrow = 1, placeholder = "No models",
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
    if P.attachNotice ~= nil and (noctalia.nowMs() or 0) < P.attachNotice.untilMs then
      table.insert(layout, ui.row({ key = "attach-notice-wrap", padding = { left = EDGE, right = EDGE, top = GAP, bottom = 0 } }, {
        ui.label({ text = P.attachNotice.text, fontSize = T_CAP, color = C.dim, maxWidth = W_CONTENT }),
      }))
      -- standard 3*GAP stack clearance to the input row (spacer + its top GAP)
      table.insert(layout, ui.box({ key = "notice-clear", height = GAP_LG }))
    end
    -- A2 chips row: files/images pinned to the next message, above the input
    if #P.chips > 0 then
      local chipNodes, cur, curW = {}, {}, 0
      for ci, chip in ipairs(P.chips) do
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
    local sttLive = sget(SK.stt_live)
    if liveSess and type(sttLive) == "string" and sttLive:match("%S") then
      local blinkOn = math.floor((noctalia.nowMs() or 0) / BLINK_MS) % 2 == 0
      local cap = sttLive
      if #cap > STREAM_PREVIEW_MAX_CHARS then cap = truncUtf8(cap, STREAM_PREVIEW_MAX_CHARS) .. "…" end
      table.insert(layout, ui.row({ key = "stt-live-wrap", padding = { left = EDGE, right = EDGE, top = GAP, bottom = 0 } }, {
        ui.column({ key = "stt-live", gap = INSET, padding = CARD_PAD, fill = C.chrome, radius = R_CARD * P.cornerRadiusScale, border = C.hairline, borderWidth = BORDER_W }, {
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
    -- bottom padding 0: the status strip contributes EDGE above its text and
    -- nothing below, so the shell's native panel inset is the only space
    -- between the strip and the panel bottom.
    -- the row aligns end so the icon buttons line up with the input's bottom edge
    table.insert(layout, ui.row({ gap = GAP, padding = { left = EDGE, right = EDGE, top = GAP, bottom = 0 }, align = "end" }, {
      ui.input({ key = "chat-input-" .. P.inputKey, value = P.inputText, placeholder = "Ask...", multiline = true, submitOnEnter = true, flexGrow = 1, focus = true, onChange = "onInputChange", onSubmit = "onSubmit" }),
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
        onClick = function() noctalia.state.set(SK.record, micActive and "stop" or "start") end,
      }),
      ui.button({ glyph = "player-stop", variant = "destructive", tooltip = "Stop", visible = status ~= "idle" and status ~= "error", onClick = "onStop" }),
      ui.button({ glyph = "send", variant = "primary", tooltip = "Send", visible = status == "idle" or status == "error", onClick = "onSubmit" }),
    }))
  end
  -- fixed height + fixed glyph slot: the status line never changes shape between
  -- states; align=end clamps the line to the bottom of the strip (bottom padding
  -- 0), so the only space below the text is the shell's panel inset, and
  -- STATUS_H - G_SM = SHELL_INSET makes the clearance above the line match it.
  -- every child gets an explicit G_SM height: align=end aligns child BOTTOMS,
  -- so only equal heights keep the glyph, text, counter and dot optically
  -- centered on the same line
  table.insert(layout, ui.row({ height = STATUS_H, gap = GAP, padding = { left = EDGE, right = EDGE, top = EDGE, bottom = 0 }, align = "end" }, {
    ui.row({ width = G_SM, height = G_SM, align = "center", justify = "center", rotation = spinDeg }, {
      ui.glyph({ name = statusGlyph, size = G_SM, color = P.statusColors[status] or C.accent }),
    }),
    -- the counter's own width plus the dot shrink the label cap so the strip stays one line
    ui.row({ height = G_SM, align = "center" }, {
      ui.label({ text = statusLabel, fontSize = T_CAP, color = P.statusColors[status] or C.faint, maxWidth = W_STATUS - G_DOT - GAP - (ctxText ~= nil and (#ctxText * CHIP_CHAR_W + GAP) or 0), maxLines = 1 }),
    }),
    ui.spacer({ flexGrow = 1 }),
    ui.row({ key = "ctx", height = G_SM, visible = ctxText ~= nil, tooltip = ctxTip, align = "center" }, {
      ui.label({ text = ctxText or "", fontSize = T_CAP, color = ctxColor, maxLines = 1 }),
    }),
    -- operational status dot, right of the context counter (health computed
    -- above); wrapped in a row because only rows/buttons carry tooltips,
    -- ui.box is a bare leaf
    ui.row({ key = "opdot", height = G_SM, tooltip = dotTip, align = "center", justify = "center" }, {
      ui.box({ width = G_DOT, height = G_DOT, fill = dotColor, radius = G_DOT / 2 }),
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
        P.histSel = i
        P.histSelFromKeys = false -- mouse-driven: no scroll reveal on hover
        break
      end
    end
  elseif tostring(h) == "true" and k:sub(1, 4) == "mem-" then
    for i, e in ipairs(flatMemoryEntries()) do
      if "mem-" .. tostring(e.key) == k then
        P.memSel = i
        P.memSelFromKeys = false -- mouse-driven: no scroll reveal on hover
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
  local models = sget(SK.models) or {}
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
    noctalia.state.set(SK.model, id)
    render()
  end
end

function onStop()
  noctalia.state.set(SK.stop, true)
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
  if newText == "" and (noctalia.nowMs() or 0) - P.lastOpenMs < 500 then
    noctalia.log("esper: draft cleared right after open (synthetic teardown event?)")
  end
  setInput(newText)
  -- the input is uncontrolled: typing stays render-free
end

function onSubmit(v)
  local text = v
  if type(text) == "table" then text = text.value end
  if type(text) ~= "string" or text == "" then text = P.inputText end
  if type(text) == "string" then
    text = text:gsub("^%s+", ""):gsub("%s+$", "")
  end
  -- empty text still sends when attach chips ride along (a long paste staged
  -- as a file chip with nothing typed next to it)
  if type(text) ~= "string" or (text == "" and #P.chips == 0) then return end
  -- A2: the attach chips ride the send event to the service, then clear
  local chipSnapshot = {}
  for _, c in ipairs(P.chips) do table.insert(chipSnapshot, c) end
  setInput("")
  setChips({})
  P.inputKey = P.inputKey + 1
  P.atBottom = true
  P.scrollRev = P.scrollRev + 1
  noctalia.state.set(SK.send, { text = text, n = P.inputKey, chips = chipSnapshot })
  render()
end

function onChatScroll(offset, maxOffset)
  local o = tonumber(offset) or 0
  local m = tonumber(maxOffset) or 0
  local was = P.atBottom
  P.atBottom = (m == 0) or (o >= m - 2)
  -- edge-triggered at-top: grow the rendered window once per arrival at the top
  local atTop = m > 0 and o <= 2
  if atTop and not P.atTop then
    P.atTop = true
    local total = #(sget(SK.messages) or {})
    if P.chatWindow < total then
      P.chatWindow = math.min(total, P.chatWindow + CHAT_WINDOW_GROW)
      render()
    end
  elseif not atTop then
    P.atTop = false
  end
  if was ~= P.atBottom then render() end -- edge-triggered, not per scroll event
end

function onOpen()
  P.isOpen = true
  P.atBottom = true
  P.scrollRev = P.scrollRev + 1
  -- shell chrome settings are read once per open (not live), matching the
  -- notes plugin: close-button visibility and the corner radius scale
  P.closeButton = noctalia.getSetting("shell.show_close_buttons") ~= false
  local s = tonumber(noctalia.getSetting("shell.corner_radius_scale")) or 1.0
  P.cornerRadiusScale = math.max(0, s)
  noctalia.state.set(SK.refresh_models, true)
  -- the panel can reopen straight into the history view; the state key is
  -- cheap and idempotent
  noctalia.state.set(SK.refresh_conversations, true)
  -- notifications that fired while the panel was closed are now seen (widget)
  noctalia.state.set(SK.notices_seen, true)
  -- the service toasts terminal turn ends only while the panel is closed
  noctalia.state.set(SK.panel_open, true)
  -- draft re-seed on every open: the panel VM survives close/reopen, so the
  -- top-level restore ran only at plugin load, and the uncontrolled input
  -- only takes its value when its control is created. Re-read the persisted
  -- draft and heal drift in both directions (it is the source of truth),
  -- then force a re-create via a fresh key so value + focus re-apply
  local persisted = sget(SK.draft)
  local pText, pChips = "", {}
  if type(persisted) == "table" then
    if type(persisted.text) == "string" then pText = persisted.text end
    if type(persisted.chips) == "table" then pChips = persisted.chips end
  elseif type(persisted) == "string" then
    pText = persisted
  end
  if (pText ~= "" or #pChips > 0) and (pText ~= P.inputText or pChips ~= P.chips) then
    setDraft(pText, pChips)
  elseif pText == "" and #pChips == 0 and (P.inputText ~= "" or #P.chips > 0) then
    setDraft(P.inputText, P.chips) -- heal the opposite drift: publish the VM copy back
  end
  P.inputKey = P.inputKey + 1 -- rebuild the input node with the re-seeded value + focus = true
  P.lastOpenMs = noctalia.nowMs() or 0
  render()
end

function onClose()
  P.isOpen = false
  P.jumpPending = false -- an unwatched turn end never jumps on reopen; reopen sticks to the bottom
  noctalia.state.set(SK.panel_open, false)
end

-- called every animation frame while panel.setNeedsFrameTick(true); one render
-- per SPIN_STEP_MS while busy — the tick only decides WHEN to re-render, all
-- animation state is derived from noctalia.nowMs() inside render()
local spinnerAccum = 0
function onFrameTick(deltaMs)
  -- a running segment flip re-renders every frame (before the status gate, so
  -- an idle flip animates too); once it expires, clear it and render the final
  -- clean single view once
  if P.viewFlip then
    if (noctalia.nowMs() or 0) - P.viewFlip.startedAt >= VIEW_FLIP_MS then P.viewFlip = nil end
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
  if P.attachNotice and (noctalia.nowMs() or 0) > P.attachNotice.untilMs then
    P.attachNotice = nil
    render()
    return
  end
  -- A4 debounce: when the deadline passes, fire the daemon-side history search
  -- (the tick condition keeps this callback coming back until then)
  if P.histSearchPending then
    if (noctalia.nowMs() or 0) >= P.histSearchPending.at then
      local q = P.histSearchPending.q
      P.histSearchPending = nil
      runHistorySearch(q) -- renders from its own callback
    end
    return
  end
  -- an in-flight portal pick polls its daemon-side result here (the shell caps
  -- any one HTTP request at 30s, so the pick itself is async)
  if P.pickPoll then
    pollPortalPick(noctalia.nowMs() or 0)
    return
  end
  local status = sget(SK.status) or "idle"
  -- memo catch-up progresses even while idle, so a cold open with a large
  -- history converges instead of stalling at the status gate; the C2 approval
  -- banner pulse also needs frames while idle
  local proposalPending = type(sget(SK.tool_proposal)) == "table"
  -- "recording" stays out of the gate: the strip's elapsed-seconds counter is
  -- computed at render time, so without periodic frames it would stick at 0s
  -- for the whole recording (nothing else re-renders mid-recording)
  if (status == "idle" or status == "error" or status == "listening") and not P.memoPending and not proposalPending then return end
  spinnerAccum = spinnerAccum + (tonumber(deltaMs) or 16)
  if spinnerAccum >= SPIN_STEP_MS then
    spinnerAccum = 0
    render()
  end
end

function onConfigChanged()
  render()
end

swatch("messages", SK.messages, function() render() end)
swatch("ctx", SK.ctx, function() render() end)
-- status transitions also drive the elapsed/rate counters in the status strip
local prevStatus = "idle"
swatch("status", SK.status, function()
  local status = sget(SK.status) or "idle"
  if status ~= prevStatus then
    if status ~= "idle" and status ~= "error" then P.statusSince = os.time() else P.statusSince = nil end
    if prevStatus == "streaming" then P.rateChars, P.rateCharsAt, P.rateCharsN = nil, nil, nil end -- new stream: reset the rate samples
    -- generation ended (reply finished, user stop, or failure): the service
    -- publishes the final message BEFORE the status, so by this delivery the
    -- messages cache holds it. Arm the one-shot jump only while the user can
    -- see the chat - a jump armed on another view or a closed panel would fire
    -- stale on the next chat render.
    if (prevStatus == "thinking" or prevStatus == "streaming")
      and (status == "idle" or status == "error")
      and P.isOpen
      and not P.showHistory and not P.showMemory and not P.showProviders then
      P.jumpPending = true
    end
    -- a fresh turn re-arms bottom-following exactly like onSubmit (the reveal
    -- itself fires onScroll, so atBottom tracks the jump; this re-arm is for
    -- turns that start without the panel - headless input, voice) and
    -- supersedes any jump the previous turn left unconsumed
    if (status == "thinking" or status == "streaming")
      and (prevStatus == "idle" or prevStatus == "error") then
      P.jumpPending = false
      P.atBottom = true
      P.scrollRev = P.scrollRev + 1
    end
    prevStatus = status
  end
  render()
end)
swatch("stream", SK.stream, function() render() end)
swatch("reasoning", SK.reasoning, function() render() end)
swatch("current_tool", SK.current_tool, function() render() end)
swatch("conversations", SK.conversations, function() render() end)
swatch("memory", SK.memory, function() render() end)
swatch("recording", SK.recording, function() render() end)
swatch("stt_live", SK.stt_live, function() render() end)
swatch("stt_live_session", SK.stt_live_session, function() render() end)
swatch("stt_live_phase", SK.stt_live_phase, function() render() end)
-- a finished live-mic transcript lands here: put it in the input box for editing
swatch("stt_input", SK.stt_input, function(v)
  if type(v) == "string" and v ~= "" then
    setInput(v)
    P.inputKey = P.inputKey + 1 -- rebuild the input node with the new text
    noctalia.state.set(SK.stt_input, "") -- consume the payload
    render()
  end
end)
swatch("providers", SK.providers, function() render() end)
swatch("tools", SK.tools, function() render() end)
-- the service republishes this after every manifest scan (start, Refresh)
swatch("tools_user", SK.tools_user, function() render() end)
swatch("tts_prefs", SK.tts_prefs, function() render() end)
swatch("reasoning_effort", SK.reasoning_effort, function() render() end)
swatch("effort_learned", SK.effort_learned, function() render() end)
swatch("model", SK.model, function() render() end)
swatch("voice_list", SK.voice_list, function() render() end)
swatch("tool_proposal", SK.tool_proposal, function() render() end)
swatch("stream_stats", SK.stream_stats, function() render() end)
-- service-published loopback daemon verdict (drives the status-strip health dot)
swatch("daemon", SK.daemon, function() render() end)

swatch("models", SK.models, function() render() end)
-- read-only keys without a prior watch, now cached via swatch: draft (written
-- by the panel itself per keystroke; own sets loop back, so the cache stays
-- fresh - no render on draft, onInputChange already renders), and the three
-- settings-view scan reports
swatch("draft", SK.draft)
swatch("mcp_servers", SK.mcp_servers, function() render() end)
swatch("skills", SK.skills, function() render() end)
swatch("mcp_status", SK.mcp_status, function() render() end)

-- prime the cache at load (the load chunk is not budget-metered): one real get
-- per key render reads, so the first render after open never pays the big
-- parses inside a 25ms callback
for _, key in ipairs({
  SK.messages, SK.ctx, SK.status, SK.stream, SK.reasoning, SK.current_tool,
  SK.conversations, SK.memory, SK.recording, SK.stt_live, SK.stt_live_session,
  SK.stt_live_phase, SK.stt_input, SK.providers, SK.tools, SK.tools_user,
  SK.tts_prefs, SK.reasoning_effort, SK.effort_learned, SK.model, SK.models,
  SK.voice_list, SK.tool_proposal, SK.stream_stats, SK.daemon, SK.draft,
  SK.mcp_servers, SK.skills, SK.mcp_status,
}) do
  sget(key)
end

-- the verdict the banner buttons write; the service pops the entry from
-- tool_proposal once it has recorded it, so a stale press finds nothing
local function answerProposal(approve)
  local proposal = sget(SK.tool_proposal)
  if type(proposal) == "table" and type(proposal.id) == "string" then
    noctalia.state.set(SK.tool_approve, { id = proposal.id, approve = approve })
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
  -- arrows: at plugin_api 57 (Esper's floor since 1.86.0) held keys deliver
  -- repeated = true; a repeat parks at the list end instead of wrapping, a
  -- discrete press wraps. repeated is nil on a host that filters repeats
  -- into press/release pairs (the pre-57 contract) - then every press is
  -- discrete + wrapping - the guards below cover both.
  -- The release (real or synthetic on panel close) needs no cleanup - there
  -- is no manual repeat state.
  if c == "up" or c == "down" then
    if pressed ~= "true" and pressed ~= true then return end
    local step = c == "down" and 1 or -1
    local wrap = repeated ~= "true" and repeated ~= true
    if P.showHistory then
      if moveHistSel(step, wrap) then render() end
    elseif P.showMemory then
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
    if P.showHistory then
      if P.histSel ~= nil then
        local sel = flatHistoryConvs()[P.histSel]
        if sel then loadConversation(sel.id) end
      end
    elseif P.showMemory then
      -- memory view: Enter commits an open inline edit, otherwise starts
      -- editing the selected memory chip
      if P.memEditKey ~= nil then
        submitMemEdit()
      elseif P.memSel ~= nil then
        local sel = flatMemoryEntries()[P.memSel]
        if sel then startMemEdit(sel) end
      end
    elseif not P.showProviders then
      onSubmit() -- chat view: same path as the send button (empty draft no-ops)
    end
  elseif c == "delete" then
    -- history view only: delete the highlighted chip through the same
    -- delete_conv path as the trash button; native held-key repeats are
    -- ignored so a held Delete cannot chain-delete chips
    if repeated == "true" or repeated == true then return end
    if P.showHistory and P.histSel ~= nil then
      local sel = flatHistoryConvs()[P.histSel]
      if sel then
        noctalia.state.set(SK.delete_conv, tostring(sel.id))
      end
    end
  elseif c == "ctrl+t" then
    P.showHistory = false; P.showMemory = false; P.showProviders = false
    noctalia.state.set(SK.new_chat, true)
    render()
  elseif c == "ctrl+r" then
    local active = sget(SK.recording) == true or sget(SK.stt_live_session) == true
    noctalia.state.set(SK.record, active and "stop" or "start")
  elseif c == "ctrl+l" then
    P.inputKey = P.inputKey + 1 -- rebuild the input node with focus = true
    render()
  elseif c == "ctrl+up" then
    local msgs = sget(SK.messages) or {}
    for i = #msgs, 1, -1 do
      local m = msgs[i]
      if type(m) == "table" and m.role == "user" and type(m.content) == "string" and m.content ~= "" then
        setInput(type(m.display) == "string" and m.display or m.content)
        P.inputKey = P.inputKey + 1
        render()
        return
      end
    end
  elseif c == "ctrl+v" then
    -- captured chords arrive INSTEAD of the native input paste and never
    -- fall through, so every view implements its own paste branch: an open
    -- edit field (provider key / memory edit) takes plain text, the chat
    -- view smart-pastes into the composer, other views ignore the chord
    if P.editingKeyFor ~= nil then
      pasteTextIntoDraft(function(pasted)
        P.keyDraft = P.keyDraft .. pasted
        P.keyDraftKey = P.keyDraftKey + 1
        render()
      end)
    elseif P.memEditKey ~= nil then
      pasteTextIntoDraft(function(pasted)
        P.memEditDraft = P.memEditDraft .. pasted
        P.memEditInputKey = P.memEditInputKey + 1
        render()
      end)
    elseif not P.showHistory and not P.showMemory and not P.showProviders then
      smartPaste()
    end
  elseif c == "ctrl+p" then
    -- same affordance as the per-message Speak button, aimed at the latest
    -- reply; pressing again while speaking stops playback
    if sget(SK.status) == "speaking" then
      noctalia.state.set(SK.stop, true)
    else
      local msgs = sget(SK.messages) or {}
      for i = #msgs, 1, -1 do
        local m = msgs[i]
        -- notices are display-only and never spoken; tool-call-only rounds
        -- have empty content and fall through the %S check
        if type(m) == "table" and m.role == "assistant" and m.notice ~= true and type(m.content) == "string" and m.content:match("%S") then
          noctalia.state.set(SK.speak, m.content)
          return
        end
      end
    end
  elseif c == "ctrl+return" or c == "ctrl+kp_enter" then
    -- approve the pending proposal from the keyboard; native held-key
    -- repeats are ignored so one press casts one verdict
    if repeated == "true" or repeated == true then return end
    if not P.showHistory and not P.showMemory and not P.showProviders then answerProposal(true) end
  elseif c == "ctrl+q" then
    -- reject the pending proposal (the Reject button's state write)
    if repeated == "true" or repeated == true then return end
    if not P.showHistory and not P.showMemory and not P.showProviders then answerProposal(false) end
  end
end

-- ===== Extracted view modules (panel_*.luau) =====
-- Attach every remaining top-level local (tokens, primitives, helpers) to P,
-- then require the view factories with (noctalia, P). Module bodies read P.*
-- at call time, so this order is safe. Exports this file still calls are
-- bound to the forward-declared locals above and mirrored into P for
-- cross-module calls.
P.ui = ui
P.normalizeToolPath = normalizeToolPath -- from the tools.luau probe above
P.PREFIX = PREFIX
P.SK = SK
P.EDGE = EDGE
P.GAP = GAP
P.GAP_NONE = GAP_NONE
P.INSET = INSET
P.CARD_PAD = CARD_PAD
P.GAP_MSG = GAP_MSG
P.GAP_LG = GAP_LG
P.SCROLL_H = SCROLL_H
P.SCROLL_V = SCROLL_V
P.R_CARD = R_CARD
P.R_SEG = R_SEG
P.R_HAIR = R_HAIR
P.BORDER_W = BORDER_W
P.C = C
P.T_CAP = T_CAP
P.T_BODY = T_BODY
P.T_TITLE = T_TITLE
P.T_BRAND = T_BRAND
P.T_FONT = T_FONT
P.G_SM = G_SM
P.G_MD = G_MD
P.G_LG = G_LG
P.G_XL = G_XL
P.AVATAR = AVATAR
P.R_AVATAR = R_AVATAR
P.G_AVATAR = G_AVATAR
P.SPIN_STEP_MS = SPIN_STEP_MS
P.BLINK_MS = BLINK_MS
P.STREAM_PREVIEW_MAX_CHARS = STREAM_PREVIEW_MAX_CHARS
P.PULSE_MS = PULSE_MS
P.COPY_FLASH_MS = COPY_FLASH_MS
P.VIEW_FLIP_MS = VIEW_FLIP_MS
P.PULSE_PERIOD_MS = PULSE_PERIOD_MS
P.PULSE_ALPHA_BASE = PULSE_ALPHA_BASE
P.PULSE_ALPHA_AMP = PULSE_ALPHA_AMP
P.W_INNER = W_INNER
P.W_VIEW = W_VIEW
P.W_CONTENT = W_CONTENT
P.W_CARD = W_CARD
P.W_DESC = W_DESC
P.W_EMPTY = W_EMPTY
P.W_STATUS = W_STATUS
P.DIV_W = DIV_W
P.DIV_H = DIV_H
P.ROW_PAD = ROW_PAD
P.STATUS_H = STATUS_H
P.CHIP_CHAR_W = CHIP_CHAR_W
P.CHIP_FIXED_LINK = CHIP_FIXED_LINK
P.CHIP_FIXED_FILE = CHIP_FIXED_FILE
P.userName = userName
P.draftState = draftState
P.setDraft = setDraft
P.setInput = setInput
P.setChips = setChips
P.showAttachNotice = showAttachNotice
P.TR = TR
P.tr = tr
P.MSG_MEMO_MAX = MSG_MEMO_MAX
P.CARD_MEMO_MAX = CARD_MEMO_MAX
P.CARD_BUILD_PER_RENDER = CARD_BUILD_PER_RENDER
P.currentViewId = currentViewId
P.viewIndex = viewIndex
P.ALT_VIEW_FLAGS = ALT_VIEW_FLAGS
P.VIEW_FLAG_SETTERS = VIEW_FLAG_SETTERS
P.flipView = flipView
P.defs = defs
P.PROVIDER_DEFS = PROVIDER_DEFS
P.TOOL_DEFS = TOOL_DEFS
P.truncUtf8 = truncUtf8
P.textrender = textrender
P.stripEmotionTags = stripEmotionTags
P.card = card
P.hint = hint
P.iconBtn = iconBtn
P.avatarChip = avatarChip
P.settingRow = settingRow
P.sectionHeader = sectionHeader
P.sectionBody = sectionBody
P.segDivider = segDivider
P.segBtn = segBtn
P.scrollProps = scrollProps
P.copyFlash = copyFlash
P.flashCopy = flashCopy
P.copyText = copyText
P.copyMessage = copyMessage
P.openUrl = openUrl
P.openFile = openFile
P.basename = basename
P.fmtSize = fmtSize
P.fmtTok = fmtTok
P.CTX_PART_LABELS = CTX_PART_LABELS
P.visionOk = visionOk
P.relTime = relTime
P.dayKey = dayKey
P.spinnerAccum = spinnerAccum
P.prevStatus = prevStatus
P.answerProposal = answerProposal

-- Budget-guard every shell-called entry point (safe.luau): render included, so
-- the onClick-driven re-renders are covered too. P.render below picks up the
-- wrapped render.
render = safe.guard("render", render)
onOpen = safe.guard("onOpen", onOpen)
onClose = safe.guard("onClose", onClose)
onFrameTick = safe.guard("onFrameTick", onFrameTick)
onConfigChanged = safe.guard("onConfigChanged", onConfigChanged)
onKey = safe.guard("onKey", onKey)
onSubmit = safe.guard("onSubmit", onSubmit)
onInputChange = safe.guard("onInputChange", onInputChange)
onStop = safe.guard("onStop", onStop)
onModelChange = safe.guard("onModelChange", onModelChange)
onCardHover = safe.guard("onCardHover", onCardHover)
onChatScroll = safe.guard("onChatScroll", onChatScroll)

local panelHistory = require("./panel_history.luau")(noctalia, P)
local panelMemory = require("./panel_memory.luau")(noctalia, P)
panelAttachments = require("./panel_attachments.luau")(noctalia, P)
local panelSettings = require("./panel_settings.luau")(noctalia, P)

P.effortSelect = panelSettings.effortSelect
P.getProviders = panelSettings.getProviders
P.getTools = panelSettings.getTools
P.moveProvider = panelSettings.moveProvider
P.renderProviders = panelSettings.renderProviders
P.sendProviders = panelSettings.sendProviders
P.setDeepFetch = panelSettings.setDeepFetch
P.setProviderEnabled = panelSettings.setProviderEnabled
P.setProviderKey = panelSettings.setProviderKey
P.setToolEnabled = panelSettings.setToolEnabled
P.userToolsDir = panelSettings.userToolsDir
P.dayGroups = panelHistory.dayGroups
P.emptyGreeting = panelHistory.emptyGreeting
P.flatHistoryConvs = panelHistory.flatHistoryConvs
P.histConvs = panelHistory.histConvs
P.loadConversation = panelHistory.loadConversation
P.moveHistSel = panelHistory.moveHistSel
P.renderHistory = panelHistory.renderHistory
P.runHistorySearch = panelHistory.runHistorySearch
P.visibleHistConvs = panelHistory.visibleHistConvs
P.flatMemoryEntries = panelMemory.flatMemoryEntries
P.memoryGroups = panelMemory.memoryGroups
P.moveMemSel = panelMemory.moveMemSel
P.renderMemory = panelMemory.renderMemory
P.startMemEdit = panelMemory.startMemEdit
P.submitMemEdit = panelMemory.submitMemEdit
P.addChip = panelAttachments.addChip
P.attachFilePath = panelAttachments.attachFilePath
P.attachmentsStagingDir = panelAttachments.attachmentsStagingDir
P.chipImageCount = panelAttachments.chipImageCount
P.fsReq = panelAttachments.fsReq
P.imageMimeFor = panelAttachments.imageMimeFor
P.openSystemPicker = panelAttachments.openSystemPicker
P.pasteClipboardImage = panelAttachments.pasteClipboardImage
P.pasteClipboardText = panelAttachments.pasteClipboardText
P.pasteTextAsFile = panelAttachments.pasteTextAsFile
P.pasteTextIntoDraft = panelAttachments.pasteTextIntoDraft
P.pollPortalPick = panelAttachments.pollPortalPick
P.readPasteFile = panelAttachments.readPasteFile
P.relayPaste = panelAttachments.relayPaste
P.removeChipAt = panelAttachments.removeChipAt
P.smartPaste = panelAttachments.smartPaste
emptyGreeting = panelHistory.emptyGreeting
flatHistoryConvs = panelHistory.flatHistoryConvs
loadConversation = panelHistory.loadConversation
moveHistSel = panelHistory.moveHistSel
renderHistory = panelHistory.renderHistory
runHistorySearch = panelHistory.runHistorySearch
flatMemoryEntries = panelMemory.flatMemoryEntries
moveMemSel = panelMemory.moveMemSel
renderMemory = panelMemory.renderMemory
startMemEdit = panelMemory.startMemEdit
submitMemEdit = panelMemory.submitMemEdit
openSystemPicker = panelAttachments.openSystemPicker
pasteTextIntoDraft = panelAttachments.pasteTextIntoDraft
pollPortalPick = panelAttachments.pollPortalPick
removeChipAt = panelAttachments.removeChipAt
smartPaste = panelAttachments.smartPaste
effortSelect = panelSettings.effortSelect
renderProviders = panelSettings.renderProviders
P.render = render
