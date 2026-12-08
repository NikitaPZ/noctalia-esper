-- store.luau — shared persistent store + hybrid retrieval helpers.
-- Luau has no sqlite binding, so all DB access rides the daemon relay:
-- POST /store/run (PROTOCOL 12) opens the SAME db files (memory.db, search.db)
-- daemon-side with rusqlite - the engine moved into the daemon, the files did
-- not, so no data migration. Modules dump the rows into memory at startup and
-- write through per change, so lookups never spawn a process. Write payloads
-- are still written to the data dir by the caller, but only the bare file NAME
-- crosses the loopback; the daemon reads the file itself.
-- Factory: receives (noctalia, D); returns one table.
return function(noctalia, D)

-- ===== SQLite relay (daemon-owned since PROTOCOL 12) =====
-- modes (same contract the python3 bridge had):
--   dump   -> response body = one JSON row per line (order = optional ORDER BY col DESC)
--   sync   -> replace all rows from the JSON array in the payload file
--   import -> INSERT OR REPLACE the rows from the JSON array in the payload file
--   upsert -> INSERT OR REPLACE the single row object in the payload file
--   delete -> delete the row whose primary key == key
--   prune  -> delete rows older than ttl seconds (timeCol), keep newest cap rows
-- The first column is the primary key. A column named "emb" is special-cased
-- by the daemon: JSON-encoded on write, decoded on dump.
-- table/cols/timeCol come from module constants, never from user input; the
-- daemon validates every identifier before quoting it.

-- Handed over by service.probeDaemon on every rung that stashes or clears the
-- loopback endpoint (nil clears) - same contract as web.setDaemonTransport.
local port, token = nil, nil
local function setDaemonTransport(p, t)
  port = (type(p) == "string" and p ~= "") and p or nil
  token = (type(t) == "string" and t ~= "") and t or nil
end

local function relayReady()
  return port ~= nil and token ~= nil
end

local function dataDir()
  local dir = noctalia.pluginDataDir()
  if type(dir) ~= "string" or dir == "" then return nil end
  return dir
end

-- the store is usable exactly when the relay is (load-bearing policy: no
-- relay, no db - the caller's legacy-file path is the degraded read, not a
-- transport fallback)
local function canUseDb()
  return relayReady()
end

local function trackCall(...) return D.trackCall(...) end

-- run(dbFile, tableName, cols, mode, opts, cb); cb(body) on success (dump =
-- NDJSON), cb(nil) on failure
-- opts: { payload = path, order = col, ttl = seconds, cap = n, timeCol = col, key = string,
--   no_emb = bool (dump), keep_emb = bool (sync), query/k/threshold/embed_url/embed_model (recall/embed_missing) }
local function run(dbFile, tableName, cols, mode, opts, cb)
  if not dataDir() then if cb then cb(nil) end return end
  if not relayReady() then
    noctalia.log("esper: store gated: daemon not live (load-bearing)")
    if cb then cb(nil) end
    return
  end
  local o = opts or {}
  local payloadName = ""
  if type(o.payload) == "string" and o.payload ~= "" then
    payloadName = o.payload:match("[^/]+$") or ""
  end
  local body = noctalia.json.encode({
    db = dbFile,
    table = tableName,
    cols = cols,
    mode = mode,
    payload = payloadName,
    order = o.order or "",
    ttl = o.ttl or 0,
    cap = o.cap or 0,
    time_col = o.timeCol or "",
    key = o.key or "",
    -- PROTOCOL 19: vectors and their scoring stay daemon-side; the opts just
    -- select the behaviour (see the daemon's StoreReq for the contract)
    no_emb = o.no_emb == true,
    keep_emb = o.keep_emb == true,
    query = o.query or "",
    embed_url = o.embed_url or "",
    embed_model = o.embed_model or "",
    threshold = tonumber(o.threshold) or 0,
    k = tonumber(o.k) or 0,
  })
  if type(body) ~= "string" then if cb then cb(nil) end return end
  local url = D.defs.daemonStoreUrl(port)
  if not url then if cb then cb(nil) end return end
  -- watchdog: on this shell a refused loopback connect never reaches the
  -- callback, so this is the only failure path for a dead relay
  local rec
  -- the delivery stretch (hybrid scoring, format, the tool deliver) is where
  -- kills land; unguarded, a kill escapes and feeds the shell's auto-disable
  -- ("store.luau bare relay callbacks" - search/cache results died silently
  -- this way). Every cb invocation rides safe.delivery: pcall plus ONE retry
  -- with the budget disarmed; the retried chain ends in a once-per-call
  -- deliver (service done), so it cannot double-deliver.
  local function deliverStore(v)
    if cb then D.safe.delivery("store deliver", cb)(v) end
  end
  local function gone()
    if rec.resolved then return end
    rec.resolved = true
    noctalia.log("esper: store relay unreachable - failing call (load-bearing)")
    deliverStore(nil)
  end
  rec = trackCall("store", gone, 10)
  local ok = pcall(noctalia.http, {
    url = url,
    method = "POST",
    headers = { "Authorization: Bearer " .. tostring(token), "Content-Type: application/json" },
    body = body,
    timeout_ms = 12000,
  }, function(res)
    if rec.resolved then return end
    rec.resolved = true
    if type(res) ~= "table" or not res.ok or tonumber(res.status) ~= 200 then
      deliverStore(nil)
      return
    end
    deliverStore(type(res.body) == "string" and res.body or "")
  end)
  if not ok then
    rec.resolved = true
    deliverStore(nil)
  end
end

-- ===== hybrid retrieval: BM25 + dense, fused with reciprocal rank fusion =====
-- (TinyContext-style) dense cosine catches paraphrases, BM25 catches exact keys;
-- RRF merges both rankings so neither dominates. Shared by memory recall and
-- the web_search semantic cache.
local BM25_K1, BM25_B, RRF_K = 1.5, 0.75, 60

local function tokenize(s)
  local t = {}
  for w in tostring(s):lower():gmatch("[%w_]+") do t[#t + 1] = w end
  return t
end

-- BM25 score per doc (docs = array of token arrays), standard k1/b params
local function bm25Scores(query, docs)
  local qterms = tokenize(query)
  local n = #docs
  local df, docLen, docTfs = {}, {}, {}
  local avgdl = 0
  for i, toks in ipairs(docs) do
    docLen[i] = #toks
    avgdl = avgdl + docLen[i]
    local tf = {}
    for _, w in ipairs(toks) do tf[w] = (tf[w] or 0) + 1 end
    docTfs[i] = tf
    local seen = {}
    for _, w in ipairs(toks) do
      if not seen[w] then seen[w] = true df[w] = (df[w] or 0) + 1 end
    end
  end
  avgdl = n > 0 and avgdl / n or 1
  local scores = {}
  for i = 1, n do
    local s = 0.0
    for _, q in ipairs(qterms) do
      local d = df[q] or 0
      local tf = docTfs[i][q] or 0
      if d > 0 and tf > 0 then
        local idf = math.log(1 + (n - d + 0.5) / (d + 0.5))
        s = s + idf * (tf * (BM25_K1 + 1)) / (tf + BM25_K1 * (1 - BM25_B + BM25_B * docLen[i] / avgdl))
      end
    end
    scores[i] = s
  end
  return scores
end

-- reciprocal rank fusion over two rank maps (index -> 1-based rank); returns
-- { { i = index, s = score } } sorted best first
local function rrfFuse(rankA, rankB, n)
  local fused = {}
  for i = 1, n do
    local sc = 0.0
    if rankA[i] then sc = sc + 1 / (RRF_K + rankA[i]) end
    if rankB[i] then sc = sc + 1 / (RRF_K + rankB[i]) end
    if sc > 0 then table.insert(fused, { i = i, s = sc }) end
  end
  table.sort(fused, function(a, b) return a.s > b.s end)
  return fused
end

return {
  dataDir = dataDir,
  canUseDb = canUseDb,
  setDaemonTransport = setDaemonTransport,
  run = run,
  tokenize = tokenize,
  bm25Scores = bm25Scores,
  rrfFuse = rrfFuse,
}
end
