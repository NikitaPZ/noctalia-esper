-- voice.luau — module for the esper service entry. Factory: receives the
-- noctalia API and the shared D table (D.M/D.PREFIX/D.defs are set before
-- require; D.<fn> forwarders resolve at call time). Returns one table.
return function(noctalia, D)
local M = D.M
local PREFIX = D.PREFIX
local defs = D.defs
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

local function defaultTtsPrefs()
  -- seed values for tts.json; the panel's Voice view owns these afterwards, so
  -- the manifest no longer declares auto_tts/tts_voice/tts_volume_db
  return {
    auto = false,
    volumeDb = clampVolumeDb(6),
    voice = "gb_jane_neutral",
    voiceName = "", -- friendly name of a cloned voice (file name), display only
    liveMic = false, -- live realtime STT session instead of push-to-talk
    liveAutoSend = true, -- submit the live transcript instead of only filling the input (always on; no toggle)
  }
end

local function publishTtsPrefs()
  if type(M.ttsPrefs) ~= "table" then return end
  M.ttsPrefsLastPublished = noctalia.json.encode(M.ttsPrefs)
  noctalia.state.set(PREFIX .. "tts_prefs", M.ttsPrefs)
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
      if type(data.voice) == "string" and data.voice ~= "" then M.ttsPrefs.voice = data.voice end
      if type(data.voiceName) == "string" then M.ttsPrefs.voiceName = data.voiceName end
      if type(data.liveMic) == "boolean" then M.ttsPrefs.liveMic = data.liveMic end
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

-- ===== Text-to-speech (Mistral's /audio/speech; the request still sends both
-- voice_id and voice so a revert to another provider needs no code change) =====
-- Inline expressiveness tags ([emotion=<value>], [pace=<value>], plus sparing
-- disfluencies like [laugh]/[um]/[sigh]) are part of the TTS input: plainForTts
-- passes them through and textrender.luau's stripEmotionTags removes them from
-- the display. The supported vocabulary (34 emotions, 5 paces) comes from
-- Mistral's TTS emotion-and-pace-tags docs - do not re-derive it from the
-- system prompt; defs.luau documents it for the model.

-- ===== Sidecar relay (stage 4a) =====
-- Readiness comes from web.luau (the module that owns the transport), the
-- port/token from the shared M (the same fields service.probeSidecar stashes).
-- LOAD-BEARING (policy amended 2026-12-03): with no live relay the voice calls
-- fail honestly; the spawned curl/python tiers survive only under
-- DEBUG_DIRECT_TRANSPORT as the debug hatch / test oracle.

local function sidecarReady()
  if type(D.web) ~= "table" then return false end
  local ready = D.web.sidecarRelayReady
  if type(ready) ~= "function" then return false end
  return ready() == true
end

-- DEBUG escape hatch (load-bearing policy, amended 2026-12-03): the spawned
-- curl/python tiers are NEVER auto-selected. Flip to true only to A/B the
-- daemon against the frozen direct path while debugging it; revert before
-- committing.
local DEBUG_DIRECT_TRANSPORT = false

-- One loopback call to the daemon. Every call is wrapped in its own record,
-- because on this shell a refused loopback connect NEVER reaches its callback -
-- the watchdog is the live downgrade path, and it hands onDone(nil) exactly like
-- the callback's failure arm so callers have ONE fallback branch.
-- The bearer here is the SIDECAR token; a provider key never enters this table -
-- the daemon injects it from keys.json, which is the only relay-path transport.
local function voiceRelayCall(kind, url, body, budget, onDone, method)
  if type(url) ~= "string" or url == "" then return false end
  if type(M.sidecarToken) ~= "string" or M.sidecarToken == "" then return false end
  local rec = trackCall(kind, function() onDone(nil) end, budget)
  local req = {
    url = url,
    method = method or "POST",
    headers = { "Authorization: Bearer " .. M.sidecarToken, "Content-Type: application/json" },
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
  if not sidecarReady() then return end
  local url = defs.sidecarTtsUrl(M.sidecarPort, "abort")
  if url == nil then return end
  local budget = defs.SIDECAR_TTS_ABORT_BUDGET_SECONDS
  -- fire and forget: the click must not wait for an answer, and abort is
  -- idempotent daemon-side
  voiceRelayCall("TTS RELAY", url, "{}", budget, function() end)
end

-- kill the external TTS player process(es) (if any); callers bump M.ttsGen to invalidate end callbacks
local function killTtsPlayer()
  -- a relay session has no plugin-side player: its silence is the daemon's, so
  -- the same click has to reach /tts/abort
  relayAbortLive()
  local dir = noctalia.pluginDataDir()
  if type(dir) ~= "string" or dir == "" then return end
  noctalia.runAsync(
    "for f in '" .. dir .. "'/tts-play-*.pid; do [ -f \"$f\" ] && kill \"$(cat \"$f\")\" 2>/dev/null; done; rm -f '" .. dir .. "'/tts-play-*.pid",
    nil
  )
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


local function plainForTts(s)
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
  return (s:gsub("^%s+", ""):gsub("%s+$", ""))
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
    raw = "", sent = 0, -- streaming bookkeeping
    streaming = (opts.immediate == false), -- true while the reply is still streaming in
    cleaned = false,
    -- relay tier (stage 4a): decided ONCE at session start, never mid-session
    relay = false, decided = false, queued = {}, acked = 0,
    phonemeHints = nil, -- parsed tts_pronunciation_hints map, set below (once per session)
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
  local function playFile(path, onEnd, chunkIdx)
    local pidPath = s.dir .. "/tts-play-" .. s.gen .. "-" .. tostring(chunkIdx) .. ".pid"
    local cmd
    if noctalia.commandExists("pw-play") then
      cmd = "echo $$ > '" .. pidPath .. "'; exec pw-play '" .. path .. "'"
    elseif noctalia.commandExists("paplay") then
      cmd = "echo $$ > '" .. pidPath .. "'; exec paplay '" .. path .. "'"
    elseif noctalia.commandExists("ffplay") then
      cmd = "echo $$ > '" .. pidPath .. "'; exec ffplay -nodisp -autoexit -loglevel error '" .. path .. "'"
    end
    if not cmd then
      -- fallback: noctalia sound API (cannot be stopped); it needs a wav for
      -- the duration estimate, so convert an opus chunk via ffmpeg when possible
      -- and load that wav; without ffmpeg (or on conversion failure) fall back
      -- to loading the chunk as-is, which keeps the error path below
      local function loadAndPlay(audioPath)
        noctalia.sound.load("esper-tts", audioPath, function(ok)
          if ok then
            noctalia.sound.play("esper-tts")
            local dur = math.ceil((wavDurationSeconds(audioPath) or 15) + 1)
            noctalia.runAsync("sleep " .. tostring(dur), function() onEnd() end, (dur + 2) * 1000)
          else
            noctalia.notifyError("Esper", "TTS: could not load the audio file.")
            onEnd()
          end
        end)
      end
      if path:sub(-5) == ".opus" and noctalia.commandExists("ffmpeg") then
        local fbPath = s.dir .. "/tts-fallback-" .. s.gen .. "-" .. tostring(chunkIdx) .. ".wav"
        noctalia.runAsync({ "ffmpeg", "-y", "-loglevel", "error", "-i", path, fbPath }, function(r)
          if M.ttsGen ~= s.gen then return end
          if r.exitCode == 0 and not r.timedOut then loadAndPlay(fbPath) else loadAndPlay(path) end
        end, 15000)
      else
        loadAndPlay(path)
      end
      return
    end
    noctalia.runAsync(cmd, function()
      noctalia.runAsync("rm -f '" .. pidPath .. "'", nil)
      onEnd()
    end, 600000)
  end

  -- play chunks strictly in order; only skip a chunk once nothing is in flight
  -- (i.e. it failed), never one that is still being generated
  local function pump()
    if M.ttsGen ~= s.gen then return end
    if s.playing then return end
    while s.nextPlay <= #s.chunks and s.wavs[s.nextPlay] == nil and s.pending == 0 do
      s.nextPlay = s.nextPlay + 1
    end
    if s.nextPlay > #s.chunks then
      -- streaming sessions may still receive chunks; only resolve at the very end
      if s.finished and s.pending == 0 then
        if not s.rec.resolved then s.rec.resolved = true end
        cleanupChunkFiles() -- every chunk played or skipped: the turn's files can go
        setStatus("idle")
      end
      return
    end
    if s.wavs[s.nextPlay] == nil then return end -- still generating; its chunkDone re-pumps
    s.playing = true
    -- mid-stream only the first chunk flips the status (incoming deltas keep it
    -- at "streaming" anyway); once the reply is done, every chunk re-asserts
    -- "speaking" so a tail played after completion isn't shown as idle
    if not s.everSpoke or not s.streaming then s.everSpoke = true setStatus("speaking") end
    local i = s.nextPlay
    noctalia.log("esper: TTS playing chunk " .. i .. "/" .. #s.chunks)
    playFile(s.wavs[i], function()
      s.playing = false
      if M.ttsGen ~= s.gen then cleanupChunkFiles(); return end
      s.nextPlay = i + 1
      pump()
    end, i)
  end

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
  local relayRequestChunk, relayFinish, relayDead, requestChunk, curlRequestChunk

  -- Mid-session relay death (an ack that never came, or an error answer): abort
  -- the daemon session and fail THIS turn loudly. Deliberately no mid-session
  -- switch to curl - the sidecar is an accelerator, and the one-shot decision at
  -- session start is what covers the common dead-daemon case.
  relayDead = function(why)
    if s.rec.resolved then return end
    local short = truncUtf8(why, 120)
    noctalia.log("esper: TTS relay failed (" .. short .. ")")
    ttsRelayLive = false
    local url = defs.sidecarTtsUrl(M.sidecarPort, "abort")
    if url ~= nil then
      local budget = defs.SIDECAR_TTS_ABORT_BUDGET_SECONDS
      voiceRelayCall("TTS RELAY", url, "{}", budget, function() end)
    end
    failOnce("TTS relay failed (" .. short .. ").")
  end

  relayRequestChunk = function(i, chunkText)
    local body = {
      model = s.config.ttsModel, input = chunkText,
      voice_id = s.config.ttsVoice, voice = s.config.ttsVoice,
      -- wav, not opus: the daemon parses RIFF s16 and plays raw PCM, and the
      -- per-chunk ffmpeg transcode of the curl tier disappears with it
      response_format = "wav",
    }
    if s.phonemeHints ~= nil then body.phoneme_hints = s.phonemeHints end
    local encoded = noctalia.json.encode(body)
    local payload = type(encoded) == "string" and noctalia.json.encode({
      url = s.config.endpoint .. "/audio/speech",
      body = encoded,
      gain_db = s.config.ttsVolumeDb,
      seq = i,
    }) or nil
    local url = defs.sidecarTtsUrl(M.sidecarPort, "chunk")
    if type(payload) ~= "string" or url == nil then
      s.pending = s.pending - 1
      noctalia.log("esper: TTS chunk " .. i .. " failed: could not encode the relay request")
      if s.pending == 0 and not s.everSpoke then failOnce("TTS failed: could not encode request.") end
      return
    end
    -- the ack says "queued", not "played": the daemon answers before its fetch
    -- task starts, so this callback stays a few Lua statements wide
    local budget = defs.SIDECAR_TTS_ACK_BUDGET_SECONDS
    local sent = voiceRelayCall("TTS RELAY", url, payload, budget, function(res)
      if M.ttsGen ~= s.gen then return end
      s.pending = s.pending - 1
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
    local url = defs.sidecarTtsUrl(M.sidecarPort, "stop")
    -- PER CALL, not per drain: the watchdog and the request's timeout_ms both have
    -- to stay under the shell's 30s cap
    local budget = defs.SIDECAR_TTS_STOP_SLICE_SECONDS + 5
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
          if now - firstIssued > defs.SIDECAR_TTS_STOP_BUDGET_SECONDS * 1000 then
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
  requestChunk = function(i, chunkText)
    if s.relay then return relayRequestChunk(i, chunkText) end
    return curlRequestChunk(i, chunkText)
  end

  -- assigned, not declared: the dispatcher above already closed over this name
  curlRequestChunk = function(i, chunkText)
    local bodyPath = s.dir .. "/tts-req-" .. i .. ".json"
    local respPath = s.dir .. "/tts-resp-" .. i .. ".txt"
    local b64Path = s.dir .. "/tts-audio-" .. i .. ".b64"
    local chunkPath = s.dir .. "/tts-chunk-" .. i .. ".opus"
    local gainPath = s.dir .. "/tts-chunk-" .. i .. "-gain.wav"
    -- per-chunk header file (parallel chunks share nothing); deleted in the
    -- curl callback below, success or failure
    local hdrPath = s.dir .. "/tts-hdr-" .. s.gen .. "-" .. i .. ".txt"
    noctalia.writeFile(hdrPath, "Authorization: Bearer " .. s.config.apiKey .. "\nContent-Type: application/json\n")
    -- send both voice field names: Mistral uses voice_id, OpenAI-compatible APIs use voice
    -- opus format: ~10x smaller payloads, so chunk 1 starts playing sooner;
    -- the gain branch and the sound-API fallback transcode back to wav via ffmpeg
    local body = { model = s.config.ttsModel, input = chunkText, voice_id = s.config.ttsVoice, voice = s.config.ttsVoice, response_format = "opus" }
    -- the whole hint map goes with every chunk: a hint only matters when its
    -- word appears in that chunk's text, so per-chunk filtering is pointless
    if s.phonemeHints ~= nil then body.phoneme_hints = s.phonemeHints end
    local encoded = noctalia.json.encode(body)
    if type(encoded) ~= "string" then
      pcall(noctalia.removeFile, hdrPath)
      noctalia.log("esper: TTS chunk " .. i .. " failed: could not encode request body")
      s.pending = s.pending - 1
      if s.pending == 0 and not s.wavs[1] then failOnce("TTS failed: could not encode request.") end
      pump()
      return
    end
    noctalia.writeFile(bodyPath, encoded)
    noctalia.runAsync({
      "curl", "--silent", "--show-error", "--connect-timeout", "5", "--max-time", "30", "--proto", "=https",
      "-X", "POST", "-H", "@" .. hdrPath, "--data", "@" .. bodyPath,
      "-o", respPath, "-w", "%{http_code}", s.config.endpoint .. "/audio/speech",
    }, function(res)
      -- the key file must not outlive this request, whatever the outcome
      pcall(noctalia.removeFile, hdrPath)
      if M.ttsGen ~= s.gen then cleanupChunkFiles(); return end -- superseded mid-flight
      local function chunkDone(path)
        s.wavs[i] = path
        s.pending = s.pending - 1
        pump()
      end
      local function chunkFailed(msg)
        noctalia.log("esper: TTS chunk " .. i .. " failed: " .. msg:sub(1, 120))
        s.pending = s.pending - 1
        if s.pending == 0 and not s.wavs[1] then failOnce(msg) end
        pump()
      end
      if res.timedOut or res.exitCode ~= 0 then
        chunkFailed("TTS request failed (" .. truncUtf8(tostring(res.stderr or res.exitCode):gsub("%s+", " "), 140) .. ").")
        return
      end
      local code = tonumber(res.stdout or "") or 0
      if code < 200 or code >= 300 then
        local rawErr = noctalia.readFile(respPath)
        chunkFailed("TTS failed: HTTP " .. code .. " " .. truncUtf8(tostring(rawErr or ""):gsub("%s+", " "), 160))
        return
      end
      -- extract audio_data with plain finds (cheap); decode base64 via the
      -- base64 binary so no heavy per-char Luau work runs in this callback
      local raw = noctalia.readFile(respPath)
      if type(raw) ~= "string" or raw == "" then
        chunkFailed("TTS failed: empty response body.")
        return
      end
      local rawAudio = false
      local fs = raw:find("\"audio_data\":\"", 1, true)
      if not fs then
        -- raw binary body instead of JSON: RIFF (wav) or OggS (opus container)
        local magic = raw:sub(1, 4)
        if magic == "RIFF" or magic == "OggS" then
          noctalia.writeFile(chunkPath, raw)
          rawAudio = true
        else
          chunkFailed("TTS failed: no audio_data in response: " .. truncUtf8(raw:gsub("%s+", " "), 160))
          return
        end
      else
        local s2 = fs + 14
        local e = raw:find("\"", s2, true)
        if not e then
          chunkFailed("TTS failed: malformed audio_data.")
          return
        end
        noctalia.writeFile(b64Path, raw:sub(s2, e - 1))
      end
      if rawAudio then
        chunkDone(chunkPath)
        return
      end
      local decodeArgv
      if noctalia.commandExists("openssl") then
        decodeArgv = { "openssl", "base64", "-d", "-A", "-in", b64Path, "-out", chunkPath }
      else
        decodeArgv = { "base64", "-d", b64Path }
      end
      local decodeOk = noctalia.runAsync(decodeArgv, function(r2)
        if M.ttsGen ~= s.gen then cleanupChunkFiles(); return end
        if r2.timedOut or r2.exitCode ~= 0 then
          chunkFailed("TTS: base64 decode failed (" .. truncUtf8(tostring(r2.stderr or r2.exitCode):gsub("%s+", " "), 120) .. ").")
          return
        end
        if decodeArgv[1] == "base64" then
          local data = r2.stdout or ""
          local magic = data:sub(1, 4)
          if r2.stdoutTruncated or data == "" or (magic ~= "RIFF" and magic ~= "OggS") then
            chunkFailed("TTS: base64 decode produced invalid audio.")
            return
          end
          noctalia.writeFile(chunkPath, data)
        end
        -- volume gain per chunk (ffmpeg decodes the opus input, encodes wav),
        -- then hand off to the playback chain
        local gainDb = s.config.ttsVolumeDb
        if gainDb ~= 0 and noctalia.commandExists("ffmpeg") then
          noctalia.runAsync({ "ffmpeg", "-y", "-loglevel", "error", "-i", chunkPath, "-af", "volume=" .. gainDb .. "dB", gainPath }, function(r3)
            if M.ttsGen ~= s.gen then cleanupChunkFiles(); return end
            if r3.exitCode == 0 and not r3.timedOut then chunkDone(gainPath) else chunkDone(chunkPath) end
          end, 15000)
        else
          chunkDone(chunkPath)
        end
      end, 10000)
      if decodeOk == false then chunkFailed("TTS: could not run base64.") end
    end, 35000)
  end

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
    if s.relay then relayFinish() else pump() end
  end

  -- The transport is decided ONCE, at session start, and never revisited. Since
  -- the 2026-12-03 load-bearing policy the relay IS the only tier: a refused
  -- relay start (no player, dying daemon) or no relay at all fails the turn
  -- honestly - the curl tier survives only under DEBUG_DIRECT_TRANSPORT. A
  -- relay that dies mid-session fails the turn instead of switching.
  local function decide(relay)
    if s.decided then return end
    s.decided = true
    s.relay = relay == true
    if s.relay then
      ttsRelayLive = true
      noctalia.log("esper: TTS relay session start (" .. tostring(#s.queued) .. " chunk(s) held)")
    elseif not DEBUG_DIRECT_TRANSPORT then
      noctalia.log("esper: TTS gated: no live relay session (load-bearing) - failing the turn")
      s.finished = true
      failOnce("TTS FAILED: sidecar is not running or refused the session - voice requires the daemon (loopback relay). Boot auto-installs/restarts it; use the Sidecar row in Settings, then retry.")
      return
    end
    local held = s.queued
    s.queued = {}
    for _, i in ipairs(held) do requestChunk(i, s.chunks[i]) end
    if s.finished then
      if s.relay then relayFinish() else pump() end
    end
  end

  if sidecarReady() then
    local url = defs.sidecarTtsUrl(M.sidecarPort, "start")
    -- a fresh session always wins the slot daemon-side (single-session invariant),
    -- so the previous session's player is already gone after this answers
    local budget = defs.SIDECAR_TTS_ACK_BUDGET_SECONDS
    local sent = url ~= nil and voiceRelayCall("TTS RELAY", url, "{}", budget, function(res)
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
  local plain = plainForTts(text)
  if plain == "" then return end
  if #plain > TTS_TEXT_MAX then plain = truncUtf8(plain, TTS_TEXT_MAX) end
  local dir = noctalia.pluginDataDir()
  if type(dir) ~= "string" or dir == "" then return end
  if not noctalia.commandExists("curl") then
    noctalia.notifyError("Esper", "TTS needs curl on PATH.")
    return
  end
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
  if config.apiKey == "" or not noctalia.commandExists("curl") then return end
  local dir = noctalia.pluginDataDir()
  if type(dir) ~= "string" or dir == "" then return end
  if streamSess == nil then
    noctalia.log("esper: TTS stream start model=" .. tostring(config.ttsModel) .. " voice_id=" .. tostring(config.ttsVoice))
    streamSess = newTtsSession({ immediate = false }) -- status flips to "speaking" once chunk 1 plays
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
    local plain = plainForTts(piece)
    if plain ~= "" then s.addChunk(plain) end
  end
end

-- flush the tail of a streamed reply; returns false when no streaming session ran
local function streamTtsFinish()
  if streamSess == nil then return false end
  local s = streamSess
  streamSess = nil
  s.streaming = false -- reply done: from here on, playback owns the "speaking" status
  local rem = plainForTts(s.raw:sub(s.sent + 1))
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

-- The panel sends esper.pick_voice_file = true; we spawn the same portal
-- FileChooser picker as the panel's paperclip (the shared script in
-- defs.luau next to PICKER_TIMEOUT_MS), in single mode because the clone
-- flow takes one sample. The impl-interface trick that keeps the dialog
-- alive lives with the script in defs.luau; the explicit
-- defs.PICKER_TIMEOUT_MS runAsync clamp is what makes a callback safe for
-- a minutes-long browse (the old detach+poll design predates knowing that
-- clamp is explicit), so the picked path goes straight to the
-- clone_voice state watch instead of a polled file.
local function pickVoiceFile()
  if not noctalia.commandExists("gdbus") or not noctalia.commandExists("python3") then
    noctalia.notifyError("Esper", "Voice clone: no file-chooser portal available (install a FileChooser backend, e.g. Luciole).")
    return
  end
  -- second positional arg is the gdbus --timeout, derived from the kill-switch
  -- below so gdbus always gives up just before runAsync kills it (clean
  -- nonzero exit for the callback, not a timeout kill); the last arg selects
  -- single-select for the one voice sample
  noctalia.runAsync({ "python3", "-c", defs.PICKER_SCRIPT, "--", "Esper: pick a voice sample", tostring(math.floor(defs.PICKER_TIMEOUT_MS / 1000) - 5), "single" }, function(res)
    if res.exitCode == 3 then
      noctalia.notifyError("Esper", "Voice clone: no file-chooser portal available (install a FileChooser backend, e.g. Luciole).")
      return
    end
    -- other nonzero / timeout: a picker is dismissible by design, silent no-op
    if res.exitCode ~= 0 or res.timedOut then return end
    -- exit 0 with empty stdout = cancelled; single mode returns one path,
    -- but do not trust that: take only the first non-empty trimmed line
    local picked
    for line in tostring(res.stdout or ""):gmatch("[^\r\n]+") do
      picked = line:gsub("^%s+", ""):gsub("%s+$", "")
      break
    end
    if picked == nil or picked == "" then return end -- picker cancelled
    noctalia.log("esper: voice sample picked: " .. picked)
    noctalia.state.set(PREFIX .. "clone_voice", { path = picked })
  end, defs.PICKER_TIMEOUT_MS)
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
    noctalia.state.set(PREFIX .. "voice_list", list)
  end
  local function direct()
    noctalia.http({
      url = target,
      method = "GET",
      headers = apiHeaders(config),
    }, function(res)
      if type(res) ~= "table" or res.ok ~= true then return end
      applyList(res.body or "")
    end)
  end
  -- relay first: the daemon injects the host bearer from keys.json, so a voice
  -- listing never creates a voice-hdr file when the sidecar is live
  if sidecarReady() then
    local url = defs.sidecarEgressUrl(M.sidecarPort, target, 0)
    if url ~= nil then
      local budget = 20
      local sent = voiceRelayCall("VOICE RELAY", url, nil, budget, function(res)
        if type(res) ~= "table" or res.status < 200 or res.status >= 300 then
          if DEBUG_DIRECT_TRANSPORT then direct() return end
          noctalia.log("esper: VOICE RELAY failed (status " .. tostring(res and res.status or 0) .. ") - keeping the current list (load-bearing)")
          return
        end
        applyList(res.body)
      end, "GET")
      if sent then return end
    end
  end
  if not DEBUG_DIRECT_TRANSPORT then
    noctalia.log("esper: VOICE list gated: sidecar not live (load-bearing)")
    return
  end
  direct()
end

-- after a successful clone, delete stale customs that share the new voice's
-- name (older re-clones), so the workspace and dropdown don't accumulate dupes.
-- The DELETEs run in one spawned sh that removes the key header file at the end.
local function cleanupCloneDuplicates(keepId, name)
  local config = cfg()
  if config.apiKey == "" then return end
  local dir = noctalia.pluginDataDir()
  if type(dir) ~= "string" or dir == "" then return end
  local hdrPath = dir .. "/voice-hdr-cleanup.txt"
  noctalia.http({
    url = config.endpoint .. "/audio/voices?limit=100",
    method = "GET",
    headers = apiHeaders(config),
  }, function(res)
    if type(res) ~= "table" or res.ok ~= true then return end
    local data = noctalia.json.decode(res.body or "")
    local items = type(data) == "table" and data.items or nil
    if type(items) ~= "table" then return end
    local lname = name:lower()
    local cmds = {}
    for _, v in ipairs(items) do
      if v.type == "custom" and type(v.id) == "string" and v.id ~= keepId
        and type(v.name) == "string" and v.name:lower() == lname then
        noctalia.log("esper: deleting stale clone " .. v.id .. " (" .. name .. ")")
        table.insert(cmds, "curl --silent --show-error --connect-timeout 5 --max-time 20 --proto =https"
          .. " -X DELETE -H '@" .. hdrPath .. "' '" .. config.endpoint .. "/audio/voices/" .. v.id .. "'")
      end
    end
    if #cmds == 0 then return end
    -- key in a header file, never on the command line; the file is deleted by
    -- the same spawned shell once every DELETE has run
    noctalia.writeFile(hdrPath, "Authorization: Bearer " .. config.apiKey .. "\n")
    table.insert(cmds, "rm -f '" .. hdrPath .. "'")
    noctalia.runAsync({ "sh", "-c", table.concat(cmds, "; ") }, nil)
  end)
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
  local function direct()
    -- key in a header file, never on the command line; deleted as soon as the
    -- DELETE completes (same pattern as cloneVoice)
    noctalia.writeFile(hdrPath, "Authorization: Bearer " .. config.apiKey .. "\n")
    noctalia.runAsync({
      "curl", "--silent", "--show-error", "--connect-timeout", "5", "--max-time", "30", "--proto", "=https",
      "-X", "DELETE", "-H", "@" .. hdrPath, "-o", respPath, "-w", "%{http_code}",
      config.endpoint .. "/audio/voices/" .. safeId,
    }, function(res)
      noctalia.runAsync("rm -f '" .. hdrPath .. "'", nil)
      if res.timedOut or res.exitCode ~= 0 then
        noctalia.notifyError("Esper", "Voice delete failed (" .. tostring(res.stderr or res.exitCode):gsub("%s+", " "):sub(1, 140) .. ")")
        return
      end
      local code = tonumber(res.stdout or "") or 0
      if code < 200 or code >= 300 then
        -- error bodies are small, but read them via a spawned head anyway
        noctalia.runAsync({ "head", "-c", "400", respPath }, function(h)
          local rawErr = type(h) == "table" and h.stdout or ""
          noctalia.notifyError("Esper", "Voice delete failed: HTTP " .. code .. " " .. tostring(rawErr):gsub("%s+", " "):sub(1, 160))
        end, 5000)
        return
      end
      deleted()
    end, 35000)
  end
  -- relay first: /egress gained DELETE for exactly this call, and the daemon
  -- injects the host bearer from keys.json - so no voice-hdr file is written
  -- while the sidecar is live
  if sidecarReady() then
    local url = defs.sidecarEgressUrl(M.sidecarPort, config.endpoint .. "/audio/voices/" .. safeId, 0)
    if url ~= nil then
      local budget = 20
      local sent = voiceRelayCall("VOICE DEL", url, nil, budget, function(res)
        if type(res) ~= "table" or res.status < 200 or res.status >= 300 then
          if DEBUG_DIRECT_TRANSPORT then direct() return end
          noctalia.log("esper: VOICE DEL failed (status " .. tostring(res and res.status or 0) .. ") - not retrying direct (load-bearing)")
          return
        end
        deleted()
      end, "DELETE")
      if sent then return end
    end
  end
  if not DEBUG_DIRECT_TRANSPORT then
    noctalia.log("esper: VOICE del gated: sidecar not live (load-bearing)")
    return
  end
  direct()
end

-- resolve a sample path or folder to "size<TAB>filepath": if the path is a
-- directory, take the first audio file in it (default voice folder is
-- ~/.esper/voices/)
local CLONE_RESOLVE_SCRIPT = [[
p="$1"
if [ -d "$p" ]; then
  p=$(find "$p" -maxdepth 1 -type f \( -iname '*.wav' -o -iname '*.mp3' -o -iname '*.ogg' -o -iname '*.m4a' -o -iname '*.flac' \) | sort | head -n 1)
fi
if [ -n "$p" ] && [ -f "$p" ]; then
  s=$(stat -c '%s' "$p"); printf '%s\t%s\n' "$s" "$p"
else
  exit 1
fi
]]

-- The clone request body file name: the daemon reads exactly <data dir>/<name>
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
  -- resolve + stat the sample in a spawned process: readFile of a multi-MB wav
  -- inside the watch callback can blow its CPU budget and kill the callback
  noctalia.runAsync({ "sh", "-c", CLONE_RESOLVE_SCRIPT, "sh", path }, function(st)
    if st.timedOut or st.exitCode ~= 0 then
      noctalia.notifyError("Esper", "Voice clone: cannot read " .. path .. " (no audio file found)")
      return
    end
    local sizeStr, resolved = (st.stdout or ""):match("^(%d+)\t([^\n]+)")
    local size = tonumber(sizeStr) or 0
    if resolved == nil or resolved == "" then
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
    local hdrPath = dir .. "/voice-hdr.txt"
    local bodyPath = dir .. "/" .. VOICE_CLONE_BODY_FILE
    local respPath = dir .. "/voice-resp.json"
    -- base64 + JSON build in spawned python3 so callbacks stay inside the CPU budget
    noctalia.runAsync({
      "python3", "-c",
      "import base64,json,sys; d=open(sys.argv[1],'rb').read(); json.dump({'name':sys.argv[2],'sample_audio':base64.b64encode(d).decode(),'sample_filename':sys.argv[3],'languages':['en']}, open(sys.argv[4],'w'))",
      path, pname, fname, bodyPath,
    }, function(prep)
      if prep.timedOut or prep.exitCode ~= 0 then
        noctalia.notifyError("Esper", "Voice clone: could not prepare request (" .. tostring(prep.stderr or prep.exitCode):gsub("%s+", " "):sub(1, 120) .. ")")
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
      local function direct()
        -- key goes in a header file, never on the command line; the file is
        -- deleted as soon as the POST completes (written here, not earlier, so a
        -- failed prep never leaves it on disk)
        noctalia.writeFile(hdrPath, "Authorization: Bearer " .. config.apiKey .. "\nContent-Type: application/json\n")
        noctalia.runAsync({
          "curl", "--silent", "--show-error", "--connect-timeout", "5", "--max-time", "120", "--proto", "=https",
          "-X", "POST", "-H", "@" .. hdrPath, "--data", "@" .. bodyPath,
          "-o", respPath, "-w", "%{http_code}", config.endpoint .. "/audio/voices",
        }, function(res)
          -- the key file must not outlive this request, whatever the outcome
          noctalia.runAsync("rm -f '" .. hdrPath .. "'", nil)
          if res.timedOut or res.exitCode ~= 0 then
            noctalia.notifyError("Esper", "Voice clone request failed (" .. tostring(res.stderr or res.exitCode):gsub("%s+", " "):sub(1, 140) .. ")")
            return
          end
          local code = tonumber(res.stdout or "") or 0
          if code < 200 or code >= 300 then
            -- error bodies are small, but read them via a spawned head anyway
            noctalia.runAsync({ "head", "-c", "400", respPath }, function(h)
              local rawErr = type(h) == "table" and h.stdout or ""
              noctalia.notifyError("Esper", "Voice clone failed: HTTP " .. code .. " " .. tostring(rawErr):gsub("%s+", " "):sub(1, 160))
            end, 5000)
            return
          end
          -- the success response echoes the whole sample back (~15 MB), so never
          -- readFile it in Lua (blows the callback CPU budget); grep the id out
          -- in a spawned process instead
          noctalia.runAsync({ "sh", "-c", "grep -o '\"id\":\"[^\"]*\"' \"$1\" | head -n 1", "sh", respPath }, function(g)
            cloned(tostring(type(g) == "table" and g.stdout or ""):match('"id":"([^"]+)"'))
          end, 10000)
        end, 130000)
      end
      -- Relay first: the daemon streams the prepared body FILE (a multi-MB base64
      -- sample must never become a Luau string) and injects the host bearer from
      -- keys.json, so this path writes no voice-hdr file at all. bodyfile is a
      -- param of the LOOPBACK url, not of the target url.
      if sidecarReady() then
        local base = defs.sidecarEgressUrl(M.sidecarPort, config.endpoint .. "/audio/voices", 0)
        if base ~= nil then
          local url = base .. "&bodyfile=" .. VOICE_CLONE_BODY_FILE
          local budget = 120
          local sent = voiceRelayCall("VOICE CLONE", url, nil, budget, function(res)
            if type(res) ~= "table" or res.status < 200 or res.status >= 300 then
              if DEBUG_DIRECT_TRANSPORT then direct() return end
              noctalia.log("esper: VOICE CLONE failed (status " .. tostring(res and res.status or 0) .. ") - not retrying direct (load-bearing)")
              return
            end
            -- the id sits at the front of the JSON: take it from a bounded slice
            -- so an echoed multi-MB sample is never pattern-scanned
            cloned(res.body:sub(1, 8192):match('"id":"([^"]+)"'))
          end)
          if sent then return end
        end
      end
      if not DEBUG_DIRECT_TRANSPORT then
        noctalia.log("esper: VOICE clone gated: sidecar not live (load-bearing)")
        return
      end
      direct()
    end, 30000)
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
  if type(mem) ~= "table" or #mem == 0 then return entries end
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
  local cmd
  if noctalia.commandExists("pw-record") then
    local target = src ~= "" and (" --target '" .. src .. "'") or ' --target "$(pactl get-default-source 2>/dev/null)"'
    -- the rm and the spawn share ONE shell: a separate rm -f runAsync can be
    -- scheduled after the spawn's `echo $! > pid`, deleting the pid file and
    -- orphaning the recorder (observed 2026-12-03 23:00: pw-record alive, no
    -- voice.pid, wav growing forever)
    cmd = "rm -f '" .. p.wav .. "' '" .. p.pid .. "'; pw-record --rate 16000 --channels 1" .. target .. " '" .. p.wav .. "' & echo $! > '" .. p.pid .. "'"
  elseif noctalia.commandExists("arecord") then
    local dev = src ~= "" and src or "default"
    cmd = "rm -f '" .. p.wav .. "' '" .. p.pid .. "'; arecord -D '" .. dev .. "' -f S16_LE -r 16000 -c 1 -t wav '" .. p.wav .. "' & echo $! > '" .. p.pid .. "'"
  else
    noctalia.notifyError("Esper", "Voice input needs pw-record or arecord.")
    return
  end
  local rec = trackCall("record", function()
    noctalia.log("esper: recording watchdog, stopping")
    stopRecording()
  end)
  M.recordRec = rec
  -- explicit sh -c: a bare string's shell is not guaranteed POSIX, and `echo $!`
  -- is exactly what must not silently fail (fish: "$! is not a valid variable")
  noctalia.runAsync({ "sh", "-c", cmd }, nil)
  setStatus("recording")
  noctalia.state.set(PREFIX .. "recording", true)
end

local function killRecorder()
  local p = voicePaths()
  if not p then return end
  -- the pid file is the primary kill; pkill -f on the unique wav path is the
  -- backstop for a lost/raced pid file (an orphaned recorder keeps the source
  -- open and keeps growing the wav, which is what broke push-to-talk on
  -- 2026-12-03). The path is regex-escaped; only this plugin records into it.
  local pat = "pw-record.*" .. p.wav:gsub("%.", "%%.")
  noctalia.runAsync({ "sh", "-c", "if [ -f '" .. p.pid .. "' ]; then kill $(cat '" .. p.pid .. "') 2>/dev/null; rm -f '" .. p.pid .. "'; fi; pkill -f '" .. pat .. "' 2>/dev/null; sleep 0.6" }, nil)
end

stopRecording = function()
  -- no-op when nothing is recording (guards against duplicate stop events)
  if M.recordRec == nil and noctalia.state.get(PREFIX .. "recording") ~= true then return end
  local p = voicePaths()
  if not p then return end
  if M.recordRec then M.recordRec.resolved = true M.recordRec = nil end
  noctalia.state.set(PREFIX .. "recording", false)
  local config = cfg()
  setStatus("transcribing")
  noctalia.log("esper: STT transcribe start model=" .. tostring(config.sttModel))

  -- One reply handler for both tiers: the provider status and body decide the
  -- whole outcome (422 retry, empty transcript, submit), so the relay tier and
  -- the frozen curl tier converge here instead of drifting apart.
  local handleReply, sendWavCurl, sendWav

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
    -- always log the source levels so mic gain can be tuned
    noctalia.runAsync(
      "ffmpeg -i '" .. p.wav .. "' -af volumedetect -f null - 2>&1 | grep -E 'mean_volume|max_volume' || true",
      function(r)
        noctalia.log("esper: STT recording levels: " .. tostring(r.stdout or ""):gsub("%s+", " "))
      end, 10000)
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
    if text ~= "" then submit(text) end
  end

  -- frozen curl tier, DEBUG DIRECT ONLY (load-bearing policy amended 2026-12-03;
  -- kept byte-identical as the test oracle): the key
  -- goes in a header file that is deleted the moment the request settles
  sendWavCurl = function(wavPath, retried)
    noctalia.writeFile(p.hdr, "Authorization: Bearer " .. config.apiKey .. "\n")
    -- scalar fields go BEFORE the file part, matching Mistral's documented curl
    -- shape (-F model=... -F file=@...): gateway backends have been observed to
    -- drop fields that follow a binary part
    local argv = {
      "curl", "--silent", "--show-error", "--connect-timeout", "5", "--max-time", "60", "--proto", "=https",
      "-H", "@" .. p.hdr,
      "-F", "model=" .. config.sttModel,
    }
    if config.sttLanguage ~= "" then
      table.insert(argv, "-F")
      table.insert(argv, "language=" .. config.sttLanguage)
    end
    -- repeated context_bias fields (keyphrases from memory) so remembered terms
    -- transcribe correctly; still before the file part (see note above), and
    -- kept in argv form - never interpolated into a shell string
    for _, entry in ipairs(sttBiasEntries()) do
      table.insert(argv, "-F")
      table.insert(argv, "context_bias=" .. entry)
    end
    table.insert(argv, "-F")
    table.insert(argv, "file=@" .. wavPath)
    table.insert(argv, "-o")
    table.insert(argv, p.dir .. "/stt-resp.json")
    table.insert(argv, "-w")
    table.insert(argv, "%{http_code}")
    table.insert(argv, config.endpoint .. "/audio/transcriptions")
    noctalia.runAsync(argv, function(res)
      -- the API key header file must not persist after the request
      noctalia.runAsync("rm -f '" .. p.hdr .. "'", nil)
      if res.timedOut or res.exitCode ~= 0 then
        setStatus("error")
        noctalia.notifyError("Esper", "Transcription request failed.")
        return
      end
      local code = tonumber(res.stdout or "") or 0
      handleReply(code, noctalia.readFile(p.dir .. "/stt-resp.json"), retried, wavPath)
    end, 65000)
  end

  -- relay tier (stage 4b-1): the daemon builds the multipart body from the wav on
  -- disk and injects the key from keys.json, so this path writes no key file and
  -- no multi-MB string ever reaches a plugin callback. LOAD-BEARING (amended
  -- 2026-12-03): a dead/refused relay fails the transcription honestly; the
  -- frozen curl tier answers only under DEBUG_DIRECT_TRANSPORT.
  sendWav = function(wavPath, retried)
    if sidecarReady() then
      local url = defs.sidecarSttUrl(M.sidecarPort)
      local payload = noctalia.json.encode({
        url = config.endpoint .. "/audio/transcriptions",
        model = config.sttModel,
        language = config.sttLanguage,
        bias = sttBiasEntries(),
        wav = wavPath,
      })
      if url ~= nil and type(payload) == "string" then
        local sent = voiceRelayCall("STT RELAY", url, payload, defs.SIDECAR_STT_BUDGET_SECONDS, function(res)
          -- nil = unreachable or watchdogged; 5xx = the daemon could not deliver
          -- (transport arm). Load-bearing: fail, never downgrade.
          if res == nil or res.status == 0 or res.status >= 500 then
            if DEBUG_DIRECT_TRANSPORT then
              noctalia.log("esper: STT RELAY relay failed (status " .. tostring(res and res.status or 0) .. ") - direct retry (debug)")
              sendWavCurl(wavPath, retried)
            else
              noctalia.log("esper: STT RELAY relay failed (status " .. tostring(res and res.status or 0) .. ") - failing (load-bearing)")
              setStatus("error")
              noctalia.notifyError("Esper", "Transcription failed: sidecar relay unreachable - STT requires the daemon.")
            end
            return
          end
          handleReply(res.status, res.body, retried, wavPath)
        end)
        if sent then return end
      end
    end
    if not DEBUG_DIRECT_TRANSPORT then
      noctalia.log("esper: STT gated: sidecar not live (load-bearing)")
      setStatus("error")
      noctalia.notifyError("Esper", "Transcription needs the sidecar daemon (loopback relay) - it is auto-installed/restarted at boot.")
      return
    end
    sendWavCurl(wavPath, retried)
  end
  -- one shell for kill + wav-finalize sleep (+ optional gain ffmpeg): the
  -- upload must never race the recorder's flush, so the sleep 0.6 and the
  -- curl upload happen in the same shell sequence, not in two spawned
  -- processes where the second can start before the first finishes
  local gainDb = config.sttGainDb
  local gainPath = p.dir .. "/voice-in-gain.wav"
  local useGain = gainDb ~= 0 and noctalia.commandExists("ffmpeg")
  -- pid-file kill plus the pkill backstop on the unique wav path (see
  -- killRecorder): a lost pid file must never orphan the recorder
  local pat = "pw-record.*" .. p.wav:gsub("%.", "%%.")
  local shell = "if [ -f '" .. p.pid .. "' ]; then kill $(cat '" .. p.pid .. "') 2>/dev/null; rm -f '" .. p.pid .. "'; fi; pkill -f '" .. pat .. "' 2>/dev/null; sleep 0.6"
  if useGain then
    shell = shell .. "; ffmpeg -y -loglevel error -i '" .. p.wav .. "' -af volume=" .. gainDb .. "dB '" .. gainPath .. "'"
  end
  noctalia.runAsync({ "sh", "-c", shell }, function(r)
    if useGain and r.exitCode == 0 and not r.timedOut then sendWav(gainPath) else sendWav(p.wav) end
  end, 20000)
end

-- ===== Live mic: realtime STT via the stt_realtime.py bridge =====
-- The bridge streams mic audio to the realtime transcription websocket and
-- prints one JSON event per stdout line (ready / delta / turn / done / error);
-- the streaming process API feeds those lines to the onLine callback below. The
-- server's turn detection ends the utterance and the final transcript is
-- delivered like a push-to-talk result. Push-to-talk stays the default - the
-- panel's Voice section toggles this mode (tts.json liveMic).
local STT_LIVE_NO_EVENT_SECONDS = 15 -- dead-bridge budget; the bridge finalizes within ~6s of silence and errors or finishes within its 8s done-timeout
local STT_LIVE_MAX_SECONDS = 180 -- hard cap, belt under the bridge's 180s session watchdog
local STT_LIVE_PUBLISH_INTERVAL_MS = 100 -- live-caption publish throttle (publishStreamThrottled idea)

M.sttGen = M.sttGen or 0 -- live-session generation counter (staleness guard, the ttsGen pattern)

local function liveSttPaths()
  local dir = noctalia.pluginDataDir()
  if type(dir) ~= "string" or dir == "" then return nil end
  return {
    dir = dir,
    hdr = dir .. "/stt-rt-hdr.txt", -- raw API key, read once by the bridge at startup
    bias = dir .. "/stt-rt-bias.json", -- context_bias entries built from memory
    pid = dir .. "/stt-rt.pid",
  }
end

-- the stream runner takes a shell command string (not an argv table), so quote each arg
local function shQuote(s)
  return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

-- the bridge ships next to this file in the plugin source dir
local function liveSttScriptPath()
  if type(noctalia.pluginDir) ~= "function" then return nil end
  local d = noctalia.pluginDir()
  if type(d) ~= "string" or d == "" then return nil end
  return d .. "/stt_realtime.py"
end

-- hand the final transcript to the panel: when liveAutoSend is on, straight
-- to the chat through the "send" state key (the exact path the panel input
-- row's onSubmit uses, service.luau watch -> submit()); otherwise into the
-- input box via stt_input for editing before sending
local function deliverLiveTranscript(text)
  if type(text) ~= "string" or text == "" then return end
  -- auto-send: straight to the chat; the sent message already shows the
  -- text, so a copy in the input box would be redundant
  if type(M.ttsPrefs) == "table" and M.ttsPrefs.liveAutoSend == true then
    noctalia.state.set(PREFIX .. "send", { text = text })
  else
    -- manual mode: the input box is the edit-then-send path
    noctalia.state.set(PREFIX .. "stt_input", text)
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
    -- transcript (it delivers the streamed partial, exactly like the bridge tier)
    M.sttLiveRelay = false
    local url = defs.sidecarSttLiveUrl(M.sidecarPort, "abort")
    if url ~= nil then
      voiceRelayCall("STT LIVE", url, "{}", defs.SIDECAR_STT_LIVE_ACK_BUDGET_SECONDS, function() end)
    end
  else
    local p = liveSttPaths()
    if p then
      -- SIGTERM (not KILL) so the bridge stops the mic promptly and wraps up
      noctalia.runAsync(
        { "sh", "-c", "if [ -f '" .. p.pid .. "' ]; then kill $(cat '" .. p.pid .. "') 2>/dev/null; fi; rm -f '" .. p.pid .. "'; pkill -f 'stt_realtime.py' 2>/dev/null" },
        nil
      )
    end
  end
  if M.sttLiveRec then M.sttLiveRec.resolved = true M.sttLiveRec = nil end
  M.sttGen = (M.sttGen or 0) + 1 -- in-flight onLine callbacks go stale
  M.liveText = ""
  M.sttLiveLastPublishMs = 0
  noctalia.state.set(PREFIX .. "stt_live", "")
  noctalia.state.set(PREFIX .. "stt_live_session", false)
  noctalia.state.set(PREFIX .. "stt_live_phase", "")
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
  local sessActive = noctalia.state.get(PREFIX .. "stt_live_session") == true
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
          noctalia.state.set(PREFIX .. "stt_live", M.liveText)
        end
      end
    end
  elseif ev.type == "turn" then
    -- every turn event publishes a phase key so the panel re-renders while the
    -- session is active; a turn is open: keep the status at "listening"
    if sessActive then
      noctalia.state.set(PREFIX .. "stt_live_phase", tostring(ev.event or ""))
    end
    if ev.event == "start" and sessActive then setStatus("listening") end
    -- turn ended: the transcript may still grow from trailing deltas while the
    -- tier wraps up (they keep appending); only the status changes
    if ev.event == "end" and sessActive then setStatus("transcribing") end
  elseif ev.type == "done" then
    local text = type(ev.text) == "string" and ev.text or ""
    text = text:gsub("^%s+", ""):gsub("%s+$", "")
    noctalia.log("esper: live STT done chars=" .. #text .. (ev.partial == true and " (partial)" or ""))
    stopLiveSTT()
    deliverLiveTranscript(text)
  elseif ev.type == "warn" then
    -- additive tier event (e.g. mic rate differs from the requested one)
    noctalia.log("esper: live STT: " .. truncUtf8(tostring(ev.message or ""), 200))
  elseif ev.type == "error" then
    -- after a user stop the gen guard already discarded this line; a live
    -- session's error is a real failure and stops the session
    if noctalia.state.get(PREFIX .. "stt_live_session") == true then
      noctalia.notifyError("Esper", "Live mic: " .. truncUtf8(tostring(ev.message or "unknown error"), 160))
      stopLiveSTT()
    else
      noctalia.log("esper: live STT error after stop: " .. truncUtf8(tostring(ev.message or ""), 160))
    end
  end
end

-- FROZEN bridge tier, DEBUG DIRECT ONLY (load-bearing policy amended
-- 2026-12-03; kept byte-identical as the test oracle): python3
-- spawns pw-record and speaks the websocket itself, printing one JSON event per
-- stdout line.
local function startLiveSTTBridge(gen)
  local p = liveSttPaths()
  local script = liveSttScriptPath()
  if not p or not script or not noctalia.fileExists(script) then
    noctalia.notifyError("Esper", "Live mic needs stt_realtime.py in the plugin dir.")
    stopLiveSTT()
    return
  end
  local config = cfg()
  -- the bridge reads the key file and the bias file once at startup; both are
  -- deleted on the first stdout line (onLine below), so neither persists
  noctalia.writeFile(p.hdr, config.apiKey .. "\n")
  noctalia.writeFile(p.bias, noctalia.json.encode(sttBiasEntries()) or "[]")
  local cmd = "python3 " .. shQuote(script)
    .. " --key-file " .. shQuote(p.hdr)
    .. " --model " .. shQuote(defs.PROVIDER.sttRealtimeModel)
    .. " --sample-rate 16000"
    .. " --pid-file " .. shQuote(p.pid)
    .. " --bias-json " .. shQuote(p.bias)
  if config.sttLanguage ~= "" then
    cmd = cmd .. " --language " .. shQuote(config.sttLanguage)
  end
  -- honor the mic-source setting by overriding the bridge's capture command
  if config.sttSource ~= "" then
    local micCmd
    if noctalia.commandExists("pw-record") then
      micCmd = "pw-record --rate 16000 --channels 1 --target " .. shQuote(config.sttSource) .. " -"
    elseif noctalia.commandExists("arecord") then
      micCmd = "arecord -D " .. shQuote(config.sttSource) .. " -f S16_LE -r 16000 -c 1"
    end
    if micCmd then cmd = cmd .. " --mic-cmd " .. shQuote(micCmd) end
  end
  noctalia.log("esper: live STT start model=" .. tostring(defs.PROVIDER.sttRealtimeModel) .. " (bridge)")
  noctalia.runStream(cmd, function(line)
    if M.sttGen ~= gen then return end -- superseded session
    -- first line from the bridge: it has read the key/bias files by now, so the
    -- secret-bearing key file must not survive the session start
    pcall(noctalia.removeFile, p.hdr)
    pcall(noctalia.removeFile, p.bias)
    handleLiveEvent(noctalia.json.decode(line), gen) -- one small JSON object per line
  end)
  setStatus("listening")
  noctalia.state.set(PREFIX .. "stt_live", "")
  noctalia.state.set(PREFIX .. "stt_live_session", true)
end

-- Relay tier (stage 4b-2): the daemon owns pw-record AND the websocket, so this
-- only starts the session and subscribes to the loopback event feed. Returns true
-- when the relay took the session (a failure answers false so the caller falls
-- back to the frozen bridge).
local liveRelayStart
liveRelayStart = function(config, gen)
  if not sidecarReady() then return false end
  local startUrl = defs.sidecarSttLiveUrl(M.sidecarPort, "start")
  local eventsUrl = defs.sidecarSttLiveUrl(M.sidecarPort, "events")
  if startUrl == nil or eventsUrl == nil then return false end
  local model = defs.PROVIDER.sttRealtimeModel
  local payload = noctalia.json.encode({
    url = defs.sttRealtimeUrl(model),
    model = model,
    language = config.sttLanguage,
    bias = sttBiasEntries(),
    sample_rate = 16000,
    mic_target = config.sttSource,
  })
  if type(payload) ~= "string" then return false end
  local function abortRelay()
    local url = defs.sidecarSttLiveUrl(M.sidecarPort, "abort")
    if url == nil then return end
    voiceRelayCall("STT LIVE", url, "{}", defs.SIDECAR_STT_LIVE_ACK_BUDGET_SECONDS, function() end)
  end
  local attempted = voiceRelayCall("STT LIVE", startUrl, payload, defs.SIDECAR_STT_LIVE_ACK_BUDGET_SECONDS, function(res)
    if M.sttGen ~= gen then return end
    if res == nil or res.status < 200 or res.status >= 300 then
      if DEBUG_DIRECT_TRANSPORT then
        noctalia.log("esper: live STT relay start failed (status " .. tostring(res and res.status or 0) .. ") - bridge retry (debug)")
        startLiveSTTBridge(gen)
      else
        noctalia.log("esper: live STT relay start failed (status " .. tostring(res and res.status or 0) .. ") - failing (load-bearing)")
        noctalia.notifyError("Esper", "Live mic failed: sidecar relay unreachable - live mic requires the daemon.")
        stopLiveSTT()
      end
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
      headers = { "Authorization: Bearer " .. tostring(M.sidecarToken or "") },
    }
    local handle = noctalia.httpStream(req, function(line)
      if M.sttGen ~= gen then return end
      local body = line:match("^data:%s*(.*)$")
      if body == nil or body == "" then return end
      handleLiveEvent(noctalia.json.decode(body), gen)
    end, function(result)
      if M.sttGen ~= gen then return end
      if noctalia.state.get(PREFIX .. "stt_live_session") ~= true then return end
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
    noctalia.state.set(PREFIX .. "stt_live", "")
    noctalia.state.set(PREFIX .. "stt_live_session", true)
  end)
  return attempted == true
end

startLiveSTT = function()
  if noctalia.state.get(PREFIX .. "stt_live_session") == true then return end -- already running
  if not liveSttPaths() then return end
  local config = cfg()
  if config.apiKey == "" then
    noctalia.notifyError("Esper", "Live mic needs an API key.")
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
  -- liveSttWatchdog (called from the service's update())
  M.sttLiveRec = trackCall("stt-live", function()
    noctalia.log("esper: live STT hard cap fired, stopping")
    stopLiveSTT(true)
  end, STT_LIVE_MAX_SECONDS)
  -- the relay decides once at session start (the TTS relay pattern): a dead or
  -- older daemon leaves the session to the frozen bridge, never to nothing
  if liveRelayStart(config, gen) then return end
  if DEBUG_DIRECT_TRANSPORT then
    startLiveSTTBridge(gen)
    return
  end
  noctalia.log("esper: live mic gated: sidecar not live (load-bearing)")
  noctalia.notifyError("Esper", "Live mic needs the sidecar daemon (loopback relay) - it is auto-installed/restarted at boot.")
end

-- called from the service's update(): a live session that has produced no
-- bridge line for STT_LIVE_NO_EVENT_SECONDS is a dead bridge (a crash or
-- SIGKILL leaves no line), not a silent speaker - the bridge now finalizes
-- within ~6s of silence and errors or finishes within its 8s done-timeout
local function liveSttWatchdog(now)
  if noctalia.state.get(PREFIX .. "stt_live_session") ~= true then return end
  local last = M.sttLiveLastEventAt
  if type(last) == "number" and type(now) == "number" and now - last > STT_LIVE_NO_EVENT_SECONDS then
    noctalia.log("esper: live STT stalled (" .. (now - last) .. "s without an event), stopping")
    noctalia.notifyError("Esper", "Live mic stopped - no response from the transcription bridge.")
    stopLiveSTT()
  end
end

return {
  clampVolumeDb = clampVolumeDb,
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
