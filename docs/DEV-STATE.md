# Esper development state

Current state only. A superseded entry is DELETED, not archived: history is
`git log`, durable lessons are `docs/LESSONS.md`, locked decisions are
`docs/ROADMAP.md`. Update this file in the session that changes what it
describes. If a line stops being true, rewrite or delete it - never append a
second version of the same fact.

## Current

- Plugin 1.79.5, daemon 0.20.6 (PROTOCOL 18), `plugin_api = 56`,
  `min_noctalia = 5.5.0`. `esper/plugin.toml` is the version authority;
  `catalog.toml` and `defs.luau` are kept in sync by CI.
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
  makes every later sentence wait for its full generation.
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
  distributions and a verdict (provider-side / daemon-side / flat / no control).
  It needs curl, journalctl and jq or python3, writes nothing outside the plugin
  data dir and never prints the key. It finds its own input (last push-to-talk
  upload, else a `voicetape/u-*.wav`, else a 3 s ffmpeg tone - content does not
  affect latency), so a probe run needs no human and no recording step. Not yet run against La Plateforme under
  protocol; one uncontrolled sample of real turns gave daemon `ttfb` min 772 ms,
  p50 ~4 s, max 45 s (n=12, deploy window), which is a sample, not a result.
- IPv6 / the unpinned `egress_client` resolver is FALSIFIED and Session D of the
  latency brief is closed: `api.mistral.ai` publishes AAAA, but v6 fails in
  ~1.5 ms (connection refused) while v4 connects in ~15 ms with a 0.19-0.65 s
  unauthenticated `ttfb` floor. The unpinned resolver costs ~1.5 ms, so it cannot
  cause second-scale stalls, and pinning v4 with `resolve_to_addrs` would break
  DNS64/NAT64 for ~1.5 ms - do not implement it. The v4 pinning in the live-mic
  path and `/fetch` is a transport decision for those paths, not a template.
- Pending acceptance: one human speaker turn after 1.79.3 - the first word
  should land within ~0.5 s of the first audio byte even on a slow provider
  (`tts first audio after N ms (... preroll bytes|deadline)` in the journal
  says which path started it), and no `played=0 failed=0` on a reply that spoke.
- Pending acceptance for 1.79.4: one fast run and one slow run, both explained
  by the lines above (brief A6). Sessions B-F are measurements, none has run
  yet, and no behaviour change lands until one has.

## Open

- `esper: VOICE list gated: daemon not live` still logs when opening the
  Voice view while `/version` answers. Probe-verdict issue, not the voice
  path; reported open, not investigated.
- `loadReminders` / `loadSemCache` still run before the boot probe, so on a
  cold boot they take the degraded path and are never re-run once the relay
  goes live (`loadMemory` was fixed with `D.ensureMemoryLoaded`). Candidate
  follow-up, same shape as that fix.
- No `luau-analyze` step in `luau-tests.yml`, so the whole class of bug that
  shipped a duplicated 215-line block in `web.luau` has no CI guard. Locally it
  is only ever run by hand, unfiltered, on the touched modules.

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
  working tree: read `git show origin/main:<path>`, never the tree files.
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
