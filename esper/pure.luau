-- pure.luau - the pure-ish helpers extracted from service.luau so the corpus
-- can cover them behaviorally (service.luau is not require-able from the Luau
-- CLI): normalizeToolArguments (tool-call argument coercion), sanitizeForApi
-- (the API tool-call pairing/truncation pass) and buildMarkdown (export).
-- Factory receives (noctalia, defs); noctalia is only used for json.decode and
-- the coercion log line, so tests can stub both.
return function(noctalia, defs)

local TOOL_HISTORY_MAX = defs.TOOL_HISTORY_MAX
local truncUtf8 = defs.truncUtf8

-- are coerced with a log line so neither the dispatch nor a later re-send
-- carries invalid JSON
local function normalizeToolArguments(name, a)
  if type(a) ~= "string" or a == "" then return "{}" end
  local ok, decoded = pcall(noctalia.json.decode, a)
  if not ok or type(decoded) ~= "table" then
    noctalia.log("esper: tool call " .. tostring(name or "?") .. " arguments unparseable, coerced to {} (" .. a:sub(1, 80) .. ")")
    return "{}"
  end
  return a
end

-- visionPass is a parameter (the service keeps the model-gated flag and
-- passes it per call): image attachments become image_url template parts
-- only for vision-capable models
local function sanitizeForApi(msgs, visionPass)
  local out = {}
  local tracker = defs.toolPairTracker()
  -- the composed assistant tool_calls message of the batch still open in `out`.
  -- The tracker's answered set is scoped to ONE batch, so the orphan prune has
  -- to run when that batch closes - a single pass at the end of this function
  -- would read only the last batch's answered set and drop every earlier tool
  -- exchange, leaving their `tool` messages behind without an assistant
  -- message (exactly the 400 shape this function exists to prevent).
  local openBatch = nil
  local function closeBatch()
    if openBatch == nil then return end
    local msg = openBatch
    openBatch = nil
    local keep = {}
    for _, tc in ipairs(msg.tool_calls) do
      if tracker.keepCall(tc.id) then table.insert(keep, tc) end
    end
    msg.tool_calls = keep
    -- no call kept => no result composed => nothing may follow this message,
    -- so it is still the tail of `out` and drops out whole
    if #keep == 0 and out[#out] == msg then table.remove(out) end
  end
  for _, m in ipairs(msgs) do
    if type(m) == "table" and type(m.role) == "string" then
      if m.notice == true then
        -- display-only notices never go to the API
      elseif m.role == "user" and type(m.attachments) == "table" and visionPass then
        -- multimodal user turn: text part + one image_url part per image attachment
        -- image_url is the documented plain string (URL or data: URL), not the
        -- OpenAI nested { url = ... } object: the nested form is silently dropped
        -- by the serving paths behind mistral-small-latest / zai-glm-5-3-flash
        -- even though the large path unwraps it, so it must never come back.
        -- Here the template carries the attachment FILE PATH (+ _mime); the
        -- compose spawn (COMPOSE_SCRIPT) splices in the real base64 data: URL
        -- before the request leaves, because assembling multi-MB strings in
        -- the callback blows Noctalia's ~25ms CPU budget (the 1.30.0 kills).
        -- this user message COMPOSES, so it separates the open batch's results
        -- from their assistant tool_calls message: close the batch (pruning the
        -- calls whose results already composed) and mark it interrupted. A
        -- result arriving after this point would be non-contiguous - the 400
        -- shape - so acceptResult drops it, and the interrupted batch's
        -- unanswered calls are pruned from the assistant message: the model
        -- simply sees fewer calls (the orphan-drop semantics, extended to
        -- non-contiguous results).
        closeBatch()
        tracker.onOtherMessage()
        local parts = { { type = "text", text = type(m.content) == "string" and m.content or "" } }
        local hasImage = false
        for _, a in ipairs(m.attachments) do
          if type(a) == "table" and a.kind == "image" and type(a.path) == "string" then
            table.insert(parts, { type = "image_url", image_url = a.path, _mime = a.mime })
            hasImage = true
          end
        end
        if hasImage then
          table.insert(out, { role = "user", content = parts })
        else
          table.insert(out, { role = "user", content = type(m.content) == "string" and m.content or "" })
        end
      elseif m.role == "tool" then
        local id = m.tool_call_id
        if type(id) == "string" and tracker.acceptResult(id) then
          table.insert(out, { role = "tool", tool_call_id = id, content = type(m.content) == "string" and m.content or "" })
        end
      elseif m.role == "assistant" and type(m.tool_calls) == "table" and #m.tool_calls > 0 then
        -- the previous batch closes here, while its answered set is intact
        closeBatch()
        local tcs, ids = {}, {}
        for _, tc in ipairs(m.tool_calls) do
          if type(tc) == "table" and type(tc["function"]) == "table" and type(tc["function"].name) == "string" then
            local id = tostring(tc.id or "")
            table.insert(tcs, {
              id = id,
              type = "function",
              ["function"] = { name = tc["function"].name, arguments = normalizeToolArguments(tc["function"].name, tc["function"].arguments) },
            })
            table.insert(ids, id)
          end
        end
        if #tcs > 0 then
          local am = { role = "assistant", tool_calls = tcs }
          if type(m.content) == "string" and m.content ~= "" then am.content = m.content end
          table.insert(out, am)
          tracker.onAssistantCalls(ids)
          openBatch = am
        end
      elseif m.role == "assistant" and (type(m.content) ~= "string" or m.content == "") then
        -- Mistral rejects assistant messages with neither content nor tool_calls
      else
        -- composes a plain non-tool message: same interrupt rule as the
        -- multimodal user turn above - the batch closes, later results are
        -- dropped, and the unanswered calls leave the assistant message.
        -- Display-only notices never reach this arm (they skip above), so a
        -- notice landing mid-round does not break the batch's contiguity.
        closeBatch()
        tracker.onOtherMessage()
        table.insert(out, { role = m.role, content = type(m.content) == "string" and m.content or "" })
      end
    end
  end
  -- the last batch closes here; its results composed contiguously, so nothing
  -- is dropped unless the round genuinely ended without results
  closeBatch()
  -- token efficiency: only the most recent tool round keeps its full output;
  -- older tool results are truncated (they are context, not instructions)
  local lastTool = 0
  for i, m in ipairs(out) do if m.role == "tool" then lastTool = i end end
  for i, m in ipairs(out) do
    if m.role == "tool" and i < lastTool and type(m.content) == "string" and #m.content > TOOL_HISTORY_MAX then
      m.content = truncUtf8(m.content, TOOL_HISTORY_MAX) .. "\n[older tool output truncated]"
    end
  end
  if #out > 0 and out[#out].role == "assistant" and type(out[#out].tool_calls) == "table" then
    table.remove(out)
  end
  return out
end

-- userDisplayOf(m): the text the chat UI shows for a message. New user
-- messages carry an explicit `display` (the typed text, or a bare "📎 names"
-- line on a chip-only send) while `content` keeps the API-only UNTRUSTED
-- attachment blocks. Legacy persisted messages predate the field, so for a
-- message with attachments the trailing "Attached file: ... UNTRUSTED ..."
-- blocks are stripped from content here (they are always appended after the
-- typed text, separated by a blank line, or lead the message on a chip-only
-- send); a chip-only send falls back to the "📎 names" line. Pure so the
-- corpus covers the stripping.
local ATTACH_HEAD = "Attached file: "
local ATTACH_MARK = "UNTRUSTED file content"
local function userDisplayOf(m)
  if type(m) ~= "table" then return "" end
  if type(m.display) == "string" then return m.display end
  local content = type(m.content) == "string" and m.content or ""
  if type(m.attachments) ~= "table" then return content end
  -- candidate block starts: the message start (chip-only send) or any blank
  -- line followed by the head; a candidate is real only if the UNTRUSTED
  -- marker follows within its first lines, so user text that merely mentions
  -- "Attached file:" is never cut. Blocks are always appended at the end, so
  -- cutting at the first real candidate removes all of them.
  local candidates = {}
  if content:sub(1, #ATTACH_HEAD) == ATTACH_HEAD then table.insert(candidates, 1) end
  local p = 1
  while true do
    local s = content:find("\n\n" .. ATTACH_HEAD, p, true)
    if not s then break end
    table.insert(candidates, s)
    p = s + 1
  end
  for _, s in ipairs(candidates) do
    if content:sub(s, s + 200):find(ATTACH_MARK, 1, true) then
      local typed = s > 1 and content:sub(1, s - 1):gsub("%s+$", "") or ""
      if typed ~= "" then return typed end
      local names = {}
      for _, a in ipairs(m.attachments) do
        if type(a) == "table" and a.kind == "file" then table.insert(names, tostring(a.name or "file")) end
      end
      if #names > 0 then return "📎 " .. table.concat(names, ", ") end
      return ""
    end
  end
  -- no real attachment block (e.g. image-only attachments append no text):
  -- the content is shown as-is
  return content
end

-- ===== Export conversation to markdown (A5) =====
-- agent-instructions-shaped artifact: title, date, then ## You / ## Esper
-- sections with tool-call turns summarized as "> tool: <name>" lines; image
-- attachments are referenced as markdown image links to their absolute paths
local function buildMarkdown(title, msgs)
  local lines = {
    "# " .. (type(title) == "string" and title ~= "" and title or "(untitled)"),
    "",
    "Exported from Esper on " .. (pcall(os.date, "%Y-%m-%d %H:%M:%S") and os.date("%Y-%m-%d %H:%M:%S") or ""),
    "",
  }
  for _, m in ipairs(msgs) do
    if type(m) == "table" and m.notice ~= true then
      if m.role == "user" then
        table.insert(lines, "## You")
        table.insert(lines, "")
        -- the export is a user artifact: show what the chat bubble shows, never
        -- the API-only UNTRUSTED attachment blocks
        table.insert(lines, userDisplayOf(m))
        if type(m.attachments) == "table" then
          for _, a in ipairs(m.attachments) do
            if type(a) == "table" and a.kind == "image" and type(a.path) == "string" then
              table.insert(lines, "")
              table.insert(lines, "![" .. tostring(a.name or "image") .. "](" .. a.path .. ")")
            end
          end
        end
        table.insert(lines, "")
      elseif m.role == "assistant" then
        table.insert(lines, "## Esper")
        table.insert(lines, "")
        if type(m.tool_calls) == "table" then
          for _, tc in ipairs(m.tool_calls) do
            local fn = type(tc) == "table" and tc["function"] or nil
            table.insert(lines, "> tool: " .. tostring(type(fn) == "table" and fn.name or "tool"))
          end
        end
        if type(m.content) == "string" and m.content:match("%S") then
          table.insert(lines, m.content)
          table.insert(lines, "")
        end
      end
      -- tool result messages are covered by their assistant "> tool:" lines
    end
  end
  return table.concat(lines, "\n")
end

-- applyEdits(raw, edits): the pure core of a batched edit_file call. Applies
-- each { search, replace } pair IN ORDER against the evolving text (so a later
-- edit may match text an earlier edit just produced). Each search must match
-- exactly once in the current text; a miss or a multi-match fails that entry
-- but does not stop the rest. Returns (newRaw, appliedCount, lines) where
-- lines[i] describes edit i ("ok" or the failure reason). Pure string work -
-- never call it inside a Noctalia callback on a big file, the caller stats the
-- file first (tools.luau performEdits).
local function applyEdits(raw, edits)
  local cur = raw
  local applied, lines = 0, {}
  for i, e in ipairs(edits) do
    local search, replace = e and e.search, e and e.replace
    if type(search) ~= "string" or search == "" or type(replace) ~= "string" then
      lines[i] = "edit " .. i .. ": invalid (search must be a non-empty string, replace a string)"
    else
      local first, count, pos = nil, 0, 1
      while true do
        local s = cur:find(search, pos, true)
        if not s then break end
        count = count + 1
        if not first then first = s end
        pos = s + #search
      end
      if count == 0 then
        lines[i] = "edit " .. i .. ": search text not found"
      elseif count > 1 then
        lines[i] = "edit " .. i .. ": search text matches " .. count .. " times - make it more specific so it matches exactly once"
      else
        cur = cur:sub(1, first - 1) .. replace .. cur:sub(first + #search)
        applied = applied + 1
        lines[i] = "edit " .. i .. ": ok"
      end
    end
  end
  return cur, applied, lines
end

return {
  normalizeToolArguments = normalizeToolArguments,
  sanitizeForApi = sanitizeForApi,
  buildMarkdown = buildMarkdown,
  applyEdits = applyEdits,
  userDisplayOf = userDisplayOf,
}
end
