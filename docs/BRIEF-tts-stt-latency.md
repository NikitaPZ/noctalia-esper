# Brief: voice latency is variable (STT and TTS), and nobody has measured where

One job: find where the seconds go on a provider-backed voice request. No
behaviour changes until the measurement exists.

Tree this brief was written against: `main` at `28fa0bb` (plugin 1.79.5, daemon
0.20.6, PROTOCOL 18, deployed). `path:line` anchors were re-verified there;
re-grep if they drift.

## START HERE (cold session: do these four steps, then stop)

| | |
| --- | --- |
| Session A (instrumentation) | **landed** - 1.79.4 / 0.20.5, refined 1.79.5 / 0.20.6. Do not redo it. |
| Session B (provider or us) | **not run under protocol.** One uncontrolled sample exists (below). |
| Session D (IPv6 / v4 pin) | **CLOSED - falsified and withdrawn.** See Session D; do not re-open it. |
| Sessions C, E, F | **none run.** |
| This session's job | **Session B**, controlled, then follow its verdict. |

1. **Preflight.** The running daemon must be 0.20.6+ (the `wavread=` field). If
   `esper/daemon/bin/version.txt` is ahead of the running daemon, deploy with
   `esper-update` and confirm `journalctl --user -u esperd | grep 'listening on'`
   reports the new version. A pre-1.79.5 daemon cannot answer Session B.
2. **Run the probe** on the machine that has the daemon and the provider key:

   ```fish
   ./docs/probe-voice-latency.sh -n 10
   ```

   Ten runs of the daemon's own `/stt/transcribe` route with one fixed wav,
   interleaved with a raw v4 control to the same endpoint; it prints both
   distributions and a VERDICT line. Nothing is installed, nothing outside the
   plugin data dir is written, and the key is never printed.
3. **Paste its whole output** back, plus `ip -br addr`, `ip route`, and
   `ss -tinp | grep -A1 esperd` captured between two runs. The `ss` capture is
   not optional any more: the only real sample so far points at a mid-connection
   stall, which is exactly what `retrans`/`rtt` on that socket would show.
4. **Follow the verdict** to the next session below. One hypothesis per session;
   a falsified hypothesis with the numbers is a success.

### What is already known, and what it does not prove

- **H4 (IPv6 / unpinned resolver) is falsified** - measured, not argued. Do not
  re-run it, and do not "fix" the resolver: `api.mistral.ai` does publish AAAA
  records, but v6 fails in ~1.5 ms (connection refused, exit 7, 3/3 runs) while
  v4 connects in ~15 ms with an unauthenticated ttfb floor of 0.19-0.65 s. An
  unpinned resolver therefore costs ~1.5 ms, not seconds. A literal v4 pin
  (`resolve_to_addrs`) would bypass DNS64/NAT64 on IPv6-only networks and
  downgrade machines whose v6 works. The two paths that pin v4 do it for their
  own reasons, not as a template.
- **One uncontrolled sample** (deploy window, 18:49, not protocol-compliant):
  daemon `ttfb` min 772 ms, p50 3978 ms, max 45009 ms, n=12. The two 39-45 s
  stragglers were issued seconds after a fresh daemon start, i.e. on a cold
  connection - and cold connects measure ~15 ms - so the stall happens
  mid-connection or provider-side. That is Session C's shape, which is why step 3
  asks for the socket state across a slow turn.
- It is a **sample, not a result**: 12 opportunistic turns with no control
  column cannot separate "provider is slow" from "our connection is wedged".

## The symptom

Both voice directions, same machine, same account, minutes apart:

- **STT**: one utterance transcribes in about a second. The same sentence, later
  the same session, takes ~12 s. Nothing errors - it is slow, then normal.
- **TTS**: the first word lands after ~2 s on some replies and ~7 s on others for
  comparable text. Journal shape (`tts session start` -> `tts player pipe grown`)
  showed gaps of 2 s, 6 s, 8 s and 11 s across one afternoon.

Expectation is the pre-1.79 behaviour: a small, consistent delay, every turn.

## What is already ruled out (do not redo this work)

| Ruled out | Evidence |
| --- | --- |
| TTS stop/drain race ending sessions with `played=0` | Fixed in 1.79.2 (#5). Symptom was silence, not a slow start. |
| Unbounded pre-roll | Fixed in 1.79.3 (#7): `TTS_PREROLL_MAX_MS` caps the wait from the first byte. The erratic first-word delay survived the fix. |
| The underrun latch | It only fires after the player is already running; it cannot delay the first word. |
| Streaming being off | `tts.json` has no `stream` key and `defaultTtsPrefs().stream = true` (`esper/voice.luau:73`), so `body.stream = true` is sent (`esper/voice.luau:577-579`). |
| Panel render path | Already coalesced/windowed; unrelated to voice start. |
| IPv6 / the unpinned resolver (H4) | Falsified at curl level: v6 fails in ~1.5 ms (refused), v4 connects in ~15 ms with a 0.19-0.65 s unauthenticated floor. Measured, not argued - see Session D, which also withdraws the v4-pin "fix". |
| `played=` as a health signal | **Do not use it.** `tts.rs:1694` logs `played (complete)` for any successful *write*, and `tts stop played=N` reads a counter zeroed by `take_session()` (`tts.rs:163`) while the stop loop is not gen-scoped. A stop that resolves after a new session reports the new session's zero. Fix this before trusting a count. |

The two fixes above prove the shape of the problem: **each one corrected a
downstream state machine that reacts to provider timing. Neither changed provider
timing.** That is why the symptom is still here, and why the next commit must be
instrumentation.

## What STT and TTS share (verified in this tree)

Everything below is one path. That is the whole reason to suspect it.

1. **One global HTTP client for all provider egress.** `egress_client()`
   (`esper/daemon/src/main.rs:413-417`) sets `connect_timeout` (10 s,
   `egress.rs:31`) and `pool_idle_timeout` (90 s, `egress.rs:34`) and
   deliberately sets **no read or total timeout** (comment at `main.rs:407-409`).
   The crate enables `http2` with rustls ALPN (`esper/daemon/Cargo.toml`), so to
   `api.mistral.ai` this is **one multiplexed TCP connection reused by every
   caller**.
2. **Who uses it**: chat stream (`chat.rs:104`), generic relay (`egress.rs:837`),
   `/stt/transcribe` (`stt.rs:817`), `/tts/chunk` both arms (`tts.rs:1148`,
   `tts.rs:1294`). A long streaming reply and a 3 KB transcription request are on
   the same connection.
3. **`read_keys()` runs per request** at five sites (`egress.rs:56` +
   the four callers). A `stat` plus a small JSON parse: microseconds, not
   seconds. Listed so it stops being a suspect, not because it is one.
4. **STT has a serial pre-chain before the provider ever sees a byte.**
   `stt_rec_stop` (`stt.rs:1062`) SIGTERMs the recorder group, waits up to **2 s**
   for it to exit (`stt.rs:1098-1102`), spawns the `pkill` backstop, sleeps
   **600 ms** (`stt.rs:1117`), then optionally runs **ffmpeg** with a 20 s timeout
   (`stt.rs:1122-1138`). Only then does the plugin send the transcription
   (`esper/voice.luau:1422-1446` fires `sendWav` from that callback). None of this
   is logged with a duration.
5. **v4 pinning exists on two paths and not on this one** - and that asymmetry
   is CORRECT, measured: the live-mic websocket resolves v4-only (`stt.rs:438-444`)
   and `/fetch` sorts v4 ahead of v6 (`fetch.rs:125-131`), while `egress_client()`
   leaves it to the resolver. v6 fails in ~1.5 ms here, so the unpinned path costs
   nothing; see Session D for why pinning it would be a regression.
6. **The STT path had no usable timing log.** Until 1.79.4 the only line,
   `stt transcribe {host} -> {status}` (`stt.rs:845`), printed *after* the
   provider answered, so a 1 s run and a 12 s run read identically in the
   journal; A1 below is what fixed that. TTS already had
   `tts first audio after {} ms ({buffer} ms buffered, preroll bytes|deadline)`
   (`tts.rs:1550`).

`docs/LESSONS.md` already records that provider SSE pacing is variable and that
"a second in-flight request of your own is what a slow probe usually is". Treat
both as load-bearing: **every measurement below runs on an idle account.**

## Protocol (the probe implements 1-3 and 5; do not improvise around it)

Without this, the numbers are noise.

1. Idle account: auto-TTS **off**, no chat reply in flight, no other Esper turn
   running, nothing else using the provider key.
2. Fixed inputs: the same `.wav` for STT, the same string for TTS (e.g. 61 chars,
   the length already in the journal).
3. Ten runs minimum, spaced ~10 s, one request at a time (`-n 10`, default gap).
4. Between the fast run and the slow run, capture the daemon's socket:

   ```fish
   ss -tinp | grep -A1 esperd
   ```

   `retrans`, `rtt` and the source port are the point. Same source port across
   runs = the connection was reused, which is Session C's whole mechanism.
5. Write the environment down with the numbers: `ip -br addr`, `ip route`,
   `dig +short AAAA api.mistral.ai` and `dig +short A api.mistral.ai`.

## Session A: the measurement (SHIPPED - history, do not redo)

Nothing about behaviour changes. This is what 1.79.4/1.79.5 already shipped; it
stays here so a number in the journal can be traced back to its source.

### A1. `stt_transcribe` phases - `esper/daemon/src/stt.rs:755` (shipped in 1.79.5)

Three clocks, kept separate on purpose, **with the
`stt transcribe {host} -> {status}` prefix byte-identical** so existing greps and
the transport-error arm keep working:

```
stt transcribe api.mistral.ai -> 200 (wav=288044 bytes, wavread=1 ms, ttfb=1187 ms, body=2 ms, total=1192 ms)
```

- `ttfb` starts at `send()` (`stt.rs:819`): DNS + connect + TLS + upload + the
  provider's think time. This is the only number comparable with curl's
  `time_starttransfer`, and the one that decides everything.
- `wavread` is our own disk read (`stt.rs:792`). It used to be inside `ttfb`,
  which made a cold multi-MB wav indistinguishable from a slow provider - the
  exact confusion Session B is trying to settle.
- `body` has its own clock (`stt.rs:840`); `total - ttfb` would fold `wavread`
  and the multipart build back into it.
- The transport-error arm prints the same `wav=` / `wavread=` / `ttfb=` fields
  (`stt.rs:825`).

### A2. `stream_tts_audio` first byte - `esper/daemon/src/tts.rs:1138`

It already has `gen` and `seq`. Add one line after `send()` resolves and one at
first audio:

```
tts chunk 1 request ttfb=1310 ms
tts chunk 1 first delta after 1480 ms
```

`fetch_tts_audio` (`tts.rs:1285`) has no `seq`; thread it through so both arms
name the chunk the same way the failure and `played` lines do.

### A3. TTS session line

`tts session start` already exists. Keep `tts first audio after N ms` as the
end-to-end number; the new lines place the provider inside it.

### A4. Do not touch

No timeouts, no pool settings, no retry, no pre-roll value, no chunk sizing, no
plugin code. If you feel the urge to "just also try X", that is Session C or D,
not this one.

### A5. Verify

```
cd esper/daemon && cargo build --release && cargo test
cp target/release/esperd bin/esperd
head -1 bin/version.txt          # must equal Cargo.toml version
sha256sum bin/esperd             # paste into defs.luau DAEMON_BIN_SHA256
luau esper/tests/run_tests.luau  # "N assertions, M failures": N must not drop, M = 0
```

Bump crate version + `bin/version.txt` + `defs.luau` pin **in the same commit**
(CI enforces all three). Deploy with `esper-update`, then confirm
`brain loaded v1.79.4` (or whatever the bump is) plus a running daemon whose
`/version` reports the new crate version.

### A6. Acceptance for Session A

One fast run and one slow run, both fully explained by the new lines. Concretely,
one of these three must be true afterwards:

1. `ttfb` is ~1 s on the fast run and ~10 s on the slow run -> the stall is
   between the daemon and the provider. Go to Session B.
2. `ttfb` is small in both runs, but the plugin's own
   `esper: STT transcribe start model=` -> `esper: STT http=` gap is large ->
   the time is outside the daemon. Go to Session E.
3. `ttfb` is small, and the gap is small, but the user still hears the delay ->
   the wait is after the audio arrived (player, pre-roll, pipe). Re-read
   `tts first audio after N ms` before concluding anything.

## Session B: is it the provider or is it us? (no code to write)

`docs/probe-voice-latency.sh` **is** this session. The manual loop this section
used to describe needed a human to press the mic ten times, which an agent
cannot do; the script posts to the daemon's loopback route directly, with the wav
and the token the plugin would use, and reads the daemon's own `ttfb=` out of the
journal for the matching run.

```fish
./docs/probe-voice-latency.sh -n 10                  # 10 runs, 10 s gap
./docs/probe-voice-latency.sh -n 20 -g 5             # tighter, if it is noisy
ESPER_STT_WAV=$DATA/probe.wav ./docs/probe-voice-latency.sh
```

It finds its own wav, so no recording step and no human is needed: the last
push-to-talk upload (`voice-in.wav`), else a taped utterance
(`voicetape/u-*.wav`), else a 3 s tone synthesized with ffmpeg - content is
irrelevant to latency, only a comparable payload is. A non-RIFF file is refused
rather than measured.

What the two columns mean:

- **daemon column** - the `ttfb` the daemon logged for that run: DNS + connect +
  TLS + upload + provider think time, i.e. the plugin's real wait
  (`stt.rs:819`; `wavread` is split out so our own disk read cannot hide in it).
- **curl column** - `time_starttransfer` from a plain `curl -4` to the same
  endpoint with the same wav: the same measurement with the daemon out of the
  picture.

Read the verdict it prints:

- **PROVIDER-SIDE** (curl swings too) -> hypothesis **H1**. Session B is DONE:
  record the numbers and stop looking in the daemon. The only honest follow-ups
  are product decisions (a shorter STT budget, a visible "still transcribing"
  state), not more daemon code.
- **DAEMON-SIDE** (daemon swings, curl flat) -> go to **Session C**.
- **flat on both** -> the 12 s does not live on a single idle `/stt/transcribe`.
  The probe sends ONE request with nothing else in flight; a real turn sends one
  while a chat stream and several TTS chunks share the same connection. So the
  next step splits on one observation, not on taste:
  - **real turns still wild while this probe is flat** -> the difference is
    CONCURRENCY, not code in this route: go to **Session C** and capture
    `ss -tinp` during a real slow turn. Do not go to E/F on this evidence.
  - **real turns fine too** -> the delay is outside the request: **Session E**
    (`rec/stop` pre-chain) then **Session F** (plugin queueing behind the 25 s
    stop slice).
- **NO CONTROL DATA** -> there is no bearer key for that host in `keys.json`, so
  nothing splits provider from daemon. Fix it and re-run; never read it as
  daemon-side.

Only if the script cannot run at all (no key, no `jq`/`python3`, daemon on
another box), fall back to the raw loop - same wav, same endpoint, ten times:

```
set -l data $HOME/.local/state/noctalia/plugins/data/nikitapz/esper
set -l key (jq -r '.["api.mistral.ai"].key' $data/daemon/keys.json)
for i in (seq 10)
  curl -4 -s -o /dev/null -w "%{time_starttransfer}
" -H "Authorization: Bearer $key" -F model=voxtral-small-transcribe-3-0 -F file=@$data/voice-in.wav https://api.mistral.ai/v1/audio/transcriptions
  sleep 10
end
```

Never echo `$key`; never paste it. `keys.json` is `{host: {key, scheme}}`
(`KeySpec`, `egress.rs:41-45`). Repeating the loop **without** `-4` is optional:
it is the one observation that would re-open Session D, and H4 has already been
falsified at curl level (v6 fails in ~1.5 ms), so expect it to point at the
provider instead.

## Session C: the shared pooled connection (H2)

**Mechanism.** One h2 connection to `api.mistral.ai` carries the chat stream, the
STT upload and every TTS chunk. Two ways that turns into seconds:

- a **half-open connection** (peer or a stateful middlebox dropped it silently).
  `connect_timeout` does not apply to a reused connection and there is no read
  timeout, so the request sits on a dead socket until TCP retransmits succeed -
  intervals that double (1 s, 3 s, 7 s...), which is exactly the "some 2 s, some
  7 s" shape. No error is logged, because nothing failed.
- **contention with a live stream**: a long reply saturating the connection (TCP
  head-of-line, plus h2 connection-level flow control) delays a small request's
  first byte by however long the stream is behind.

**Cheap discriminator, no code:** in Session B's `ss -tinp` output, look for
`retrans:` on the daemon's socket growing across the slow run, and for the same
source port in both runs.

**Why this is now the leading daemon-side hypothesis:** the one real sample (see
START HERE) has 39-45 s stragglers that were issued seconds after a daemon start,
i.e. on a connection that had just been established - and cold connects measure
~15 ms. A stall that long on a *fresh* connection is either a wedged reused socket
or the provider holding the request; it is not DNS, not TLS setup and not our
disk read.

**Decisive experiment (one-off build, do not merge):** in `egress_client()` add
`.pool_max_idle_per_host(0)` (fresh connection per request) and rebuild. Run the
same 10-request protocol.

- Variance gone -> the pool is the cause. The real fix is then a decision, not a
  patch: separate clients per work class (interactive voice vs chat stream), or a
  short `read_timeout` on the voice arms so a dead socket fails fast and retries
  visibly instead of hanging.
- Variance unchanged -> the pool is not it. Revert line, keep the log lines.

Second one-off worth one run if the first is inconclusive: `.http1_only()`. If
variance disappears, it is h2 stream/connection contention, not the pool.

## Session D: no IPv6 egress, unpinned (H4) - CLOSED, falsified

**Result: H4 is dead, and the proposed fix is withdrawn.** Measured at curl level
on the deploy machine:

- `api.mistral.ai` does publish AAAA records, so the resolver is not skipping v6.
- v6 attempts fail in **~1.5 ms** (connection refused, exit 7, 3/3 runs) - a
  refused connection, not a black-holed one, so there is no happy-eyeballs wait
  to lose. v4 connects in **~15 ms** and shows an unauthenticated ttfb floor of
  **0.19-0.65 s**.
- An unpinned resolver therefore costs about **1.5 ms**, which cannot produce
  second-scale stalls.

**Do not implement the v4 pin.** `.resolve_to_addrs` was the fix this section
used to propose; it would bypass DNS64/NAT64 on IPv6-only networks and downgrade
machines whose v6 works, to save 1.5 ms on this one. The two paths that pin v4
(live mic, `/fetch`) do it for their own transport reasons and are not a template
(`fetch.rs:733-737`).

Re-open only if a controlled run shows curl-vs-daemon variance that matches a
resolver difference - and that has not happened once.

## Session E: the STT pre-chain (H3)

Only if A6 case 2 fires. `stt_rec_stop` can spend 2 s waiting on a recorder that
ignores SIGTERM, 600 ms sleeping unconditionally, and an unbounded-looking ffmpeg
run (20 s timeout, but typically tens of ms). Add one line:

```
stt rec stop (kill=2010 ms, flush=601 ms, gain=34 ms, gained=true)
```

- `kill` near 2000 ms on every run is the recorder not dying on SIGTERM - a real
  bug with a real fix (signal handling / shorter SIGTERM window).
- `gain` scaling with recording length and machine load means the gain pass
  belongs off the critical path (fire it, upload the raw wav, apply gain only for
  the levels line).
- If all three are small, this hypothesis dies here and the 12 s is in A1's
  `ttfb` after all.

## Session F: plugin-side queueing (H6)

Only if the daemon says it was fast and the user still waits. `voiceRelayCall`
(`esper/voice.luau:268-295`) issues every relay call through the shell's
`noctalia.http`. The TTS drain holds **25 s** slices open
(`defs.DAEMON_TTS_STOP_SLICE_SECONDS`, `esper/defs.luau:1242`). If the shell
serialises or bounds concurrency per host, a request issued during a drain waits
for it - and a stop slice is exactly what runs at the end of the previous turn.

**Measurement** (the only plugin-side instrumentation allowed): in
`voiceRelayCall`, one `noctalia.nowMs()` before `noctalia.http` and one in the
callback, plus a single line when the delta exceeds ~500 ms:

```
esper: STT RELAY issue->callback 8104 ms (daemon said 1180 ms)
```

Two `nowMs()` calls and one log are inside the 25 ms budget; nothing else about
this hypothesis may touch the plugin.

## Non-goals

- Do not touch the pre-roll, `TTS_PREROLL_MAX_MS`, the underrun latch, or
  `drain_settled()`. They were fixed twice; a third guess is not a diagnosis.
- Do not "improve" buffering or chunk sizing. `stream = false` is the documented
  escape hatch and its cost is understood (full generation latency per chunk) -
  using it is a product decision, not a diagnostic.
- Do not fan the chunk requests back in sequentially "to see". That is H2's
  territory and it needs the numbers first.
- Do not treat `played=` / `failed=` as evidence until the counter is gen-scoped
  and only incremented when a chunk actually completed.
- No new dependencies. No new globals. No behaviour change in Session A.

## Constraints that still apply

- **~25 ms CPU per async callback.** All new logging is `eprintln!` in the
  daemon (it lands in the journal, costs nothing on the plugin budget). Exactly
  one optional plugin-side pair of timestamps in Session F.
- Keep `safe.guard`/`safe.watch` wrappers where the plugin is touched at all.
- `esper/plugin.toml` is the version authority; `catalog.toml` and `defs.luau`
  must move with it. Daemon: crate version + `bin/version.txt` +
  `defs.DAEMON_BIN_SHA256` in one commit, CI checks all three.
- Corpus gate: `luau esper/tests/run_tests.luau` prints `N assertions, M
  failures`. Record N before the change and require N equal and M = 0 after.

## What to report back per session

One block, no prose:

```
Session: A | B | C | D | E | F
Hypothesis: <H1|H2|H3|H4|H6>
Probe: <paste ./docs/probe-voice-latency.sh output verbatim>
Environment: <ip -br addr, route, A/AAAA answers>
Runs (10): <ttfb / ttfb_curl4 / ttfb_curl_default / ss retrans per run>
Fast run: <which fields explained it>
Slow run: <which fields explained it>
Verdict: confirmed | falsified | inconclusive
Next: <the one session the evidence points at>
```

A session that ends "falsified" with ten numbered runs is a success. A session
that ends with a code change and no numbers is not.
