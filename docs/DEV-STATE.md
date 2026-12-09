# Esper development state

Current state only. A superseded entry is DELETED, not archived: history is
`git log`, durable lessons are `docs/LESSONS.md`, locked decisions are
`docs/ROADMAP.md`. Update this file in the session that changes what it
describes. If a line stops being true, rewrite or delete it - never append a
second version of the same fact.

## Current

- Plugin 1.86.0, daemon 0.21.1 (PROTOCOL 19), `plugin_api = 57` (floor bump;
  `min_noctalia` dropped - an unknown key under 5.7.0's manifest schema).
  `esper/plugin.toml` is the version authority; `catalog.toml` and
  `defs.luau` are kept in sync by CI. (1.80.3/1.83.1 - a
  codeblock copy-button flash fix, a history glyph fix - landed without
  DEV-STATE entries.)
- 1.86.0 rides the packaged shell 5.7.0 (plugin API max 60, verified against
  the installed binary and the v5.7.0 tag): the manifest declares
  `plugin_api = 57`, which activates the panel's held-key repeat branch
  (`onKey` third argument, synthetic release on panel close / focus loss)
  that the both-ways guards already anticipated. 58 (nightlight temperature)
  and 59 (output pixel size) are not taken; 60 (`ui.segmented`) is banned.
  The ui tree still has no image node, so attachment chips and domain glyphs
  stay. Pending acceptance (one human session): holding Up/Down in the
  history and memory lists parks at the list end instead of wrap-spamming.
- 1.85.0 closes the relay delivery-loss class: every `relayPost` onDone (and
  the `store`/`mcp`/`voice` own-transport callbacks) now delivers through
  `safe.delivery` (pcall + ONE retry with the budget disarmed), and
  `finishExec` keeps the `pendingExec` entry until its deliver completes.
  Before: a budget kill inside a delivery stretch either escaped (feeding the
  shell's auto-disable) or short-circuited the guard's whole-body retry on
  `rec.resolved`/`pendingExec` bookkeeping into a silent loss - the 45s
  tool-round watchdog then reported "[tool execution failed: no result within
  45s]" for commands the daemon had answered in the same second
  (2026-12-08: two `run_command` rounds in one turn). Corpus: relay onDone
  armor, store cb armor, and exec delivery retry cases.
- 1.84.0 fixes the dropped approval settle: approving while a turn was still
  live (streaming its provisional answer, or between tool rounds) ran the
  command but dropped the continuation - nothing happened until the next
  nudge. `approvalSettled` now parks the pass in `M.passQueued` (drained at
  every turn end; the prepping watchdog also drains a settle parked during a
  stalled chip prep) via the new `defs.approvalSettleAction`; the service
  clears a stale persisted banner at boot and on chat clear; the banner says
  the turn keeps answering meanwhile; and the five PENDING USER APPROVAL
  tails share one defs constant that ends the turn after one line.
- 1.83.0 adds pinned chats: each archived conversation card in the history
  tab gets a pin toggle (pin/pinned-off glyphs; none on the live chip) that sets
  the new `esper.pin_conv` state key; the service watcher consumes it and
  `memory.toggleConvPinned` flips the flag, persists it in the per-conv file
  and the index, and republishes `SK.conversations`. The panel renders pinned
  chips in a collapsible "Pinned" section above the day groups - `splitPinned`
  is shared by the render and the flat selection space so highlight, selection
  and reveal stay in one index space, and moveHistSel un-collapses the pinned
  section for a keyboard target living there. CONV_MAX eviction skips pinned
  entries (oldest unpinned goes; an all-pinned archive still evicts the
  oldest), so a pin is not silently lost to the cap.
- 1.82.0 consolidates the builtin tool roster 18 -> 14: `set_reminder` folded
  into `notify` (optional `in_minutes` schedules via the unchanged
  reminderAdd/reminderSweep path, bypassing the per-turn cap; the fired
  reminder keeps its fixed `Reminder` title, text = title + optional body
  after a colon, scrubbed at the tool boundary now), `wikipedia_search`
  folded into `web_search` (optional closed-enum `source` = `web`/`wikipedia`;
  wikiSearch now delivers the same `[search backend: wikipedia]` marker the
  web providers do, so runToolBatch's chip logic lost its name special-case),
  and `package_info`/`package_search` folded into `run_command` (a
  GIT_RO-style pacman gate in segVerdict: exactly one read-only query op
  token - `-Q` letter family, `-F` search letters, `-T`/`-Tq`, and the -S
  family as EXACT tokens only (`-Ss`/`-Si`/`-Sg`/`-Sl`/`-Ssq`) since bare
  `-S` installs and `-Sq` is quiet install - plus no later flag token; the
  gate demotes, SAFE_CMDS + the redirect check still gate the promotion).
  `service_status` STAYS a tool: folding it would need read-only
  `systemctl --user` forms past a blocklist whose design says the hard block
  stands, and skills cannot lift a hard block. Corpus covers the gate
  (pacman cases 48-64), the merged notify paths, and roster/schema/prompt
  parity guards.
- 1.81.1 fixes silent dead link/attachment chips: esperd boots from
  `default.target` BEFORE the graphical session imports
  `WAYLAND_DISPLAY`/`DISPLAY`/`XDG_CURRENT_DESKTOP` into the user manager, so
  the daemon spawned `xdg-open` display-less all session; it exited 3 ("no
  method available") after a clean spawn, invisible to the fire-and-forget
  route. `fs.rs with_session_env` now repairs the child env from
  `systemctl --user show-environment` at spawn time (contract in LESSONS,
  Systemd user session env). Verified: scrubbed env reproduces exit 3;
  the repaired env opens the URL; route probed on a throwaway data dir.
- 1.81.0 adds the turn-end scroll jump: when a generating status
  (`thinking`/`streaming`) lands on `idle`/`error`, the panel's `status` swatch
  arms a one-shot `P.jumpPending` (only while the panel is open on the chat
  view), and the next chat render consumes it into the chat scroll's
  `revealKey` - the same prop panel_history/panel_memory use - targeting the
  last rendered `m<i>` card, so the viewport parks on the final message's TOP
  instead of staying pinned to its tail. The reveal is applied LAST in the
  shell's layout pass (it wins over a same-render stick/scrollToBottom
  request), so dropping `stickToBottom` on the jump render is
  belt-and-braces; a fresh turn start re-arms bottom-following exactly like
  onSubmit, so turns that start without the panel (headless input, voice)
  still follow the stream. Skipped while an approval banner is up (the banner
  is the bottom card and must stay pinned). Scroll semantics verified against
  the shell v5.6.0 source - contract in LESSONS (Shell contracts).
- TTS streams by default (`tts.json` `stream = true`; `stream = false` is the
  one-request-per-chunk escape hatch, not the default). The daemon-side
  defenses are contracts in LESSONS (pre-roll capped by `TTS_PREROLL_MAX_MS`,
  underrun latch, stop-drain grace); the latch fires only when nothing is
  queued (queued-but-unwritten audio is drain lag, not an underrun) and
  clears once 2 s is queued again.
- Voice latency: Session B of `docs/BRIEF-tts-stt-latency.md` ran (2026-12-05,
  idle account, n=6): daemon STT ttfb 391/1165/4869 ms vs the `curl -4`
  control's 606/4256/6690 ms - the variance is provider-side, the daemon
  exonerated. Re-run with `docs/probe-voice-latency.sh`; brief sessions C/D
  are moot for STT.
- `cargo test` runs in CI (the `daemon-build` job installs alsa-utils so the
  recorder test finds a recorder); the suite is deterministic under parallel
  execution.

## Open

- Pending acceptance for 1.85.0 (one human session): a chat turn exercising
  `run_command` and a file tool while the machine is under load (video
  playing) - the results land instead of the 45s "no result within" line, and
  the log shows at most a "budget-kill caught ... delivery completed on retry"
  line where a kill was caught.
- Pending acceptance for 1.84.0 (one human session): propose a command and
  approve it while the provisional answer is still streaming - the ✔ chip
  appears and the reply continues without a nudge; the banner shows the
  no-rush line; a stale banner clears on plugin reload without a click.

- Pending acceptance for 1.83.0 (one human session): pin and unpin a
  conversation from the history tab - the chip moves into the "Pinned" section
  on top and back into its day group, and the pin survives a plugin restart.
- Pending acceptance for 1.82.0 (one human session): a chat turn exercising
  each merged surface - a pacman query through run_command (auto-run, and a
  mutating form hitting the approval tier), a `source: "wikipedia"` search
  showing the wikipedia chip, and a scheduled reminder firing - plus the
  panel Tools view rendering 14 rows.
- Pending acceptance for 1.81.1 (one human session): clicking a source chip in
  the chat opens the browser, and an attachment chip opens the file - only the
  probe test ran so far.
- `esper: VOICE list gated: daemon not live` still logs when opening the
  Voice view while `/version` answers. Probe-verdict issue, not the voice
  path; reported open, not investigated.
- Pending acceptance for 1.80.0 (PROTOCOL 19), one human session: memory
  recall answers with daemon-scored results and legacy memories still load;
  a multi-edit edit_file lands with the per-edit lines; an MCP server with
  >128 tools or a >64 KB schema degrades honestly instead of blowing the
  callback. (web_search through the daemon is answered by real use: the
  1.80.2 diagnosis ran on live `/search` hops.)
- Latency brief sessions E/F stay open only for a real push-to-talk turn the
  numbers do not explain.

## Open external issues

- Intermittent server-side vision blindness on mistral-small-latest:
  byte-identical image requests sometimes come back blind and the model
  truthfully reports no image. Not user-side detectable or fixable;
  evidence collection only.

## Deployment machine (for testing)

- CachyOS (Arch), fish, Wayland, PipeWire (pw-cat / paplay / ffplay), `luau`
  on PATH - never download the Luau CLI zip. No IPv6 egress: keep `curl -4`.
- Shell: packaged Noctalia v5.7.0 (upgraded 2026-12-09), plugin API max 60
  (57 panel key repeats, 58 nightlight temperature, 59 output pixel size,
  60 `ui.segmented` - banned for Esper, LESSONS). Esper rides level 57 since
  1.86.0. Do not derive availability from the changelog - verify
  against the running build - and do not raise `plugin_api` without cause.
- Dev clone and deploy source: `~/Projects/noctalia-esper` (the
  `esper-update` fish function rsyncs its working tree - uncommitted changes
  included - straight into the installed dir, then disable+enable).
- Running plugin code lives in the MATERIALIZED copy
  `~/.local/state/noctalia/plugins/materialized/nikitapz/esper/`. The shell's
  SOURCE clone (`.../plugins/sources/nikitapz/repo`) has current refs but a
  STALE working tree (2026-12-06: far older than that sounds - plugin.toml
  says 1.29.3 and the index holds staged materializer artifacts): read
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
