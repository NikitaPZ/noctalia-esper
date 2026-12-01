-- tools.luau — module for the esper service entry. Factory: receives the
-- noctalia API and the shared D table (D.M/D.PREFIX/D.defs are set before
-- require; D.<fn> forwarders resolve at call time). Returns one table.
return function(noctalia, D)
local M = D.M
local defs = D.defs
-- write_file/edit_file namespace + read-only search namespace
local fileWrite = { MAX_BYTES = defs.WRITE_MAX_BYTES, EDIT_MAX_BYTES = defs.EDIT_MAX_BYTES, WORKSPACE_DEFAULT = defs.WORKSPACE_DEFAULT }
local fileTools = {}
-- limits shared with the other modules live in defs.luau (single source of truth)
local LIST_DIR_MAX_ENTRIES = defs.LIST_DIR_MAX_ENTRIES
local READ_FILE_MAX_BYTES = defs.READ_FILE_MAX_BYTES
local SEARCH_QUERY_MAX = defs.SEARCH_QUERY_MAX
local SYS_CMD_TIMEOUT_MS = defs.SYS_CMD_TIMEOUT_MS
local truncUtf8 = defs.truncUtf8
local function cfg(...) return D.cfg(...) end
local function setCurrentTool(...) return D.setCurrentTool(...) end
local function addMessage(...) return D.addMessage(...) end
local function chatPass(...) return D.chatPass(...) end
local function scrubSecrets(...) return D.scrubSecrets(...) end
local function pushProposal(...) return D.pushProposal(...) end

-- ===== run_command: shell tool with hard blocklist + panel approval =====
-- Safety model: hard-blocked commands NEVER run (no approval can override);
-- read-only allowlisted commands run immediately; everything else is proposed
-- to the user in the panel (esper.tool_proposal) and only runs on approval.
local RUN_CMD_MAX = 500
local RUN_OUTPUT_MAX = 8000
local RUN_TIMEOUT_MS = 30000
-- framing caps applied INSIDE the spawned wrapper (see runShellCmd below): the
-- async callback only ever parses this much, never the raw command output
local RUN_STDOUT_CAP = 8500 -- head -c cap for stdout inside the wrapper
local RUN_STDERR_CAP = 600 -- head -c cap for stderr inside the wrapper
local RUN_STDERR_SENTINEL = "ESPER_STDERR_SENTINEL_9f2a1c" -- improbable constant; emitted once on its own line

-- Hard blocklists for run_command. The shell section of PROMPT_SECTIONS in
-- esper/defs.luau hand-copies these as prose for the model - change both in
-- the same commit.
local BLOCKED_CMDS = {
  sudo = true, su = true, doas = true, pkexec = true,
  shutdown = true, reboot = true, poweroff = true, halt = true,
  systemctl = true, service = true, init = true,
  iptables = true, nft = true, ufw = true,
  passwd = true, useradd = true, userdel = true, usermod = true, visudo = true,
  dd = true, shred = true, wipefs = true,
}
-- plain substrings (lowercased cmd), checked with plain find: NEVER run, even with approval
local BLOCKED_PLAIN = {
  "/dev/sd", "/dev/nvme", "/dev/vd", "/dev/mmcblk", "of=/dev/", ":(){", "kill -9 -1", "--in-place",
}
-- Lua patterns matched against the lowercased command string
local BLOCKED_PATTERNS = {
  "chmod%s+%-[%w]*r", "chown%s+%-[%w]*r", -- recursive permission changes
  "|%s*sh%s*$", "|%s*bash", "curl[^|]*|%s*sh", "wget[^|]*|%s*sh", -- pipe-to-shell / download-and-run
  ">%s*/etc", ">>%s*/etc", ">%s*/usr", ">%s*/boot", ">%s*/sys", ">%s*/dev", -- redirect into system paths
  "sed%s+%-[%w]*i", -- sed -i in-place edit of arbitrary files
}
-- rm whose target is a system/root path
local function rmTargetBlocked(lower)
  local target = lower:match("rm%s+.-%s+(%S+)") or lower:match("rm%s+(%S+)")
  if type(target) ~= "string" then return false end
  return target == "/" or target == "~" or target:sub(1, 2) == "~/" or target == "$home" or target:sub(1, 6) == "$home/"
    or target:sub(1, 4) == "/etc" or target:sub(1, 4) == "/usr" or target:sub(1, 5) == "/boot"
    or target:sub(1, 4) == "/sys" or target:sub(1, 4) == "/dev" or target:sub(1, 5) == "/home"
end
-- sensitive path fragments: read_file/list_dir refuse them, and run_command
-- demotes any command mentioning them to "approval" (auto-run never touches them)
local SENSITIVE_PATH_PARTS = {
  ".ssh", ".gnupg", ".pki", ".aws", ".kube", ".netrc", ".git-credentials",
  "id_rsa", "id_ed25519", ".env", "secret", "credential", "password", "token",
  ".mozilla", "chrome", "chromium",
}
-- network clients and interpreters: as the FIRST word they only ever get
-- "approval" (curl/wget included - no exceptions); as a PIPE TARGET they are a
-- hard block, because data could flow out or smuggled code could run
local NET_EXEC = {
  sh = true, bash = true, zsh = true, dash = true, ksh = true, fish = true,
  curl = true, wget = true, aria2c = true, nc = true, ncat = true, socat = true,
  telnet = true, ssh = true, scp = true, sftp = true, ftp = true, rsync = true, mosh = true,
  python = true, python3 = true, perl = true, ruby = true, php = true, node = true, deno = true, bun = true,
}
-- the only commands allowed after a "|" in an auto-run command (read-only filters)
local PIPE_FILTER_OK = {
  grep = true, rg = true, sed = true, sort = true, uniq = true, cut = true, tr = true,
  wc = true, head = true, tail = true, jq = true, less = true, more = true, column = true,
  nl = true, tac = true, rev = true, fmt = true,
}
-- read-only git subcommands auto-run; any other git invocation needs approval
local GIT_RO = {
  status = true, log = true, diff = true, show = true, ["rev-parse"] = true,
  describe = true, ["ls-files"] = true, blame = true, shortlog = true, ["ls-remote"] = true,
}
-- first word of the command; these run WITHOUT approval. Strictly read-only and
-- local: any redirect, substitution, sensitive path or non-filter pipe demotes
-- the whole command to "approval". ip/journalctl/date/printenv are further
-- gated inside segVerdict (mutating forms / bare printenv only get "approval").
local SAFE_CMDS = {
  ls = true, ll = true, cat = true, head = true, tail = true, grep = true, rg = true,
  find = true, du = true, df = true, free = true, ps = true, uptime = true, uname = true,
  which = true, whereis = true, file = true, stat = true, wc = true, sort = true, uniq = true,
  cut = true, tr = true, journalctl = true, dmesg = true, lsusb = true, lspci = true,
  ip = true, ss = true, date = true, whoami = true, id = true,
  echo = true, printenv = true, -- reading env vars is how you answer "which desktop/session" etc.
}

local function segName(seg)
  local w = seg:match("^%s*([%w%.%-%_~/]+)") or ""
  return (w:match("([^/]+)$") or w):lower()
end

-- verdict for one command segment (may contain single pipes, no ; && ||)
local function segVerdict(cmd)
  -- split on pipes, but not on '|' inside quotes (grep -E 'a|b' etc.)
  local parts = {}
  local cur, quote = {}, nil
  for i = 1, #cmd do
    local ch = cmd:sub(i, i)
    if quote then
      cur[#cur + 1] = ch
      if ch == quote then quote = nil end
    elseif ch == "'" or ch == '"' then
      quote = ch
      cur[#cur + 1] = ch
    elseif ch == "|" then
      parts[#parts + 1] = table.concat(cur)
      cur = {}
    else
      cur[#cur + 1] = ch
    end
  end
  parts[#parts + 1] = table.concat(cur)
  for i = 2, #parts do
    local name = segName(parts[i])
    -- pipe into network/interpreter (or a blocklisted system command like sudo):
    -- hard block
    if NET_EXEC[name] or BLOCKED_CMDS[name] then
      return "blocked", "piping into '" .. name .. "' (network client/interpreter/blocklisted command) is hard-blocked"
    end
    if not PIPE_FILTER_OK[name] then return "approval" end
  end
  -- file-writing modes of otherwise-allowlisted commands demote to approval:
  -- find -fprint/-fls FILE, sort -o FILE, and sed 'w FILE' scripts all write
  -- files even though find/sort/sed are in the auto-run sets. Conservative
  -- over-matching is fine here - the wrong direction is only a demotion.
  for _, part in ipairs(parts) do
    local pl = part:lower()
    local pname = segName(part)
    if pl:find("-fprint", 1, true) or pl:find("-fls", 1, true) then return "approval" end
    if pname == "sort" and pl:find("%-o") then return "approval" end
    if pname == "sed" and (pl:find("%f[%w%-]w%s") or pl:find("w/", 1, true)) then return "approval" end
    if pname == "journalctl" and (pl:find("vacuum", 1, true) or pl:find("rotate", 1, true)) then
      return "approval" -- --vacuum-* and --rotate permanently delete journal files
    end
    if pname == "date" and (pl:find("%-%a*s") or pl:find("%-%-set")) then
      return "approval" -- date -s / --set mutates the system clock
    end
  end
  local name = segName(parts[1] or "")
  if BLOCKED_CMDS[name] then return "blocked", "'" .. name .. "' is on the hard blocklist (system-destructive)" end
  if name:match("^mkfs") then return "blocked", "mkfs is hard-blocked" end
  if name == "git" then
    local sub = (parts[1]:match("^%s*git%s+([%w%-]+)") or ""):lower()
    local rest = parts[1]:match("^%s*git%s+[%w%-]+%s+(.*)$") or ""
    -- these two mutate with flags: only their listing forms auto-run
    if sub == "remote" then return rest:match("^%-v") and "ok" or "approval" end
    if sub == "tag" then return (rest == "" or rest:match("^%-l")) and "ok" or "approval" end
    if GIT_RO[sub] then return "ok" end
    return "approval"
  end
  if name == "ip" then
    -- ip is NOT read-only (link set/addr flush/route add mutate system state):
    -- only inspection subcommands auto-run; everything else needs approval.
    -- prefix match: "ip a" == "ip addr"; global flags ("ip -c a") are skipped
    local rest = parts[1]:match("^%s*ip%s+(.*)$") or ""
    local sub = ""
    for tok in rest:gmatch("%S+") do
      if tok:sub(1, 1) ~= "-" then sub = tok:lower() break end
    end
    local RO = { a = true, addr = true, l = true, link = true, r = true, route = true,
      n = true, neigh = true, rule = true, tunnel = true, help = true }
    -- resolve the abbreviation to its full form before the lookup
    local full = sub
    for k in pairs(RO) do
      if #k > 1 and sub ~= "" and k:sub(1, #sub) == sub then full = k end
    end
    -- double guard: read-only subcommand AND no mutation verb anywhere in the
    -- args; over-matching must only ever demote, never promote. (Lua patterns
    -- have no alternation, so the verbs are checked one by one.) On success
    -- fall through so the redirect check + SAFE_CMDS below still apply.
    local MUT_VERBS = { "set", "add", "del", "change", "replace", "flush", "drop" }
    local mutation = false
    for _, v in ipairs(MUT_VERBS) do
      if rest:match("%f[%w]" .. v .. "%f[%W]") then mutation = true break end
    end
    if not (RO[full] and not mutation) then
      return "approval"
    end
  end
  if name == "printenv" and not parts[1]:match("^%s*printenv%s+%S") then
    return "approval" -- bare printenv dumps the whole environment (secrets included) into the chat
  end
  -- any redirect means the command reads/writes a file beyond stdout: never
  -- auto-run (the benign /dev/null sink is masked out first)
  local redir = cmd:lower():gsub("%d?%s*>%s*/dev/null", "DNULL"):gsub("<%s*/dev/null", "DNULL")
  if redir:find(">", 1, true) or redir:find("<", 1, true) then return "approval" end
  if SAFE_CMDS[name] then return "ok" end
  return "approval"
end

-- verdict for one chain segment: split on "||" (a chain separator, not a pipe;
-- quote-aware so '||' inside quotes is left alone) and take the worst verdict
local function singleVerdict(cmd)
  local segs, cur, quote = {}, {}, nil
  local i = 1
  while i <= #cmd do
    local ch = cmd:sub(i, i)
    if quote then
      cur[#cur + 1] = ch
      if ch == quote then quote = nil end
      i = i + 1
    elseif ch == "'" or ch == '"' then
      quote = ch
      cur[#cur + 1] = ch
      i = i + 1
    elseif ch == "|" and cmd:sub(i + 1, i + 1) == "|" then
      segs[#segs + 1] = table.concat(cur)
      cur = {}
      i = i + 2
    else
      cur[#cur + 1] = ch
      i = i + 1
    end
  end
  segs[#segs + 1] = table.concat(cur)
  local worst = "ok"
  for _, s in ipairs(segs) do
    local v, reason = segVerdict(s)
    if v == "blocked" then return "blocked", reason end
    if v == "approval" then worst = "approval" end
  end
  return worst
end

-- returns "blocked" | "ok" | "approval", plus a human-readable reason when blocked
local function validateRunCmd(cmd)
  if type(cmd) ~= "string" then return "blocked", "not a string" end
  cmd = cmd:gsub("^%s+", ""):gsub("%s+$", "")
  if cmd == "" then return "blocked", "empty command" end
  if #cmd > RUN_CMD_MAX then return "blocked", "command too long (max " .. RUN_CMD_MAX .. " chars)" end
  local lower = cmd:lower()
  -- mask the benign /dev/null redirect sink so idiomatic `2>/dev/null` is not
  -- mistaken for a redirect into a real device node
  local masked = lower:gsub("/dev/null", "DNULL")
  for _, pat in ipairs(BLOCKED_PLAIN) do
    if masked:find(pat, 1, true) then return "blocked", "contains hard-blocked fragment '" .. pat .. "'" end
  end
  for _, pat in ipairs(BLOCKED_PATTERNS) do
    if masked:find(pat) then return "blocked", "matches a hard-blocked pattern (pipe-to-shell, redirect into /etc|/usr|/boot|/sys|/dev, sed -i, recursive chmod/chown)" end
  end
  if rmTargetBlocked(lower) then return "blocked", "rm of a system/root path" end
  -- destructive find flags; xargs feeding rm
  if lower:find("-delete", 1, true) or lower:find("-exec", 1, true) then return "blocked", "destructive find flags (-delete/-exec)" end
  if lower:find("xargs", 1, true) and lower:match("%f[%w]rm%f[%W]") then return "blocked", "xargs feeding rm" end
  -- auto-run must never touch sensitive paths, and command/process
  -- substitution can smuggle anything: both DEMOTE to approval (but a hard
  -- block found in any segment still wins)
  local demote = false
  for _, part in ipairs(SENSITIVE_PATH_PARTS) do
    if lower:find(part, 1, true) then demote = true end
  end
  if lower:find("$(", 1, true) or lower:find("`", 1, true) or lower:find("<(", 1, true) then demote = true end
  -- bare $VAR expansion: sh -c inlines env values into the command line and
  -- its output (possibly secrets), so it never auto-runs
  if lower:find("%$[%w_]+") then demote = true end
  -- validate every segment of ; / && / || chains; worst verdict wins
  local worst = "ok"
  for seg in cmd:gmatch("[^;&\n]+") do
    local v, reason = singleVerdict(seg)
    if v == "blocked" then return "blocked", reason end
    if v == "approval" then worst = "approval" end
  end
  if demote then return "approval" end
  return worst
end

-- ===== run_command execution: capped + framed in the spawned process =====
-- The async callback has a ~25ms CPU budget (same doctrine as web.luau's
-- body-to-file pattern): capping/scrubbing a multi-hundred-KB raw stdout inside
-- the callback blew that budget, killed the callback, and wedged the tool
-- round. So the wrapper below redirects the user command's output to temp
-- files and emits one small framed payload instead:
--   ESPER_META exit=<code> outbytes=<n> errbytes=<n>\n
--   <first RUN_STDOUT_CAP bytes of stdout>\n<RUN_STDERR_SENTINEL>\n<first RUN_STDERR_CAP bytes of stderr>

-- embed a string as a single-quoted sh word: ' -> '\'' (the only byte that
-- cannot appear inside single quotes). Round-trips any command exactly,
-- including quotes, $, backticks and newlines (approval-tier commands can
-- contain substitutions after the user approves - never assume a sanitized
-- string). Pure; exported for the test runner.
local function shellQuote(s)
  return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

-- meta header of the framed payload (pure; exported for the test runner):
-- "ESPER_META exit=<code> outbytes=<n> errbytes=<n>" -> code, outBytes, errBytes
-- Adversarial/missing fields yield nils, never an error.
local function parseRunMeta(header)
  if type(header) ~= "string" or not header:find("^ESPER_META ") then return nil, nil, nil end
  return tonumber(header:match("exit=(%d+)")),
    tonumber(header:match("outbytes=(%d+)")),
    tonumber(header:match("errbytes=(%d+)"))
end

-- split a framed wrapper payload into out, err, exitCode, outBytes, errBytes
-- (pure; exported for the test runner). The wrapper emits the sentinel exactly
-- once as a full line, so the split anchors on "\n<sentinel>\n": a fake-looking
-- sentinel inside user output cannot split the payload early. A payload
-- without the sentinel (host-truncated stdout, wrapper died) keeps everything
-- after the header line as stdout.
local function parseRunOutput(payload)
  if type(payload) ~= "string" then return "", "", nil, nil, nil end
  local header, rest = payload:match("^(.-)\n(.*)$")
  if header == nil then header, rest = "", payload end
  local exitCode, outBytes, errBytes = parseRunMeta(header)
  local out, err = rest, ""
  local spos = rest:find("\n" .. RUN_STDERR_SENTINEL .. "\n", 1, true)
  if spos then
    out = rest:sub(1, spos - 1)
    err = rest:sub(spos + #RUN_STDERR_SENTINEL + 2)
  end
  return out, err, exitCode, outBytes, errBytes
end

-- the wrapper script, run as ONE `sh -c <wrapper>` (pure string builder;
-- exported for the test runner). The user command runs in the background and
-- the wrapper waits on it, so the real exit code is captured (no pipeline in
-- front of it) and a trap can forward TERM/INT to the child: a host timeout
-- kill (RUN_TIMEOUT_MS) must not orphan the user command. Temp files are
-- removed on every path that reaches the last line, and by the trap itself
-- when the wrapper is killed (SIGKILL-proofing is the startup sweep's job).
local function buildRunWrapper(cmd, dir)
  return table.concat({
    "d=" .. shellQuote(dir),
    'out="$d"/esper-run-$$.out.tmp',
    'err="$d"/esper-run-$$.err.tmp',
    "sh -c " .. shellQuote(cmd) .. ' >"$out" 2>"$err" &',
    "child=$!",
    "trap 'kill \"$child\" 2>/dev/null; rm -f \"$out\" \"$err\"' TERM INT",
    'wait "$child"',
    "code=$?",
    "trap - TERM INT",
    'printf "ESPER_META exit=%s outbytes=%s errbytes=%s\\n" "$code" "$(wc -c <"$out")" "$(wc -c <"$err")"',
    'head -c ' .. RUN_STDOUT_CAP .. ' "$out"',
    'printf "\\n' .. RUN_STDERR_SENTINEL .. '\\n"',
    'head -c ' .. RUN_STDERR_CAP .. ' "$err"',
    'rm -f "$out" "$err"',
  }, "\n")
end

local function runShellCmd(cmd, done)
  -- temp files prefer the plugin data dir (swept on startup), fallback /tmp
  local dir = noctalia.pluginDataDir()
  if type(dir) ~= "string" or dir == "" then dir = "/tmp" end
  noctalia.runAsync({ "sh", "-c", buildRunWrapper(cmd, dir) }, function(res)
    -- the callback only ever handles the bounded framed payload (~9KB max)
    local out, err, metaExit, outBytes, errBytes = parseRunOutput(res.stdout)
    local stdoutCut = res.stdoutTruncated == true
    if outBytes ~= nil and outBytes > RUN_STDOUT_CAP then stdoutCut = true end
    -- final belt on the already-capped string (cheap at ~8.5KB): the marker is
    -- appended after the cap so both truncation markers stay visible
    if #out > RUN_OUTPUT_MAX then out = truncUtf8(out, RUN_OUTPUT_MAX) .. "\n[output truncated]" end
    if stdoutCut then out = out .. "\n[stdout truncated]" end
    -- printenv / `echo $TOKEN` etc. can print credentials: scrub secret-shaped
    -- substrings before the output enters the conversation (and the chat API)
    out = scrubSecrets(out)
    if err == "" then err = tostring(res.stderr or "") end -- the wrapper's own stderr (spawn failures)
    local e = truncUtf8(tostring(err):gsub("%s+", " "), 400)
    if errBytes ~= nil and errBytes > RUN_STDERR_CAP then e = e .. " [stderr truncated]" end
    local code = res.timedOut and "TIMEOUT" or tostring(metaExit or res.exitCode)
    done(string.format("$ %s\nexit=%s\n%s%s", truncUtf8(cmd, 200), code, out, (e ~= "" and ("\nstderr: " .. e)) or ""))
  end, RUN_TIMEOUT_MS)
end

-- ===== Read-only system access =====

local function normalizeToolPath(p)
  if type(p) ~= "string" or p == "" then return nil, "empty path" end
  local home = noctalia.getenv("HOME") or ""
  if p:sub(1, 2) == "~/" then p = home .. p:sub(2) end
  if p:sub(1, 1) ~= "/" then return nil, "path must be absolute or start with ~/" end
  if p:find("..", 1, true) then return nil, "path must not contain '..'" end
  local lower = p:lower()
  for _, part in ipairs(SENSITIVE_PATH_PARTS) do
    if lower:find(part, 1, true) then return nil, "refused: path looks sensitive (" .. part .. ")" end
  end
  if home ~= "" and (p == home or p:sub(1, #home + 1) == home .. "/") then return p end
  if p == "/etc" or p:sub(1, 5) == "/etc/" then return p end
  return nil, "refused: only paths under the home directory or /etc are allowed"
end

-- resolved absolute workspace dir (the write_file auto-run zone), or "" if the
-- configured value is unusable (then nothing auto-runs)
function fileWrite.workspaceDir()
  local w = cfg().workspaceDir
  if type(w) ~= "string" or w == "" then w = fileWrite.WORKSPACE_DEFAULT end
  local home = noctalia.getenv("HOME") or ""
  if w:sub(1, 2) == "~/" then w = home .. w:sub(2) end
  w = w:gsub("/+$", "")
  -- the auto-run zone must be a strict subdir of home: no "..", no /etc, no
  -- sensitive fragments, and not home itself (that would auto-run everything)
  if home == "" or w == home or w:sub(1, #home + 1) ~= home .. "/" then return "" end
  if w:find("..", 1, true) then return "" end
  local lower = w:lower()
  for _, part in ipairs(SENSITIVE_PATH_PARTS) do
    if lower:find(part, 1, true) then return "" end
  end
  return w
end

-- write_file path rules. Returns (path, nil, zone) with zone "workspace"
-- (auto-run) or "home" (panel approval), or (nil, err).
-- /etc and anything outside home is refused - same spirit as the run_command
-- redirect blocklist; sensitive fragments are refused in every zone.
function fileWrite.normalizePath(p)
  if type(p) ~= "string" or p == "" then return nil, "empty path" end
  local home = noctalia.getenv("HOME") or ""
  if p:sub(1, 2) == "~/" then p = home .. p:sub(2) end
  if p:sub(1, 1) ~= "/" then return nil, "path must be absolute or start with ~/" end
  if p:find("..", 1, true) then return nil, "path must not contain '..'" end
  local lower = p:lower()
  for _, part in ipairs(SENSITIVE_PATH_PARTS) do
    if lower:find(part, 1, true) then return nil, "refused: path looks sensitive (" .. part .. ")" end
  end
  local ws = fileWrite.workspaceDir()
  if ws ~= "" and p:sub(1, #ws + 1) == ws .. "/" then return p, nil, "workspace" end
  if home ~= "" and p ~= home and p:sub(1, #home + 1) == home .. "/" then return p, nil, "home" end
  return nil, "refused: writes are only allowed under the home directory (the workspace " .. (ws ~= "" and ws or fileWrite.WORKSPACE_DEFAULT) .. " auto-runs; /etc is never writable)"
end

local function toolListDir(path, deliver)
  local norm, err = normalizeToolPath(path)
  if not norm then deliver("LIST DIR FAILED: " .. tostring(err)) return end
  noctalia.runAsync({ "ls", "-1", "--", norm }, function(res)
    if res.exitCode ~= 0 then
      deliver("LIST DIR FAILED: " .. norm .. " (" .. truncUtf8(tostring(res.stderr or ""):gsub("%s+", " "), 120) .. ")")
      return
    end
    local entries = {}
    for line in ((res.stdout or "") .. "\n"):gmatch("(.-)\n") do
      if line ~= "" then table.insert(entries, line) end
    end
    table.sort(entries)
    local shown = math.min(#entries, LIST_DIR_MAX_ENTRIES)
    local text = table.concat(entries, "\n", 1, shown)
    if #entries > shown then text = text .. "\n... (" .. (#entries - shown) .. " more)" end
    deliver("DIR " .. norm .. " (" .. #entries .. " entries):\n" .. text)
  end, SYS_CMD_TIMEOUT_MS)
end

local function toolReadFile(path, deliver)
  local norm, err = normalizeToolPath(path)
  if not norm then deliver("READ FILE FAILED: " .. tostring(err)) return end
  local raw = noctalia.readFile(norm)
  if type(raw) ~= "string" then
    deliver("READ FILE FAILED: cannot read " .. norm .. " (missing or not a readable file).")
    return
  end
  if #raw > READ_FILE_MAX_BYTES then raw = truncUtf8(raw, READ_FILE_MAX_BYTES) .. "\n...[truncated]" end
  deliver("FILE " .. norm .. ":\n" .. raw)
end

-- ===== write_file: workspace auto-runs, other home paths need panel approval =====

function fileWrite.perform(path, content, deliver, label)
  local dir = path:match("^(.*)/[^/]+$") or ""
  noctalia.runAsync({ "mkdir", "-p", "--", dir }, function(res)
    if res.exitCode ~= 0 then
      deliver("WRITE FILE FAILED: cannot create directory " .. dir .. " (" .. truncUtf8(tostring(res.stderr or ""):gsub("%s+", " "), 120) .. ")")
      return
    end
    local ok, werr = noctalia.writeFile(path, content)
    if ok then
      noctalia.log("esper: " .. (label or "write_file") .. ": " .. path .. " (" .. #content .. " bytes)")
      deliver((label == "edit_file" and "EDITED " or "WROTE ") .. path .. " (" .. #content .. " bytes)")
    else
      deliver("WRITE FILE FAILED: " .. path .. " (" .. truncUtf8(tostring(werr), 160) .. ")")
    end
  end, SYS_CMD_TIMEOUT_MS)
end

-- replace the unique occurrence of `search` with `replace`; deliver(result)
function fileWrite.performEdit(path, search, replace, deliver)
  if type(search) ~= "string" or search == "" then
    deliver("EDIT FILE FAILED: search text must be a non-empty string.")
    return
  end
  local raw = noctalia.readFile(path)
  if type(raw) ~= "string" then
    deliver("EDIT FILE FAILED: cannot read " .. path .. " (missing or not a readable file).")
    return
  end
  if #raw > fileWrite.EDIT_MAX_BYTES then
    deliver("EDIT FILE FAILED: " .. path .. " is too large to edit (max " .. fileWrite.EDIT_MAX_BYTES .. " bytes).")
    return
  end
  local first, count, i = nil, 0, 1
  while true do
    local s = raw:find(search, i, true)
    if not s then break end
    count = count + 1
    if not first then first = s end
    i = s + #search
  end
  if count == 0 then
    deliver("EDIT FILE FAILED: search text not found in " .. path)
    return
  end
  if count > 1 then
    deliver("EDIT FILE FAILED: search text matches " .. count .. " times in " .. path .. " - make it more specific so it matches exactly once.")
    return
  end
  local new = raw:sub(1, first - 1) .. replace .. raw:sub(first + #search)
  fileWrite.perform(path, new, deliver, "edit_file")
end

-- edit_file tool entry: same zones as write_file (workspace auto-runs, other
-- home paths need approval), but the target must already exist
function fileWrite.edit(args, tc, done)
  local search, replace = args.search, args.replace
  if type(args.path) ~= "string" or args.path == "" then
    done(tc, "Error: edit_file needs a non-empty path string.")
    return
  end
  if type(search) ~= "string" or search == "" then
    done(tc, "Error: edit_file needs a non-empty search string.")
    return
  end
  if type(replace) ~= "string" then
    done(tc, "Error: edit_file needs a replace string (may be empty).")
    return
  end
  if #search > fileWrite.MAX_BYTES or #replace > fileWrite.MAX_BYTES then
    done(tc, "Error: edit_file search/replace too large (max " .. fileWrite.MAX_BYTES .. " bytes).")
    return
  end
  local norm, err, zone = fileWrite.normalizePath(args.path)
  if not norm then
    done(tc, "EDIT FILE REFUSED: " .. tostring(err))
    return
  end
  noctalia.runAsync({ "test", "-e", norm }, function(res)
    if res.exitCode ~= 0 then
      done(tc, "EDIT FILE REFUSED: " .. norm .. " does not exist (use write_file to create it).")
      return
    end
    if zone == "workspace" then
      setCurrentTool("edit_file: " .. norm)
      fileWrite.performEdit(norm, search, replace, function(o) done(tc, o) end)
    else
      setCurrentTool("edit_file (needs approval): " .. norm)
      local id = tostring(os.time()) .. "-" .. tostring(math.random(100000)) .. "-" .. tostring(tc.id)
      pushProposal({ id = id, kind = "edit", path = norm, search = search, replace = replace, tcId = tc.id })
      done(tc, "EDIT PENDING USER APPROVAL (banner at the bottom of the Esper panel): " .. norm .. "\nThis edit has NOT been applied and may never be. Never assume its outcome, do not retry or re-propose it. If you cannot answer without it, stop here and tell the user you are waiting for their decision in the panel.")
    end
  end, SYS_CMD_TIMEOUT_MS)
end

-- read-only content search (search_files): same path rules as list_dir/read_file
function fileTools.search(query, path, deliver)
  if type(query) ~= "string" or query == "" or #query > SEARCH_QUERY_MAX then
    deliver("Error: search_files needs a non-empty query string (max " .. SEARCH_QUERY_MAX .. " chars).")
    return
  end
  local norm, err = normalizeToolPath(type(path) == "string" and path ~= "" and path or "~/")
  if not norm then
    deliver("SEARCH REFUSED: " .. tostring(err))
    return
  end
  local argv
  if noctalia.commandExists("rg") then
    argv = { "rg", "-n", "--no-heading", "--color", "never", "-m", "10", "-e", query, "--", norm }
  else
    argv = { "grep", "-rn", "-m", "10", "-e", query, "--", norm }
  end
  noctalia.runAsync(argv, function(res)
    local out = tostring(res.stdout or "")
    local timedOut = res.timedOut == true
    if #out > 4000 then out = truncUtf8(out, 4000) .. "\n...[truncated]" end
    local errMsg = truncUtf8(tostring(res.stderr or ""):gsub("%s+", " "), 200)
    local head = "SEARCH " .. norm .. " for " .. truncUtf8(query, 80) .. (timedOut and " (timed out, partial results):" or ":")
    if out == "" and not timedOut then
      deliver(head .. " no matches" .. (errMsg ~= "" and (" (" .. errMsg .. ")") or ""))
    else
      deliver(head .. "\n" .. out .. (errMsg ~= "" and ("\nstderr: " .. errMsg) or ""))
    end
  end, SYS_CMD_TIMEOUT_MS)
end

-- args: { path, content, overwrite }; tc/done feed the tool result back to the model
function fileWrite.call(args, tc, done)
  local content = args.content
  if type(args.path) ~= "string" or args.path == "" then
    done(tc, "Error: write_file needs a non-empty path string.")
    return
  end
  if type(content) ~= "string" then
    done(tc, "Error: write_file needs a content string.")
    return
  end
  if #content > fileWrite.MAX_BYTES then
    done(tc, "Error: write_file content too large (max " .. fileWrite.MAX_BYTES .. " bytes).")
    return
  end
  local norm, err, zone = fileWrite.normalizePath(args.path)
  if not norm then
    done(tc, "WRITE FILE REFUSED: " .. tostring(err))
    return
  end
  local overwrite = args.overwrite == true
  noctalia.runAsync({ "test", "-e", norm }, function(res)
    if res.exitCode == 0 and not overwrite then
      done(tc, "WRITE FILE REFUSED: " .. norm .. " already exists and overwrite is not set. read_file it first if unsure, then call write_file again with overwrite=true.")
      return
    end
    if zone == "workspace" then
      setCurrentTool("write_file: " .. norm)
      fileWrite.perform(norm, content, function(o) done(tc, o) end)
    else
      setCurrentTool("write_file (needs approval): " .. norm)
      local id = tostring(os.time()) .. "-" .. tostring(math.random(100000)) .. "-" .. tostring(tc.id)
      pushProposal({ id = id, kind = "write", path = norm, content = content, overwrite = overwrite, tcId = tc.id })
      done(tc, "WRITE PENDING USER APPROVAL (banner at the bottom of the Esper panel): " .. norm .. " (" .. #content .. " bytes" .. (overwrite and ", overwrite" or "") .. ")\nThis write has NOT been applied and may never be. Never assume its outcome, do not retry or re-propose it. If you cannot answer without it, stop here and tell the user you are waiting for their decision in the panel.")
    end
  end, SYS_CMD_TIMEOUT_MS)
end

-- executes an approved write: re-validate the path and the overwrite guard
-- (same defense-in-depth as re-running validateRunCmd on run_command approval)
function fileWrite.approve(p)
  local isEdit = p.kind == "edit"
  local toolName = isEdit and "edit_file" or "write_file"
  local function refused(msg)
    addMessage("tool", msg, { tool_call_id = p.tcId, name = toolName })
    addMessage("user", "The approved file " .. (isEdit and "edit" or "write") .. " was refused on execution: " .. msg)
    if not M.busy then chatPass() end
  end
  local function feedBack(output, userText)
    addMessage("tool", output, { tool_call_id = p.tcId, name = toolName })
    addMessage("user", userText .. "\n\nResult:\n" .. truncUtf8(output, 2000))
    if not M.busy then chatPass() end
  end
  local norm, err = fileWrite.normalizePath(p.path)
  if not norm then
    refused((isEdit and "EDIT FILE REFUSED: " or "WRITE FILE REFUSED: ") .. tostring(err))
    return
  end
  noctalia.runAsync({ "test", "-e", norm }, function(res)
    local exists = res.exitCode == 0
    if isEdit then
      if not exists then
        refused("EDIT FILE REFUSED: " .. norm .. " no longer exists.")
        return
      end
      noctalia.log("esper: edit_file approved: " .. norm:sub(1, 120))
      fileWrite.performEdit(norm, p.search, p.replace, function(output)
        feedBack(output, "I approved and performed this file edit in the panel:\n" .. norm)
      end)
      return
    end
    if exists and not p.overwrite then
      refused("WRITE FILE REFUSED: " .. norm .. " already exists and overwrite was not set.")
      return
    end
    noctalia.log("esper: write_file approved: " .. norm:sub(1, 120))
    fileWrite.perform(norm, p.content, function(output)
      feedBack(output, "I approved and performed this file write in the panel:\n" .. norm .. " (" .. #p.content .. " bytes)")
    end)
  end, SYS_CMD_TIMEOUT_MS)
end

return {
  validateRunCmd = validateRunCmd,
  runShellCmd = runShellCmd,
  shellQuote = shellQuote,
  parseRunMeta = parseRunMeta,
  parseRunOutput = parseRunOutput,
  buildRunWrapper = buildRunWrapper,
  RUN_STDERR_SENTINEL = RUN_STDERR_SENTINEL,
  RUN_STDOUT_CAP = RUN_STDOUT_CAP,
  RUN_STDERR_CAP = RUN_STDERR_CAP,
  normalizeToolPath = normalizeToolPath,
  toolListDir = toolListDir,
  toolReadFile = toolReadFile,
  fileWrite = fileWrite,
  fileTools = fileTools,
  SENSITIVE_PATH_PARTS = SENSITIVE_PATH_PARTS,
}
end
