-- daemon.luau — the LOAD-BEARING loopback daemon lifecycle, extracted from
-- service.luau: probe verdict ladder, boot heal / install refresh, the
-- port/token hand-off to web/store/relay, the /keys/set key hand-off, the
-- /events bus subscribe and the reminder-clock sync (stage 6c).
-- Policy amended 2026-12-03: chat, search, fetch, TTS and STT REQUIRE the
-- daemon; a dead/missing/older daemon is healed once at boot and otherwise
-- reported honestly ("daemon down") - there is no direct-transport fallback.
-- Cross-module calls go through D.* forwarders, resolved at call time (the
-- service assigns them before any watcher can fire); M/PREFIX/defs are set on
-- D before this require.
return function(noctalia, D)

local M = D.M
local SK = D.SK -- the key registry, set by service.luau before the requires
local defs = D.defs
local tick = D.tick -- the update() task registry, set by service.luau before this require
-- assigned by service.luau further down (before any watcher fires): resolve
-- through accessors so the require order does not matter
local function web() return D.web end
local function store() return D.store end
local function relay() return D.relay end
local function mcp() return D.mcp end
local function addNotice(...) return D.addNotice(...) end
local function tr(...) return D.tr(...) end
local function cfg() return D.cfg() end
local function onDaemonEventLine(...) return D.onDaemonEventLine(...) end

-- ===== Daemon (LOAD-BEARING loopback transport; policy amended 2026-12-03) =====
-- The Rust daemon shipped in esper/daemon/ is installed as a systemd USER unit
-- (<pluginDataDir>/daemon/bin/esperd, data dir as argv[1]). It answers
-- GET /version and relays PROVIDER calls through /egress + the stage routes.
-- Load-bearing means chat, search, fetch, TTS and STT REQUIRE the daemon: a
-- dead, missing or older daemon is healed at boot (auto-install / one unit
-- restart) and otherwise reported honestly ("daemon down"). The spawned
-- curl/python transport is physically deleted (PROTOCOL 14) - no fallback.
-- The token lives in <pluginDataDir>/daemon/token.txt: it is passed only to
-- noctalia.http's Authorization header over loopback - never logged, never
-- spawned, and never published to panel state.
local function readDaemonText(path)
  local raw = noctalia.readFile(path)
  if type(raw) ~= "string" then return nil end
  local text = raw:gsub("^%s+", ""):gsub("%s+$", "")
  if text == "" then return nil end
  return text
end

local function publishDaemon()
  local payload = { status = M.daemon.status, version = M.daemon.version }
  M.daemonLastPublished = noctalia.json.encode(payload)
  noctalia.state.set(SK.daemon, payload)
end

local function setDaemon(status, version)
  M.daemon = { status = status, version = type(version) == "string" and version or "" }
  publishDaemon()
end

local refreshDaemon -- forward declaration, defined below (probe refreshes a stale install)
local probeDaemonInner -- forward declaration: the probe body, run after the integrity hash
-- POSTs the provider key map to the daemon's /keys/set (PROTOCOL 17: the
-- daemon owns keys.json); defined below because it falls back to cfg()
local syncDaemonKeys
local daemonRelayReady -- forward declaration: syncDaemonKeys (PROTOCOL 17) gates on it before the definition below
-- stage 6c forward declarations: the probe's live rung subscribes the event bus
-- and hands the daemon the reminder clock; defined below (they need
-- daemonRelayReady, which is declared further down)
local subscribeDaemonEvents
local syncRemindersToDaemon

local function logDaemonFallback(verdict)
  if verdict == "absent" then
    noctalia.log("esper: daemon not shipped - relay unavailable (load-bearing: chat/search/fetch report daemon-down)")
  else
    noctalia.log("esper: daemon " .. verdict .. " - relay unavailable (load-bearing: chat/search/fetch report daemon-down)")
  end
end

-- Supply-chain gate (1.72.0): hash the shipped binary AND the installed
-- data-dir copy with the SYSTEM sha256sum and compare both to
-- defs.DAEMON_BIN_SHA256 before anything is installed or restarted. The hash
-- is spawned, never run in the VM - a ~7 MB read+hash inside a callback would
-- blow the 25 ms budget. Output is two lines: "<hex>" or "absent" per file.
local DAEMON_HASH_SH = [[
if [ -f "$1" ]; then sha256sum "$1" | cut -d' ' -f1; else echo absent; fi
if [ -f "$2" ]; then sha256sum "$2" | cut -d' ' -f1; else echo absent; fi
]]
-- true = hash matches the pin, false = explicit MISMATCH, nil = not checked
-- (file absent or the hash spawn failed - the install script's own gate
-- stays authoritative in that case)
local function hashOkOf(line)
  if type(line) ~= "string" then return nil end
  line = line:gsub("^%s+", ""):gsub("%s+$", "")
  if line == "" or line == "absent" then return nil end
  if line == defs.DAEMON_BIN_SHA256 then return true end
  return false
end

-- Fail closed on a binary hash mismatch: refuse to install/restart/refresh,
-- clear the relay transport (chat/search/fetch then report daemon-down), and
-- surface "daemon binary failed integrity check". Never auto-heal over it.
local function daemonTampered(notify)
  noctalia.log("esper: daemon binary failed integrity check - refusing to install/restart (redeploy the plugin, remove the data-dir daemon/ copy, reload)")
  M.daemonPort, M.daemonToken = nil, nil
  M.daemonProtocol = nil
  web().setDaemonTransport(nil, nil)
  store().setDaemonTransport(nil, nil)
  relay().setDaemonTransport(nil, nil)
  mcp().setDaemonTransport(nil, nil)
  setDaemon("tampered", nil)
  if notify == true then
    addNotice(tr("service", "notice_daemon_tampered", "(Daemon binary failed integrity check - refusing to run it; redeploy the plugin, remove the data-dir daemon/ copy and reload.)"))
  end
end

-- Probe entry: run the integrity hash first, then the probe body. Paths arrive
-- as positional argv only - never interpolated into the script source.
local function probeDaemon(notify, boot)
  local pd = type(noctalia.pluginDir) == "function" and noctalia.pluginDir() or nil
  local dataDir = noctalia.pluginDataDir()
  if type(pd) ~= "string" or pd == "" or type(dataDir) ~= "string" or dataDir == "" then
    probeDaemonInner(notify, boot, nil, nil)
    return
  end
  local shipped = pd .. "/" .. defs.DAEMON_DIR_NAME .. "/bin/" .. defs.DAEMON_BIN_NAME
  local installed = dataDir .. "/" .. defs.DAEMON_DIR_NAME .. "/bin/" .. defs.DAEMON_BIN_NAME
  noctalia.runAsync({ "sh", "-c", DAEMON_HASH_SH, "esperd-hash", shipped, installed }, function(res)
    local out = type(res) == "table" and type(res.stdout) == "string" and res.stdout or ""
    local shippedOk, installedOk = nil, nil
    local i = 0
    for line in (out .. "\n"):gmatch("(.-)\n") do
      i = i + 1
      if i == 1 then shippedOk = hashOkOf(line) elseif i == 2 then installedOk = hashOkOf(line) end
    end
    if type(res) == "table" and tonumber(res.exitCode) ~= 0 then
      noctalia.log("esper: daemon binary hash check could not run (exit=" .. tostring(res.exitCode) .. ") - the install script gate stays authoritative")
    end
    probeDaemonInner(notify, boot, shippedOk, installedOk)
  end, defs.DAEMON_HASH_TIMEOUT_MS)
end

-- Probe body: read the SHIPPED version.txt (never execute the materialized
-- binary), then the port/token the daemon published, then ask /version. The
-- verdict ladder is defs.daemonVerdict so the corpus can pin every rung. The
-- port and token are cached on M for the relay (VM-only, never published).
-- `notify` is true only for the user-initiated path: the verdict, not the
-- install script's exit code, decides what the chat says.
probeDaemonInner = function(notify, boot, shippedHashOk, installedHashOk)
  syncDaemonKeys() -- the relay injects the key itself; keep its copy current (steady-state re-probes)
  local pd = type(noctalia.pluginDir) == "function" and noctalia.pluginDir() or nil
  local matVersion = nil
  if type(pd) == "string" and pd ~= "" then
    matVersion = readDaemonText(pd .. "/" .. defs.DAEMON_DIR_NAME .. "/bin/version.txt")
  end
  local dataDir = noctalia.pluginDataDir()
  local port, token = nil, nil
  if type(dataDir) == "string" and dataDir ~= "" then
    local sdir = dataDir .. "/" .. defs.DAEMON_DIR_NAME
    port = readDaemonText(sdir .. "/port.txt")
    token = readDaemonText(sdir .. "/token.txt")
  end
  local filesOk = port ~= nil and token ~= nil

  -- the two cheap rungs need no network round trip
  if matVersion == nil or not filesOk then
    local verdict = defs.daemonVerdict(matVersion, filesOk, false, nil, nil, shippedHashOk, installedHashOk)
    -- an explicit binary hash mismatch fails closed BEFORE any heal rung
    if verdict == "tampered" then
      daemonTampered(notify)
      return
    end
    -- load-bearing: at boot a shipped-but-never-installed daemon is installed
    -- automatically ("absent" ships no binary - nothing to install)
    if boot == true and verdict == "not-installed" and M.daemonBootHeal ~= true then
      M.daemonBootHeal = true
      noctalia.log("esper: daemon not installed - auto-installing at boot (load-bearing)")
      refreshDaemon(false)
      return
    end
    logDaemonFallback(verdict)
    M.daemonPort, M.daemonToken = nil, nil
    M.daemonProtocol = nil
    web().setDaemonTransport(nil, nil)
    store().setDaemonTransport(nil, nil)
    relay().setDaemonTransport(nil, nil)
    mcp().setDaemonTransport(nil, nil)
    setDaemon(verdict, nil)
    if notify == true then
      addNotice(tr("service", "notice_daemon_down", "(Daemon did not come up - chat, search and fetch need the daemon; boot will retry the install/restart.)"))
    end
    return
  end

  noctalia.http({
    url = "http://127.0.0.1:" .. port .. "/version",
    method = "GET",
    headers = { "Authorization: Bearer " .. token },
    timeout_ms = defs.DAEMON_PROBE_TIMEOUT_MS,
  }, D.safe.guard("daemon-probe", function(res)
    local probeOk = type(res) == "table" and res.ok == true
    local bodyVersion, bodyProtocol = nil, nil
    if probeOk then
      local ok, data = pcall(noctalia.json.decode, tostring(res.body or ""))
      if ok and type(data) == "table" then
        bodyVersion = type(data.version) == "string" and data.version or nil
        bodyProtocol = tonumber(data.protocol)
      else
        probeOk = false -- a body we cannot read is no evidence of a live daemon
      end
    end
    local verdict = defs.daemonVerdict(matVersion, filesOk, probeOk, bodyVersion, bodyProtocol, shippedHashOk, installedHashOk)
    -- an explicit binary hash mismatch fails closed: no refresh, no restart
    if verdict == "tampered" then
      daemonTampered(notify)
      return
    end
    -- An installed binary that does not match the pin was tolerated above only
    -- because the running daemon proved it is an older version than the shipped
    -- one (the upgrade path): say so in the log, the refresh below replaces it
    -- with the pin-verified shipped copy (the install script re-hashes both
    -- sides of the cp), so unverified bytes are never executed
    if installedHashOk == false then
      noctalia.log("esper: installed daemon binary is not the pinned one (running v" .. tostring(bodyVersion) .. ", shipped v" .. tostring(matVersion) .. ") - the refresh replaces it with the pin-verified shipped binary")
    end
    -- A running binary older than the shipped one self-heals below, by VERSION
    -- or by WIRE PROTOCOL. The protocol rung matters most: a 0.1.0 daemon
    -- answers protocol 0 and has no /egress at all, so a too-old protocol
    -- refreshes exactly like a stale version - without that, this plugin would
    -- sit on the fallback transport forever after an esper-update.
    local needsRefresh = verdict == "stale" or verdict == "protocol"
    -- load-bearing: at boot an installed-but-down unit is restarted once,
    -- then re-probed (refreshDaemon calls back without the boot flag)
    if boot == true and verdict == "down" and M.daemonBootHeal ~= true then
      M.daemonBootHeal = true
      noctalia.log("esper: daemon down at boot - restarting the unit once (load-bearing)")
      refreshDaemon(false)
      return
    end
    if verdict == "live" then
      noctalia.log("esper: daemon v" .. tostring(bodyVersion) .. " live (loopback transport available)")
    elseif needsRefresh then
      -- the unit is already installed: re-copying the shipped binary and
      -- restarting is maintenance of an installed service, not a first-time
      -- install (that only ever comes from the panel button)
      noctalia.log("esper: daemon " .. verdict .. " (running v" .. tostring(bodyVersion) .. " protocol "
        .. tostring(bodyProtocol) .. ", shipped v" .. tostring(matVersion) .. " protocol "
        .. tostring(defs.DAEMON_PROTOCOL) .. ") - refreshing")
    else
      logDaemonFallback(verdict)
    end
    if verdict == "live" or needsRefresh then
      M.daemonPort, M.daemonToken = port, token
      -- the RUNNING daemon's wire protocol: feature gates (e.g. stream=true TTS
      -- chunks) key off this, not off the shipped defs.DAEMON_PROTOCOL, so an
      -- older running daemon simply gets the old behavior until refreshed
      M.daemonProtocol = bodyProtocol
    else
      M.daemonPort, M.daemonToken = nil, nil
      M.daemonProtocol = nil
    end
    -- web.luau owns no probe of its own: it gets the endpoint/auth handed over
    -- here, on every rung that stashes or clears them (nil clears)
    web().setDaemonTransport(M.daemonPort, M.daemonToken)
    store().setDaemonTransport(M.daemonPort, M.daemonToken)
    relay().setDaemonTransport(M.daemonPort, M.daemonToken)
    mcp().setDaemonTransport(M.daemonPort, M.daemonToken)
    setDaemon(verdict, bodyVersion)
    -- PROTOCOL 17: now that the transport is stashed, hand the key map over to
    -- the (possibly just refreshed) daemon - the top-of-probe call may have run
    -- against the pre-refresh port and failed, which cleared the echo guard
    syncDaemonKeys()
    if verdict == "live" then
      -- stage 6c: ride the daemon's event bus and hand it the reminder clock
      subscribeDaemonEvents()
      syncRemindersToDaemon()
      -- PROTOCOL 16: now that the probe has the wire protocol, scan the MCP
      -- servers (the panel Refresh nonce rescans through the same entry)
      if type(D.scanMcpTools) == "function" then D.scanMcpTools() end
      -- phase 3: same rung for the skills scan - the boot scan ran before the
      -- probe, so the user skills dir (listed via /fs/list) only fills in here
      if type(D.scanSkills) == "function" then D.scanSkills() end
      -- same rung for the memory db load: the boot loadMemory ran before the
      -- probe (relay down -> legacy-json path), so without this the memory
      -- page and memory_recall saw an empty store despite rows in memory.db
      if type(D.ensureMemoryLoaded) == "function" then D.ensureMemoryLoaded() end
      -- the reminder table and the semantic search cache have the same race:
      -- their boot loads run before this probe, take the degraded path, and were
      -- never re-run once the relay came up
      if type(D.ensureRemindersLoaded) == "function" then D.ensureRemindersLoaded() end
      if type(D.ensureSemCacheLoaded) == "function" then D.ensureSemCacheLoaded() end
    end
    -- verdict-driven notices, panel-button path only (BUG #5: an
    -- exit-0 script only means the unit restarted; the row and the chat
    -- must never disagree). stale/protocol stays silent here because the
    -- refresh chain below re-runs and its own probe posts the final
    -- verdict.
    if notify == true then
      if verdict == "live" then
        addNotice((tr("service", "notice_daemon_installed", "(Daemon v{v} live - chat, search and fetch ride the daemon.)")):gsub("{v}", tostring(bodyVersion)))
      elseif not needsRefresh then
        addNotice(tr("service", "notice_daemon_down", "(Daemon did not come up - chat, search and fetch need the daemon; boot will retry the install/restart.)"))
      end
    end
    if needsRefresh then refreshDaemon(notify == true) end
  end))
end

-- Re-copy the shipped binary + rewrite the unit and restart. The VM writes
-- only inside pluginDataDir (the unit text); the spawned script does the
-- ~/.config/systemd/user copy. `fromUser` is true only for the panel button;
-- since the 2026-12-03 load-bearing policy the boot probe also auto-installs /
-- restarts once (see probeDaemon) - background heals stay silent (no notice
-- churn).
refreshDaemon = function(fromUser)
  local dataDir = noctalia.pluginDataDir()
  if type(dataDir) ~= "string" or dataDir == "" then return end
  local pd = type(noctalia.pluginDir) == "function" and noctalia.pluginDir() or nil
  -- the unit text is staged at the data-dir ROOT: the VM's writeFile does not
  -- create parent dirs, and on the pre-rename migration the daemon/ subdir
  -- only appears once the install script's mv runs - writing into daemon/
  -- here would silently fail and the script's cp would then abort under set -e
  local unitPath = dataDir .. "/" .. defs.DAEMON_UNIT_NAME
  -- argv[2] carries the user config dir so a custom XDG_CONFIG_HOME from the
  -- session still reaches the systemd-spawned daemon (the daemon falls back
  -- to its own env-derived resolution when the arg is absent)
  local unitText = defs.daemonUnitText(dataDir, defs.userConfigDir(noctalia))
  local cmd = defs.daemonInstallCommand(dataDir, pd)
  if unitText == nil or cmd == nil then return end
  if noctalia.writeFile(unitPath, unitText) == false then
    noctalia.log("esper: daemon unit text write failed - not spawning the install script")
    setDaemon("down", nil)
    return
  end
  noctalia.runAsync(cmd, function(res)
    local code = type(res) == "table" and tonumber(res.exitCode) or nil
    if code == 0 then
      -- success notice moved to the probe verdict (probeDaemon knows
      -- fromUser now): exit 0 only means the unit restarted
      probeDaemon(fromUser == true)
      return
    end
    local detail = type(res) == "table"
      and (tostring(res.stderr or ""):gsub("%s+", " "):sub(1, 200))
      or "no result"
    noctalia.log("esper: daemon install failed (exit=" .. tostring(code) .. "): " .. detail)
    if fromUser == true then
      addNotice(tr("service", "notice_daemon_failed", "(Daemon install failed - chat, search and fetch need the daemon; reload the plugin to retry the boot install.)"))
    end
    -- the fallback transport is untouched: the probe simply reports it again
    setDaemon("down", nil)
  end, defs.DAEMON_INSTALL_TIMEOUT_MS)
end


-- ===== Relay transport (daemon stage 2) =====
-- When the daemon is live, every PROVIDER call rides loopback /egress instead
-- of noctalia.http/httpStream. The daemon injects the provider Authorization
-- header itself (from the daemon-owned keys.json), so the provider key
-- never crosses the loopback socket. Load-bearing (amended 2026-12-03, and
-- the direct transport is now physically deleted): without a live daemon the
-- call fails honestly.

-- PROTOCOL 17: the daemon owns keys.json EXCLUSIVELY - the plugin never writes
-- the file any more. It POSTs the host -> { key, scheme } map to /keys/set
-- once per probe; the daemon validates the shape, writes the file 0600 itself
-- and answers with a count only (never the key, never logged). The plugin
-- holds the key only in memory (the shell setting + cfg()); the 0600 file
-- persists across daemon restarts, and every live probe re-POSTs the map, so a
-- deleted or stale file self-heals on the next probe or chat pass. The scheme
-- entry (bearer for the chat host, header/body for the providers) tells the
-- daemon how to inject each key. Never logs the content; skips the POST when
-- nothing changed.
syncDaemonKeys = function(config)
  if type(config) ~= "table" then config = cfg() end
  local encoded = noctalia.json.encode(defs.daemonKeysMap(config, web().providerKeys()))
  if type(encoded) ~= "string" then return end
  if not daemonRelayReady() then
    -- no live relay, nothing to POST to: clear the echo guard so the next live
    -- probe re-sends the whole map
    M.daemonKeysLast = nil
    return
  end
  if encoded == M.daemonKeysLast then return end
  local url = defs.daemonKeysSetUrl(M.daemonPort)
  if url == nil then return end
  web().relayRouteCall("KEYS SET", url, {
    method = "POST",
    headers = { "Content-Type: application/json" },
    body = encoded,
    timeout_ms = 5000,
    budget = defs.DAEMON_RELAY_BUDGET_SECONDS,
  }, function(status)
    -- cache only on success so a failed POST retries on the next probe/pass
    if status == 200 then
      M.daemonKeysLast = encoded
    else
      M.daemonKeysLast = nil
      noctalia.log("esper: keys set to the daemon failed status=" .. tostring(status) .. " - the daemon keeps its previous keys.json")
    end
  end)
end

daemonRelayReady = function()
  return type(M.daemon) == "table" and M.daemon.status == "live"
    and type(M.daemonPort) == "string" and M.daemonPort ~= ""
    and type(M.daemonToken) == "string" and M.daemonToken ~= ""
end

subscribeDaemonEvents = function()
  if not daemonRelayReady() then return end
  if M.eventsHandle ~= nil then return end
  local url = defs.daemonEventsUrl(M.daemonPort)
  if url == nil then return end
  local handle = noctalia.httpStream({
    url = url,
    method = "GET",
    headers = { "Authorization: Bearer " .. tostring(M.daemonToken) },
  }, D.safe.guard("daemon-events", onDaemonEventLine), D.safe.guard("daemon-events-close", function()
    M.eventsHandle = nil -- the tick re-subscribes (at most every 5s)
  end))
  M.eventsHandle = handle
end

-- Full-sync the reminders table to the daemon's clock (POST /reminders). The
-- daemon only owns the clock; the plugin's table stays authoritative.
syncRemindersToDaemon = function()
  if not daemonRelayReady() then return end
  local url = defs.daemonRemindersUrl(M.daemonPort)
  if url == nil then return end
  local list = {}
  if type(M.reminders) == "table" then
    for _, r in ipairs(M.reminders) do
      if type(r) == "table" and r.id ~= nil and tonumber(r.fire_at) ~= nil then
        table.insert(list, {
          id = tostring(r.id),
          fire_at = tonumber(r.fire_at),
          text = type(r.text) == "string" and r.text or "",
        })
      end
    end
  end
  local body = noctalia.json.encode({ reminders = list })
  if type(body) ~= "string" then return end
  web().relayRouteCall("REMINDERS", url, {
    method = "POST",
    headers = { "Content-Type: application/json" },
    body = body,
    timeout_ms = 5000,
    budget = defs.DAEMON_RELAY_BUDGET_SECONDS,
  }, function(status)
    if status == nil or status >= 300 then
      noctalia.log("esper: reminders sync to the daemon failed status=" .. tostring(status))
    end
  end)
end

-- P1-3: the write_file/edit_file auto-run zone is classified by the TEXT of a
-- path, so a symlink inside the workspace escapes it silently. Scan for
-- escaping links: first tick after load, then every
-- WORKSPACE_SYMLINK_SWEEP_MINUTES. Only transitions notify (idempotent), so a
-- steady DANGER every 15 min does not spam the chat.
-- Every undecidable failure (timeout, non-zero exit, junk output) KEEPS the
-- previous flag: a scanner outage cannot create symlinks, so preserving the
-- last verdict beats flapping demotions on infrastructure hiccups.
local function scanWorkspaceSymlinks(now)
  -- the scan rides the daemon (POST /fs/scan-symlinks, PROTOCOL 13)
  local scanBody = defs.workspaceSymlinkScanBody(D.tools.fileWrite.workspaceDir())
  if scanBody then
    relay().relayPost("wsscan", "/fs/scan-symlinks", scanBody, function(status, body)
      if status ~= 200 then
        noctalia.log("esper: workspace symlink scan failed, keeping workspaceUnsafe=" .. tostring(M.workspaceUnsafe == true))
        return
      end
      local verdict = nil
      local detail = ""
      local ok, res = pcall(noctalia.json.decode, body or "")
      if ok and type(res) == "table" then
        verdict = type(res.status) == "string" and res.status or nil
        detail = type(res.path) == "string" and res.path or ""
      end
      if verdict == "DANGER" then
        if not M.workspaceUnsafe then
          M.workspaceUnsafe = true
          noctalia.log("esper: workspace symlink escapes the workspace: " .. defs.truncUtf8(detail, 140))
          addNotice(tr("service", "notice_workspace_unsafe", "(Workspace auto-run disabled - a symlink in the workspace points outside it, so file writes there need your approval until it is removed.)"))
        end
      elseif verdict == "OK" then
        if M.workspaceUnsafe then
          M.workspaceUnsafe = false
          noctalia.log("esper: workspace symlink scan clean; workspace auto-run restored")
          addNotice(tr("service", "notice_workspace_restored", "(Workspace trusted again - the escaping symlink is gone; file writes auto-run.)"))
        end
      else
        noctalia.log("esper: workspace symlink scan gave no verdict, keeping workspaceUnsafe=" .. tostring(M.workspaceUnsafe == true))
      end
    end, { budget = 15, timeout_ms = defs.SYS_CMD_TIMEOUT_MS })
  end
end

-- ===== update() tick tasks owned by this module =====
tick.every(defs.WORKSPACE_SYMLINK_SWEEP_MINUTES * 60, scanWorkspaceSymlinks)
-- stage 6c: keep the /events subscription alive (re-subscribe at most every 5s)
tick.every(5, function(now)
  if daemonRelayReady() then subscribeDaemonEvents() end
end)

return {
  readDaemonText = readDaemonText,
  publishDaemon = publishDaemon,
  setDaemon = setDaemon,
  logDaemonFallback = logDaemonFallback,
  probeDaemon = probeDaemon,
  refreshDaemon = refreshDaemon,
  syncDaemonKeys = syncDaemonKeys,
  daemonRelayReady = daemonRelayReady,
  subscribeDaemonEvents = subscribeDaemonEvents,
  syncRemindersToDaemon = syncRemindersToDaemon,
}
end
