-- memory.luau — module for the esper service entry. Factory: receives the
-- noctalia API and the shared D table (D.M/D.PREFIX/D.defs are set before
-- require; D.<fn> forwarders resolve at call time). Returns one table.
return function(noctalia, D)
local M = D.M
local PREFIX = D.PREFIX
-- constants used by this module (copied from the original monolith)
local CONV_MAX = 30
local CONV_TITLE_MAX = 60
local MEMORY_CONTENT_MAX = 4000
local MEMORY_DIGEST_ENTRIES = 8
local MEMORY_KEY_MAX = 80
local MEMORY_MAX_ENTRIES = 50
local function cfg(...) return D.cfg(...) end
local function publishMessages(...) return D.publishMessages(...) end
local function setStatus(...) return D.setStatus(...) end
local function cancel(...) return D.cancel(...) end
local function generateTitle(...) return D.generateTitle(...) end
-- addMessage/addNotice/trimHistory are defined in this module below (the
-- forwarders for them would be shadowed), so no D. forwarders needed here
local function embedTexts(...) return D.embedTexts(...) end
local function cosine(...) return D.cosine(...) end
local function looksLikeSecret(...) return D.looksLikeSecret(...) end

local function historyPath()
  local dir = noctalia.pluginDataDir()
  if type(dir) ~= "string" or dir == "" then return nil end
  return dir .. "/history.json"
end

local function saveHistory()
  local path = historyPath()
  if not path then return end
  local config = cfg()
  local msgs = M.conversation
  if #msgs > config.maxHistory then
    local trimmed = {}
    for i = #msgs - config.maxHistory + 1, #msgs do
      table.insert(trimmed, msgs[i])
    end
    msgs = trimmed
  end
  -- notices are session-only: never persisted
  local persisted = {}
  for _, m in ipairs(msgs) do
    if m.notice ~= true then table.insert(persisted, m) end
  end
  msgs = persisted
  while #msgs > 0 and type(msgs[1]) == "table" and msgs[1].role == "tool" do
    table.remove(msgs, 1)
  end
  local encoded = noctalia.json.encode({
    version = 1,
    model = noctalia.state.get(PREFIX .. "model"),
    messages = msgs,
  })
  if type(encoded) ~= "string" then return end
  local ok, werr = noctalia.writeFile(path, encoded)
  if not ok then
    noctalia.log("esper: could not save history: " .. tostring(werr))
  end
end

local function addMessage(role, content, extra)
  local msg = { role = role, content = content or "", at = os.time() }
  if extra then
    for k, v in pairs(extra) do msg[k] = v end
  end
  table.insert(M.conversation, msg)
  publishMessages()
  saveHistory()
end

-- display-only notice (errors, "please wait", missing key): shown in the panel
-- but never persisted to history.json and never sent back to the API
local function addNotice(content)
  local msg = { role = "assistant", content = content or "", at = os.time(), notice = true }
  table.insert(M.conversation, msg)
  publishMessages()
end

local function trimHistory(maxHistory)
  if #M.conversation <= maxHistory then return end
  local trimmed = {}
  for i = #M.conversation - maxHistory + 1, #M.conversation do
    table.insert(trimmed, M.conversation[i])
  end
  M.conversation = trimmed
  while #M.conversation > 0 and type(M.conversation[1]) == "table" and M.conversation[1].role == "tool" do
    table.remove(M.conversation, 1)
  end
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
      table.insert(msgs, clean)
    end
  end
  while #msgs > 0 and msgs[1].role == "tool" do
    table.remove(msgs, 1)
  end
  M.conversation = msgs
  if type(data.model) == "string" and data.model ~= "" then
    noctalia.state.set(PREFIX .. "model", data.model)
  end
end

-- ===== Memory (knowledge) =====

local function memoryPath()
  local dir = noctalia.pluginDataDir()
  if type(dir) ~= "string" or dir == "" then return nil end
  return dir .. "/memory.json"
end

local backfillEmbeddings -- forward declaration, defined near memoryRecallSmart

local function loadMemory()
  local path = memoryPath()
  if not path then return end
  local raw = noctalia.readFile(path)
  if type(raw) ~= "string" or raw == "" then return end
  local ok, data = pcall(noctalia.json.decode, raw)
  if not ok or type(data) ~= "table" or type(data.entries) ~= "table" then return end
  local entries = {}
  for _, e in ipairs(data.entries) do
    if type(e) == "table" and type(e.key) == "string" and type(e.content) == "string" and e.key ~= "" and e.content ~= "" then
      table.insert(entries, {
        key = e.key:sub(1, MEMORY_KEY_MAX),
        content = e.content:sub(1, MEMORY_CONTENT_MAX),
        updated_at = tonumber(e.updated_at) or 0,
        emb = type(e.emb) == "table" and e.emb or nil, -- persisted embedding vector
      })
    end
  end
  M.memory = entries
  backfillEmbeddings() -- keep the vector store complete for entries saved before this
end

local function saveMemory()
  local path = memoryPath()
  if not path then return end
  local encoded = noctalia.json.encode({ version = 1, entries = M.memory })
  if type(encoded) ~= "string" then return end
  local ok, werr = noctalia.writeFile(path, encoded)
  if not ok then noctalia.log("esper: could not save memory: " .. tostring(werr)) end
end

local function publishMemory()
  local list = {}
  for _, e in ipairs(M.memory) do
    table.insert(list, { key = e.key, content = e.content, updated_at = e.updated_at })
  end
  table.sort(list, function(a, b) return a.updated_at > b.updated_at end)
  noctalia.state.set(PREFIX .. "memory", list)
end

local function memoryDigest()
  local sorted = {}
  for _, e in ipairs(M.memory) do table.insert(sorted, e) end
  table.sort(sorted, function(a, b) return a.updated_at > b.updated_at end)
  local lines = {}
  local n = math.min(#M.memory, MEMORY_DIGEST_ENTRIES)
  for i = 1, n do
    local e = sorted[i]
    local c = tostring(e.content):gsub("%s+", " ")
    if #c > 200 then c = c:sub(1, 200) .. "..." end
    table.insert(lines, "- " .. e.key .. ": " .. c)
  end
  return table.concat(lines, "\n")
end

local function memorySave(key, content)
  if type(key) ~= "string" or type(content) ~= "string" then return false, "key and content must be strings" end
  if looksLikeSecret(key .. "\n" .. content) then return false, "refused: content looks like a secret/credential - not stored" end
  key = key:gsub("^%s+", ""):gsub("%s+$", "")
  content = content:gsub("^%s+", ""):gsub("%s+$", "")
  if key == "" or content == "" then return false, "key and content must be non-empty" end
  key = key:sub(1, MEMORY_KEY_MAX)
  content = content:sub(1, MEMORY_CONTENT_MAX)
  local now = os.time()
  local entry
  for _, e in ipairs(M.memory) do
    if e.key:lower() == key:lower() then
      e.content = content
      e.updated_at = now
      e.emb = nil -- content changed: vector must be recomputed
      entry = e
      break
    end
  end
  if entry == nil then
    entry = { key = key, content = content, updated_at = now }
    table.insert(M.memory, entry)
    while #M.memory > MEMORY_MAX_ENTRIES do table.remove(M.memory, 1) end
  end
  saveMemory()
  publishMemory()
  -- embed the entry so recall can score it locally without a per-memory API call
  local config = cfg()
  if config.apiKey ~= "" and noctalia.commandExists("curl") then
    embedTexts(config, { key .. "\n" .. content }, function(ok, embs)
      if ok and type(embs) == "table" and type(embs[1]) == "table" then
        entry.emb = embs[1]
        saveMemory()
      end
    end)
  end
  return true, nil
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
    if #c > 500 then c = c:sub(1, 500) .. "..." end
    table.insert(lines, "- " .. e.key .. ": " .. c)
  end
  if total > n then table.insert(lines, "... and " .. (total - n) .. " more (refine the query).") end
  return "REMEMBERED FACTS:\n" .. table.concat(lines, "\n")
end

-- ===== Archived conversations =====

local function conversationsPath()
  local dir = noctalia.pluginDataDir()
  if type(dir) ~= "string" or dir == "" then return nil end
  return dir .. "/conversations.json"
end

local function loadConversations()
  local path = conversationsPath()
  if not path then return end
  local raw = noctalia.readFile(path)
  if type(raw) ~= "string" or raw == "" then return end
  local ok, data = pcall(noctalia.json.decode, raw)
  if not ok or type(data) ~= "table" or type(data.items) ~= "table" then return end
  local items = {}
  for _, c in ipairs(data.items) do
    if type(c) == "table" and type(c.id) == "string" and type(c.title) == "string" and type(c.messages) == "table" then
      table.insert(items, {
        id = c.id,
        title = c.title,
        created_at = tonumber(c.created_at) or 0,
        model = type(c.model) == "string" and c.model or "",
        messages = c.messages,
      })
    end
  end
  M.conversations = items
end

local function saveConversations()
  local path = conversationsPath()
  if not path then return end
  local encoded = noctalia.json.encode({ version = 1, items = M.conversations })
  if type(encoded) ~= "string" then return end
  local ok, werr = noctalia.writeFile(path, encoded)
  if not ok then noctalia.log("esper: could not save conversations: " .. tostring(werr)) end
end

local function publishConversations()
  local list = {}
  for _, c in ipairs(M.conversations) do
    table.insert(list, { id = c.id, title = c.title, created_at = c.created_at, model = c.model, count = #c.messages })
  end
  table.sort(list, function(a, b) return a.created_at > b.created_at end)
  noctalia.state.set(PREFIX .. "conversations", list)
end

local function deepCopy(t)
  local enc = noctalia.json.encode(t)
  if type(enc) ~= "string" then return nil end
  local ok, dec = pcall(noctalia.json.decode, enc)
  if ok then return dec end
  return nil
end


local function archiveCurrent()
  if #M.conversation == 0 then return end
  if M.busy then cancel() end
  local title = "(untitled)"
  local firstUser, firstAsst = "", ""
  for _, m in ipairs(M.conversation) do
    if type(m) == "table" and m.notice ~= true and type(m.content) == "string" and m.content:match("%S") then
      if m.role == "user" and firstUser == "" then
        firstUser = m.content
        title = m.content:gsub("%s+", " "):sub(1, CONV_TITLE_MAX)
      elseif m.role == "assistant" and firstAsst == "" and not m.content:match("^%(") then
        firstAsst = m.content
      end
    end
  end
  local msgs = deepCopy(M.conversation) or {}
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
    existing.model = noctalia.state.get(PREFIX .. "model") or existing.model
    if existing.title == "(untitled)" and title ~= "(untitled)" then existing.title = title end
    retitle = existing.title == "(untitled)"
    archived = existing
  else
    archived = {
      id = string.format("%d-%d", os.time(), math.random(1000)),
      title = title,
      created_at = os.time(),
      model = noctalia.state.get(PREFIX .. "model") or "",
      messages = msgs,
    }
    table.insert(M.conversations, archived)
    retitle = true
  end
  while #M.conversations > CONV_MAX do table.remove(M.conversations, 1) end
  saveConversations()
  publishConversations()
  -- kick off a small one-shot completion to replace the raw-question title;
  -- on success the archived conversation's title is patched in the callback
  if firstUser ~= "" and retitle then generateTitle(archived, firstUser, firstAsst) end
  M.activeConvId = nil
  M.conversation = {}
  M.turns = 0
  M.streamBuf = ""
  M.reasoningBuf = ""
  M.streamTools = {}
  noctalia.state.set(PREFIX .. "messages", {})
  noctalia.state.set(PREFIX .. "stream", "")
  noctalia.state.set(PREFIX .. "reasoning", "")
  saveHistory()
  setStatus("idle")
end

local function loadConversation(id)
  for _, c in ipairs(M.conversations) do
    if c.id == id then
      if M.busy then cancel() end
      M.activeConvId = id -- archiving this later must update, not duplicate
      M.conversation = deepCopy(c.messages) or {}
      M.turns = 0
      M.streamBuf = ""
      M.reasoningBuf = ""
      M.streamTools = {}
      noctalia.state.set(PREFIX .. "reasoning", "")
      if c.model ~= "" then noctalia.state.set(PREFIX .. "model", c.model) end
      publishMessages()
      saveHistory()
      setStatus("idle")
      return true
    end
  end
  return false
end

local function deleteConversation(id)
  for i, c in ipairs(M.conversations) do
    if c.id == id then
      table.remove(M.conversations, i)
      if M.activeConvId == id then M.activeConvId = nil end
      saveConversations()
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
  if config.apiKey == "" or not noctalia.commandExists("curl") or #M.memory == 0 then return end
  local texts, idxs = {}, {}
  for i, e in ipairs(M.memory) do
    if type(e.emb) ~= "table" then
      texts[#texts + 1] = e.key .. "\n" .. e.content
      idxs[#texts] = i
    end
  end
  if #texts == 0 then return end
  backfilling = true
  embedTexts(config, texts, function(ok, embs)
    backfilling = false
    if not ok or type(embs) ~= "table" or #embs ~= #texts then return end
    for j, i in ipairs(idxs) do M.memory[i].emb = embs[j] end
    saveMemory()
    noctalia.log("esper: memory embeddings backfilled for " .. #texts .. " entries")
  end)
end

-- memory_recall with semantic matching: the query is embedded once and scored
-- against the persisted per-entry vectors (cosine); falls back to the keyword
-- matcher when there is no query, no API access, or no semantic hits above 0.75
local MEM_SIM_THRESHOLD = 0.75
local function memoryRecallSmart(query, cb)
  local q = type(query) == "string" and query:gsub("^%s+", ""):gsub("%s+$", "") or ""
  local config = cfg()
  if q == "" or #M.memory == 0 or config.apiKey == "" or not noctalia.commandExists("curl") then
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
    local scored = {}
    for _, e in ipairs(M.memory) do
      if type(e.emb) == "table" then
        local s = cosine(qEmb, e.emb)
        if s >= MEM_SIM_THRESHOLD then table.insert(scored, { e = e, s = s }) end
      end
    end
    if missing > 0 then backfillEmbeddings() end -- keep the vector store complete
    if #scored == 0 then
      cb(memoryRecall(query))
      return
    end
    table.sort(scored, function(a, b) return a.s > b.s end)
    local lines = {}
    local n = math.min(#scored, 20)
    for i = 1, n do
      local e = scored[i].e
      local c = tostring(e.content)
      if #c > 500 then c = c:sub(1, 500) .. "..." end
      table.insert(lines, "- " .. e.key .. ": " .. c .. "  (relevance " .. string.format("%.2f", scored[i].s) .. ")")
    end
    if #scored > n then table.insert(lines, "... and " .. (#scored - n) .. " more (refine the query).") end
    cb("REMEMBERED FACTS (semantic match for '" .. q:sub(1, 80) .. "'):\n" .. table.concat(lines, "\n"))
  end)
end


return {
  addMessage = addMessage,
  addNotice = addNotice,
  trimHistory = trimHistory,
  loadHistory = loadHistory,
  saveHistory = saveHistory,
  loadMemory = loadMemory,
  saveMemory = saveMemory,
  publishMemory = publishMemory,
  memoryDigest = memoryDigest,
  memorySave = memorySave,
  memoryForget = memoryForget,
  memoryRecall = memoryRecall,
  memoryRecallSmart = memoryRecallSmart,
  loadConversations = loadConversations,
  saveConversations = saveConversations,
  publishConversations = publishConversations,
  archiveCurrent = archiveCurrent,
  loadConversation = loadConversation,
  deleteConversation = deleteConversation,
  deepCopy = deepCopy,
}
end
