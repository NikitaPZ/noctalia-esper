# Esper bug-hunt lessons (durable, verified)

Verified root causes and contracts. Treat as facts; do not rediscover
them the hard way. Append new durable lessons here in the same commit
that learns them.

## Concurrency / single-flight

- M.busy is NOT "an API round is open": approval-gated tools complete
  their round at queue time, so busy=false while banners wait. Any
  watch gating on `if not M.busy` can start a chatPass while another
  pass is streaming. The TRUE in-flight marker is a live
  kind=="chat" && !resolved rec in M.active. Symptom of violation:
  replies woven together mid-word.
- Never serialize async work with a hand-rolled boolean that must be
  cleared at turn-end sites: the turn-end set is large and one miss
  wedges the flag forever. Gate on the existing rec lifecycle, or
  accept a queued-drain design with explicit drop points at user-kill
  sites.

## Plugin VM: the 25ms CPU budget

- Async callbacks have a ~25 ms CPU budget (CLOCK_THREAD_CPUTIME_ID),
  FRESH per callback; exceeding it kills the callback mid-run with a
  shell log line ("exceeded its CPU budget"). The kill surfaces as a
  catchable error; the budget is disarmed before the raise, so a retry
  from the catch handler runs to completion (1.54.1's guardedDone
  relies on this).
- Census from the 2026-12-03 kill-hunt: EVERY observed kill was
  big-string work inside a callback (json.decode of a 1-2 MB embed
  response; a 65 KB readFile plus JSON request-body build); every
  success was small/light-path. json.encode of ~2 MB passes, ~5 MB
  dies. Heavy string work belongs in spawned processes (constant
  script, data as positional args or files).
- Fix pattern: write the body to a file FIRST (writeFile is memcpy,
  budget-safe), then parse in a spawned python3. Never decode big
  bodies in the callback.
- `os.remove` silently fails inside the VM (pcall hides it). The
  sanctioned removal API is `noctalia.removeFile`. readFile/writeFile
  of multi-MB strings are native and budget-safe.
- `_G` is readonly (no dynamic globals); the ui.* tree is rebuilt
  fresh every render.
- Budget-kill forensics: the shell log is DEFERRED - line order
  around a kill proves nothing; cross-reference timestamps. The
  watchdog rides the plugin's own tick: an event-loop stall kills
  the rescue machinery too.

## Shell HTTP contracts (noctalia.http / httpStream)

- noctalia.http hard-caps ANY request at 30 seconds wall-clock,
  REGARDLESS of timeout_ms (the failure surfaces as curl exit 28
  "Operation timed out after 30000 milliseconds"). Long operations
  must be sliced into bounded sub-30s calls (the TTS stop-slices
  pattern: ~25s slices + done flag + the plugin self-chains from
  response callbacks, no timers).
- The noctalia.http callback receives ONLY {ok, status, body}: NO
  response headers. Anything header-shaped must travel in the body
  (this is why the sidecar hop envelope is JSON-in-body). Bodies
  over 64 MiB fail ok=false.
- On this shell (packaged v5.6.0), a REFUSED non-stream noctalia.http
  connect NEVER invokes its callback; httpStream on a refused connect
  returns a handle then fails onClose. Consequence: every relay/sidecar
  call must be watchdogged (trackCall), and entry-gating on the probe
  verdict matters more than timeouts.
- httpStream delivers NO onLine lines for a 4xx response: streaming
  400s are body-blind. Harvest via a one-shot noctalia.http non-stream
  replay (its callback carries `body`).

## D-Bus / portal

- xdg-desktop-portal ties every request to the caller's D-Bus
  connection lifetime: a one-shot gdbus call through the frontend
  disconnects ~100 ms after the immediate handle reply and the
  frontend closes the dialog. Fix: call the Luciole impl directly
  (org.freedesktop.impl.portal.FileChooser.OpenFile on
  org.freedesktop.impl.portal.desktop.luciole); the impl reply only
  returns when the user finishes.
- gdbus prints a{sv} values as `<...>` variants; regexes must tolerate
  the wrapper. Response codes: 0 ok, 1 cancel, 2 fail. Luciole exits
  after 25 s idle by design; warm-keeper units flap against
  dbus-activated instances; do not create them.

## Mistral La Plateforme

- `image_url` must be a PLAIN STRING (URL or data: URL), not the
  OpenAI nested { url = ... } object: large's serving path unwraps
  the nested form, small-class paths silently drop it (HTTP 200,
  model truthfully reports no image).
- Tool results must be CONTIGUOUS with the assistant tool_calls
  message; the API 400s a request whose tool message is separated
  from its assistant message by anything (the toolPairTracker
  closeBatch/openBatch structure in sanitizeForApi is the reference;
  the orphan prune must run when each batch CLOSES, not in one
  end-of-function pass).
- Intermittent server-side vision blindness on mistral-small-latest:
  not user-side detectable or fixable; evidence collection only.
- deepseek-v4-1-flash tolerates reasoning_effort="low"; small-latest
  rejects it with 400 code 3051.
- TTS 403 is a CONTENT decision, not a transport one: the chunk's text
  trips the speech guardrail and the provider answers
  `403 {"type":"guardrail_violation","message":"Request blocked by
  guardrail policy"}`. A long reply can therefore play 4 of 6 chunks
  and stop. Ruled out by experiment (2026-12-03): concurrency (6
  parallel benign 280-char chunk POSTs all returned 200 with the same
  voice/body shape), the voice id, and the key. Before 1.54.3 the relay
  tier logged a bare `http 403` because it dropped the provider body
  (the curl tier printed the full reason), which made a content block
  look like an outage in the journal; the per-chunk line now carries
  `http 403 guardrail_violation: ...`. Consequence for acceptance: a
  spoken-reply check needs guardrail-safe text, or the run "fails" for
  a provider policy reason.

## Noctalia plugin API contracts

- plugin_api floor is 56 (notification-actions). API levels 57-60 are
  master-only; the packaged CachyOS shell is a RELEASE build with API
  max 56, so master-only widgets are NOT available. Do not derive
  widget availability from the changelog alone; check the running
  build.
- USER DECISION: the native ui.segmented path is REMOVED entirely;
  the classic launcher-style pill row (ui.button closures) is the
  only view switcher. Do not reintroduce. (Historical context:
  ui.segmented onChange fires with (index, value) - index FIRST -
  and a `function(value)` handler reads the index.)
- Callback props may be closures OR global-name strings; both work.
- ui.segmented options, if ever reconsidered: strings or
  { label, value?, glyph?, tooltip? } tables; `label` is the ONLY
  non-optional field and carries the display text.
- ui.select has NO `tooltip` prop (it logs "select has no prop
  'tooltip'" per render).
- The onKey `repeated` 3rd arg is master-only; Esper consumes it
  defensively (nil on release shells = discrete presses).

## Luau CLI / corpus limits

- The Luau CLI (including the CI binary) exposes NO io / loadfile /
  os.execute; `require` is the only file access, and every required
  module runs in its OWN sandboxed environment (a prelude module
  cannot inject globals like ui/noctalia into another module).
- Consequence: run_tests.luau CANNOT do source-string guards on
  service.luau / panel.luau / plugin.toml / catalog.toml. Corpus cases
  only work on require-able data: exported defs constants/functions
  and string constants embedded in modules. Source-shape guards
  (call-site counts, manifest parity, fallback branches) belong in
  the CI workflow's grep steps.
- Do not build render-tree stub harnesses in the corpus to work
  around this; rejected as over-engineering.
- When a task edits a defs STRING constant, grep run_tests.luau for
  corpus cases pinning that constant BEFORE declaring the corpus out
  of scope.

## Luau gotchas

- `"" or "{}"` evaluates to "" (empty string is truthy in Lua): an
  arguments-or-"{}" fallback NEVER fires for empty strings. Check
  `a == ""` explicitly anywhere a JSON object string is required.

## Storage architecture

- archiveCurrent -> moveAttachments REMOVES attachments/live when the
  previous live chat is archived; any code storing into a conversation
  dir must mkdir -p BEFORE the first store (the 1.30.0 bug: first
  attach of every fresh chat failed).
- Since 1.30.0, user-picked files are COPIED into the attachments
  dir; only Esper-staged clipboard temps are moved. Picking the same
  file twice works.
- Attachment records carry kind/path/name/size/mime; stored files
  under attachments/<conv-id>/ are the single source of truth for
  images.

## Detached spawns + polled result files

- A spawn whose stdout redirects `> out` creates the out file EMPTY at
  spawn time; a poller that consumes+deletes it every tick eats the
  file while the dialog is open and the later write lands on the
  unlinked inode - silently lost. Fix pattern: `.tmp` + conditional
  rename.
- runAsync's timeout clamp is explicit and long-safe when the timeout
  is passed as the third arg with a callback (the picker pattern);
  "detach or the clamp kills the browsing user" is a misconception.

## Machine data-dir facts

- Esper's LIVE plugin data dir is
  ~/.local/state/noctalia/plugins/data/nikitapz/esper. Stale fossil
  dirs exist (npz/mistral-companion, me/mistral-chat, me/esper).
  NEVER locate it with `find ... | head -1`; pick by the
  nikitapz/esper path or mtime.
- Disabling/stopping the plugin archives the live chat, which moves
  a history.json being inspected under you.

## Debugging gotchas

- Esper's picker/paste failures are never silent by design: every
  refusal produces an in-chat notice. On "model can't see my image",
  grep the log for "not sent / encode failed / not vision /
  exceeded its CPU budget" FIRST.
- Screenshots of the panel as test images create a feedback loop: the
  model reads the store-failed banner inside the screenshot and
  reports "no attachment" while seeing it. Test vision with neutral
  images.
- Esper's own in-chat explanations of its internals can be
  confabulated (a "wikipedia timeouts" explanation was once wrong:
  real cause was callback CPU kills, and the actual fetch constant was
  15s, not the claimed 20s). When debugging, read defs.luau and the
  logs, not the model's self-report.
- Fresh URLs for fetch tests: positive fetch cache TTL is 300s, so a
  repeated URL is served from cache with NO network call.
