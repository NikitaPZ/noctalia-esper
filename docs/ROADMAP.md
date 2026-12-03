# Esper roadmap

Agreed phases and locked design decisions. Do not re-litigate locked
decisions; propose changes to the user instead. Keep this file in sync
in the same commit as any work that changes what it describes. Current
work state lives in docs/DEV-STATE.md.

## Order of work

1. Budget-kill telemetry decider (DEV-STATE.md) - may pull stage 5
   forward.
2. Sidecar stage 4b: STT rides the sidecar.
3. Sidecar stage 5: fetch pipeline daemon-side.
4. Then phases 2-4 below, one focused commit-set per phase when picked
   up.

## Sidecar (phase 5) - landed stages

1. Stage 1: install/probe/version plumbing (committed binary + systemd
   user unit, loopback /version probe, PROTOCOL gate).
2. Stage 2 (1.51.0): provider chat calls ride /egress (daemon-side key
   injection, in-band SSE error envelope, one-shot downgrade, curl
   fallback intact).
3. Stage 3a (1.52.0): keyed search providers + embeddings + deep fetch
   ride /egress; keys.json host->{key, scheme}.
4. Stage 3b (1.53.0): web_fetch hop chain rides the relay with
   plugin-pinned DNS; extraction stays plugin-side on BOTH tiers; hop
   bodies to temp files; per-hop clients, no auto-follow, per-hop
   re-validation.
5. Stage 4a (1.54.0 + 1.54.2/1.54.3): TTS relay (daemon /tts session
   endpoints, raw-PCM pipe into ONE persistent player per session,
   /egress DELETE, voice list/clone/delete on the relay) + stop-slices
   (bounded 25s stop answers with a done flag; the shell hard-caps any
   plugin HTTP request at 30s) + diagnosable per-chunk refusals (the
   provider's error type/message, capped, in the failure line - a
   guardrail block used to look like an outage; see LESSONS.md).

## Stage 4b - STT (next)

Daemon owns pw-record + the realtime transcription websocket
(tokio-tungstenite, new dep); events reach the plugin over loopback
SSE (the httpStream envelope pattern); push-to-talk transcribe POST
rides /egress (deletes the stt-hdr file class); memory bias stays
plugin-side; stt_realtime.py stays as the frozen fallback tier.
PROTOCOL bump when it lands. Same rule as 3a/3b: one protocol surface
per commit-set.

## Stage 5 - fetch pipeline daemon-side (after 4b)

Shape: one daemon call per hop returning extract + next-location; the
plugin keeps hop chaining + re-validation (do NOT port policy into
Rust wholesale); daemon-internal connection pooling + DNS cache (kills
per-hop client rebuilds/TLS handshakes + python resolve spawns);
html2text either Rust or daemon-exec python (design open); rerank
embed decode + cosine native in the daemon (rerank.py remains the
curl-tier path, not wasted); temp files 0-1; estimated ~1100ms vs
~2100ms end-to-end on text-heavy fetches, plugin callback CPU ~1-2ms.
Bot-block ladder survives: the daemon execs curl-impersonate
internally. The curl tier stays as bootstrap/degraded mode, just
stops being exercised on the happy path.

Open design questions (resolve with the user before implementing):
redirect-hop envelope shape (per-hop vs chain-in-daemon with policy
callbacks), HTML extraction in Rust vs daemon-spawned python, whether
search providers migrate in the same stage or later, PROTOCOL bump
shape.

## Standing architecture principle: control/data-plane split

The PLUGIN is the control plane: conversation state, UI, policy
(isPublicWebUrl, per-hop redirect re-validation + DNS pinning, secret
scrub at the delivery boundary, allowlists, budgets and cooldowns).
The DAEMON is the data plane: everything that touches megabytes -
fetch, extract, embed decode, scoring, streaming, playback. Rule of
thumb: the daemon owns work when it already owns the data stream and a
rebuild is happening anyway; plugin-side parsing of big bodies goes to
spawned python until then, and NEVER in a callback (the 25ms callback
CPU budget is the scarcest resource in the stack; a 1-2MB json.decode
inside a callback is the canonical violation that caused a whole day
of "sometimes it just hangs").

## Pinned for later: extraction inside the sidecar

Pinned (user call): evaluate moving HTML->text extraction into the
sidecar as its own future stage, NOT part of stage 5 unless timings say
so. Revisit trigger: after 4b lands, measure real relay-hop timings;
if the spawned-python extract pass is a meaningful share of fetch
latency, design a dedicated parse stage. Constraints (do not relearn):
divergence is unavoidable while spawned-curl stays the fallback tier
(two extractors means the same page parses differently per tier); the
python extractor is battle-tested (SKIP/BREAK tag model, the <80-char
JS-render cliff, chunkRerankFetch interplay); parser bugs would ship in
the binary (a DDG markup change becomes crate + protocol + rebuild +
restart instead of a one-line Luau fix); the latency prize is one
saved ~100-200ms python3 spawn per HTML page.

## Pinned for later: sidecar-only (strip the direct transport)

Pinned (user call): endgame is probably sidecar-only; wrong moment now.
Revisit after 4b and the SSE/JSON parse offload, when the spawned
curl/python tier is vestigial on every relayed path. Strip checklist
(all must be resolved first): impersonation needs a daemon-side home
FIRST (today curl-impersonate IS the bot-blocked retry tier); wikiSearch
and any still-direct voice path move onto the relay or are consciously
excluded; boot auto-install replaces "first install is always the
panel button" (a hard-required Esper on a fresh machine is a dead
panel otherwise), including the mid-update window; honest entry-gating
replaces the watchdog ladder (gate every call site on the probe
verdict, answer instantly "sidecar down" instead of timing out; a
refused non-stream connect never calls back on this shell, so
no-fallback without gating = silent hangs). Do NOT regress: the panel
row and chat must keep agreeing on sidecar state.

## Fallback policy (frozen)

The expensive thing about two tiers is TRANSITIONS (watchdog races,
resolved-at-entry traps, "which tier is lying" forensics) and NEW
parity work per change (byte-identical pinning, doubled CI). Policy:

1. NO NEW fallback implementations. New capabilities are
   daemon-mandatory with honest degradation notices. Existing
   fallbacks are frozen: byte-identical, gain nothing, lose nothing.
2. Do not delete working escape hatches in the same commit that
   introduces new machinery; deletion risk > maintenance cost.
3. Deletion after soak, per subsystem, when relay has proven stable.
   First candidate: the voice curl chain (a cleanup commit after 4a
   acceptance + some weeks of relay voice). NEVER delete: provider-chat
   direct curl (the core-loop lifeboat) and the fetch curl tier
   (bootstrap + the only impersonation capability).
4. Stage 5 must not grow new plugin-side fallbacks; rerank.py stays
   the frozen curl-tier path.
5. Endgame shape: sidecar-FIRST, not sidecar-only. The product boots
   and chats without the daemon; every other subsystem degrades to a
   notice, not to a second implementation.

## Phase 2 - MCP client (designed, not scheduled)

Connect Esper to external MCP servers so their tools join the roster.

- Transport: MCP Streamable HTTP, one spawned python3 per JSON-RPC
  message (initialize, tools/list, tools/call); the script parses both
  plain-JSON and SSE bodies and reads until the response id matches.
  Persistent stdio servers do not fit the one-shot runAsync model and
  are out of scope.
- Config: pluginDataDir mcp/servers.json in the standard mcpServers
  shape (name, url, headers), pastable from other clients. Panel
  section with per-server toggles + scan status; rescan rides the
  tools rescan nonce.
- Discovery cached; tool ids namespaced mcp_<server>_<tool>;
  inputSchema is already JSON Schema, so exposure is a rename.
- Every tools/call defaults to the "ask" approval tier, per-server
  tier: auto override. Session ids persisted, re-initialize once on
  404.
- Security: HTTPS-only except localhost, v4-first DNS pinning, tokens
  never logged, output untrusted-wrapped.
- Folds in the same commit-set: the service dispatch refactor
  (runToolBatch's if/elseif chain becomes a name -> handler table,
  per-tool validation colocated; pure code health, no behavior
  change). Explicitly NOT consolidated: the four composeTools lists,
  and sysTools stay builtin (sqlite writes via the store bridge, the
  notifyUser seam + per-turn cap, multi-command merges are not
  expressible as fixed-argv manifests).

## Phase 3 - Skills (designed, not scheduled)

Lazy-loaded, named, toggleable instruction files: "how to do things" as
user-authored prose instead of always-on prompt bulk.

- Files: pluginDataDir skills/*.md, markdown with a simple name: /
  description: header split on the first blank line (no JSON, no YAML
  dependency).
- A tiny index (name + one-line description per skill) rides in the
  system prompt, the memory-key-index pattern.
- One builtin tool, skill_load(name), injects a skill's body on
  demand; rides in history, trimmed by max_history.
- Per-skill toggles; reuses the tools rework scan/publish/toggle
  machinery nearly verbatim.
- Skill bodies are user-authored instructions (persona-level trust),
  NOT untrusted-wrapped; 16 KB cap each; anti-sprawl wording (load only
  on match, never invent names).
- Roster untouched: skills compose with tools, never replace them.
  First candidate built-in skill: the global persona setting becomes
  task-scoped.

## Phase 4 - Clarifying questions, ask_user tool (designed, not scheduled)

Structured clarification: the model asks a question with clickable
answers instead of a wall of text.

- Builtin tool ask_user(question, options[]): service publishes a
  state key; panel renders option chips; a click returns the choice as
  a user turn and continues the pass. Structurally the approval-banner
  flow (pushProposal -> tool_proposal state -> panel buttons ->
  tool_approve watch) minus the verdict, with several buttons.
- Panel-closed case: options ride a desktop toast via notification
  action buttons (plugin_api 56).
- Usage doctrine is prompt prose or a built-in skill if phase 3 has
  landed: ask only when a wrong assumption is costly, 2-4 short
  options, no "Other" (the user can just type), one question at a
  time.
- NOT a skill by itself: rendering UI and capturing clicks is
  execution, so the capability is a tool and only the when-to-ask
  policy is skill-shaped. The zero-code degraded version already
  exists (model asks in plain text); the tool's value is the clickable
  UX.
