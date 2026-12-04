-- effort.luau — per-model reasoning effort (panel dropdown, effort.json),
-- extracted from service.luau: the persisted per-model choice (M.effortFor),
-- load/save of effort.json, the learned-unsupported set, and the 400-driven
-- learnEffortRejection. Cross-module calls ride D.* forwarders.
return function(noctalia, D)

local M = D.M
local SK = D.SK
local defs = D.defs
local function addNotice(...) return D.addNotice(...) end

-- reasoning effort (panel dropdown, effort.json): "default" omits the API
-- parameter; which values a model accepts comes from the defs.luau MODEL_PRESETS
-- ladder for that model id. Effort is chosen PER MODEL: the file carries
-- `efforts` = { [modelId] = value } (an old file with only the global `effort`
-- string migrates into the current model's slot), plus `unsupported` = effort
-- values a model has rejected with a 400 naming reasoning_effort (learned at
-- runtime, see learnEffortRejection).
local EFFORT_FILE = "effort.json"
local EFFORT_VALUES = { low = true, medium = true, high = true, max = true }
local EFFORT_RETRY_MAX = 4 -- distinct non-default values; a turn can need one learn+retry per value before "default" succeeds

-- per-model effort lookup: the persisted choice for this model, else the
-- matching preset's recommendedEffort, else "default"
M.effortFor = function(modelId)
  local v = type(M.efforts) == "table" and M.efforts[modelId] or nil
  if type(v) == "string" and (v == "default" or EFFORT_VALUES[v]) then return v end
  local p = defs.presetFor(modelId)
  if p and type(p.recommendedEffort) == "string" then return p.recommendedEffort end
  return "default"
end

-- publish the learned unsupported set to the panel; the bump counter
-- guarantees the watch fires even when the table shape is unchanged
local function publishEffortLearned()
  M.effortLearnedBump = (M.effortLearnedBump or 0) + 1
  noctalia.state.set(SK.effort_learned, {
    bump = M.effortLearnedBump,
    unsupported = M.effortUnsupported,
  })
end

local function loadEffort()
  M.efforts = {}
  M.effortUnsupported = {}
  local dir = noctalia.pluginDataDir()
  if type(dir) == "string" and dir ~= "" then
    local raw = noctalia.readFile(dir .. "/" .. EFFORT_FILE)
    local data = type(raw) == "string" and noctalia.json.decode(raw) or nil
    if type(data) == "table" then
      -- per-model efforts: { [modelId] = "default" | low | medium | high | max }
      if type(data.efforts) == "table" then
        for modelId, v in pairs(data.efforts) do
          if type(modelId) == "string" and type(v) == "string"
            and (v == "default" or EFFORT_VALUES[v]) then
            M.efforts[modelId] = v
          end
        end
      end
      -- migration: an old effort.json with only the global `effort` string
      -- becomes the current model's slot (cfg() is not in scope here yet, so
      -- read the raw setting with the same default)
      if type(data.effort) == "string"
        and (data.effort == "default" or EFFORT_VALUES[data.effort]) then
        local cur = noctalia.state.get(SK.model)
        if type(cur) ~= "string" or cur == "" then
          cur = noctalia.getConfig("model")
          if type(cur) ~= "string" or cur == "" then cur = defs.PROVIDER.chatModelDefault end
        end
        if type(cur) == "string" and cur ~= "" then M.efforts[cur] = data.effort end
      end
      -- tolerant decode: `unsupported` is optional in old effort.json files
      if type(data.unsupported) == "table" then
        for modelId, set in pairs(data.unsupported) do
          if type(modelId) == "string" and type(set) == "table" then
            local clean = {}
            for k in pairs(set) do if EFFORT_VALUES[k] then clean[k] = true end end
            M.effortUnsupported[modelId] = clean
          end
        end
      end
    end
  end
  local cur = noctalia.state.get(SK.model)
  noctalia.state.set(SK.reasoning_effort, M.effortFor(cur))
  publishEffortLearned()
end

local function saveEffort()
  local dir = noctalia.pluginDataDir()
  if type(dir) ~= "string" or dir == "" then return end
  noctalia.writeFile(dir .. "/" .. EFFORT_FILE, noctalia.json.encode({
    efforts = M.efforts,
    unsupported = M.effortUnsupported,
  }) or "{}")
end

-- A 400 whose message names the reasoning_effort parameter (never inferred
-- from a bare 400) teaches that the current model rejects the current effort
-- value: record it, snap the CURRENT MODEL's slot to the highest
-- still-supported option for the model (default if none left), persist +
-- publish so the panel follows. Returns true when it learned something.
local function learnEffortRejection(model, detail)
  if type(detail) ~= "string" or detail == "" then return false end
  if not detail:lower():find("reasoning_effort", 1, true) then return false end
  local modelId = tostring(model or "")
  if modelId == "" then return false end
  local effort = M.effortFor(modelId)
  if type(effort) ~= "string" or effort == "default" or not EFFORT_VALUES[effort] then return false end
  local set = M.effortUnsupported[modelId]
  if type(set) ~= "table" then
    set = {}
    M.effortUnsupported[modelId] = set
  end
  -- loop safety: if this value was already learned, chatPass should not
  -- have sent it; a 400 naming it anyway (e.g. the mapped value failed,
  -- see profile map) teaches nothing new - bail out instead of snapping
  -- and retrying forever
  if set[effort] == true then return false end
  set[effort] = true
  -- highest still-supported option for this model by rank (default if none)
  local profile = defs.effortProfileFor(modelId)
  local next, nextRank = "default", defs.EFFORT_RANK.default
  for _, opt in ipairs(profile.options) do
    local r = defs.EFFORT_RANK[opt] or -1
    if not set[opt] and r > nextRank then next, nextRank = opt, r end
  end
  M.efforts[modelId] = next
  saveEffort()
  -- the existing watch sees v == M.effortFor(current model) and skips its own
  -- save; the panel watch re-renders the dropdown
  noctalia.state.set(SK.reasoning_effort, next)
  publishEffortLearned()
  addNotice("This model rejected reasoning effort \"" .. effort .. "\"; switched to \"" .. next .. "\".")
  noctalia.log("esper: " .. modelId .. " rejected reasoning_effort=" .. effort .. " (learned unsupported); switched to " .. next)
  return true
end


-- Reads plugin settings into a config table, mirroring the groups in plugin.toml.

return {
  EFFORT_RETRY_MAX = EFFORT_RETRY_MAX,
  EFFORT_VALUES = EFFORT_VALUES,
  loadEffort = loadEffort,
  saveEffort = saveEffort,
  learnEffortRejection = learnEffortRejection,
  publishEffortLearned = publishEffortLearned,
}
end
