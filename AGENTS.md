# noctalia-esper

A Noctalia v5 **plugin source**: the shell lists this repo via `catalog.toml`,
and each plugin lives in a subdirectory named after the part of its id after `/`
(`nikitapz/esper` -> `esper/`). Ships one plugin - Esper, a sidebar chatbot for
any OpenAI-compatible API (Mistral La Plateforme by default) with tool calling,
web search, voice, memory, file tools and an MCP client. Luau + one Rust daemon;
no runtime dependencies beyond the system commands declared in
`esper/plugin.toml`.

`esper/plugin.toml` is the single source of truth for version facts (version,
`plugin_api`, `min_noctalia`, settings defaults). Never restate its values here.
Deploy is the local-only `esper-update.fish` (gitignored, USER DECISION): rsync
the plugin dir from a local clone into the installed dir, then disable+enable.

## Where knowledge lives

- **The code and its file headers are the source of truth**, and they explain
  "why" at the point of use.
- `docs/ROADMAP.md` - locked decisions (control/data-plane split,
  daemon-mandatory, provider-agnostic limits, security). Do not re-litigate;
  surface the conflict to the user instead.
- `docs/DEV-STATE.md` - current versions, what is pending acceptance, open
  defects, machine facts. Read it before planning anything non-trivial.
- `docs/LESSONS.md` - verified shell/VM/provider contracts. Read the relevant
  section BEFORE debugging in that area; those entries cost days to learn.
- This file - invariants and working style only. **A line that describes the
  current tree is already rotting**: a module map, a state-key list or a count
  of call sites is wrong within a release. Read the tree; keep rules here.

## Shape (what `ls` does not tell you)

- Every plugin module is a factory: `return function(noctalia, D)`. `D.M`,
  `D.SK`, `D.defs`, `D.tick`, `D.store`, `D.relay` and `D.web` are set BEFORE
  the requires; every other `D.<fn>` is assigned later and resolved at CALL
  time, so modules reach each other through through-functions
  (`local function cfg() return D.cfg() end`) - never by capturing a late field
  at factory time. Don't restructure this.
- Panel views are factories over a shared `P` context (`(noctalia, P)`), not
  `D`; `ui` rides as `P.ui` because a required module gets no shell globals.
- Each cross-cutting concern has exactly ONE module: `safe.luau` (the CPU-budget
  guard), `tick.luau` (per-module cadence registry for `update()`),
  `state_keys.luau` (the `SK` registry of every `esper.*` key), `relay.luau`
  (loopback POST), `store.luau` (sqlite bridge + BM25/RRF retrieval),
  `scrub.luau` (the only secret scrubber), `pure.luau` (corpus-covered pure
  helpers), `textrender.luau` (markdown/code rendering).
- The SERVICE owns the turn. The PANEL is a separate VM with no `D` table, so
  cross-VM interaction is state keys only (`esper.fs_req` / `esper.fs_resp` is
  the request/response pattern).
- The plugin is the CONTROL plane (conversation state, UI, policy, allowlists,
  budgets). `esper/daemon/` is the DATA plane (bytes, parsing, sqlite, audio,
  process execution). Nothing egresses from the plugin and no callback spawns a
  process.

## Hard constraints

- **~25 ms CPU budget per async callback**, and the trap: a `pcall`-caught kill
  STILL counts toward the shell's auto-disable (3 consecutive, or 5 in 60 s).
  `pcall` does not save you - only staying under budget does. Every shell-called
  entry point and every watch rides `safe.guard` / `safe.watch`; cooperative
  loops stop at `safe.left(startMs)` (12 ms wall). No raw
  `noctalia.state.watch`, no bare http callback.
- **The enemy is work volume, not wall time.** Kills come from decoding a 1-2 MB
  body, a 65 KB read plus a request-body build, or scanning a whole
  conversation. Hand big strings to the daemon as a data-dir file.
- **`noctalia.state.get` re-parses the value's JSON on every call.** Cache
  watched values VM-side (panel `S`/`sget`/`swatch`, primed once at load) and
  read the cache in render paths. Never add a per-render `state.get` of a big
  key.
- **`panel.render(tree)` deep-reads the whole tree in C++ inside the budget.**
  Keep the rendered tree a few hundred nodes and window long lists (the chat
  renders the last 50 messages and grows on scroll). Memoized Luau node tables
  do not help - the shell walks them all anyway.
- **No work proportional to the conversation per message.** `addMessage`
  publishes the whole conversation (a full JSON encode) and recomputes the
  context breakdown, so a publish per message is quadratic over a long chat.
  Publish once per turn or tool round.
- **Every cache is capped and pruned in the same commit that adds it.** A table
  that is only ever inserted into grows for the life of the VM.
- **One definition, one owner.** A duplicated block loses silently: whichever
  copy is defined last wins and the other is dead code nobody edits.
- **Timing**: `tick` is the task-registry TABLE, not a clock. Use
  `noctalia.nowMs()` for millisecond timing (`os.time()` is whole seconds).
- Web, search, file and tool output is UNTRUSTED: wrapped in explicit markers,
  never allowed to reach secrets, memory or shell auto-run. Extend
  `looksLikeSecret`; never weaken the wrapping.
- Secrets: the daemon owns `daemon/keys.json` (the plugin POSTs, never writes),
  all scrubbing lives in `scrub.luau` and also runs at rest. Never log or
  persist key material.
- No new runtime dependencies, no globals (`_G` is readonly), no DB schema
  change without a migration path (import mode + rename-away).
- Model ids: confirm GA and non-deprecated before hardcoding; `reasoning_effort`
  is gated per model family; tool schemas assume function calling.
- Panel styling goes through the design-token block at the top of `panel.luau`
  (spacing, radii, colour roles, type scale, width budget). Components
  reference tokens only - never hardcode sizes, colours or fonts.
- Style: 2-space indent, `local function`, comments explain the "why".

## Versions

`esper/plugin.toml` is authoritative; three copies move in the SAME commit:
`catalog.toml` (`version` + `updated_at`) and `PLUGIN_VERSION` in `defs.luau`.
CI fails on drift. patch = fix/refactor; minor = feature or behaviour change
(including settings added/removed/renamed and additive schema); major = only
genuinely breaking (a `plugin_api` bump, or stored data older code cannot
load). Never bump `plugin_api` / `min_noctalia` for ordinary changes.

## Tests and CI

- `luau esper/tests/run_tests.luau` - the corpus. It loads the REAL production
  modules with a stub `noctalia`, so cases are behavioural. Run it after
  touching `tools.luau`, `defs.luau`, `user_tools.luau`, `mcp.luau`,
  `skills.luau`, `scrub.luau`, `pure.luau` or `textrender.luau`.
- Non-require-able modules (`service.luau`, `panel.luau`) and the manifests are
  covered by the workflow's grep steps, and only for cross-file SOURCE SHAPE
  (call-site counts, manifest parity, banned symbols). Do not add a guard for
  something a typechecker would catch.
- Run `luau-analyze` UNFILTERED (grep `SyntaxError`) on every touched module - a
  filtered run once hid a syntax error that shipped.
- New behaviour gets a case or a guard in the same commit; a guard that no
  longer matches the code is deleted, not commented out.

## Daemon (`esper/daemon/`)

Load-bearing for chat, search, fetch, voice, tools and sqlite; loopback only,
with a peer-uid gate and an auth token. Any change under `src/` or `Cargo.toml`
requires rebuilding `bin/esperd` ON THE TARGET MACHINE (glibc x86_64, not musl),
bumping `bin/version.txt` and refreshing `DAEMON_BIN_SHA256` - all in the same
commit; CI recomputes the hash and fails on drift. A mismatch is the `tampered`
verdict: fail closed, never install/restart over it. Probe a new route against a
throwaway data dir before landing.

## Workflow

- One focused commit per task. Throwaway scripts are fine; never commit them.
- Network fetches pin IPv4 (`curl -4`): no IPv6 egress here, and the resolver
  adds an AAAA penalty per host. If `luau` is on PATH, don't download it.
- Toasts: the title is always `vibe-cli`, never a project or plugin name, via
  `notify-send -a noctalia-esper`. Three kinds - `done`/`failed` when the WORK
  lands, `waiting for input` immediately before any pause for a question,
  approval or blocked action (no exceptions), and `turn complete` as the LAST
  tool call of a turn that ran tools or changed state. If `notify-send` is
  missing, skip silently: toasts are a courtesy, never load-bearing.
- The user is the decider. Tasks arrive as plain-language requests, so you own
  the design: state what you will NOT do before implementing, and surface a
  conflict with a locked decision instead of picking silently.
- Anchor by NAME and verify against the live tree (line numbers drift). Keep
  `docs/` truthful in the same session as the work it describes.
