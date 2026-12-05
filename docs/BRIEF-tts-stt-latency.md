# Brief: voice latency is variable (STT and TTS), and nobody has measured where

One job: find where the seconds go on a provider-backed voice request. No
behaviour changes until the measurement exists.

Tree this brief was written against: `main` at `8cb4250` (plugin 1.79.3, daemon
0.20.4, PROTOCOL 18). `path:line` anchors are from that commit; re-grep if they
drift.

Status: **Session A has landed** - plugin 1.79.4, daemon 0.20.5 (crate + `bin/`
+ `defs.DAEMON_BIN_SHA256` in one commit). The four log lines exist and were
probed against a fake local provider; none has been read on a controlled fast
run plus a slow run. Sessions B, C, E, F: not run.

Session D (H4, IPv6) is falsified at curl level - do not re-run it, and do not
"fix" the resolver either. `api.mistral.ai` has AAAA records, but v6 fails in
~1.5 ms (connection refused, exit 7, 3/3 runs) while v4 connects in ~15 ms with
an unauthenticated ttfb floor of 0.19-0.65 s. The unpinned resolver costs
~1.5 ms, not seconds - and a literal-v4 pin (`resolve_to_addrs`) would bypass
DNS64/NAT64 on IPv6-only networks and downgrade machines with working v6. The
two paths that pin v4 do it for their own reasons.

First wild sample, uncontrolled (deploy window, 18:49, not A6-compliant):
ttfb min 772 ms, p50 3978 ms, max 45009 ms, n=12. The two 39-45 s stragglers
were requested seconds after a fresh daemon start (a cold connection) and only
resolved after two session aborts - and cold connects are fast - so the stall
happens mid-connection or provider-side. That is Session C's shape; capture
`ss -tinp` across one slow turn.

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
| `played=` as a health signal | **Do not use it.** `tts.rs:1638` logs `played (complete)` for any successful *write*, and `tts stop played=N` reads a counter zeroed by `take_session()` (`tts.rs:163`) while the stop loop is not gen-scoped. A stop that resolves after a new session reports the new session's zero. Fix this before trusting a count. |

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
   `/stt/transcribe` (`stt.rs:809`), `/tts/chunk` both arms (`tts.rs:1148`,
   `tts.rs:1263`). A long streaming reply and a 3 KB transcription request are on
   the same connection.
3. **`read_keys()` runs per request** at five sites (`egress.rs:56` +
   the four callers). A `stat` plus a small JSON parse: microseconds, not
   seconds. Listed so it stops being a suspect, not because it is one.
4. **STT has a serial pre-chain before the provider ever sees a byte.**
   `stt_rec_stop` (`stt.rs:1029`) SIGTERMs the recorder group, waits up to **2 s**
   for it to exit, spawns the `pkill` backstop, sleeps **600 ms**, then optionally
   runs **ffmpeg** with a 20 s timeout. Only then does the plugin send the
   transcription (`esper/voice.luau:1422-1446` fires `sendWav` from that
   callback). None of this is logged with a duration.
5. **v4 pinning exists on two paths and not on this one.** The live-mic
   websocket resolves v4-only with the comment "this machine has no IPv6 egress"
   (`stt.rs:438-444`), and `/fetch` sorts v4 ahead of v6 for the same reason
   (`fetch.rs:125-131`). `egress_client()` does neither.
6. **The STT path has no timing log at all.** `stt transcribe {host} -> {status}`
   (`stt.rs:820`) is printed *after* the provider answered, so a 1 s run and a
   12 s run are indistinguishable in the journal. TTS at least has
   `tts first audio after {} ms ({buffer} ms buffered, preroll bytes|deadline)`
   (`tts.rs:1493`).

`docs/LESSONS.md` already records that provider SSE pacing is variable and that
"a second in-flight request of your own is what a slow probe usually is". Treat
both as load-bearing: **every measurement below runs on an idle account.**

## Protocol (identical for every session)

Without this, the numbers are noise.

1. Idle account: auto-TTS **off**, no chat reply in flight, no other Esper turn
   running, nothing else using the provider key.
2. Fixed inputs: the same `.wav` for STT, the same string for TTS (e.g. 61 chars,
   the length already in the journal).
3. Ten runs minimum, spaced ~10 s, one request at a time. Record every number.
4. Between the fast run and the slow run, capture the socket:

```fish
ss -tinp | grep -A1 esperd
```

`retrans`, `rtt` and the source port are the point. Same source port across runs =
the connection was reused.

5. Write the environment down with the numbers: `ip -br addr`, `ip route`,
   `resolvectl query api.mistral.ai` (or `dig +short AAAA api.mistral.ai` and
   `dig +short A api.mistral.ai`).

## Session A: the measurement (this one is mandatory and is the only edit)

Nothing about behaviour changes. Two log lines and one helper.

### A1. `stt_transcribe` phases - `esper/daemon/src/stt.rs:755`

Add `let t0 = Instant::now();` immediately after the `authorized` gate, then
record elapsed at three points and extend the existing line, **keeping the
`stt transcribe {host} -> {status}` prefix byte-identical** so existing greps and
the transport-error arm keep working:

```
stt transcribe api.mistral.ai -> 200 (wav=288044 bytes, body=2 ms, ttfb=1187 ms, total=1204 ms)
```

- `ttfb` = time from request entry to response **headers** (`send().await`
  returning) - this is the number that decides everything.
- `total - ttfb` = body read.
- Emit the same line on the transport-error arm (`stt.rs:815`) with `ttfb=` the
  elapsed time at the failure.

### A2. `stream_tts_audio` first byte - `esper/daemon/src/tts.rs:1135`

It already has `gen` and `seq`. Add one line after `send()` resolves and one at
first audio:

```
tts chunk 1 request ttfb=1310 ms
tts chunk 1 first delta after 1480 ms
```

`fetch_tts_audio` (`tts.rs:1259`) has no `seq`; add the same `ttfb` line with no
seq, or thread `seq` through.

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

## Session B: is it the provider or is it us? (no code)

The control experiment. Bypass the daemon completely.

```fish
set -l host api.mistral.ai
set -l data $HOME/.local/state/noctalia/plugins/data/nikitapz/esper
set -l key (jq -r --arg h $host '.[$h].key' $data/daemon/keys.json)
set -l wav $data/voice-in.wav   # or voice-in-gain.wav when mic gain is on

for i in (seq 10)
  curl -4 -s -o /dev/null \
    -w "%{time_namelookup} %{time_connect} %{time_appconnect} %{time_starttransfer} %{time_total}\n" \
    -H "Authorization: Bearer $key" \
    -F model=voxtral-small-transcribe-3-0 \
    -F file=@$wav \
    https://$host/v1/audio/transcriptions
  sleep 10
end
```

Never echo `$key`; never paste it. `keys.json` is `{host: {key, scheme}}`
(`KeySpec`, `egress.rs:41-45`); if the `jq` path comes back empty, print the KEYS
only (`jq 'keys'`) and fix the host string - never the values.

Then repeat the same loop **without** `-4`,
and once with `--http1.1`:

```fish
curl -s -o /dev/null -w "%{time_starttransfer}\n" ... # no -4
```

- `time_starttransfer` is the control's `ttfb`: compare it directly with A1.
- **If curl also swings between ~1 s and ~10 s** -> provider-side queuing,
  routing or account concurrency. Stop looking in the daemon; the deliverable
  becomes an honest UI ("transcribing...", already present) plus maybe a shorter
  STT budget. This is hypothesis **H1**.
- **If curl is flat at ~1 s and the daemon swings** -> the daemon adds it. Go to
  Session C.
- **If `-4` is flat and plain curl swings** -> hypothesis **H4**: no usable IPv6
  egress and nobody pinned v4 on this path.

Record, for each of the 10 runs: daemon `ttfb`, curl `-4` `time_starttransfer`,
curl default `time_starttransfer`, plus the `ss` retrans count.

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

## Session D: no IPv6 egress, unpinned (H4)

`egress_client()` resolves through `getaddrinfo` and its happy-eyeballs timeout
(300 ms in reqwest 0.12 unless overridden), while the live-mic path and `/fetch`
both force v4 explicitly because this machine has no IPv6 egress. So a v6 address
with no route should cost ~0.3 s, **not** seconds - if Session B shows plain curl
slow and `-4` fast, that assumption is wrong and the fallback is the problem.

**Falsifier:** `dig +short AAAA api.mistral.ai` returns nothing, or the daemon's
variance matches curl's default-vs-`-4` difference. **Test:** one-off build with
`.resolve_to_addrs(host, &[v4 addr])` (the pattern already exists in
`fetch.rs:733-737`) and the same 10-run protocol.

If it holds, the fix is to make `egress_client()` consistent with the two paths
that already know this - and it is a one-place change, no new dependency.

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
Environment: <ip -br addr, route, A/AAAA answers>
Runs (10): <ttfb / ttfb_curl4 / ttfb_curl_default / ss retrans per run>
Fast run: <which fields explained it>
Slow run: <which fields explained it>
Verdict: confirmed | falsified | inconclusive
Next: <the one session the evidence points at>
```

A session that ends "falsified" with ten numbered runs is a success. A session
that ends with a code change and no numbers is not.
