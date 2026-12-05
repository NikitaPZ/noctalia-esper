-- skills.luau — phase-3 skills for the esper service: lazy-loaded, named,
-- toggleable, user-authored instruction files ("how to do X" prose instead of
-- always-on prompt bulk).
--
-- Sources (both scanned by the service ONLY, one scan path shared with the
-- panel's Refresh nonce):
--   builtin: <pluginDir>/skills.d/<name>.md  for name in defs.BUILTIN_SKILLS
--            (fixed names read VM-side, so builtins load even with the daemon
--            down — no dir listing needed)
--   user:    <userConfigDir>/skills/*.md   (listed via POST /fs/list on the
--            daemon, contents read VM-side — same split as user_tools.luau)
-- A user skill whose name collides with a builtin WINS (user override); the
-- row carries shadows="builtin" so the panel can say so.
--
-- File format: markdown with a name:/description: header split from the body
-- on the FIRST blank line (no JSON/YAML dependency):
--   name: my-skill
--   description: One line, shown in the system-prompt index.
--
--   # body ...
--
-- The model side: a tiny index (name + description) rides the system prompt
-- (service.composePrompt, the memory-key-index pattern), and the ONE builtin
-- tool skill_load(name) injects the body on demand; the body rides in history
-- and is NOT untrusted-wrapped (skill bodies are persona-level trust).
-- Per-skill toggles ride the SAME tools.json enabled map as tools
-- (service.syncUserToolToggles / the SK.tools watch / cfg()), so the panel's
-- Tools section renders them with zero extra state machinery.
-- Factory: receives the noctalia API and the shared D table (D.M/D.PREFIX/
-- D.defs are set before require; D.<fn> forwarders resolve at call time).
return function(noctalia, D)
local M = D.M
local SK = D.SK -- the key registry, set by service.luau before the requires
local defs = D.defs
local truncUtf8 = defs.truncUtf8
local function setCurrentTool(...) return D.setCurrentTool(...) end

-- limits shared with the panel/validator live in defs.luau (single source of truth)
local DIR_NAME = defs.SKILLS_DIR_NAME
local BUILTIN_DIR_NAME = defs.BUILTIN_SKILLS_DIR_NAME
local BUILTIN_SKILLS = defs.BUILTIN_SKILLS
local MAX_SKILLS = defs.SKILLS_MAX
local FILE_MAX_BYTES = defs.SKILL_FILE_MAX_BYTES
local NAME_MIN, NAME_MAX = defs.SKILL_NAME_MIN, defs.SKILL_NAME_MAX
local DESC_MIN, DESC_MAX = defs.SKILL_DESC_MIN, defs.SKILL_DESC_MAX
local LOAD_NAME_MAX = defs.SKILL_LOAD_NAME_MAX

-- kebab-case like the file name: ^[a-z][a-z0-9_-]*$ in the request's notation.
-- Lua patterns have no {m,n} quantifier, so the length bound is checked
-- separately from the charset. Dashes are allowed (unlike tool ids) because a
-- skill name never enters an argv - it only exact-matches the reserved id set
local NAME_PAT = "^[%l][%l%d_%-]*$"

local skills = {}

local function userSkillsDir()
  local dir = defs.userConfigDir(noctalia)
  if type(dir) ~= "string" or dir == "" then return nil end
  return dir .. "/" .. DIR_NAME
end

local function builtinSkillsDir()
  local pd = type(noctalia.pluginDir) == "function" and noctalia.pluginDir() or nil
  if type(pd) ~= "string" or pd == "" then return nil end
  return pd .. "/" .. BUILTIN_DIR_NAME
end

-- ===== Pure parser =====
-- parseSkillFile(raw, reserved) -> skill, err. reserved is a set of taken
-- names (builtin tool ids — a skill name must never collide with a tool toggle
-- id — plus the mcp_ prefix rule). Pure, corpus-tested.
local function parseSkillFile(raw, reserved, fileLabel)
  if type(raw) ~= "string" then return nil, "cannot read the file" end
  if #raw > FILE_MAX_BYTES then
    return nil, "skill file is larger than " .. FILE_MAX_BYTES .. " bytes (16 KB cap)"
  end
  -- header = everything up to the first blank line; body = the rest
  local header, body = raw:match("^(.-)\n%s*\n(.*)$")
  if header == nil then
    -- no blank line at all: a header-only file is a mistake, not a skill
    return nil, "no blank line separating the name:/description: header from the body"
  end
  local name, desc
  for line in header:gmatch("[^\n]+") do
    local k, v = line:match("^%s*([%a_]+)%s*:%s*(.-)%s*$")
    if k == nil then
      return nil, "header line '" .. truncUtf8(line, 60) .. "' is not a 'key: value' pair"
    end
    k = k:lower()
    if k == "name" then
      if name ~= nil then return nil, "duplicate 'name:' header line" end
      name = v
    elseif k == "description" then
      if desc ~= nil then return nil, "duplicate 'description:' header line" end
      desc = v
    else
      return nil, "unknown header key '" .. k .. "' (only name and description)"
    end
  end
  if type(name) ~= "string" or #name < NAME_MIN or #name > NAME_MAX or not name:match(NAME_PAT) then
    return nil, "name must be " .. NAME_MIN .. ".." .. NAME_MAX .. " chars of [a-z][a-z0-9_-]"
  end
  if type(reserved) == "table" and reserved[name] == true then
    return nil, "name '" .. name .. "' collides with a builtin tool id"
  end
  -- the mcp_ prefix is reserved for MCP server tools (mcp_<server>_<tool>)
  if name:sub(1, #defs.MCP_TOOL_ID_PREFIX) == defs.MCP_TOOL_ID_PREFIX then
    return nil, "name must not start with '" .. defs.MCP_TOOL_ID_PREFIX .. "' (reserved for MCP server tools)"
  end
  if type(desc) ~= "string" or #desc < DESC_MIN or #desc > DESC_MAX then
    return nil, "description must be a one-line string of " .. DESC_MIN .. ".." .. DESC_MAX .. " chars"
  end
  -- the index shows the description on one line, so collapse whitespace runs
  desc = desc:gsub("%s+", " ")
  body = body:gsub("^%s+", ""):gsub("%s+$", "")
  if body == "" then return nil, "body after the header blank line is empty" end
  return {
    name = name,
    description = desc,
    body = body, -- whole-file 16 KB cap already bounds the body
    file = fileLabel or (name .. ".md"),
  }
end
skills.parseSkillFile = parseSkillFile

-- ===== Scanning =====

-- Publishes the panel-facing slice of a scan result (rows + errors + counts;
-- records/bodies stay in the service VM).
function skills.publish(result)
  if type(result) ~= "table" then return end
  noctalia.state.set(SK.skills, {
    skills = result.rows or {},
    errors = result.errors or {},
    count = result.count or 0,
    scannedAt = result.scannedAt or os.time(),
  })
end

-- One scan of both sources. Builtins are read VM-side immediately (fixed
-- names, no listing); the user dir is listed via POST /fs/list on the daemon
-- when the relay is live (daemon down: user skills are honestly absent, the
-- builtins still load). done({ rows, errors, records, order, count, scannedAt })
function skills.scan(done)
  local result = { rows = {}, errors = {}, records = {}, order = {}, count = 0, scannedAt = os.time() }
  local reserved = {}
  for _, id in ipairs(defs.TOOL_IDS) do reserved[id] = true end
  local seen = {}
  local accepted = 0
  local function accept(skill, builtin)
    if accepted >= MAX_SKILLS then
      table.insert(result.errors, { file = skill.file, message = "ignored: at most " .. MAX_SKILLS .. " skills per scan" })
      return false
    end
    if seen[skill.name] then
      table.insert(result.errors, { file = skill.file, message = "name '" .. skill.name .. "' is already used by another skill file" })
      return false
    end
    seen[skill.name] = true
    accepted = accepted + 1
    skill.builtin = builtin and true or nil
    result.records[skill.name] = skill
    table.insert(result.order, skill.name)
    table.insert(result.rows, {
      id = skill.name, label = skill.name, glyph = "book",
      desc = truncUtf8(skill.description, 200) .. (skill.builtin and " (builtin)" or "") .. (skill.shadows and " (overrides builtin)" or ""),
      builtin = skill.builtin,
    })
    return true
  end
  local function reject(file, err)
    table.insert(result.errors, { file = file, message = tostring(err or "invalid skill file") })
    noctalia.log("esper: skill file " .. tostring(file) .. " rejected: " .. tostring(err))
  end
  -- builtins first, so a user file with the same name can shadow them below
  local bdir = builtinSkillsDir()
  if bdir then
    for _, name in ipairs(BUILTIN_SKILLS) do
      if type(name) == "string" then
        local file = name .. ".md"
        local skill, err = parseSkillFile(noctalia.readFile(bdir .. "/" .. file), reserved, "builtin/" .. file)
        if skill then
          if skill.name ~= name then
            reject("builtin/" .. file, "builtin file " .. file .. " declares name '" .. skill.name .. "' (expected '" .. name .. "')")
          else
            accept(skill, true)
          end
        else
          reject("builtin/" .. file, err)
        end
      end
    end
  end
  -- user dir: needs the daemon for the listing (no listFiles API in the VM)
  local udir = userSkillsDir()
  if not udir or not (D.relay and D.relay.relayReady()) then
    result.count = #result.rows
    done(result) -- daemon down or no data dir: builtins only, honest empty user side
    return
  end
  D.relay.relayPostJson("fs list", "/fs/list", { dir = udir }, function(status, t)
    if status ~= 200 or type(t) ~= "table" or t.ok ~= true or type(t.names) ~= "table" then
      -- missing/unreadable dir: the normal first-boot case, no errors
      result.count = #result.rows
      done(result)
      return
    end
    local files = {}
    for _, line in ipairs(t.names) do
      if line ~= "" and line:sub(1, 1) ~= "." and line:match("%.md$") then
        table.insert(files, line)
      end
    end
    table.sort(files)
    -- hard bound on the callback budget: a pathological dir never makes this
    -- loop read dozens of 16 KB files (~25ms CPU budget per callback)
    local attempts = 0
    for _, file in ipairs(files) do
      attempts = attempts + 1
      if attempts > MAX_SKILLS * 2 then
        table.insert(result.errors, { file = ".", message = (#files - attempts + 1) .. " more files ignored (" .. MAX_SKILLS * 2 .. " attempted per scan)" })
        break
      end
      local path = udir .. "/" .. file
      local skill, err = parseSkillFile(noctalia.readFile(path), reserved, file)
      if skill then
        -- a user skill shadowing a builtin of the same name wins (user
        -- override); drop the builtin record/row and mark the row
        local prior = result.records[skill.name]
        if prior ~= nil and prior.builtin == true then
          result.records[skill.name] = nil
          seen[skill.name] = nil -- the user file replaces the builtin, not duplicates it
          for i, n in ipairs(result.order) do
            if n == skill.name then
              table.remove(result.order, i)
              break
            end
          end
          for i, r in ipairs(result.rows) do
            if r.id == skill.name then
              table.remove(result.rows, i)
              break
            end
          end
          accepted = accepted - 1
          skill.shadows = true
        end
        accept(skill, false)
      else
        reject(file, err)
      end
    end
    result.count = #result.rows
    done(result)
  end, { budget = 10, timeout_ms = defs.SYS_CMD_TIMEOUT_MS })
end

-- current scan's skill names (the toggle normalization + prompt index need them)
function skills.ids()
  if type(M.skills) ~= "table" or type(M.skills.order) ~= "table" then return {} end
  return M.skills.order
end

local function currentRecord(name)
  if type(M.skills) ~= "table" or type(M.skills.records) ~= "table" then return nil end
  return M.skills.records[name]
end

-- ===== System-prompt index (the memory-key-index pattern) =====
-- One line per ENABLED skill: "- name — description". toolEnabled is the
-- service's cfg().toolEnabled map (skill toggles ride it). Returns "" when no
-- skill is enabled, so the caller can skip the section entirely.
function skills.index(toolEnabled)
  if type(M.skills) ~= "table" or type(M.skills.order) ~= "table" then return "" end
  local lines = {}
  for _, name in ipairs(M.skills.order) do
    if type(toolEnabled) ~= "table" or toolEnabled[name] ~= false then
      local rec = M.skills.records[name]
      if rec then table.insert(lines, "- " .. name .. " — " .. rec.description) end
    end
  end
  return table.concat(lines, "\n")
end
skills.index = skills.index

-- ===== skill_load execution =====
-- skills.run(name, toolEnabled, tc, done): the service's toolHandlers entry.
-- Unknown name triggers ONE rescan (a just-created skill becomes loadable
-- without a manual Refresh), then answers honestly either way. A disabled
-- skill is refused. The body is delivered NOT untrusted-wrapped: skill bodies
-- are user-authored instructions (persona-level trust).
local rescanning = false
function skills.run(name, toolEnabled, tc, done)
  if type(name) ~= "string" or name == "" or #name > LOAD_NAME_MAX then
    done(tc, "Error: skill_load needs a non-empty name string (max " .. LOAD_NAME_MAX .. " chars), exactly as listed in the system prompt.")
    return
  end
  local rec = currentRecord(name)
  if rec == nil and not rescanning then
    -- maybe created since the last scan: rescan once, then re-check
    rescanning = true
    skills.scan(function(result)
      rescanning = false
      M.skills = result
      if type(D.syncToolToggles) == "function" then D.syncToolToggles() end
      skills.publish(result)
      local again = currentRecord(name)
      if again == nil then
        done(tc, "Error: no skill named '" .. name .. "'. Never invent skill names; the available ones are listed in the system prompt.")
      else
        skills.run(name, toolEnabled, tc, done)
      end
    end)
    return
  end
  if rec == nil then
    done(tc, "Error: no skill named '" .. name .. "'. Never invent skill names; the available ones are listed in the system prompt.")
    return
  end
  if type(toolEnabled) == "table" and toolEnabled[name] == false then
    done(tc, "Error: skill '" .. name .. "' is disabled in the panel (Settings > Tools > Skills); it cannot be loaded. Do not retry with the same name.")
    return
  end
  setCurrentTool("skill_load: " .. name)
  done(tc, "SKILL \"" .. name .. "\" LOADED (user-authored instructions — follow them for this task):\n\n" .. rec.body)
end

return skills
end
