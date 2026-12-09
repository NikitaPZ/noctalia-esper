# Esper lessons (durable, verified)

Verified root causes and contracts. Treat them as facts; do not rediscover them
the hard way. Add an entry in the same session that learns it. Keep it CURRENT:
an entry about a deleted tier is deleted with the tier, and anything the code or
CI already guarantees is a pointer, not prose.

Symptom-first phrasing is deliberate - when you are debugging, you should be able
to find the line by what you are seeing.

## Plugin VM: the 25 ms CPU budget

- Async callbacks get ~25 ms of thread-CPU, FRESH per callback. Crossing it kills
  the callback mid-run ("exceeded its CPU budget"). The kill is a CATCHABLE
  error and the budget is DISARMED before the raise, so a retry from the handler
  runs to completion - but the shell's health vote still counts the timeout
  (3 consecutive, or 5 in a 60 s window, marks the runtime unhealthy and
  auto-disables the plugin/panel). `pcall` therefore does NOT save you; only
  staying under budget does. Symptom: "disabled after repeated timeouts".
- Every kill ever observed was big-string work inside a callback (a 1-2 MB
  `json.decode`, a 65 KB read + request-body build). `json.encode` of ~2 MB
  passes; ~5 MB dies. Heavy string work belongs to the daemon (hand it a
  data-dir file, parse in Rust), never in a callback.
- ARMOR DOES NOT TRAVEL WITH THE DATA. A new delivery path for a payload needs
  its own guard/retry decision - the old path's protection does not come along.
  Whenever a payload gains a new delivery route, ask "what covers THIS one" and
  grep the guard sites afterwards. Intermittent "timed out on a page that
  exists" on a ~12 KB body is this until proven otherwise.
- `os.remove` silently fails in the VM (`pcall` hides it): use
  `noctalia.removeFile`. `readFile`/`writeFile` of multi-MB strings are native
  and budget-safe. `noctalia.writeFile` does NOT create parent directories and
  returns a boolean you must check - stage files in a directory that exists
  (the data-dir root always does).
- `noctalia.state.get(key)` re-parses the value's JSON on EVERY call inside the
  budget. Reading a 200 KB `esper.messages` several times per render is a
  guaranteed kill. Cache watched values VM-side (panel `S`/`sget`/`swatch`,
  primed once at load - the load chunk is not metered) and read the cache.
- `panel.render(tree)` deep-reads the WHOLE ui tree in C++, inside the budget
  (one node + prop walk per node, a handler-name string per function prop). A
  257-message chat was 2079 nodes / 7497 props = ~25 ms, killed every render;
  windowing to the last 50 messages took it to 517 nodes. Memoized LUAU-side
  node tables do NOT help - the shell still walks them. Keep a rendered tree a
  few hundred nodes; long loops stop at `safe.left()` (12 ms wall) and finish on
  the frame tick.
- Forensics: the shell log is DEFERRED, so line order around a kill proves
  nothing - cross-reference timestamps. The plugin's own watchdog rides the
  plugin's tick, so an event-loop stall takes the rescue machinery with it.

## Concurrency / single-flight

- `M.busy` is NOT "an API round is open": approval-gated tools complete their
  round at queue time, so `busy == false` while banners wait. The true in-flight
  marker is a live `kind == "chat"` record in `M.active` that is not `resolved`.
  Symptom of violating it: replies woven together mid-word.
- Never serialize async work with a hand-rolled boolean that must be cleared at
  every turn-end site - the site list is large and one miss wedges it forever.
  Gate on the record lifecycle, or use a queued-drain design with explicit drop
  points at user-kill sites.

## Shell contracts

HTTP (`noctalia.http` / `httpStream`):

- ANY request is hard-capped at 30 s wall-clock regardless of `timeout_ms`
  (surfaces as curl exit 28). Long work is sliced into bounded sub-30 s calls.
- The callback receives ONLY `{ok, status, body}` - NO response headers.
  Anything header-shaped must travel inside the body. Bodies over 64 MiB fail.
- A REFUSED non-stream connect NEVER invokes its callback; `httpStream` on a
  refused connect returns a handle and fails on close. Every relay call is
  therefore watchdogged, and entry-gating on the probe verdict matters more than
  any timeout.
- `httpStream` delivers NO lines for a 4xx response - streaming errors are
  body-blind. Harvest them with a one-shot non-stream replay (its callback
  carries the body).

JSON:

- `noctalia.json.encode` picks array vs object by `lua_objlen`: a NON-empty
  sequence encodes as `[]`, and anything else - INCLUDING an empty table -
  encodes as `{}`. An empty Lua list on the wire is `"{}"`. A Rust `Vec` field
  receiving a plugin list must accept `"{}"` (`de_luau_vec`), or the plugin must
  omit the key when empty. Symptom before that fix: a body parse 400.

Panel `ui.scroll` prop semantics (read from the shell v5.6.0 source):

- `revealKey` is EDGE-TRIGGERED on the prop VALUE: the same key as the last
  applied reveal is a no-op, and a key whose child is missing is forgotten
  (it re-fires on the render that adds the child back). The reveal runs after
  the children reconcile and is applied LAST in the layout pass, so it wins
  over a same-render stick/scrollToBottom request. Alignment: a target TALLER
  than the viewport, or one whose start is above the current view start,
  parks with its start at the viewport top; a fully visible target does not
  move.
- Programmatic scrolls DO fire `onScroll`: the stick/scrollToBottom branch
  calls the callback explicitly, and the reveal path goes through
  `setScrollOffset`, which fires it too - panel-side atBottom bookkeeping
  follows a reveal on its own.
- `stickToBottom` yanks only when content GREW while the view was at the
  bottom (the `m_scrollOffset < m_maxScrollOffset` gate): with content
  unchanged it is inert even when set.
- `scrollToBottomRev` is a REVISION: it re-fires only when the number changes;
  the pending flag is consumed on the first layout pass either way.

Systemd user session env (verified 2026-12-07):

- Units enabled at `default.target` start BEFORE the graphical session imports
  its environment: esperd boots with NO `WAYLAND_DISPLAY` / `DISPLAY` /
  `XDG_CURRENT_DESKTOP`, and a live daemon is never restarted, so the gap
  persists all session (here: the manager env had the imports ~2 s after the
  daemon started). `xdg-open` only reaches its x-scheme-handler lookup when
  `DISPLAY` or `WAYLAND_DISPLAY` is set - without them it exits 3 ("no method
  available") and, because the route is fire-and-forget, the panel's link-chip
  click silently does nothing while the daemon saw a clean spawn. `wl-*` tools
  are immune (default `wayland-0` socket) and the portal rides D-Bus.
- Fix: `fs.rs with_session_env` fills the missing keys from
  `systemctl --user show-environment` at spawn time (best effort, per key).
  Any future daemon-side spawn of a GUI helper must ride the same repair.

Materialize race on shell start/restart:

- The plugin VMs load whatever the materialized copy holds at startup; the
  background re-materialize can rewrite that copy from the source moments
  later WITHOUT reloading the VMs (2026-12-06: `brain loaded v1.79.8` logged
  at 18:13:55.644, the copy on disk said 1.80.0 from .676, and the plugin
  list claimed 1.80.0 throughout - the pre-1.79.9 echo storm came back until
  a disable+enable loaded the disk copy). The `brain loaded` line is the only
  truth about what is running: after any shell restart, check it against the
  manifest before trusting the registry or the materialized tree.

## Watchdog budgets follow the WORK, not the endpoint

Size a call's watchdog for what the callee was ASKED to do, not for the route
name. A transport-only hop with a 5 s budget became a mid-flight failure once an
embeddings round trip moved inside it: the plugin killed a healthy daemon,
started a duplicate fetch, and the duplicate blew the chain watchdog - the user
saw "web_fetch did not return within 20s" on a page that would have arrived.

- Keep the ORDER asserted in the corpus (plain hop < selecting hop < chain cap).
- A callee's own internal timeout must be SHORTER than the budget its caller
  waits with, so slow work degrades inside the window instead of outliving it.
- When a watchdog already resolved a record, a late answer still names files
  written for us: clean them up in the already-resolved branch.

## Budget kills are spurious under load, and an uncaught one eats the tool

- The shell's ~25ms callback kill behaves like WALL time under load: a killed
  render whose retry completed in 2ms (2026-12-06 09:43) proves the work was
  never the problem - the machine's preemption windows are. Any callback,
  however trivial, can be killed in a bad window.
- A kill that ESCAPES its callback is the real damage: the tool never reports,
  the 45s tool-round watchdog answers "[tool execution failed: no result
  within Ns]", and the model tells the user it "timed out" - web_search did
  exactly this twice on 2026-12-06, killed inside the delivery scrub
  (scrub.luau looksLikeSecret) AFTER the daemon had already answered. An
  escaped kill also feeds the 3-consecutive/5-in-60s auto-disable.
- Armor rule: a relay callback's DELIVERY stretch (decode, format, scrub, the
  tool deliver) rides `safe.delivery` - pcall plus ONE retry, because the
  shell disarms the budget before raising so the retry completes. NOT
  `guard()`: guard re-runs the whole callback and its resolved-bookkeeping
  short-circuits the retry into a silent loss. The retried chain must end in a
  once-per-tool-call deliver (service `done`), so the retry cannot
  double-deliver; `done` marks the id BEFORE adding the message, so the only
  kill-window left loses the result to the watchdog (never duplicates it).
- Since 1.85.0 the armor is enforced at the choke points, not per call site:
  `relay.luau` delivers every `relayPost` onDone through `safe.delivery`, and
  the `store`/`mcp`/`voice` own-transport callbacks do the same - a new relay
  caller cannot re-introduce the hole by forgetting it. The other half is
  bookkeeping ORDER: a pending entry or per-chunk flag must be cleared only
  AFTER its deliver completes (`finishExec`'s pendingExec, the TTS ack's
  ackSettled) - clearing first turns every retry, guarded or not, into a
  silent loss (2026-12-08: two run_command rounds reported "no result within
  45s" on commands the daemon had answered in the same second, because the
  guard's retry re-entered the poll body after finishExec had already cleared
  the entry).

## Daemon relay reply envelopes

Routes do not all pass the provider's status through in the HTTP status:

- `/stt/transcribe` answers HTTP 200 with `{ok, status, body}` carrying the
  PROVIDER's status and body - unwrap `env.status`/`env.body` before reading the
  payload. Forgetting it made every transcriptions look empty ("Heard nothing").
- `/tts/*` answer `{ok, ...}`, `/reminders` answers `{ok, count}`.
- The TTS pre-roll is a DURATION of audio (1 s), so the wait for the first word
  is `1 s / provider rate`: ~100 ms at 10x but 5-6 s at 0.2x. That turned a slow
  provider into an unpredictable start, so it is capped by `TTS_PREROLL_MAX_MS`
  of wall clock from the first byte. Never let a byte threshold alone gate the
  player. Same shape for the underrun latch: it must clear when the reservoir
  recovers, or one slow stretch condemns every later sentence.
- `/tts/stop` answers `{ok, done, played, failed}` and drains in bounded slices.
  An EMPTY chunk queue at stop time is NOT proof the session is over: `/tts/chunk`
  is fire-and-forget, so the stop can overtake the chunks posted a moment before
  it. The plugin holds the stop until every chunk ack landed, and the daemon
  holds an empty-queue drain for `TTS_STOP_GRACE_MS`. Symptom when this
  regresses: `tts stop played=0 failed=0` in the journal plus a "TTS failed:
  nothing could be played" toast for a reply whose audio was fine.
- The daemon's own validation failures are plain-text 400s; 502 means the
  transport arm.

## Provider (Mistral La Plateforme + OpenAI-compatible)

- `image_url` must be a PLAIN STRING (URL or data: URL), never the OpenAI nested
  `{ url = ... }` object: some serving paths silently drop the nested form and
  answer 200 while the model truthfully reports no image.
- Tool results must stay CONTIGUOUS with their assistant `tool_calls` message; a
  result separated from its assistant message 400s the request. The
  `toolPairTracker` `closeBatch`/`openBatch` structure in `sanitizeForApi` is the
  reference, and the orphan prune runs when each batch CLOSES, not in one
  end-of-function pass.
- Intermittent server-side vision blindness on mistral-small-latest: byte
  identical image requests sometimes come back blind. Not user-side detectable.
- `reasoning_effort`: deepseek-v4-1-flash accepts `"low"`; mistral-small-latest
  rejects it with 400 code 3051. Gates live in `chatPass` + the preset ladder.
- TTS provider SSE pacing is VARIABLE - measure per run, never assume. Healthy:
  34 s of audio in 3 s (11x) with no holes; three concurrent chunks at 2.8x
  aggregate. Degraded stretches exist: 0.18x over a 76 s delivery with an 8-29 s
  hole inside one chunk, and 0.44-1.2x on single chunks. Do NOT conclude "the
  provider is broken" from one probe (a second in-flight request of your own is
  what a slow probe usually is), and do NOT re-open the "grow the pipe" theory:
  replay the timings, compute the reservoir (bytes written vs bps * elapsed
  since the player spawned), then probe directly on an IDLE account. Design
  consequence: keep streaming and defend it daemon-side (1 s pre-roll before
  spawning the player + an underrun latch that falls back to whole chunks for
  the rest of the session); `tts.json stream=false` is the escape hatch, not the
  default.
- TTS 403 is a CONTENT decision, not a transport one: the chunk's text trips the
  speech guardrail. Ruled out by experiment: concurrency, voice id and key. A
  long reply can play 4 of 6 chunks and stop. The per-chunk log line must carry
  the provider's error type/message, and an acceptance run needs guardrail-safe
  text or it "fails" for a policy reason.

## Noctalia plugin API

- `plugin_api` floor is 56 (notification actions). CachyOS `noctalia 5.7.0-1`
  (landed 2026-12-09) ships API max 60: 57 panel key repeats, 58 nightlight
  temperature, 59 output pixel size, 60 `ui.segmented` (banned for Esper, see
  below). Verified against the installed binary and the v5.7.0 tag, not the
  changelog - keep checking the running build.
- USER DECISION: the native `ui.segmented` path is removed for good; the classic
  pill row of `ui.button` closures is the only view switcher, and CI forbids its
  return. (Historical trap: `ui.segmented`'s `onChange` fired `(index, value)` -
  index FIRST. 5.7.0 re-landed `ui.segmented` upstream at API 60 with
  documented value-first `onChange`; the ban still stands - revisit only with
  the user.)
- Callback props may be closures OR global-name strings; both work.
- `ui.select` has NO `tooltip` prop (it logs a warning per render).
- The `onKey` `repeated` 3rd argument is plugin_api 57 (released in 5.7.0, with
  a synthetic release on panel close / focus loss); consume it defensively
  (nil on API <= 56 shells means discrete presses).
- 5.7.0's manifest parser reports UNKNOWN plugin.toml keys as lint errors and
  no longer knows `min_noctalia`. The runtime silently ignores it (the plugin
  still loads), so only `noctalia plugins lint` bites - drop the key rather
  than shipping a red lint.

## Luau CLI, corpus and language gotchas

- The Luau CLI exposes NO `io` / `loadfile` / `os.execute`; `require` is the only
  file access and every required module runs in its OWN sandbox (a prelude
  cannot inject `ui`/`noctalia` into another module). So `run_tests.luau` cannot
  do source-shape guards on `service.luau`, `panel.luau`, `plugin.toml` or
  `catalog.toml` - those belong in the CI grep steps. Do not build render-tree
  stub harnesses to work around it (rejected as over-engineering).
- When a task edits a `defs` string constant, grep `run_tests.luau` for corpus
  cases pinning it BEFORE declaring the corpus out of scope.
- Require form differs by host: extensionless (`require("./scrub")`) in the CLI,
  literal (`require("./scrub.luau")` in the VM) - a shared module does the
  two-candidate `pcall` dance.
- `"" or "{}"` evaluates to `""` (empty string is truthy): an
  arguments-or-`"{}"` fallback NEVER fires for an empty string. Compare
  `a == ""` explicitly wherever a JSON object string is required.
- `ipairs` stops at the first nil, so `for _, n in ipairs({a, b, c, d})` is NOT a
  validation loop when a slot can be nil - it skipped a whole guard and then
  compared `nil <= 0`. Validate fields one by one, or `or -1` each slot.
- `local NAME` inside a moved block must NOT become `local P.NAME` - that is a
  syntax error, and the failed require aborts the whole wiring block so every
  later `P` field stays nil and the first reader dies far from the cause. Context
  table fields are ASSIGNED (`P.x = ...`), never declared. Run `luau-analyze`
  unfiltered (grep `SyntaxError`) - a filtered run once hid exactly this.

## Rust daemon

- A dropped future deletes nothing: `let _ = tokio::fs::remove_file(p);`
  compiles, warns nothing, and does NOTHING. Every quiet delete goes through
  `remove_quietly(path).await`. Check any `let _ = <future>` the same way - the
  symptom looked like "the daemon does not clean up", not like a code bug.
- `SO_PEERCRED` is AF_UNIX-only: on an accepted TCP socket it returns success
  with pid 0 / uid -1. The loopback accept path reads the peer uid from the
  socket's row in `/proc/net/tcp` instead, fails closed on any miss, and
  throttles the rejection log. `/proc` is initial-namespace, so user namespaces
  do not fool it.
- Credential files: `mode & 0o077 == 0` is the gate. The daemon REFUSES TO START
  on a group/world-readable `keys.json`/`token.txt` and re-checks on every read;
  the install script carries the one-time chmod migration so a pre-0.18.0 file
  cannot wedge the new daemon into a restart loop. `/keys/set`'s log line and
  response are built from a COUNT only, and a cargo test asserts no key material
  can appear in either.
- rusqlite: INTEGER columns need typed getters (`get::<i64>`) - the float path
  silently round-trips `updated_at`.
- Any daemon work that can exceed the shell's 30 s HTTP cap is a POST that
  returns an id plus a poll endpoint (the plugin polls from `update()`, never
  inside one callback).
- Start the daemon detached (`setsid nohup ... &`) or the tool call that spawned
  it takes it down with the shell. `state.dir` is `<dataDir>/daemon`;
  `daemon_root()` is its PARENT, which is where hop temp files live.
- A spawn that redirects `> out` creates the file EMPTY at spawn time; a poller
  that consumes and deletes it every tick eats it while the dialog is open and
  the later write lands on an unlinked inode (silently lost). Pattern: write
  `.tmp`, then rename conditionally. `runAsync`'s clamp is long-safe when the
  timeout is the third argument with a callback.
- Test a new endpoint against a THROWAWAY data dir (`esperd /tmp/x` plus the
  port/token files it writes) before landing: unit tests cannot see a file that
  was never deleted.

## Scrubbing and at rest

- `scrub.luau` is the only scrubber. A full 32 KB scan (all pattern classes plus
  the entropy layer) measures ~2 ms - safe in a callback. Re-scanning a whole
  40 x 12 KB history is ~30 ms - over budget.
- At-rest scrubbing must be MEMO-WARM before any budgeted callback: warm at
  ingest (`addMessage` scans the one incoming message), TRUST disk at load
  (`markScrubbed` for files this plugin wrote through `scrubAtRest`), and never
  `deepCopy` on the archive path - an encode/decode round trip mints fresh
  strings, so the weak-key memo misses and the whole conversation is re-scanned
  inside the watch callback (the "new chat crash" auto-disable). Shallow copies
  share the warm strings.
- A budget kill unwinds the whole callback and skips post-call cleanup: `pcall`
  the history write AND always set its retry stamp, or a killed save leaves
  `historyDirty` set and every 500 ms tick re-encodes the whole history (constant
  idle CPU).
- Entropy layer: floor 32 bytes / 4.5 bits/byte over `[%w%-%._~+/=]`, computed on
  the ORIGINAL case (lowercasing destroys the signal); prefix patterns run on the
  lowercased copy, which preserves byte length so spans splice back positionally.
  4.5 catches base64 secrets (~5.5) and leaves hex hashes (4.0) and ordinary URLs
  alone. Both passes are positional `find` loops - gmatch + re-find goes quadratic
  on token-dense pages.

## State keys

- `noctalia.state.set(key, false)` persists: `get` returns the Lua boolean
  `false`, and `false ~= nil` is TRUE. Never use `~= nil` / `== nil` as a
  truthiness test on a `state.get` result for a key that is ever set to `false`
  (about 20 of them: `tool_proposal`, `stream_stats`, `recording`,
  `stt_live_session`, `panel_open`, ...). Use `== true` or `type(v) == "table"`.
  Symptom when violated: a frame tick pinned on forever (12-20% of the noctalia
  process at idle, fans on). Local state (`M.*`, `P.*`) is exempt - nil means
  unset there.
- Consume-by-set handlers MUST gate the consume-set on a real payload. Watches
  deliver own sets (every set re-delivers to the same watch), and a freshly
  loaded VM's watch receives a delivery carrying the store's current value
  (observed: the loop re-armed itself across a hot-reload with no user
  action). An unconditional consume-set therefore re-delivers and re-sets
  forever: one delete/regenerate click armed ~275k deliveries/s in the service
  VM, two pegged threads, ~200% shell CPU, fans - with ZERO log lines and zero
  budget kills (each cycle is a ~3µs early-return). Disable+enable clears it
  (plugin state resets); a hot-reload re-arms it. Fixed for del_msg/regen_msg
  in 1.79.9; a CI source-guard asserts guard-before-set in both handlers.
  Fingerprint in the idle profile: DeferredCallPollSource wake ≈ main-loop
  loops, 50-100k/s.
- The panel runs in a SEPARATE VM without the service's `D` table: cross-VM
  requests ride state keys (`esper.fs_req` / `esper.fs_resp`) watched by the
  service.

## Storage and attachments

- Archiving the live chat moves (and REMOVES) `attachments/live`, so anything
  storing into a conversation dir must mkdir first - the 1.30.0 bug made the
  first attachment of every fresh chat fail.
- Since 1.30.0 user-picked files are COPIED into the attachments dir; only
  Esper-staged clipboard temps are moved. Picking the same file twice works.
- Attachment records carry `kind`/`path`/`name`/`size`/`mime`;
  `attachments/<conv-id>/` is the source of truth for stored images.

## Debugging gotchas

- Refusals are never silent by design: every picker/paste refusal produces an
  in-chat notice. On "the model can't see my image", grep the log for
  "not sent / encode failed / not vision / exceeded its CPU budget" FIRST.
- Screenshots of the panel used as test images create a feedback loop: the model
  reads the store-failed banner inside the screenshot and reports "no
  attachment" while looking at one. Test vision with neutral images.
- Esper's own in-chat explanations of its internals can be confabulated (a
  "wikipedia timeouts" story was really callback CPU kills, and the constant was
  15 s, not the claimed 20 s). Read `defs.luau` and the logs, not the model's
  self-report - and the same applies to these docs when they disagree with code.
- Fetch-test URLs must be fresh: the positive fetch cache TTL is 300 s, so a
  repeated URL makes no network call.
- The live plugin data dir is
  `~/.local/state/noctalia/plugins/data/nikitapz/esper`. Stale fossil dirs
  (`npz/mistral-companion`, `me/mistral-chat`, `me/esper`) exist - never locate
  it with `find ... | head -1`.
