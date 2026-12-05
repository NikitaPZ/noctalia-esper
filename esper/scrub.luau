-- scrub.luau — the ONE secret-scrubbing library for the whole plugin.
-- Pure module (no noctalia, no D): required by web.luau (egress-side scrub of
-- untrusted text) and reached everywhere else through the D.scrubSecrets /
-- D.scrubAtRest forwarders, so every consumer — run_command output, fetched
-- pages, search results, MCP results, memory.db writes, history files — runs
-- the SAME patterns. New secret formats are added HERE, one class at a time,
-- with a corpus case per class in tests/run_tests.luau (that is the harness
-- that makes additions deliberate).
--
-- Two detection layers:
--   1. named prefix/structure patterns (SECRET_PATTERNS below) — the known
--      key formats, matched on the LOWERCASED text (patterns are written for
--      lowercase; byte length is preserved by string.lower, so match positions
--      splice back into the original-case text);
--   2. default-deny on SHAPE: any run of base64/url token characters that is
--      ENTROPY_MIN_LEN+ bytes long and has Shannon entropy >= ENTROPY_MIN_BITS
--      bits/byte is redacted too, which catches UNKNOWN key formats (the
--      threshold 4.5 catches base64/base64url secrets ~5.5+ while leaving
--      hex hashes (4.0) and ordinary URL paths alone).
--
-- Budget: both entry points only ever scan the first SCRUB_SCAN_MAX bytes of a
-- string (every consumer truncates what it keeps well below that), because
-- these run inside async callbacks with a ~25ms CPU budget. Measured on the
-- deployment machine: a full 32KB scan (14 patterns + entropy pass) is ~2ms.

-- only the first SCRUB_SCAN_MAX bytes are scanned (see header); consumers cap
-- what they keep below this, so nothing delivered can hide a secret past it
local SCRUB_SCAN_MAX = 32000

-- named pattern classes; patterns are written for the LOWERCASED input.
-- Add a class + a corpus case together, never a bare pattern.
local SECRET_PATTERNS = {
  { class = "private_key", pat = "begin [a-z ]*private key" },
  { class = "bearer", pat = "bearer%s+[%w%-%._~+/=]+" }, -- "Bearer <token>" of any shape
  { class = "openai", pat = "sk%-[%w%-]+" }, -- sk-..., sk-proj-..., sk-svc-... (the explicit two below stay for clarity)
  { class = "openai_proj", pat = "sk%-proj%-[%w%-]+" },
  { class = "openai_svc", pat = "sk%-svc%-[%w%-]+" },
  { class = "anthropic", pat = "sk%-ant%-[%w%-]+" },
  { class = "github", pat = "ghp_[%w]+" },
  { class = "github_oauth", pat = "gho_[%w]+" },
  { class = "github_fine", pat = "github_pat_[%w_]+" },
  { class = "gitlab", pat = "glpat%-[%w_%-]+" }, -- charset includes - and _
  { class = "aws", pat = "akia[%w]+" }, -- AWS access key id (the 40-char secret is caught by the entropy layer)
  { class = "slack", pat = "xox[baprs]%-[%w%-]+" },
  { class = "google", pat = "aiza[%w%-]+" },
  { class = "jwt", pat = "eyj[%w%-]+%.[%w%-]+%.[%w%-]+" },
}

-- default-deny on shape: token charset is base64 + url-safe extras (so a
-- standard-base64 secret is not split at '+'/'/'), min length and min
-- Shannon entropy (bits/byte) decide "secret-shaped"
local ENTROPY_TOKEN_PAT = "[%w%-%._~+/=]+"
local ENTROPY_MIN_LEN = 32
local ENTROPY_MIN_BITS = 4.5

-- Shannon entropy of a byte string, bits per byte. Pure so the corpus can pin
-- the threshold against real key shapes (base64 ~5.5+, hex = 4.0, repeats 0).
local function shannonEntropy(s)
  local n = #s
  if n == 0 then return 0 end
  local counts = {}
  for i = 1, n do
    local c = s:byte(i)
    counts[c] = (counts[c] or 0) + 1
  end
  local h = 0.0
  local log2 = math.log(2)
  for _, c in pairs(counts) do
    local p = c / n
    h = h - p * math.log(p) / log2
  end
  return h
end

-- collect every secret-shaped byte span of `head`: prefix patterns (matched on
-- the lowercased copy, positions preserved) plus entropy tokens (matched on
-- the ORIGINAL case - lowercasing would destroy the entropy signal). Returns
-- a sorted span list. Both passes are positional find loops, so the whole
-- scan stays linear (a gmatch + re-find per token would go quadratic on a
-- page dense with long tokens).
local function secretSpans(head)
  local lower = head:lower()
  local spans = {}
  for _, entry in ipairs(SECRET_PATTERNS) do
    local pos = 1
    while true do
      local a, b = lower:find(entry.pat, pos)
      if not a then break end
      table.insert(spans, { a, b })
      pos = b + 1
    end
  end
  local pos = 1
  while true do
    local a, b = head:find(ENTROPY_TOKEN_PAT, pos)
    if not a then break end
    if b - a + 1 >= ENTROPY_MIN_LEN and shannonEntropy(head:sub(a, b)) >= ENTROPY_MIN_BITS then
      table.insert(spans, { a, b })
    end
    pos = b + 1
  end
  if #spans == 0 then return spans end
  table.sort(spans, function(x, y)
    return x[1] < y[1] or (x[1] == y[1] and x[2] > y[2])
  end)
  return spans
end

local function looksLikeSecret(s)
  if type(s) ~= "string" then return false end
  local scan = s
  if #scan > SCRUB_SCAN_MAX then scan = scan:sub(1, SCRUB_SCAN_MAX) end
  local lower = scan:lower()
  for _, entry in ipairs(SECRET_PATTERNS) do
    if lower:find(entry.pat) then return true end
  end
  -- shape layer: any 32+ byte high-entropy token in the scan head
  local pos = 1
  while true do
    local a, b = scan:find(ENTROPY_TOKEN_PAT, pos)
    if not a then break end
    if b - a + 1 >= ENTROPY_MIN_LEN and shannonEntropy(scan:sub(a, b)) >= ENTROPY_MIN_BITS then
      return true
    end
    pos = b + 1
  end
  return false
end

-- replace every secret-shaped substring with "[redacted]". Patterns are written
-- for the lowercased input, so matches are located on a lowercased copy and
-- spliced back into the original (case of the surrounding text is preserved).
-- Matches are collected as byte ranges and merged (overlaps redact as one
-- span) instead of being rewritten in place, which keeps the scan linear per
-- pattern (rewriting one match at a time used to re-lowercase the whole string
-- per match and cost 22ms+ on a 300KB page, killing the delivering callback).
local function scrubSecrets(s)
  if type(s) ~= "string" or not looksLikeSecret(s) then return s end
  local head, tail = s, ""
  if #s > SCRUB_SCAN_MAX then head, tail = s:sub(1, SCRUB_SCAN_MAX), s:sub(SCRUB_SCAN_MAX + 1) end
  local spans = secretSpans(head)
  if #spans == 0 then return s end
  local out, cursor = {}, 1
  for _, span in ipairs(spans) do
    if span[2] >= cursor then
      if span[1] > cursor then table.insert(out, head:sub(cursor, span[1] - 1)) end
      table.insert(out, "[redacted]")
      cursor = span[2] + 1
    end
  end
  table.insert(out, head:sub(cursor))
  return table.concat(out) .. tail
end

-- memoized scrubSecrets for the AT-REST write paths (history files, memory.db
-- payloads, search cache rows). Weak keys on the source string: the memo lives
-- exactly as long as the string is referenced by a live message/entry, and a
-- changed string is a different key, so a stale copy can never be served.
-- This is what keeps a per-tick saveHistory from re-scanning a whole history
-- (measured ~30ms for a 40x12KB history - over the 25ms callback budget)
-- while still running the scrubber over everything that hits disk.
local scrubMemo = setmetatable({}, { __mode = "k" })
local function scrubAtRest(s)
  if type(s) ~= "string" then return s end
  local hit = scrubMemo[s]
  if hit ~= nil then return hit end
  local out = scrubSecrets(s)
  scrubMemo[s] = out
  return out
end

-- mark a string as already scrubbed WITHOUT scanning it (memo entry s -> s).
-- Only legal for content read back from a file this plugin itself wrote
-- through scrubAtRest (history.json, conversations/<id>.json): re-scanning
-- trusted disk content inside a budget-limited callback is what used to blow
-- the ~25ms budget (a whole-history re-scan is ~30ms), so loaders mark their
-- decoded strings instead and the first save after a boot is memo hits only.
local function markScrubbed(s)
  if type(s) ~= "string" then return end
  scrubMemo[s] = s
end

return {
  SCRUB_SCAN_MAX = SCRUB_SCAN_MAX,
  SECRET_PATTERNS = SECRET_PATTERNS,
  ENTROPY_TOKEN_PAT = ENTROPY_TOKEN_PAT,
  ENTROPY_MIN_LEN = ENTROPY_MIN_LEN,
  ENTROPY_MIN_BITS = ENTROPY_MIN_BITS,
  shannonEntropy = shannonEntropy,
  looksLikeSecret = looksLikeSecret,
  scrubSecrets = scrubSecrets,
  scrubAtRest = scrubAtRest,
  markScrubbed = markScrubbed,
}
