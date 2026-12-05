-- voice.luau — module for the esper service entry. Factory: receives the
-- noctalia API and the shared D table (D.M/D.PREFIX/D.defs are set before
-- require; D.<fn> forwarders resolve at call time). Returns one table.
return function(noctalia, D)
local M = D.M
local SK = D.SK -- the key registry, set by service.luau before the requires
local defs = D.defs
local textrender = require("./textrender.luau") -- pure module; stripEmotionTags for the no-extras TTS path
local tick = D.tick -- the update() task registry, set by service.luau before this require
-- limits shared with the other modules live in defs.luau (single source of truth)
local TTS_TEXT_MAX = defs.TTS_TEXT_MAX
local truncUtf8 = defs.truncUtf8
local function cfg(...) return D.cfg(...) end
local function setStatus(...) return D.setStatus(...) end
local function submit(...) return D.submit(...) end
local function apiHeaders(...) return D.apiHeaders(...) end
local function trackCall(...) return D.trackCall(...) end

-- ===== TTS quick prefs (edited in the panel's cog view, persisted in tts.json;
--      the manifest settings act as defaults; tts.json wins when present) =====
local TTS_FILE = "tts.json"

-- the panel slider and the manifest setting both cap at this; 6 dB (the
-- default) is already plenty loud, so there is no reason to go higher
local TTS_VOLUME_MAX = 12
local function clampVolumeDb(v)
  local n = tonumber(v) or 0
  if n < 0 then n = 0 elseif n > TTS_VOLUME_MAX then n = TTS_VOLUME_MAX end
  return n
end

-- expressiveness is the provider's 1.0-5.0 scale (docs.mistral.ai speech
-- generation); 0 means "omit the parameter" = the provider default, so the
-- slider's zero stop is the default and any set value is clamped into range
local TTS_EXPRESSIVENESS_MIN = 1.0
local TTS_EXPRESSIVENESS_MAX = 5.0
local function clampExpressiveness(v)
  local n = tonumber(v)
  if not n or n <= 0 then return 0 end
  if n < TTS_EXPRESSIVENESS_MIN then n = TTS_EXPRESSIVENESS_MIN end
  if n > TTS_EXPRESSIVENESS_MAX then n = TTS_EXPRESSIVENESS_MAX end
  return n
end

-- the tts_voice setting is the seed default voice id (PROVIDER.ttsVoiceDefault
-- when unset); read raw here because cfg() itself falls back to these prefs
local function defaultTtsVoice()
  local v = noctalia.getConfig("tts_voice")
  if type(v) == "string" and v ~= "" then return v end
  return defs.PROVIDER.ttsVoiceDefault
end

local function defaultTtsPrefs()
  -- seed values for tts.json; the panel's Voice view owns these afterwards, so
  -- the manifest no longer declares auto_tts/tts_volume_db (tts_voice is the
  -- voice seed via defaultTtsVoice)
  return {
    auto = false,
    volumeDb = clampVolumeDb(6),
    expressiveness = 0, -- 0 = omit the request field (provider default)
    voice = defaultTtsVoice(),
    voiceName = "", -- friendly name of a cloned voice (file name), display only
    liveMic = false, -- live realtime STT session instead of push-to-talk
    liveAutoSend = true, -- submit the live transcript instead of only filling the input (always on; no toggle)
    -- PROTOCOL 15 streaming is ON by default: the daemon pre-rolls (1 s of
    -- audio in hand before the player starts) and latches to whole-chunk
    -- playback if playback ever outruns delivery, so a slow stretch costs a
    -- pause instead of a hole. Measured 2026-12-05 against La Plateforme
    -- voxtral: 8-11x realtime when healthy, 2.8x aggregate for three
    -- concurrent chunks, but stretches of 0.18-1.2x exist - hence the
    -- daemon-side guards. Set false to force one whole request per chunk
    -- (highest latency, no streaming path at all).
    stream = true,
  }
end

local function publishTtsPrefs()
  if type(M.ttsPrefs) ~= "table" then return end
  M.ttsPrefsLastPublished = noctalia.json.encode(M.ttsPrefs)
  noctalia.state.set(SK.tts_prefs, M.ttsPrefs)
end

local function saveTtsPrefs()
  local dir = noctalia.pluginDataDir()
  if type(dir) ~= "string" or dir == "" or type(M.ttsPrefs) ~= "table" then return end
  noctalia.writeFile(dir .. "/" .. TTS_FILE, noctalia.json.encode(M.ttsPrefs) or "{}")
end

local function loadTtsPrefs()
  M.ttsPrefs = defaultTtsPrefs()
  local dir = noctalia.pluginDataDir()
  if type(dir) == "string" and dir ~= "" then
    local raw = noctalia.readFile(dir .. "/" .. TTS_FILE)
    local data = type(raw) == "string" and noctalia.json.decode(raw) or nil
    if type(data) == "table" then
      if type(data.auto) == "boolean" then M.ttsPrefs.auto = data.auto end
      if type(data.volumeDb) == "number" then M.ttsPrefs.volumeDb = clampVolumeDb(data.volumeDb) end
      if type(data.expressiveness) == "number" then M.ttsPrefs.expressiveness = clampExpressiveness(data.expressiveness) end
      if type(data.voice) == "string" and data.voice ~= "" then M.ttsPrefs.voice = data.voice end
      if type(data.voiceName) == "string" then M.ttsPrefs.voiceName = data.voiceName end
      if type(data.liveMic) == "boolean" then M.ttsPrefs.liveMic = data.liveMic end
      if type(data.stream) == "boolean" then M.ttsPrefs.stream = data.stream end
      -- liveAutoSend is always on; a stale false in tts.json is ignored
    end
  end
  publishTtsPrefs()
end

-- reader for the service: whether replies are auto-spoken after generation.
-- chatPass gates the TTS tag vocabulary in the system prompt on this, so the
-- expensive section only rides requests when voice output actually happens.
local function ttsAutoOn()
  return type(M.ttsPrefs) == "table" and M.ttsPrefs.auto == true
end

-- ===== Voicetape: audio history for contextual TTS (conversation_history) =====
-- The provider's conversation_history needs AUDIO per turn (user turns carry
-- only audio, assistant turns carry text + audio), so voice-led turns are
-- taped: the user's recording (push-to-talk / live mic) and the assistant's
-- played reply (the daemon saves a session's audio via /tts/start save_as).
-- Files live in <data dir>/voicetape/ with an index.json; only the newest few
-- are kept, and history is sent only while the active voice is a PRESET (the
-- API rejects conversation_history with a cloned voice) and the newest tape
-- entry is a user turn (the history must end on one).
local VOICETAPE_DIR = "voicetape"
local VOICETAPE_INDEX = "index.json"
local VOICETAPE_MAX_ENTRIES = 8 -- newest kept; 8 = 4 voice turns
local TTS_HISTORY_MAX_ENTRIES = 4 -- turns sent as conversation_history (2 pairs)

local function vtDir()
  local dir = noctalia.pluginDataDir()
  if type(dir) ~= "string" or dir == "" then return nil end
  return dir .. "/" .. VOICETAPE_DIR
end

local function vtReadIndex()
  local vt = vtDir()
  if not vt then return {} end
  local raw = noctalia.readFile(vt .. "/" .. VOICETAPE_INDEX)
  local data = type(raw) == "string" and noctalia.json.decode(raw) or nil
  if type(data) ~= "table" then return {} end
  local out = {}
  for _, e in ipairs(data) do
    if type(e) == "table" and type(e.role) == "string" and type(e.file) == "string" then
      table.insert(out, { role = e.role, file = e.file, text = type(e.text) == "string" and e.text or "", at = tonumber(e.at) or 0 })
    end
  end
  return out
end

local function vtWriteIndex(entries)
  local vt = vtDir()
  if not vt then return end
  noctalia.writeFile(vt .. "/" .. VOICETAPE_INDEX, noctalia.json.encode(entries) or "[]")
end

-- drop the oldest entries beyond the cap and delete their audio files daemon-
-- side (POST /fs/rm, confined to the data dir there - never a Luau loop of
-- removes in a callback)
local function vtPrune(entries)
  if #entries <= VOICETAPE_MAX_ENTRIES then return entries end
  local vt = vtDir()
  local dropped = {}
  while #entries > VOICETAPE_MAX_ENTRIES do
    table.insert(dropped, table.remove(entries, 1))
  end
  if vt and #dropped > 0 and D.relay and D.relay.relayReady() then
    local paths = {}
    for _, e in ipairs(dropped) do table.insert(paths, vt .. "/" .. e.file) end
    D.relay.relayPost("fs rm", "/fs/rm", { paths = paths, recursive = false }, function() end, { budget = 10 })
  end
  return entries
end

local function vtAdd(role, file, text)
  local entries = vtReadIndex()
  table.insert(entries, { role = role, file = file, text = text or "", at = os.time() })
  entries = vtPrune(entries)
  vtWriteIndex(entries)
end

-- the conversation_history payload for a reply session, or nil. Entries are
-- stored oldest-first; the provider wants oldest-first, alternating, ending on
-- a user turn - walk back from the newest entry and stop at the first break in
-- the alternation (e.g. the user typed the last message: no user audio, so no
-- valid history exists).
local function vtHistory()
  local entries = vtReadIndex()
  if #entries == 0 then return nil end
  local turns = {}
  local expectUser = true -- the newest entry must be a user turn
  for i = #entries, 1, -1 do
    local e = entries[i]
    local want = expectUser and "user" or "assistant"
    if e.role ~= want then break end
    if e.role == "assistant" and e.text == "" then break end -- schema needs text
    table.insert(turns, 1, { role = e.role, file = e.file, text = e.role == "assistant" and e.text or nil })
    if #turns >= TTS_HISTORY_MAX_ENTRIES then break end
    expectUser = not expectUser
  end
  if #turns == 0 or turns[#turns].role ~= "user" then return nil end
  return turns
end

-- history only with a preset voice (voiceName ~= "" means a cloned voice, which
-- the API rejects in combination with conversation_history)
local function vtHistoryForReply()
  if type(M.ttsPrefs) == "table" and type(M.ttsPrefs.voiceName) == "string" and M.ttsPrefs.voiceName ~= "" then
    return nil
  end
  return vtHistory()
end

-- tape a voice-input turn: copy the uploaded wav into voicetape/ daemon-side
-- (POST /fs/mkdir + /fs/cp; the index update stays tiny)
local function vtCaptureUser(wavPath)
  local vt = vtDir()
  if not vt or type(wavPath) ~= "string" or wavPath == "" then return end
  if not (D.relay and D.relay.relayReady()) then return end
  local name = "u-" .. tostring(noctalia.nowMs() or os.time() * 1000) .. ".wav"
  D.relay.relayPost("fs mkdir", "/fs/mkdir", { path = vt }, function()
    D.relay.relayPost("fs cp", "/fs/cp", { src = wavPath, dst = vt .. "/" .. name }, function(status)
      if status == 200 then vtAdd("user", name, "") end
    end, { budget = 15, timeout_ms = 10000 })
  end, { budget = 10, timeout_ms = 5000 })
end

-- ===== Text-to-speech (/audio/speech on the configured endpoint; the request
-- always sends both voice_id and voice so any OpenAI-compatible provider works) =====
-- Inline expressiveness tags ([emotion=<value>], [pace=<value>], plus sparing
-- disfluencies like [laugh]/[um]/[sigh]) are part of the TTS input only while
-- voice_extras is on: plainForTts passes them through then, and strips them
-- (via textrender.stripEmotionTags) when it is off, because a provider without
-- tag support would speak them literally; textrender's stripEmotionTags always
-- removes them from the display. The supported vocabulary (34 emotions,
-- 5 paces) comes from Mistral's TTS emotion-and-pace-tags docs - do not
-- re-derive it from the system prompt; defs.luau documents it for the model.

-- ===== Daemon relay (stage 4a) =====
-- Readiness comes from web.luau (the module that owns the transport), the
-- port/token from the shared M (the same fields service.probeDaemon stashes).
-- LOAD-BEARING (policy amended 2026-12-03): with no live relay the voice calls
-- fail honestly; the spawned curl/python tiers are deleted (PROTOCOL 14).

local function daemonReady()
  if type(D.web) ~= "table" then return false end
  local ready = D.web.daemonRelayReady
  if type(ready) ~= "function" then return false end
  return ready() == true
end

-- PROTOCOL 15 feature gate: stream=true TTS chunks need a daemon that speaks
-- protocol 15. Keyed off the RUNNING daemon's protocol (stashed by the probe),
-- not the shipped defs.DAEMON_PROTOCOL, so an older running binary simply
-- keeps the whole-wav behavior until it is refreshed.
local function daemonStreamsTts()
  local p = tonumber(M.daemonProtocol)
  return p ~= nil and p >= 15
end


-- One loopback call to the daemon. Every call is wrapped in its own record,
-- because on this shell a refused loopback connect NEVER reaches its callback -
-- the watchdog is the live downgrade path, and it hands onDone(nil) exactly like
-- the callback's failure arm so callers have ONE fallback branch.
-- The bearer here is the DAEMON token; a provider key never enters this table -
-- the daemon injects it from keys.json, which is the only relay-path transport.
local function voiceRelayCall(kind, url, body, budget, onDone, method)
  if type(url) ~= "string" or url == "" then return false end
  if type(M.daemonToken) ~= "string" or M.daemonToken == "" then return false end
  local rec = trackCall(kind, function() onDone(nil) end, budget)
  local req = {
    url = url,
    method = method or "POST",
    headers = { "Authorization: Bearer " .. M.daemonToken, "Content-Type: application/json" },
    body = body,
    timeout_ms = (budget + 5) * 1000,
  }
  local ok = pcall(noctalia.http, req, function(res)
    if rec.resolved then return end
    rec.resolved = true
    if type(res) ~= "table" or not res.ok then
      noctalia.log("esper: " .. kind .. " relay unreachable - direct retry only under debug (load-bearing)")
      onDone(nil)
      return
    end
    onDone({ status = tonumber(res.status) or 0, body = type(res.body) == "string" and res.body or "" })
  end)
  if not ok then
    rec.resolved = true
    noctalia.log("esper: " .. kind .. " relay unreachable - direct retry only under debug (load-bearing)")
    onDone(nil)
  end
  return true
end

-- True while the daemon owns the player of the CURRENT TTS session. The stop
-- button, a superseding session and the live-mic barge-in all funnel through
-- killTtsPlayer, so the daemon-side kill rides there instead of at each caller.
local ttsRelayLive = false

local function relayAbortLive()
  if not ttsRelayLive then return end
  ttsRelayLive = false
  if not daemonReady() then return end
  local url = defs.daemonTtsUrl(M.daemonPort, "abort")
  if url == nil then return end
  local budget = defs.DAEMON_TTS_ABORT_BUDGET_SECONDS
  -- fire and forget: the click must not wait for an answer, and abort is
  -- idempotent daemon-side
  voiceRelayCall("TTS RELAY", url, "{}", budget, function() end)
end

-- kill the external TTS player process(es) (if any); callers bump M.ttsGen to invalidate end callbacks
local function killTtsPlayer()
  -- a relay session has no plugin-side player: its silence is the daemon's, so
  -- the same click has to reach /tts/abort
  relayAbortLive()
end

-- parse a RIFF/WAVE header to estimate playback duration (fallback path only)
local function wavDurationSeconds(path)
  local raw = noctalia.readFile(path)
  if type(raw) ~= "string" or raw:sub(1, 4) ~= "RIFF" then return nil end
  local function u32(p) return string.byte(raw, p) + string.byte(raw, p + 1) * 256 + string.byte(raw, p + 2) * 65536 + string.byte(raw, p + 3) * 16777216 end
  local function u16(p) return string.byte(raw, p) + string.byte(raw, p + 1) * 256 end
  local pos, rate, channels, bits, dataSize = 13, nil, nil, nil, nil
  while pos + 8 <= #raw do
    local id = raw:sub(pos, pos + 3)
    local sz = u32(pos + 4)
    if id == "fmt " then
      channels = u16(pos + 10)
      rate = u32(pos + 12)
      bits = u16(pos + 22)
    elseif id == "data" then
      dataSize = sz
      break
    end
    pos = pos + 8 + sz + (sz % 2)
  end
  if rate and channels and bits and dataSize and rate > 0 and channels > 0 and bits > 0 then
    return dataSize / (rate * channels * (bits / 8))
  end
  return nil
end


-- stripTags (voice_extras off): the provider's speech API has no inline-tag
-- support, so [emotion=...]/[pace=...]/disfluency tags must not reach the TTS
-- input (they would be spoken literally) - they stay stripped from the display
local function plainForTts(s, stripTags)
  s = s:gsub("```.-```", " ")
  s = s:gsub("%[([^%]]*)%]%s*%b()", "%1") -- markdown links: keep the text, drop the URL
  s = s:gsub("https?://%S+", " ") -- bare URLs are never spoken aloud
  s = s:gsub("www%.[%w%.%-]+[%w%.%-/]*", " ")
  s = s:gsub("[#*`>_~]", "")
  -- strip emoji & pictographs (UTF-8 byte patterns) so the TTS doesn't
  -- vocalize them as random sounds/words
  s = s:gsub("[\xf0][\x9f][\x80-\xaf][\x80-\xbf]", " ") -- U+1F000–U+1FAFF (incl. skin tones, flags)
  s = s:gsub("[\xe2][\x98-\x9f][\x80-\xbf]", " ") -- U+2600–U+27BF (symbols, dingbats, hearts)
  s = s:gsub("[\xe2][\x86-\x8c][\x80-\xbf]", " ") -- U+2190–U+23FF (arrows, technical)
  s = s:gsub("[\xe2][\xad][\x80-\xbf]", " ") -- U+2B00–U+2BFF (stars etc.)
  s = s:gsub("[%w#*][\xef][\xb8][\x8f][\xe2][\x83][\xa3]", " ") -- keycap sequences (1️⃣) incl. the digit
  s = s:gsub("[\xef][\xb8][\x8f]", "") -- U+FE0F variation selector
  s = s:gsub("[\xe2][\x80][\x8d]", "") -- U+200D zero-width joiner
  s = s:gsub("[\xe2][\x83][\xa3]", "") -- U+20E3 combining keycap
  s = s:gsub("[\xe2][\x80][\xa2]", " ") -- U+2022 bullet
  s = s:gsub("[\xc2][\xa9-\xae]", " ") -- © ®
  s = s:gsub("[\xe2][\x84][\xa2]", " ") -- ™
  s = s:gsub("[\xc3][\x97\xb7]", " ") -- × ÷
  s = s:gsub("%s+", " ")
  s = s:gsub("^%s+", ""):gsub("%s+$", "")
  if stripTags then s = textrender.stripEmotionTags(s) end
  return s
end

-- split into chunks at sentence boundaries so chunk 1 can play while the rest generate
local TTS_CHUNK_MAX = 280
local TTS_CHUNK_MAX_COUNT = 6
local function splitForTts(plain)
  if #plain <= TTS_CHUNK_MAX then return { plain } end
  local chunks, rest = {}, plain
  while #rest > 0 and #chunks < TTS_CHUNK_MAX_COUNT do
    if #rest <= TTS_CHUNK_MAX then
      table.insert(chunks, rest)
      rest = "" -- otherwise the leftover-append below would duplicate it
      break
    end
    local window = rest:sub(1, TTS_CHUNK_MAX)
    local best = 0
    -- NB: the () position capture lands one char past the whitespace, so
    -- sub(1, best) would keep the first char of the next sentence; use best-1
    for pos in window:gmatch("[%.;!?:]%s()") do best = pos end
    local piece
    if best > 1 then
      piece = rest:sub(1, best - 1)
      rest = rest:sub(best)
    else
      piece = window
      rest = rest:sub(TTS_CHUNK_MAX + 1)
    end
    table.insert(chunks, piece)
  end
  if #rest > 0 then
    -- append leftover to the last chunk (still capped by TTS_TEXT_MAX upstream)
    chunks[#chunks] = chunks[#chunks] .. " " .. rest
  end
  return chunks
end

-- a TTS session requests chunks and plays them strictly in order; chunks can
-- be added over time (streaming TTS feeds sentences as the reply streams in)
local lastTtsSess = nil -- previous session, cleaned up when superseded
local function newTtsSession(opts)
  opts = opts or {}
  local config = cfg()
  local dir = noctalia.pluginDataDir()
  if opts.immediate ~= false then setStatus("speaking") end
  M.ttsGen = (M.ttsGen or 0) + 1
  local gen = M.ttsGen
  -- a new session is NOT a stop: the daemon's /tts/start kills the previous
  -- session itself, so the flag is cleared before killTtsPlayer (an in-flight
  -- /tts/abort could otherwise land after the new start and silence it)
  ttsRelayLive = false
  killTtsPlayer() -- stop any previous playback
  local rec = trackCall("tts", function()
    noctalia.log("esper: TTS watchdog fired, resetting status")
    M.ttsGen = (M.ttsGen or 0) + 1
    killTtsPlayer()
    setStatus("idle")
  end)
  -- the API key goes in a header file, never on the command line; each chunk
  -- request gets its OWN hdr file (chunks run in parallel) which is deleted as
  -- soon as that chunk's curl completes, so no key file persists on disk
  local s = {
    gen = gen, rec = rec, config = config, dir = dir,
    chunks = {}, wavs = {}, -- chunk index -> ready audio path (opus, or gain wav)
    pending = 0, nextPlay = 1, playing = false, finished = false, everSpoke = false,
    drainWanted = false, -- the stop was requested but chunk acks are still landing
    raw = "", sent = 0, -- streaming bookkeeping
    streaming = (opts.immediate == false), -- true while the reply is still streaming in
    cleaned = false,
    -- relay tier (stage 4a): decided ONCE at session start, never mid-session
    relay = false, decided = false, queued = {}, acked = 0,
    phonemeHints = nil, -- parsed tts_pronunciation_hints map, set below (once per session)
    -- PROTOCOL 15: reply sessions tape their played audio (the daemon writes
    -- voicetape/<saveAs> on drain) and may cite recent voice turns as
    -- conversation_history; previews (speakText) pass neither
    saveAs = type(opts.saveAs) == "string" and opts.saveAs or nil,
    history = type(opts.history) == "table" and opts.history or nil,
  }

  -- pronunciation hints (advanced setting tts_pronunciation_hints): a JSON
  -- object mapping a word to a phoneme list. Read + parsed ONCE per session;
  -- on any parse/shape problem log and send without hints - never fail TTS
  -- over it, and never log the hint data itself
  do
    local raw = noctalia.getConfig("tts_pronunciation_hints")
    if type(raw) == "string" and raw ~= "" then
      local ok, decoded = pcall(noctalia.json.decode, raw)
      local valid = ok and type(decoded) == "table"
      local n = 0
      if valid then
        for k, v in pairs(decoded) do
          n = n + 1
          if type(k) ~= "string" or type(v) ~= "table" then valid = false break end
        end
      end
      if valid and n > 0 then
        s.phonemeHints = decoded
        noctalia.log("esper: TTS phoneme hints enabled (" .. n .. " entries)")
      else
        noctalia.log("esper: TTS tts_pronunciation_hints is not a valid word->phoneme-list JSON object, sending without hints")
      end
    end
  end

  -- per-chunk temp files (req/resp/audio/chunk opus + gain wav + sound-fallback
  -- wav) are removed when the session ends - success, failure, or superseded
  -- by a newer session - so a TTS turn never leaves files behind; idempotent,
  -- and every delete goes through noctalia.removeFile (pcall of os.remove is a
  -- silent no-op in this VM)
  local function cleanupChunkFiles()
    if s.cleaned then return end
    s.cleaned = true
    for i = 1, #s.chunks do
      pcall(noctalia.removeFile, s.dir .. "/tts-req-" .. i .. ".json")
      pcall(noctalia.removeFile, s.dir .. "/tts-resp-" .. i .. ".txt")
      pcall(noctalia.removeFile, s.dir .. "/tts-audio-" .. i .. ".b64")
      pcall(noctalia.removeFile, s.dir .. "/tts-chunk-" .. i .. ".opus")
      pcall(noctalia.removeFile, s.dir .. "/tts-chunk-" .. i .. "-gain.wav")
      pcall(noctalia.removeFile, s.dir .. "/tts-fallback-" .. s.gen .. "-" .. i .. ".wav")
    end
  end
  s.cleanup = cleanupChunkFiles
  -- a newer session supersedes this one (gen bump): its files can go now, the
  -- player process is killed separately and an open audio file may be unlinked safely
  if lastTtsSess ~= nil and lastTtsSess ~= s and type(lastTtsSess.cleanup) == "function" then
    pcall(lastTtsSess.cleanup)
  end
  lastTtsSess = s

  -- play one audio chunk through the external player (players autodetect opus);
  -- per-chunk pidfile (tts-play-<gen>-<i>.pid) so one chunk's exit cleanup can
  -- never delete the next chunk's pid; onEnd fires when it exits

  -- play chunks strictly in order; only skip a chunk once nothing is in flight
  -- (i.e. it failed), never one that is still being generated

  local function failOnce(msg)
    if s.rec.resolved then return end
    s.rec.resolved = true
    cleanupChunkFiles() -- failure path: the turn's temp files can go too
    setStatus("error")
    noctalia.notifyError("Esper", msg)
  end

  -- ===== relay tier (stage 4a) =====
  -- The daemon owns fetch, ordering, gain and playback; the plugin keeps the text
  -- side (chunking, hints, supersession) and only builds the SAME request body it
  -- would have curled, with response_format flipped to wav.
  local relayRequestChunk, relayFinish, relayDead
  -- The stop must never overtake the chunk requests. /tts/chunk is
  -- fire-and-forget and the daemon drains the moment a stop finds an empty
  -- queue, so a stop that lands before the first chunk ends the session with
  -- played=0 and the plugin reports "TTS failed: nothing could be played".
  -- So the drain waits until every chunk ack has landed. Each chunk call is
  -- budget-watched through trackCall, so pending always reaches 0 even when an
  -- ack is lost (its timeout answers nil and decrements it too).
  local function drainNow()
    if s.pending > 0 then
      s.drainWanted = true
      return
    end
    s.drainWanted = false
    if s.relay then relayFinish() end
  end
  local function chunkSettled()
    if s.drainWanted and s.pending == 0 then drainNow() end
  end

  -- Mid-session relay death (an ack that never came, or an error answer): abort
  -- the daemon session and fail THIS turn loudly. Deliberately no mid-session
  -- switch to curl - the daemon is an accelerator, and the one-shot decision at
  -- session start is what covers the common dead-daemon case.
  relayDead = function(why)
    if s.rec.resolved then return end
    local short = truncUtf8(why, 120)
    noctalia.log("esper: TTS relay failed (" .. short .. ")")
    ttsRelayLive = false
    local url = defs.daemonTtsUrl(M.daemonPort, "abort")
    if url ~= nil then
      local budget = defs.DAEMON_TTS_ABORT_BUDGET_SECONDS
      voiceRelayCall("TTS RELAY", url, "{}", budget, function() end)
    end
    failOnce("TTS relay failed (" .. short .. ").")
  end

  relayRequestChunk = function(i, chunkText)
    -- voice_extras off: only the portable OpenAI-compatible fields ride the
    -- /audio/speech request (model/input/voice/voice_id/response_format=wav);
    -- streaming PCM, expressiveness, phoneme_hints and conversation_history
    -- are Voxtral-only and would 400 on providers without them
    local extras = s.config.voiceExtras ~= false
    local body = {
      model = s.config.ttsModel, input = chunkText,
      voice_id = s.config.ttsVoice, voice = s.config.ttsVoice,
      -- wav, not opus: the daemon parses RIFF s16 and plays raw PCM, and the
      -- per-chunk ffmpeg transcode of the curl tier disappears with it.
      -- PROTOCOL 15: with a new-enough running daemon, extras on AND the
      -- tts.json `stream` pref (on by default), the chunk streams instead (SSE
      -- audio deltas piped to the player as they arrive); the provider's pcm
      -- stream is f32le mono 24 kHz and the daemon converts it to s16le, so the
      -- format flips with the flag. See defaultTtsPrefs for why it is safe.
      response_format = "wav",
    }
    if extras and daemonStreamsTts() and type(M.ttsPrefs) == "table" and M.ttsPrefs.stream == true then
      body.stream = true
      body.response_format = "pcm"
    end
    if extras and type(s.config.ttsExpressiveness) == "number" then body.expressiveness = s.config.ttsExpressiveness end
    if extras and s.phonemeHints ~= nil then body.phoneme_hints = s.phonemeHints end
    local encoded = noctalia.json.encode(body)
    local payloadTbl = {
      url = s.config.endpoint .. "/audio/speech",
      body = encoded,
      gain_db = s.config.ttsVolumeDb,
      seq = i,
    }
    -- conversation_history rides as file NAMES; the daemon base64s the
    -- voicetape files and splices the array into the body (never a multi-MB
    -- string in a callback)
    if extras and type(s.history) == "table" and #s.history > 0 then payloadTbl.history = s.history end
    local payload = type(encoded) == "string" and noctalia.json.encode(payloadTbl) or nil
    local url = defs.daemonTtsUrl(M.daemonPort, "chunk")
    if type(payload) ~= "string" or url == nil then
      s.pending = s.pending - 1
      noctalia.log("esper: TTS chunk " .. i .. " failed: could not encode the relay request")
      if s.pending == 0 and not s.everSpoke then failOnce("TTS failed: could not encode request.") end
      chunkSettled()
      return
    end
    -- the ack says "queued", not "played": the daemon answers before its fetch
    -- task starts, so this callback stays a few Lua statements wide
    local budget = defs.DAEMON_TTS_ACK_BUDGET_SECONDS
    local sent = voiceRelayCall("TTS RELAY", url, payload, budget, function(res)
      if M.ttsGen ~= s.gen then return end
      s.pending = s.pending - 1
      chunkSettled()
      if type(res) ~= "table" or res.status < 200 or res.status >= 300 then
        relayDead("chunk " .. i .. " ack failed")
        return
      end
      local ack = noctalia.json.decode(res.body or "")
      if type(ack) ~= "table" or ack.ok ~= true then
        relayDead("chunk " .. i .. " refused")
        return
      end
      s.acked = s.acked + 1
      -- documented divergence from the curl tier: on the relay the status flips
      -- at queue-accept (the daemon starts playing that chunk at once), up to
      -- ~2s earlier than "chunk 1 is audible"
      if not s.everSpoke then s.everSpoke = true setStatus("speaking") end
    end)
    if not sent then
      s.pending = s.pending - 1
      chunkSettled()
      relayDead("chunk " .. i .. " relay unavailable")
    end
  end

  -- the drain poll: the daemon answers ONE BOUNDED SLICE at a time. It cannot wait
  -- for the whole spoken reply, because the shell kills any noctalia.http request
  -- at a hard 30s no matter what timeout_ms says - a single long drain poll died
  -- mid-drain on every turn whose fetch+playback ran past 30s, and the plugin then
  -- aborted a daemon that was playing fine. A done=false answer re-issues the next
  -- slice from THIS callback (no timer: the daemon's own 25s wait paces the
  -- chain), so the turn still ends on the daemon's real played/failed split.
  relayFinish = function()
    local url = defs.daemonTtsUrl(M.daemonPort, "stop")
    -- PER CALL, not per drain: the watchdog and the request's timeout_ms both have
    -- to stay under the shell's 30s cap
    local budget = defs.DAEMON_TTS_STOP_SLICE_SECONDS + 5
    local firstIssued = noctalia.nowMs() or os.time() * 1000
    -- consecutive dead slices: one is the usual flakiness, two mean the relay is
    -- gone (today's behavior)
    local failures = 0
    local issue
    issue = function()
      local sent = url ~= nil and voiceRelayCall("TTS RELAY", url, "{}", budget, function(res)
        if M.ttsGen ~= s.gen then return end
        -- the turn may already have failed (a chunk ack that errored after this
        -- slice was issued): a late drain answer must never paper over that
        if s.rec.resolved then return end
        if type(res) ~= "table" then
          if failures > 0 then
            relayDead("stop: no answer")
            return
          end
          failures = failures + 1
          issue()
          return
        end
        -- the relay answered: whatever the slice said, the streak is over
        failures = 0
        local ack = noctalia.json.decode(res.body or "")
        if type(ack) ~= "table" then ack = nil end
        -- a MISSING done field is a 0.5.0 daemon, which answered one long poll:
        -- its answer is final by definition, so that path stays byte-identical
        local done = not (type(ack) == "table" and ack.done == false)
        if not done then
          -- still draining; the overall cap is what stops a wedged session
          local now = noctalia.nowMs() or os.time() * 1000
          if now - firstIssued > defs.DAEMON_TTS_STOP_BUDGET_SECONDS * 1000 then
            relayDead("stop: drain timeout")
            return
          end
          issue()
          return
        end
        -- final answer: the daemon's player is gone, so the abort path is moot
        ttsRelayLive = false
        local played = type(ack) == "table" and tonumber(ack.played) or 0
        if played ~= nil and played > 0 then
          if not s.rec.resolved then s.rec.resolved = true end
          cleanupChunkFiles()
          noctalia.log("esper: TTS relay played " .. played .. " chunk(s)")
          -- tape the reply (daemon saved the audio via save_as): the spoken
          -- text is the joined plain chunks
          if type(s.saveAs) == "string" then
            vtAdd("assistant", s.saveAs, table.concat(s.chunks, " "))
          end
          setStatus("idle")
          return
        end
        local msg = "TTS failed: nothing could be played."
        if type(ack) == "table" and type(ack.error) == "string" and ack.error ~= "" then
          msg = "TTS relay failed: " .. ack.error
        end
        failOnce(msg)
      end)
      if not sent then
        relayDead("stop: relay unavailable")
      end
    end
    issue()
  end

  -- one dispatch point for both tiers: decided is false only while the start
  -- probe is in flight, and addChunk holds chunks until it lands
  local function requestChunk(i, chunkText)
    return relayRequestChunk(i, chunkText)
  end

  -- assigned, not declared: the dispatcher above already closed over this name

  function s.addChunk(text)
    table.insert(s.chunks, text)
    s.pending = s.pending + 1
    if s.decided then
      requestChunk(#s.chunks, text)
    else
      -- the transport decision is still in flight: hold the chunk so neither
      -- tier is asked for a request before the tier is chosen
      table.insert(s.queued, #s.chunks)
    end
  end

  function s.finish()
    s.finished = true
    if not s.decided then return end -- the start probe's answer finishes the session
    drainNow()
  end

  -- The transport is decided ONCE, at session start, and never revisited. Since
  -- the 2026-12-03 load-bearing policy the relay IS the only tier: a refused
  -- relay start (no player, dying daemon) or no relay at all fails the turn
  -- honestly (the curl tier is deleted). A
  -- relay that dies mid-session fails the turn instead of switching.
  local function decide(relay)
    if s.decided then return end
    s.decided = true
    s.relay = relay == true
    if s.relay then
      ttsRelayLive = true
      noctalia.log("esper: TTS relay session start (" .. tostring(#s.queued) .. " chunk(s) held)")
    else
      noctalia.log("esper: TTS gated: no live relay session (load-bearing) - failing the turn")
      s.finished = true
      failOnce("TTS FAILED: daemon is not running or refused the session - voice requires the daemon (loopback relay). Boot auto-installs/restarts it; use the Daemon row in Settings, then retry.")
      return
    end
    local held = s.queued
    s.queued = {}
    for _, i in ipairs(held) do requestChunk(i, s.chunks[i]) end
    if s.finished then drainNow() end
  end

  if daemonReady() then
    local url = defs.daemonTtsUrl(M.daemonPort, "start")
    -- a fresh session always wins the slot daemon-side (single-session invariant),
    -- so the previous session's player is already gone after this answers.
    -- PROTOCOL 15: reply sessions pass save_as so the daemon tapes the played
    -- audio into voicetape/ for later conversation_history use
    local startPayload = "{}"
    if type(s.saveAs) == "string" then
      local enc = noctalia.json.encode({ save_as = s.saveAs })
      if type(enc) == "string" then startPayload = enc end
    end
    local budget = defs.DAEMON_TTS_ACK_BUDGET_SECONDS
    local sent = url ~= nil and voiceRelayCall("TTS RELAY", url, startPayload, budget, function(res)
      local ack = type(res) == "table" and noctalia.json.decode(res.body or "") or nil
      if type(res) == "table" and (res.status < 200 or res.status >= 300) then
        noctalia.log("esper: TTS relay start refused (status " .. tostring(res.status) .. ")")
      end
      decide(type(ack) == "table" and ack.ok == true)
    end)
    if not sent then decide(false) end
  else
    decide(false)
  end

  return s
end

local function speakText(text)
  local config = cfg()
  if config.apiKey == "" then
    noctalia.notifyError("Esper", "TTS needs an API key.")
    return
  end
  local plain = plainForTts(text, config.voiceExtras == false)
  if plain == "" then return end
  if #plain > TTS_TEXT_MAX then plain = truncUtf8(plain, TTS_TEXT_MAX) end
  local dir = noctalia.pluginDataDir()
  if type(dir) ~= "string" or dir == "" then return end
  noctalia.log("esper: TTS start model=" .. tostring(config.ttsModel) .. " voice_id=" .. tostring(config.ttsVoice) .. " chars=" .. #plain)
  local s = newTtsSession({ immediate = true })
  -- fire all chunk requests in parallel; playback starts as soon as chunk 1 is ready
  for _, c in ipairs(splitForTts(plain)) do
    s.addChunk(c)
  end
  s.finish()
end

-- ===== streaming TTS: speak sentence-by-sentence while the reply streams =====
-- the service feeds each visible text delta into streamTtsFeed; complete
-- sentences become TTS chunks immediately, so playback can start before the
-- reply finishes. Tied to the auto-tts pref (auto = speak every reply).
local STREAM_TTS_MIN = 40 -- don't vocalize fragments shorter than this mid-stream
local streamSess = nil

local function streamTtsFeed(delta)
  if type(delta) ~= "string" or delta == "" then return end
  if not cfg().autoTts then return end
  local config = cfg()
  if config.apiKey == "" then return end
  local dir = noctalia.pluginDataDir()
  if type(dir) ~= "string" or dir == "" then return end
  if streamSess == nil then
    noctalia.log("esper: TTS stream start model=" .. tostring(config.ttsModel) .. " voice_id=" .. tostring(config.ttsVoice))
    -- a reply session (not a preview): tape its audio and cite recent voice
    -- turns as conversation_history (preset voice + voice-led last turn only)
    streamSess = newTtsSession({
      immediate = false, -- status flips to "speaking" once chunk 1 plays
      saveAs = "a-" .. tostring(noctalia.nowMs() or os.time() * 1000) .. ".wav",
      history = vtHistoryForReply(),
    })
  end
  local s = streamSess
  s.raw = s.raw .. delta
  -- never cut inside an unclosed code fence: plainForTts strips whole blocks,
  -- but a mid-block cut would vocalize partial code
  local _, fences = s.raw:gsub("```", "")
  if fences % 2 == 1 then return end
  local unsent = s.raw:sub(s.sent + 1)
  -- emit up to the LAST sentence boundary, but only if long enough to be worth a request
  -- NB: the () position capture lands one char past the whitespace, so the
  -- piece ends at best-1 (same as splitForTts)
  local best = 0
  for pos in unsent:gmatch("[%.;!?:]%s()") do best = pos end
  if best > 1 and best - 1 >= STREAM_TTS_MIN then
    local piece = unsent:sub(1, best - 1)
    s.sent = s.sent + best - 1
    local plain = plainForTts(piece, config.voiceExtras == false)
    if plain ~= "" then s.addChunk(plain) end
  end
end

-- flush the tail of a streamed reply; returns false when no streaming session ran
local function streamTtsFinish()
  if streamSess == nil then return false end
  local s = streamSess
  streamSess = nil
  s.streaming = false -- reply done: from here on, playback owns the "speaking" status
  local rem = plainForTts(s.raw:sub(s.sent + 1), s.config.voiceExtras == false)
  if rem ~= "" then s.addChunk(rem) end
  s.finish()
  -- the service sets status "idle" on completion right before this call; if the
  -- session still has a chunk playing or in flight, put it back to "speaking"
  -- until the last chunk exits (pump sets "idle" there)
  if s.everSpoke and (s.playing or s.pending > 0 or s.nextPlay <= #s.chunks) then
    setStatus("speaking")
  end
  return true
end

local function abortStreamTts()
  if streamSess == nil then return end
  local s = streamSess
  streamSess = nil
  M.ttsGen = (M.ttsGen or 0) + 1
  -- killTtsPlayer also fires /tts/abort when THIS session owns the daemon's
  -- player (relay tier); the curl tier's pidfile kill is unchanged
  killTtsPlayer()
  if s.rec and not s.rec.resolved then s.rec.resolved = true end
  if type(s.cleanup) == "function" then pcall(s.cleanup) end -- drop the aborted turn's chunk files
end

-- ===== Voice cloning: saved custom voices via POST /v1/audio/voices =====
-- The panel sends esper.clone_voice = { path = "...", name = "..." }; the sample
-- is base64'd and POSTed by spawned processes (keeps callbacks inside the CPU
-- budget), the returned voice id becomes the TTS voice.
-- the API rejects samples over ~10 MiB (422 "Audio sample exceeds the maximum
-- allowed size of 10 MB"), verified: 10 MiB raw passes, 11.6 MB fails
local CLONE_MAX_BYTES = 10 * 1024 * 1024

-- The panel sends esper.pick_voice_file = true; we ask the daemon to run the
-- portal file-chooser (POST /portal/pick, single mode, PROTOCOL 13+). The pick
-- is async because the shell caps any one HTTP request at 30s: the daemon
-- answers an id immediately and we poll /portal/pick/result from the tick task
-- registered at the bottom (pollVoicePick) until the deadline.
local voicePick = nil -- { id = number, deadlineMs = number, nextAtMs = number }
local function pickVoiceFile()
  if not D.relay or not D.relay.relayReady() then
    noctalia.notifyError("Esper", "Voice clone: no file-chooser portal available (the daemon daemon is not running).")
    return
  end
  D.relay.relayPost("portal pick", "/portal/pick", {
    title = "Esper: pick a voice sample",
    timeout_secs = math.floor(defs.PICKER_TIMEOUT_MS / 1000) - 5,
    multiple = false,
  }, function(status, body)
    if status ~= 200 then return end -- dismissible by design: silent no-op
    local ok, res = pcall(noctalia.json.decode, body or "")
    if not ok or type(res) ~= "table" then return end
    if res.ok ~= true then
      if res.reason == "nobackend" then
        noctalia.notifyError("Esper", "Voice clone: no file-chooser portal available (install a FileChooser backend, e.g. Luciole).")
      end
      return
    end
    local now = noctalia.nowMs() or 0
    voicePick = { id = tonumber(res.id) or 0, deadlineMs = now + defs.PICKER_TIMEOUT_MS, nextAtMs = now + 1000 }
  end, { budget = 10, timeout_ms = 10000 })
end

-- update-tick poller for an in-flight voice-sample pick (run from this
-- module's tick task); delivers the first picked path to the clone_voice watch
local function pollVoicePick(nowMs)
  if not voicePick then return end
  if nowMs >= voicePick.deadlineMs then
    voicePick = nil -- dismissible by design: silent no-op
    return
  end
  if nowMs < voicePick.nextAtMs then return end
  voicePick.nextAtMs = nowMs + 1000
  local id = voicePick.id
  D.relay.relayPost("portal pick result", "/portal/pick/result", { id = id }, function(status, body)
    if status ~= 200 then return end
    local ok, res = pcall(noctalia.json.decode, body or "")
    if not ok or type(res) ~= "table" or res.done ~= true then return end
    voicePick = nil
    if res.status == 3 then
      noctalia.notifyError("Esper", "Voice clone: no file-chooser portal available (install a FileChooser backend, e.g. Luciole).")
      return
    end
    if res.status ~= 0 then return end -- cancelled/failed: silent no-op
    local paths = type(res.paths) == "table" and res.paths or {}
    local picked = type(paths[1]) == "string" and paths[1]:gsub("^%s+", ""):gsub("%s+$", "") or ""
    if picked == "" then return end
    noctalia.log("esper: voice sample picked: " .. picked)
    noctalia.state.set(SK.clone_voice, { path = picked })
  end, { budget = 5, timeout_ms = 5000 })
end

-- saved TTS voices (presets + cloned customs) for the panel's preset dropdown
local function scanVoices()
  local config = cfg()
  if config.apiKey == "" then return end
  local target = config.endpoint .. "/audio/voices?limit=100"
  -- both transports end in this parser: only the wire differs
  local function applyList(body)
    local data = noctalia.json.decode(body or "")
    local items = type(data) == "table" and data.items or nil
    if type(items) ~= "table" then return end
    -- dedupe cloned voices by name, keeping the newest (re-cloning same name
    -- leaves stale UUIDs behind otherwise); presets are unique by slug
    local newestByName, presets = {}, {}
    for _, v in ipairs(items) do
      if type(v) == "table" and type(v.id) == "string" then
        local name = type(v.name) == "string" and v.name or ""
        local slug = type(v.slug) == "string" and v.slug or ""
        if v.type == "custom" and name ~= "" then
          local key = name:lower()
          local prev = newestByName[key]
          if prev == nil or tostring(v.created_at or "") > tostring(prev.created_at or "") then
            newestByName[key] = v
          end
        elseif slug ~= "" then
          -- legacy Voxtral 2 emotion families (en_paul_*, fr_marie_*, gb_jane_*,
          -- gb_oliver_* - incl. their "- Neutral" entries) are pointless now that
          -- emotion is set inline via [emotion=...] tags; keep only gb_jane_neutral
          -- (the manifest default voice)
          local s = slug
          local emotionFamily = s:match("^en_paul_") or s:match("^fr_marie_") or s:match("^gb_oliver_")
            or (s:match("^gb_jane_") and s ~= "gb_jane_neutral")
          if not emotionFamily then
            table.insert(presets, v)
          end
        end
      end
    end
    local list = {}
    for _, v in pairs(newestByName) do
      table.insert(list, { id = v.id, name = v.name, label = v.name .. " (cloned)", custom = true })
    end
    for _, v in ipairs(presets) do
      -- presets carry a real name (James, Sheila, Sky...); slug is the fallback
      local pname = type(v.name) == "string" and v.name or ""
      table.insert(list, { id = v.id, name = pname, label = pname ~= "" and pname or tostring(v.slug), custom = false })
    end
    table.sort(list, function(a, b)
      if a.custom ~= b.custom then return a.custom end -- clones first
      return a.label:lower() < b.label:lower()
    end)
    noctalia.state.set(SK.voice_list, list)
  end
  -- relay first: the daemon injects the host bearer from keys.json, so a voice
  -- listing never creates a voice-hdr file when the daemon is live
  if daemonReady() then
    local url = defs.daemonEgressUrl(M.daemonPort, target, 0)
    if url ~= nil then
      local budget = 20
      local sent = voiceRelayCall("VOICE RELAY", url, nil, budget, function(res)
        if type(res) ~= "table" or res.status < 200 or res.status >= 300 then
          noctalia.log("esper: VOICE RELAY failed (status " .. tostring(res and res.status or 0) .. ") - keeping the current list (load-bearing)")
          return
        end
        applyList(res.body)
      end, "GET")
      if sent then return end
    end
  end
  noctalia.log("esper: VOICE list gated: daemon not live (load-bearing)")
end

-- after a successful clone, delete stale customs that share the new voice's
-- name (older re-clones), so the workspace and dropdown don't accumulate dupes.
-- PROTOCOL 18: the list and every DELETE ride /egress on the daemon (the
-- daemon injects the host key from keys.json) - the old spawned curl with a
-- key header FILE is gone, so no voice-hdr-cleanup.txt is ever written again.
-- Daemon-mandatory: when the daemon is not live the cleanup is skipped with a
-- log line (the next clone retries it).
local function cleanupCloneDuplicates(keepId, name)
  local config = cfg()
  if config.apiKey == "" then return end
  if not daemonReady() then
    noctalia.log("esper: clone-dupe cleanup gated: daemon not live (load-bearing)")
    return
  end
  local target = config.endpoint .. "/audio/voices?limit=100"
  local url = defs.daemonEgressUrl(M.daemonPort, target, 0)
  if url == nil then return end
  voiceRelayCall("VOICE RELAY", url, nil, 20, function(res)
    if type(res) ~= "table" or res.status < 200 or res.status >= 300 then return end
    local data = noctalia.json.decode(res.body or "")
    local items = type(data) == "table" and data.items or nil
    if type(items) ~= "table" then return end
    local lname = name:lower()
    for _, v in ipairs(items) do
      if v.type == "custom" and type(v.id) == "string" and v.id ~= keepId
        and type(v.name) == "string" and v.name:lower() == lname then
        local safeId = v.id:gsub("[^%w%-]", "") -- same charset guard as deleteVoice
        if safeId ~= "" then
          noctalia.log("esper: deleting stale clone " .. safeId .. " (" .. name .. ")")
          local delUrl = defs.daemonEgressUrl(M.daemonPort, config.endpoint .. "/audio/voices/" .. safeId, 0)
          if delUrl ~= nil then
            voiceRelayCall("VOICE RELAY", delUrl, nil, 20, function() end, "DELETE")
          end
        end
      end
    end
  end, "GET")
end

-- delete one cloned (custom) voice by id via DELETE /v1/audio/voices/<id>.
-- Presets are server-managed and never deletable from here; the panel's
-- preset dropdown only offers the trash button for custom entries. If the
-- deleted clone was the active TTS voice, fall back to the default preset so
-- playback never points at a dead id.
local function deleteVoice(id, name)
  local config = cfg()
  if config.apiKey == "" then
    noctalia.notifyError("Esper", "Voice delete: no API key configured.")
    return
  end
  -- id lands in a URL path via the argv form (no shell), but keep it to safe
  -- chars anyway so a malformed id can never traverse the path
  local safeId = type(id) == "string" and id:gsub("[^%w%-]", "") or ""
  if safeId == "" then return end
  local dir = noctalia.pluginDataDir()
  if type(dir) ~= "string" or dir == "" then return end
  local label = type(name) == "string" and name ~= "" and name or safeId
  noctalia.log("esper: voice delete id=" .. safeId .. " name=" .. label)
  -- the success side is shared: only the transport differs between the tiers
  local function deleted()
    noctalia.log("esper: voice deleted id=" .. safeId)
    noctalia.notify("Esper", "Voice '" .. label .. "' deleted.")
    if type(M.ttsPrefs) == "table" and M.ttsPrefs.voice == safeId then
      local d = defaultTtsPrefs()
      M.ttsPrefs.voice = d.voice
      M.ttsPrefs.voiceName = ""
      saveTtsPrefs()
      publishTtsPrefs()
    end
    scanVoices() -- refresh the preset dropdown
  end
  local hdrPath = dir .. "/voice-hdr.txt"
  local respPath = dir .. "/voice-resp.json"
  -- relay first: /egress gained DELETE for exactly this call, and the daemon
  -- injects the host bearer from keys.json - so no voice-hdr file is written
  -- while the daemon is live
  if daemonReady() then
    local url = defs.daemonEgressUrl(M.daemonPort, config.endpoint .. "/audio/voices/" .. safeId, 0)
    if url ~= nil then
      local budget = 20
      local sent = voiceRelayCall("VOICE DEL", url, nil, budget, function(res)
        if type(res) ~= "table" or res.status < 200 or res.status >= 300 then
          noctalia.log("esper: VOICE DEL failed (status " .. tostring(res and res.status or 0) .. ") - not retrying direct (load-bearing)")
          return
        end
        deleted()
      end, "DELETE")
      if sent then return end
    end
  end
  noctalia.log("esper: VOICE del gated: daemon not live (load-bearing)")
end

-- resolve a sample path or folder to "size<TAB>filepath": if the path is a
-- directory, take the first audio file in it (default voice folder is
-- ~/.esper/voices/)
-- (bare name, no traversal) and streams it upstream, so the sample never rides a
-- Luau string. The spawned python below writes it, and the boot sweep already
-- removes voice-req.json.
local VOICE_CLONE_BODY_FILE = "voice-req.json"

local function cloneVoice(samplePath, name)
  local config = cfg()
  if config.apiKey == "" then
    noctalia.notifyError("Esper", "Voice clone: no API key configured.")
    return
  end
  if type(samplePath) ~= "string" or not samplePath:match("%S") then return end
  local path = samplePath:gsub("^%s+", ""):gsub("%s+$", ""):gsub("^~", noctalia.getenv("HOME") or "")
  local dir = noctalia.pluginDataDir()
  if type(dir) ~= "string" or dir == "" then return end
  noctalia.log("esper: voice clone start path=" .. path)
  noctalia.notify("Esper", "Cloning voice from " .. path .. " - uploading sample...")
  -- resolve + stat the sample daemon-side (POST /fs/resolve: a directory
  -- resolves to its first audio file; readFile of a multi-MB wav inside the
  -- watch callback could blow its CPU budget and kill the callback)
  if not (D.relay and D.relay.relayReady()) then
    noctalia.notifyError("Esper", "Voice clone needs the loopback daemon (esperd) for the sample resolve.")
    return
  end
  D.relay.relayPostJson("fs resolve", "/fs/resolve", { path = path }, function(status, t)
    if status ~= 200 or type(t) ~= "table" or t.ok ~= true then
      noctalia.notifyError("Esper", "Voice clone: cannot read " .. path .. " (no audio file found)")
      return
    end
    local size = tonumber(t.size) or 0
    local resolved = type(t.path) == "string" and t.path or ""
    if resolved == "" then
      noctalia.notifyError("Esper", "Voice clone: cannot read " .. path)
      return
    end
    path = resolved
    if size <= 0 then
      noctalia.notifyError("Esper", "Voice clone: empty file " .. path)
      return
    end
    if size > CLONE_MAX_BYTES then
      noctalia.notifyError("Esper", "Voice clone: sample too large (" .. math.floor(size / 1048576) .. " MiB, max 10 MiB). Run esper-voice-prep on it first.")
      return
    end
    local fname = path:match("([^/]+)$") or "sample.wav"
    -- name the saved voice after the audio file (olivia.wav -> "olivia"),
    -- unless the caller passed an explicit name
    local pname = type(name) == "string" and name ~= "" and name or fname:gsub("%.[^%.]+$", "")
    noctalia.log("esper: voice clone file=" .. path .. " size=" .. size .. " name=" .. pname)
    local bodyPath = dir .. "/" .. VOICE_CLONE_BODY_FILE
    -- base64 + JSON body built DAEMON-side (POST /voice/clone-body, PROTOCOL 14)
    -- so callbacks stay inside the CPU budget and no python3 runs
    local prepOk = D.relay.relayPost("voice clone prep", "/voice/clone-body", {
      src = path, name = pname, filename = fname, dst = VOICE_CLONE_BODY_FILE,
      -- PROTOCOL 15: the clone's languages=[code] comes from the STT language
      -- setting (empty omits the field = provider default), not hardcoded en
      language = type(config.sttLanguage) == "string" and config.sttLanguage or "",
    }, function(status, body)
      local ok, res = pcall(noctalia.json.decode, body or "")
      if status ~= 200 or not ok or type(res) ~= "table" or res.ok ~= true then
        local reason = ok and type(res) == "table" and type(res.reason) == "string" and res.reason or "prep failed"
        noctalia.notifyError("Esper", "Voice clone: could not prepare request (" .. reason .. ")")
        return
      end
      -- the success side is shared by both transports
      local function cloned(id)
        if type(id) ~= "string" or id == "" then
          noctalia.notifyError("Esper", "Voice clone: response had no voice id.")
          return
        end
        if type(M.ttsPrefs) ~= "table" then M.ttsPrefs = defaultTtsPrefs() end
        M.ttsPrefs.voice = id
        M.ttsPrefs.voiceName = pname -- friendly name (audio file base name)
        saveTtsPrefs()
        publishTtsPrefs()
        noctalia.log("esper: voice cloned, id=" .. id .. " name=" .. pname)
        noctalia.notify("Esper", "Voice '" .. pname .. "' cloned and set as the TTS voice.")
        cleanupCloneDuplicates(id, pname)
        scanVoices() -- make the new clone appear in the preset dropdown
      end
      -- the daemon streams the prepared body FILE (a multi-MB base64 sample
      -- must never become a Luau string) and injects the host bearer from
      -- keys.json - bodyfile is a param of the LOOPBACK url, not of the target
      if not daemonReady() then
        noctalia.log("esper: VOICE clone gated: daemon not live (load-bearing)")
        noctalia.notifyError("Esper", "Voice clone needs the daemon daemon (loopback relay).")
        return
      end
      local base = defs.daemonEgressUrl(M.daemonPort, config.endpoint .. "/audio/voices", 0)
      if base ~= nil then
        local url = base .. "&bodyfile=" .. VOICE_CLONE_BODY_FILE
        local budget = 120
        voiceRelayCall("VOICE CLONE", url, nil, budget, function(res)
          if type(res) ~= "table" or res.status < 200 or res.status >= 300 then
            noctalia.log("esper: VOICE CLONE failed (status " .. tostring(res and res.status or 0) .. ") (load-bearing)")
            noctalia.notifyError("Esper", "Voice clone failed (HTTP " .. tostring(res and res.status or 0) .. ").")
            return
          end
          -- the id sits at the front of the JSON: take it from a bounded slice
          -- so an echoed multi-MB sample is never pattern-scanned
          cloned(res.body:sub(1, 8192):match('"id":"([^"]+)"'))
        end)
      end
    end, { budget = 30, timeout_ms = 30000 })
  end, 10000)
end

-- ===== Voice input (record + /audio/transcriptions) =====

-- bias entries for the STT request, built from the same memory store
-- that feeds the system prompt's remembered-keys line (M.memory, newest first):
-- first the memory keys (capped at STT_BIAS_MAX_KEYS), then the newest memory
-- contents truncated to STT_BIAS_CONTEXT_CHARS (capped at
-- STT_BIAS_CONTEXT_ENTRIES). Entries count toward the model's context window,
-- so the list is small by construction - remembered machine vocabulary then
-- transcribes correctly. Pure: no I/O, safe in callbacks.
local function sttBiasEntries()
  local entries = {}
  local mem = M.memory
  if type(mem) ~= "table" or #mem == 0 then return nil end
  local sorted = {}
  for _, e in ipairs(mem) do table.insert(sorted, e) end
  table.sort(sorted, function(a, b) return (a.updated_at or 0) > (b.updated_at or 0) end)
  for i = 1, math.min(#sorted, defs.STT_BIAS_MAX_KEYS) do
    local k = tostring(sorted[i].key or ""):gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
    if k ~= "" then table.insert(entries, k) end
  end
  for i = 1, math.min(#sorted, defs.STT_BIAS_CONTEXT_ENTRIES) do
    local c = truncUtf8(tostring(sorted[i].content or ""), defs.STT_BIAS_CONTEXT_CHARS)
    c = c:gsub("^%s+", ""):gsub("%s+$", "")
    if c ~= "" then table.insert(entries, c) end
  end
  -- an empty list must not ride the wire: the shell's json.encode picks array
  -- vs object by lua_objlen, so an empty table becomes "{}", and the daemon's
  -- Vec field rejects a JSON object - the whole body then 400s as "not JSON"
  -- (the toast this guards). nil omits the key; the daemon's serde default
  -- accepts that (and since 0.14.1 also tolerates "{}" itself).
  if #entries == 0 then return nil end
  return entries
end

local function voicePaths()
  local dir = noctalia.pluginDataDir()
  if type(dir) ~= "string" or dir == "" then return nil end
  return {
    dir = dir,
    wav = dir .. "/voice-in.wav",
    pid = dir .. "/voice.pid",
    hdr = dir .. "/stt-hdr.txt",
  }
end

local stopRecording -- forward declaration, defined below

local function startRecording()
  local p = voicePaths()
  if not p then return end
  local config = cfg()
  if config.apiKey == "" then
    noctalia.notifyError("Esper", "Voice input needs an API key.")
    return
  end
  local src = config.sttSource
  if not (noctalia.commandExists("pw-record") or noctalia.commandExists("arecord")) then
    noctalia.notifyError("Esper", "Voice input needs pw-record or arecord.")
    return
  end
  if not (D.relay and D.relay.relayReady()) then
    noctalia.notifyError("Esper", "Voice input needs the loopback daemon (esperd) - it is auto-installed/restarted at boot.")
    return
  end
  local rec = trackCall("record", function()
    noctalia.log("esper: recording watchdog, stopping")
    stopRecording()
  end)
  M.recordRec = rec
  -- PROTOCOL 18: the daemon owns the recorder - POST /stt/rec/start spawns
  -- pw-record/arecord into the wav, tracks the pid and removes stale files
  -- itself (the old shared-shell rm+spawn+pida dance is gone)
  D.relay.relayPostJson("stt rec start", "/stt/rec/start", { wav = p.wav, source = src }, function(status, t)
    if status ~= 200 or type(t) ~= "table" or t.ok ~= true then
      noctalia.notifyError("Esper", "Voice input could not start the recorder"
        .. (type(t) == "table" and type(t.error) == "string" and (": " .. t.error) or "."))
      if M.recordRec then M.recordRec.resolved = true M.recordRec = nil end
      noctalia.state.set(SK.recording, false)
      return
    end
  end, { budget = 10, timeout_ms = 10000 })
  setStatus("recording")
  noctalia.state.set(SK.recording, true)
end

local function killRecorder()
  local p = voicePaths()
  if not p then return end
  -- PROTOCOL 18: POST /stt/rec/stop - the daemon kills the recorder's process
  -- group and runs the pkill -f backstop on the unique wav path itself (an
  -- orphaned recorder keeps the source open and grows the wav forever, which
  -- is what broke push-to-talk on 2026-12-03)
  if D.relay and D.relay.relayReady() then
    D.relay.relayPost("stt rec stop", "/stt/rec/stop", { wav = p.wav }, function() end, { budget = 15, timeout_ms = 10000 })
  end
end

stopRecording = function()
  -- no-op when nothing is recording (guards against duplicate stop events)
  if M.recordRec == nil and noctalia.state.get(SK.recording) ~= true then return end
  local p = voicePaths()
  if not p then return end
  if M.recordRec then M.recordRec.resolved = true M.recordRec = nil end
  noctalia.state.set(SK.recording, false)
  local config = cfg()
  setStatus("transcribing")
  noctalia.log("esper: STT transcribe start model=" .. tostring(config.sttModel))

  -- One reply handler for both tiers: the provider status and body decide the
  -- whole outcome (422 retry, empty transcript, submit), so the relay tier and
  -- the frozen curl tier converge here instead of drifting apart.
  local handleReply, sendWav

  handleReply = function(code, raw, retried, wavPath)
    raw = type(raw) == "string" and raw or ""
    -- the API intermittently 422s "No model provided" on a well-formed request
    -- (the identical model arg got HTTP 200 seconds earlier), so retry once
    if code == 422 and not retried and raw:find("No model provided", 1, true) then
      noctalia.log("esper: STT http=422 no-model, retrying once")
      sendWav(wavPath, true)
      return
    end
    noctalia.log("esper: STT http=" .. tostring(code))
    -- always log the source levels so mic gain can be tuned (daemon-side
    -- ffmpeg volumedetect, POST /stt/rec/levels - PROTOCOL 18)
    if D.relay and D.relay.relayReady() then
      D.relay.relayPostJson("stt rec levels", "/stt/rec/levels", { wav = p.wav }, function(status, t)
        if status == 200 and type(t) == "table" and type(t.output) == "string" then
          noctalia.log("esper: STT recording levels: " .. t.output:gsub("%s+", " "):sub(1, 300))
        end
      end, { budget = 15, timeout_ms = 10000 })
    end
    local text = ""
    if code >= 200 and code < 300 and raw ~= "" then
      local data = noctalia.json.decode(raw)
      if type(data) == "table" and type(data.text) == "string" then text = data.text end
    end
    if text == "" then
      setStatus("idle")
      if code >= 200 and code < 300 then
        noctalia.notify("Esper", "Heard nothing - recording may be silent or from the wrong source. Check the 'Mic source' setting (pactl list sources short).")
      else
        noctalia.notifyError("Esper", "Transcription failed: HTTP " .. tostring(code) .. " " .. raw:gsub("%s+", " "):sub(1, 140))
      end
      return
    end
    text = text:gsub("^%s+", ""):gsub("%s+$", "")
    setStatus("idle")
    if text ~= "" then
      submit(text)
      vtCaptureUser(wavPath) -- tape the voice turn for contextual TTS history
    end
  end


  -- relay tier (stage 4b-1): the daemon builds the multipart body from the wav on
  -- disk and injects the key from keys.json, so this path writes no key file and
  -- no multi-MB string ever reaches a plugin callback. LOAD-BEARING: a
  -- dead/refused relay fails the transcription honestly (the curl tier is gone).
  sendWav = function(wavPath, retried)
    if daemonReady() then
      local url = defs.daemonSttUrl(M.daemonPort)
      -- context_bias is a Voxtral-only multipart field: omit it entirely when
      -- voice_extras is off (the daemon's de_luau_vec treats a missing bias
      -- as none, and other providers would reject unknown fields)
      local payloadTbl = {
        url = config.endpoint .. "/audio/transcriptions",
        model = config.sttModel,
        language = config.sttLanguage,
        wav = wavPath,
      }
      if config.voiceExtras ~= false then payloadTbl.bias = sttBiasEntries() end
      local payload = noctalia.json.encode(payloadTbl)
      if url ~= nil and type(payload) == "string" then
        local sent = voiceRelayCall("STT RELAY", url, payload, defs.DAEMON_STT_BUDGET_SECONDS, function(res)
          -- nil = unreachable or watchdogged; 5xx = the daemon could not deliver
          -- (transport arm). Load-bearing: fail, never downgrade.
          if res == nil or res.status == 0 or res.status >= 500 then
            noctalia.log("esper: STT RELAY relay failed (status " .. tostring(res and res.status or 0) .. ") - failing (load-bearing)")
            setStatus("error")
            noctalia.notifyError("Esper", "Transcription failed: daemon relay unreachable - STT requires the daemon.")
            return
          end
          -- the daemon answers HTTP 200 with a {ok,status,body} ENVELOPE that
          -- carries the provider's own status and body (SttReply) - handleReply
          -- wants exactly those, because the 422 no-model retry keys off them.
          -- Unwrap here: without it every 200 reads as an empty transcript and
          -- the turn always toasts "Heard nothing". A non-JSON body (the
          -- daemon's plain-text 400s) passes through unchanged.
          local code, raw = tonumber(res.status) or 0, type(res.body) == "string" and res.body or ""
          local env = noctalia.json.decode(raw)
          if type(env) == "table" and tonumber(env.status) ~= nil and env.body ~= nil then
            code = tonumber(env.status)
            raw = type(env.body) == "string" and env.body or ""
          end
          handleReply(code, raw, retried, wavPath)
        end)
        if sent then return end
      end
    end
    noctalia.log("esper: STT gated: daemon not live (load-bearing)")
    setStatus("error")
    noctalia.notifyError("Esper", "Transcription needs the daemon daemon (loopback relay) - it is auto-installed/restarted at boot.")
  end
  -- PROTOCOL 18: POST /stt/rec/stop does the whole stop sequence daemon-side -
  -- process-group kill + pkill backstop + the 0.6s flush wait + the optional
  -- gain ffmpeg - and answers the wav to upload (the gained file when the gain
  -- applied, else the raw one), so the upload never races the recorder flush
  local gainDb = config.sttGainDb
  local gainPath = p.dir .. "/voice-in-gain.wav"
  local useGain = gainDb ~= 0 and noctalia.commandExists("ffmpeg")
  if D.relay and D.relay.relayReady() then
    D.relay.relayPostJson("stt rec stop", "/stt/rec/stop", {
      wav = p.wav,
      gain_db = useGain and gainDb or 0,
      gain_path = useGain and gainPath or "",
    }, function(status, t)
      local up = p.wav
      if status == 200 and type(t) == "table" and t.ok == true and type(t.path) == "string" and t.path ~= "" then
        up = t.path
      end
      sendWav(up)
    end, { budget = 30, timeout_ms = 25000 })
  else
    noctalia.log("esper: STT rec stop gated: daemon not live (load-bearing)")
    setStatus("error")
    noctalia.notifyError("Esper", "Transcription needs the daemon (loopback relay) - it is auto-installed/restarted at boot.")
  end
end

-- ===== Live mic: realtime STT via the daemon's /stt/live relay (stage 4b-2) =====
-- The daemon owns pw-record AND the realtime websocket and publishes the same
-- JSON event shapes on the loopback SSE feed (ready / delta / turn / done /
-- error), so the event handler below is shared and the python bridge is gone.
-- Push-to-talk stays the default - the panel's Voice section toggles this mode
-- (tts.json liveMic).
local STT_LIVE_NO_EVENT_SECONDS = 15 -- dead-bridge budget; the bridge finalizes within ~6s of silence and errors or finishes within its 8s done-timeout
local STT_LIVE_MAX_SECONDS = 180 -- hard cap, belt under the bridge's 180s session watchdog
local STT_LIVE_PUBLISH_INTERVAL_MS = 100 -- live-caption publish throttle (publishStreamThrottled idea)

M.sttGen = M.sttGen or 0 -- live-session generation counter (staleness guard, the ttsGen pattern)


-- the stream runner takes a shell command string (not an argv table), so quote each arg

-- the bridge ships next to this file in the plugin source dir

-- hand the final transcript to the panel: when liveAutoSend is on, straight
-- to the chat through the "send" state key (the exact path the panel input
-- row's onSubmit uses, service.luau watch -> submit()); otherwise into the
-- input box via stt_input for editing before sending
local function deliverLiveTranscript(text)
  if type(text) ~= "string" or text == "" then return end
  -- auto-send: straight to the chat; the sent message already shows the
  -- text, so a copy in the input box would be redundant
  if type(M.ttsPrefs) == "table" and M.ttsPrefs.liveAutoSend == true then
    noctalia.state.set(SK.send, { text = text })
  else
    -- manual mode: the input box is the edit-then-send path
    noctalia.state.set(SK.stt_input, text)
  end
end

local startLiveSTT -- forward declarations, defined below
local stopLiveSTT

-- a user stop delivers the caption text synchronously (record watch in
-- service.luau), so no delivery depends on the bridge's wrap-up: the SIGTERM
-- below only makes the bridge stop the mic promptly, and the generation is
-- always bumped so late wrap-up lines are discarded by the gen guard (this
-- also guarantees no double delivery)
stopLiveSTT = function(fromWatchdog)
  local partial = type(M.liveText) == "string" and M.liveText or ""
  if M.sttLiveRelay then
    -- the daemon owns the mic AND the socket, so silence has to be asked for: a
    -- stop is an abort because the plugin does not wait for the daemon's final
    -- transcript (it delivers the streamed partial)
    M.sttLiveRelay = false
    local url = defs.daemonSttLiveUrl(M.daemonPort, "abort")
    if url ~= nil then
      voiceRelayCall("STT LIVE", url, "{}", defs.DAEMON_STT_LIVE_ACK_BUDGET_SECONDS, function() end)
    end
  end
  if M.sttLiveRec then M.sttLiveRec.resolved = true M.sttLiveRec = nil end
  M.sttGen = (M.sttGen or 0) + 1 -- in-flight onLine callbacks go stale
  M.sttLiveTape = nil -- a tape event not followed by a done is not a voice turn
  M.liveText = ""
  M.sttLiveLastPublishMs = 0
  noctalia.state.set(SK.stt_live, "")
  noctalia.state.set(SK.stt_live_session, false)
  noctalia.state.set(SK.stt_live_phase, "")
  if not M.busy then setStatus("idle") end
  if fromWatchdog then
    noctalia.notifyError("Esper", "Live mic timed out - the transcription session was stopped.")
  end
  return (partial:gsub("^%s+", ""):gsub("%s+$", ""))
end

-- One event handler for BOTH live tiers: the daemon's SSE feed carries the same
-- JSON shapes the python bridge prints on stdout, so picking a tier is a transport
-- swap and never a second event model.
local function handleLiveEvent(ev, gen)
  if M.sttGen ~= gen then return end -- superseded session
  if type(ev) ~= "table" then return end
  M.sttLiveLastEventAt = os.time()
  -- after a user stop the session key is already false and the generation is
  -- stale, so the tier's wrap-up lines are discarded by the gen guard above
  local sessActive = noctalia.state.get(SK.stt_live_session) == true
  if ev.type == "ready" then
    -- bounded log of the session echo: shows whether turn_detection applied
    noctalia.log("esper: live STT ready session=" .. truncUtf8(tostring(ev.session and noctalia.json.encode(ev.session) or "nil"), 300))
    if sessActive then setStatus("listening") end
  elseif ev.type == "delta" then
    -- deltas are append-only: forward as-is, never re-assembled
    if type(ev.text) == "string" and ev.text ~= "" then
      M.liveText = M.liveText .. ev.text
      -- throttled caption publish: at most one state.set per interval
      if sessActive then
        local now = noctalia.nowMs() or os.time() * 1000
        if now - (M.sttLiveLastPublishMs or 0) >= STT_LIVE_PUBLISH_INTERVAL_MS then
          M.sttLiveLastPublishMs = now
          noctalia.state.set(SK.stt_live, M.liveText)
        end
      end
    end
  elseif ev.type == "turn" then
    -- every turn event publishes a phase key so the panel re-renders while the
    -- session is active; a turn is open: keep the status at "listening"
    if sessActive then
      noctalia.state.set(SK.stt_live_phase, tostring(ev.event or ""))
    end
    if ev.event == "start" and sessActive then setStatus("listening") end
    -- turn ended: the transcript may still grow from trailing deltas while the
    -- tier wraps up (they keep appending); only the status changes
    if ev.event == "end" and sessActive then setStatus("transcribing") end
  elseif ev.type == "tape" then
    -- PROTOCOL 15: the daemon taped this utterance (voicetape/<file>); index it
    -- as the user turn once the final transcript confirms it was real speech
    if sessActive and type(ev.file) == "string" and ev.file ~= "" then
      M.sttLiveTape = ev.file
    end
  elseif ev.type == "done" then
    local text = type(ev.text) == "string" and ev.text or ""
    text = text:gsub("^%s+", ""):gsub("%s+$", "")
    noctalia.log("esper: live STT done chars=" .. #text .. (ev.partial == true and " (partial)" or ""))
    -- tape the voice turn for contextual TTS history (empty transcript = noise)
    if text ~= "" and type(M.sttLiveTape) == "string" and M.sttLiveTape ~= "" then
      vtAdd("user", M.sttLiveTape, text)
    end
    M.sttLiveTape = nil
    stopLiveSTT()
    deliverLiveTranscript(text)
  elseif ev.type == "warn" then
    -- additive tier event (e.g. mic rate differs from the requested one)
    noctalia.log("esper: live STT: " .. truncUtf8(tostring(ev.message or ""), 200))
  elseif ev.type == "error" then
    -- after a user stop the gen guard already discarded this line; a live
    -- session's error is a real failure and stops the session
    if noctalia.state.get(SK.stt_live_session) == true then
      noctalia.notifyError("Esper", "Live mic: " .. truncUtf8(tostring(ev.message or "unknown error"), 160))
      stopLiveSTT()
    else
      noctalia.log("esper: live STT error after stop: " .. truncUtf8(tostring(ev.message or ""), 160))
    end
  end
end


-- Relay tier (stage 4b-2): the daemon owns pw-record AND the websocket, so this
-- only starts the session and subscribes to the loopback event feed. Returns true
-- when the relay took the session (a failure answers false so the caller falls
-- back to the frozen bridge).
local liveRelayStart
liveRelayStart = function(config, gen)
  if not daemonReady() then return false end
  local startUrl = defs.daemonSttLiveUrl(M.daemonPort, "start")
  local eventsUrl = defs.daemonSttLiveUrl(M.daemonPort, "events")
  if startUrl == nil or eventsUrl == nil then return false end
  local model = config.sttRealtimeModel
  if type(model) ~= "string" or model == "" then model = defs.PROVIDER.sttRealtimeModel end
  local payload = noctalia.json.encode({
    url = defs.sttRealtimeUrl(config.endpoint, model),
    model = model,
    language = config.sttLanguage,
    bias = sttBiasEntries(),
    sample_rate = 16000,
    mic_target = config.sttSource,
  })
  if type(payload) ~= "string" then return false end
  local function abortRelay()
    local url = defs.daemonSttLiveUrl(M.daemonPort, "abort")
    if url == nil then return end
    voiceRelayCall("STT LIVE", url, "{}", defs.DAEMON_STT_LIVE_ACK_BUDGET_SECONDS, function() end)
  end
  local attempted = voiceRelayCall("STT LIVE", startUrl, payload, defs.DAEMON_STT_LIVE_ACK_BUDGET_SECONDS, function(res)
    if M.sttGen ~= gen then return end
    if res == nil or res.status < 200 or res.status >= 300 then
      noctalia.log("esper: live STT relay start failed (status " .. tostring(res and res.status or 0) .. ") - failing (load-bearing)")
      noctalia.notifyError("Esper", "Live mic failed: daemon relay unreachable - live mic requires the daemon.")
      stopLiveSTT()
      return
    end
    local ack = noctalia.json.decode(res.body or "")
    if type(ack) == "table" and ack.ok == false then
      -- the daemon refused for a reason worth surfacing (no recorder on PATH)
      noctalia.log("esper: live STT relay refused the session")
      noctalia.notifyError("Esper", "Live mic: " .. truncUtf8(tostring(ack.error or "relay refused the session"), 120))
      stopLiveSTT()
      return
    end
    M.sttLiveRelay = true
    -- the daemon caps this response when the session ends, so onClose is the
    -- natural teardown path instead of a timer
    local req = {
      url = eventsUrl,
      method = "GET",
      headers = { "Authorization: Bearer " .. tostring(M.daemonToken or "") },
    }
    local handle = noctalia.httpStream(req, function(line)
      if M.sttGen ~= gen then return end
      local body = line:match("^data:%s*(.*)$")
      if body == nil or body == "" then return end
      handleLiveEvent(noctalia.json.decode(body), gen)
    end, function(result)
      if M.sttGen ~= gen then return end
      if noctalia.state.get(SK.stt_live_session) ~= true then return end
      noctalia.log("esper: live STT event feed closed (status " .. tostring(result and result.status or 0) .. ")")
      stopLiveSTT()
    end)
    if handle == nil then
      noctalia.log("esper: live STT event feed unavailable - aborting the relay session")
      abortRelay()
      stopLiveSTT()
      return
    end
    setStatus("listening")
    noctalia.state.set(SK.stt_live, "")
    noctalia.state.set(SK.stt_live_session, true)
  end)
  return attempted == true
end

startLiveSTT = function()
  if noctalia.state.get(SK.stt_live_session) == true then return end -- already running
  local config = cfg()
  if config.apiKey == "" then
    noctalia.notifyError("Esper", "Live mic needs an API key.")
    return
  end
  -- the realtime transcription websocket route + event shapes are
  -- Voxtral-specific, so live mic is part of voice_extras: off = refuse
  -- honestly instead of dialling a route the provider likely does not serve
  if config.voiceExtras == false then
    noctalia.log("esper: live mic refused: voice_extras is off (realtime STT is a Voxtral extra)")
    noctalia.notifyError("Esper", "Live mic needs the provider's realtime transcription API - it is off with the 'Voxtral-style speech extras' setting.")
    return
  end
  -- barge-in: speaking cancels TTS playback (same as any new recording would)
  killTtsPlayer()
  M.ttsGen = (M.ttsGen or 0) + 1
  M.sttGen = (M.sttGen or 0) + 1
  local gen = M.sttGen
  M.liveText = ""
  M.sttLiveRelay = false
  M.sttLiveLastPublishMs = 0
  M.sttLiveLastEventAt = os.time()
  -- hard cap under the tier's own watchdog; the no-events budget lives in
  -- liveSttWatchdog (run from the tick task registered at the bottom)
  M.sttLiveRec = trackCall("stt-live", function()
    noctalia.log("esper: live STT hard cap fired, stopping")
    stopLiveSTT(true)
  end, STT_LIVE_MAX_SECONDS)
  -- the relay is the only live-mic tier (the python bridge is deleted): a dead
  -- or older daemon fails the session honestly, never to nothing
  if liveRelayStart(config, gen) then return end
  noctalia.log("esper: live mic gated: daemon not live (load-bearing)")
  noctalia.notifyError("Esper", "Live mic needs the daemon daemon (loopback relay) - it is auto-installed/restarted at boot.")
end

-- run from this module's tick task: a live session that has produced no
-- bridge line for STT_LIVE_NO_EVENT_SECONDS is a dead bridge (a crash or
-- SIGKILL leaves no line), not a silent speaker - the bridge now finalizes
-- within ~6s of silence and errors or finishes within its 8s done-timeout
local function liveSttWatchdog(now)
  if noctalia.state.get(SK.stt_live_session) ~= true then return end
  local last = M.sttLiveLastEventAt
  if type(last) == "number" and type(now) == "number" and now - last > STT_LIVE_NO_EVENT_SECONDS then
    noctalia.log("esper: live STT stalled (" .. (now - last) .. "s without an event), stopping")
    noctalia.notifyError("Esper", "Live mic stopped - no response from the transcription bridge.")
    stopLiveSTT()
  end
end

-- ===== update() tick task owned by this module (every tick) =====
-- live-mic stall watchdog: no bridge events for STT_LIVE_NO_EVENT_SECONDS means
-- the session is dead; plus the async portal pick poll (PROTOCOL 13)
tick.every(0, function(now)
  liveSttWatchdog(now) -- now is os.time() SECONDS, matching sttLiveLastEventAt
  -- voicePick's deadline/nextAt stamps are noctalia.nowMs() MILLISECONDS (set in
  -- pickVoiceFile), so the tick's seconds must NOT be passed in: seconds are
  -- always < nextAtMs, the poll never fired and a picked sample never reached
  -- clone_voice (the clone button opened the dialog but then did nothing)
  pollVoicePick(noctalia.nowMs() or 0)
end)

return {
  clampVolumeDb = clampVolumeDb,
  clampExpressiveness = clampExpressiveness,
  defaultTtsPrefs = defaultTtsPrefs,
  publishTtsPrefs = publishTtsPrefs,
  saveTtsPrefs = saveTtsPrefs,
  loadTtsPrefs = loadTtsPrefs,
  ttsAutoOn = ttsAutoOn,
  speakText = speakText,
  plainForTts = plainForTts,
  streamTtsFeed = streamTtsFeed,
  streamTtsFinish = streamTtsFinish,
  abortStreamTts = abortStreamTts,
  pickVoiceFile = pickVoiceFile,
  pollVoicePick = pollVoicePick,
  scanVoices = scanVoices,
  cloneVoice = cloneVoice,
  deleteVoice = deleteVoice,
  startRecording = startRecording,
  stopRecording = stopRecording,
  startLiveSTT = startLiveSTT,
  stopLiveSTT = stopLiveSTT,
  deliverLiveTranscript = deliverLiveTranscript,
  liveSttWatchdog = liveSttWatchdog,
  killTtsPlayer = killTtsPlayer,
  killRecorder = killRecorder,
}
end
