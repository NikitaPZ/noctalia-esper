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
local function mcp() return D.mcp end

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
  local mcpCmd
  if p.kind == "run" then
    pub.cmd = p.cmd
  elseif p.kind == "user_tool" then
    -- name + the substituted argv from the manifest on disk right now (the
    -- approval re-validates against the same manifest), secrets scrubbed
    userToolCmd = userTools().preview(p)
    pub.toolId = p.toolId
    pub.glyph = userTools().glyphFor(p.toolId)
    pub.cmd = userToolCmd
  elseif p.kind == "mcp" then
    -- server + tool + capped args preview from the live roster, secrets scrubbed
    mcpCmd = mcp().preview(p)
    pub.toolId = p.toolId
    pub.server = p.server
    pub.tool = p.tool
    pub.glyph = "plug"
    pub.cmd = mcpCmd
  elseif p.kind == "write" then
    pub.path = p.path
    pub.size = #tostring(p.content or "")
    pub.overwrite = p.overwrite == true
    pub.preview = truncUtf8(tostring(p.content or ""), 300)
  elseif p.kind == "edit" then
    pub.path = p.path
    if type(p.edits) == "table" and #p.edits > 1 then
      pub.editsCount = #p.edits
      local e1 = p.edits[1] or {}
      pub.preview = #p.edits .. " edits in one batch; first search: " .. truncUtf8(tostring(e1.search or ""), 150)
        .. "\nfirst replace: " .. truncUtf8(tostring(e1.replace or ""), 150)
    else
      local s, r = p.search, p.replace
      if type(p.edits) == "table" and #p.edits == 1 then s, r = p.edits[1].search, p.edits[1].replace end
      pub.preview = "search: " .. truncUtf8(tostring(s or ""), 150) .. "\nreplace: " .. truncUtf8(tostring(r or ""), 150)
    end
  end
  -- total pending proposals, so the panel banner and the toast can offer a
  -- single approve-all/reject-all instead of one prompt per queued item
  pub.queue = #q
  noctalia.state.set(SK.tool_proposal, pub)
  -- mirror the banner as a notification with action buttons (plugin_api 56),
  -- so approval also works with the panel closed; the buttons write the same
  -- tool_approve state key the banner writes, so the banner clears through
  -- the existing watch either way
  local isFile = p.kind == "write" or p.kind == "edit"
  local isEdit = p.kind == "edit"
  local isWrite = p.kind == "write"
  local isUserTool = p.kind == "user_tool"
  local isMcp = p.kind == "mcp"
  local actions = {
    { id = "approve", label = isEdit and "Apply edit" or (isWrite and "Write file" or (isMcp and "Run tool" or "Run")) },
    -- whole-queue actions, same contract as the banner's Approve-all button
    -- (tool_approve { all = true, ... }); always present so the single
    -- burst-start toast can clear the whole queue even though it was sent
    -- when the queue still had one entry
    { id = "approve_all", label = "Approve all" .. (#q > 1 and (" (" .. #q .. ")") or "") },
    { id = "reject", label = "Reject" },
    { id = "reject_all", label = "Reject all" },
  }
  -- toast policy: one toast per burst (the push that found an empty queue
  -- carries toast=true) plus one whenever the queue drains to a single pending
  -- proposal; a batch of N pushes must not fire N toasts at once
  if p.toast == true or #q == 1 then
    noctalia.notify("Esper",
      isFile and ("File " .. (isEdit and "edit" or "write") .. " approval requested: " .. tostring(p.path) .. (#q > 1 and (" (+" .. (#q - 1) .. " more pending)") or ""))
             or (isUserTool and ("Tool approval requested: " .. tostring(userToolCmd))
             or (isMcp and ("MCP tool approval requested: " .. tostring(mcpCmd))
             or ("Command approval requested: " .. tostring(p.cmd)))), {
      actions = actions,
      onAction = "onApprovalAction",
      context = tostring(p.id),
    })
  end
end

local function pushProposal(p)
  M.pendingProposals = M.pendingProposals or {}
  -- publishProposal toasts on the burst's first push only (see its toast
  -- policy), so a batch of N proposals fires one notification, not N
  p.toast = next(M.pendingProposals) == nil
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
