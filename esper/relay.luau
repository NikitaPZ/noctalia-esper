-- relay.luau — the shared loopback-relay POST helper for plugin modules that
-- do not own the probe (panel, memory, service's own utility calls). web.luau
-- and store.luau keep their own transport wiring (they predate this module);
-- everyone new rides this one.
-- The port/token are handed over by service.probeDaemon on every rung that
-- stashes or clears them (nil clears) - same contract as web.setDaemonTransport.
-- Load-bearing policy (amended 2026-12-03): no relay means the call fails
-- honestly with status 0; there is no direct-transport fallback.
return function(noctalia, D)

local port, token = nil, nil

local function setDaemonTransport(p, t)
  port = (type(p) == "string" and p ~= "") and p or nil
  token = (type(t) == "string" and t ~= "") and t or nil
end

local function relayReady()
  return port ~= nil and token ~= nil
end

local function trackCall(...) return D.trackCall(...) end
local function defs() return D.defs end

-- relayPost(kind, path, bodyObj, onDone, opts) -> true once attempted.
-- onDone(status, body) fires exactly once: status 200 with the response body,
-- or 0 when the loopback transport is gone (watchdog: on this shell a refused
-- loopback connect never reaches the http callback). opts: budget (watchdog
-- seconds, default 10), timeout_ms (default 15000), max_bytes (response cap,
-- default 0 = none).
local function relayPost(kind, path, bodyObj, onDone, opts)
  local o = opts or {}
  if not relayReady() then
    noctalia.log("esper: " .. kind .. " gated: daemon not live (load-bearing)")
    onDone(0, "")
    return true
  end
  local url = defs().daemonFsUrl(port, path)
  if type(url) ~= "string" then
    onDone(0, "")
    return true
  end
  local body = noctalia.json.encode(bodyObj or {})
  if type(body) ~= "string" then
    onDone(0, "")
    return true
  end
  local rec
  local function gone()
    if rec and rec.resolved then return end
    if rec then rec.resolved = true end
    noctalia.log("esper: " .. kind .. " relay unreachable - failing call (load-bearing)")
    onDone(0, "")
  end
  rec = trackCall(kind, gone, o.budget or 10)
  local ok = pcall(noctalia.http, {
    url = url,
    method = "POST",
    headers = { "Authorization: Bearer " .. tostring(token), "Content-Type: application/json" },
    body = body,
    timeout_ms = o.timeout_ms or 15000,
  }, D.safe.guard("relay:" .. kind, function(res)
    if rec.resolved then return end
    rec.resolved = true
    if type(res) ~= "table" or not res.ok then
      gone()
      return
    end
    local b = type(res.body) == "string" and res.body or ""
    local mb = o.max_bytes or 0
    if mb > 0 and #b > mb then b = b:sub(1, mb) end
    -- the delivery stretch (decode, format, scrub, the tool deliver) is where
    -- kills land - under plain guard the retry short-circuits on rec.resolved
    -- into a silent loss (2026-12-08: two run_command rounds reported "no
    -- result within 45s" on commands the daemon had answered in the same
    -- second). safe.delivery retries onDone once with the budget disarmed; the
    -- retried chain ends in the caller's once-per-call deliver (service done),
    -- so it cannot double-deliver.
    D.safe.delivery("relay deliver:" .. kind, onDone)(tonumber(res.status) or 0, b)
  end))
  if not ok then
    rec.resolved = true
    gone()
  end
  return true
end

-- relayPostJson(kind, path, bodyObj, onDone, opts): same, but onDone gets
-- (status, decodedTable) - the decoded table only on HTTP 200 with a JSON
-- object body, nil otherwise. For the JSON-envelope routes (/fs/*, /exec/*).
local function relayPostJson(kind, path, bodyObj, onDone, opts)
  return relayPost(kind, path, bodyObj, function(status, body)
    if status == 200 then
      local t = noctalia.json.decode(body)
      if type(t) == "table" then
        onDone(status, t)
        return
      end
    end
    onDone(status, nil)
  end, opts)
end

return {
  setDaemonTransport = setDaemonTransport,
  relayReady = relayReady,
  relayPost = relayPost,
  relayPostJson = relayPostJson,
}
end
