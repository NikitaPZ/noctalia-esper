-- store.luau — shared persistent store + hybrid retrieval helpers.
-- Luau has no sqlite binding, so all DB access goes through a python3 bridge
-- run via noctalia.runAsync, with JSON over argv/payload files (same pattern as
-- the voice-clone curl bridge). Modules dump the rows into memory at startup
-- and write through per change, so lookups never spawn a process.
-- Factory: receives (noctalia, D); D is unused beyond the convention, the
-- module only needs the noctalia API. Returns one table.
return function(noctalia, D)

-- ===== SQLite bridge =====
-- argv: mode db table cols payload order ttl cap timeCol key
-- modes:
--   dump   -> stdout = one JSON row per line (order = optional ORDER BY col DESC)
--   sync   -> replace all rows from the JSON array in payload
--   import -> INSERT OR REPLACE the rows from the JSON array in payload
--   upsert -> INSERT OR REPLACE the single row object in payload
--   delete -> delete the row whose primary key == key
--   prune  -> delete rows older than ttl seconds (timeCol), keep newest cap rows
-- The first column is the primary key. A column named "emb" is special-cased:
-- JSON-encoded on write, decoded on dump (persisted embedding vectors).
-- table/cols/timeCol come from module constants, never from user input.
local PY_BRIDGE = table.concat({
  "import json,sqlite3,sys,time",
  "mode,db,table,colstr=sys.argv[1],sys.argv[2],sys.argv[3],sys.argv[4]",
  "cols=colstr.split(',')",
  "payload,order,ttl,cap,timecol,key=sys.argv[5],sys.argv[6],int(sys.argv[7]),int(sys.argv[8]),sys.argv[9],sys.argv[10]",
  "con=sqlite3.connect(db)",
  "con.execute('CREATE TABLE IF NOT EXISTS \"%s\"(\"%s\" TEXT PRIMARY KEY,%s)'%(table,cols[0],','.join('\"%s\" TEXT'%c for c in cols[1:])))",
  "# CREATE TABLE IF NOT EXISTS cannot add a column to an existing table: migrate any missing column (table-agnostic; existing columns are never touched)",
  "existing={r[1] for r in con.execute('PRAGMA table_info(\"%s\")'%table)}",
  "for c in cols:",
  "  if c not in existing: con.execute('ALTER TABLE \"%s\" ADD COLUMN \"%s\" TEXT'%(table,c))",
  "con.commit()",
  "def val(v):",
  "  return json.dumps(v) if isinstance(v,(list,dict)) else v",
  "ph=','.join('?'*len(cols))",
  "if mode in ('sync','import','upsert'):",
  "  rows=[json.load(open(payload))] if mode=='upsert' else json.load(open(payload))",
  "  if mode=='sync': con.execute('DELETE FROM \"%s\"'%table)",
  "  for r in rows: con.execute('INSERT OR REPLACE INTO \"%s\" VALUES(%s)'%(table,ph),tuple(val(r.get(c)) for c in cols))",
  "  con.commit()",
  "elif mode=='delete':",
  "  con.execute('DELETE FROM \"%s\" WHERE \"%s\"=?'%(table,cols[0]),(key,))",
  "  con.commit()",
  "elif mode=='prune':",
  "  if timecol in cols and ttl>0: con.execute('DELETE FROM \"%s\" WHERE \"%s\"<?'%(table,timecol),(int(time.time())-ttl,))",
  "  if timecol in cols and cap>0: con.execute('DELETE FROM \"%s\" WHERE \"%s\" IN (SELECT \"%s\" FROM \"%s\" ORDER BY \"%s\" DESC LIMIT -1 OFFSET ?)'%(table,cols[0],cols[0],table,timecol),(cap,))",
  "  con.commit()",
  "q='SELECT %s FROM \"%s\"'%(','.join('\"%s\"'%c for c in cols),table)",
  "if order in cols: q+=' ORDER BY \"%s\" DESC'%order",
  "for r in con.execute(q):",
  "  d=dict(zip(cols,r))",
  "  if isinstance(d.get('emb'),str):",
  "    try: d['emb']=json.loads(d['emb'])",
  "    except Exception: pass",
  "  print(json.dumps(d))",
  "con.close()",
}, "\n")

local function dataDir()
  local dir = noctalia.pluginDataDir()
  if type(dir) ~= "string" or dir == "" then return nil end
  return dir
end

local function canUseDb()
  return noctalia.commandExists("python3")
end

-- run(dbFile, tableName, cols, mode, opts, cb); cb(stdout) on success, cb(nil) on failure
-- opts: { payload = path, order = col, ttl = seconds, cap = n, timeCol = col, key = string }
local function run(dbFile, tableName, cols, mode, opts, cb)
  local dir = dataDir()
  if not dir then if cb then cb(nil) end return end
  local o = opts or {}
  noctalia.runAsync({
    "python3", "-c", PY_BRIDGE,
    mode,
    dir .. "/" .. dbFile,
    tableName,
    table.concat(cols, ","),
    o.payload or "",
    o.order or "",
    tostring(o.ttl or 0),
    tostring(o.cap or 0),
    o.timeCol or "",
    o.key or "",
  }, function(r)
    if not cb then return end
    if r.timedOut or r.exitCode ~= 0 then cb(nil) return end
    cb(r.stdout or "")
  end, 15000)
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
  run = run,
  tokenize = tokenize,
  bm25Scores = bm25Scores,
  rrfFuse = rrfFuse,
}
end
