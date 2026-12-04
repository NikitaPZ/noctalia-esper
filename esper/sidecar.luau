-- sidecar.luau — the LOAD-BEARING loopback sidecar lifecycle, extracted from
-- service.luau: probe verdict ladder, boot heal / install refresh, the
-- port/token hand-off to web/store/relay, the keys.json write-through, the
-- /events bus subscribe and the reminder-clock sync (stage 6c).
-- Policy amended 2026-12-03: chat, search, fetch, TTS and STT REQUIRE the
-- daemon; a dead/missing/older sidecar is healed once at boot and otherwise
-- reported honestly ("sidecar down") - there is no direct-transport fallback.
-- Cross-module calls go through D.* forwarders, resolved at call time (the
-- service assigns them before any watcher can fire); M/PREFIX/defs are set on
-- D before this require.
return function(noctalia, D)

local M = D.M
local SK = D.SK -- the key registry, set by service.luau before the requires
local defs = D.defs
-- assigned by service.luau further down (before any watcher fires): resolve
-- through accessors so the require order does not matter
local function web() return D.web end
local function store() return D.store end
local function relay() return D.relay end
local function addNotice(...) return D.addNotice(...) end
local function tr(...) return D.tr(...) end
local function cfg() return D.cfg() end
local function onSidecarEventLine(...) return D.onSidecarEventLine(...) end

-- ===== Sidecar (LOAD-BEARING loopback transport; policy amended 2026-12-03) =====
-- The Rust daemon shipped in esper/sidecar/ is installed as a systemd USER unit
-- (<pluginDataDir>/sidecar/bin/esper-sidecar, data dir as argv[1]). It answers
-- GET /version and relays PROVIDER calls through /egress + the stage routes.
-- Load-bearing means chat, search, fetch, TTS and STT REQUIRE the daemon: a
-- dead, missing or older sidecar is healed at boot (auto-install / one unit
-- restart) and otherwise reported honestly ("sidecar down"). There is no
-- automatic downgrade to the spawned curl/python transport any more; that code
-- survives only as a manual debug hatch and the test oracle.
-- The token lives in <pluginDataDir>/sidecar/token.txt: it is passed only to
-- noctalia.http's Authorization header over loopback - never logged, never
-- spawned, and never published to panel state.
local function readSidecarText(path)
  local raw = noctalia.readFile(path)
  if type(raw) ~= "string" then return nil end
  local text = raw:gsub("^%s+", ""):gsub("%s+$", "")
  if text == "" then return nil end
  return text
end

local function publishSidecar()
  local payload = { status = M.sidecar.status, version = M.sidecar.version }
  M.sidecarLastPublished = noctalia.json.encode(payload)
  noctalia.state.set(SK.sidecar, payload)
end

local function setSidecar(status, version)
  M.sidecar = { status = status, version = type(version) == "string" and version or "" }
  publishSidecar()
end

local refreshSidecar -- forward declaration, defined below (probe refreshes a stale install)
-- forwards the provider key into <pluginDataDir>/sidecar/keys.json for the
-- relay; defined below because it falls back to cfg()
local syncSidecarKeys
-- stage 6c forward declarations: the probe's live rung subscribes the event bus
-- and hands the daemon the reminder clock; defined below (they need
-- sidecarRelayReady, which is declared further down)
local subscribeSidecarEvents
local syncRemindersToSidecar

local function logSidecarFallback(verdict)
  if verdict == "absent" then
    noctalia.log("esper: sidecar not shipped - relay unavailable (load-bearing: chat/search/fetch report sidecar-down)")
  else
    noctalia.log("esper: sidecar " .. verdict .. " - relay unavailable (load-bearing: chat/search/fetch report sidecar-down)")
  end
end

-- Probe: read the SHIPPED version.txt (never execute the materialized binary),
-- then the port/token the daemon published, then ask /version. The verdict
-- ladder is defs.sidecarVerdict so the corpus can pin every rung. The port and
-- token are cached on M for the relay (VM-only, never published). `notify` is
-- true only for the panel button path: the verdict, not the install script's
-- exit code, decides what the chat says.
local function probeSidecar(notify, boot)
  syncSidecarKeys() -- the relay injects the key itself; keep its copy current
  local pd = type(noctalia.pluginDir) == "function" and noctalia.pluginDir() or nil
  local matVersion = nil
  if type(pd) == "string" and pd ~= "" then
    matVersion = readSidecarText(pd .. "/" .. defs.SIDECAR_DIR_NAME .. "/bin/version.txt")
  end
  local dataDir = noctalia.pluginDataDir()
  local port, token = nil, nil
  if type(dataDir) == "string" and dataDir ~= "" then
    local sdir = dataDir .. "/" .. defs.SIDECAR_DIR_NAME
    port = readSidecarText(sdir .. "/port.txt")
    token = readSidecarText(sdir .. "/token.txt")
  end
  local filesOk = port ~= nil and token ~= nil

  -- the two cheap rungs need no network round trip
  if matVersion == nil or not filesOk then
    local verdict = defs.sidecarVerdict(matVersion, filesOk, false, nil, nil)
    -- load-bearing: at boot a shipped-but-never-installed daemon is installed
    -- automatically ("absent" ships no binary - nothing to install)
    if boot == true and verdict == "not-installed" and M.sidecarBootHeal ~= true then
      M.sidecarBootHeal = true
      noctalia.log("esper: sidecar not installed - auto-installing at boot (load-bearing)")
      refreshSidecar(false)
      return
    end
    logSidecarFallback(verdict)
    M.sidecarPort, M.sidecarToken = nil, nil
    web().setSidecarTransport(nil, nil)
    store().setSidecarTransport(nil, nil)
    relay().setSidecarTransport(nil, nil)
    setSidecar(verdict, nil)
    if notify == true then
      addNotice(tr("service", "notice_sidecar_down", "(Sidecar did not come up - chat, search and fetch need the daemon; boot will retry the install/restart.)"))
    end
    return
  end

  noctalia.http({
    url = "http://127.0.0.1:" .. port .. "/version",
    method = "GET",
    headers = { "Authorization: Bearer " .. token },
    timeout_ms = defs.SIDECAR_PROBE_TIMEOUT_MS,
  }, function(res)
    local probeOk = type(res) == "table" and res.ok == true
    local bodyVersion, bodyProtocol = nil, nil
    if probeOk then
      local ok, data = pcall(noctalia.json.decode, tostring(res.body or ""))
      if ok and type(data) == "table" then
        bodyVersion = type(data.version) == "string" and data.version or nil
        bodyProtocol = tonumber(data.protocol)
      else
        probeOk = false -- a body we cannot read is no evidence of a live sidecar
      end
    end
    local verdict = defs.sidecarVerdict(matVersion, filesOk, probeOk, bodyVersion, bodyProtocol)
    -- A running binary older than the shipped one self-heals below, by VERSION
    -- or by WIRE PROTOCOL. The protocol rung matters most: a 0.1.0 daemon
    -- answers protocol 0 and has no /egress at all, so a too-old protocol
    -- refreshes exactly like a stale version - without that, this plugin would
    -- sit on the fallback transport forever after an esper-update.
    local needsRefresh = verdict == "stale" or verdict == "protocol"
    -- load-bearing: at boot an installed-but-down unit is restarted once,
    -- then re-probed (refreshSidecar calls back without the boot flag)
    if boot == true and verdict == "down" and M.sidecarBootHeal ~= true then
      M.sidecarBootHeal = true
      noctalia.log("esper: sidecar down at boot - restarting the unit once (load-bearing)")
      refreshSidecar(false)
      return
    end
    if verdict == "live" then
      noctalia.log("esper: sidecar v" .. tostring(bodyVersion) .. " live (loopback transport available)")
    elseif needsRefresh then
      -- the unit is already installed: re-copying the shipped binary and
      -- restarting is maintenance of an installed service, not a first-time
      -- install (that only ever comes from the panel button)
      noctalia.log("esper: sidecar " .. verdict .. " (running v" .. tostring(bodyVersion) .. " protocol "
        .. tostring(bodyProtocol) .. ", shipped v" .. tostring(matVersion) .. " protocol "
        .. tostring(defs.SIDECAR_PROTOCOL) .. ") - refreshing")
    else
      logSidecarFallback(verdict)
    end
    if verdict == "live" or needsRefresh then
      M.sidecarPort, M.sidecarToken = port, token
    else
      M.sidecarPort, M.sidecarToken = nil, nil
    end
    -- web.luau owns no probe of its own: it gets the endpoint/auth handed over
    -- here, on every rung that stashes or clears them (nil clears)
    web().setSidecarTransport(M.sidecarPort, M.sidecarToken)
    store().setSidecarTransport(M.sidecarPort, M.sidecarToken)
    relay().setSidecarTransport(M.sidecarPort, M.sidecarToken)
    setSidecar(verdict, bodyVersion)
    if verdict == "live" then
      -- stage 6c: ride the daemon's event bus and hand it the reminder clock
      subscribeSidecarEvents()
      syncRemindersToSidecar()
    end
    -- verdict-driven notices, panel-button path only (BUG #5: an
    -- exit-0 script only means the unit restarted; the row and the chat
    -- must never disagree). stale/protocol stays silent here because the
    -- refresh chain below re-runs and its own probe posts the final
    -- verdict.
    if notify == true then
      if verdict == "live" then
        addNotice((tr("service", "notice_sidecar_installed", "(Sidecar v{v} live - chat, search and fetch ride the daemon.)")):gsub("{v}", tostring(bodyVersion)))
      elseif not needsRefresh then
        addNotice(tr("service", "notice_sidecar_down", "(Sidecar did not come up - chat, search and fetch need the daemon; boot will retry the install/restart.)"))
      end
    end
    if needsRefresh then refreshSidecar(notify == true) end
  end)
end

-- Re-copy the shipped binary + rewrite the unit and restart. The VM writes
-- only inside pluginDataDir (the unit text); the spawned script does the
-- ~/.config/systemd/user copy. `fromUser` is true only for the panel button;
-- since the 2026-12-03 load-bearing policy the boot probe also auto-installs /
-- restarts once (see probeSidecar) - background heals stay silent (no notice
-- churn).
refreshSidecar = function(fromUser)
  local dataDir = noctalia.pluginDataDir()
  if type(dataDir) ~= "string" or dataDir == "" then return end
  local pd = type(noctalia.pluginDir) == "function" and noctalia.pluginDir() or nil
  local unitPath = dataDir .. "/" .. defs.SIDECAR_DIR_NAME .. "/" .. defs.SIDECAR_UNIT_NAME
  local unitText = defs.sidecarUnitText(dataDir)
  local cmd = defs.sidecarInstallCommand(dataDir, pd)
  if unitText == nil or cmd == nil then return end
  noctalia.writeFile(unitPath, unitText)
  noctalia.runAsync(cmd, function(res)
    local code = type(res) == "table" and tonumber(res.exitCode) or nil
    if code == 0 then
      -- success notice moved to the probe verdict (probeSidecar knows
      -- fromUser now): exit 0 only means the unit restarted
      probeSidecar(fromUser == true)
      return
    end
    local detail = type(res) == "table"
      and (tostring(res.stderr or ""):gsub("%s+", " "):sub(1, 200))
      or "no result"
    noctalia.log("esper: sidecar install failed (exit=" .. tostring(code) .. "): " .. detail)
    if fromUser == true then
      addNotice(tr("service", "notice_sidecar_failed", "(Sidecar install failed - chat, search and fetch need the daemon; retry from the Sidecar settings row.)"))
    end
    -- the fallback transport is untouched: the probe simply reports it again
    setSidecar("down", nil)
  end, defs.SIDECAR_INSTALL_TIMEOUT_MS)
end


-- ===== Relay transport (sidecar stage 2) =====
-- When the daemon is live, every PROVIDER call rides loopback /egress instead
-- of noctalia.http/httpStream. The sidecar injects the provider Authorization
-- header itself (from the keys.json copy written below), so the provider key
-- never crosses the loopback socket. Load-bearing (amended 2026-12-03, and
-- the direct transport is now physically deleted): without a live daemon the
-- call fails honestly.

-- Write-through copy of the provider keys for the sidecar's relay path. The
-- shell setting and providers.json stay authoritative, so this is a copy, not a
-- migration; the daemon reads it per request and the scheme entry (bearer for
-- the chat host, header/body for the providers) tells it how to inject each key.
-- Never logs the content, and skips the write when nothing changed.
syncSidecarKeys = function(config)
  if type(config) ~= "table" then config = cfg() end
  local dataDir = noctalia.pluginDataDir()
  if type(dataDir) ~= "string" or dataDir == "" then return end
  local encoded = noctalia.json.encode(defs.sidecarKeysMap(config, web().providerKeys()))
  if type(encoded) ~= "string" or encoded == M.sidecarKeysLast then return end
  local ok = noctalia.writeFile(dataDir .. "/" .. defs.SIDECAR_DIR_NAME .. "/" .. defs.SIDECAR_KEYS_FILE_NAME, encoded)
  -- cache only on success so a failed write retries on the next probe/pass
  if ok == false then return end
  M.sidecarKeysLast = encoded
end

local function sidecarRelayReady()
  return type(M.sidecar) == "table" and M.sidecar.status == "live"
    and type(M.sidecarPort) == "string" and M.sidecarPort ~= ""
    and type(M.sidecarToken) == "string" and M.sidecarToken ~= ""
end

subscribeSidecarEvents = function()
  if not sidecarRelayReady() then return end
  if M.eventsHandle ~= nil then return end
  local url = defs.sidecarEventsUrl(M.sidecarPort)
  if url == nil then return end
  local handle = noctalia.httpStream({
    url = url,
    method = "GET",
    headers = { "Authorization: Bearer " .. tostring(M.sidecarToken) },
  }, onSidecarEventLine, function()
    M.eventsHandle = nil -- the tick re-subscribes (at most every 5s)
  end)
  M.eventsHandle = handle
end

-- Full-sync the reminders table to the daemon's clock (POST /reminders). The
-- daemon only owns the clock; the plugin's table stays authoritative.
syncRemindersToSidecar = function()
  if not sidecarRelayReady() then return end
  local url = defs.sidecarRemindersUrl(M.sidecarPort)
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
    budget = defs.SIDECAR_RELAY_BUDGET_SECONDS,
  }, function(status)
    if status == nil or status >= 300 then
      noctalia.log("esper: reminders sync to the sidecar failed status=" .. tostring(status))
    end
  end)
end


return {
  readSidecarText = readSidecarText,
  publishSidecar = publishSidecar,
  setSidecar = setSidecar,
  logSidecarFallback = logSidecarFallback,
  probeSidecar = probeSidecar,
  refreshSidecar = refreshSidecar,
  syncSidecarKeys = syncSidecarKeys,
  sidecarRelayReady = sidecarRelayReady,
  subscribeSidecarEvents = subscribeSidecarEvents,
  syncRemindersToSidecar = syncRemindersToSidecar,
}
end
