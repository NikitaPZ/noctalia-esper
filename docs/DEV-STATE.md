# Esper development state

Current state only. A superseded entry is DELETED, not archived: history is
`git log`, durable lessons are `docs/LESSONS.md`, locked decisions are
`docs/ROADMAP.md`. Update this file in the session that changes what it
describes. If a line stops being true, rewrite or delete it - never append a
second version of the same fact.

## Current

- Plugin 1.81.0, daemon 0.21.0 (PROTOCOL 19), `plugin_api = 56`,
  `min_noctalia = 5.5.0`. `esper/plugin.toml` is the version authority;
  `catalog.toml` and `defs.luau` are kept in sync by CI.
- 1.81.0 adds the turn-end scroll jump: when a generating status
  (`thinking`/`streaming`) lands on `idle`/`error`, the panel's `status` swatch
  arms a one-shot `P.jumpPending` (only while the panel is open on the chat
  view), and the next chat render consumes it into the chat scroll's
  `revealKey` - the same prop panel_history/panel_memory use - targeting the
  last rendered `m<i>` card, so the viewport parks on the final message's TOP
  instead of staying pinned to its tail. The jump render drops
  `stickToBottom` (the two props fight over the offset); a fresh turn start
  re-arms bottom-following exactly like onSubmit (also repairs the stale
  `P.atBottom` a programmatic reveal leaves behind - the shell's reveal path
  never fires `onScroll`). Skipped while an approval banner is up (the banner
  is the bottom card and must stay pinned). The scroll mechanics come from the
  shell v5.6.0 source: reveal is edge-triggered on the `revealKey` VALUE
  (same key = no-op), consumed in the next layout pass, and a target taller
  than the viewport gets its start aligned to the viewport top.
- 1.80.3 (flash-check on codeblock copy buttons) landed without a DEV-STATE
  entry; described here only as a version marker.
- 1.80.2 fixes the "web search timed out" failure class. Diagnosis
  (2026-12-06, journal + history.json): the searches were NOT slow - the
  provider hops answered in ~0.5-2s, then the relay callback was CPU-killed
  INSIDE the delivery stretch (`formatResults` -> `scrubSecrets`,
  `scrub.luau` looksLikeSecret) with no catch. The kill escaped, the tool
  never reported, and the 45s tool-round watchdog answered
  "[tool execution failed: no result within 45s]", which the model reports as
  "web search timed out". The kills are load-inflated wall, not real work
  (same-day evidence: a caught 26ms render retry completed in 2ms). Fix:
  `safe.delivery` (pcall + ONE disarmed retry; guard() itself would re-run the
  whole callback and short-circuit on its resolved bookkeeping), wrapped
  around `web.luau relayCallReq`'s onDone (covers web_search, wiki, embed,
  deep-fetch extract, reminders), and `service.luau` `done` is now
  once-per-tool-call (mark-then-act) so the retry cannot double-deliver and a
  watchdog-late delivery cannot corrupt the batch. Known same-class exposure,
  NOT fixed here: `store.luau` and `voice.luau` bare relay callbacks,
  `tools.luau runFixedArgv`'s unguarded scrub (search_files died the same way
  in the 21:24 turn with no kill trace - worth its own pass).
- 1.80.1 is a dead-code drop, no behaviour change: the plugin-side
  `MEMORY_BACKFILL_BATCH` chain (defs local + export, memory local, corpus pin)
  went with the plugin-side embed batch step that 1.80.0 moved daemon-side
  (`/store embed_missing` fills one batch per call under the daemon's
  `EMBED_BATCH_MAX_INPUTS`).
- 1.80.0 / 0.21.0 (PROTOCOL 19) moves the last big-string stages off the
  plugin's 25 ms callback. Daemon-side now: web_search provider hops + result
  parsing (`POST /search`, new `search.rs`; the plugin keeps the provider
  chain, keys, fail/semantic caches, rerank and UNTRUSTED wrapping, and maps
  the daemon envelope's kind/status onto the exact failure strings the
  providers used to answer with); memory vector work (store modes `recall` and
  `embed_missing` - the plugin sends query/k/threshold/embed params, vectors
  never cross back, legacy entries load vector-less); the batched file-edit
  apply (`POST /fs/edit`, per-edit wording mirrored verbatim, so
  `pure.applyEdits` is deleted from the plugin); MCP tools/list shaping
  (128 tools/server, 64 KB schema caps) and tools/call reply flattening to a
  frame-sized part. `PROTOCOL` is 19 on both sides. The search fail cache for
  MAIN searches stays write-only (only wiki/fetch consult theirs) - the corpus
  pins that as the write-side contract.
- Pending acceptance for 1.80.0: a real web_search answers through the daemon
  (journal shows the `/search` hop, no provider fetch in the plugin VM);
  memory recall answers with daemon-scored results and legacy memories still
  load; a multi-edit edit_file lands with the per-edit lines; an MCP server
  with >128 tools or a >64 KB schema degrades honestly instead of blowing the
  callback.
- 1.79.9 fixes the del_msg/regen_msg consume-echo CPU storm. Both service
  handlers consumed their request key with an UNCONDITIONAL `state.set(key,
  false)`, but watches deliver own sets: the consume re-delivered to the same
  watch, which set again — one delete/regenerate click armed ~275k
  deliveries/s in the service VM, forever. Signature: two pegged threads,
  ~200% shell CPU, fans, and ZERO log lines (no budget kills either — each
  cycle is a ~3µs early-return). Found via the shell's idle profiler
  (`NOCTALIA_IDLE_PROFILE=1`, now set in the machine's umbriel config) plus a
  temporary watch-delivery counter hot-patched into the materialized copy.
  Disable+enable cleared it (plugin state resets); a hot-reload re-armed it
  (a freshly registered watch is delivered the store's current value). The
  consume set now sits behind the payload guard, with a CI source-guard
  asserting the guard-before-set order. It recurred 2026-12-06 ~18:36 anyway:
  the 18:13 shell start loaded a pre-fix 1.79.8 materialized copy and the
  background re-materialize rewrote 1.80.0 behind the running VMs ~24 ms later
  (startup race, LESSONS shell contracts); a chat delete/regen click re-armed
  the storm (~57k deferred wakeups/s, two pegged threads, zero logs), and a
  disable+enable on the fixed disk copy cleared it for good on 1.80.0.
- The 2026-12-05 voice audit landed in three commits. 1.79.6: `stream`
  survives the tts_prefs round-trip - the panel's Voice-view publish and the
  service's `tts_prefs` watch both rebuilt the table by hand and BOTH omitted
  `stream`, so touching any voice control silently disabled streaming TTS
  (every chunk whole-body; first audio 1.2-12.8 s for comparable text; journal
  fingerprint: 39 of 45 chunk requests `(whole body)` after a voice change,
  and a tts.json with no `stream` key). `defs.ttsPrefsFrom` (with the
  volume/expressiveness clamps moved in) is now the ONE normalizer for every
  crossing - panel publish, service watch, tts.json load - and the corpus
  pins it. 1.79.7 / 0.20.7: the daemon's underrun latch fires only when
  nothing is queued (see below), and `take_session` aborts in-flight chunk
  fetches (a stopped session's downloads used to run to completion on the
  shared h2 connection while the next session's chunks competed: journal
  `ttfb=39478/45009 ms` on chunks of an already-stopped session). 1.79.8: the
  daemon-probe callback no longer dies on the `loadSemCache`
  forward-reference (`web.luau` "attempt to call a nil value", 6x that day);
  the db-backed semantic cache loads after a probe again.
- Session B of the latency brief RAN (2026-12-05, idle account, 48458-byte
  wav, n=6): daemon ttfb min/median/max 391/1165/4869 ms, `curl -4` control
  606/4256/6690 ms - VERDICT: PROVIDER-SIDE. STT variance is the provider's;
  the daemon is exonerated on that path, and sessions C/D are moot for STT.
  Sessions E/F stay open only for a real push-to-talk turn the numbers do not
  explain.
- TTS streams by default (`tts.json` `stream = true`). The daemon pre-rolls
  up to 1 s of audio before spawning the player, and that wait is capped by
  `TTS_PREROLL_MAX_MS` (500 ms) of wall clock from the first byte: an unbounded
  pre-roll waits 1 s of audio DIVIDED BY the provider rate (~100 ms at 10x,
  5-6 s at 0.2x), which is what made the delay to the first word jump around.
  `stream = false` is the escape hatch: one whole request per chunk, highest
  latency. Provider SSE pacing is variable - see LESSONS before concluding the
  daemon is at fault.
- If playback outruns delivery the session latches to whole-chunk playback
  ("tts underrun: provider behind playback") and clears once 2 s is queued again
  ("tts underrun cleared: reservoir recovered"), so one slow stretch no longer
  makes every later sentence wait for its full generation. Since 0.20.7 the
  latch fires ONLY when nothing is queued: queued-but-unwritten audio is drain
  lag (a later chunk done while the head is in flight), not the provider
  falling behind - latching on it made the latch and its clear toggle every
  15 ms drain tick (495 latches / 488 clears in one afternoon, 9 pairs within
  a single second).
- 1.79.2 fixed the stop/drain race that made TTS intermittently silent: the
  drain could overtake the chunk requests and end a session with `played=0`
  while its audio was still in flight (journal: `tts stop played=0 failed=0`,
  plus a "TTS failed: nothing could be played" toast). The plugin now holds the
  stop until every chunk ack lands; the daemon holds an empty-queue drain for
  `TTS_STOP_GRACE_MS`. Contract in LESSONS.
- The Session A instrumentation from `docs/BRIEF-tts-stt-latency.md` is in
  (1.79.4, refined 1.79.5) and nothing else changed: no timeout, no pool, no
  pre-roll, no chunk sizing, no plugin behaviour. The journal now splits a voice
  request into provider time and our time -
  `stt transcribe <host> -> <status> (wav=N bytes, wavread=N ms, ttfb=N ms, body=N ms, total=N ms)`
  (a trimmed twin of it, `-> 0 (wav=N bytes, wavread=N ms, ttfb=N ms)`, on a
  transport error), `tts chunk N request ttfb=N ms` (`(whole body)` on the
  `stream = false` arm), `tts chunk N first delta after N ms`,
  `tts chunk N audio body after N ms`.
  `ttfb` starts at `send()`, so it is DNS + connect + TLS + upload + provider
  think time and compares directly with curl's `time_starttransfer`; `wavread`
  is our disk read and is NOT part of it (it was until 1.79.5, and a cold wav
  read is indistinguishable from a slow provider). Probe-verified against a fake
  local provider, not yet against La Plateforme.
- `cargo test` runs in CI since 1.79.5 (the `daemon-build` job installs
  alsa-utils so `stt_mic_argv_asks_for_headerless_pcm` has a recorder on PATH);
  before that a test count in a commit message was unverifiable. The suite is
  deterministic under parallel execution since 1.79.5: the mcp
  `load_servers_accepts_and_refuses` test and the
  `config_dir_servers_json_wins_over_the_legacy_data_dir_copy` test used the
  SAME `esper-mcp-cfg-<pid>` temp path and deleted each other's tree.
- Session B of the latency brief (provider vs daemon) is scripted:
  `docs/probe-voice-latency.sh` drives `/stt/transcribe` with one fixed wav and
  interleaves a `curl -4` control to the same endpoint, then prints both
  distributions and a verdict. It needs curl, journalctl and jq or python3,
  writes nothing outside the plugin data dir and never prints the key. It RAN
  on 2026-12-05 - result above.
- ACCEPTED 2026-12-06 (one human session, real use): the user reports TTS
  consistent with very little startup time. The 1.79.6-1.79.8 pending
  acceptance for the voice path is closed; the underrun latch (fire only when
  nothing is queued) and `take_session`'s abort of in-flight chunk fetches are
  confirmed good in the field.

## Open

- `esper: VOICE list gated: daemon not live` still logs when opening the
  Voice view while `/version` answers. Probe-verdict issue, not the voice
  path; reported open, not investigated.
- `luau-analyze` runs in `luau-tests.yml` over every plugin module (unfiltered,
  fails on `SyntaxError`), closing the guard gap that once let a duplicated
  215-line block in `web.luau` ship.

## Open external issues

- Intermittent server-side vision blindness on mistral-small-latest:
  byte-identical image requests sometimes come back blind and the model
  truthfully reports no image. Not user-side detectable or fixable;
  evidence collection only.

## Deployment machine (for testing)

- CachyOS (Arch), fish, Wayland, PipeWire (pw-cat / paplay / ffplay), `luau`
  on PATH - never download the Luau CLI zip. No IPv6 egress: keep `curl -4`.
- Shell: packaged Noctalia v5.6.0, plugin API max 56. Master-only API 57+ is
  NOT available here; do not derive availability from the changelog, and do
  not raise `plugin_api` / `min_noctalia` without cause.
- Running plugin code lives in the MATERIALIZED copy
  `~/.local/state/noctalia/plugins/materialized/nikitapz/esper/`. The source
  clone (`.../plugins/sources/nikitapz/repo`) has current refs but a STALE
  working tree (2026-12-06: far older than that sounds - plugin.toml says
  1.29.3 and the index holds staged materializer artifacts): read
  `git show origin/main:<path>`, never the tree files.
- Data dir `~/.local/state/noctalia/plugins/data/nikitapz/esper`
  (history.json, conversations/, memory.db, search.db, tts.json, tools.json,
  voicetape/, daemon/{port,token,keys}). User config dir
  `~/.config/noctalia/esper/{tools,skills,mcp}`.
- Logs: `~/.cache/noctalia/noctalia.log` (+ `.1` rotation);
  `journalctl --user -u esperd` ("esperd vX listening", "egress ...",
  "tts stop ..."). Headless drive:
  `noctalia msg plugin nikitapz/esper:brain all input "..."`.

## Operator gotchas

- Deploying an UNCOMMITTED tree is silently reverted: the shell
  re-materializes from the git source. After `esper-update`, check the
  `loaded vX` line against the manifest ("stale materialized copy?").
- `esper-update` self-verifies by waiting for a fresh "brain loaded vX" line,
  and that wait can MISS a reload that finished first. Confirm with
  `grep 'brain loaded v' ~/.cache/noctalia/noctalia.log | tail -1` before
  believing a failure.
- `plugin.toml` changes (settings, deps, version) need disable+enable or
  `noctalia msg config-reload`.
- Disabling or stopping the plugin ARCHIVES the live chat, which moves a
  history.json you may be inspecting.
- A deploy's per-file hot-reload storm can budget-kill panel render and
  auto-disable the panel entry; the final disable+enable clears it, then
  reopen the panel.
