-- mcp.luau — MCP (Model Context Protocol) client tools for the esper service.
-- Config: <userConfigDir>/mcp/servers.json in the standard mcpServers shape
-- (name -> { url, headers?, tier?, enabled?, timeout_s? }), pastable from other
-- clients. The DAEMON owns the transport: POST /mcp/call (PROTOCOL 16,
-- daemon/src/mcp.rs) loads and validates servers.json itself (from the user
-- config dir, falling back to <pluginDataDir>/mcp for pre-1.77 installs), so
-- bearer tokens never cross the loopback. This module validates the config,
-- scans tools/list
-- per enabled server, publishes namespaced mcp_<server>_<tool> schemas, and
-- runs tools/call through the ask/auto approval tiers like user_tools.luau.
--
-- Load-bearing honesty (same policy as the rest of the relay): the daemon down
-- or older than PROTOCOL_MCP means NO MCP tools are published — only an honest
-- per-server status. The last-known roster is cached to mcp/cache.json for
-- panel status display ONLY; schemas are ever only published from a LIVE scan.
--
-- Factory: receives the noctalia API and the shared D table (D.M/D.PREFIX/
-- D.defs are set before require; D.<fn> forwarders resolve at call time).
return function(noctalia, D)
local M = D.M
local SK = D.SK -- the key registry, set by service.luau before the requires
local defs = D.defs
local truncUtf8 = defs.truncUtf8
local function setCurrentTool(...) return D.setCurrentTool(...) end
local function pushProposal(...) return D.pushProposal(...) end
local function scrubSecrets(...) return D.scrubSecrets(...) end
local function looksLikeSecret(...) return D.looksLikeSecret(...) end
local function untrustedWrap(...) return D.tools.untrustedWrap(...) end
local function trackCall(...) return D.trackCall(...) end

-- limits live in defs.luau (single source of truth; the daemon re-checks the
-- egress-relevant ones at its boundary)
local DIR_NAME = defs.MCP_DIR_NAME
local SERVERS_FILE = defs.MCP_SERVERS_FILE
local CACHE_FILE = defs.MCP_CACHE_FILE
local CONFIG_MAX_BYTES = defs.MCP_CONFIG_MAX_BYTES
local SERVERS_MAX = defs.MCP_SERVERS_MAX
local SERVER_NAME_MAX = defs.MCP_SERVER_NAME_MAX
local URL_MAX = defs.MCP_URL_MAX
local HEADERS_MAX = defs.MCP_HEADERS_MAX
local HEADER_NAME_MAX = defs.MCP_HEADER_NAME_MAX
local HEADER_VALUE_MAX = defs.MCP_HEADER_VALUE_MAX
local TIMEOUT_MIN_S = defs.MCP_TIMEOUT_MIN_S
local TIMEOUT_MAX_S = defs.MCP_TIMEOUT_MAX_S
local ID_PREFIX = defs.MCP_TOOL_ID_PREFIX
local ID_MAX = defs.MCP_TOOL_ID_MAX
local DESC_MAX = defs.MCP_TOOL_DESC_MAX
local RESULT_CAP = defs.MCP_RESULT_CAP
local ARG_MAX = defs.MCP_ARG_MAX
local ARGS_PREVIEW = defs.MCP_ARGS_PREVIEW
local PROTOCOL_MCP = defs.PROTOCOL_MCP
local DEFAULT_TIMEOUT_S = 20

-- server names: [a-z][a-z0-9_-]{1,31} (Lua patterns have no {m,n}, so the
-- length bound is a separate check from the charset)
local SERVER_NAME_PAT = "^[%l][%l%d_%-]*$"
-- MCP tool names as they arrive from tools/list: [a-zA-Z0-9_-]{1,64}
-- (single % in the pattern classes; %% would be a LITERAL percent and reject
-- every normal name - that bug was caught by the live acceptance run)
local TOOL_NAME_PAT = "^[%w_%-]+$"
-- HTTP token charset for header names (RFC 9110 tchar)
local HEADER_NAME_PAT = "^[!#%$%%&%'%*%+%.%-%^_%`|~%w]+$"
-- header names a config entry may never set: the daemon owns its framing
local RESERVED_HEADERS = {
  host = true, connection = true, ["content-length"] = true, ["transfer-encoding"] = true,
  te = true, trailer = true, upgrade = true, accept = true, ["content-type"] = true,
  ["mcp-session-id"] = true,
}
local ENTRY_KEYS = { url = true, headers = true, tier = true, enabled = true, timeout_s = true }
local TIERS = { ask = true, auto = true }

local mcp = {}

-- ===== transport (port/token handed over by daemon.luau's probe rungs) =====

local port, token = nil, nil
local function setDaemonTransport(p, t)
  port = (type(p) == "string" and p ~= "") and p or nil
  token = (type(t) == "string" and t ~= "") and t or nil
end
mcp.setDaemonTransport = setDaemonTransport

local function relayReady()
  return port ~= nil and token ~= nil
end

-- the running daemon's wire protocol decides whether MCP is available at all
local function mcpSupported()
  local proto = tonumber(M.daemonProtocol)
  return relayReady() and proto ~= nil and proto >= PROTOCOL_MCP
end
mcp.mcpSupported = mcpSupported

-- POST /mcp/call { server, method, params } -> cb(ok, resultOrError).
-- ok=false is an HONEST tool-result-shaped failure (daemon down, timeout,
-- server error), never a silent drop: the watchdog fires the callback exactly
-- once on a dead loopback connect. opts.timeout_s sizes both budgets, capped
-- under the shell's hard 30s HTTP cap.
local function call(server, method, params, opts, cb)
  local o = opts or {}
  local timeoutS = tonumber(o.timeout_s) or DEFAULT_TIMEOUT_S
  if timeoutS < TIMEOUT_MIN_S then timeoutS = TIMEOUT_MIN_S end
  if timeoutS > TIMEOUT_MAX_S then timeoutS = TIMEOUT_MAX_S end
  if not relayReady() then
    noctalia.log("esper: mcp gated: daemon not live (load-bearing)")
    cb(false, "daemon not live")
    return
  end
  local url = defs.daemonMcpUrl(port)
  if not url then cb(false, "bad daemon port") return end
  -- PROTOCOL 19: opts.max_chars makes the daemon cap a tools/call reply to a
  -- frame-sized single text part before it crosses the loopback
  local body = noctalia.json.encode({
    server = server,
    method = method,
    params = params or {},
    max_chars = o.max_chars,
  })
  if type(body) ~= "string" then cb(false, "cannot encode the request") return end
  local budget = math.min(timeoutS + 3, 28)
  local rec
  local function gone()
    if rec and rec.resolved then return end
    if rec then rec.resolved = true end
    noctalia.log("esper: mcp relay unreachable - failing call (load-bearing)")
    cb(false, "relay unreachable (daemon down?)")
  end
  rec = trackCall("mcp", gone, budget)
  local okReq = pcall(noctalia.http, {
    url = url,
    method = "POST",
    headers = { "Authorization: Bearer " .. tostring(token), "Content-Type: application/json" },
    body = body,
    timeout_ms = math.min(math.floor((timeoutS + 3) * 1000), 28000),
  }, function(res)
    if rec.resolved then return end
    rec.resolved = true
    if type(res) ~= "table" or not res.ok or tonumber(res.status) ~= 200 then
      gone()
      return
    end
    local okD, reply = pcall(noctalia.json.decode, tostring(res.body or ""))
    if not okD or type(reply) ~= "table" then
      cb(false, "relay answered non-JSON")
      return
    end
    -- the tool deliver is where kills land; safe.delivery retries it once with
    -- the budget disarmed (the same armor web.luau's deliveries ride), and the
    -- retried chain ends in the once-per-tool-call deliver (service done)
    D.safe.delivery("mcp deliver", function()
      if reply.ok == true then
        cb(true, reply.result)
      else
        cb(false, tostring(reply.error or "mcp error"))
      end
    end)()
  end)
  if not okReq then
    rec.resolved = true
    gone()
  end
end
mcp.call = call

-- ===== Pure servers.json validation (exported for the test corpus) =====
-- (decoded config table) -> { servers = { name = entry }, order = {names} } | nil, err.
-- Strict by design: an unknown key anywhere is an error, same as
-- validateManifest. The daemon re-validates at its egress boundary; this is
-- the author-facing gate.

-- loopback hosts allowed for plaintext http: exactly these (the daemon's
-- resolve gate independently refuses any non-loopback answer for them)
local function isLoopbackHost(host)
  if host == "127.0.0.1" or host == "[::1]" then return true end
  return host:lower() == "localhost"
end

-- split authority into host + optional port; nil on malformed input
local function splitAuthority(authority)
  if authority == "" then return nil end
  if authority:sub(1, 1) == "[" then
    local close = authority:find("]", 2, true)
    if not close then return nil end
    local host = authority:sub(1, close)
    local rest = authority:sub(close + 1)
    if rest == "" then return host, nil end
    local port = rest:match("^:(%d+)$")
    if not port then return nil end
    return host, tonumber(port)
  end
  if authority:find(":", 1, true) then
    local host, port = authority:match("^([^:]+):(%d+)$")
    if not host then return nil end
    return host, tonumber(port)
  end
  return authority, nil
end

-- https to any host; plaintext http ONLY to a loopback host; no userinfo, no
-- fragment. Returns true/false (the caller shapes the error message).
local function urlValid(url)
  if type(url) ~= "string" or url == "" or #url > URL_MAX then return false end
  local scheme, rest = url:match("^(%a[%w+.-]*)://(.*)$")
  if not scheme then return false end
  scheme = scheme:lower()
  if rest:find("#", 1, true) then return false end -- fragment
  local authority = rest:match("^([^/?#]*)")
  if authority:find("@", 1, true) then return false end -- userinfo
  local host, portNum = splitAuthority(authority)
  if not host then return false end
  if host:sub(1, 1) ~= "[" and not host:match("^[%w%.%-]+$") then return false end
  if host:sub(1, 1) == "[" and not host:match("^%[[%x:%.]+%]$") then return false end
  if portNum ~= nil and (portNum < 1 or portNum > 65535) then return false end
  if scheme == "https" then return true end
  if scheme == "http" then return isLoopbackHost(host) end
  return false
end
mcp.urlValid = urlValid

local function headerNameValid(name)
  if type(name) ~= "string" or name == "" or #name > HEADER_NAME_MAX then return false end
  if not name:match(HEADER_NAME_PAT) then return false end
  if RESERVED_HEADERS[name:lower()] then return false end
  return true
end

local function validateServers(data)
  if type(data) ~= "table" then return nil, "config must be a JSON object" end
  for k in pairs(data) do
    if k ~= "mcpServers" then return nil, "unknown top-level key '" .. tostring(k) .. "' (want mcpServers)" end
  end
  local serversIn = data.mcpServers
  if type(serversIn) ~= "table" or (next(serversIn) ~= nil and #serversIn > 0) then
    return nil, "mcpServers must be an object"
  end
  local count = 0
  for _ in pairs(serversIn) do count = count + 1 end
  if count > SERVERS_MAX then return nil, "at most " .. SERVERS_MAX .. " servers per config" end
  local servers = {}
  local order = {}
  for name, entry in pairs(serversIn) do
    if type(name) ~= "string" or #name < 2 or #name > SERVER_NAME_MAX or not name:match(SERVER_NAME_PAT) then
      return nil, "server name '" .. tostring(name) .. "' must be 2.." .. SERVER_NAME_MAX .. " chars of [a-z][a-z0-9_-]"
    end
    if type(entry) ~= "table" then return nil, "server '" .. name .. "' must be an object" end
    -- checked before the unknown-key loop so the message says WHAT is wrong
    if entry.command ~= nil then
      return nil, "server '" .. name .. "': stdio (command) servers are not supported"
    end
    for k in pairs(entry) do
      if type(k) ~= "string" or not ENTRY_KEYS[k] then
        return nil, "server '" .. name .. "': unknown key '" .. tostring(k) .. "'"
      end
    end
    if not urlValid(entry.url) then
      return nil, "server '" .. name .. "': url must be https (or http to a loopback host), no userinfo, no fragment, at most " .. URL_MAX .. " chars"
    end
    local headers
    if entry.headers ~= nil then
      if type(entry.headers) ~= "table" or #entry.headers > 0 then
        return nil, "server '" .. name .. "': headers must be an object"
      end
      local hn = 0
      for _ in pairs(entry.headers) do hn = hn + 1 end
      if hn > HEADERS_MAX then return nil, "server '" .. name .. "': at most " .. HEADERS_MAX .. " headers" end
      headers = {}
      for hn2, hv in pairs(entry.headers) do
        if not headerNameValid(hn2) then
          return nil, "server '" .. name .. "': header name '" .. tostring(hn2) .. "' is reserved or invalid"
        end
        if type(hv) ~= "string" or hv == "" or #hv > HEADER_VALUE_MAX then
          return nil, "server '" .. name .. "': header '" .. tostring(hn2) .. "' value must be a string of 1.." .. HEADER_VALUE_MAX .. " chars"
        end
        if hv:find("[%z\1-\31\127]") then
          return nil, "server '" .. name .. "': header '" .. tostring(hn2) .. "' value contains a control char (CR/LF refused)"
        end
        headers[hn2] = hv
      end
    end
    local tier = entry.tier
    if tier == nil then tier = "ask" end
    if not TIERS[tier] then return nil, "server '" .. name .. "': tier must be \"ask\" or \"auto\"" end
    local enabled = entry.enabled
    if enabled ~= nil and type(enabled) ~= "boolean" then
      return nil, "server '" .. name .. "': enabled must be a boolean"
    end
    local timeoutS = entry.timeout_s
    if timeoutS == nil then timeoutS = DEFAULT_TIMEOUT_S end
    if type(timeoutS) ~= "number" or timeoutS < TIMEOUT_MIN_S or timeoutS > TIMEOUT_MAX_S then
      return nil, "server '" .. name .. "': timeout_s must be a number " .. TIMEOUT_MIN_S .. ".." .. TIMEOUT_MAX_S
    end
    servers[name] = {
      url = entry.url, headers = headers, tier = tier,
      enabled = enabled ~= false, timeout_s = timeoutS,
    }
    table.insert(order, name)
  end
  table.sort(order)
  return { servers = servers, order = order }
end
mcp.validateServers = validateServers

-- ===== Pure call-time argument validation (exported for the test corpus) =====
-- Minimal by design (decision 5b-A in docs/MCP-PLAN.md): required props
-- present, top-level type match per declared property, unknown top-level keys
-- rejected when additionalProperties === false, a hard per-string cap, and a
-- looksLikeSecret refusal on any string argument REGARDLESS of schema (args
-- are sent to an external server; schema validation would not stop an
-- exfiltration, the ask-tier banner + this guard are the control).
local function typeMatch(schemaType, v)
  if schemaType == "string" then return type(v) == "string" end
  if schemaType == "number" then return type(v) == "number" end
  if schemaType == "integer" then return type(v) == "number" and v == math.floor(v) end
  if schemaType == "boolean" then return type(v) == "boolean" end
  if schemaType == "array" or schemaType == "object" then return type(v) == "table" end
  if schemaType == "null" then return v == nil end
  return true -- unknown schema type: the server is the authority, let it reject
end

local function validateArgs(rec, args)
  if args == nil then args = {} end
  if type(args) ~= "table" then return false, "arguments must be a JSON object" end
  local schema = type(rec.inputSchema) == "table" and rec.inputSchema or {}
  local props = type(schema.properties) == "table" and schema.properties or nil
  if schema.additionalProperties == false and props ~= nil then
    for k in pairs(args) do
      if type(k) ~= "string" or props[k] == nil then
        return false, "'" .. tostring(k) .. "' is not a declared argument of this tool"
      end
    end
  end
  if type(schema.required) == "table" then
    for _, r in ipairs(schema.required) do
      if type(r) == "string" and args[r] == nil then
        return false, "missing required argument '" .. r .. "'"
      end
    end
  end
  if props ~= nil then
    for k, v in pairs(args) do
      if type(k) == "string" and type(props[k]) == "table" and type(props[k].type) == "string" then
        if not typeMatch(props[k].type, v) then
          return false, "argument '" .. k .. "' must be of type " .. props[k].type
        end
      end
    end
  end
  for k, v in pairs(args) do
    if type(v) == "string" then
      if #v > ARG_MAX then
        return false, "argument '" .. tostring(k) .. "' is longer than " .. ARG_MAX .. " chars"
      end
      if looksLikeSecret(v) then
        return false, "argument '" .. tostring(k) .. "' looks like a secret and is refused"
      end
    end
  end
  return true
end
mcp.validateArgs = validateArgs

-- ===== ids / records =====

-- [^a-z0-9_] -> "_", lowercased: tool ids must stay [a-z0-9_]
local function sanitizePart(s)
  return (tostring(s):lower():gsub("[^a-z0-9_]", "_"))
end

-- a tools/list entry is usable when it carries a valid tool name;
-- description/inputSchema fall back to defaults. Pure, exported for the corpus.
local function toolEntryOk(t)
  if type(t) ~= "table" then return false end
  local name = t.name
  if type(name) ~= "string" or name == "" or #name > 64 or not name:match(TOOL_NAME_PAT) then
    return false
  end
  return true
end
mcp.toolEntryOk = toolEntryOk

local function toolIdFor(server, tool)
  local id = ID_PREFIX .. sanitizePart(server) .. "_" .. sanitizePart(tool)
  if #id > ID_MAX then return nil end
  return id
end

local function currentRecords()
  if type(M.mcpTools) == "table" and type(M.mcpTools.records) == "table" then return M.mcpTools.records end
  return {}
end

local function currentRecord(name)
  return currentRecords()[name]
end
mcp.recordFor = currentRecord

function mcp.ids()
  if type(M.mcpTools) ~= "table" or type(M.mcpTools.order) ~= "table" then return {} end
  return M.mcpTools.order
end

function mcp.isMcpId(name)
  return type(name) == "string" and name:sub(1, #ID_PREFIX) == ID_PREFIX
end

-- ===== scanning =====

local function configDir()
  local dir = defs.userConfigDir(noctalia)
  if type(dir) ~= "string" or dir == "" then return nil end
  return dir .. "/" .. DIR_NAME
end

-- read + validate servers.json -> validated config | nil, err
local function loadConfig()
  local dir = configDir()
  if not dir then return nil, "no user config dir" end
  local raw = noctalia.readFile(dir .. "/" .. SERVERS_FILE)
  if type(raw) ~= "string" then return nil, "no " .. DIR_NAME .. "/" .. SERVERS_FILE .. " (zero MCP servers)" end
  if #raw > CONFIG_MAX_BYTES then return nil, "servers.json is larger than " .. CONFIG_MAX_BYTES .. " bytes" end
  local okD, decoded = pcall(noctalia.json.decode, raw)
  if not okD or type(decoded) ~= "table" then return nil, "servers.json is not a JSON object" end
  return validateServers(decoded)
end

-- per-server enabled toggles ride the mcp_servers state key (write: panel,
-- read: here); missing = enabled
local function enabledToggles()
  local t = noctalia.state.get(SK.mcp_servers)
  if type(t) == "table" then return t end
  return {}
end

-- Publish the panel-facing scan report (status per server + counts). The
-- records/schemas stay in the service VM; M.mcpTools is the service's copy.
function mcp.publish(result)
  if type(result) ~= "table" then return end
  noctalia.state.set(SK.mcp_status, {
    servers = result.servers or {},
    errors = result.errors or {},
    count = result.count or 0,
    scannedAt = result.scannedAt or os.time(),
    gate = result.gate,
    configError = result.configError,
    supported = result.supported == true,
  })
end

-- last-known roster cached for panel status ONLY (never published as schemas;
-- a dead server must not leave a stale roster the model could call into)
local function writeCache(result)
  local dir = configDir()
  if not dir then return end
  local function doWrite()
    noctalia.writeFile(dir .. "/" .. CACHE_FILE, noctalia.json.encode({
      scannedAt = result.scannedAt,
      count = result.count,
      servers = result.servers,
      errors = result.errors,
      gate = result.gate,
      configError = result.configError,
    }) or "{}")
  end
  -- PROTOCOL 18: the mkdir rides POST /fs/mkdir on the daemon
  if D.relay and D.relay.relayReady() then
    D.relay.relayPost("fs mkdir", "/fs/mkdir", { path = dir }, function() doWrite() end, { budget = 10, timeout_ms = defs.SYS_CMD_TIMEOUT_MS })
  else
    doWrite()
  end
end

-- Scan: read+validate config, then tools/list per enabled server (sequentially,
-- so each relay callback stays inside the ~25ms budget), publish the report,
-- stash M.mcpTools, call done(result). Gated on the RUNNING daemon protocol.
function mcp.scan(done)
  local result = {
    records = {}, schemas = {}, order = {}, servers = {}, errors = {},
    count = 0, scannedAt = os.time(),
  }
  local function finish()
    result.count = #result.order
    M.mcpTools = result
    mcp.publish(result)
    writeCache(result)
    if done then done(result) end
  end
  local config, cfgErr = loadConfig()
  if config == nil then
    result.configError = tostring(cfgErr)
    result.supported = mcpSupported()
    noctalia.log("esper: mcp scan: config rejected: " .. tostring(cfgErr))
    finish()
    return
  end
  if not mcpSupported() then
    -- honest gating: no live protocol-16 daemon -> zero tools, per-server status
    result.gate = "daemon 0.17+/protocol " .. PROTOCOL_MCP .. " required"
    result.supported = false
    for _, name in ipairs(config.order) do
      result.servers[name] = { enabled = config.servers[name].enabled, ok = false, error = result.gate }
    end
    noctalia.log("esper: mcp scan gated: " .. result.gate)
    finish()
    return
  end
  result.supported = true
  local toggles = enabledToggles()
  local seenIds = {}
  local function scanNext(i)
    if i > #config.order then finish() return end
    local name = config.order[i]
    local scfg = config.servers[name]
    -- the config's own enabled flag AND the panel toggle both apply
    local enabled = scfg.enabled and toggles[name] ~= false
    if not enabled then
      result.servers[name] = { enabled = false, ok = true, tools = 0, skipped = true }
      scanNext(i + 1)
      return
    end
    call(name, "tools/list", {}, { timeout_s = scfg.timeout_s }, function(ok, res)
      if ok then
        local tools = type(res) == "table" and type(res.tools) == "table" and res.tools or {}
        local daemonDropped = tonumber(type(res) == "table" and res["x-esper-dropped-tools"]) or 0
        if daemonDropped > 0 then
          table.insert(result.errors, {
            server = name,
            tool = "*",
            message = ("daemon dropped %d tool(s) from '%s' (per-server cap or over-64KB schema)"):format(daemonDropped, name),
          })
        end
        local n = 0
        for _, t in ipairs(tools) do
          if toolEntryOk(t) then
            local id = toolIdFor(name, t.name)
            if id == nil then
              table.insert(result.errors, { server = name, tool = t.name, message = "id longer than " .. ID_MAX .. " chars" })
            elseif seenIds[id] then
              table.insert(result.errors, { server = name, tool = t.name, message = "id '" .. id .. "' collides with another MCP tool" })
            else
              local desc = type(t.description) == "string" and t.description or ""
              desc = "(mcp:" .. name .. ") " .. truncUtf8(desc, DESC_MAX)
              local params = type(t.inputSchema) == "table" and t.inputSchema or { type = "object", properties = {} }
              -- a schema that would not encode (or is absurdly big) is skipped, not shipped
              local okEnc, enc = pcall(noctalia.json.encode, params)
              if not okEnc or type(enc) ~= "string" or #enc > 65536 then
                table.insert(result.errors, { server = name, tool = t.name, message = "inputSchema unusable or over 64 KB" })
              else
                seenIds[id] = true
                local rec = {
                  id = id, server = name, tool = t.name, tier = scfg.tier,
                  timeoutS = scfg.timeout_s, inputSchema = params,
                  description = desc,
                  schema = { type = "function", ["function"] = { name = id, description = desc, parameters = params } },
                }
                result.records[id] = rec
                table.insert(result.order, id)
                table.insert(result.schemas, rec.schema)
                n = n + 1
              end
            end
          else
            table.insert(result.errors, { server = name, tool = tostring(type(t) == "table" and t.name or "?"), message = "invalid tool entry in tools/list" })
          end
        end
        result.servers[name] = { enabled = true, ok = true, tools = n }
      else
        result.servers[name] = { enabled = true, ok = false, error = tostring(res) }
      end
      scanNext(i + 1)
    end)
  end
  scanNext(1)
end

-- ===== execution =====

local function argsPreview(args)
  local ok, enc = pcall(noctalia.json.encode, args)
  return truncUtf8(ok and type(enc) == "string" and enc or tostring(args), ARGS_PREVIEW)
end

-- a tools/call result -> the delivered text: content[] text parts joined, capped
-- and secret-scrubbed, then untrusted-wrapped like every other tool result
local function formatResult(res)
  if type(res) == "table" and type(res.content) == "table" then
    local parts = {}
    for _, p in ipairs(res.content) do
      if type(p) == "table" and p.type == "text" and type(p.text) == "string" then
        table.insert(parts, p.text)
      end
    end
    return truncUtf8(scrubSecrets(table.concat(parts, "\n")), RESULT_CAP)
  end
  local ok, enc = pcall(noctalia.json.encode, res)
  return truncUtf8(scrubSecrets(ok and type(enc) == "string" and enc or tostring(res)), RESULT_CAP)
end

local function execute(rec, args, deliver)
  setCurrentTool(rec.id .. ": " .. truncUtf8(scrubSecrets(argsPreview(args)), 80))
  call(rec.server, "tools/call", { name = rec.tool, arguments = args }, {
    timeout_s = rec.timeoutS,
    max_chars = RESULT_CAP, -- daemon flattens + caps; formatResult scrubs the small text
  }, function(ok, res)
    if not ok then
      deliver(untrustedWrap("MCP " .. rec.id, "MCP call failed: " .. tostring(res)))
      return
    end
    deliver(untrustedWrap("MCP " .. rec.id, formatResult(res)))
  end)
end

-- Tool entry from the service dispatch: validates, then auto-runs or proposes.
function mcp.run(name, args, tc, done)
  local rec = currentRecord(name)
  if rec == nil then
    done(tc, "Error: MCP tool '" .. tostring(name) .. "' is not in the live MCP roster (rescanned or daemon down); do not retry.")
    return
  end
  if type(args) ~= "table" then args = {} end
  local ok, err = validateArgs(rec, args)
  if not ok then
    done(tc, "Error: MCP tool '" .. rec.id .. "' was called with invalid arguments: " .. tostring(err) .. ".")
    return
  end
  if rec.tier == "auto" then
    execute(rec, args, function(text) done(tc, text) end)
    return
  end
  -- ask tier: the run_command/user_tool proposal banner contract, one queue
  setCurrentTool(rec.id .. " (needs approval): " .. truncUtf8(argsPreview(args), 80))
  local id = tostring(os.time()) .. "-" .. tostring(math.random(100000)) .. "-" .. tostring(tc.id)
  pushProposal({ id = id, kind = "mcp", toolId = rec.id, server = rec.server, tool = rec.tool, args = args, tcId = tc.id })
  done(tc, "MCP TOOL PENDING USER APPROVAL (banner at the bottom of the Esper panel): " .. rec.id .. " " .. argsPreview(args)
    .. "\nThis tool has NOT run and may never run." .. defs.APPROVAL_PENDING_TAIL)
end

-- Approval-time entry from the service's tool_approve watch: re-resolve the
-- record and re-validate against the CURRENT roster (a rescan or daemon
-- refresh between proposal and approval can change both), same philosophy as
-- the approval-time validateRunCmd re-check.
function mcp.runApproved(toolId, args, deliver)
  local rec = currentRecord(toolId)
  if rec == nil then
    deliver("MCP TOOL '" .. tostring(toolId) .. "' is not in the live MCP roster anymore (rescanned or daemon down). It did not run.")
    return
  end
  if type(args) ~= "table" then args = {} end
  local ok, err = validateArgs(rec, args)
  if not ok then
    deliver("MCP TOOL '" .. rec.id .. "' did not run: its arguments no longer validate (" .. tostring(err) .. ").")
    return
  end
  execute(rec, args, deliver)
end

-- Banner/notification preview for a pending mcp proposal: server + tool +
-- capped args, secrets scrubbed.
function mcp.preview(p)
  local server = type(p) == "table" and tostring(p.server or "") or ""
  local tool = type(p) == "table" and tostring(p.tool or "") or ""
  local args = type(p) == "table" and type(p.args) == "table" and p.args or {}
  return scrubSecrets("mcp " .. server .. " " .. tool .. " " .. argsPreview(args))
end

return mcp
end
