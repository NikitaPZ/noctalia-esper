-- notify.luau — the notification seam + the stage-6c event handlers, extracted
-- from service.luau. notifyUser is the single delivery seam (shell
-- noctalia.notify, plugin_api 56 actions); notifyTurnDone toasts only while the
-- panel is closed; notifyFileWritten toasts write/edit landings. The daemon
-- event-bus line handler and the /reminders/due poll backstop live here too.
-- Cross-module calls ride D.* forwarders resolved at call time.
return function(noctalia, D)

local M = D.M
local SK = D.SK
local defs = D.defs
local tick = D.tick -- the update() task registry, set by service.luau before this require
local truncUtf8 = defs.truncUtf8
local function web() return D.web end
local function reminderSweep(...) return D.reminderSweep(...) end
local function daemonRelayReady() return D.daemonRelayReady() end

-- toast with Open / Show-in-folder actions when a write_file/edit_file
-- actually lands (plugin_api 56 notification actions + openPath/revealPath);
-- the tool result string carries the normalized path ("WROTE <path> (N bytes)")
local function notifyFileWritten(output)
  if type(output) ~= "string" then return end
  local path = output:match("^WROTE (.+) %(%d+ bytes%)$") or output:match("^EDITED (.+) %(%d+ bytes%)$")
  if not path then return end
  noctalia.notify("Esper", "Wrote " .. path, {
    actions = {
      { id = "open", label = "Open" },
      { id = "reveal", label = "Show in folder" },
    },
    onAction = "onFileAction",
    context = path,
  })
end

-- ===== Notification seam (B4 notify tool + A3 reminders) =====
-- Preference 1 of the spec: the shell's own notification API (the same
-- noctalia.notify primitive the file-write toast uses) posts a desktop
-- notification and works while the panel is closed; as of shell 5.7.0 there
-- is no separate IPC notification path, so this one function is the single
-- delivery seam both callers use. A fired notification is counted as "unseen"
-- until a panel opens (widget indicator).
local function notifyUser(title, body, opts)
  noctalia.notify("Esper", truncUtf8(tostring(title), defs.NOTIFY_TITLE_MAX)
    .. (type(body) == "string" and body ~= "" and (": " .. truncUtf8(body, defs.NOTIFY_BODY_MAX)) or ""), opts)
  M.noticesUnseen = (M.noticesUnseen or 0) + 1
  noctalia.state.set(SK.notices_unseen, M.noticesUnseen)
  return true
end

-- turn-end toast: a generation that ends while the chat panel is closed gets
-- a desktop notification with an Open-chat action (plugin_api 56). Only fires
-- when the panel is closed, so togglePanel in the action always opens it.
local function notifyTurnDone(title, body)
  if noctalia.state.get(SK.panel_open) == true then return end
  notifyUser(title, body, {
    actions = { { id = "open", label = "Open chat" } },
    onAction = "onReplyAction",
  })
end

-- ===== Stage 6c: the daemon event bus + the daemon-owned reminder clock =====
-- The daemon owns the CLOCK: it publishes reminder/rescan/sweep events on
-- GET /events and answers GET /reminders/due. The plugin owns the FIRING:
-- reminderSweep deletes the row first, which is what makes delivery exactly-once
-- whether the pushed event or the poll delivers it. The plugin's own tick sweep
-- stays the primary path - the daemon clock is the backstop for a stalled tick.

local function onDaemonEventLine(line)
  local payload = type(line) == "string" and line:match("^data:%s*({.*})%s*$") or nil
  if payload == nil then return end
  -- one small JSON object per line: budget-safe in the callback
  local ok, ev = pcall(noctalia.json.decode, payload)
  if not ok or type(ev) ~= "table" then return end
  local t = ev.type
  if t == "reminder" then
    reminderSweep(os.time()) -- fire from the plugin's table (row deleted first)
  elseif t == "rescan" then
    -- a tools/*.json manifest changed on disk: drive the existing rescan nonce
    noctalia.state.set(SK.tools_rescan, os.time())
  elseif t == "hello" then
    noctalia.log("esper: daemon events bus connected (protocol " .. tostring(ev.protocol) .. ")")
  end
  -- sweep/resync events carry no plugin-side action
end

-- The poll backstop on the existing tick: drain the daemon clock's fired buffer.
local function pollRemindersDue()
  if not daemonRelayReady() then return end
  if M.remindersPollBusy then return end
  local url = defs.daemonRemindersDueUrl(M.daemonPort)
  if url == nil then return end
  M.remindersPollBusy = true
  web().relayRouteCall("REMINDERS", url, {
    method = "GET",
    timeout_ms = 5000,
    budget = defs.DAEMON_RELAY_BUDGET_SECONDS,
    max_bytes = 65536,
  }, D.safe.guard("reminders-poll", function(status, raw)
    M.remindersPollBusy = false
    if status == nil or status < 200 or status >= 300 then return end
    local ok, data = pcall(noctalia.json.decode, raw or "")
    if not ok or type(data) ~= "table" or type(data.due) ~= "table" or #data.due == 0 then return end
    reminderSweep(os.time()) -- the plugin sweep is the firing authority (exactly-once)
  end))
end

-- ===== update() tick tasks owned by this module =====
-- A3 reminders: fire due rows on this tick, throttled to >=1s (the tick is 500ms)
tick.every(1, function(now)
  reminderSweep(now)
  pollRemindersDue() -- stage 6c backstop: drain the daemon clock's fired buffer
end)
-- stage 6c: re-sync the reminder clock to the daemon every 30s (covers a
-- daemon restart and any missed POST)
tick.every(30, function(now)
  if daemonRelayReady() then D.syncRemindersToDaemon() end
end)

return {
  notifyFileWritten = notifyFileWritten,
  notifyUser = notifyUser,
  notifyTurnDone = notifyTurnDone,
  onDaemonEventLine = onDaemonEventLine,
  pollRemindersDue = pollRemindersDue,
}
end
