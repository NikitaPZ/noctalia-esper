-- user_tools.luau — user-defined manifest tools for the esper service.
-- A user drops <userConfigDir>/tools/<anything>.json manifests; the service
-- scans them and exposes each one to the model as an OpenAI function tool that
-- runs a FIXED argv through the existing spawned-command pipeline in tools.luau
-- (tools.luau runFixedArgv -> POST /exec/run argv, PROTOCOL 18): validated
-- argument values are substituted
-- into an argv array handed to the wrapper as positional parameters, never
-- interpolated into a shell string. Output is capped inside the spawned
-- process, secret-scrubbed and untrusted-wrapped like every other tool result.
-- No hardcoded per-tool Luau: everything tool-specific comes from the manifest.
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
-- the fixed-argv pipeline + untrusted marker live in tools.luau, so every
-- spawned command in the plugin goes through ONE implementation; resolved at
-- call time, so require order between the two modules stays free
local function toolsModule() return D.tools end

-- limits shared with the panel/validator live in defs.luau (single source of truth)
local DIR_NAME = defs.USER_TOOLS_DIR_NAME
local MAX_TOOLS = defs.USER_TOOLS_MAX
local MANIFEST_MAX_BYTES = defs.USER_MANIFEST_MAX_BYTES
local ARG_MAX = defs.USER_ARG_MAX
local ARGV_MAX = defs.USER_ARGV_MAX
local TIMEOUT_MIN_S = defs.USER_TIMEOUT_MIN_S
local TIMEOUT_MAX_S = defs.USER_TIMEOUT_MAX_S
local CAP_MIN = defs.USER_OUTPUT_CAP_MIN
local CAP_MAX = defs.USER_OUTPUT_CAP_MAX

-- manifest defaults (documented in README.md)
local DEFAULT_TIMEOUT_S = 10
local DEFAULT_OUTPUT_CAP = 4000
local DEFAULT_GLYPH = "terminal"
local GLYPH_MAX = 40
local DESC_MIN, DESC_MAX = 10, 300
local PROP_DESC_MAX = 200
local NAME_MIN, NAME_MAX = 3, 40
-- a single pre-substitution argv element longer than this is a mistake (the
-- wrapper passes each element as one positional parameter)
local ARGV_ELEMENT_MAX = 500
local PATTERN_MAX = 120
local PROP_NAME_MAX = 40

-- ^[a-z][a-z0-9_]{2,39}$ in the request's notation: Lua patterns have no {m,n}
-- quantifier, so the length bound is checked separately from the charset
local NAME_PAT = "^[%l][%l%d_]*$"
local PROP_NAME_PAT = "^[%a_][%w_]*$"
local GLYPH_PAT = "^[%l%d%-]+$"

local TOP_KEYS = {
  name = true, description = true, parameters = true, required = true,
  argv = true, tier = true, timeout_s = true, output_cap = true, glyph = true,
}
-- parameters carries only the schema shape; `required` is a TOP-LEVEL field so
-- a manifest cannot declare two different required lists
local PARAM_KEYS = { type = true, properties = true }
local PROP_KEYS = { type = true, description = true, maxLength = true, pattern = true }
local PROP_TYPES = { string = true, number = true, integer = true, boolean = true }
local TIERS = { ask = true, auto = true }

local userTools = {}

local function manifestDir()
  local dir = defs.userConfigDir(noctalia)
  if type(dir) ~= "string" or dir == "" then return nil end
  return dir .. "/" .. DIR_NAME
end

-- builtinIds is either the TOOL_IDS array or a set keyed by id; accept both so
-- the pure validator stays easy to call (tests pass a plain list)
local function isBuiltinId(name, builtinIds)
  if type(builtinIds) ~= "table" then return false end
  if builtinIds[name] == true then return true end
  for _, id in ipairs(builtinIds) do
    if id == name then return true end
  end
  return false
end

-- ===== Pure manifest validation =====
-- (decoded manifest table, builtin ids) -> validated tool table | nil, error.
-- Strict by design: an unknown key anywhere is an error, because a silently
-- ignored field is a manifest that does not do what it says.
local function validateManifest(data, builtinIds)
  if type(data) ~= "table" then return nil, "manifest must be a JSON object" end
  for k in pairs(data) do
    if type(k) ~= "string" or not TOP_KEYS[k] then
      return nil, "unknown key '" .. tostring(k) .. "'"
    end
  end

  local name = data.name
  if type(name) ~= "string" or #name < NAME_MIN or #name > NAME_MAX or not name:match(NAME_PAT) then
    return nil, "name must be " .. NAME_MIN .. ".." .. NAME_MAX .. " chars of [a-z][a-z0-9_]"
  end
  if isBuiltinId(name, builtinIds) then
    return nil, "name '" .. name .. "' collides with a builtin tool id"
  end
  -- the mcp_ prefix is reserved for MCP server tools (mcp_<server>_<tool>)
  if name:sub(1, #defs.MCP_TOOL_ID_PREFIX) == defs.MCP_TOOL_ID_PREFIX then
    return nil, "name must not start with '" .. defs.MCP_TOOL_ID_PREFIX .. "' (reserved for MCP server tools)"
  end

  local desc = data.description
  if type(desc) ~= "string" or #desc < DESC_MIN or #desc > DESC_MAX then
    return nil, "description must be a model-facing string of " .. DESC_MIN .. ".." .. DESC_MAX .. " chars"
  end

  local params = data.parameters
  if type(params) ~= "table" then return nil, "parameters must be an object" end
  for k in pairs(params) do
    if type(k) ~= "string" or not PARAM_KEYS[k] then
      return nil, "unknown key 'parameters." .. tostring(k) .. "' (required is a top-level field)"
    end
  end
  if params.type ~= nil and params.type ~= "object" then
    return nil, "parameters.type must be \"object\""
  end
  local propsIn = params.properties
  if propsIn == nil then propsIn = {} end
  if type(propsIn) ~= "table" then return nil, "parameters.properties must be an object" end

  -- sorted property names keep the schema, the argv placeholder set and the
  -- error messages deterministic (JSON object order is not)
  local propNames = {}
  for k in pairs(propsIn) do
    if type(k) ~= "string" or #k > PROP_NAME_MAX or not k:match(PROP_NAME_PAT) then
      return nil, "property name '" .. tostring(k) .. "' must match [a-zA-Z_][a-zA-Z0-9_]*"
    end
    table.insert(propNames, k)
  end
  table.sort(propNames)

  local props = {}
  for _, pname in ipairs(propNames) do
    local p = propsIn[pname]
    if type(p) ~= "table" then return nil, "property '" .. pname .. "' must be an object" end
    for k in pairs(p) do
      if type(k) ~= "string" or not PROP_KEYS[k] then
        return nil, "unknown key 'parameters.properties." .. pname .. "." .. tostring(k) .. "'"
      end
    end
    if not PROP_TYPES[p.type] then
      return nil, "property '" .. pname .. "'.type must be one of string, number, integer, boolean"
    end
    local pdesc = p.description
    if pdesc ~= nil and (type(pdesc) ~= "string" or #pdesc > PROP_DESC_MAX) then
      return nil, "property '" .. pname .. "'.description must be a string of at most " .. PROP_DESC_MAX .. " chars"
    end
    local maxLen = p.maxLength
    if maxLen ~= nil then
      if p.type ~= "string" then
        return nil, "property '" .. pname .. "'.maxLength is only allowed on string properties"
      end
      if type(maxLen) ~= "number" or maxLen < 1 or maxLen > 200 or maxLen ~= math.floor(maxLen) then
        return nil, "property '" .. pname .. "'.maxLength must be an integer 1..200"
      end
    end
    local pat = p.pattern
    if pat ~= nil then
      if p.type ~= "string" then
        return nil, "property '" .. pname .. "'.pattern is only allowed on string properties"
      end
      if type(pat) ~= "string" or pat == "" or #pat > PATTERN_MAX then
        return nil, "property '" .. pname .. "'.pattern must be a Lua string pattern of 1.." .. PATTERN_MAX .. " chars"
      end
      -- a LUA pattern (string.match), not a regex: reject anything that does
      -- not compile now instead of failing on every call later
      local okPat = pcall(string.match, "", pat)
      if not okPat then
        return nil, "property '" .. pname .. "'.pattern is not a valid Lua string pattern"
      end
    end
    table.insert(props, { name = pname, type = p.type, description = pdesc, maxLength = maxLen, pattern = pat })
  end

  local required = {}
  if data.required ~= nil then
    local reqIn = data.required
    if type(reqIn) ~= "table" or (#reqIn == 0 and next(reqIn) ~= nil) then
      return nil, "required must be an array of declared property names"
    end
    local seen = {}
    for i, v in ipairs(reqIn) do
      if type(v) ~= "string" then return nil, "required[" .. i .. "] must be a string" end
      if seen[v] then return nil, "required lists '" .. v .. "' twice" end
      if propsIn[v] == nil then
        return nil, "required names '" .. v .. "', which is not a declared property"
      end
      seen[v] = true
      table.insert(required, v)
    end
  end

  local argvIn = data.argv
  if type(argvIn) ~= "table" or #argvIn < 1 then return nil, "argv must be a non-empty array of strings" end
  if #argvIn > ARGV_MAX then return nil, "argv may hold at most " .. ARGV_MAX .. " elements" end
  local argv = {}
  local usesPlaceholder = false
  for i = 1, #argvIn do
    local el = argvIn[i]
    if type(el) ~= "string" then return nil, "argv[" .. i .. "] must be a string" end
    if #el > ARGV_ELEMENT_MAX then
      return nil, "argv[" .. i .. "] is longer than " .. ARGV_ELEMENT_MAX .. " chars"
    end
    local pos = 1
    while true do
      local s = el:find("{", pos, true)
      if not s then break end
      local e = el:find("}", s + 1, true)
      if not e then return nil, "argv[" .. i .. "] has an unclosed '{'" end
      local token = el:sub(s + 1, e - 1)
      if propsIn[token] == nil then
        return nil, "argv[" .. i .. "] uses {" .. token .. "}, which is not a declared property"
      end
      usesPlaceholder = true
      pos = e + 1
    end
    if (el:gsub("{[^{}]*}", "")):find("[{}]") then
      return nil, "argv[" .. i .. "] has a stray brace (placeholders are exactly {property})"
    end
    table.insert(argv, el)
  end
  -- a fully literal argv is a legit fixed-argv wrapper (e.g. `pactl
  -- get-default-sink`), but then a required property could never be passed
  if not usesPlaceholder and #required > 0 then
    return nil, "argv has no {placeholder}, so the required argument(s) "
      .. table.concat(required, ", ") .. " can never be passed"
  end

  local tier = data.tier
  if tier == nil then tier = "ask" end
  if not TIERS[tier] then return nil, "tier must be \"ask\" or \"auto\"" end

  local timeoutS = data.timeout_s
  if timeoutS == nil then timeoutS = DEFAULT_TIMEOUT_S end
  if type(timeoutS) ~= "number" or timeoutS < TIMEOUT_MIN_S or timeoutS > TIMEOUT_MAX_S then
    return nil, "timeout_s must be a number " .. TIMEOUT_MIN_S .. ".." .. TIMEOUT_MAX_S
  end

  local cap = data.output_cap
  if cap == nil then cap = DEFAULT_OUTPUT_CAP end
  if type(cap) ~= "number" or cap < CAP_MIN or cap > CAP_MAX then
    return nil, "output_cap must be a number " .. CAP_MIN .. ".." .. CAP_MAX
  end

  local glyph = data.glyph
  if glyph == nil then glyph = DEFAULT_GLYPH end
  if type(glyph) ~= "string" or glyph == "" or #glyph > GLYPH_MAX or not glyph:match(GLYPH_PAT) then
    return nil, "glyph must be a Tabler glyph name ([a-z0-9-], at most " .. GLYPH_MAX .. " chars)"
  end

  local requiredSet = {}
  for _, r in ipairs(required) do requiredSet[r] = true end

  -- model-facing schema in the exact shape of the defs.TOOLS entries. A
  -- Lua-pattern property ships its constraint inside the description instead of
  -- a JSON-Schema "pattern": the API would read that as a regex and may reject
  -- it (or the model would send regex-shaped values).
  local schemaProps = {}
  for _, p in ipairs(props) do
    local sp = { type = p.type }
    local sdesc = p.description or ""
    if p.pattern then
      local note = "Must match this Lua string pattern: " .. p.pattern
      sdesc = sdesc ~= "" and (sdesc .. " " .. note) or note
    end
    if sdesc ~= "" then sp.description = sdesc end
    if p.maxLength then sp.maxLength = p.maxLength end
    schemaProps[p.name] = sp
  end
  local schemaParams = { type = "object", properties = schemaProps }
  if #required > 0 then schemaParams.required = required end

  return {
    name = name,
    description = desc,
    argv = argv,
    tier = tier,
    timeoutMs = math.floor((tonumber(timeoutS) or DEFAULT_TIMEOUT_S) * 1000),
    outputCap = math.floor(tonumber(cap) or DEFAULT_OUTPUT_CAP),
    glyph = glyph,
    props = props,
    required = requiredSet,
    schema = {
      type = "function",
      ["function"] = { name = name, description = desc, parameters = schemaParams },
    },
    row = { id = name, label = name, glyph = glyph, desc = truncUtf8(desc, 200) },
  }
end
userTools.validateManifest = validateManifest

-- ===== Pure call-time validation + argv substitution =====

-- model-supplied arguments against a validated tool record. Pure.
-- Undeclared names are an ERROR (never silently dropped): a tool that quietly
-- ignores an argument would run something the model did not ask for.
local function validateArgs(tool, args)
  if args == nil then args = {} end
  if type(args) ~= "table" then return false, "arguments must be a JSON object" end
  local declared = {}
  for _, p in ipairs(tool.props) do declared[p.name] = p end
  for k in pairs(args) do
    if type(k) ~= "string" or declared[k] == nil then
      return false, "'" .. tostring(k) .. "' is not a declared argument of this tool"
    end
  end
  for _, p in ipairs(tool.props) do
    local v = args[p.name]
    if v == nil then
      if tool.required[p.name] then return false, "missing required argument '" .. p.name .. "'" end
    elseif p.type == "string" then
      if type(v) ~= "string" then return false, "argument '" .. p.name .. "' must be a string" end
      if #v > ARG_MAX then
        return false, "argument '" .. p.name .. "' is longer than " .. ARG_MAX .. " chars"
      end
      if p.maxLength and #v > p.maxLength then
        return false, "argument '" .. p.name .. "' is longer than " .. p.maxLength .. " chars"
      end
      if p.pattern then
        local okm, m = pcall(string.match, v, p.pattern)
        if not okm or m == nil then
          return false, "argument '" .. p.name .. "' does not match the required pattern"
        end
      end
    elseif p.type == "boolean" then
      if type(v) ~= "boolean" then return false, "argument '" .. p.name .. "' must be a boolean" end
    else -- number / integer
      local n = tonumber(v)
      if type(v) ~= "number" or n == nil then return false, "argument '" .. p.name .. "' must be a number" end
      if p.type == "integer" and n ~= math.floor(n) then
        return false, "argument '" .. p.name .. "' must be an integer"
      end
    end
  end
  return true
end
userTools.validateArgs = validateArgs

-- validated values into the argv template: numbers/booleans via tostring, no
-- quoting games (the array is positional argv, never a shell string). A
-- placeholder for an omitted OPTIONAL property is an error rather than an
-- empty argument, so a tool can never be called with a silently blank token.
local function buildArgv(tool, args)
  if type(args) ~= "table" then args = {} end
  local argv = {}
  for i, tpl in ipairs(tool.argv) do
    local missing
    local out = tpl:gsub("{(%a[%w_]*)}", function(prop)
      local v = args[prop]
      if v == nil then
        missing = prop
        return ""
      end
      return tostring(v)
    end)
    if missing then
      return nil, "argument '" .. missing .. "' is needed by argv[" .. i .. "] but was not provided"
    end
    argv[i] = out
  end
  return argv
end
userTools.buildArgv = buildArgv

-- ===== Scanning <userConfigDir>/tools =====

-- Publishes the panel-facing slice of a scan result (rows + errors + counts;
-- argv/records/schemas stay in the service VM).
function userTools.publish(result)
  if type(result) ~= "table" then return end
  noctalia.state.set(SK.tools_user, {
    tools = result.tools or {},
    errors = result.errors or {},
    count = result.count or 0,
    scannedAt = result.scannedAt or os.time(),
  })
end

-- Scans the manifest dir: `ls -1 -- <dir>` like tools.luau toolListDir (there is
-- no listFiles API), then readFile + json.decode each *.json. A missing dir is
-- the normal first-boot case: zero tools, zero errors. Manifests are capped at
-- 16 KB, so decoding in the VM stays inside the callback budget; a broken file
-- becomes a per-file error entry instead of killing the scan.
-- done({ tools, errors, records, order, schemas, count, scannedAt })
function userTools.scan(done)
  local result = { tools = {}, errors = {}, records = {}, order = {}, schemas = {}, count = 0, scannedAt = os.time() }
  local dir = manifestDir()
  if not dir then
    done(result)
    return
  end
  -- PROTOCOL 18: the dir listing rides POST /fs/list on the daemon
  if not (D.relay and D.relay.relayReady()) then
    done(result) -- daemon down: no tools, no errors (honest empty scan)
    return
  end
  D.relay.relayPostJson("fs list", "/fs/list", { dir = dir }, function(status, t)
    if status ~= 200 or type(t) ~= "table" or t.ok ~= true or type(t.names) ~= "table" then
      -- missing/unreadable dir: no tools, no errors
      done(result)
      return
    end
    local files = {}
    for _, line in ipairs(t.names) do
      if line ~= "" and line:sub(1, 1) ~= "." and line:match("%.json$") then
        table.insert(files, line)
      end
    end
    table.sort(files)
    -- a manifest name must not shadow another manifest's file name (basename),
    -- so one file can never look like it belongs to a different tool
    local fileByName = {}
    for _, f in ipairs(files) do
      local base = f:gsub("%.json$", "")
      if fileByName[base] == nil then fileByName[base] = f end
    end
    local builtin = {}
    for _, id in ipairs(defs.TOOL_IDS) do builtin[id] = true end
    local seenNames = {}
    local accepted = 0
    local attempts = 0
    for _, file in ipairs(files) do
      -- hard bound on the callback budget: a pathological dir never makes this
      -- loop read dozens of 16 KB files (~25ms CPU budget per callback)
      attempts = attempts + 1
      if attempts > MAX_TOOLS * 2 then
        table.insert(result.errors, { file = ".", message = (#files - attempts + 1) .. " more files ignored (" .. MAX_TOOLS * 2 .. " attempted per scan)" })
        break
      end
      if accepted >= MAX_TOOLS then
        table.insert(result.errors, { file = file, message = "ignored: at most " .. MAX_TOOLS .. " manifests per scan" })
      else
        local path = dir .. "/" .. file
        local tool, err
        local raw = noctalia.readFile(path)
        if type(raw) ~= "string" then
          err = "cannot read the file"
        elseif #raw > MANIFEST_MAX_BYTES then
          err = "manifest is larger than " .. MANIFEST_MAX_BYTES .. " bytes"
        else
          local okDecode, decoded = pcall(noctalia.json.decode, raw)
          if not okDecode or type(decoded) ~= "table" then
            err = "not a JSON object"
          else
            tool, err = validateManifest(decoded, builtin)
            if tool then
              if seenNames[tool.name] then
                tool, err = nil, "name '" .. tool.name .. "' is already used by another manifest"
              elseif fileByName[tool.name] ~= nil and fileByName[tool.name] ~= file then
                tool, err = nil, "name '" .. tool.name .. "' collides with the file " .. fileByName[tool.name]
              end
            end
          end
        end
        if tool then
          seenNames[tool.name] = true
          accepted = accepted + 1
          result.records[tool.name] = tool
          table.insert(result.order, tool.name)
          table.insert(result.tools, tool.row)
          table.insert(result.schemas, tool.schema)
        else
          table.insert(result.errors, { file = file, message = tostring(err or "invalid manifest") })
          noctalia.log("esper: user tool manifest " .. file .. " rejected: " .. tostring(err))
        end
      end
    end
    result.count = #result.tools
    done(result)
  end, { budget = 10, timeout_ms = defs.SYS_CMD_TIMEOUT_MS })
end

-- current scan's tool names (the toggle normalization + prompt list need them)
function userTools.ids()
  if type(M.userTools) ~= "table" or type(M.userTools.order) ~= "table" then return {} end
  return M.userTools.order
end

local function currentRecord(name)
  if type(M.userTools) ~= "table" or type(M.userTools.records) ~= "table" then return nil end
  return M.userTools.records[name]
end

function userTools.glyphFor(name)
  local rec = currentRecord(name)
  return rec ~= nil and rec.glyph or DEFAULT_GLYPH
end

-- ===== Execution =====

-- Run one validated argv through the fixed-argv pipeline. deliver(text) gets
-- the tool result. argv[1] must exist on PATH: every spawned-command tool in
-- the plugin degrades instead of failing when its binary is missing.
local function execute(rec, argv, deliver)
  local tools = toolsModule()
  local bin = argv[1]
  if type(bin) ~= "string" or bin == "" then
    deliver("Error: user tool '" .. rec.name .. "' has no command in its argv.")
    return
  end
  if not noctalia.commandExists(bin) then
    deliver("Error: user tool '" .. rec.name .. "' needs '" .. bin .. "', which is not on PATH.")
    return
  end
  local summary = bin
  for i = 2, math.min(#argv, 3) do summary = summary .. " " .. argv[i] end
  -- the status line and the result both echo substituted arguments, so they are
  -- scrubbed here too (runFixedArgv scrubs stdout, not the argv echo)
  setCurrentTool(rec.name .. ": " .. truncUtf8(scrubSecrets(summary), 80))
  tools.runFixedArgv(argv, function(out, err, code, timedOut)
    local body = scrubSecrets(tools.formatCmdOutput(argv, out, err, code))
    if timedOut then body = body .. "\n[timed out after " .. tostring(math.floor(rec.timeoutMs / 1000)) .. "s]" end
    deliver(tools.untrustedWrap("USER TOOL " .. rec.name, body))
  end, rec.timeoutMs, rec.outputCap)
end

-- Tool entry from the service dispatch: validates, then auto-runs or proposes.
function userTools.run(name, args, tc, done)
  local rec = currentRecord(name)
  if rec == nil then
    done(tc, "Error: user tool '" .. tostring(name) .. "' is no longer available; it may have been removed by a rescan, do not retry.")
    return
  end
  if args == nil then args = {} end
  if type(args) ~= "table" then args = {} end
  local ok, err = validateArgs(rec, args)
  if not ok then
    done(tc, "Error: user tool '" .. rec.name .. "' was called with invalid arguments: " .. tostring(err) .. ".")
    return
  end
  local argv, argvErr = buildArgv(rec, args)
  if not argv then
    done(tc, "Error: user tool '" .. rec.name .. "' was called with invalid arguments: " .. tostring(argvErr) .. ".")
    return
  end
  if rec.tier == "auto" then
    execute(rec, argv, function(text) done(tc, text) end)
    return
  end
  -- ask tier: the run_command proposal banner contract, one queue
  setCurrentTool(rec.name .. " (needs approval): " .. truncUtf8(table.concat(argv, " "), 80))
  local id = tostring(os.time()) .. "-" .. tostring(math.random(100000)) .. "-" .. tostring(tc.id)
  pushProposal({ id = id, kind = "user_tool", toolId = rec.name, args = args, tcId = tc.id })
  done(tc, "USER TOOL PENDING USER APPROVAL (banner at the bottom of the Esper panel): " .. truncUtf8(table.concat(argv, " "), 200)
    .. "\nThis tool has NOT run and may never run. Never assume its outcome, do not retry or re-propose it, and do not build the rest of your answer on its result. If you cannot answer without its output, stop here and tell the user you are waiting for their decision in the panel.")
end

-- Approval-time entry from the service's tool_approve watch. The argv is
-- rebuilt from the manifest on disk NOW, not from proposal time: a hot reload,
-- a rescan or an edited file can all change it, so what runs is what validates
-- at this moment (same philosophy as the approval-time validateRunCmd re-check).
function userTools.runApproved(name, args, deliver)
  local rec = currentRecord(name)
  if rec == nil then
    deliver("USER TOOL '" .. tostring(name) .. "' is no longer available; it may have been removed by a rescan. It did not run.")
    return
  end
  if type(args) ~= "table" then args = {} end
  local ok, err = validateArgs(rec, args)
  if ok then
    local argv, argvErr = buildArgv(rec, args)
    if argv then
      execute(rec, argv, deliver)
      return
    end
    err = argvErr
  end
  deliver("USER TOOL '" .. rec.name .. "' did not run: its arguments no longer validate against the current manifest ("
    .. tostring(err) .. ").")
end

-- Banner/notification preview for a pending user-tool proposal: name plus the
-- substituted argv computed against the current manifest, secrets scrubbed.
function userTools.preview(p)
  local name = type(p) == "table" and tostring(p.toolId or "") or ""
  local rec = currentRecord(name)
  if rec == nil then return name .. " (manifest no longer available)" end
  local args = type(p.args) == "table" and p.args or {}
  if not validateArgs(rec, args) then return rec.name .. " (arguments no longer valid)" end
  local argv = buildArgv(rec, args)
  if not argv then return rec.name .. " (arguments no longer valid)" end
  return scrubSecrets(rec.name .. ": " .. table.concat(argv, " "))
end

return userTools
end
