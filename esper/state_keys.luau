-- state_keys.luau - the single registry of all esper.* noctalia.state keys.
-- Pure data (no factory): require-able from every module AND from
-- tests/run_tests.luau, so the corpus can pin the key names. Replace
-- `PREFIX .. "x"` with `SK.x` everywhere; the only dynamic use left is
-- service.luau's publishStreamThrottled (a computed per-pass key).
-- The comment on each key names the VM(s) that write it (state.set) and
-- read it (state.watch/get); service is the service VM, panel/panel_* the
-- panel VM, widget the bar widget VM.
return {
  archive = "esper.archive", -- write: service; read: service
  clear = "esper.clear", -- write: service; read: service
  clone_voice = "esper.clone_voice", -- write: service, voice; read: service
  conversations = "esper.conversations", -- write: memory; read: panel
  ctx = "esper.ctx", -- write: service; read: panel
  current_tool = "esper.current_tool", -- write: web; read: panel
  del_msg = "esper.del_msg", -- write: panel, service; read: service
  delete_conv = "esper.delete_conv", -- write: panel, service; read: service
  delete_voice = "esper.delete_voice", -- write: panel, service; read: service
  draft = "esper.draft", -- write: panel; read: panel
  edit_memory = "esper.edit_memory", -- write: panel, service; read: service
  effort_learned = "esper.effort_learned", -- write: service; read: panel
  export_conv = "esper.export_conv", -- write: panel, service; read: service
  forget_memory = "esper.forget_memory", -- write: panel, service; read: service
  fs_req = "esper.fs_req", -- write: panel, service; read: service
  fs_resp = "esper.fs_resp", -- write: service; read: panel
  load_conv = "esper.load_conv", -- write: panel, service; read: service
  memory = "esper.memory", -- write: memory; read: panel
  messages = "esper.messages", -- write: memory, service; read: panel
  mcp_servers = "esper.mcp_servers", -- write: panel; read: service (per-server enabled toggles)
  mcp_status = "esper.mcp_status", -- write: service (mcp.luau); read: panel (scan report)
  model = "esper.model", -- write: memory, panel, service; read: memory, panel, service
  models = "esper.models", -- write: service; read: panel
  new_chat = "esper.new_chat", -- write: panel, service; read: service
  notices_seen = "esper.notices_seen", -- write: panel, service; read: service
  notices_unseen = "esper.notices_unseen", -- write: service; read: widget
  panel_open = "esper.panel_open", -- write: panel; read: service
  pick_voice_file = "esper.pick_voice_file", -- write: panel, service; read: service
  pin_conv = "esper.pin_conv", -- write: panel; read: service (memory.toggleConvPinned)
  providers = "esper.providers", -- write: panel, web; read: panel, service
  reasoning = "esper.reasoning", -- write: memory, service; read: panel
  reasoning_effort = "esper.reasoning_effort", -- write: panel, service; read: panel, service
  record = "esper.record", -- write: panel, service; read: service
  recording = "esper.recording", -- write: service, voice; read: panel, voice
  refresh_conversations = "esper.refresh_conversations", -- write: panel, service; read: service
  refresh_models = "esper.refresh_models", -- write: panel, service; read: service
  refresh_voices = "esper.refresh_voices", -- write: panel, service; read: service
  regen_msg = "esper.regen_msg", -- write: panel, service; read: service
  reminders_pending = "esper.reminders_pending", -- write: memory; read: widget
  send = "esper.send", -- write: panel, voice; read: service
  daemon = "esper.daemon", -- write: daemon; read: panel
  skills = "esper.skills", -- write: service (skills.luau scan report); read: panel (skills section)
  speak = "esper.speak", -- write: panel, service; read: service
  status = "esper.status", -- write: service; read: panel, service, widget
  stop = "esper.stop", -- write: panel, service; read: service
  stream = "esper.stream", -- write: memory, service; read: panel
  stream_stats = "esper.stream_stats", -- write: service; read: panel
  stt_input = "esper.stt_input", -- write: panel, voice; read: panel
  stt_live = "esper.stt_live", -- write: service, voice; read: panel
  stt_live_phase = "esper.stt_live_phase", -- write: service, voice; read: panel
  stt_live_session = "esper.stt_live_session", -- write: service, voice; read: panel, service, voice
  tool_approve = "esper.tool_approve", -- write: panel, service; read: service
  tool_proposal = "esper.tool_proposal", -- write: memory, proposals, service; read: panel
  tools = "esper.tools", -- write: panel, service; read: panel, service
  tools_rescan = "esper.tools_rescan", -- write: panel, service; read: service
  tools_user = "esper.tools_user", -- write: user_tools; read: panel
  tts_prefs = "esper.tts_prefs", -- write: panel, voice; read: panel, service
  voice_list = "esper.voice_list", -- write: voice; read: panel
}
