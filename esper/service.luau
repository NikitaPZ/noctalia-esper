--!nonstrict

local PREFIX = "esper." -- kept only for the dynamic publishStreamThrottled key
-- endpoint and model ids come from settings (defaults = Mistral, defs.PROVIDER)
local MAX_TURNS_DEFAULT = 6
local RECORD_MAX_SECONDS = 60
-- limits shared with the other modules live in defs.luau (aliased below, right
-- after the defs require): WEB_TIMEOUT_SECONDS, TOOL_HISTORY_MAX, FETCH_URL_MAX,
-- SEARCH_QUERY_MAX, MEMORY_KEY_MAX, CONV_TITLE_MAX, ...


local M = {
  conversation = {},
  busy = false,
  passQueued = false, -- a chatPass arrived while one was in flight; re-fire at turn end
  turns = 0,
  streamBuf = "",
  reasoningBuf = "",
  -- the round's chain-of-thought, held across a silent non-streamed retry (see
  -- chatPass) so the panel keeps showing it and the retry's reply can carry it
  reasoningCarry = "",
  ctxFixed = nil, -- per-request cache of the prompt/tool-schema token halves (publishCtx)
  efforts = {}, -- [modelId] = effort value, persisted per model in effort.json
  effortUnsupported = {}, -- [modelId] = { [effortValue] = true }, learned from 400s
  effortRetries = 0, -- bounded effort-correction retries per turn (see EFFORT_RETRY_MAX)
  streamTools = {},
  streamLines = 0,
  apiError = nil,
  errHarvestTried = false, -- one-shot non-stream replay already harvested a blind streaming 4xx body this pass
  finishReason = nil, -- finish_reason of the last chunk, for empty-response diagnostics
  nonStreamTried = false, -- one non-streamed retry per pass (reasoning-only stops)
  nonStreamRetry = false, -- set when the next chatPass should use stream=false
  active = {},
  searchCache = {},
  failCache = {},
  semCache = {},
  providers = nil,
  providersLastPublished = nil,
  tools = nil,
  toolsLastPublished = nil,
  -- loopback daemon availability, published for the panel's status-strip dot;
  -- "unknown" until the boot probe answers (see probeDaemon)
  daemon = { status = "unknown", version = "" },
  daemonLastPublished = nil, -- encoded echo guard, same shape as toolsLastPublished
  -- loopback relay endpoint + auth, VM-ONLY: never part of the publishDaemon
  -- payload (the panel only ever sees { status, version }). Stashed by the probe
  -- on a live/stale/protocol verdict, cleared on every rung below that.
  daemonPort = nil,
  daemonToken = nil,
  daemonKeysLast = nil, -- encoded echo guard for the /keys/set POST (the daemon owns keys.json)
  memory = {},
  conversations = {},
  activeConvId = nil, -- id of the archived conversation currently loaded, if any
  pendingProposals = {}, -- ordered queue of tool proposals awaiting panel approval
  toolBatch = nil, -- pending tool round { pending = {tc.id -> tc}, startedAt } for the update() watchdog
  prepping = false, -- a submit is pre-processing attachment chips (not yet busy)
  preppingSince = 0, -- os.time() when prepping was set (update() watchdog)
  reqSeq = 0, -- per-VM counter for esper-req-*.tmp request-compose temp files
  notifyTurnCount = 0, -- desktop notifications sent this turn (B4 rate cap)
  noticesUnseen = 0, -- notifications delivered while no panel was open (widget dot)
  remindersPollBusy = false, -- one /reminders/due poll in flight at a time (stage 6c)
  eventsHandle = nil, -- the /events SSE subscription handle, nil when not subscribed
  -- P1-3: true while a scan has found a symlink in the workspace pointing
  -- outside it; tools.luau normalizePath then demands approval for workspace
  -- writes. In-memory only: the first tick after load re-establishes trust.
  workspaceUnsafe = false,
}

-- plugin UI strings live in translations/en.json (sections "panel"/"service");
-- the shell only resolves label_key/description_key itself, so the plugin
-- loads the file for its own strings, with the English literal as fallback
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
local function tr(section, key, fallback)
  local s = TR[section]
  if type(s) == "table" and type(s[key]) == "string" then return s[key] end
  return fallback
end

-- ===== modules =====
-- each module is a factory receiving (noctalia, D); D.M/D.PREFIX/D.defs are set
-- before the requires below, D.<fn> fields for entry functions are assigned
-- further down (before any watcher can fire), so modules can call back safely.
local defs = require("./defs.luau")
local SK = require("./state_keys.luau") -- pure-data key registry, also pinned by the corpus
local pure = require("./pure.luau")(noctalia, defs) -- corpus-covered helpers (see tests/run_tests.luau)
-- shared limits (single source of truth in defs.luau, also used by web/tools/memory/voice)
local WEB_TIMEOUT_SECONDS = defs.WEB_TIMEOUT_SECONDS
local WEB_FETCH_TIMEOUT_SECONDS = defs.WEB_FETCH_TIMEOUT_SECONDS
local DEEP_FETCH_TIMEOUT_SECONDS = defs.DEEP_FETCH_TIMEOUT_SECONDS
local TOOL_ROUND_TIMEOUT_SECONDS = defs.TOOL_ROUND_TIMEOUT_SECONDS
local toolRoundExpired = defs.toolRoundExpired
local CHAT_IDLE_TIMEOUT_SECONDS = defs.CHAT_IDLE_TIMEOUT_SECONDS
local CHAT_TOTAL_TIMEOUT_SECONDS = defs.CHAT_TOTAL_TIMEOUT_SECONDS
local TOOL_HISTORY_MAX = defs.TOOL_HISTORY_MAX
local FETCH_URL_MAX = defs.FETCH_URL_MAX
local SEARCH_QUERY_MAX = defs.SEARCH_QUERY_MAX
local MEMORY_KEY_MAX = defs.MEMORY_KEY_MAX
local CONV_TITLE_MAX = defs.CONV_TITLE_MAX
local truncUtf8 = defs.truncUtf8
local D = { noctalia = noctalia, M = M, PREFIX = PREFIX, defs = defs, SK = SK }
-- throttled-task registry for update(): required first so every module below
-- registers its own tick tasks at factory time through D.tick (the task fns
-- run at tick time, so their D.* forwarders may still be unassigned here)
local tick = require("./tick.luau")(noctalia, D)
D.tick = tick
-- the ONE CPU-budget guard: every watch/lifecycle callback below rides it
-- (see safe.luau - a caught budget kill retries with the budget disarmed,
-- and no error ever escapes to the shell's auto-disable counter)
local safe = require("./safe.luau")(noctalia)
D.safe = safe
local store = require("./store.luau")(noctalia, D)
D.store = store
-- shared loopback-relay POST helper for the utility call sites (fs/compose/
-- clipboard/portal); gets the port/token handed over at the probe rungs below
local relay = require("./relay.luau")(noctalia, D)
D.relay = relay
local web = require("./web.luau")(noctalia, D)
-- voice.luau (stage 4a) needs web's handle to ask whether the relay is live
-- (web.daemonRelayReady) before committing a TTS session or a voice call to the
-- daemon; the port/token themselves stay on M, never on D
D.web = web
local memory = require("./memory.luau")(noctalia, D)
local toolsMod = require("./tools.luau")(noctalia, D)
-- user_tools runs manifests through the SAME fixed-argv pipeline; hand it the
-- tools module instead of a second factory instance
D.tools = toolsMod
local userTools = require("./user_tools.luau")(noctalia, D)
-- skills.luau owns the phase-3 skill roster: builtin <pluginDir>/skills.d/*.md
-- (fixed names, read VM-side) + user <userConfigDir>/skills/*.md (listed via
-- the daemon), the skill_load tool run and the system-prompt index
local skills = require("./skills.luau")(noctalia, D)
-- mcp.luau owns the MCP client: scan/publish/run ride the daemon's /mcp/call
-- (PROTOCOL 16); the probe hands it the loopback transport like web/store/relay
local mcpTools = require("./mcp.luau")(noctalia, D)
D.mcp = mcpTools
local voice = require("./voice.luau")(noctalia, D)
-- daemon.luau owns the probe/install/transport-hand-off cluster, proposals.luau
-- the approval queue (extracted from this file); the locals the rest of this
-- file calls are bound in the entry-function block below, before any watcher
-- can fire, and the modules' own cross-module calls ride D.* forwarders
local daemonMod = require("./daemon.luau")(noctalia, D)
local proposalsMod = require("./proposals.luau")(noctalia, D)
local notifyMod = require("./notify.luau")(noctalia, D)
local effortMod = require("./effort.luau")(noctalia, D)
local attachmentsMod = require("./attachments.luau")(noctalia, D)
local fileWrite = toolsMod.fileWrite
local fileTools = toolsMod.fileTools

-- aliases so the rest of this file reads unchanged
local clampVolumeDb = defs.clampTtsVolumeDb
local clampExpressiveness = defs.clampTtsExpressiveness
local cloneVoice = voice.cloneVoice
local defaultTtsPrefs = voice.defaultTtsPrefs
local deleteVoice = voice.deleteVoice
local killRecorder = voice.killRecorder
local killTtsPlayer = voice.killTtsPlayer
local loadTtsPrefs = voice.loadTtsPrefs
local publishTtsPrefs = voice.publishTtsPrefs
local saveTtsPrefs = voice.saveTtsPrefs
local pickVoiceFile = voice.pickVoiceFile
local scanVoices = voice.scanVoices
local speakText = voice.speakText
local streamTtsFeed = voice.streamTtsFeed
local streamTtsFinish = voice.streamTtsFinish
local abortStreamTts = voice.abortStreamTts
local startRecording = voice.startRecording
local stopRecording = voice.stopRecording
local startLiveSTT = voice.startLiveSTT
local stopLiveSTT = voice.stopLiveSTT
local deliverLiveTranscript = voice.deliverLiveTranscript
local ttsAutoOn = voice.ttsAutoOn
local addMessage = memory.addMessage
local addNotice = memory.addNotice
local archiveCurrent = memory.archiveCurrent
local deleteConversation = memory.deleteConversation
local loadConversation = memory.loadConversation
local loadConversations = memory.loadConversations
local conversationsDir = memory.conversationsDir
local loadHistory = memory.loadHistory
local loadMemory = memory.loadMemory
local memoryKeyIndex = memory.memoryKeyIndex
local memoryForget = memory.memoryForget
local memoryRecallSmart = memory.memoryRecallSmart
local memorySave = memory.memorySave
local memoryTopics = memory.memoryTopics
local publishConversations = memory.publishConversations
local publishMemory = memory.publishMemory
local saveConversations = memory.saveConversations
local saveHistory = memory.saveHistory
local loadReminders = memory.loadReminders
local reminderAdd = memory.reminderAdd
local reminderSweep = memory.reminderSweep
local pruneAttachments = memory.pruneAttachments
local attachmentsDirFor = memory.attachmentsDirFor
local attachmentsRoot = memory.attachmentsRoot
local sweepAttachments = memory.sweepAttachments
local isPublicWebUrl = web.isPublicWebUrl
local loadProviders = web.loadProviders
local loadSemCache = web.loadSemCache
local publishProviders = web.publishProviders
local saveProviders = web.saveProviders
local searchDispatch = web.searchDispatch
local setCurrentTool = web.setCurrentTool
local trackCall = web.trackCall
local webFetch = web.webFetch
local wikiSearch = web.wikiSearch
local runShellCmd = toolsMod.runShellCmd
local toolListDir = toolsMod.toolListDir
local toolReadFile = toolsMod.toolReadFile
local validateRunCmd = toolsMod.validateRunCmd
local sysTools = toolsMod.sysTools
local untrustedWrap = toolsMod.untrustedWrap
local normalizeToolPath = toolsMod.normalizeToolPath
local normalizeToolArguments = pure.normalizeToolArguments
local sanitizeForApi = pure.sanitizeForApi
local buildMarkdown = pure.buildMarkdown
local userDisplayOf = pure.userDisplayOf
local MEMORY_TOOLS = defs.MEMORY_TOOLS
local SYSTEM_TOOLS = defs.SYSTEM_TOOLS
local SKILL_TOOLS = defs.SKILL_TOOLS
local TOOLS = defs.TOOLS
local TOOL_IDS = defs.TOOL_IDS
local WORKSPACE_DEFAULT = defs.WORKSPACE_DEFAULT

-- ===== Tool toggles (edited in the panel, persisted in tools.json) =====

local TOOLS_FILE = "tools.json"

local function defaultTools()
  local enabled = {}
  for _, id in ipairs(TOOL_IDS) do enabled[id] = true end
  return { enabled = enabled }
end

local function publishTools()
  if type(M.tools) ~= "table" then return end
  local copy = {}
  for k, v in pairs(M.tools.enabled) do copy[k] = v end
  M.toolsLastPublished = noctalia.json.encode(copy)
  noctalia.state.set(SK.tools, copy)
end

local function saveTools()
  local dir = noctalia.pluginDataDir()
  if type(dir) ~= "string" or dir == "" or type(M.tools) ~= "table" then return end
  noctalia.writeFile(dir .. "/" .. TOOLS_FILE, noctalia.json.encode(M.tools) or "{}")
end

local function loadTools()
  M.tools = defaultTools()
  local dir = noctalia.pluginDataDir()
  if type(dir) == "string" and dir ~= "" then
    local raw = noctalia.readFile(dir .. "/" .. TOOLS_FILE)
    local data = type(raw) == "string" and noctalia.json.decode(raw) or nil
    if type(data) == "table" and type(data.enabled) == "table" then
      -- tools.json wins; fall back to the legacy tool_* settings for anything missing
      for _, id in ipairs(TOOL_IDS) do
        if data.enabled[id] == nil then
          data.enabled[id] = noctalia.getConfig("tool_" .. id) ~= false
        end
      end
      M.tools = { enabled = data.enabled }
    end
  end
  publishTools()
end

-- ===== User-defined manifest tools =====
-- ONE scan path for both plugin start and the panel's Refresh button (the
-- tools_rescan nonce watch): scan the manifest dir, merge/prune the enabled
-- map, persist+publish the toggles, publish the panel-facing scan result.
local function syncUserToolToggles()
  local known = {}
  for _, id in ipairs(TOOL_IDS) do known[id] = true end
  for _, id in ipairs(userTools.ids()) do known[id] = true end
  for _, id in ipairs(mcpTools.ids()) do known[id] = true end
  -- skill names ride the SAME toggle map (phase 3: per-skill toggles reuse
  -- the tools machinery verbatim)
  for _, id in ipairs(skills.ids()) do known[id] = true end
  local current = type(M.tools) == "table" and type(M.tools.enabled) == "table" and M.tools.enabled or {}
  local enabled = {}
  -- new ids default to on (unless the user already turned the id off) and ids
  -- that no longer exist are PRUNED: otherwise tools.json accumulates toggles
  -- for manifests that are gone
  for id in pairs(known) do enabled[id] = current[id] ~= false end
  M.tools = { enabled = enabled }
  saveTools()
  publishTools()
end

local function scanUserTools()
  userTools.scan(function(result)
    M.userTools = result
    syncUserToolToggles()
    userTools.publish(result)
    noctalia.log("esper: user tools: " .. tostring(result.count) .. " loaded, " .. tostring(#result.errors) .. " invalid")
  end)
end

-- Skills scan (phase 3): ONE scan path for plugin start, the probe's live rung
-- (D.scanSkills from daemon.luau) and the panel's Refresh nonce below (the
-- tools_rescan watch), exactly like the manifest tools.
local function scanSkills()
  skills.scan(function(result)
    M.skills = result
    syncUserToolToggles()
    skills.publish(result)
    noctalia.log("esper: skills: " .. tostring(result.count) .. " loaded, " .. tostring(#result.errors) .. " invalid")
  end)
end

-- One-time rename-away (1.77.0): user-authored config moved from
-- <pluginDataDir>/{tools,skills,mcp} to <userConfigDir>/{tools,skills,mcp}.
-- The VM is unsandboxed, so renameFile works across both roots and preserves
-- modes (servers.json may carry tokens - it must stay 0600, which the daemon
-- enforces on the config-dir copy). rename(2) fails across filesystems, so fall
-- back to copy+remove per entry. Anything already at the destination wins (the
-- legacy copy is left in place untouched). Small trees (<= 20 manifests,
-- <= 20 skills, one servers.json + cache), so the recursion stays inside the
-- callback budget.
local function migrateUserConfig()
  local dataDir = noctalia.pluginDataDir()
  local cfgDir = defs.userConfigDir(noctalia)
  if type(dataDir) ~= "string" or dataDir == "" or type(cfgDir) ~= "string" or cfgDir == "" then return end
  local function moveTree(src, dst)
    if noctalia.fileExists(dst) then return end
    if noctalia.renameFile(src, dst) then return end
    -- cross-device fallback: copy recursively, then drop the source
    local info = noctalia.fileInfo(src)
    if type(info) ~= "table" then return end
    if info.isDir then
      noctalia.mkdirAll(dst)
      local names = noctalia.listDir(src)
      if type(names) == "table" then
        for _, n in ipairs(names) do
          if n ~= "" and n:sub(1, 1) ~= "." then moveTree(src .. "/" .. n, dst .. "/" .. n) end
        end
      end
      noctalia.removeFile(src)
    else
      local raw = noctalia.readFile(src)
      if type(raw) == "string" then
        noctalia.writeFile(dst, raw)
        noctalia.removeFile(src)
      end
    end
  end
  for _, name in ipairs({ defs.USER_TOOLS_DIR_NAME, defs.SKILLS_DIR_NAME, defs.MCP_DIR_NAME }) do
    local src = dataDir .. "/" .. name
    local dst = cfgDir .. "/" .. name
    if not noctalia.fileExists(dst) and noctalia.fileExists(src) then
      noctalia.mkdirAll(cfgDir)
      moveTree(src, dst)
      noctalia.log("esper: migrated " .. src .. " -> " .. dst)
    end
  end
end

-- MCP scan (mcp/servers.json via the daemon's /mcp/call). Runs on the probe's
-- live rung (D.scanMcpTools from daemon.luau) and on the panel Refresh nonce,
-- never at boot before the probe: the protocol gate needs the probe's verdict.
local function scanMcpTools()
  mcpTools.scan(function(result)
    syncUserToolToggles()
    local note = ""
    if result.gate then note = note .. " gated: " .. result.gate end
    if result.configError then note = note .. " config: " .. result.configError end
    noctalia.log("esper: mcp: " .. tostring(result.count) .. " tools, " .. tostring(#result.errors) .. " errors" .. note)
  end)
end

-- extracted-module forward declarations, assigned in the entry-function block
-- below: daemon.luau owns the probe cluster, proposals.luau the approval
-- queue, notify.luau the notification seam + event handlers, effort.luau the
-- per-model reasoning effort, attachments.luau the chip pipeline
local probeDaemon
local refreshDaemon
local syncDaemonKeys
local daemonRelayReady
local subscribeDaemonEvents
local syncRemindersToDaemon
local pushProposal
local publishProposal
local approvalSettled -- assigned just before the tool_approve watch (needs chatPass)
local notifyFileWritten
local notifyUser
local notifyTurnDone
local onDaemonEventLine
local statFile
local prepareChips
local loadEffort
local saveEffort
local learnEffortRejection
local EFFORT_RETRY_MAX
local EFFORT_VALUES

local cancel -- forward declaration, defined below
local submit -- forward declaration, defined below
local generateTitle -- forward declaration, defined below (title completion)
-- C1 stream-stats tick task, registered with the other service tick tasks
-- near update() below; forward-declared so the per-pass reset can zero its stamp
local statsTask


-- str()/num() apply the default when the stored value is missing or has the wrong type.
local function cfg()
  local config = {}
  local function str(key, field, default)
    local v = noctalia.getConfig(key)
    if type(v) ~= "string" or v == "" then v = default end
    config[field] = v
  end
  local function num(key, field, default)
    config[field] = tonumber(noctalia.getConfig(key)) or default
  end
  -- connection: provider-agnostic since 1.70.0 - endpoint, auth scheme and
  -- every model id are settings whose defaults (defs.PROVIDER) are Mistral,
  -- so a stock install is unchanged. Field names on config are the contract
  -- downstream modules already use.
  local endpoint = noctalia.getConfig("api_endpoint")
  if type(endpoint) ~= "string" or endpoint == "" then endpoint = defs.PROVIDER.apiBase end
  config.endpoint = endpoint:gsub("/+$", "")
  str("api_key", "apiKey", "")
  str("api_key_scheme", "authScheme", "bearer")
  str("model", "model", defs.PROVIDER.chatModelDefault)
  str("title_model", "titleModel", defs.PROVIDER.titleModel)
  -- chat
  str("system_prompt", "systemPrompt", "")
  num("max_tool_turns", "maxToolTurns", MAX_TURNS_DEFAULT)
  -- file writes
  str("workspace_dir", "workspaceDir", fileWrite.WORKSPACE_DEFAULT)
  -- web search
  -- web search providers are configured from the panel (providers.json), not via settings
  str("embed_model", "embedModel", defs.PROVIDER.embedModel)
  -- text-to-speech (model/voice ids from settings; cog-view prefs in tts.json)
  local ttsPrefs = type(M.ttsPrefs) == "table" and M.ttsPrefs or defaultTtsPrefs()
  config.autoTts = ttsPrefs.auto == true
  str("tts_model", "ttsModel", defs.PROVIDER.ttsModel)
  str("tts_voice", "ttsVoiceDefault", defs.PROVIDER.ttsVoiceDefault)
  -- voice_extras (bool): off strips the Voxtral-only request fields, tags and
  -- the live-mic realtime route, so non-Voxtral providers don't reject them
  config.voiceExtras = noctalia.getConfig("voice_extras")
  if type(config.voiceExtras) ~= "boolean" then config.voiceExtras = defs.PROVIDER.voiceExtrasDefault end
  config.ttsVoice = ttsPrefs.voice
  if type(config.ttsVoice) ~= "string" or config.ttsVoice == "" then config.ttsVoice = config.ttsVoiceDefault end
  config.ttsVolumeDb = clampVolumeDb(ttsPrefs.volumeDb)
  local ex = clampExpressiveness(ttsPrefs.expressiveness)
  config.ttsExpressiveness = ex > 0 and ex or nil -- nil = omit the request field (provider default)
  -- speech-to-text (models from settings)
  str("stt_model", "sttModel", defs.PROVIDER.sttModel)
  str("stt_realtime_model", "sttRealtimeModel", defs.PROVIDER.sttRealtimeModel)
  str("stt_source", "sttSource", "")
  num("stt_gain_db", "sttGainDb", 0)
  str("stt_language", "sttLanguage", "")
  -- tools (from tools.json via the panel, not from settings). User-defined
  -- manifest tools are part of the same map, so their toggles survive too.
  local toolEnabled = {}
  local tenabled = type(M.tools) == "table" and type(M.tools.enabled) == "table" and M.tools.enabled or {}
  for _, id in ipairs(TOOL_IDS) do
    toolEnabled[id] = tenabled[id] ~= false
  end
  for _, id in ipairs(userTools.ids()) do
    toolEnabled[id] = tenabled[id] ~= false
  end
  -- MCP server tool ids ride the same per-tool-id toggle map
  for _, id in ipairs(mcpTools.ids()) do
    toolEnabled[id] = tenabled[id] ~= false
  end
  -- skill ids ride it too (per-skill toggles, phase 3)
  for _, id in ipairs(skills.ids()) do
    toolEnabled[id] = tenabled[id] ~= false
  end
  config.toolEnabled = toolEnabled
  return config
end

-- assigned further down (it needs sanitizeForApi/composePrompt, which are
-- defined later): republishes the context-usage breakdown for the panel's
-- bottom-right counter. Forward-declared so publishMessages can call it.
local publishCtx

-- wall-clock milliseconds, for every elapsed-time decision in this file. NOT
-- `tick`: D.tick is the task-registry TABLE, so `type(tick) == "function"` is
-- never true and every interval used to round down to os.time()'s 1s grid.
local function nowMs()
  return noctalia.nowMs() or os.time() * 1000
end

local function publishMessages()
  local t0 = nowMs()
  local copy = {}
  for i, m in ipairs(M.conversation) do copy[i] = m end
  noctalia.state.set(SK.messages, copy)
  if publishCtx then publishCtx() end
  -- addMessage publishes on every message, inside whatever callback added it
  -- (tool deliveries included, and those have a ~25ms budget): if a publish ever
  -- turns out to be what kills a callback, the log should name it
  local ms = nowMs() - t0
  if ms >= 5 then
    noctalia.log(string.format("esper: message publish took %.1fms (%d messages)", ms, #copy))
  end
end

local function setStatus(s)
  noctalia.state.set(SK.status, s)
end





-- ===== Relay transport (daemon stage 2) =====
-- The probe / install-refresh / port+token hand-off / the /keys/set key hand-off
-- and the stage-6c event-bus subscribe + reminder-clock sync live in
-- daemon.luau now; this file keeps the per-call relayReq below.

local function apiHeaders(config)
  local headers = { "Content-Type: application/json", "Accept: application/json" }
  if config.apiKey ~= "" then
    table.insert(headers, "Authorization: Bearer " .. config.apiKey)
  end
  return headers
end

-- Loopback request for one provider call. config.endpoint + path is the same
-- target the direct transport uses; the Bearer here is the DAEMON token, never
-- the provider key (the daemon adds that one itself).
local function relayReq(config, path, envelope)
  return {
    url = defs.daemonEgressUrl(M.daemonPort, config.endpoint .. path, envelope),
    headers = {
      "Content-Type: application/json",
      "Accept: application/json",
      "Authorization: Bearer " .. tostring(M.daemonToken),
    },
  }
end

-- Mistral's reasoning models (incl. the Mistral-hosted zai-glm-* models) return
-- content as an ARRAY of parts instead of a plain string: {type="text", text=...}
-- for the reply and {type="thinking", thinking={{type="text", text=...}}} for
-- chain-of-thought (some gateways put the thinking text directly in p.text, or
-- the reply text in p.content). Returns (text, thinking).
local function extractContentParts(content)
  if type(content) ~= "table" then
    return (type(content) == "string" and content or ""), ""
  end
  local texts, thinks = {}, {}
  for _, p in ipairs(content) do
    if type(p) == "table" then
      if p.type == "thinking" then
        if type(p.thinking) == "table" then
          for _, tp in ipairs(p.thinking) do
            if type(tp) == "table" and type(tp.text) == "string" then table.insert(thinks, tp.text) end
          end
        elseif type(p.text) == "string" then
          table.insert(thinks, p.text)
        end
      else
        local t = p.text
        if type(t) ~= "string" and type(p.content) == "string" then t = p.content end
        if type(t) == "string" then table.insert(texts, t) end
      end
    end
  end
  return table.concat(texts), table.concat(thinks)
end

-- title generation must use a non-reasoning model: reasoning models spend the
-- whole max_tokens budget on thinking parts and never emit the title text
-- (the model id is the title_model setting, config.titleModel)

-- one-shot tiny completion that writes a proper title for an archived chat;
-- failure keeps the truncated first-question fallback
generateTitle = function(conv, userText, asstText)
  local config = cfg()
  if config.apiKey == "" then return end
  local excerpt = "User: " .. truncUtf8(userText, 400) .. "\nEsper: " .. truncUtf8(asstText or "", 600)
  local body = {
    model = config.titleModel,
    messages = {
      { role = "system", content = "Write a short title for this conversation: 3 to 6 words, plain text, no quotes, no trailing punctuation." },
      { role = "user", content = excerpt },
    },
    max_tokens = 32,
    temperature = 0,
    stream = false,
  }
  local encoded = noctalia.json.encode(body)
  if type(encoded) ~= "string" then return end
  noctalia.log("esper: title request for conv " .. tostring(type(conv) == "table" and conv.id or "?"))
  -- relay when live, one-shot direct retry on a transport failure; every
  -- callback branch below stays as it was
  local function request()
    if not daemonRelayReady() then
      -- load-bearing: no relay, no call (the caller degrades honestly)
      noctalia.log("esper: relay-only call skipped: daemon not live (load-bearing)")
      if cb then cb(nil) end
      return
    end
    local req = relayReq(config, "/chat/completions", 0)
    req.method = "POST"
    req.body = encoded
    noctalia.http(req, function(res)
      if type(res) ~= "table" or res.ok ~= true then
        -- load-bearing: no direct retry on relay transport failure
        probeDaemon()
        if cb then cb(nil) end
        return
      end
      if type(res) ~= "table" or res.ok ~= true then
        noctalia.log("esper: title request failed ok=" .. tostring(type(res) == "table" and res.ok) .. " status=" .. tostring(type(res) == "table" and res.status))
        return
      end
      local data = noctalia.json.decode(res.body or "")
      if type(data) ~= "table" then return end
      local ch = data.choices
      local msg = type(ch) == "table" and type(ch[1]) == "table" and ch[1].message or nil
      local t = ""
      if type(msg) == "table" then t = extractContentParts(msg.content) end
      t = t:gsub("\n", " "):gsub("^%s+", ""):gsub("%s+$", ""):gsub('^"', ""):gsub('"$', ""):gsub("^%s+", ""):gsub("%s+$", "")
      if t ~= "" and type(conv) == "table" then
        conv.title = truncUtf8(t, CONV_TITLE_MAX)
        noctalia.log("esper: title set to: " .. conv.title)
        saveConversations(conv.id) -- title lives in both the conv file and the index
        publishConversations()
      else
        noctalia.log("esper: title response had no usable text")
      end
    end)
  end
  request()
end

-- one-shot classification for the memory-tab backfill: assign a short free-form
-- topic label to each entry that has none. Labels are model-chosen (no enum):
-- the prompt demands the fewest reusable generic labels. Strict JSON only; any
-- parse or HTTP failure yields cb(nil) and the entries stay under "Other".
local function classifyMemoryTopics(entries, cb)
  local config = cfg()
  if config.apiKey == "" then cb(nil) return end
  local lines = {}
  for _, e in ipairs(entries) do
    if type(e) == "table" then
      table.insert(lines, "- " .. tostring(e.key or "") .. ": " .. tostring(e.content or ""))
    end
  end
  local body = {
    model = config.titleModel,
    messages = {
      { role = "system", content = table.concat({
        "You group remembered facts into topics. Reply with STRICT JSON ONLY: an array of objects, one per fact below, each exactly {\"key\": \"<the fact's key>\", \"topic\": \"<topic>\"}. No markdown fences, no explanation, no extra keys.",
        "Choose the FEWEST topic labels that still separate unrelated facts: short (1-3 words), generic, Title Case labels reusable across related facts (e.g. Health, Hardware, Entertainment, Work, Preferences). Use the same exact label string for every fact in a group; invent a new label only when nothing fits, and make a singleton group only when a fact genuinely shares no topic with any other. Never use \"Other\" as a topic value: always pick the most specific short label the fact supports.",
      }, "\n") },
      { role = "user", content = table.concat(lines, "\n") },
    },
    max_tokens = 4096,
    temperature = 0,
    stream = false,
  }
  local encoded = noctalia.json.encode(body)
  if type(encoded) ~= "string" then cb(nil) return end
  -- relay when live, one-shot direct retry on a transport failure; a failure of
  -- any kind still ends in cb(nil), exactly as before
  local function request()
    if not daemonRelayReady() then
      -- load-bearing: no relay, no call (the caller degrades honestly)
      noctalia.log("esper: relay-only call skipped: daemon not live (load-bearing)")
      if cb then cb(nil) end
      return
    end
    local req = relayReq(config, "/chat/completions", 0)
    req.method = "POST"
    req.body = encoded
    noctalia.http(req, function(res)
      if type(res) ~= "table" or res.ok ~= true then
        -- load-bearing: no direct retry on relay transport failure
        probeDaemon()
        if cb then cb(nil) end
        return
      end
      if type(res) ~= "table" or res.ok ~= true then
        noctalia.log("esper: topic classification failed ok=" .. tostring(type(res) == "table" and res.ok) .. " status=" .. tostring(type(res) == "table" and res.status))
        cb(nil)
        return
      end
      local data = noctalia.json.decode(res.body or "")
      if type(data) ~= "table" then cb(nil) return end
      local ch = data.choices
      local msg = type(ch) == "table" and type(ch[1]) == "table" and ch[1].message or nil
      local text = ""
      if type(msg) == "table" then text = extractContentParts(msg.content) end
      -- tolerate markdown fences wrapped around the JSON
      text = text:gsub("^```%w*\n", ""):gsub("\n```$", ""):gsub("^%s+", ""):gsub("%s+$", "")
      local ok, arr = pcall(noctalia.json.decode, text)
      if not ok or type(arr) ~= "table" then
        noctalia.log("esper: topic classification response was not a JSON array")
        cb(nil)
        return
      end
      cb(arr)
    end)
  end
  request()
end

local chatPass

-- terminal turn failure: the user's message was already persisted this turn,
-- so a persisted assistant error message must follow it - a display-only
-- addNotice would leave consecutive same-role user messages in history.json
-- and the error would vanish on reload. Kept short and truncUtf8-capped.
local function persistTurnError(text)
  addMessage("assistant", truncUtf8(text, 300), { error = true })
end

-- single-flight chat passes: a pass is "open" exactly while its watchdog rec
-- is live (every terminal path - onClose, failChat, the non-stream callback,
-- retries, stop, the watchdog - marks the rec resolved before doing anything
-- else). A second pass starting while one streams is what interleaves two
-- replies into the same stream buffers mid-word.
local function chatPassInFlight()
  for _, r in ipairs(M.active or {}) do
    if r.kind == "chat" and not r.resolved then return true end
  end
  return false
end

-- turn-over drain: if something tried to start a pass while one was already
-- streaming, run it now that the conversation is free again
local function drainQueuedPass()
  if M.passQueued then
    M.passQueued = false
    chatPass()
  end
end

-- ===== Tool dispatch =====

-- continue the turn after a tool round completes: called by done() when the
-- last pending tool call reports, and by the update() watchdog when a dead
-- callback is force-completed (same continuation, defined once)
local function continueAfterTools()
  local okCp, cpErr = pcall(chatPass)
  if not okCp then
    noctalia.log("esper: chatPass after tools failed: " .. tostring(cpErr):sub(1, 200))
    addNotice("Internal error after tool calls: " .. truncUtf8(tostring(cpErr), 160))
    setCurrentTool("")
    setStatus("error")
    M.busy = false
    drainQueuedPass()
  end
end

-- ===== Tool dispatch table =====
-- runToolBatch dispatches by name -> handler(args, tc, done, config). The two
-- dynamic rosters are checked after the table: MCP ids (the mcp_ prefix) and
-- userTools records; unknown names keep the exact "unknown tool" error. (The
-- old if/elseif chain became this table when the MCP client folded in - pure
-- code health, no behavior change; the branch bodies moved verbatim.)
local toolHandlers = {
  web_search = function(args, tc, done, config)
    if type(args.query) ~= "string" or args.query == "" then
      done(tc, "Error: web_search needs a non-empty query string.")
    elseif #args.query > SEARCH_QUERY_MAX then
      done(tc, "Error: search query is too long (max " .. SEARCH_QUERY_MAX .. " chars).")
    elseif args.source ~= nil and args.source ~= "web" and args.source ~= "wikipedia" then
      done(tc, "Error: web_search source must be \"web\" or \"wikipedia\".")
    else
      setStatus("searching")
      -- source 'wikipedia' is the old wikipedia_search tool: same daemon /search
      -- route, different backend, no rerank (wikiSearch owns its cache key)
      if args.source == "wikipedia" then
        setCurrentTool("web_search [wikipedia]: " .. args.query)
        wikiSearch(args.query, function(o) done(tc, o) end)
      else
        setCurrentTool("web_search: " .. args.query)
        searchDispatch(args.query, config, function(o) done(tc, o) end)
      end
    end
  end,
  run_command = function(args, tc, done)
    local verdict, reason = validateRunCmd(args.cmd)
    if verdict == "blocked" then
      done(tc, "REFUSED: " .. tostring(reason or "hard blocklist") .. " - hard-blocked, can never run even with approval; don't retry this pattern, use an alternative.")
    elseif verdict == "ok" then
      setCurrentTool("run_command: " .. truncUtf8(tostring(args.cmd), 80))
      runShellCmd(args.cmd, function(output) done(tc, output) end)
    else
      setCurrentTool("run_command (needs approval): " .. truncUtf8(tostring(args.cmd), 80))
      local id = tostring(os.time()) .. "-" .. tostring(math.random(100000)) .. "-" .. tostring(tc.id)
      D.pushProposal({ id = id, kind = "run", cmd = tostring(args.cmd), tcId = tc.id })
      done(tc, "COMMAND PENDING USER APPROVAL (banner at the bottom of the Esper panel): " .. tostring(args.cmd)
        .. "\nThis command has NOT run and may never run." .. defs.APPROVAL_PENDING_TAIL)
    end
  end,
  web_fetch = function(args, tc, done)
    if type(args.url) ~= "string" or args.url == "" or #args.url > FETCH_URL_MAX or not isPublicWebUrl(args.url) then
      done(tc, "Error: web_fetch needs a valid public HTTPS URL.")
    else
      setStatus("fetching")
      setCurrentTool("web_fetch: " .. args.url)
      -- whole-chain ceiling: the curl tier's own record only covers ITS hop, so
      -- on the relay tier (or a chain of hops + rerank) nothing capped the tool
      -- call and a killed callback hung the round until the 45s tool watchdog.
      -- done() is NOT idempotent (it decrements the round), so both the timeout
      -- and the completion go through this per-call settled flag.
      local settled = false
      local rec = web.trackCall("WEB FETCH", function()
        if settled then return end
        settled = true
        done(tc, "Error: web_fetch did not return within "
          .. WEB_FETCH_TIMEOUT_SECONDS .. "s. Do not answer as if it succeeded.")
      end, WEB_FETCH_TIMEOUT_SECONDS)
      webFetch(args.url, function(o)
        if settled then return end
        settled = true
        rec.resolved = true
        done(tc, o)
      end)
    end
  end,
  memory_save = function(args, tc, done)
    if type(args.key) ~= "string" or type(args.content) ~= "string" then
      done(tc, "Error: memory_save needs key and content strings.")
    else
      local okM, errM, storedTopic = memorySave(args.key, args.content, args.topic)
      if okM then
        -- echo the stored topic plus the full existing label set: this is the
        -- moment the model picks the NEXT label, so the ground truth has to
        -- be here (anti-sprawl: reuse the closest existing label)
        local topics = memoryTopics()
        local existing = #topics > 0
          and ("Existing topics: " .. table.concat(topics, ", ") .. ".")
          or "No topics exist yet."
        local msg
        if storedTopic then
          msg = "Remembered '" .. truncUtf8(args.key, MEMORY_KEY_MAX) .. "' under topic '" .. storedTopic .. "'. " .. existing .. " Prefer reusing the closest existing label for related facts instead of creating a near-synonym."
        else
          msg = "Remembered '" .. truncUtf8(args.key, MEMORY_KEY_MAX) .. "'. " .. existing .. " Join an existing topic when one fits instead of inventing a near-synonym."
        end
        done(tc, msg)
      else
        done(tc, "Error: " .. tostring(errM))
      end
    end
  end,
  memory_recall = function(args, tc, done)
    setCurrentTool("memory_recall")
    memoryRecallSmart(args.query, function(o) done(tc, o) end)
  end,
  memory_forget = function(args, tc, done)
    if type(args.key) ~= "string" or args.key == "" then
      done(tc, "Error: memory_forget needs a non-empty key string.")
    else
      done(tc, memoryForget(args.key) and ("Forgot '" .. args.key .. "'.") or ("No memory with key '" .. args.key .. "'."))
    end
  end,
  list_dir = function(args, tc, done)
    if type(args.path) ~= "string" or args.path == "" then
      done(tc, "Error: list_dir needs a non-empty path string.")
    else
      setCurrentTool("list_dir: " .. args.path)
      toolListDir(args.path, function(o) done(tc, o) end)
    end
  end,
  read_file = function(args, tc, done)
    if type(args.path) ~= "string" or args.path == "" then
      done(tc, "Error: read_file needs a non-empty path string.")
    else
      setCurrentTool("read_file: " .. args.path)
      toolReadFile(args.path, function(o) done(tc, o) end)
    end
  end,
  write_file = function(args, tc, done)
    setCurrentTool("write_file: " .. truncUtf8(tostring(args.path), 80))
    fileWrite.call(args, tc, function(output) done(tc, output) notifyFileWritten(output) end)
  end,
  edit_file = function(args, tc, done)
    setCurrentTool("edit_file: " .. truncUtf8(tostring(args.path), 80))
    fileWrite.edit(args, tc, function(output) done(tc, output) notifyFileWritten(output) end)
  end,
  search_files = function(args, tc, done)
    setCurrentTool("search_files: " .. truncUtf8(tostring(args.query), 80))
    fileTools.search(args.query, args.path, function(o) done(tc, o) end)
  end,
  service_status = function(args, tc, done)
    sysTools.serviceStatus(args, tc, done)
  end,
  notify = function(args, tc, done)
    -- the old notify + set_reminder tools merged: in_minutes present schedules
    -- a reminder instead of posting now. Reminders bypass the per-turn cap
    -- (one per call, exactly-once in memory.db); the cap only guards the
    -- immediate path so a chatty model cannot spam the desktop.
    if args.in_minutes ~= nil then
      sysTools.notifySchedule(args, tc, done)
      return
    end
    -- rate-capped HERE in the service: at most NOTIFY_TURN_MAX desktop
    -- notifications per conversation turn; extras are silently dropped
    M.notifyTurnCount = (M.notifyTurnCount or 0) + 1
    if M.notifyTurnCount > defs.NOTIFY_TURN_MAX then
      noctalia.log("esper: notify dropped (per-turn limit " .. defs.NOTIFY_TURN_MAX .. ")")
      done(tc, untrustedWrap("NOTIFICATION", "Dropped: per-turn notification limit (" .. defs.NOTIFY_TURN_MAX .. ") reached; not sent."))
    else
      sysTools.notifyNow(args, tc, done)
    end
  end,
  skill_load = function(args, tc, done, config)
    -- phase 3: inject a skill's body on demand; an unknown name rescans once
    -- inside skills.run so a just-created skill loads without a manual Refresh
    skills.run(args.name, config.toolEnabled, tc, done)
  end,
}

local function runToolBatch(toolCalls)
  local config = cfg()
  local remaining = #toolCalls
  if remaining == 0 then
    chatPass()
    return
  end
  -- watchdog bookkeeping: update() force-completes this round if a callback
  -- dies without calling done() (25ms CPU budget, host kill) - otherwise the
  -- dead callback would wedge M.busy forever and silently drop all later input
  M.toolBatch = { pending = {}, startedAt = os.time() }
  for _, tc in ipairs(toolCalls) do M.toolBatch.pending[tc.id] = tc end
  local function done(tc, output)
    if M.cancelled then return end
    -- once per tool call: a relay-delivery retry (safe.delivery) re-runs its
    -- chain into this deliver, and the tool-round watchdog may already have
    -- force-completed this id - a second tool message for one id corrupts the
    -- batch accounting and the provider's tool_call pairing. Mark first, then
    -- deliver: a kill between the two loses the result to the watchdog (the
    -- pre-1.80.2 behavior) instead of duplicating it.
    local batch = M.toolBatch
    if batch == nil or batch.pending[tc.id] == nil then return end
    batch.pending[tc.id] = nil
    local meta = { tool_call_id = tc.id, name = tc["function"].name }
    -- record which search backend answered, so the panel chip can show it;
    -- wikipedia rides the same [search backend: ...] marker wikiSearch adds
    if type(output) == "string" then
      local b = output:match("%[search backend: ([^%]]+)%]")
      if b then meta.backend = b end
    end
    addMessage("tool", output, meta)
    remaining = remaining - 1
    if next(batch.pending) == nil then M.toolBatch = nil end
    if remaining == 0 then continueAfterTools() end
  end
  for _, tc in ipairs(toolCalls) do
    local fn = tc["function"] or {}
    local name = fn.name or ""
    local args = {}
    local okA, decoded = pcall(noctalia.json.decode, tostring(fn.arguments or "{}"))
    if okA and type(decoded) == "table" then args = decoded end
    local handler = toolHandlers[name]
    if handler then
      handler(args, tc, done, config)
    elseif mcpTools.isMcpId(name) then
      -- MCP server tool (mcp_<server>_<tool>); run() guards the
      -- vanish-between-scan-and-call race with an honest error
      mcpTools.run(name, args, tc, done)
    elseif type(M.userTools) == "table" and type(M.userTools.records) == "table" and M.userTools.records[name] ~= nil then
      -- user-defined manifest tool (an unknown name here falls through to the
      -- error below; run() also guards the vanish-between-scan-and-call race)
      userTools.run(name, args, tc, done)
    else
      done(tc, "Error: unknown tool '" .. name .. "'")
    end
  end
end

-- tool-call arguments must be a JSON object string; "" and unparseable
-- fragments ("" or "{}" evaluates to "" in Lua - the fallback never fired)

local function handleCompletion(message)
  local toolCalls = {}
  if type(message.tool_calls) == "table" then
    for _, tc in ipairs(message.tool_calls) do
      if type(tc) == "table" and type(tc["function"]) == "table" and type(tc["function"].name) == "string" then
        table.insert(toolCalls, {
          id = tostring(tc.id or ("call_" .. tostring(#toolCalls + 1))),
          type = "function",
          ["function"] = {
            name = tc["function"].name,
            arguments = normalizeToolArguments(tc["function"].name, tc["function"].arguments),
          },
        })
      end
    end
  end
  -- content can be a plain string or an array of parts (text + thinking)
  local content, partThinking = extractContentParts(message.content)
  -- chain-of-thought: reasoning_content field (some APIs), thinking content
  -- parts (Mistral), or the stream buffer accumulated in M.reasoningBuf
  local reasoning = M.reasoningBuf
  if partThinking ~= "" then reasoning = partThinking end
  if type(message.reasoning_content) == "string" and message.reasoning_content ~= "" then
    reasoning = message.reasoning_content
  end
  -- a silent retry whose own response carries no thinking keeps the round's CoT
  if type(reasoning) ~= "string" or not reasoning:match("%S") then reasoning = M.reasoningCarry end
  -- hold the resolved CoT for the retry decision below (chatPass re-publishes it)
  M.reasoningCarry = (type(reasoning) == "string" and reasoning:match("%S") ~= nil) and reasoning or ""
  if type(reasoning) ~= "string" or not reasoning:match("%S") then reasoning = nil end
  M.reasoningBuf = ""
  noctalia.state.set(SK.reasoning, "")
  local usage = M.lastUsage
  M.lastUsage = nil
  noctalia.log(string.format("esper: completion content=%d chars, reasoning=%d chars, tool_calls=%d, sse lines=%d, finish=%s",
    #content, type(reasoning) == "string" and #reasoning or 0, #toolCalls, M.streamLines or 0, tostring(M.finishReason)))
  if content ~= "" then
    noctalia.log("esper: reply " .. #content .. " chars, head: " .. content:sub(1, 80):gsub("[\n\r]+", " "))
  end
  if #toolCalls > 0 then
    -- tool-call rounds carry reasoning too; stamp them with the round's think time
    local roundSecs = math.max(0, os.time() - (M.passAt or M.submitAt or os.time()))
    addMessage("assistant", content, { tool_calls = toolCalls, usage = usage, reasoning = reasoning, thinkSecs = roundSecs })
    M.turns = M.turns + 1
    local config = cfg()
    if M.turns > config.maxToolTurns then
      for _, tc in ipairs(toolCalls) do
        addMessage("tool", "(skipped: tool round limit reached)", { tool_call_id = tc.id, name = tc["function"].name })
      end
      addNotice("(Stopped after " .. tostring(config.maxToolTurns) .. " tool rounds to avoid a loop.)")
      notifyTurnDone("Reply stopped", "tool round limit reached")
      setStatus("idle")
      noctalia.state.set(SK.stream_stats, false)
      M.busy = false
      drainQueuedPass()
      return
    end
    runToolBatch(toolCalls)
  else
    -- finish_reason=tool_calls with nothing parsed: the call never reached the
    -- stream (the provider's validation dropped a rejected call but kept the
    -- verdict - see M.toolVerdict). The preamble that precedes a call is
    -- content, so the empty-text retry below never fires and "let me check X"
    -- gets persisted as the final answer with no tool run. The non-streaming
    -- endpoint returns the same turn with its calls intact, so retry once.
    if M.finishReason == "tool_calls" and not M.nonStreamTried and not M.cancelled then
      M.nonStreamTried = true
      M.nonStreamRetry = true
      noctalia.log("esper: finish=tool_calls but no tool calls parsed (validation="
        .. tostring(M.toolVerdict or "none") .. ", " .. #content .. " chars of preamble), retrying once with stream=false")
      chatPass(true)
      return
    end
    -- "thought for N seconds": submit -> first streamed token
    local thinkSecs = math.max(0, (M.firstReplyAt or os.time()) - (M.submitAt or os.time()))
    if content ~= "" then
      addMessage("assistant", content, { thinkSecs = thinkSecs, usage = usage, reasoning = reasoning })
      if M.finishReason == "tool_calls" then
        -- retry exhausted and the call is still missing: say what happened
        -- instead of leaving the dangling promise standing as the answer
        addNotice("(The provider dropped this turn's tool call (validation: "
          .. tostring(M.toolVerdict or "unknown") .. ") - nothing was run.)")
      end
      notifyTurnDone("Reply ready", content:match("[^\r\n]+") or content) -- first line as the toast body preview
    else
      -- zai-glm-* models intermittently stop right after the thinking phase
      -- (finish_reason=stop, the text chunk is never streamed). The
      -- non-streaming endpoint returns the answer in that case, so retry once
      -- with stream=false before surfacing an empty response.
      if not M.nonStreamTried and not M.cancelled then
        M.nonStreamTried = true
        M.nonStreamRetry = true
        noctalia.log("esper: empty text (finish=" .. tostring(M.finishReason) .. "), retrying once with stream=false")
        chatPass(true)
        return
      end
      -- empty text can mean "the model only produced reasoning" (always-on
      -- thinking models like the hosted zai-glm-*): say so instead of a bare "empty"
      local why = type(reasoning) == "string" and #reasoning > 0
        and (" - only " .. #reasoning .. " chars of reasoning, no text") or ""
      local finish
      if M.finishReason == "length" then
        finish = " - hit the output token limit while reasoning"
      elseif type(M.finishReason) == "string" and M.finishReason ~= "" then
        finish = " (finish: " .. M.finishReason .. ")"
      else
        finish = ""
      end
      persistTurnError("(The model returned an empty response" .. why .. finish .. ".)")
      notifyTurnDone("Reply ended", "The model returned an empty response")
    end
    setStatus("idle")
    noctalia.state.set(SK.stream_stats, false)
    M.busy = false
    -- auto-speak the finished reply (skip parenthesized notices); if streaming
    -- TTS already ran, just flush its tail instead of re-speaking the whole reply
    if cfg().autoTts and content ~= "" and not content:match("^%(") then
      if not streamTtsFinish() then
        speakText(content) -- sets status to "speaking"
      end
    else
      abortStreamTts()
    end
    -- autospeak above belongs to the reply that just finished: only now may a
    -- pass queued during this one take over the conversation
    drainQueuedPass()
  end
end

local function apiErrorMessage(parsed)
  if type(parsed) ~= "table" then return nil end
  if type(parsed.message) == "string" and parsed.message ~= "" then return parsed.message end
  if type(parsed.error) == "table" and type(parsed.error.message) == "string" then return parsed.error.message end
  return nil
end

-- stream/reasoning state publishes are throttled: every token used to do a
-- full state.set with the whole buffer (panel re-render per token). Buffers
-- still accumulate per token; only the publish is rate-limited. The final
-- publish at completion is covered by the existing clear/set paths.
local STREAM_PUBLISH_INTERVAL_MS = 250
local function publishStreamThrottled(key, buf)
  local now = nowMs()
  local last = key == "stream" and M.lastStreamPublishMs or M.lastReasoningPublishMs
  if now - (last or 0) >= STREAM_PUBLISH_INTERVAL_MS then
    noctalia.state.set(PREFIX .. key, buf)
    if key == "stream" then M.lastStreamPublishMs = now else M.lastReasoningPublishMs = now end
  end
end

-- fold one delta/message into the stream buffers; shared by the SSE path and
-- the non-SSE fallback (gateways that ignore stream:true answer with one JSON)
local function processDelta(delta)
  -- content arrives as a string or an array of parts; thinking parts go to the
  -- reasoning buffer, text parts to the visible stream
  local dc, dThinking = extractContentParts(delta.content)
  if dThinking ~= "" then
    if not M.firstReplyAt then M.firstReplyAt = os.time() end
    M.reasoningBuf = M.reasoningBuf .. dThinking
    publishStreamThrottled("reasoning", M.reasoningBuf)
  end
  if type(dc) == "string" and dc ~= "" then
    if not M.firstReplyAt then M.firstReplyAt = os.time() end
    M.streamBuf = M.streamBuf .. dc
    publishStreamThrottled("stream", M.streamBuf)
    setStatus("streaming")
    streamTtsFeed(dc) -- streaming TTS: speak sentence-by-sentence as text arrives
  end
  -- chain-of-thought as a separate delta field (some APIs use "reasoning")
  local dr = delta.reasoning_content
  if type(dr) ~= "string" then dr = delta.reasoning end
  if type(dr) == "string" and dr ~= "" then
    if not M.firstReplyAt then M.firstReplyAt = os.time() end
    M.reasoningBuf = M.reasoningBuf .. dr
    publishStreamThrottled("reasoning", M.reasoningBuf)
  end
  if type(delta.tool_calls) == "table" then
    for _, tc in ipairs(delta.tool_calls) do
      if type(tc) == "table" then
        local idx = tonumber(tc.index) or 1
        local slot = M.streamTools[idx]
        if slot == nil then
          slot = { id = "", type = "function", ["function"] = { name = "", arguments = "" } }
          M.streamTools[idx] = slot
        end
        if type(tc.id) == "string" then slot.id = tc.id end
        local f = tc["function"]
        if type(f) == "table" then
          if type(f.name) == "string" then slot["function"].name = f.name end
          if type(f.arguments) == "string" then
            slot["function"].arguments = slot["function"].arguments .. f.arguments
          end
        end
      end
    end
  end
end

local function handleStreamLine(line)
  if type(line) ~= "string" then return end
  M.streamLines = (M.streamLines or 0) + 1
  if M.streamLines <= 2 then
    noctalia.log("esper: sse#" .. M.streamLines .. " (" .. #line .. " chars): " .. line:sub(1, 140))
  end
  line = line:gsub("^\239\187\191", ""):gsub("\r$", ""):gsub("^%s+", "")
  local data = line:match("^data:%s*(.*)$")
  if data == nil then
    -- non-SSE fallback: a gateway that ignored stream:true answers with one
    -- plain JSON completion; fold its message in instead of dropping the line
    local ok, parsed = pcall(noctalia.json.decode, line)
    if ok and type(parsed) == "table" then
      local msg = apiErrorMessage(parsed)
      if msg then
        M.apiError = msg
        return
      end
      local ch = parsed.choices
      if type(ch) == "table" and type(ch[1]) == "table" then
        local cfr = ch[1].finish_reason
        if type(cfr) == "string" and cfr ~= "" then M.finishReason = cfr end
        local m = ch[1].message or ch[1].delta
        if type(m) == "table" then processDelta(m) return end
      end
    end
    if #line > 0 and #line < 500 then
      M.errRaw = line
    end
    return
  end
  if data == "[DONE]" then return end
  local ok, parsed = pcall(noctalia.json.decode, data)
  if not ok or type(parsed) ~= "table" then
    noctalia.log("esper: dropped unparseable SSE line (" .. #data .. " chars): " .. data:sub(1, 120))
    return
  end
  local emsg = apiErrorMessage(parsed)
  if emsg then
    M.apiError = emsg
    return
  end
  -- usage-only chunk (stream_options.include_usage): arrives without choices
  if type(parsed.usage) == "table" then
    M.lastUsage = {
      prompt = tonumber(parsed.usage.prompt_tokens) or 0,
      completion = tonumber(parsed.usage.completion_tokens) or 0,
      total = tonumber(parsed.usage.total_tokens) or 0,
    }
    publishCtx() -- real usage landed: the counter switches to exact totals
  end
  local choices = parsed.choices
  if type(choices) ~= "table" or type(choices[1]) ~= "table" then
    noctalia.log("esper: sse chunk without choices (" .. #data .. " chars): " .. data:sub(1, 100))
    return
  end
  local fr = choices[1].finish_reason
  if type(fr) == "string" and fr ~= "" then M.finishReason = fr end
  -- La Plateforme validates third-party model output before serving it. A
  -- rejected tool call is dropped from the stream while finish_reason still
  -- says "tool_calls", so the turn keeps the "let me ..." preamble and never
  -- calls the tool. Keep the first non-valid verdict for the log/turn summary.
  local rerr = choices[1].response_error
  if type(rerr) == "table" and type(rerr.tool_calls_validation) == "table" then
    for _, v in ipairs(rerr.tool_calls_validation) do
      if type(v) == "string" and v ~= "valid_tool_call" then M.toolVerdict = v break end
    end
  end
  local delta = choices[1].delta
  if type(delta) == "table" then processDelta(delta) end
end

local function streamToolsArray()
  local idxs = {}
  for idx in pairs(M.streamTools) do table.insert(idxs, idx) end
  table.sort(idxs)
  local out = {}
  for _, idx in ipairs(idxs) do
    local slot = M.streamTools[idx]
    if slot["function"].name ~= "" then table.insert(out, slot) end
  end
  return out
end

-- visionPass gates the multimodal branch: image attachments become image_url
-- template parts only when the active model's preset is vision-capable, so
-- image parts are never sent to a non-vision model (the panel also blocks
-- attaching then). chatPass sets it right before calling this.
local visionPass = false

local function failChat(rec, detail)
  if rec then rec.resolved = true end
  noctalia.state.set(SK.stream, "")
  noctalia.state.set(SK.stream_stats, false)
  setCurrentTool("")
  persistTurnError("API request failed: " .. tostring(detail) .. "\nCheck the endpoint and API key in Settings > Plugins > Esper.")
  setStatus("error")
  notifyTurnDone("Reply failed", detail)
  M.busy = false
  drainQueuedPass()
end

-- the full system prompt exactly as sent: composed default + persona setting +
-- date/time + remembered-fact key index. Shared by chatPass and publishCtx so
-- the context counter measures the same prompt the API receives.
local function composePrompt(config)
  -- The system_prompt setting is a persona block PREPENDED to the composed
  -- default, never a replacement: the operational sections (tool protocol,
  -- approval semantics, memory rules) must always apply while the tools list
  -- still goes out. Empty setting = the composed default alone, unchanged.
  -- the full TTS tag vocabulary only rides the prompt when auto-speak is on,
  -- and not at all when voice_extras is off (the provider has no tag support)
  local prompt = defs.composeSystemPrompt(config.toolEnabled, {
    ttsAuto = ttsAutoOn(),
    voiceExtras = config.voiceExtras ~= false,
    userTools = userTools.ids(),
  })
  if config.systemPrompt ~= "" then
    prompt = config.systemPrompt .. "\n\n" .. prompt
  end
  prompt = prompt .. "\nCurrent date and time: " .. os.date("%Y-%m-%d %H:%M:%S %Z", os.time())
  local memKeys = memoryKeyIndex()
  if memKeys ~= "" then
    prompt = prompt
      .. "\n\nRemembered fact keys about the user (stored memories; call memory_recall with a key or topic to read the full content, and never guess content from a key):\n"
      .. memKeys
  end
  -- skills index (phase 3, the memory-key-index pattern): appended only when
  -- the skill_load tool itself is enabled AND at least one skill is enabled,
  -- so the prompt never advertises a roster the request cannot load from
  if config.toolEnabled.skill_load ~= false then
    local skillIdx = skills.index(config.toolEnabled)
    if skillIdx ~= "" then
      local sdir = defs.userConfigDir(noctalia)
      local dirNote = (type(sdir) == "string" and sdir ~= "" and (sdir .. "/" .. defs.SKILLS_DIR_NAME)) or defs.SKILLS_DIR_NAME
      prompt = prompt
        .. "\n\nSkills (user-authored instruction files; call skill_load with the exact name to load the full body - load only when the description matches, never invent a name not listed here; user skills live in " .. dirNote .. "):\n"
        .. skillIdx
    end
  end
  return prompt
end

-- the enabled tool schema array exactly as sent in the request body; shared by
-- chatPass and publishCtx (the schemas occupy context too)
local function composeTools(config)
  local tools = {}
  local function addIfEnabled(list)
    for _, t in ipairs(list) do
      local name = type(t["function"]) == "table" and t["function"].name or nil
      if name ~= nil and config.toolEnabled[name] ~= false then table.insert(tools, t) end
    end
  end
  addIfEnabled(MEMORY_TOOLS)
  addIfEnabled(SYSTEM_TOOLS)
  addIfEnabled(TOOLS)
  addIfEnabled(SKILL_TOOLS)
  -- user-defined manifest tool schemas (rebuilt by every scan)
  addIfEnabled(type(M.userTools) == "table" and type(M.userTools.schemas) == "table" and M.userTools.schemas or {})
  -- MCP server tool schemas, sixth list (rebuilt by every LIVE scan; empty
  -- when the daemon is down/old - the lists stay unconsolidated by design)
  addIfEnabled(type(M.mcpTools) == "table" and type(M.mcpTools.schemas) == "table" and M.mcpTools.schemas or {})
  return tools
end

-- chars/4 token estimate, the same documented heuristic as the stream tok/s
local function estChars(n)
  return math.ceil(n / 4)
end
local function estTokens(s)
  return estChars(#tostring(s or ""))
end

-- Context counter payload for the panel's bottom-right readout: per-segment
-- char/4 estimates of what the next request will contain, plus `used` = the
-- real total_tokens of the last API round when available (exact), else the sum
-- of the estimates. The panel adds its unsent draft on top and divides by the
-- model's context window (defs.contextWindowFor).
publishCtx = function()
  local config = cfg()
  -- the prompt and the tool-schema JSON only change between requests (settings,
  -- enabled tools, memory key index, date), but they were composed and encoded
  -- again on EVERY message add: per-message work of exactly the kind that blows
  -- a tool callback's ~25ms CPU budget. Cache the two fixed halves for the
  -- request; chatPass clears this at each pass start.
  local fixed = M.ctxFixed
  if fixed == nil then
    local tokOk, tenc = pcall(noctalia.json.encode, composeTools(config))
    fixed = {
      promptTok = estTokens(composePrompt(config)),
      toolsTok = tokOk and estTokens(tenc) or 0,
    }
    M.ctxFixed = fixed
  end
  local parts = { { id = "system", tok = fixed.promptTok } }
  local msgTok, toolResTok = 0, 0
  for _, m in ipairs(sanitizeForApi(M.conversation, visionPass)) do
    local c = m.content
    local tok
    if type(c) == "table" then
      -- multimodal user turn: count the text parts only; image tokens are
      -- resolution-dependent, so they are not estimated
      local chars = 0
      for _, p in ipairs(c) do
        if type(p) == "table" and p.type == "text" and type(p.text) == "string" then chars = chars + #p.text end
      end
      tok = estChars(chars)
    else
      tok = estTokens(c)
    end
    if m.role == "tool" then
      toolResTok = toolResTok + tok
    else
      msgTok = msgTok + tok
      if type(m.tool_calls) == "table" then
        local ok, enc = pcall(noctalia.json.encode, m.tool_calls)
        if ok then msgTok = msgTok + estTokens(enc) end
      end
    end
  end
  table.insert(parts, { id = "messages", tok = msgTok })
  table.insert(parts, { id = "tool_results", tok = toolResTok })
  table.insert(parts, { id = "tool_schemas", tok = fixed.toolsTok })
  local est = 0
  for _, p in ipairs(parts) do est = est + (tonumber(p.tok) or 0) end
  local used = est
  if type(M.lastUsage) == "table" and type(M.lastUsage.total) == "number" and M.lastUsage.total > 0 then
    used = M.lastUsage.total
  end
  noctalia.state.set(SK.ctx, { used = used, est = est, parts = parts })
end

chatPass = function(isRetry)
  if chatPassInFlight() then
    -- another pass is streaming: run this one when it lands. Without this,
    -- two rejections in a row each fire a pass and both write the shared
    -- stream buffers at once (seen live: 7 rejections, 7-way interleave)
    M.passQueued = true
    noctalia.log("esper: chatPass deferred: another pass is in flight")
    return
  end
  M.passQueued = false -- starting a pass supersedes any queued one
  M.passAt = os.time() -- start of this API round, for per-round "thought for N s"
  if isRetry ~= true then M.nonStreamTried = false end
  local forceNonStream = M.nonStreamRetry -- empty-response retry: ask without SSE
  M.nonStreamRetry = false
  -- A silent non-streamed retry (the provider dropped a streamed tool call, or
  -- the turn stopped right after thinking) resends the same round with
  -- stream=false, so nothing will stream for its whole duration. Keep the
  -- chain-of-thought this round already streamed instead of blanking the
  -- preview: the panel would otherwise show a bare "Esper" caption while the
  -- status line counts seconds. Reasoning the retry returns replaces it.
  -- A normal pass starts clean. On a retry the buffer is usually already empty
  -- (handleCompletion parked the round's CoT in M.reasoningCarry before it
  -- decided to retry), so only a still-live buffer updates the carry.
  if not forceNonStream then
    M.reasoningCarry = ""
  elseif type(M.reasoningBuf) == "string" and M.reasoningBuf:match("%S") then
    M.reasoningCarry = M.reasoningBuf
  end
  local config = cfg()
  if config.apiKey == "" then
    persistTurnError("No API key configured yet. Open Settings > Plugins > Esper, paste your API key, then try again.")
    setStatus("error")
    M.busy = false
    drainQueuedPass()
    return
  end
  syncDaemonKeys(config) -- the relay injects the provider key from this copy
  -- LOAD-BEARING gate (amended 2026-12-03): chat rides the daemon only. With no
  -- live relay, fail instantly (a refused loopback connect never calls back on
  -- this shell - waiting would be a silent hang) and kick one heal so the next
  -- pass can succeed.
  if not daemonRelayReady() then
    noctalia.log("esper: chatPass gated: daemon not live (load-bearing) - failing pass + heal")
    if M.daemonRestartHeal ~= true then
      M.daemonRestartHeal = true
      refreshDaemon(false)
    else
      probeDaemon()
    end
    persistTurnError("Daemon is not running - chat requires the daemon (loopback relay). Boot auto-installs/restarts it; use the Daemon row in Settings to force a restart, then retry.")
    setStatus("error")
    M.busy = false
    drainQueuedPass()
    return
  end
  setStatus("thinking")
  setCurrentTool("")
  local model = noctalia.state.get(SK.model)
  if type(model) ~= "string" or model == "" then model = config.model end
  local prompt = composePrompt(config)
  -- A1 vision: only when the active preset is verified vision-capable do image
  -- attachments become image_url template parts (sanitizeForApi gates on
  -- visionPass); otherwise the turn goes out text-only (the panel blocks
  -- attaching on non-vision models anyway). One cheap pass counts the history
  -- image attachments; the count drives both the non-vision log below and the
  -- compose-path decision at the send tail.
  visionPass = defs.visionFor(model)
  local imgCount = 0
  for _, m in ipairs(M.conversation) do
    if type(m) == "table" and type(m.attachments) == "table" then
      for _, a in ipairs(m.attachments) do
        if type(a) == "table" and a.kind == "image" then imgCount = imgCount + 1 end
      end
    end
  end
  if not visionPass and imgCount > 0 then
    -- non-vision (or unknown) model id strips every history image from the
    -- request with no other trace; count them and say so in the log
    noctalia.log("esper: " .. imgCount .. " image attachment(s) not sent (model not vision-capable): " .. tostring(model))
  end
  local msgs = { { role = "system", content = prompt } }
  for _, m in ipairs(sanitizeForApi(M.conversation, visionPass)) do table.insert(msgs, m) end
  local body = {
    model = model,
    messages = msgs,
    stream = not forceNonStream,
    stream_options = { include_usage = true },
    tool_choice = "auto",
  }
  body.tools = composeTools(config)
  -- reasoning effort: per-model via the defs preset ladder. "default" omits
  -- the parameter; a value this model has already rejected (learned from a
  -- 400) is skipped; unknown models get the parameter optimistically and the
  -- 400 learner in the error paths corrects the table if the API rejects it
  local effort = M.effortFor(model)
  if type(effort) == "string" and effort ~= "default" and EFFORT_VALUES[effort] then
    local uns = type(M.effortUnsupported) == "table" and M.effortUnsupported[model] or nil
    if not (type(uns) == "table" and uns[effort]) then
      local profile = defs.effortProfileFor(model)
      body.reasoning_effort = profile.map[effort] or effort
    end
  end
  local encoded, encErr = noctalia.json.encode(body)
  if type(encoded) ~= "string" then
    persistTurnError("Failed to encode the request: " .. tostring(encErr))
    setStatus("error")
    M.busy = false
    drainQueuedPass()
    return
  end
  -- stream-state reset for this pass, hoisted above the compose dispatch:
  -- during the async compose window a cancel() must see empty buffers, not
  -- the previous turn's leftover partial
  M.streamBuf = ""
  M.reasoningBuf = M.reasoningCarry
  M.streamTools = {}
  M.streamLines = 0
  M.lastStreamPublishMs = nil
  M.lastReasoningPublishMs = nil
  if statsTask then statsTask.last = 0 end -- C1: per-pass stream_stats throttle reset
  M.ctxFixed = nil -- the ctx counter recomposes prompt + tool schemas once per pass
  M.lastUsage = nil
  M.apiError = nil
  M.errRaw = nil
  M.errHarvestTried = false
  M.finishReason = nil
  M.toolVerdict = nil
  -- the carry is published whole (empty when there is none): the throttled
  -- publishes stop mid-buffer, so re-publishing the full text is what keeps the
  -- reasoning card complete while the retry runs
  noctalia.state.set(SK.reasoning, M.reasoningCarry)
  -- send tail: streamBody goes out first (SSE unless forceNonStream);
  -- noStreamBody is the pre-composed non-stream fallback (nil on the
  -- small-body path, where re-encoding the small body inline stays safe)
  local function sendBodies(streamBody, noStreamBody, streamBodyFile)
    -- Relay only (the direct transport is deleted - load-bearing policy since
    -- 2026-12-03). On the /chat/stream relay path the stream body lives in a
    -- file the daemon reads (and deletes).
    -- Relay attempt when the daemon is live: the SSE attempt asks for the
    -- envelope (the daemon always answers HTTP 200, so a provider >= 400
    -- arrives as one in-band event and this shell's streaming body-blindness
    -- cannot bite); the non-stream variants stay passthrough. Stage 6a: a
    -- multimodal turn's composed body is a FILE, and /chat/stream takes it as a
    -- bare data-dir name - the daemon reads and deletes the file itself, so the
    -- multi-MB body never becomes a Luau string. Small bodies stay inline on
    -- /egress exactly as before.
    local isRelay = daemonRelayReady()
    if not isRelay then
      -- load-bearing (amended 2026-12-03): the chatPass gate normally prevents
      -- this; if the probe flipped between gate and send, fail instantly - a
      -- refused loopback connect never calls back on this shell
      noctalia.log("esper: chat send gated: daemon not live (load-bearing)")
      probeDaemon()
      failChat(nil, "daemon down - chat requires the daemon")
      return
    end
    local useChatStream = isRelay and not forceNonStream and type(streamBodyFile) == "string"
    local req
    if useChatStream then
      local csUrl = defs.daemonChatStreamUrl(M.daemonPort)
      local ctlBody = noctalia.json.encode({
        url = config.endpoint .. "/chat/completions",
        bodyfile = streamBodyFile,
      })
      if csUrl ~= nil and type(ctlBody) == "string" then
        req = {
          url = csUrl,
          method = "POST",
          headers = {
            "Content-Type: application/json",
            "Authorization: Bearer " .. tostring(M.daemonToken),
          },
          body = ctlBody,
        }
      else
        useChatStream = false
      end
    end
    if req == nil then
      req = relayReq(config, "/chat/completions", forceNonStream and 0 or 1)
      req.method = "POST"
      -- streamBody is nil only on the /chat/stream file-handoff path, which
      -- set req above; here it is always the inline (small) body
      req.body = forceNonStream and noStreamBody or streamBody
    end
    noctalia.log("esper: stream start model=" .. tostring(model)
      .. (isRelay and (useChatStream and " (daemon /chat/stream)" or " (daemon relay)") or ""))
    local rec = trackCall("chat", function(reason)
      -- the watchdog passes its verdict: "total" (runaway belt) or "idle"
      -- (no SSE line for the idle budget); nil only if fired without one
      local what = reason == "total" and ("exceeded " .. CHAT_TOTAL_TIMEOUT_SECONDS .. "s total")
        or ("idle for " .. CHAT_IDLE_TIMEOUT_SECONDS .. "s")
      noctalia.log("esper: chat stream " .. what .. ", no complete response")
      noctalia.state.set(SK.stream, "")
      failChat(rec, "stream " .. what)
    end)
    -- forward declaration: onClose's terminal paths re-enter the same handlers
    local onLine
    local function onClose(result)
      if rec.resolved then return end
      if isRelay and (not result.ok or result.status >= 400) and M.streamLines == 0 then
        -- relay transport death with ZERO provider bytes parsed (load-bearing:
        -- no direct downgrade any more). Fail honestly instead of waiting out
        -- the watchdog, and heal the port/token cache for later passes.
        probeDaemon()
        rec.resolved = true
        M.streamHandle = nil
        noctalia.state.set(SK.stream, "")
        failChat(rec, "daemon relay dropped mid-stream (daemon unreachable)")
        return
      end
      rec.resolved = true
      M.streamHandle = nil
      noctalia.state.set(SK.stream, "")
      if not result.ok or result.status >= 400 then
        local detail = M.apiError
        if (detail == nil or detail == "") and type(M.errRaw) == "string" and M.errRaw ~= "" then
          detail = M.errRaw
        end
        if isRelay then
          probeDaemon() -- heal the cached port/token: without it the next pass hits the same dead relay
          -- envelope=1 makes a provider 4xx an in-band event that resolves this
          -- rec BEFORE onClose, so a failed relay stream is a transport death:
          -- the errHarvest replay would just hit the same dead relay (and a
          -- genuine 4xx can no longer arrive here at all)
          noctalia.log("esper: API error HTTP " .. tostring(result.status) .. " body: " .. tostring(detail or ""):sub(1, 400))
          failChat(rec, "daemon relay dropped mid-stream")
          return
        end
        -- This shell's httpStream delivers no onLine lines for a 4xx response,
        -- so a streaming error lands here with an empty detail, the log line
        -- carries no body and learnEffortRejection can never fire. Harvest the
        -- body once through a one-shot non-stream replay: noctalia.http is the
        -- one path that provably returns body (onClose's result is { ok,
        -- status } only here). failChat happens once, from the replay callback.
        if (detail == nil or detail == "") and not forceNonStream and not M.errHarvestTried then
          M.errHarvestTried = true
          noctalia.log("esper: API error HTTP " .. tostring(result.status) .. " with no stream body, harvesting via one-shot non-stream replay")
          local replayBody = noStreamBody
          if replayBody == nil then
            -- small-body path (noStreamBody is nil there): by construction the
            -- inline body is small, so decoding and re-encoding it here stays
            -- inside the callback budget; a large body never takes this path
            local okBody, decoded = pcall(noctalia.json.decode, streamBody)
            if okBody and type(decoded) == "table" then
              decoded.stream = false
              decoded.stream_options = nil
              local enc = noctalia.json.encode(decoded)
              if type(enc) == "string" then replayBody = enc end
            end
          end
          if replayBody ~= nil then
            -- a /chat/stream control request cannot be replayed as-is: the
            -- non-stream harvest rides /egress passthrough (envelope=0) instead
            local replayReq = { url = req.url, method = "POST", headers = req.headers, body = replayBody }
            if useChatStream then
              replayReq = relayReq(config, "/chat/completions", 0)
              replayReq.method = "POST"
              replayReq.body = replayBody
            end
            noctalia.http(replayReq, function(res)
              if M.cancelled then return end
              if not res.ok or res.status >= 400 then
                noctalia.log("esper: harvest replay failed: HTTP " .. tostring(res.status))
                failChat(nil, "HTTP " .. tostring(result.status))
                return
              end
              -- same extraction as the non-stream error path: parsed message
              -- first, raw body head (cap 400) as the fallback
              local body = type(res.body) == "string" and res.body or ""
              local okParse, parsed = pcall(noctalia.json.decode, body)
              local harvested = okParse and apiErrorMessage(parsed) or nil
              if harvested == nil or harvested == "" then harvested = body:sub(1, 400) end
              noctalia.log("esper: API error HTTP " .. tostring(result.status) .. " body: " .. tostring(harvested):sub(1, 400))
              if M.effortRetries < EFFORT_RETRY_MAX and learnEffortRejection(model, harvested) then
                M.effortRetries += 1
                chatPass(true)
                return
              end
              failChat(nil, harvested ~= "" and harvested or ("HTTP " .. tostring(result.status)))
            end)
            return
          end
          -- no replay body could be built: fall through to the plain fail below
        end
        noctalia.log("esper: API error HTTP " .. tostring(result.status) .. " body: " .. tostring(detail or ""):sub(1, 400))
        -- a 400 naming reasoning_effort means this model rejects that value:
        -- bounded retries: each learned rejection snaps to the next candidate
        -- and retries, up to EFFORT_RETRY_MAX per turn, so a model that
        -- rejects reasoning_effort entirely converges to "default" within
        -- one turn
        if M.effortRetries < EFFORT_RETRY_MAX and learnEffortRejection(model, detail) then
          M.effortRetries += 1
          chatPass(true)
          return
        end
        failChat(nil, detail or ("HTTP " .. tostring(result.status)))
        return
      end
      handleCompletion({ content = M.streamBuf, tool_calls = streamToolsArray() })
    end
    onLine = function(line)
      if rec.resolved then return end
      -- envelope=1: a provider >= 400 never reaches this stream as a status.
      -- The daemon answers 200 always, puts the failure in this one event and
      -- closes right after, so onClose lands on an already-resolved rec.
      local rerr = isRelay and defs.daemonRelayError(line) or nil
      if rerr ~= nil then
        rec.resolved = true
        M.streamHandle = nil
        noctalia.state.set(SK.stream, "")
        local detail = tostring(rerr.body or ""):sub(1, 400)
        if rerr.status == 0 then
          noctalia.log("esper: daemon relay error: " .. detail)
        else
          noctalia.log("esper: API error HTTP " .. tostring(rerr.status) .. " body: " .. detail)
        end
        -- same learn-or-fail tail as the harvest replay: a rejecting model
        -- learns its effort opt-out mid-stream
        if M.effortRetries < EFFORT_RETRY_MAX and learnEffortRejection(model, detail) then
          M.effortRetries += 1
          chatPass(true)
          return
        end
        failChat(nil, detail ~= "" and detail or ("HTTP " .. tostring(rerr.status)))
        return
      end
      handleStreamLine(line)
      -- per-line activity stamp: this is what turns the watchdog from a
      -- hard 60s cap into an idle timeout (see defs.chatStreamExpired)
      rec.lastActivity = os.time()
    end
    local handle = nil
    if not forceNonStream then
      handle = noctalia.httpStream(req, onLine, onClose)
      if handle == nil and isRelay then
        -- the loopback stream could not even start (load-bearing: no direct
        -- downgrade). A refused connect never calls back on this shell, so fail
        -- immediately and heal the cache for later passes (chatPass never
        -- probes itself).
        probeDaemon()
        rec.resolved = true
        M.streamHandle = nil
        noctalia.state.set(SK.stream, "")
        failChat(rec, "daemon down - chat requires the daemon")
        return
      end
    end
    M.streamHandle = handle
    local function onNonStreamRes(res)
      if rec.resolved then return end
      rec.resolved = true
      noctalia.state.set(SK.stream, "")
      if not res.ok or res.status >= 400 then
        noctalia.log("esper: API error HTTP " .. tostring(res.status) .. " body: " .. tostring(res.body or ""):sub(1, 400))
        local data = noctalia.json.decode(res.body or "")
        local msg = apiErrorMessage(data)
        -- same 400-learning as the stream path (bounded effort retries per
        -- turn, see EFFORT_RETRY_MAX); fall back to the raw body head when
        -- no message parsed (cap: the callback has a ~25ms CPU budget,
        -- don't lowercase a huge body)
        if M.effortRetries < EFFORT_RETRY_MAX and learnEffortRejection(model, msg
          or (type(res.body) == "string" and res.body:sub(1, 4000) or nil)) then
          M.effortRetries += 1
          chatPass(true)
          return
        end
        failChat(nil, msg or ("HTTP " .. tostring(res.status)))
        return
      end
      local data = noctalia.json.decode(res.body or "")
      if type(data) ~= "table" or type(data.choices) ~= "table" or type(data.choices[1]) ~= "table" or type(data.choices[1].message) ~= "table" then
        failChat(nil, "invalid response body")
        return
      end
      if type(data.usage) == "table" then
        M.lastUsage = {
          prompt = tonumber(data.usage.prompt_tokens) or 0,
          completion = tonumber(data.usage.completion_tokens) or 0,
          total = tonumber(data.usage.total_tokens) or 0,
        }
        publishCtx() -- real usage landed: the counter switches to exact totals
      end
      local fr = data.choices[1].finish_reason
      if type(fr) == "string" and fr ~= "" then M.finishReason = fr end
      handleCompletion(data.choices[1].message)
    end
    -- non-stream send: envelope=0 (status passthrough) on the relay; a
    -- transport failure fails honestly (load-bearing: no direct downgrade)
    local function sendNonStream()
      local nreq = relayReq(config, "/chat/completions", 0)
      nreq.method = "POST"
      body.stream = false
      nreq.body = noStreamBody or noctalia.json.encode(body)
      req = nreq -- onClose's harvest replay reuses req.url / req.headers
      noctalia.http(nreq, function(res)
        if type(res) ~= "table" or res.ok ~= true then
          -- load-bearing: no direct downgrade on relay transport failure
          probeDaemon() -- heal the port/token cache for later passes
          failChat(nil, "daemon down - chat requires the daemon")
          return
        end
        onNonStreamRes(res)
      end)
    end
    if handle == nil then sendNonStream() end
  end
  if not (visionPass and imgCount > 0) then
    sendBodies(encoded, nil, nil) -- small body: the inline encode above is budget-safe
    return
  end
  -- multimodal turn: the daemon assembles the real request bodies
  -- (POST /chat/compose, PROTOCOL 13 - the old spawned-python COMPOSE_SCRIPT).
  -- The template carries only short attachment file paths; the daemon
  -- base64-encodes the stored files and splices the data: URLs in, writing
  -- both body variants to files. History images ride newest-first under
  -- HISTORY_IMAGE_BUDGET_BYTES (raw on-disk bytes): the newest image turn
  -- always keeps all its images, older turns drop once over budget. The VM
  -- does one native readFile per body - multi-MB strings are never built in
  -- the callback (the ~25ms CPU budget kills them; that was the 1.30.0
  -- budget-kill bug).
  M.reqSeq = (M.reqSeq or 0) + 1
  local dir = noctalia.pluginDataDir()
  if type(dir) ~= "string" or dir == "" then dir = "/tmp" end
  local seq = tostring(M.reqSeq)
  local templatePath = dir .. "/esper-req-" .. seq .. ".tmp"
  local outStreamPath = dir .. "/esper-req-" .. seq .. "-stream.tmp"
  local outNoStreamPath = dir .. "/esper-req-" .. seq .. "-nostream.tmp"
  local root = attachmentsRoot() or (dir .. "/attachments")
  local function cleanupReq()
    pcall(noctalia.removeFile, templatePath)
    pcall(noctalia.removeFile, outStreamPath)
    pcall(noctalia.removeFile, outNoStreamPath)
  end
  noctalia.writeFile(templatePath, encoded)
  relay.relayPost("chat compose", "/chat/compose", {
    template = templatePath:match("([^/]+)$"),
    out_stream = outStreamPath:match("([^/]+)$"),
    out_nostream = outNoStreamPath:match("([^/]+)$"),
    root = root,
    budget = defs.HISTORY_IMAGE_BUDGET_BYTES,
  }, function(status, body)
    if M.cancelled then cleanupReq() return end -- turn was cancelled while composing
    if status ~= 200 then
      cleanupReq()
      noctalia.log("esper: request compose failed status=" .. tostring(status) .. " body=" .. truncUtf8(body or "", 200))
      failChat(nil, "request compose failed")
      return
    end
    local report = noctalia.json.decode(body or "")
    if type(report) == "table" then
      local missing = type(report.missing) == "table" and report.missing or nil
      local dropped = type(report.budget_dropped) == "table" and report.budget_dropped or nil
      if type(missing) == "table" then
        for _, p in ipairs(missing) do
          if type(p) == "string" then
            noctalia.log("esper: image attachment not sent (file missing): " .. p)
          end
        end
      end
      if type(dropped) == "table" then
        for _, p in ipairs(dropped) do
          if type(p) == "string" then
            noctalia.log("esper: image attachment not sent (history image budget): " .. p)
          end
        end
      end
    end
    -- stage 6a: when the daemon is live, the /chat/stream hop takes the composed
    -- stream body as a FILE (bare name), reads it and deletes it itself, so the
    -- multi-MB string is never built in the VM. The non-stream variant is still
    -- read here (the harvest replay and the non-stream retry need the string).
    local useRelayFile = daemonRelayReady() and not forceNonStream
      and defs.daemonChatStreamUrl(M.daemonPort) ~= nil
    local streamBody = nil
    local noStreamBody = noctalia.readFile(outNoStreamPath)
    pcall(noctalia.removeFile, templatePath)
    if useRelayFile then
      pcall(noctalia.removeFile, outNoStreamPath)
      -- outStreamPath is handed to the daemon, which deletes it after reading
    else
      streamBody = noctalia.readFile(outStreamPath) -- one native read of the composed body
      cleanupReq()
    end
    if (not useRelayFile and (type(streamBody) ~= "string" or streamBody == ""))
      or type(noStreamBody) ~= "string" or noStreamBody == "" then
      if not useRelayFile then cleanupReq() end
      noctalia.log("esper: request compose produced an unreadable body file")
      failChat(nil, "request compose failed (unreadable body)")
      return
    end
    sendBodies(streamBody, noStreamBody, useRelayFile and (outStreamPath:match("([^/]+)$")) or nil)
  end, { budget = 30, timeout_ms = 30000 })
end

cancel = function()
  local st = noctalia.state.get(SK.status)
  if not M.busy and st ~= "speaking" then return end
  M.cancelled = true
  M.toolBatch = nil -- abandoned tool round; the update() watchdog must not fire on it later
  abortStreamTts() -- stop streaming TTS: bump gen, kill playback, clear the session
  M.ttsGen = (M.ttsGen or 0) + 1
  killTtsPlayer() -- stop TTS playback when the user hits stop while speaking
  local h = M.streamHandle
  M.streamHandle = nil
  if h then pcall(function() h.stop() end) end
  for _, rec in ipairs(M.active) do
    if (rec.kind == "chat" or rec.kind == "tts") and not rec.resolved then rec.resolved = true end
  end
  if (st == "speaking" or st == "recording" or st == "transcribing" or st == "listening") and not M.busy then
    if st == "recording" then killRecorder() end
    if st == "listening" then stopLiveSTT() end -- cancel just stops the mic; the partial is delivered by the record-watch stop path
    if st == "recording" or st == "transcribing" then
      if M.recordRec then M.recordRec.resolved = true M.recordRec = nil end
      noctalia.state.set(SK.recording, false)
    end
    setStatus("idle")
    setCurrentTool("")
    return
  end
  local partial = M.streamBuf
  local reasoning = M.reasoningBuf
  if type(reasoning) ~= "string" or not reasoning:match("%S") then reasoning = nil end
  local tools = streamToolsArray()
  M.streamBuf = ""
  M.reasoningBuf = ""
  M.reasoningCarry = ""
  M.streamTools = {}
  noctalia.state.set(SK.stream, "")
  noctalia.state.set(SK.reasoning, "")
  local thinkSecs = math.max(0, (M.firstReplyAt or os.time()) - (M.submitAt or os.time()))
  if partial ~= "" then
    addMessage("assistant", partial, { thinkSecs = thinkSecs, reasoning = reasoning })
  elseif #tools > 0 then
    addMessage("assistant", "(Stopped while calling tools.)", { thinkSecs = thinkSecs, reasoning = reasoning })
  else
    addMessage("assistant", "(Stopped.)", { thinkSecs = thinkSecs, reasoning = reasoning })
  end
  M.busy = false
  M.passQueued = false -- the user killed this turn: a queued pass must not fire after it
  setStatus("idle")
  noctalia.state.set(SK.stream_stats, false)
  setCurrentTool("")
end

-- per-turn bookkeeping reset shared by submit and regenerateAt
local function resetTurnState()
  M.turns = 0
  M.apiError = nil
  M.cancelled = false
  M.nonStreamTried = false
  M.effortRetries = 0
  M.finishReason = nil
  M.toolVerdict = nil
  M.notifyTurnCount = 0 -- B4 per-turn notification cap resets each user turn
  M.reasoningCarry = "" -- a carried CoT never crosses a turn boundary
  M.passQueued = false -- a fresh submit/regenerate supersedes any stale queued pass
  M.submitAt = os.time()
  M.firstReplyAt = nil
  if statsTask then statsTask.last = 0 end
  noctalia.state.set(SK.stream_stats, false)
end

submit = function(text, chips)
  -- empty text is fine when attach chips ride along (long paste staged as a
  -- file chip with nothing typed next to it)
  if type(text) ~= "string" or (text == "" and (type(chips) ~= "table" or #chips == 0)) then return end
  if M.busy or M.prepping then return end -- input stays editable while busy; just ignore the submit
  abortStreamTts() -- drop any stale streaming-TTS session from a previous turn
  resetTurnState()
  local function finalize(userText, attachments, displayText)
    M.prepping = false
    M.preppingSince = 0
    -- chip-only send where every chip was refused upstream: nothing to send
    if userText == "" and (type(attachments) ~= "table" or #attachments == 0) then
      addNotice("(Nothing to send - the attachment was refused and not sent.)")
      return
    end
    if type(attachments) == "table" and #attachments > 0 then
      -- display carries only what the user typed (plus a bare filename line on
      -- a chip-only send): the UNTRUSTED attachment block stays in the API
      -- content but never renders in the chat bubble (or in a code fence)
      local display = type(displayText) == "string" and displayText or ""
      if display == "" then
        local names = {}
        for _, a in ipairs(attachments) do
          if type(a) == "table" and a.kind == "file" then table.insert(names, tostring(a.name or "file")) end
        end
        if #names > 0 then display = "📎 " .. table.concat(names, ", ") end
      end
      local extra = { attachments = attachments }
      if display ~= "" and display ~= userText then extra.display = display end
      addMessage("user", userText, extra)
    else
      addMessage("user", userText)
    end
    M.busy = true
    chatPass()
  end
  if type(chips) == "table" and #chips > 0 then
    M.prepping = true -- block re-entrant submits while chips are processed
    M.preppingSince = os.time()
    prepareChips(chips, text, finalize)
  else
    finalize(text, nil)
  end
end

-- regenerate the reply to the user turn below message i: drop the assistant
-- message at i and everything after it (tool rounds belong to the deleted
-- tail), cut back to the prompting user message, and re-run the turn
local function regenerateAt(i)
  if M.busy or M.prepping then return end -- a live turn owns the conversation; ignore
  local msgs = M.conversation
  local target = msgs[i]
  if type(target) ~= "table" or target.role ~= "assistant" or target.notice == true then return end
  local cut = i - 1
  while cut >= 1 and (type(msgs[cut]) ~= "table" or msgs[cut].role ~= "user" or msgs[cut].notice == true) do
    cut = cut - 1
  end
  if cut < 1 then return end -- no user turn above: nothing to regenerate from
  local trimmed = {}
  for j = 1, cut do table.insert(trimmed, msgs[j]) end
  M.conversation = trimmed
  publishMessages()
  saveHistory()
  abortStreamTts()
  resetTurnState()
  M.busy = true
  chatPass()
end

-- delete a user message AND every model turn answering it: remove messages
-- [i, j) where j is the next user message after i (or the end of the chat),
-- so later exchanges stay intact; the removal hits history.json too, so the
-- deleted exchange never reaches the API context again
local function deleteMessageAt(i)
  if M.busy or M.prepping then return end
  local msgs = M.conversation
  local target = msgs[i]
  if type(target) ~= "table" or target.role ~= "user" or target.notice == true then return end
  local j = #msgs + 1
  for k = i + 1, #msgs do
    if type(msgs[k]) == "table" and msgs[k].role == "user" and msgs[k].notice ~= true then j = k break end
  end
  local trimmed = {}
  for k = 1, #msgs do
    if k < i or k >= j then table.insert(trimmed, msgs[k]) end
  end
  M.conversation = trimmed
  publishMessages()
  publishConversations() -- the live chip's count/title moved
  saveHistory()
end

local function isCompanionModel(m)
  if type(m) ~= "table" or type(m.id) ~= "string" or m.id == "" then return false end
  if m.archived == true then return false end
  local id = m.id:lower()
  if id:find("embed", 1, true) or id:find("ocr", 1, true) or id:find("moderat", 1, true)
    or id:find("classif", 1, true) or id:find("codestral", 1, true) or id:find("voxtral", 1, true) then
    -- voxtral is audio (transcription/TTS): it may report completion_chat but
    -- must never appear in the chat model picker
    return false
  end
  local caps = m.capabilities
  if type(caps) ~= "table" then return true end
  if caps.completion_chat == false then return false end
  if caps.function_calling == false then return false end
  return true
end

local function fetchModels()
  local config = cfg()
  if config.apiKey == "" then
    noctalia.state.set(SK.models, {})
    return
  end
  syncDaemonKeys(config)
  -- relay when live, one-shot direct retry on a transport failure; the callback
  -- body below is unchanged
  local function request()
    if not daemonRelayReady() then
      -- load-bearing: no relay, no call (the caller degrades honestly)
      noctalia.log("esper: relay-only call skipped: daemon not live (load-bearing)")
      if cb then cb(nil) end
      return
    end
    local req = relayReq(config, "/models", 0)
    req.method = "GET"
    noctalia.http(req, function(res)
      if type(res) ~= "table" or res.ok ~= true then
        -- load-bearing: no direct retry on relay transport failure
        probeDaemon()
        if cb then cb(nil) end
        return
      end
      if not res.ok or type(res.body) ~= "string" then return end
      local data = noctalia.json.decode(res.body)
      if type(data) ~= "table" or type(data.data) ~= "table" then return end
      local all = {}
      for _, m in ipairs(data.data) do
        if type(m) == "table" and type(m.id) == "string" and m.id ~= "" then
          table.insert(all, m)
        end
      end
      local models = {}
      for _, m in ipairs(all) do
        if isCompanionModel(m) then table.insert(models, m.id) end
      end
      if #models == 0 then
        for _, m in ipairs(all) do table.insert(models, m.id) end
      end
      table.sort(models)
      -- picker display list: entries { id = raw id, label = display label }.
      -- Presets first in MODEL_PRESETS table order, ONE entry per preset: the
      -- bucket of present ids matching the preset is resolved to a single
      -- canonical id (the family's -latest alias when the bucket has one, since
      -- it tracks the current served version; else the first sorted id), so
      -- version-pinned ids and aliases do not render as duplicate labels.
      -- Unknown companion models follow, sorted, one entry per id by raw id.
      -- Deprecated/hidden ids (MODEL_PRESETS_HIDDEN) are dropped from the picker.
      local shown = {}
      for _, id in ipairs(models) do
        if not defs.isHiddenModel(id) then table.insert(shown, id) end
      end
      if #shown == 0 then shown = models end -- never publish an empty picker
      local byPreset = {} -- preset.id -> { ids in sorted order }
      local unknown = {}
      for _, id in ipairs(shown) do
        local p = defs.presetFor(id)
        if p then
          local bucket = byPreset[p.id]
          if not bucket then bucket = {} byPreset[p.id] = bucket end
          table.insert(bucket, id)
        else
          table.insert(unknown, id)
        end
      end
      local display = {}
      for _, p in ipairs(defs.MODEL_PRESETS) do
        local bucket = byPreset[p.id]
        if bucket then
          -- canonical id: prefer the -latest alias, else the first sorted id
          -- (buckets are built from the sorted id list, so bucket[1] is stable)
          local canonical = bucket[1]
          for _, id in ipairs(bucket) do
            if id:sub(-7) == "-latest" then canonical = id break end
          end
          table.insert(display, { id = canonical, label = p.label })
        end
      end
      for _, id in ipairs(unknown) do table.insert(display, { id = id, label = id }) end
      noctalia.state.set(SK.models, display)
      -- a persisted hidden id stays usable: it is not offered in the picker, but
      -- it still counts as known so fetchModels does not switch away from it
      local current = noctalia.state.get(SK.model)
      local known = false
      for _, m in ipairs(models) do
        if m == current then known = true break end
      end
      if not known then
        local pick = nil
        local wanted = config.model
        if wanted ~= "" then
          for _, m in ipairs(models) do
            if m == wanted then pick = m break end
          end
          if pick == nil then
            local lower = wanted:lower()
            for _, m in ipairs(models) do
              if string.find(m:lower(), lower, 1, true) then pick = m break end
            end
          end
        end
        if pick == nil and config.endpoint:find("mistral", 1, true) then
          -- name-based default only makes sense for Mistral's own API (another
          -- provider's model list has no mistral-* ids); prefer Small 4 (the
          -- default chat model), then the GLM flash tier (cheapest tool-caller),
          -- then large
          for _, m in ipairs(models) do
            if string.find(m, "mistral-small-latest", 1, true) then pick = m break end
          end
          if pick == nil then
            for _, m in ipairs(models) do
              if string.find(m, "zai-glm-5-3-flash", 1, true) then pick = m break end
            end
          end
          if pick == nil then
            for _, m in ipairs(models) do
              if string.find(m, "mistral-large-latest", 1, true) then pick = m break end
            end
          end
        end
        noctalia.log("esper: active model no longer served, switching to: " .. tostring(pick or models[1]))
        noctalia.state.set(SK.model, pick or models[1])
      end
    end)
  end
  request()
end

-- bind the extracted modules' functions to the locals this file calls, and
-- hand the modules their cross-module forwarders (all before any watcher fires)
probeDaemon = daemonMod.probeDaemon
refreshDaemon = daemonMod.refreshDaemon
syncDaemonKeys = daemonMod.syncDaemonKeys
daemonRelayReady = daemonMod.daemonRelayReady
subscribeDaemonEvents = daemonMod.subscribeDaemonEvents
syncRemindersToDaemon = daemonMod.syncRemindersToDaemon
pushProposal = proposalsMod.pushProposal
publishProposal = proposalsMod.publishProposal
notifyFileWritten = notifyMod.notifyFileWritten
notifyUser = notifyMod.notifyUser
notifyTurnDone = notifyMod.notifyTurnDone
onDaemonEventLine = notifyMod.onDaemonEventLine
statFile = attachmentsMod.statFile
prepareChips = attachmentsMod.prepareChips
loadEffort = effortMod.loadEffort
saveEffort = effortMod.saveEffort
learnEffortRejection = effortMod.learnEffortRejection
EFFORT_RETRY_MAX = effortMod.EFFORT_RETRY_MAX
EFFORT_VALUES = effortMod.EFFORT_VALUES
D.probeDaemon = probeDaemon
D.refreshDaemon = refreshDaemon
D.syncDaemonKeys = syncDaemonKeys
D.daemonRelayReady = daemonRelayReady
D.subscribeDaemonEvents = subscribeDaemonEvents
D.syncRemindersToDaemon = syncRemindersToDaemon
D.userTools = userTools
D.skills = skills
D.scanMcpTools = function() scanMcpTools() end
D.scanSkills = function() scanSkills() end
D.ensureMemoryLoaded = function() memory.ensureMemoryLoaded() end
D.ensureRemindersLoaded = function() memory.ensureRemindersLoaded() end
D.ensureSemCacheLoaded = function() web.ensureSemCacheLoaded() end
D.syncToolToggles = function() syncUserToolToggles() end
D.tr = tr
D.reminderSweep = reminderSweep
D.onDaemonEventLine = onDaemonEventLine
-- forwarders for attachments.luau's cross-module calls
D.attachmentsDirFor = attachmentsDirFor
D.attachmentsRoot = attachmentsRoot
D.pruneAttachments = pruneAttachments
D.normalizeToolPath = normalizeToolPath
D.prepareChips = prepareChips

-- expose entry functions to the modules (called via D.* at runtime only)
D.cfg = cfg
D.setStatus = setStatus
D.setCurrentTool = setCurrentTool
D.publishMessages = publishMessages
D.publishCtx = function() if publishCtx then publishCtx() end end
D.addMessage = addMessage
D.addNotice = addNotice
D.apiHeaders = apiHeaders
D.generateTitle = generateTitle
D.classifyMemoryTopics = classifyMemoryTopics
D.chatPass = chatPass
D.cancel = cancel
D.submit = submit
D.embedTexts = web.embedTexts
D.cosine = web.cosine
D.looksLikeSecret = web.looksLikeSecret
D.scrubSecrets = web.scrubSecrets
D.scrubAtRest = web.scrubAtRest -- memoized scrub for the at-rest write paths (memory/history)
D.markScrubbed = web.markScrubbed -- trust disk-written strings without rescanning (loaders)
D.statFile = statFile
D.pushProposal = pushProposal
D.publishProposal = publishProposal
D.pure = pure
-- call-time forwarder: approvalSettled is assigned right before the
-- tool_approve watch, which is AFTER this block runs
D.approvalSettled = function(...) return approvalSettled(...) end
D.trackCall = web.trackCall
-- silent heal of the cached daemon port/token, reachable from web.luau (the
-- hop cooldown calls it after a lost relay hop, exactly like the chat-stream
-- relay-loss paths below)
D.reprobeDaemon = function() probeDaemon() end
D.notifyUser = notifyUser
D.reminderAdd = reminderAdd

D.safe.watch("send", SK.send, function(v)
  if type(v) == "table" and type(v.text) == "string" then
    -- a chip-only send (long paste staged as a file chip) may carry empty text
    local chips = type(v.chips) == "table" and v.chips or nil
    if v.text ~= "" or (chips ~= nil and #chips > 0) then
      submit(v.text, chips)
    end
  end
end)

-- panel per-message actions: regen_msg carries the assistant message index to
-- regenerate, del_msg the user message index to delete (with its replies)
D.safe.watch("regen_msg", SK.regen_msg, function(v)
  local i = tonumber(v)
  -- The consume-set echoes back through this very watch (watches deliver own
  -- sets), so it must be gated on a real payload: an unconditional consume
  -- set re-delivers false, sets again, and loops ~275k/s forever — the
  -- 2026-12-06 CPU storm: two pegged threads, zero log lines, until the VM
  -- is recreated; a hot-reload re-arms it because a fresh watch is delivered
  -- the current value.
  if i == nil then return end
  noctalia.state.set(SK.regen_msg, false)
  regenerateAt(i)
end)

D.safe.watch("del_msg", SK.del_msg, function(v)
  local i = tonumber(v)
  if i == nil then return end -- same echo loop as regen_msg; see the comment there
  noctalia.state.set(SK.del_msg, false)
  deleteMessageAt(i)
end)

D.safe.watch("stop", SK.stop, function(v)
  if v then
    noctalia.state.set(SK.stop, false)
    cancel()
  end
end)

D.safe.watch("clear", SK.clear, function(v)
  if v then
    M.conversation = {}
    M.activeConvId = nil
    M.turns = 0
    M.busy = false
    M.passQueued = false -- cleared chat: drop any queued pass with the history it was built on
    M.streamBuf = ""
    M.reasoningBuf = ""
    M.reasoningCarry = ""
    M.streamTools = {}
    M.searchCache = {}
    M.lastUsage = nil -- stale totals must not leak into the cleared chat's counter
    M.pendingProposals = {} -- drop all pending approvals on a new/cleared chat
    publishProposal() -- and clear the banner the dropped queue left on the state key
    sweepAttachments(defs.LIVE_CONV_ID) -- the cleared live chat's attachments go too
    noctalia.state.set(SK.messages, {})
    noctalia.state.set(SK.stream, "")
    noctalia.state.set(SK.reasoning, "")
    noctalia.state.set(SK.tool_proposal, false)
    noctalia.state.set(SK.clear, false)
    if publishCtx then publishCtx() end
    saveHistory()
    setStatus("idle")
    fetchModels()
  end
end)

D.safe.watch("refresh_models", SK.refresh_models, function(v)
  if v then
    noctalia.state.set(SK.refresh_models, false)
    fetchModels()
  end
end)

-- the panel asks for a fresh published list when the history view is
-- entered (the live chip's count/title only move on this, not per message)
D.safe.watch("refresh_conversations", SK.refresh_conversations, function(v)
  if v then
    noctalia.state.set(SK.refresh_conversations, false)
    publishConversations()
  end
end)

D.safe.watch("archive", SK.archive, function(v)
  if v then
    noctalia.state.set(SK.archive, false)
    archiveCurrent("archive")
  end
end)

D.safe.watch("new_chat", SK.new_chat, function(v)
  if v then
    noctalia.state.set(SK.new_chat, false)
    archiveCurrent("new_chat") -- saves the current chat to history (if any) and clears
  end
end)

D.safe.watch("load_conv", SK.load_conv, function(v)
  if type(v) == "string" and v ~= "" then
    noctalia.state.set(SK.load_conv, "")
    -- Resolve the target BEFORE archiving: archiving first meant a stale id (a
    -- chip from a list published before a delete, or an id from a previous
    -- service VM) archived the live chat and then failed to load anything, so
    -- the panel was left on an empty conversation and the chat looked dropped.
    local target = nil
    for _, c in ipairs(M.conversations) do
      if type(c) == "table" and c.id == v then target = c break end
    end
    if target == nil then
      noctalia.log("esper: load_conv for unknown conversation id " .. tostring(v) .. " (ignored, live chat kept)")
      addNotice("(That conversation is no longer in the history list.)")
      return
    end
    archiveCurrent("load_conv") -- archive the live chat first so switching is lossless
    loadConversation(v)
  end
end)

D.safe.watch("delete_conv", SK.delete_conv, function(v)
  if type(v) == "string" and v ~= "" then
    noctalia.state.set(SK.delete_conv, "")
    deleteConversation(v)
  end
end)

-- history pin toggle from the panel: the panel sends the conv id, memory.luau
-- owns the flag and republishes SK.conversations
D.safe.watch("pin_conv", SK.pin_conv, function(v)
  if type(v) == "string" and v ~= "" then
    noctalia.state.set(SK.pin_conv, "")
    memory.toggleConvPinned(v)
  end
end)


local function exportConversation(id)
  local msgs, title
  if id == defs.LIVE_CONV_ID then
    msgs = M.conversation
    for _, m in ipairs(M.conversation) do
      if type(m) == "table" and m.role == "user" then
        -- the export title comes from the bubble text, never from the
        -- API-only attachment blocks in content
        local shown = userDisplayOf(m)
        if shown:match("%S") then
          title = truncUtf8(shown:gsub("%s+", " "), CONV_TITLE_MAX)
          break
        end
      end
    end
  else
    for _, c in ipairs(M.conversations) do
      if c.id == id then msgs, title = c.messages, c.title break end
    end
  end
  if type(msgs) ~= "table" or #msgs == 0 then
    addNotice(tr("service", "notice_export_empty", "Nothing to export yet."))
    return
  end
  local ws = fileWrite.workspaceDir()
  if ws == "" then
    addNotice(tr("service", "notice_export_no_workspace", "Export failed: no usable workspace dir configured."))
    return
  end
  local path = ws .. "/esper-export-" .. os.date("%Y%m%d-%H%M%S") .. ".md"
  local md = buildMarkdown(title, msgs)
  -- auto-run write inside the workspace zone; the WROTE result feeds the
  -- existing notifyFileWritten toast, so Open / Show-in-folder work on it
  fileWrite.perform(path, md, function(output)
    notifyFileWritten(output)
    addNotice(tr("service", "notice_export_done", "Exported to ") .. path)
  end, "export")
end

D.safe.watch("export_conv", SK.export_conv, function(v)
  if type(v) == "string" and v ~= "" then
    noctalia.state.set(SK.export_conv, "")
    exportConversation(v)
  end
end)

-- the panel marks notifications as seen on open (widget indicator reset)
D.safe.watch("notices_seen", SK.notices_seen, function(v)
  if v then
    noctalia.state.set(SK.notices_seen, false)
    M.noticesUnseen = 0
    noctalia.state.set(SK.notices_unseen, 0)
  end
end)

D.safe.watch("forget_memory", SK.forget_memory, function(v)
  if type(v) == "string" and v ~= "" then
    noctalia.state.set(SK.forget_memory, "")
    memoryForget(v)
  end
end)

-- panel memory-chip inline edit: { key, content } upserts the entry by key;
-- memorySave keeps the existing topic on update, republishes, and re-embeds
D.safe.watch("edit_memory", SK.edit_memory, function(v)
  if type(v) == "table" and type(v.key) == "string" and type(v.content) == "string" then
    noctalia.state.set(SK.edit_memory, "")
    memorySave(v.key, v.content, nil)
  end
end)

D.safe.watch("record", SK.record, function(v)
  -- sentinel values only: resetting to "" re-fires this watch, so never act on the reset value
  if v == "start" then
    noctalia.state.set(SK.record, "")
    -- the Voice-section "Live mic" toggle (tts.json liveMic) dispatches to the
    -- realtime STT bridge; otherwise the push-to-talk recorder
    if type(M.ttsPrefs) == "table" and M.ttsPrefs.liveMic == true then startLiveSTT() else startRecording() end
  elseif v == "stop" then
    noctalia.state.set(SK.record, "")
    -- stop whichever input mode is actually running (the pref may have been
    -- toggled mid-session); a live session delivers its caption text
    -- synchronously - no server round-trip, the bridge's wrap-up only stops the mic
    if noctalia.state.get(SK.stt_live_session) == true then
      local partial = stopLiveSTT()
      if type(partial) == "string" and partial ~= "" then
        deliverLiveTranscript(partial) -- what the caption showed
      end
    else
      stopRecording()
    end
  end
end)

D.safe.watch("tools", SK.tools, function(v)
  if type(v) ~= "table" then return end
  local encoded = noctalia.json.encode(v)
  if encoded == M.toolsLastPublished then return end
  local enabled = {}
  for _, id in ipairs(TOOL_IDS) do
    enabled[id] = v[id] ~= false
  end
  -- user-defined tool ids must be normalized too, or a panel toggle for one is
  -- silently dropped here and the row flips back on the next render
  for _, id in ipairs(userTools.ids()) do
    enabled[id] = v[id] ~= false
  end
  for _, id in ipairs(mcpTools.ids()) do
    enabled[id] = v[id] ~= false
  end
  -- skill toggles ride the same map (phase 3), so they must be normalized here
  -- too or a panel toggle for a skill is silently dropped and flips back
  for _, id in ipairs(skills.ids()) do
    enabled[id] = v[id] ~= false
  end
  M.tools = { enabled = enabled }
  saveTools()
  publishTools()
end)

-- panel Refresh button in the Tools section: a NONCE (os.time()), not a bare
-- true, so pressing it twice always writes a different value (identical sets
-- are swallowed by the state layer)
D.safe.watch("tools_rescan", SK.tools_rescan, function(v)
  local n = tonumber(v)
  if n == nil then return end
  if M.lastUserToolsScan ~= nil and n <= M.lastUserToolsScan then return end
  M.lastUserToolsScan = n
  scanUserTools()
  scanMcpTools()
  scanSkills()
end)

-- The daemon has no settings-panel section any more (removed 1.72.0): since
-- the 2026-12-03 load-bearing policy the BOOT probe auto-installs / restarts
-- once (see probeDaemon), and the stale refresh in probeDaemon maintains an
-- installed unit - no manual install button is needed.

-- PROTOCOL 13 utility channel: the panel (a separate VM) asks for daemon-side
-- fs/clipboard/portal work with PREFIX.."fs_req" = { id, path, body }; we fire
-- it on the loopback relay and answer PREFIX.."fs_resp" = { id, status, body }.
-- Large payloads (paste text, history NDJSON) come back as a data-dir FILE
-- name in the body - the panel reads those natively, nothing big crosses state.
D.safe.watch("fs_req", SK.fs_req, function(v)
  if type(v) ~= "table" then return end
  local id = tonumber(v.id)
  local path = type(v.path) == "string" and v.path or ""
  local body = type(v.body) == "table" and v.body or {}
  noctalia.state.set(SK.fs_req, false) -- consume
  if not id or not path:match("^/[A-Za-z0-9/_-]+$") then return end
  relay.relayPost("fs:" .. path, path, body, function(status, respBody)
    noctalia.state.set(SK.fs_resp, { id = id, status = status, body = respBody })
  end, { budget = 30, timeout_ms = 30000 })
end)

D.safe.watch("providers", SK.providers, function(v)
  if type(v) ~= "table" or type(v.order) ~= "table" then return end
  -- guard against the state.set echo: skip if identical to what we last published
  local encoded = noctalia.json.encode(v)
  if encoded == M.providersLastPublished then return end
  M.providers = {
    order = v.order,
    enabled = type(v.enabled) == "table" and v.enabled or {},
    keys = type(v.keys) == "table" and v.keys or {},
    deepFetch = (v.deepFetch == "tavily" or v.deepFetch == "exa") and v.deepFetch or "off",
  }
  saveProviders()
  publishProviders()
end)

D.safe.watch("speak", SK.speak, function(v)
  if type(v) == "string" and v ~= "" then
    noctalia.state.set(SK.speak, "")
    speakText(v)
  end
end)

-- One resolved proposal ends in exactly one approvalSettled() call (the
-- feedback sites below and tools.luau's fileWrite.approve all route through
-- it). Inside an approve-all batch (M.approvalBatch) the LAST settled proposal
-- starts the chat pass, so N approvals in one click produce one pass over all
-- N results. The continuation is never DROPPED: while a turn is live
-- (streaming its provisional answer, or between tool rounds) or a chip prep is
-- in flight, the settle parks the pass in M.passQueued - every turn-end site
-- drains it, and the deliberate drop points (cancel, fresh submit, clear)
-- already clear it. Pre-1.84.0 this was `if not M.busy then chatPass() end`,
-- which silently dropped the settle when the user approved while the turn was
-- still busy: the command ran, the feedback landed in the history, and
-- nothing continued until the next user nudge.
approvalSettled = function()
  local b = M.approvalBatch
  if type(b) == "table" then
    b.remaining = (b.remaining or 1) - 1
    if b.remaining > 0 then return end
    M.approvalBatch = nil
  end
  if defs.approvalSettleAction(M.busy, M.prepping) == "queue" then
    M.passQueued = true
  else
    chatPass()
  end
end

-- resolve one pending proposal (approve or reject) and feed the outcome back
-- to the model; every feedback path ends in approvalSettled()
local function resolveProposal(p, approve)
  if p.kind == "write" or p.kind == "edit" then
    if approve == true then
      fileWrite.approve(p)
    else
      -- display carries only the short user-facing line; the full feedback
      -- text stays in content for the API and never renders as a code block
      addMessage("user", "I rejected this file " .. (p.kind == "edit" and "edit" or "write") .. " in the panel:\n" .. tostring(p.path) .. "\nIt was not applied. Do not retry or re-propose it. If you cannot proceed without it, ask me what to do instead.",
        { display = "✘ Rejected file " .. (p.kind == "edit" and "edit" or "write") .. ": " .. truncUtf8(tostring(p.path), 100) })
      approvalSettled()
    end
    return
  end
  if p.kind == "user_tool" then
    if approve == true then
      -- re-validate the arguments and rebuild the argv from the manifest on
      -- disk NOW: a hot reload, a rescan or an edited file can all change the
      -- manifest between proposal and approval, and only what validates at
      -- this moment may run (same rule as the validateRunCmd re-check below)
      userTools.runApproved(p.toolId, p.args, function(output)
        noctalia.log("esper: user tool approved: " .. tostring(p.toolId))
        -- display as a tool result (orphaned from the API view, display-only)
        addMessage("tool", output, { tool_call_id = p.tcId, name = tostring(p.toolId) })
        -- and hand the output to the model as a fresh user turn, then continue
        addMessage("user", "I approved and ran this tool in the panel: " .. tostring(p.toolId) .. "\n\nOutput:\n```\n" .. truncUtf8(output, 4000) .. "\n```",
          { display = "✔ Ran tool: " .. tostring(p.toolId) })
        approvalSettled()
      end)
    else
      noctalia.log("esper: user tool rejected: " .. tostring(p.toolId))
      addMessage("user", "I rejected this tool in the panel:\n" .. tostring(p.toolId) .. "\nIt did not run. Do not retry or re-propose it. If you cannot proceed without it, ask me what to do instead.",
        { display = "✘ Rejected tool: " .. tostring(p.toolId) })
      approvalSettled()
    end
    return
  end
  if p.kind == "mcp" then
    if approve == true then
      -- re-resolve the record and re-validate the arguments against the
      -- CURRENT MCP roster: a rescan or daemon refresh between proposal and
      -- approval can change both (same rule as the user_tool re-check above)
      mcpTools.runApproved(p.toolId, p.args, function(output)
        noctalia.log("esper: mcp tool approved: " .. tostring(p.toolId))
        addMessage("tool", output, { tool_call_id = p.tcId, name = tostring(p.toolId) })
        addMessage("user", "I approved and ran this MCP tool in the panel: " .. tostring(p.toolId) .. "\n\nOutput:\n```\n" .. truncUtf8(output, 4000) .. "\n```",
          { display = "✔ Ran MCP tool: " .. tostring(p.toolId) })
        approvalSettled()
      end)
    else
      noctalia.log("esper: mcp tool rejected: " .. tostring(p.toolId))
      addMessage("user", "I rejected this MCP tool in the panel:\n" .. tostring(p.toolId) .. "\nIt did not run. Do not retry or re-propose it. If you cannot proceed without it, ask me what to do instead.",
        { display = "✘ Rejected MCP tool: " .. tostring(p.toolId) })
      approvalSettled()
    end
    return
  end
  if approve == true then
    -- re-run the validator so approval-time state is what actually gates the
    -- run; the verdict can differ from proposal time (hot reload, plugin update)
    local verdict, reason = validateRunCmd(p.cmd)
    if verdict ~= "blocked" then
      noctalia.log("esper: run_command approved: " .. p.cmd:sub(1, 120))
      runShellCmd(p.cmd, function(output)
        -- display as a tool result (orphaned from the API view, display-only)
        addMessage("tool", output, { tool_call_id = p.tcId, name = "run_command" })
        -- and hand the output to the model as a fresh user turn, then continue
        addMessage("user", "I approved and ran this command in the panel:\n$ " .. p.cmd .. "\n\nOutput:\n```\n" .. truncUtf8(output, 4000) .. "\n```",
          { display = "✔ Ran: $ " .. truncUtf8(tostring(p.cmd), 120) })
        approvalSettled()
        -- the approval IS the gate, and what needs approval (installs, builds)
        -- routinely outlives the read-only tier's 30s cap
      end, toolsMod.APPROVED_RUN_TIMEOUT_MS)
    else
      -- approved, but the re-check hard-blocked it: NOT a user rejection, so
      -- attribute the block to the validator and hand over its reason
      noctalia.log("esper: run_command blocked at approval: " .. p.cmd:sub(1, 120))
      addMessage("user", "I approved this command in the panel, but Esper's safety validator re-checked it and hard-blocked it (" .. tostring(reason or "hard blocklist") .. "):\n$ " .. tostring(p.cmd) .. "\nIt did not run. You have my approval, but this exact command can never run, so do not retry or re-propose it. If you cannot proceed without it, ask me what to do instead.",
        { display = "⛔ Blocked by the safety validator: $ " .. truncUtf8(tostring(p.cmd), 120) })
      approvalSettled()
    end
  else
    noctalia.log("esper: run_command rejected: " .. p.cmd:sub(1, 120))
    addMessage("user", "I rejected this command in the panel:\n$ " .. tostring(p.cmd) .. "\nIt did not run. Do not retry or re-propose it. If you cannot proceed without it, ask me what to do instead.",
      { display = "✘ Rejected: $ " .. truncUtf8(tostring(p.cmd), 120) })
    approvalSettled()
  end
end

D.safe.watch("tool_approve", SK.tool_approve, function(v)
  if type(v) ~= "table" then return end
  noctalia.state.set(SK.tool_approve, false)
  local q = M.pendingProposals or {}
  if v.all == true then
    -- approve/reject the WHOLE queue in one action (banner "Approve all" /
    -- toast approve_all): resolve every pending proposal, then a single chat
    -- pass over all of their results (approvalSettled drains the batch)
    local batch = {}
    for _, qp in ipairs(q) do
      if type(qp) == "table" then table.insert(batch, qp) end
    end
    M.pendingProposals = {}
    publishProposal()
    if #batch == 0 then return end
    M.approvalBatch = { remaining = #batch }
    for _, p in ipairs(batch) do resolveProposal(p, v.approve == true) end
    return
  end
  -- look the proposal up by id in the queue (several can be pending at once),
  -- then advance the banner to the next unresolved proposal
  local p, idx
  for i, qp in ipairs(q) do
    if type(qp) == "table" and qp.id == tostring(v.id or "") then p, idx = qp, i break end
  end
  if not p then
    -- orphaned banner: the id came from a persisted state key published by a
    -- previous service VM whose in-memory queue is gone — clear the banner so
    -- Run/Reject still dismisses it instead of silently doing nothing
    noctalia.state.set(SK.tool_proposal, false)
    return
  end
  table.remove(q, idx)
  publishProposal()
  resolveProposal(p, v.approve == true)
end)

-- toast action buttons: same state contract the panel banner buttons write,
-- so the banner clears through the existing tool_proposal watch either way;
-- buttons only work while the toast is up, the banner stays authoritative.
-- Looked up by name in this entry, and survives hot reloads.
function onApprovalAction(id, context)
  if id == "approve" or id == "reject" then
    noctalia.state.set(SK.tool_approve, { id = tostring(context), approve = id == "approve" })
  elseif id == "approve_all" or id == "reject_all" then
    -- whole-queue verdict from the toast; the banner clears through the same
    -- tool_proposal publish the watch performs either way
    noctalia.state.set(SK.tool_approve, { all = true, approve = id == "approve_all" })
  end
end

-- file-write toast buttons; openPath/revealPath resolve ~ and, called inside
-- an action handler, pass the toast's activation token so the opened window
-- gets focus
function onFileAction(id, path)
  if id == "open" then noctalia.openPath(path) else noctalia.revealPath(path) end
end

-- reply-toast action button: reopen the chat panel (the toast only fires
-- while the panel is closed, so togglePanel always opens it)
function onReplyAction(id)
  if id == "open" then noctalia.togglePanel("nikitapz/esper:chat") end
end

D.safe.watch("refresh_voices", SK.refresh_voices, function(v)
  if v then
    noctalia.state.set(SK.refresh_voices, false)
    scanVoices()
  end
end)

D.safe.watch("pick_voice_file", SK.pick_voice_file, function(v)
  if v then
    noctalia.state.set(SK.pick_voice_file, false)
    pickVoiceFile()
  end
end)

D.safe.watch("clone_voice", SK.clone_voice, function(v)
  if type(v) ~= "table" and type(v) ~= "string" then return end
  noctalia.state.set(SK.clone_voice, false)
  local path, name = v, nil
  if type(v) == "table" then path, name = v.path, v.name end
  noctalia.log("esper: clone_voice received path=" .. tostring(path))
  cloneVoice(path, name)
end)

-- the panel's preset-dropdown trash button sends { id = "...", name = "..." }
-- for the currently selected cloned voice
D.safe.watch("delete_voice", SK.delete_voice, function(v)
  if type(v) ~= "table" or type(v.id) ~= "string" or v.id == "" then return end
  noctalia.state.set(SK.delete_voice, false)
  deleteVoice(v.id, v.name)
end)

D.safe.watch("reasoning_effort", SK.reasoning_effort, function(v)
  if type(v) ~= "string" then return end
  if v ~= "default" and not EFFORT_VALUES[v] then return end
  -- persist into the CURRENT model's slot (never a global): when the model
  -- watch below publishes the new model's own effort, v already equals
  -- M.effortFor(model) and this is a no-op
  local model = noctalia.state.get(SK.model)
  if type(model) ~= "string" or model == "" then return end
  if v == M.effortFor(model) then return end
  M.efforts = type(M.efforts) == "table" and M.efforts or {}
  M.efforts[model] = v
  saveEffort()
end)

-- model switch: publish the new model's own effort (persisted choice, else the
-- preset recommendation) so reasoning_effort always reflects the current model
-- and the panel's effort dropdown follows the model select
D.safe.watch("model", SK.model, function(v)
  if type(v) ~= "string" or v == "" then return end
  noctalia.state.set(SK.reasoning_effort, M.effortFor(v))
end)

D.safe.watch("tts_prefs", SK.tts_prefs, function(v)
  if type(v) ~= "table" then return end
  -- guard against the state.set echo: skip if identical to what we last published
  local encoded = noctalia.json.encode(v)
  if encoded == M.ttsPrefsLastPublished then return end
  -- one normalizer with the panel's publish and the tts.json load: a
  -- hand-rolled rebuild here omitted `stream` once, which silently disabled
  -- streaming TTS until the next plugin reload (audit 2026-12-05)
  M.ttsPrefs = defs.ttsPrefsFrom(v)
  saveTtsPrefs()
  publishTtsPrefs()
end)



-- [[service]] lifecycle (plugin_api 48). onSuspend is best-effort - the
-- system may freeze before it finishes, so never delay the suspend for
-- cleanup. onResume runs after every wake and is the authoritative cleanup,
-- because onSuspend may never have run; the network may still be coming up
-- on resume (state writes only, no big-string parsing, well inside the
-- callback budget - noctalia.nowMs() is wall-clock, so the first update()
-- delta after wake spans the whole sleep and must not be treated as work).
function onSuspend()
  -- stop whatever holds a live socket or recorder, via the same stop paths
  -- the record=stop dispatch uses (not duplicated here), plus TTS playback
  -- and any in-flight stream through cancel() - the PREFIX.."stop" path
  if noctalia.state.get(SK.stt_live_session) == true then stopLiveSTT() else stopRecording() end
  cancel()
end

function onResume()
  -- a session or SSE stream that died mid-sleep leaves the status stuck in a
  -- busy-looking value; clear the stale live-mic session flags and reset the
  -- status - error with a short notice if a chat turn was in flight
  local st = noctalia.state.get(SK.status)
  local stuck = st == "listening" or st == "recording" or st == "transcribing"
    or st == "speaking" or st == "streaming" or st == "thinking"
  if not stuck then return end
  local wasBusy = M.busy
  cancel() -- kill any socket/recorder/player that survived the sleep (no-op when idle)
  noctalia.state.set(SK.stt_live_session, false)
  noctalia.state.set(SK.stt_live, false)
  noctalia.state.set(SK.stt_live_phase, "")
  if wasBusy then
    addNotice("(The chat turn was interrupted by system suspend.)")
    setStatus("error")
  else
    setStatus("idle")
  end
  setCurrentTool("")
end

function onIpc(event, payload)
  if event == "input" and type(payload) == "string" and payload ~= "" then
    submit(payload)
  end
end

-- sweep the M.active call records: a watchdog-expired record is resolved and
-- its onTimeout fired. Chat is idle-based (defs.chatStreamExpired: a live
-- reasoning pass keeps extending its own deadline, the total belt is the only
-- hard cap); the other kinds use the generic budget ladder. Runs every tick,
-- unthrottled - a cheap walk over the few in-flight records.
local function sweepActiveCalls(now)
  local kept = {}
  for _, rec in ipairs(M.active) do
    local expired = nil
    if rec.kind == "chat" then
      -- idle-based: a live reasoning pass keeps extending its own deadline,
      -- the total belt is the only hard cap left
      expired = defs.chatStreamExpired(rec.startedAt, rec.lastActivity, now)
    elseif not rec.resolved and now - rec.startedAt >= (rec.kind == "tts" and 300
      or (rec.kind == "record" and RECORD_MAX_SECONDS)
      or (rec.kind == "WEB FETCH" and WEB_FETCH_TIMEOUT_SECONDS) -- above the 15s hop max-time
      or (rec.kind == "DEEP FETCH" and DEEP_FETCH_TIMEOUT_SECONDS) -- provider extract API call
      or rec.budget -- per-call override (jina search gets more than the default)
      or WEB_TIMEOUT_SECONDS) then
      expired = "limit"
    end
    if expired ~= nil and not rec.resolved then
      rec.resolved = true
      -- nil for the generic ladder: those callbacks take no reason argument
      rec.timeoutReason = expired ~= "limit" and expired or nil
      if rec.onTimeout then pcall(rec.onTimeout, rec.timeoutReason) end
    elseif not rec.resolved then
      table.insert(kept, rec)
    end
  end
  M.active = kept
end

-- ===== tick tasks owned by service.luau (the other modules register their own
-- through D.tick at factory time; update() just runs the registry) =====
-- periodic sweep of stale per-turn temp files (TTS chunks, web fetch bodies)
-- left behind by killed callbacks / previous runs; age-gated so an in-flight
-- turn is never touched. Since PROTOCOL 18 the sweep itself runs daemon-side
-- (POST /fs/sweep - never a Luau glob loop in this callback); the patterns
-- stay plugin policy in the request body. First tick sweeps immediately, then
-- every TEMP_SWEEP_MINUTES. When the daemon is down the sweep is skipped: the
-- daemon's own temp self-sweep plus the next live tick cover it.
tick.every(defs.TEMP_SWEEP_MINUTES * 60, function(now)
  if not (relay.relayReady and relay.relayReady()) then return end
  local body = defs.tempSweepBody(noctalia.pluginDataDir())
  if body then
    relay.relayPost("temp sweep", "/fs/sweep", body, function() end, { budget = 30, timeout_ms = 30000 })
  end
end)
-- one-shot boot dir creation (workspace auto-run zone + conversations/) once
-- the relay is live: the VM's writeFile does not create parent dirs
local bootDirsDone = false
tick.every(5, function(now)
  if bootDirsDone or not (relay.relayReady and relay.relayReady()) then return end
  bootDirsDone = true
  local dir = noctalia.pluginDataDir()
  local bootBody = defs.bootSweepBody(dir)
  if bootBody then
    relay.relayPost("boot sweep", "/fs/sweep", bootBody, function() end, { budget = 30, timeout_ms = 30000 })
  end
  local ws = fileWrite.workspaceDir()
  if ws ~= "" then
    relay.relayPost("fs mkdir", "/fs/mkdir", { path = ws }, function() end, { budget = 10 })
  end
  local cdir = conversationsDir()
  if cdir then
    relay.relayPost("fs mkdir", "/fs/mkdir", { path = cdir }, function() end, { budget = 10 })
  end
end)
-- C1 live stream stats: small throttled publish while a turn is active;
-- tok/s is the documented chars/4 estimate until the real usage chunk lands
statsTask = tick.every(defs.STREAM_STATS_INTERVAL_S, function(now)
  if not M.busy then return end
  local phase = (M.firstReplyAt ~= nil and #M.streamBuf > 0) and "typing" or "thinking"
  local elapsed = math.max(0, now - (M.submitAt or now))
  local tokPerSec = nil
  if phase == "typing" then
    tokPerSec = math.floor((#M.streamBuf / 4) / math.max(1, now - (M.firstReplyAt or now)))
  end
  noctalia.state.set(SK.stream_stats, {
    phase = phase,
    elapsed = elapsed,
    tokPerSec = tokPerSec,
    usage = type(M.lastUsage) == "table" and M.lastUsage or nil,
  })
end)
-- tool-round watchdog: ANY tool callback that died without reporting (CPU
-- budget, host kill, bug) is force-completed here with a synthetic tool
-- result, instead of wedging M.busy forever and dropping all later input
tick.every(0, function(now)
  if toolRoundExpired(M.busy, M.cancelled, M.toolBatch, now) then
    local pending = M.toolBatch.pending
    local n = 0
    for id, tc in pairs(pending) do
      n = n + 1
      local fn = tc["function"] or {}
      addMessage("tool", "[tool execution failed: no result within " .. TOOL_ROUND_TIMEOUT_SECONDS .. "s]", { tool_call_id = id, name = tostring(fn.name or "") })
    end
    noctalia.log("esper: tool round watchdog fired (" .. n .. " pending)")
    M.toolBatch = nil
    continueAfterTools()
  end
end)
-- prepping watchdog: a chip waterfall killed mid-flight (host kill, bug)
-- would leave M.prepping stuck true and every later submit silently
-- ignored; unlock the input instead of wedging it forever
tick.every(0, function(now)
  if defs.preppingExpired(M.prepping, M.preppingSince, now) then
    M.prepping = false
    M.preppingSince = 0
    noctalia.log("esper: prepping watchdog fired (attachment prep stalled; input unlocked)")
    addNotice(tr("service", "notice_prep_stalled", "(Attachment processing stalled - input unlocked; try sending again.)"))
    drainQueuedPass() -- a settle parked during the stalled prep still fires
  end
end)

function update()
  local now = os.time()
  tick.run(now)          -- all throttled tasks
  sweepActiveCalls(now)  -- M.active watchdog sweep, every tick, unthrottled
end

noctalia.setUpdateInterval(500)
-- sweep leftovers from killed callbacks / previous runs (web-body seq files are
-- never reused, so they would accumulate forever otherwise). PROTOCOL 18: the
-- boot sweep rides POST /fs/sweep (minutes=0) once the relay is live - the
-- first tick of the bootDirs task below fires it alongside the mkdirs, so a
-- daemon-down boot just defers to the first live probe.
do
  local dir = noctalia.pluginDataDir()
  pruneAttachments() -- attachments/ cap sweep (oldest first), also drops stale staging files
end
loadHistory()
-- queue is VM-local: a tool_proposal published by a previous service VM can
-- never be resolved here, so drop the stale banner at load
noctalia.state.set(SK.tool_proposal, false)
loadMemory(publishMemory) -- db load is async via the daemon /store/run relay; publish when done.
-- On a cold boot the relay is not up yet (the probe runs at the bottom of this
-- block), so this takes the legacy-json path and the real db dump is deferred
-- to the probe's "live" rung via D.ensureMemoryLoaded (daemon.luau)
loadConversations()
loadReminders() -- reminders table dump (fires overdue ones on the first tick)
loadSemCache()
loadProviders()
loadTools()
migrateUserConfig() -- one-time rename-away of tools/skills/mcp into <userConfigDir> (1.77.0)
scanUserTools() -- user-defined manifest tools: first scan of <userConfigDir>/tools
scanSkills() -- phase-3 skills: builtin <pluginDir>/skills.d + user <userConfigDir>/skills
loadTtsPrefs()
loadEffort()
scanVoices()
publishMessages()
publishMemory()
publishConversations()
-- a fresh service VM's proposal queue is always empty, but SK.tool_proposal
-- persists across reloads: publish once so a banner published by a dead VM
-- does not linger until its first (orphaned) click
publishProposal()
noctalia.state.set(SK.status, "idle")
noctalia.log("esper: brain loaded v" .. defs.PLUGIN_VERSION)
fetchModels()
-- boot probe: the daemon is LOAD-BEARING (amended 2026-12-03), so boot probes
-- and auto-heals once (install when never installed, restart when down) before
-- re-probing. Still async: "brain loaded" stays the FIRST boot log line -
-- esper-update waits on it.
probeDaemon(false, true)

-- Budget-guard the shell-called entry points (safe.luau): update/onSuspend/
-- onResume/toast actions are callbacks with the same ~25ms budget; a caught
-- kill retries with the budget disarmed and nothing ever escapes the callback
update = D.safe.guard("update", update)
onSuspend = D.safe.guard("onSuspend", onSuspend)
onResume = D.safe.guard("onResume", onResume)
onApprovalAction = D.safe.guard("onApprovalAction", onApprovalAction)
onFileAction = D.safe.guard("onFileAction", onFileAction)
onReplyAction = D.safe.guard("onReplyAction", onReplyAction)
