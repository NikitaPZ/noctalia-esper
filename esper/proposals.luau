-- proposals.luau — the pending tool-proposal approval queue, extracted from
-- service.luau. M.pendingProposals is an ordered queue; the published
-- esper.tool_proposal slot always shows the OLDEST unresolved proposal and the
-- approval watch advances to the next one. Cross-module calls (user_tools
-- preview/glyph) go through D.* forwarders resolved at call time.
return function(noctalia, D)

local M = D.M
local SK = D.SK -- the key registry, set by service.luau before the requires
local defs = D.defs
local truncUtf8 = defs.truncUtf8
local function userTools() return D.userTools end

-- ===== Pending tool proposals (approval queue) =====
-- M.pendingProposals is an ordered queue (array); a single slot would drop all
-- but the last proposal when the model proposes several commands/writes in one
-- tool batch. The panel banner (esper.tool_proposal) always shows the OLDEST
-- unresolved proposal; approving/rejecting advances to the next one.
local function publishProposal()
  local q = M.pendingProposals or {}
  local p = q[1]
  if type(p) ~= "table" then
    noctalia.state.set(SK.tool_proposal, false)
    return
  end
  local pub = { id = p.id, kind = p.kind }
  local userToolCmd
  if p.kind == "run" then
    pub.cmd = p.cmd
  elseif p.kind == "user_tool" then
    -- name + the substituted argv from the manifest on disk right now (the
    -- approval re-validates against the same manifest), secrets scrubbed
    userToolCmd = userTools().preview(p)
    pub.toolId = p.toolId
    pub.glyph = userTools().glyphFor(p.toolId)
    pub.cmd = userToolCmd
  elseif p.kind == "write" then
    pub.path = p.path
    pub.size = #tostring(p.content or "")
    pub.overwrite = p.overwrite == true
    pub.preview = truncUtf8(tostring(p.content or ""), 300)
  elseif p.kind == "edit" then
    pub.path = p.path
    pub.preview = "search: " .. truncUtf8(tostring(p.search or ""), 150) .. "\nreplace: " .. truncUtf8(tostring(p.replace or ""), 150)
  end
  noctalia.state.set(SK.tool_proposal, pub)
  -- mirror the banner as a notification with action buttons (plugin_api 56),
  -- so approval also works with the panel closed; the buttons write the same
  -- tool_approve state key the banner writes, so the banner clears through
  -- the existing watch either way
  local isFile = p.kind == "write" or p.kind == "edit"
  local isEdit = p.kind == "edit"
  local isWrite = p.kind == "write"
  local isUserTool = p.kind == "user_tool"
  noctalia.notify("Esper",
    isFile and ("File " .. (isEdit and "edit" or "write") .. " approval requested: " .. tostring(p.path))
           or (isUserTool and ("Tool approval requested: " .. tostring(userToolCmd))
           or ("Command approval requested: " .. tostring(p.cmd))), {
    actions = {
      { id = "approve", label = isEdit and "Apply edit" or (isWrite and "Write file" or "Run") },
      { id = "reject", label = "Reject" },
    },
    onAction = "onApprovalAction",
    context = tostring(p.id),
  })
end

local function pushProposal(p)
  M.pendingProposals = M.pendingProposals or {}
  for i, q in ipairs(M.pendingProposals) do
    if q.id == p.id then table.remove(M.pendingProposals, i) break end
  end
  table.insert(M.pendingProposals, p)
  publishProposal()
end


return {
  publishProposal = publishProposal,
  pushProposal = pushProposal,
}
end
