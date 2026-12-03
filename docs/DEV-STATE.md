# Esper development state

Live project state. Any commit that changes landed behavior updates
this file in the SAME commit: what changed, the version (as a
one-liner; esper/plugin.toml stays the single source of truth), pending
machine acceptance, open bugs. Older history lives in git log. A second
agent (Vibe) verifies landings against the repo after each push and
reads this file as the entry point, so keep it truthful.

## Current: 1.54.2

TTS stop-slices: /tts/stop answers in bounded 25s slices with a done
flag (the shell hard-caps any plugin HTTP request at 30s wall-clock);
the plugin self-chains slices from response callbacks, no timers. The
daemon enforces the 300s TTS session cap across slices.

Recent history, newest first (versions also in git log):

- 1.54.2 stop-slices: sliced stop drain under the 30s shell cap;
  one-slice flake tolerance; drain-timeout fallback
- 1.54.1 budget-kill armor: guardedDone unconditional retry with
  wall=/retry= telemetry; extract-stage armor (idempotent retry,
  headTruncated fallback); rerank launch hoist
- 1.54.0 stage 4a: TTS relay (daemon /tts session endpoints, raw-PCM
  single player per session, /egress DELETE, voice list/clone/delete
  on the relay)
- 1.53.4 budget-kill trip-wire logging
- 1.53.2/1.53.3 fetch CPU hotfix: rerank embed decode offloaded to
  spawned python3, extract/rerank caps, resolved-at-delivery records,
  hop User-Agent, relay cooldown + heal
- 1.53.0/1.53.1 stage 3b: web_fetch hop chain rides the relay with
  plugin-pinned DNS + sidecar refresh hotfix
- 1.52.0 stage 3a: keyed search providers + embeddings + deep fetch
  ride /egress
- 1.51.0/1.51.1 stage 2: provider chat rides /egress + install/restart
  hotfixes

## Pending

1. 1.54.2 machine acceptance, after `esper-update` (the sidecar
   self-refreshes to the matching crate via the PROTOCOL probe):
   - (a) long multi-sentence auto-speak reply: no failure toast, full
     playback, chat log line "TTS relay played N chunk(s)", sidecar
     journal shows "tts stop slice done=false" lines then "tts stop
     played=N failed=0";
   - (b) short one-chunk reply still plays;
   - (c) stop button cuts instantly.
2. Budget-kill telemetry decider (1.54.1). Collect "WEB FETCH
   budget-kill caught wall=Nms retry=Mms" lines from normal fetch use.
   retry in low single-digit ms = spurious kill -> report upstream to
   noctalia-dev (shell CPU accounting). retry ~= wall = real burn ->
   pull stage 5 forward. Either way, that was the LAST patch round
   for budget kills.
3. Next feature: sidecar stage 4b, STT (design in docs/ROADMAP.md).
4. Housekeeping, no rush: stale settings.toml lines (auto_tts /
   tts_model / tts_voice moved to the panel Voice view + tts.json);
   voice curl-chain deletion after some weeks of stable relay voice
   (first deletion candidate under the fallback policy).

## Open external issues

- Intermittent server-side vision blindness on mistral-small-latest:
  byte-identical image requests sometimes come back blind (the model
  truthfully reports no image). User-side cannot detect or fix;
  evidence collection only.

## Deployment machine facts (for testing)

- CachyOS (Arch), fish shell, Wayland, PipeWire (pw-cat / paplay /
  ffplay present), python3 present, `luau` on PATH (never download the
  Luau CLI zip). No IPv6 egress (the wired connection is v4-only via
  nmcli; keep `curl -4` pinning anyway).
- Noctalia packaged release v5.6.0, plugin API max 56. Esper's
  manifest floor is plugin_api = 56; do not raise it without cause.
- RUNNING plugin code: ~/.local/state/noctalia/plugins/materialized/
  nikitapz/esper/. Source clone: ~/.local/state/noctalia/plugins/
  sources/nikitapz/repo - refs stay current but the WORKING TREE is
  stale; read with `git show origin/main:<path>`, never from the
  tree files.
- Live plugin data dir: ~/.local/state/noctalia/plugins/data/nikitapz/
  esper (history.json, conversations/, memory.db, search.db,
  tts.json, tools/, sidecar/{port.txt,token.txt,keys.json}).
- Shell log: ~/.cache/noctalia/noctalia.log (+ .1 rotation). Sidecar:
  `journalctl --user -u esper-sidecar` ("esper-sidecar vX listening",
  "egress ...", "tts stop ..." lines).
- `esper-update` (fish) is self-verifying: it waits for the fresh
  "brain loaded vX" log line. Run it after landing, then run the
  pending machine acceptance.
- Headless drive: `noctalia msg plugin nikitapz/esper:brain all input
  "..."`.
