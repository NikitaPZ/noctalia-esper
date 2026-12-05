-- memory.luau — module for the esper service entry. Factory: receives the
-- noctalia API and the shared D table (D.M/D.PREFIX/D.defs are set before
-- require; D.<fn> forwarders resolve at call time). Returns one table.
return function(noctalia, D)
local M = D.M
local SK = D.SK -- the key registry, set by service.luau before the requires
local defs = D.defs
local tick = D.tick -- the update() task registry, set by service.luau before this require
local store = D.store
-- limits shared with the other modules live in defs.luau (single source of truth)
local CONV_MAX = defs.CONV_MAX
local CONV_TITLE_MAX = defs.CONV_TITLE_MAX
local MEMORY_CONTENT_MAX = defs.MEMORY_CONTENT_MAX
local MEMORY_KEY_MAX = defs.MEMORY_KEY_MAX
local MEMORY_MAX_ENTRIES = defs.MEMORY_MAX_ENTRIES
local MEMORY_BACKFILL_BATCH = defs.MEMORY_BACKFILL_BATCH
local MEMORY_TOPIC_MAX = defs.MEMORY_TOPIC_MAX
local MEMORY_TOPIC_OTHER = defs.MEMORY_TOPIC_OTHER
-- the same cap sanitizeForApi applies to everything but the newest tool result
local TOOL_HISTORY_MAX = defs.TOOL_HISTORY_MAX
local truncUtf8 = defs.truncUtf8
local function cfg(...) return D.cfg(...) end
local function publishMessages(...) return D.publishMessages(...) end
local function publishCtx() if D.publishCtx then D.publishCtx() end end
local function setStatus(...) return D.setStatus(...) end
local function cancel(...) return D.cancel(...) end
local function generateTitle(...) return D.generateTitle(...) end
local function classifyMemoryTopics(...) return D.classifyMemoryTopics(...) end
-- addMessage/addNotice are defined in this module below (the forwarders for
-- them would be shadowed), so no D. forwarders needed here
local function embedTexts(...) return D.embedTexts(...) end
-- embeddings ride the daemon relay (/embed/batch), so the gate is daemon
-- liveness, not the presence of a curl binary (PROTOCOL 14 removed it)
local function daemonRelayReady(...) return D.daemonRelayReady(...) end
local function cosine(...) return D.cosine(...) end
local function looksLikeSecret(...) return D.looksLikeSecret(...) end
-- the chat-bubble text of a user message (pure.userDisplayOf, set by service
-- before any loader runs): display field wins, legacy attachment blocks are
-- stripped from content
local function userDisplayOf(...) return D.pure.userDisplayOf(...) end
local function scrubAtRest(...) return D.scrubAtRest(...) end
local function markScrubbed(...) return D.markScrubbed(...) end
local function notifyUser(...) return D.notifyUser(...) end

-- in-memory mirror of the reminders table (loaded once, kept in sync per
-- change); the db stays the source of truth across restarts
M.reminders = {}

-- forward declarations: defined in the attachments section below, but
-- clearLiveChat/archiveCurrent (above) already call them
local sweepAttachments
local moveAttachments

local function historyPath()
  local dir = noctalia.pluginDataDir()
  if type(dir) ~= "string" or dir == "" then return nil end
  return dir .. "/history.json"
end

-- at-rest scrub for the history/conversation FILES: copy each message and run
-- the scrubber over its string fields, so a secret pasted into chat never lands
-- in history.json / conversations/<id>.json. The live in-memory conversation
-- (and with it the API view) keeps the original text - scrubbing happens at the
-- disk boundary only. scrubAtRest is the memoized scrubSecrets: the per-tick
-- saveHistory must not re-scan a whole history (measured ~30ms for a 40x12KB
-- history, over the ~25ms callback budget), and the weak-key memo turns a
-- repeat save into a lookup per string.
local function scrubMessagesForDisk(msgs)
  if type(msgs) ~= "table" then return msgs end
  local out = {}
  for _, m in ipairs(msgs) do
    if type(m) == "table" then
      local copy = {}
      for k, v in pairs(m) do copy[k] = v end
      if type(copy.content) == "string" then copy.content = scrubAtRest(copy.content) end
      if type(copy.reasoning) == "string" then copy.reasoning = scrubAtRest(copy.reasoning) end
      table.insert(out, copy)
    else
      table.insert(out, m)
    end
  end
  return out
end

-- same for the memory.db rows: key/content/topic go through the scrubber before
-- the sync/import payload is written (memorySave already REFUSES secret-shaped
-- entries at entry; this is the at-rest defense for anything already stored)
local function scrubMemoryForDisk(entries)
  if type(entries) ~= "table" then return entries end
  local out = {}
  for _, e in ipairs(entries) do
    if type(e) == "table" then
      local copy = {}
      for k, v in pairs(e) do copy[k] = v end
      if type(copy.key) == "string" then copy.key = scrubAtRest(copy.key) end
      if type(copy.content) == "string" then copy.content = scrubAtRest(copy.content) end
      if type(copy.topic) == "string" then copy.topic = scrubAtRest(copy.topic) end
      table.insert(out, copy)
    else
      table.insert(out, e)
    end
  end
  return out
end

-- returns true only when history.json was actually written: flushHistory needs
-- to know whether the dirty flag may be cleared
local function saveHistory()
  local path = historyPath()
  if not path then return false end
  -- the full conversation is persisted: no front-trim (the max_history cap
  -- is gone), so loading an old conversation can scroll back to its first
  -- message
  local msgs = M.conversation
  -- notices are session-only: never persisted
  local persisted = {}
  for _, m in ipairs(msgs) do
    if m.notice ~= true then table.insert(persisted, m) end
  end
  msgs = persisted
  while #msgs > 0 and type(msgs[1]) == "table" and msgs[1].role == "tool" do
    table.remove(msgs, 1)
  end
  -- at-rest scrub: the scrubber runs over the history FILE write (copies above)
  msgs = scrubMessagesForDisk(msgs)
  local payload = {
    version = 1,
    model = noctalia.state.get(SK.model),
    messages = msgs,
  }
  -- written only when set, so the JSON never carries an explicit null
  if type(M.activeConvId) == "string" then payload.activeConvId = M.activeConvId end
  local encoded = noctalia.json.encode(payload)
  if type(encoded) ~= "string" then return false end
  local ok, werr = noctalia.writeFile(path, encoded)
  if not ok then
    noctalia.log("esper: could not save history: " .. tostring(werr))
    return false
  end
  return true
end

-- cap every tool message already in the conversation at TOOL_HISTORY_MAX. Only
-- called when a NEW tool result arrives: at that moment the stored tool
-- messages are exactly the ones sanitizeForApi truncates at compose time and
-- the incoming result is the one it exempts, so storage matches the API view
-- byte for byte - and history.json stays bounded (audit P2-5).
local function truncateOlderToolOutputs()
  for _, m in ipairs(M.conversation) do
    if type(m) == "table" and m.role == "tool" and type(m.content) == "string"
      and #m.content > TOOL_HISTORY_MAX then
      m.content = truncUtf8(m.content, TOOL_HISTORY_MAX) .. "\n[older tool output truncated]"
    end
  end
end

local function addMessage(role, content, extra)
  -- the incoming tool result becomes the new "last tool message" that
  -- sanitizeForApi keeps in full, so every previous tool message can be capped
  -- at storage now (audit P2-5)
  if role == "tool" then truncateOlderToolOutputs() end
  local msg = { role = role, content = content or "", at = os.time() }
  if extra then
    for k, v in pairs(extra) do msg[k] = v end
  end
  -- warm the at-rest memo NOW: one bounded (32KB head) scan per message,
  -- well inside this callback's ~25ms budget. Every later history/conversation
  -- write then hits the weak-key memo per string instead of re-scanning the
  -- whole conversation - the new_chat archive watch callback used to pay that
  -- re-scan (deepCopy minted fresh strings, memo always missed) and was
  -- budget-killed at scrub.luau:115 until the runtime auto-disabled.
  if type(msg.content) == "string" then scrubAtRest(msg.content) end
  if type(msg.reasoning) == "string" then scrubAtRest(msg.reasoning) end
  table.insert(M.conversation, msg)
  publishMessages()
  -- dirty-flag only: a tool round adds several messages and each one used to
  -- rewrite history.json; the service update() tick flushes via flushHistory()
  M.historyDirty = true
end

-- write history.json if addMessage marked it dirty since the last flush
local function flushHistory()
  if not M.historyDirty then return end
  -- a persistent write failure (full disk) must not re-encode the whole history
  -- on every 500ms tick, which is the budget class this flag was meant to fix;
  -- the backoff is short because such failures are usually transient
  local now = os.time()
  if now < (M.historyRetryAt or 0) then return end
  -- clear the flag only AFTER the write lands: a host kill mid-save would
  -- otherwise drop the in-flight write with no retry queued. The pcall matters
  -- as much: a CPU-budget kill inside saveHistory unwinds this whole function,
  -- and without the catch the retry stamp below is skipped - historyDirty
  -- stays set with no backoff and every 500ms tick re-encoded + re-scanned
  -- the whole history (constant CPU with the panel closed).
  local ok, wrote = pcall(saveHistory)
  if ok and wrote then
    M.historyDirty = false
    M.historyRetryAt = nil
  else
    M.historyRetryAt = now + 5
  end
end

-- display-only notice (errors, "please wait", missing key): shown in the panel
-- but never persisted to history.json and never sent back to the API
local function addNotice(content)
  local msg = { role = "assistant", content = content or "", at = os.time(), notice = true }
  table.insert(M.conversation, msg)
  publishMessages()
end

local function loadHistory()
  local path = historyPath()
  if not path then return end
  local raw = noctalia.readFile(path)
  if type(raw) ~= "string" or raw == "" then return end
  local ok, data = pcall(noctalia.json.decode, raw)
  if not ok or type(data) ~= "table" or type(data.messages) ~= "table" then return end
  local msgs = {}
  for _, m in ipairs(data.messages) do
    if type(m) == "table" and (m.role == "user" or m.role == "assistant" or m.role == "tool") then
      local clean = { role = m.role, content = type(m.content) == "string" and m.content or "" }
      -- keep the display metadata so reloaded chats still show reasoning,
      -- timestamps, think time and token usage
      if type(m.at) == "number" then clean.at = m.at end
      if type(m.thinkSecs) == "number" then clean.thinkSecs = m.thinkSecs end
      if type(m.reasoning) == "string" and m.reasoning ~= "" then clean.reasoning = m.reasoning end
      if type(m.usage) == "table" then clean.usage = m.usage end
      if m.role == "tool" and type(m.tool_call_id) == "string" then
        clean.tool_call_id = m.tool_call_id
        if type(m.name) == "string" then clean.name = m.name end
      end
      if m.role == "assistant" and type(m.tool_calls) == "table" then
        local tcs = {}
        for _, tc in ipairs(m.tool_calls) do
          if type(tc) == "table" and type(tc["function"]) == "table" and type(tc["function"].name) == "string" then
            table.insert(tcs, {
              id = tostring(tc.id or ""),
              type = "function",
              ["function"] = { name = tc["function"].name, arguments = tostring(tc["function"].arguments or "{}") },
            })
          end
        end
        if #tcs > 0 then clean.tool_calls = tcs end
      end
      -- persisted terminal API-error turns keep their error flag across reloads
      if m.error == true then clean.error = true end
      -- attachment file references (A1/A2): persisted as paths, never base64
      if type(m.attachments) == "table" then clean.attachments = m.attachments end
      -- display is the chat-bubble text (the API-only UNTRUSTED attachment
      -- blocks stay in content); persisted since 1.74.1 - kept here so a
      -- reload does not resurrect the blocks, backfilled for legacy entries
      -- that predate the field
      if type(m.display) == "string" then
        clean.display = m.display
      elseif clean.role == "user" and type(clean.attachments) == "table" then
        local d = userDisplayOf(clean)
        if d ~= clean.content then clean.display = d end
      end
      -- defense against malformed history written by older versions: an
      -- errored turn used to leave consecutive same-role messages (user,user)
      -- in history.json; drop the incoming duplicate so roles always alternate
      local prev = msgs[#msgs]
      if (m.role == "user" or m.role == "assistant") and prev ~= nil and prev.role == m.role then
        -- skip the duplicate
      else
        table.insert(msgs, clean)
      end
    end
  end
  while #msgs > 0 and msgs[1].role == "tool" do
    table.remove(msgs, 1)
  end
  M.conversation = msgs
  -- history.json was written through the at-rest scrub, so the decoded strings
  -- are trusted: mark them instead of rescanning (a whole-history scan is
  -- ~30ms and blew the update() tick budget right after boot)
  for _, m in ipairs(msgs) do
    if type(m) == "table" then
      if type(m.content) == "string" then markScrubbed(m.content) end
      if type(m.reasoning) == "string" then markScrubbed(m.reasoning) end
    end
  end
  -- additive field: old files simply lack it, older code ignores it
  M.activeConvId = type(data.activeConvId) == "string" and data.activeConvId or nil
  if type(data.model) == "string" and data.model ~= "" then
    noctalia.state.set(SK.model, data.model)
  end
end

-- ===== Memory (knowledge) =====

-- ===== storage: SQLite (memory.db) via the shared store.luau relay =====
-- The daemon owns the db file (PROTOCOL 12, /store/run). A legacy memory.json
-- is migrated into the db on first load; without a live relay we fall back to
-- plain memory.json read/write.
local MEM_DB = "memory.db"
local MEM_JSON = "memory.json"
local MEM_TABLE = "memories"
local MEM_COLS = { "key", "content", "updated_at", "emb", "topic" }

local function dataDir()
  return store.dataDir()
end

-- mode: "dump" (stdout = one JSON entry per line) | "sync" (replace all rows
-- from the JSON array in payloadPath)
local function dbRun(mode, payloadPath, cb)
  store.run(MEM_DB, MEM_TABLE, MEM_COLS, mode, { payload = payloadPath, order = "updated_at" }, cb)
end

-- import a legacy memory.json into the db once, then rename it away
local function migrateLegacy(dir, cb)
  local legacy = dir .. "/" .. MEM_JSON
  local raw = noctalia.readFile(legacy)
  if type(raw) ~= "string" or raw == "" then cb() return end
  local ok, data = pcall(noctalia.json.decode, raw)
  if not ok or type(data) ~= "table" or type(data.entries) ~= "table" then cb() return end
  local rows = {}
  for _, e in ipairs(data.entries) do
    if type(e) == "table" and type(e.key) == "string" and type(e.content) == "string" and e.key ~= "" and e.content ~= "" then
      table.insert(rows, {
        -- at-rest scrub on the migration path too: a legacy memory.json could
        -- predate the secret refusal, so imported rows are scrubbed at write
        key = scrubAtRest(e.key),
        content = scrubAtRest(e.content),
        updated_at = tonumber(e.updated_at) or 0,
        emb = type(e.emb) == "table" and e.emb or nil,
      })
    end
  end
  if #rows == 0 then cb() return end
  local tmp = dir .. "/memory-migrate.json"
  local enc = noctalia.json.encode(rows)
  if type(enc) ~= "string" then cb() return end
  noctalia.writeFile(tmp, enc)
  store.run(MEM_DB, MEM_TABLE, MEM_COLS, "import", { payload = tmp }, function()
    -- PROTOCOL 18: the legacy rename rides POST /fs/mv on the daemon
    if D.relay and D.relay.relayReady() then
      D.relay.relayPost("fs mv", "/fs/mv", { src = legacy, dst = legacy .. ".migrated" }, function() cb() end, { budget = 10 })
    else
      cb()
    end
  end)
end

local function parseEntriesLine(line)
  local ok, e = pcall(noctalia.json.decode, line)
  if ok and type(e) == "table" and type(e.key) == "string" and type(e.content) == "string" and e.key ~= "" and e.content ~= "" then
    local topic = type(e.topic) == "string" and truncUtf8(e.topic, MEMORY_TOPIC_MAX) or nil
    if topic == "" then topic = nil end
    return {
      key = truncUtf8(e.key, MEMORY_KEY_MAX),
      content = truncUtf8(e.content, MEMORY_CONTENT_MAX),
      updated_at = tonumber(e.updated_at) or 0,
      emb = type(e.emb) == "table" and e.emb or nil, -- persisted embedding vector
      topic = topic,
    }
  end
  return nil
end

local backfillEmbeddings -- forward declaration, defined near memoryRecallSmart
local backfillTopics -- forward declaration, defined next to backfillEmbeddings

-- set once the db dump has populated M.memory in this VM. The boot loadMemory
-- runs before the daemon probe, so on a cold boot the relay is still down and
-- the legacy-json path runs instead - the probe's "live" rung then calls
-- ensureMemoryLoaded to do the real db load (see daemon.luau)
local memoryLoadedFromDb = false

local function loadMemory(onDone)
  local dir = dataDir()
  local finish = function()
    if onDone then onDone() end
    backfillEmbeddings() -- keep the vector store complete for entries saved before this
    backfillTopics() -- one-time topic labels for entries that predate the topic column
  end
  if not dir then finish() return end
  if store.canUseDb() then
    migrateLegacy(dir, function()
      dbRun("dump", nil, function(out)
        local entries = {}
        if type(out) == "string" then
          for line in out:gmatch("[^\n]+") do
            local e = parseEntriesLine(line)
            if e then table.insert(entries, e) end
          end
          memoryLoadedFromDb = true -- only a answered dump counts, so a flaked relay retries on the next live probe
        end
        M.memory = entries
        finish()
      end)
    end)
  else
    -- legacy json fallback
    local raw = noctalia.readFile(dir .. "/" .. MEM_JSON)
    if type(raw) == "string" and raw ~= "" then
      local ok, data = pcall(noctalia.json.decode, raw)
      if ok and type(data) == "table" and type(data.entries) == "table" then
        local entries = {}
        for _, e in ipairs(data.entries) do
          if type(e) == "table" then
            local pe = parseEntriesLine(noctalia.json.encode(e))
            if pe then table.insert(entries, pe) end
          end
        end
        M.memory = entries
      end
    end
    finish()
  end
end

local function saveMemory()
  local dir = dataDir()
  if not dir then return end
  if store.canUseDb() then
    -- full replace-sync: at <=100 entries this is simpler and atomic enough;
    -- the payload rows pass through the at-rest scrubber first (memory.db write)
    local tmp = dir .. "/memory-sync.json"
    local encoded = noctalia.json.encode(scrubMemoryForDisk(M.memory))
    if type(encoded) ~= "string" then return end
    noctalia.writeFile(tmp, encoded)
    dbRun("sync", tmp, nil)
  else
    local encoded = noctalia.json.encode({ version = 1, entries = scrubMemoryForDisk(M.memory) })
    if type(encoded) ~= "string" then return end
    local ok, werr = noctalia.writeFile(dir .. "/" .. MEM_JSON, encoded)
    if not ok then noctalia.log("esper: could not save memory: " .. tostring(werr)) end
  end
end

local function publishMemory()
  local list = {}
  for _, e in ipairs(M.memory) do
    table.insert(list, { key = e.key, content = e.content, updated_at = e.updated_at, topic = e.topic })
  end
  table.sort(list, function(a, b) return a.updated_at > b.updated_at end)
  noctalia.state.set(SK.memory, list)
end

-- called from the daemon probe's "live" rung: on a cold boot loadMemory ran
-- before the relay was up, so the db dump never happened and the memory page
-- (plus memory_recall) saw an empty store despite rows in memory.db. Load once
-- per VM - later re-probes must not clobber in-memory entries over a possibly
-- failed write-through
local function ensureMemoryLoaded()
  if memoryLoadedFromDb then return end
  if not store.canUseDb() then return end
  loadMemory(publishMemory)
end

-- keys-only index: every chat pass lists all memory keys so the model knows
-- what exists; contents are pulled on demand via memory_recall. (The old
-- digest showed only the 8 most recent entries WITH content, which both hid
-- older entries and spent tokens on content the model usually ignores.)
local function memoryKeyIndex()
  if #M.memory == 0 then return "" end
  local sorted = {}
  for _, e in ipairs(M.memory) do table.insert(sorted, e) end
  table.sort(sorted, function(a, b) return a.updated_at > b.updated_at end)
  local lines = {}
  for _, e in ipairs(sorted) do
    local k = tostring(e.key):gsub("%s+", " ")
    -- the topic rides along only when a real one exists, so future turns can
    -- recall by topic and the model sees the existing label set to reuse
    -- (anti-sprawl: no fixed enum). Topic-less entries show a bare key: the
    -- index must never advertise "Other" as a reusable label.
    local t = type(e.topic) == "string" and e.topic ~= "" and e.topic or nil
    table.insert(lines, "- " .. k .. (t and " (" .. t .. ")" or ""))
  end
  return table.concat(lines, "\n")
end

-- normalize a free-form topic label: trim, collapse whitespace runs to single
-- spaces, cap at MEMORY_TOPIC_MAX bytes; nil for non-strings/empty results
local function normalizeTopic(topic)
  if type(topic) ~= "string" then return nil end
  local t = topic:gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
  if t == "" then return nil end
  return truncUtf8(t, MEMORY_TOPIC_MAX)
end

-- DISTINCT set of real topic labels across all entries, sorted for a stable
-- echo; same "real topic" predicate as memoryKeyIndex (non-empty string), so
-- topic-less entries are never listed (there is no stored "Other" label)
local function memoryTopics()
  local seen = {}
  local list = {}
  for _, e in ipairs(M.memory) do
    local t = type(e.topic) == "string" and e.topic ~= "" and e.topic or nil
    if t and not seen[t] then
      seen[t] = true
      table.insert(list, t)
    end
  end
  table.sort(list)
  return list
end

local function memorySave(key, content, topic)
  if type(key) ~= "string" or type(content) ~= "string" then return false, "key and content must be strings" end
  if looksLikeSecret(key .. "\n" .. content) then return false, "refused: content looks like a secret/credential - not stored" end
  key = key:gsub("^%s+", ""):gsub("%s+$", "")
  content = content:gsub("^%s+", ""):gsub("%s+$", "")
  if key == "" or content == "" then return false, "key and content must be non-empty" end
  -- refuse over-long keys instead of silently storing them truncated under a
  -- different key than the model asked for (same refusal style as the secret
  -- check above); the load-side truncation in parseEntriesLine stays as
  -- defense for rows already stored, not as user-input handling
  if #key > MEMORY_KEY_MAX then
    return false, "refused: key is " .. #key .. " bytes, max is " .. MEMORY_KEY_MAX .. " - shorten the key, nothing was stored"
  end
  content = truncUtf8(content, MEMORY_CONTENT_MAX)
  topic = normalizeTopic(topic)
  local now = os.time()
  local entry
  for _, e in ipairs(M.memory) do
    if e.key:lower() == key:lower() then
      e.content = content
      e.updated_at = now
      e.emb = nil -- content changed: vector must be recomputed
      -- nil/empty topic on update keeps the existing topic; a topic-less
      -- entry stays topic-less ("Other" is a pure display fallback, never
      -- stored by a default path)
      e.topic = topic or e.topic
      entry = e
      break
    end
  end
  if entry == nil then
    -- nil topic = unclassified: the entry renders under the "Other" bucket
    -- and stays re-classifiable by the backfill
    entry = { key = key, content = content, updated_at = now, topic = topic }
    table.insert(M.memory, entry)
    -- evict the least-recently-updated entry, not the oldest inserted one:
    -- core facts saved early but kept current must survive the cap
    while #M.memory > MEMORY_MAX_ENTRIES do
      local oldest = 1
      for i = 2, #M.memory do
        if (tonumber(M.memory[i].updated_at) or 0) < (tonumber(M.memory[oldest].updated_at) or 0) then
          oldest = i
        end
      end
      table.remove(M.memory, oldest)
    end
  end
  saveMemory()
  publishMemory()
  -- embed the entry so recall can score it locally without a per-memory API call
  local config = cfg()
  if config.apiKey ~= "" and daemonRelayReady() then
    embedTexts(config, { key .. "\n" .. content }, function(ok, embs)
      if ok and type(embs) == "table" and type(embs[1]) == "table" then
        entry.emb = embs[1]
        saveMemory()
      end
    end)
  end
  -- third return is the topic actually stored on the entry: the normalized
  -- input topic when one was given, else the topic retained on an update
  -- (nil for a topic-less entry), so the caller can echo ground truth
  return true, nil, entry.topic
end

local function memoryForget(key)
  if type(key) ~= "string" then return false end
  for i, e in ipairs(M.memory) do
    if e.key:lower() == key:lower() then
      table.remove(M.memory, i)
      saveMemory()
      publishMemory()
      return true
    end
  end
  return false
end

local function memoryRecall(query)
  local q = type(query) == "string" and query:lower():gsub("^%s+", ""):gsub("%s+$", "") or ""
  local terms = {}
  for w in q:gmatch("%S+") do terms[#terms + 1] = w end
  local out = {}
  local total = 0
  for _, e in ipairs(M.memory) do
    if #terms == 0 then
      table.insert(out, e)
      total = total + 1
    else
      local hay = (e.key .. " " .. e.content):lower()
      for _, w in ipairs(terms) do
        if hay:find(w, 1, true) then
          table.insert(out, e)
          total = total + 1
          break
        end
      end
    end
  end
  table.sort(out, function(a, b) return a.updated_at > b.updated_at end)
  if total == 0 then
    return q == "" and "No memories stored yet." or ("No memories matching '" .. q .. "'.")
  end
  local lines = {}
  local n = math.min(total, 20)
  for i = 1, n do
    local e = out[i]
    local c = tostring(e.content)
    if #c > 500 then c = truncUtf8(c, 500) .. "..." end
    table.insert(lines, "- " .. e.key .. ": " .. c)
  end
  if total > n then table.insert(lines, "... and " .. (total - n) .. " more (refine the query).") end
  return "REMEMBERED FACTS:\n" .. table.concat(lines, "\n")
end

-- ===== Archived conversations =====
-- Storage is split per conversation: conversations/<id>.json holds ONE full
-- entry (messages included), conversations/index.json is metadata-only
-- (id/title/created_at/model/count, never message bodies). A save therefore
-- encodes only what changed; the old monolithic conversations.json re-encoded
-- the whole 50-conv archive inside a submit callback, so its cost grew with
-- the archive and blew the ~25ms VM CPU budget. The legacy file is migrated
-- on first load (write-then-remove) and never written again.
local CONVERSATIONS_LEGACY_FILE = "conversations.json"
-- archived ids are "%d-%d" (os.time + math.random); anything else must never
-- reach a filename
local CONV_FILE_ID_PAT = "^%d+-%d+$"

local function conversationsDir()
  local dir = noctalia.pluginDataDir()
  if type(dir) ~= "string" or dir == "" then return nil end
  return dir .. "/conversations"
end

local function conversationsIndexPath()
  local cdir = conversationsDir()
  if not cdir then return nil end
  return cdir .. "/index.json"
end

local function conversationFilePath(id)
  if type(id) ~= "string" or not id:match(CONV_FILE_ID_PAT) then return nil end
  local cdir = conversationsDir()
  if not cdir then return nil end
  return cdir .. "/" .. id .. ".json"
end

local function removeConversationFile(id)
  local path = conversationFilePath(id)
  if not path then
    if type(id) == "string" then noctalia.log("esper: refusing conversation file op for bad id: " .. id) end
    return
  end
  noctalia.removeFile(path)
end

-- validate + normalize one archived entry; keeps the field checks the
-- monolithic loader always had
local function normalizeConvEntry(c)
  if type(c) ~= "table" or type(c.id) ~= "string" or type(c.title) ~= "string" or type(c.messages) ~= "table" then
    return nil
  end
  return {
    id = c.id,
    title = c.title,
    created_at = tonumber(c.created_at) or 0,
    model = type(c.model) == "string" and c.model or "",
    messages = c.messages,
  }
end

-- write exactly ONE conversation's file (full entry, messages included)
local function saveConversationFile(c)
  local path = conversationFilePath(type(c) == "table" and c.id or nil)
  if not path then
    if type(c) == "table" and type(c.id) == "string" then
      noctalia.log("esper: refusing to save conversation file for bad id: " .. c.id)
    end
    return false
  end
  local encoded = noctalia.json.encode({
    version = 1,
    id = c.id,
    title = c.title,
    created_at = tonumber(c.created_at) or 0,
    model = type(c.model) == "string" and c.model or "",
    -- at-rest scrub: the archived conversation file is a history file
    messages = scrubMessagesForDisk(c.messages),
  })
  if type(encoded) ~= "string" then return false end
  local ok, werr = noctalia.writeFile(path, encoded)
  if not ok then
    noctalia.log("esper: could not save conversation " .. tostring(c.id) .. ": " .. tostring(werr))
    return false
  end
  return true
end

-- metadata-only index: <= CONV_MAX tiny entries, safe to encode in any callback
local function saveConversationsIndex()
  local path = conversationsIndexPath()
  if not path then return false end
  local items = {}
  for _, c in ipairs(M.conversations) do
    if type(c) == "table" and type(c.id) == "string" then
      table.insert(items, {
        id = c.id,
        title = type(c.title) == "string" and c.title or "",
        created_at = tonumber(c.created_at) or 0,
        model = type(c.model) == "string" and c.model or "",
        count = type(c.messages) == "table" and #c.messages or 0,
      })
    end
  end
  local encoded = noctalia.json.encode({ version = 2, items = items })
  if type(encoded) ~= "string" then return false end
  local ok, werr = noctalia.writeFile(path, encoded)
  if not ok then
    noctalia.log("esper: could not save conversations index: " .. tostring(werr))
    return false
  end
  return true
end

-- save only what changed: the one conversation file (when convId is given and
-- valid) plus the index. Per-file failures log and never abort the rest of
-- the save.
local function saveConversations(convId)
  if type(convId) == "string" then
    if convId:match(CONV_FILE_ID_PAT) then
      for _, c in ipairs(M.conversations) do
        if type(c) == "table" and c.id == convId then
          saveConversationFile(c)
          break
        end
      end
    else
      noctalia.log("esper: refusing to save conversation with bad id: " .. convId)
    end
  end
  saveConversationsIndex()
end

-- conversation files are written through the at-rest scrub, so their decoded
-- strings are trusted: mark them (no rescan) so a later re-encode of the
-- entry is memo hits, not a whole-conversation scan in a budgeted callback
local function markConvStrings(items)
  for _, c in ipairs(items) do
    if type(c) == "table" and type(c.messages) == "table" then
      for _, m in ipairs(c.messages) do
        if type(m) == "table" then
          if type(m.content) == "string" then markScrubbed(m.content) end
          if type(m.reasoning) == "string" then markScrubbed(m.reasoning) end
        end
      end
    end
  end
end

local function loadConversations()
  local dir = noctalia.pluginDataDir()
  if type(dir) ~= "string" or dir == "" then return end
  local cdir = dir .. "/conversations"
  -- primary layout: metadata index + one file per conversation; full messages
  -- stay in memory, downstream code is unchanged
  local raw = noctalia.readFile(cdir .. "/index.json")
  if type(raw) == "string" and raw ~= "" then
    local ok, data = pcall(noctalia.json.decode, raw)
    if ok and type(data) == "table" and type(data.items) == "table" then
      local items = {}
      for _, e in ipairs(data.items) do
        if type(e) == "table" and type(e.id) == "string" and e.id:match(CONV_FILE_ID_PAT) then
          local craw = noctalia.readFile(cdir .. "/" .. e.id .. ".json")
          local c = nil
          if type(craw) == "string" and craw ~= "" then
            local cok, dec = pcall(noctalia.json.decode, craw)
            if cok then c = dec end
          end
          local entry = normalizeConvEntry(c)
          if entry then
            table.insert(items, entry)
          else
            noctalia.log("esper: skipping unreadable conversation file for id " .. e.id)
          end
        end
      end
      M.conversations = items
      markConvStrings(items)
      return
    end
  end
  -- legacy migration: monolithic conversations.json -> per-conv files + index
  local legacy = dir .. "/" .. CONVERSATIONS_LEGACY_FILE
  local lraw = noctalia.readFile(legacy)
  if type(lraw) ~= "string" or lraw == "" then return end
  local ok, data = pcall(noctalia.json.decode, lraw)
  if not ok or type(data) ~= "table" or type(data.items) ~= "table" then return end
  local items = {}
  for _, c in ipairs(data.items) do
    local entry = normalizeConvEntry(c)
    if entry and entry.id:match(CONV_FILE_ID_PAT) then
      table.insert(items, entry)
    elseif entry then
      noctalia.log("esper: skipping legacy conversation with bad id: " .. tostring(entry.id))
    end
  end
  M.conversations = items
  markConvStrings(items)
  -- write-then-remove (mirrors migrateLegacy's write-then-rename): the legacy
  -- file is deleted only after EVERY per-conv file and the index landed, so a
  -- crash mid-migration re-runs the migration on the next load instead of
  -- leaving the legacy file gone with incomplete new files. The writes happen
  -- in the mkdir callback so they only run after the dir exists.
  -- PROTOCOL 18: the mkdir rides POST /fs/mkdir on the daemon
  local function doWrites()
    local allOk = true
    for _, c in ipairs(items) do
      if not saveConversationFile(c) then allOk = false end
    end
    if not saveConversationsIndex() then allOk = false end
    if allOk then noctalia.removeFile(legacy) end
  end
  if D.relay and D.relay.relayReady() then
    D.relay.relayPost("fs mkdir", "/fs/mkdir", { path = cdir }, function() doWrites() end, { budget = 10, timeout_ms = 5000 })
  else
    doWrites() -- daemon down: writeFile does not create parents, but try anyway
  end
end

-- first non-notice user/assistant messages plus the derived title: shared by
-- archiveCurrent (what the archived entry gets) and the live shadow chip, so
-- the live title is exactly what archiving would produce
local function liveChatFirsts()
  local title = "(untitled)"
  local firstUser, firstAsst = "", ""
  for _, m in ipairs(M.conversation) do
    if type(m) == "table" and m.notice ~= true then
      if m.role == "user" and firstUser == "" then
        -- the history-list title and the title-model input come from the
        -- bubble text, never from the API-only attachment blocks in content
        local shown = userDisplayOf(m)
        if shown:match("%S") then
          firstUser = shown
          title = truncUtf8(shown:gsub("%s+", " "), CONV_TITLE_MAX)
        end
      elseif m.role == "assistant" and firstAsst == "" and type(m.content) == "string" and m.content:match("%S") and not m.content:match("^%(") then
        firstAsst = m.content
      end
    end
  end
  return title, firstUser, firstAsst
end

local function publishConversations()
  local list = {}
  for _, c in ipairs(M.conversations) do
    table.insert(list, { id = c.id, title = c.title, created_at = c.created_at, model = c.model, count = #c.messages })
  end
  -- the live chat gets a chip of its own: history must show what you are
  -- looking at right now, not only what a new-chat already archived. When a
  -- conversation loaded from history is active, its archived chip already
  -- exists and no shadow is added (the dedupe rule activeConvId persistence
  -- keeps true across restarts). Publish-only: never appended to
  -- M.conversations, never saved, invisible to CONV_MAX eviction.
  if M.activeConvId == nil and #M.conversation > 0 then
    local title = liveChatFirsts()
    local first = M.conversation[1]
    local createdAt = type(first) == "table" and tonumber(first.at) or nil
    table.insert(list, {
      id = defs.LIVE_CONV_ID,
      title = title,
      created_at = createdAt or os.time(), -- the chat's first message time:
      -- stable across re-publishes, so the chip stays in its day group
      model = noctalia.state.get(SK.model) or "",
      count = #M.conversation,
    })
  end
  table.sort(list, function(a, b) return a.created_at > b.created_at end)
  noctalia.state.set(SK.conversations, list)
end

local function deepCopy(t)
  local enc = noctalia.json.encode(t)
  if type(enc) ~= "string" then return nil end
  local ok, dec = pcall(noctalia.json.decode, enc)
  if ok then return dec end
  return nil
end


-- reset the live chat state (buffers, pending proposals, published state,
-- history.json, status); shared by archiveCurrent and the delete paths so
-- the reset can never drift. keepAttachments skips the attachment sweep (used
-- by archiveCurrent, which moves the live attachments onto the archived id first)
local function clearLiveChat(keepAttachments)
  if M.busy then cancel() end
  local convId = type(M.activeConvId) == "string" and M.activeConvId or defs.LIVE_CONV_ID
  if not keepAttachments then sweepAttachments(convId) end
  M.activeConvId = nil
  M.conversation = {}
  M.turns = 0
  M.streamBuf = ""
  M.reasoningBuf = ""
  M.streamTools = {}
  M.lastUsage = nil -- stale totals must not leak into the cleared chat's counter
  M.pendingProposals = {} -- drop all pending approvals: the banner must not stick to the new chat
  noctalia.state.set(SK.messages, {})
  publishCtx()
  noctalia.state.set(SK.stream, "")
  noctalia.state.set(SK.reasoning, "")
  noctalia.state.set(SK.tool_proposal, false)
  saveHistory()
  setStatus("idle")
end

local function archiveCurrent(why)
  if #M.conversation == 0 then
    -- empty conversation still drops pending proposals: the banner must not
    -- outlive the queue (a stale persisted tool_proposal is otherwise immortal)
    M.pendingProposals = {}
    noctalia.state.set(SK.tool_proposal, false)
    return
  end
  if M.busy then cancel() end
  -- one line per archive: a chat that "disappeared" from the panel is otherwise
  -- indistinguishable from one the user archived, so name the trigger
  noctalia.log("esper: archiving live chat (" .. #M.conversation .. " messages) via " .. tostring(why or "archive"))
  local title, firstUser, firstAsst = liveChatFirsts()
  -- shallow copies that SHARE the content strings (which are already memo-warm
  -- from addMessage): deepCopy json-round-tripped the whole conversation, so
  -- every string was a fresh object, the at-rest memo missed on all of them,
  -- and the archive re-scanned every message inside this watch callback until
  -- the ~25ms CPU budget killed it (runtime auto-disable = the new-chat crash)
  local msgs = {}
  for _, m in ipairs(M.conversation) do
    if type(m) == "table" then
      local copy = {}
      for k, v in pairs(m) do copy[k] = v end
      table.insert(msgs, copy)
    else
      table.insert(msgs, m)
    end
  end
  -- a conversation loaded from history is already archived: update that entry
  -- in place instead of appending a duplicate under a new id
  local existing = nil
  if type(M.activeConvId) == "string" then
    for _, c in ipairs(M.conversations) do
      if c.id == M.activeConvId then existing = c break end
    end
  end
  local archived, retitle
  if existing then
    existing.messages = msgs
    existing.model = noctalia.state.get(SK.model) or existing.model
    if existing.title == "(untitled)" and title ~= "(untitled)" then existing.title = title end
    retitle = existing.title == "(untitled)"
    archived = existing
  else
    archived = {
      id = string.format("%d-%d", os.time(), math.random(1000)),
      title = title,
      created_at = os.time(),
      model = noctalia.state.get(SK.model) or "",
      messages = msgs,
    }
    table.insert(M.conversations, archived)
    retitle = true
  end
  local evicted = nil
  while #M.conversations > CONV_MAX do evicted = table.remove(M.conversations, 1) end
  saveConversations(archived.id)
  -- the evicted oldest entry's per-conv file goes too (the index save above
  -- already dropped it from the metadata)
  if evicted and type(evicted.id) == "string" then removeConversationFile(evicted.id) end
  publishConversations()
  -- attachments of the live chat move onto the archived conversation's id, so
  -- history keeps pointing at real files; clearLiveChat then keeps them
  local convId = type(M.activeConvId) == "string" and M.activeConvId or defs.LIVE_CONV_ID
  if archived.id ~= convId then moveAttachments(convId, archived.id) end
  -- kick off a small one-shot completion to replace the raw-question title;
  -- on success the archived conversation's title is patched in the callback
  if firstUser ~= "" and retitle then generateTitle(archived, firstUser, firstAsst) end
  clearLiveChat(true)
end

local function loadConversation(id)
  for _, c in ipairs(M.conversations) do
    if c.id == id then
      if M.busy then cancel() end
      M.activeConvId = id -- archiving this later must update, not duplicate
      M.conversation = deepCopy(c.messages) or {}
      -- the conversation file was written through the at-rest scrub: mark the
      -- freshly-decoded strings (the deepCopy minted new string objects, so
      -- the load-time marks on the archived entry's strings do not cover them)
      for _, m in ipairs(M.conversation) do
        if type(m) == "table" then
          if type(m.content) == "string" then markScrubbed(m.content) end
          if type(m.reasoning) == "string" then markScrubbed(m.reasoning) end
        end
      end
      -- legacy conversations predate the display field: backfill the bubble
      -- text so API-only attachment blocks never render in the chat
      for _, m in ipairs(M.conversation) do
        if type(m) == "table" and m.role == "user" and type(m.display) ~= "string"
          and type(m.attachments) == "table" then
          local d = userDisplayOf(m)
          if d ~= m.content then m.display = d end
        end
      end
      M.turns = 0
      M.streamBuf = ""
      M.reasoningBuf = ""
      M.streamTools = {}
      M.lastUsage = nil -- the previous conversation's usage totals no longer apply
      noctalia.state.set(SK.reasoning, "")
      if c.model ~= "" then noctalia.state.set(SK.model, c.model) end
      publishMessages()
      saveHistory()
      setStatus("idle")
      return true
    end
  end
  return false
end

local function deleteConversation(id)
  -- the live chip: deleting it simply empties the current chat - nothing is
  -- archived, nothing is written to the conversations dir
  if id == defs.LIVE_CONV_ID then
    clearLiveChat()
    publishConversations() -- drops the shadow chip
    return true
  end
  for i, c in ipairs(M.conversations) do
    if c.id == id then
      table.remove(M.conversations, i)
      sweepAttachments(id) -- the archived files of a deleted chat go too
      -- deleting the chip of the conversation you are reading must empty the
      -- chat view too, not leave a deleted conversation on screen
      if M.activeConvId == id then clearLiveChat() end
      removeConversationFile(id)
      saveConversations() -- index-only save: the conv file is already gone
      publishConversations()
      return true
    end
  end
  return false
end

-- ===== persistent vector store =====
-- each memory entry carries its embedding (emb) in memory.json itself - the
-- embed model maintains this "db": memorySave embeds new/updated entries,
-- loadMemory backfills entries that predate vectors, and recall then only
-- embeds the query and scores locally (no per-memory API call)
local backfilling = false
function backfillEmbeddings()
  if backfilling then return end
  local config = cfg()
  if config.apiKey == "" or not daemonRelayReady() or #M.memory == 0 then return end
  local texts, idxs = {}, {}
  for i, e in ipairs(M.memory) do
    if type(e.emb) ~= "table" then
      texts[#texts + 1] = e.key .. "\n" .. e.content
      idxs[#texts] = i
    end
  end
  if #texts == 0 then return end
  backfilling = true
  local total, done = #texts, 0
  -- batches, not one call: all missing entries in ONE embeddings call decoded
  -- up to MEMORY_MAX_ENTRIES vectors (~3MB of JSON) inside a 25ms callback. A
  -- failed batch keeps the old semantics (stop quietly, the rest just stays
  -- unembedded) but always clears the re-entry flag so a later pass can retry.
  local function step()
    local sliceTexts, sliceIdxs = {}, {}
    for k = 1, MEMORY_BACKFILL_BATCH do
      local j = done + k
      if j > total then break end
      sliceTexts[k] = texts[j]
      sliceIdxs[k] = idxs[j]
    end
    embedTexts(config, sliceTexts, function(ok, embs)
      if not ok or type(embs) ~= "table" or #embs ~= #sliceTexts then
        backfilling = false
        return
      end
      for j, i in ipairs(sliceIdxs) do M.memory[i].emb = embs[j] end
      done = done + #sliceTexts
      if done < total then
        step()
        return
      end
      backfilling = false
      saveMemory()
      noctalia.log("esper: memory embeddings backfilled for " .. total .. " entries")
    end)
  end
  step()
end

-- one-time LLM backfill of topic labels for entries that have none (legacy
-- rows, failed backfill, no API key): entries without a topic render under
-- "Other", so a failed backfill is never an error. Same shape as
-- backfillEmbeddings: guarded against re-entry, silent without an API key.
local backfillingTopics = false
function backfillTopics()
  if backfillingTopics then return end
  local config = cfg()
  if config.apiKey == "" or #M.memory == 0 then return end
  local pending = {}
  for _, e in ipairs(M.memory) do
    -- 1.12.0 could stamp "Other" as a stored label; those entries get one
    -- re-classification pass per service start until a real label sticks
    if type(e.topic) ~= "string" or e.topic == "" or e.topic == MEMORY_TOPIC_OTHER then table.insert(pending, e) end
  end
  if #pending == 0 then return end
  backfillingTopics = true
  -- cap the payload: keys + truncated content per entry (entries are <= MEMORY_MAX_ENTRIES)
  local payload = {}
  for _, e in ipairs(pending) do
    table.insert(payload, { key = e.key, content = truncUtf8(e.content, 200) })
  end
  classifyMemoryTopics(payload, function(assigns)
    backfillingTopics = false
    if type(assigns) ~= "table" then return end
    local changed = false
    for _, a in ipairs(assigns) do
      -- only string topics are applied, normalized exactly like memorySave
      if type(a) == "table" and type(a.key) == "string" and type(a.topic) == "string" then
        local t = normalizeTopic(a.topic)
        if t ~= nil then
          for _, e in ipairs(M.memory) do
            if e.key:lower() == a.key:lower() then
              e.topic = t
              changed = true
              break
            end
          end
        end
      end
    end
    if changed then
      saveMemory()
      publishMemory()
      noctalia.log("esper: memory topics backfilled for " .. #payload .. " entries")
    end
  end)
end

-- ===== hybrid retrieval: BM25 + dense, fused with reciprocal rank fusion =====
-- (TinyContext-style) dense cosine catches paraphrases, BM25 catches exact keys;
-- RRF merges both rankings so neither dominates. The BM25/RRF machinery lives
-- in the shared store.luau so the web_search semantic cache uses the exact
-- same approach.
local MEM_SIM_THRESHOLD = 0.75

-- memory_recall with hybrid matching: the query is embedded once, scored against
-- the persisted per-entry vectors (cosine), and fused with BM25 via RRF; falls
-- back to the keyword matcher when there is no query or no API access
local function memoryRecallSmart(query, cb)
  local q = type(query) == "string" and query:gsub("^%s+", ""):gsub("%s+$", "") or ""
  local config = cfg()
  if q == "" or #M.memory == 0 or config.apiKey == "" or not daemonRelayReady() then
    cb(memoryRecall(query))
    return
  end
  local missing = 0
  for _, e in ipairs(M.memory) do if type(e.emb) ~= "table" then missing = missing + 1 end end
  embedTexts(config, { q }, function(ok, embs)
    if not ok or type(embs) ~= "table" or type(embs[1]) ~= "table" then
      cb(memoryRecall(query))
      return
    end
    local qEmb = embs[1]
    -- dense ranking (cosine against persisted vectors)
    local denseRanked = {}
    for i, e in ipairs(M.memory) do
      if type(e.emb) == "table" then
        local s = cosine(qEmb, e.emb)
        if s >= MEM_SIM_THRESHOLD then table.insert(denseRanked, { i = i, s = s }) end
      end
    end
    table.sort(denseRanked, function(a, b) return a.s > b.s end)
    local denseRank = {}
    for r, x in ipairs(denseRanked) do denseRank[x.i] = r end
    -- BM25 ranking over key+content
    local docs = {}
    for _, e in ipairs(M.memory) do docs[#docs + 1] = store.tokenize(e.key .. " " .. e.content) end
    local bRanked = {}
    for i, s in ipairs(store.bm25Scores(q, docs)) do
      if s > 0 then table.insert(bRanked, { i = i, s = s }) end
    end
    table.sort(bRanked, function(a, b) return a.s > b.s end)
    local bRank = {}
    for r, x in ipairs(bRanked) do bRank[x.i] = r end
    -- reciprocal rank fusion
    local fused = store.rrfFuse(denseRank, bRank, #M.memory)
    if missing > 0 then backfillEmbeddings() end -- keep the vector store complete
    if #fused == 0 then
      cb(memoryRecall(query))
      return
    end
    local lines = {}
    local n = math.min(#fused, 20)
    for j = 1, n do
      local e = M.memory[fused[j].i]
      local c = tostring(e.content)
      if #c > 500 then c = truncUtf8(c, 500) .. "..." end
      table.insert(lines, "- " .. e.key .. ": " .. c .. "  (relevance " .. string.format("%.3f", fused[j].s) .. ")")
    end
    if #fused > n then table.insert(lines, "... and " .. (#fused - n) .. " more (refine the query).") end
    cb("REMEMBERED FACTS (semantic match for '" .. truncUtf8(q, 80) .. "'):\n" .. table.concat(lines, "\n"))
  end)
end


-- ===== Reminders (A3): a `reminders` table in memory.db via the store bridge =====
-- Additive table only (the bridge's CREATE TABLE IF NOT EXISTS + column
-- migration), so no legacy file migration is needed. Columns are all TEXT per
-- the bridge convention; epoch seconds are fixed-width so lexicographic ==
-- numeric ordering for ORDER BY.
local REM_TABLE = "reminders"
local REM_COLS = { "id", "fire_at", "text", "created_at" }
local REM_UPSERT_JSON = "reminder-upsert.json"

local function remRun(mode, opts, cb)
  store.run(MEM_DB, REM_TABLE, REM_COLS, mode, opts, cb)
end

local function publishReminderCount()
  noctalia.state.set(SK.reminders_pending, #M.reminders)
end

-- set once a dump has actually answered. loadReminders runs at boot before the
-- daemon probe, so on a cold boot the relay is still down and it returns early -
-- the probe's "live" rung calls ensureRemindersLoaded to do the real load
-- (same race and same fix as loadMemory/memoryLoadedFromDb)
local remindersLoadedFromDb = false

local function loadReminders()
  if not store.canUseDb() then return end
  remRun("dump", { order = "fire_at" }, function(out)
    -- an unanswered dump means the relay flaked mid-call: keep whatever rows are
    -- already in memory instead of wiping them, and let the next live probe retry
    if type(out) ~= "string" then return end
    local rows = {}
    for line in out:gmatch("[^\n]+") do
      local ok, r = pcall(noctalia.json.decode, line)
      if ok and type(r) == "table" and type(r.id) == "string" and type(r.text) == "string" then
        table.insert(rows, {
          id = r.id,
          fire_at = tonumber(r.fire_at) or 0,
          text = truncUtf8(r.text, defs.REMINDER_TEXT_MAX),
          created_at = tonumber(r.created_at) or 0,
        })
      end
    end
    M.reminders = rows
    remindersLoadedFromDb = true
    publishReminderCount()
  end)
end

-- called from the daemon probe's "live" rung: once per VM, so a later re-probe
-- cannot clobber rows added since the load
local function ensureRemindersLoaded()
  if remindersLoadedFromDb then return end
  if not store.canUseDb() then return end
  loadReminders()
end

-- add a reminder (auto-run tier, pure local); cb(ok, err)
local function reminderAdd(text, minutes, cb)
  local dir = dataDir()
  if not dir or not store.canUseDb() then
    cb(false, "the reminder store needs the daemon (loopback relay)")
    return
  end
  local now = os.time()
  local row = {
    id = string.format("%d-%d", now, math.random(100000)),
    fire_at = tostring(now + minutes * 60),
    text = truncUtf8(text, defs.REMINDER_TEXT_MAX),
    created_at = tostring(now),
  }
  local tmp = dir .. "/" .. REM_UPSERT_JSON
  local enc = noctalia.json.encode(row)
  if type(enc) ~= "string" then cb(false, "encode failed") return end
  noctalia.writeFile(tmp, enc)
  remRun("upsert", { payload = tmp }, function(out)
    if out == nil then cb(false, "db write failed") return end
    table.insert(M.reminders, { id = row.id, fire_at = now + minutes * 60, text = row.text, created_at = now })
    publishReminderCount()
    cb(true)
  end)
end

-- fire reminders whose fire_at <= now. EXACTLY-ONCE: the row is deleted FIRST
-- and the notification is sent from the delete's callback (i.e. only after the
-- db committed the delete); a crash between the two may drop one reminder
-- (acceptable, documented) but a reminder can never fire twice. Called from
-- the service update() tick, throttled to >=1s there.
local function reminderSweep(now)
  local due, kept = {}, {}
  for _, r in ipairs(M.reminders) do
    if (tonumber(r.fire_at) or 0) <= now then table.insert(due, r) else table.insert(kept, r) end
  end
  if #due == 0 then return end
  M.reminders = kept
  publishReminderCount()
  for _, r in ipairs(due) do
    remRun("delete", { key = r.id }, function(out)
      if out ~= nil then
        noctalia.log("esper: reminder fired: " .. truncUtf8(r.text, 80))
        notifyUser("Reminder", r.text)
      else
        -- delete failed: put the row back so the next tick retries it
        table.insert(M.reminders, r)
        publishReminderCount()
      end
    end)
  end
end

-- ===== Attachments (A1/A2): files under dataDir()/attachments/<conv-id>/ =====
-- History persists attachments as file references only (never base64); the
-- base64 for the API lives in a service-side temp cache. conv ids are "%d-%d"
-- or "live", validated before they ever reach a path.
local CONV_ID_PAT = "^[%w%-]+$"

local function attachmentsRoot()
  local dir = dataDir()
  if not dir then return nil end
  return dir .. "/attachments"
end

local function attachmentsDirFor(convId)
  if type(convId) ~= "string" or not convId:match(CONV_ID_PAT) then return nil end
  local root = attachmentsRoot()
  if not root then return nil end
  return root .. "/" .. convId
end

-- sweep one conversation's attachment dir (deleteConversation / clearLiveChat);
-- the id is validated, so this can only ever hit our own attachments tree
function sweepAttachments(convId)
  local dir = attachmentsDirFor(convId)
  if not dir then return end
  -- PROTOCOL 18: rm -rf rides POST /fs/rm (confined to the data dir daemon-side)
  if D.relay and D.relay.relayReady() then
    D.relay.relayPost("fs rm", "/fs/rm", { paths = { dir }, recursive = true }, function() end, { budget = 15 })
  end
end

-- move a conversation's attachment dir (archiveCurrent: live -> archived id).
-- Constant script, paths as positional parameters; merges when the target
-- already exists (re-archiving a loaded conversation).
function moveAttachments(fromId, toId)
  local from, to = attachmentsDirFor(fromId), attachmentsDirFor(toId)
  if not from or not to or from == to then return end
  -- PROTOCOL 18: the dir-merge move rides POST /fs/mv with merge=true
  if D.relay and D.relay.relayReady() then
    D.relay.relayPost("fs mv", "/fs/mv", { src = from, dst = to, merge = true }, function() end, { budget = 15, timeout_ms = 10000 })
  end
end

-- prune attachments/ to ATTACHMENTS_DIR_MAX_BYTES, oldest first, daemon-side
-- (POST /fs/prune, PROTOCOL 13 - walking/sorting a file tree is exactly the
-- big-work the callback budget forbids); the daemon also sweeps unsent
-- staging files older than ATTACHMENTS_STALE_SECONDS
local function pruneAttachments()
  local root = attachmentsRoot()
  if not root or not D.relay or not D.relay.relayReady() then return end
  D.relay.relayPost("prune", "/fs/prune", {
    root = root,
    max_bytes = defs.ATTACHMENTS_DIR_MAX_BYTES,
    stale_seconds = defs.ATTACHMENTS_STALE_SECONDS,
  }, function() end, { budget = 20, timeout_ms = 20000 })
end

-- ===== update() tick task owned by this module =====
-- dirty-flag flush: history.json is written here, not per message (every tick)
tick.every(0, flushHistory)

return {
  addMessage = addMessage,
  truncateOlderToolOutputs = truncateOlderToolOutputs,
  addNotice = addNotice,
  loadHistory = loadHistory,
  saveHistory = saveHistory,
  flushHistory = flushHistory,
  loadMemory = loadMemory,
  ensureMemoryLoaded = ensureMemoryLoaded,
  saveMemory = saveMemory,
  publishMemory = publishMemory,
  memoryKeyIndex = memoryKeyIndex,
  memoryTopics = memoryTopics,
  memorySave = memorySave,
  memoryForget = memoryForget,
  memoryRecall = memoryRecall,
  memoryRecallSmart = memoryRecallSmart,
  loadConversations = loadConversations,
  saveConversations = saveConversations,
  conversationsDir = conversationsDir,
  publishConversations = publishConversations,
  archiveCurrent = archiveCurrent,
  loadConversation = loadConversation,
  deleteConversation = deleteConversation,
  deepCopy = deepCopy,
  loadReminders = loadReminders,
  ensureRemindersLoaded = ensureRemindersLoaded,
  reminderAdd = reminderAdd,
  reminderSweep = reminderSweep,
  publishReminderCount = publishReminderCount,
  attachmentsRoot = attachmentsRoot,
  attachmentsDirFor = attachmentsDirFor,
  sweepAttachments = sweepAttachments,
  moveAttachments = moveAttachments,
  pruneAttachments = pruneAttachments,
}
end
