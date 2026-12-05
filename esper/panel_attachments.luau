-- panel_attachments.luau - the attach-chip pipeline (clipboard image/text
-- paste, file picker, portal poll, fs_req channel), extracted from panel.luau.
-- Shares tokens/primitives/state through P; panel.luau calls P.smartPaste /
-- P.openSystemPicker / P.pollPortalPick / P.removeChipAt / P.pasteTextIntoDraft.
return function(noctalia, P)

-- forward declarations: the paste/attach fns above call these, so the locals
-- must exist before their definitions below
local fsReq
local fsReqJson
local relayPaste
local clipboardTypes

local function attachmentsStagingDir()
  local dir = noctalia.pluginDataDir()
  if type(dir) ~= "string" or dir == "" then return nil end
  return dir .. "/attachments/staging"
end

local function imageMimeFor(path)
  local ext = tostring(path):lower():match("%.([%w]+)$") or ""
  return P.defs.IMAGE_MIME[ext]
end

local function chipImageCount()
  local n = 0
  for _, c in ipairs(P.chips) do if type(c) == "table" and c.kind == "image" then n = n + 1 end end
  return n
end

local function addChip(chip)
  table.insert(P.chips, chip)
  P.setChips(P.chips)
  P.render()
end

local function removeChipAt(idx)
  table.remove(P.chips, idx)
  P.setChips(P.chips)
  P.render()
end

-- paste an image from the clipboard into the staging dir. PROTOCOL 18: the
-- staging mkdir rides /fs/mkdir and the wl-paste lands via /clipboard/paste
-- mode=file (the daemon spawns wl-paste and reports the byte count), so the
-- binary image never crosses the callback as a Luau string
local function pasteClipboardImage()
  if not noctalia.commandExists("wl-paste") then
    P.showAttachNotice(P.tr("attach_no_wlpaste", "wl-paste is not installed - cannot read a clipboard image."))
    return
  end
  local stage = attachmentsStagingDir()
  if not stage then return end
  fsReq("/fs/mkdir", { path = stage }, function()
    local dest = stage .. "/clipboard-" .. tostring(math.floor(noctalia.nowMs() or os.time())) .. ".png"
    relayPaste({ mime = "image/png", mode = "file", cap = P.defs.IMAGE_MAX_BYTES, dst = dest }, function(status, body)
      local ok, res = pcall(noctalia.json.decode, body or "")
      local size = status == 200 and ok and type(res) == "table" and tonumber(res.bytes) or nil
      if size and size > 0 then
        if size > P.defs.IMAGE_MAX_BYTES then
          pcall(noctalia.removeFile, dest)
          P.showAttachNotice(P.tr("attach_too_big", "Image skipped: over the 4 MiB per-image cap.") .. " (" .. P.fmtSize(size) .. ")")
          return
        end
        if chipImageCount() >= P.defs.IMAGE_KIND_MAX then
          pcall(noctalia.removeFile, dest)
          P.showAttachNotice(P.tr("attach_too_many", "Image skipped: max 2 images per message."))
          return
        end
        addChip({ path = dest, name = "clipboard.png", size = size, kind = "image" })
        return
      end
      pcall(noctalia.removeFile, dest)
      -- no image offer: report the available types so the user knows why
      clipboardTypes(function(types)
        local typesStr = table.concat(types or {}, " ")
        if #typesStr > 120 then typesStr = typesStr:sub(1, 120) .. "..." end
        P.showAttachNotice(P.tr("attach_no_image", "No image in the clipboard.") .. (typesStr ~= "" and (" " .. P.tr("attach_clipboard_types", "Offers: ") .. typesStr) or ""))
      end)
    end)
  end)
end

-- attach a file by path: image extensions route to the A1 image chip path,
-- anything else is a text chip (zone rules + 20 KiB cap, stat'd in a spawn)
local function attachFilePath(path)
  if type(path) ~= "string" or path == "" then return end
  local mime = imageMimeFor(path)
  local norm, err
  if mime and attachmentsStagingDir() and path:sub(1, #attachmentsStagingDir()) == attachmentsStagingDir() then
    norm = path -- our own staged clipboard image
  elseif type(P.normalizeToolPath) == "function" then
    norm, err = P.normalizeToolPath(path)
  else
    norm, err = path, nil
  end
  if not norm then
    P.showAttachNotice(P.tr("attach_refused", "Refused (outside $HOME or /etc, or sensitive): ") .. tostring(err or path))
    return
  end
  -- PROTOCOL 18: the stat rides /fs/stat on the daemon
  fsReqJson("/fs/stat", { paths = { norm } }, function(status, t)
    local e = status == 200 and type(t) == "table" and t.ok == true and type(t.entries) == "table" and t.entries[1] or nil
    local size = type(e) == "table" and tonumber(e.size) or nil
    if not size then
      P.showAttachNotice(P.tr("attach_not_file", "Not a readable file: ") .. path)
      return
    end
    if mime then
      if size > P.defs.IMAGE_MAX_BYTES then
        P.showAttachNotice(P.tr("attach_too_big", "Image skipped: over the 4 MiB per-image cap.") .. " (" .. P.fmtSize(size) .. ")")
        return
      end
      if chipImageCount() >= P.defs.IMAGE_KIND_MAX then
        P.showAttachNotice(P.tr("attach_too_many", "Image skipped: max 2 images per message."))
        return
      end
      -- same gate as the clipboard paste path: an image chip on a non-vision
      -- model would be silently stripped at send time, so refuse at attach
      local modelNow = noctalia.state.get(P.SK.model) or ""
      if not P.visionOk(modelNow) then
        P.showAttachNotice(P.tr("attach_no_vision", "The current model can't read images"))
        return
      end
      addChip({ path = norm, name = P.basename(norm), size = size, kind = "image" })
      return
    end
    if size > P.defs.ATTACH_FILE_MAX_BYTES then
      P.showAttachNotice(P.tr("attach_file_too_big", "File skipped: text attachments are capped at ") .. P.fmtSize(P.defs.ATTACH_FILE_MAX_BYTES) .. ".")
      return
    end
    addChip({ path = norm, name = P.basename(norm), size = size, kind = "file" })
  end)
end

-- PROTOCOL 13 utility channel to the daemon: the panel is a separate VM, so it
-- ships { id, path, body } on PREFIX.."fs_req" and the service fires the relay
-- and answers on PREFIX.."fs_resp" = { id, status, body }
P.pendingFs = {} -- id -> callback(status, body)
P.fsReqSeq = 0
fsReq = function(path, body, cb)
  P.fsReqSeq = P.fsReqSeq + 1
  local id = P.fsReqSeq
  P.pendingFs[id] = cb
  noctalia.state.set(P.SK.fs_req, { id = id, path = path, body = body })
end
-- fsReq with the JSON reply decoded: cb(status, tableOrNil)
fsReqJson = function(path, body, cb)
  fsReq(path, body, function(status, respBody)
    if status == 200 then
      local ok, t = pcall(noctalia.json.decode, respBody or "")
      if ok and type(t) == "table" then cb(status, t) return end
    end
    cb(status, nil)
  end)
end
-- clipboard type list as a parsed array (POST /clipboard/types, PROTOCOL 18)
clipboardTypes = function(cb)
  fsReqJson("/clipboard/types", {}, function(status, t)
    if status ~= 200 or type(t) ~= "table" or t.ok ~= true or type(t.types) ~= "string" then
      cb(nil)
      return
    end
    local types = {}
    for line in (t.types .. "\n"):gmatch("[^\r\n]+") do
      line = line:gsub("^%s+", ""):gsub("%s+$", "")
      if line ~= "" then types[#types + 1] = line end
    end
    cb(types)
  end)
end
P.safe.watch("fs_resp", P.SK.fs_resp, function(v)
  if type(v) ~= "table" then return end
  local id = tonumber(v.id)
  local cb = id and P.pendingFs[id]
  if cb then
    P.pendingFs[id] = nil
    cb(tonumber(v.status) or 0, type(v.body) == "string" and v.body or "")
  end
end)

-- ===== System file picker (xdg-desktop-portal FileChooser) =====
-- The picker rides the daemon (POST /portal/pick + /portal/pick/result,
-- PROTOCOL 13 - the old spawned python3+gdbus script). The daemon calls the
-- Luciole FileChooser impl directly (the impl reply only returns when the user
-- finishes, which keeps the dialog alive); because the shell caps any plugin
-- HTTP request at 30s, the pick is async: we get an id back and poll the
-- result from the frame tick until the deadline.
P.pickPoll = nil -- { id = number, deadlineMs = number, nextAtMs = number }
local function openSystemPicker()
  fsReq("/portal/pick", {
    title = P.tr("attach", "Attach a file or clipboard image to the next message"),
    timeout_secs = math.floor(P.defs.PICKER_TIMEOUT_MS / 1000) - 5,
    multiple = true,
  }, function(status, body)
    if status ~= 200 then return end -- dismissible by design: silent no-op
    local ok, res = pcall(noctalia.json.decode, body or "")
    if not ok or type(res) ~= "table" then return end
    if res.ok ~= true then
      if res.reason == "nobackend" then
        P.showAttachNotice(P.tr("attach_no_portal", "No file-chooser portal available: install xdg-desktop-portal and a FileChooser backend (Luciole)."))
      end
      return
    end
    local now = noctalia.nowMs() or 0
    P.pickPoll = { id = tonumber(res.id) or 0, deadlineMs = now + P.defs.PICKER_TIMEOUT_MS, nextAtMs = now + 1000 }
  end)
end

-- frame-tick poller for an in-flight portal pick (see openSystemPicker)
local function pollPortalPick(nowMs)
  if not P.pickPoll then return end
  if nowMs >= P.pickPoll.deadlineMs then
    P.pickPoll = nil -- dismissible by design: silent no-op
    return
  end
  if nowMs < P.pickPoll.nextAtMs then return end
  P.pickPoll.nextAtMs = nowMs + 1000
  fsReq("/portal/pick/result", { id = P.pickPoll.id }, function(status, body)
    if status ~= 200 then return end
    local ok, res = pcall(noctalia.json.decode, body or "")
    if not ok or type(res) ~= "table" or res.done ~= true then return end
    P.pickPoll = nil
    if res.status == 3 then
      P.showAttachNotice(P.tr("attach_no_portal", "No file-chooser portal available: install xdg-desktop-portal and a FileChooser backend (Luciole)."))
      return
    end
    -- status ~= 0 (cancelled/failed): a picker is dismissible by design, silent
    if res.status ~= 0 then return end
    for _, p in ipairs(type(res.paths) == "table" and res.paths or {}) do
      if type(p) == "string" and p ~= "" then attachFilePath(p) end
    end
    P.render()
  end)
end

-- ===== Ctrl+V smart paste =====
-- The chord is captured (manifest capture_keys), so it is delivered to onKey
-- INSTEAD of the native input paste and never falls through: every branch is
-- implemented here. Decode and caps happen daemon-side (POST /clipboard/paste,
-- PROTOCOL 13 - the old wl-paste | python3 pipelines), so the callbacks only
-- ever see plain paths or capped text
relayPaste = function(body, onDone)
  -- text mode stages the capped paste in a data-dir file (the reply names it),
  -- so the pasted text never crosses the state channel as a big string
  if body.mode == "text" and not body.out then
    body.out = "paste-" .. tostring(math.floor(noctalia.nowMs() or os.time())) .. ".tmp"
  end
  fsReq("/clipboard/paste", body, onDone)
end
-- read back a daemon-written text file named in a /clipboard/paste reply
local function readPasteFile(res)
  if type(res) ~= "table" or type(res.file) ~= "string" then return "" end
  local dir = noctalia.pluginDataDir()
  if type(dir) ~= "string" or dir == "" then return "" end
  local path = dir .. "/" .. res.file
  local text = noctalia.readFile(path) or ""
  pcall(noctalia.removeFile, path)
  return text
end

local function pasteTextAsFile(want)
  local stage = attachmentsStagingDir()
  if not stage then return end
  fsReq("/fs/mkdir", { path = stage }, function()
    local name = "paste-" .. tostring(math.floor(noctalia.nowMs() or os.time())) .. ".txt"
    local dest = stage .. "/" .. name
    relayPaste({ mime = want, mode = "file", cap = P.defs.ATTACH_FILE_MAX_BYTES, dst = dest }, function(status, body)
      if status ~= 200 then
        pcall(noctalia.removeFile, dest)
        return
      end
      local ok, res = pcall(noctalia.json.decode, body or "")
      local size = ok and type(res) == "table" and tonumber(res.bytes) or nil
      if not size or size == 0 then
        pcall(noctalia.removeFile, dest)
        return
      end
      addChip({ path = dest, name = name, size = size, kind = "file" })
      local note = P.tr("paste_as_file", "Long paste added as an attachment chip") .. " (" .. P.fmtSize(size) .. ")"
      if res.truncated == true then
        note = note .. " - " .. (P.tr("paste_truncated", "Pasted text capped at NN KiB.")):gsub("NN", tostring(math.floor(P.defs.ATTACH_FILE_MAX_BYTES / 1024)))
      end
      P.showAttachNotice(note)
    end)
  end)
end

-- text branch: paste the best offered text type. Small pastes append to the
-- draft (capped in the process at PASTE_MAX_BYTES, sentinel line marks a
-- cap); pastes above PASTE_AS_FILE_BYTES become a staged .txt chip instead
local function pasteClipboardText(types)
  local function offers(want)
    for _, t in ipairs(types) do if t == want then return true end end
    return false
  end
  local want = nil
  if offers("text/plain") then
    want = "text/plain"
  else
    for _, t in ipairs(types) do
      if t:match("^text/") and t ~= "text/uri-list" then want = t break end
    end
  end
  if not want then want = "UTF8_STRING" end
  -- size probe first (POST /clipboard/size, PROTOCOL 18): only a byte count
  -- crosses the callback, so the composer-vs-chip decision never reads a big
  -- string into the VM
  fsReqJson("/clipboard/size", { mime = want }, function(status, t)
    if status ~= 200 or type(t) ~= "table" or t.ok ~= true then return end
    local size = tonumber(t.size) or 0
    if size > P.defs.PASTE_AS_FILE_BYTES then
      pasteTextAsFile(want)
      return
    end
    relayPaste({ mime = want, mode = "text", cap = P.defs.PASTE_MAX_BYTES }, function(status2, body)
      if status2 ~= 200 then return end
      local ok, res = pcall(noctalia.json.decode, body or "")
      if not ok or type(res) ~= "table" then return end
      local pasted = readPasteFile(res)
      if pasted == "" then return end
      P.setInput(P.inputText .. pasted) -- newlines kept: the composer is multiline
      P.inputKey = P.inputKey + 1 -- rebuild the input node with the appended text
      P.render()
      if res.truncated == true then
        P.showAttachNotice((P.tr("paste_truncated", "Pasted text capped at NN KiB.")):gsub("NN", tostring(math.floor(P.defs.PASTE_MAX_BYTES / 1024))))
      end
    end)
  end)
end

-- Ctrl+V while a single-line edit field is open (provider API key, memory
-- edit): the chord is captured, so the native input paste never fires and the
-- onKey branch routes here instead. Paste plain text only (no image/uri
-- triage - those make no sense in a key field), capped in the spawned
-- process exactly like the composer path, so the callback never sees a big
-- string. apply(pasted) updates the field's draft; the caller bumps the
-- input's key so the node re-creates with the appended text.
local function pasteTextIntoDraft(apply)
  if not noctalia.commandExists("wl-paste") then return end
  clipboardTypes(function(types)
    if not types or #types == 0 then return end -- empty clipboard: silent
    local want = nil
    for _, t in ipairs(types) do if t == "text/plain" then want = t break end end
    if not want then
      for _, t in ipairs(types) do
        if t:match("^text/") and t ~= "text/uri-list" then want = t break end
      end
    end
    if not want then
      for _, t in ipairs(types) do if t == "UTF8_STRING" then want = t break end end
    end
    if not want then return end
    relayPaste({ mime = want, mode = "text", cap = P.defs.PASTE_MAX_BYTES }, function(status, body)
      if status ~= 200 then return end
      local ok, res = pcall(noctalia.json.decode, body or "")
      if not ok or type(res) ~= "table" then return end
      local pasted = readPasteFile(res)
      if pasted == "" then return end
      apply(pasted)
    end)
  end)
end

-- triage what the clipboard offers, in priority order: image/png -> image
-- chip, file uri-lists -> file chips, everything else -> text into the draft
local function smartPaste()
  if not noctalia.commandExists("wl-paste") then
    P.showAttachNotice(P.tr("attach_no_wlpaste", "wl-paste is not installed - cannot read a clipboard image."))
    return
  end
  clipboardTypes(function(types)
    if not types or #types == 0 then return end -- empty clipboard: silent
    local function offers(want)
      for _, t in ipairs(types) do if t == want then return true end end
      return false
    end
    if offers("image/png") then
      local modelNow = noctalia.state.get(P.SK.model) or ""
      if P.visionOk(modelNow) then
        pasteClipboardImage()
      else
        P.showAttachNotice(P.tr("attach_no_vision", "The current model can't read images"))
      end
      return
    end
    local fileType = offers("text/uri-list") and "text/uri-list"
      or (offers("x-special/gnome-copied-files") and "x-special/gnome-copied-files" or nil)
    if fileType then
      relayPaste({ mime = fileType, mode = "files" }, function(status, body)
        local n = 0
        if status == 200 then
          local ok, res = pcall(noctalia.json.decode, body or "")
          if ok and type(res) == "table" and type(res.paths) == "table" then
            for _, line in ipairs(res.paths) do
              if type(line) == "string" and line ~= "" then n = n + 1 attachFilePath(line) end
            end
          end
        end
        if n == 0 then pasteClipboardText(types) end -- nothing usable decoded: fall through to text
      end)
      return
    end
    pasteClipboardText(types)
  end)
end

-- ===== History search (A4) =====
-- The daemon scans the per-conversation archive files (POST /fs/search-history,

return {
  addChip = addChip,
  attachFilePath = attachFilePath,
  attachmentsStagingDir = attachmentsStagingDir,
  chipImageCount = chipImageCount,
  fsReq = fsReq,
  imageMimeFor = imageMimeFor,
  openSystemPicker = openSystemPicker,
  pasteClipboardImage = pasteClipboardImage,
  pasteClipboardText = pasteClipboardText,
  pasteTextAsFile = pasteTextAsFile,
  pasteTextIntoDraft = pasteTextIntoDraft,
  pollPortalPick = pollPortalPick,
  readPasteFile = readPasteFile,
  relayPaste = relayPaste,
  removeChipAt = removeChipAt,
  smartPaste = smartPaste,
}
end
