# noctalia-esper

A Noctalia v5 **plugin source** (not just a single plugin): the shell lists this
repo via `catalog.toml`, and each plugin lives in a subdirectory named after the
part of its id after `/` (`nikitapz/esper` -> `esper/`). Currently ships one plugin:
Esper, a sidebar chatbot companion for Mistral La Plateforme with tool
calling, web search, voice, memory, and file tools. Luau, zero runtime deps
beyond the system commands declared in `esper/plugin.toml`.

Version facts (version, `plugin_api`, `min_noctalia`, default models, settings
defaults) live in `esper/plugin.toml` - that manifest is the single source of
truth. Don't restate its values here or anywhere else; they drift. Deploy/update
flow is in `esper-update.fish`: pull the source (or a local clone), then
disable+enable to hot-reload.

## Module map (esper/)

- `service.luau` - main service entry: chat loop (`chatPass`), tool dispatch
  (`runToolBatch`), SSE stream parsing, title generation, reasoning_effort
  gating per model family. Largest file.
- `memory.luau` - conversation history (`history.json`), long-term memory store
  (`memory.db`, legacy `memory.json` fallback + migration), archived
  conversations (split storage: `conversations/<id>.json` per conversation +
  metadata-only `conversations/index.json`; legacy `conversations.json` is
  migrated on first load and never written again), memory digest/index.
- `web.luau` - search providers (keyless DuckDuckGo first, keyed providers as a
  failover chain), `web_fetch` with DNS pinning + redirect re-validation and an
  optional impersonated-curl bot-wall retry (`curl-impersonate` wrapper
  binaries, commandExists-gated like `pdftotext`), embeddings, semantic
  search cache (`search.db`).
- `tools.luau` - file tools (write_file/edit_file, approval-gated outside the
  workspace) and the three-tier run_command validator
  (blocked / approval / auto-run).
- `user_tools.luau` - user-defined manifest tools: one JSON manifest per file in
  `<pluginDataDir()>/tools/` becomes an OpenAI function tool that runs a fixed
  argv through `tools.luau`'s spawned-command pipeline (tier `ask` | `auto`).
  The service is the only scanner (startup + the panel's Refresh nonce); the
  pure `validateManifest` / `validateArgs` / `buildArgv` are tested.
- `store.luau` - shared python3+sqlite3 bridge (Luau has no sqlite binding):
  modes dump/sync/import/upsert/delete/prune, first column is the primary key,
  a column named `emb` is JSON-encoded vectors. Also the shared BM25 + RRF
  retrieval helpers used by BOTH memory recall and the search semantic cache.
- `defs.luau` - shared constants, `DEFAULT_SYSTEM_PROMPT`, tool JSON schemas,
  and the `PROVIDER` pin table (Mistral-only endpoint + model ids; the revert
  path to provider-agnostic is documented in the table's comment).
- `panel.luau` - chat panel UI. `widget.luau` - bar widget.
- `voice.luau` - TTS/STT. `translations/en.json` - UI strings.
- `sidecar/` - optional Rust daemon (crate + committed release binary +
  `bin/version.txt`); see Sidecar below.
- `tests/run_tests.luau` - security-validator test corpus (see Tests).
- `README.md` in this dir is the detailed per-plugin doc.

**Factory pattern**: every module returns `function(noctalia, D)`; `D.M` /
`D.PREFIX` / `D.defs` / `D.store` are set before require; `D.<fn>` forwarders
resolve at call time. Don't restructure this.

## Tests

`esper/tests/run_tests.luau` is a dependency-free bypass corpus for the
run_command security validator (`tools.luau` `validateRunCmd`); the plugin's
security model rests on that hand-rolled parser. Run from the repo root:

    luau esper/tests/run_tests.luau

CI runs exactly this (`.github/workflows/luau-tests.yml`). Run it after
touching `tools.luau`, `defs.luau` or `user_tools.luau`, and extend the corpus
whenever validator behavior changes (the file also carries the manifest
validator/bypass corpus for `user_tools.luau`). Other modules have no tests: verify with grep +
`luau-analyze`/`luau-lsp` if installed, otherwise careful full-diff review.

## Sidecar

`esper/sidecar/` is an optional Rust daemon (systemd USER unit
`esper-sidecar.service`, loopback `/version` only so far; stage canvases add
offloads). It ships a committed release binary because the plugin VM cannot
build anything at install time, so: any change under `esper/sidecar/src/` or
`esper/sidecar/Cargo.toml` requires rebuilding `esper/sidecar/bin/esper-sidecar`
with `cargo build --release` **on the target machine** (glibc x86_64, not
musl/static) and updating `esper/sidecar/bin/version.txt` to match
`Cargo.toml`'s `version`, all in the SAME commit. `esper/sidecar/target/` is
never committed. The plugin never executes the materialized binary: it compares
`bin/version.txt`, and the install path copies the binary into the plugin data
dir first. Stage-1 rule that later stages inherit: the spawned curl/python
transport stays the fallback and must never be deleted or weakened.

## Hard constraints

- Noctalia async callbacks have a ~25ms CPU budget: never parse big strings or
  loop over large data in a callback; spawn a process instead (see the
  body-to-file curl pattern in web.luau).
- Web content is UNTRUSTED: search/fetch output is wrapped in explicit untrusted
  markers and must never reach secrets, memory, or shell auto-run. Keep that
  wrapping intact; extend `looksLikeSecret` rather than weakening it.
- API-key material goes only through the existing header-file mechanism; never
  log or persist it elsewhere.
- No new runtime dependencies, no globals, no DB schema change without a
  migration path (store.luau's import mode + legacy file rename-away pattern).
- Model ids: check that a model is GA and non-deprecated before hardcoding it
  anywhere; `reasoning_effort` is gated per model family in `chatPass`, so a
  new model id may need the gate updated, and tool schemas assume function
  calling.
- panel.luau styling: everything goes through the design-token block at the top
  of the file (spacing scale, radii, color roles, type scale, width budget).
  Components reference tokens only - never hardcode sizes, colors, or fonts in
  component code.
- Style: 2-space indent, `local function`, comments explain the "why".

## Versions

`esper/plugin.toml` `version` is authoritative; three copies must stay in sync
and be bumped in the SAME commit: root `catalog.toml` (`version` +
`updated_at`) and `PLUGIN_VERSION` in `esper/defs.luau` (the retry
User-Agent). CI (`luau-tests`) fails the build on any drift between them.
Bump in the same commit as the
change: patch = fixes/refactors, minor = features/behavior (including
settings added/removed/renamed and additive persisted-schema changes such
as a new optional column), major = only genuinely breaking changes (a
plugin_api bump, or a persisted-data format older code cannot load). The
shell re-reads the manifest on reload and ignores stale stored setting
values, so setting changes are not breaking. Never bump
`plugin_api`/`min_noctalia` for ordinary code changes.

## Workflow

- One focused commit per task. Throwaway standalone scripts are fine but never
  commit them.
- Network fetches in tasks pin IPv4 (`curl -4`): the deployment machine has
  no IPv6 egress and its resolver adds a ~1.5s AAAA penalty per host before
  the v4 fallback, so an unpinned multi-host download (the Luau CLI release
  zip via github.com + objects.githubusercontent.com, tarballs) compounds
  into a long stall. If a `luau` binary is already on PATH, use it instead of
  downloading the release zip at all.
- Toasts say which tool wants attention, not which project it is working
  on: titles use "vibe-cli", never a plugin or project name.
- When a task is fully done (implemented, corpus checked, pushed), announce
  it with a desktop toast so a background run does not need to be watched:
  `notify-send -a noctalia-esper "vibe-cli: done" "<one-line summary>"`.
  On failure, same call with "vibe-cli: failed" and the error in the body.
- EVERY single time the run needs input from the user - a question, an
  approval, a confirmation, or a blocked action waiting on consent - fire
  `notify-send -a noctalia-esper "vibe-cli: waiting for input" "<the question, one line>"`
  immediately before pausing, so an idle terminal never hides a blocked run.
  No exceptions for "trivial" asks, and never for approval-gated actions: a
  protected-branch push or a deploy is exactly what must not sit silent in a
  background run. If a toast is refused (denials can trip on the wording,
  e.g. naming a push target), restate it as the bare question and retry once
  before pausing. If notify-send is missing, skip every toast silently:
  toasts are a courtesy, never load-bearing.
- Documentation lives in READMEs and docs/ and may lag the code (known drift in the
  search-architecture and naming sections): code is the source of truth, and
  keep docs in sync when changing behavior.

## Development context & working agreement

Tasks arrive as short plain-language requests, not pre-drafted
instruction documents, so you own the design work. Before any
non-trivial task, read these three committed docs and keep them in
sync in the same commit as work that changes what they describe:

- `docs/ROADMAP.md` - the agreed phases in order, locked design
  decisions, pinned-for-later items, and the fallback policy. Do not
  re-litigate locked decisions; propose changes to the user instead.
- `docs/DEV-STATE.md` - what is landed, pending machine acceptance,
  open bugs, the current decider, and deployment-machine facts for
  testing.
- `docs/LESSONS.md` - verified root causes and contracts (plugin VM,
  shell HTTP, La Plateforme, Luau CLI/corpus limits). Treat them as
  facts; do not rediscover them the hard way.

Working rules:

- Anchor by NAME and verify against the live tree before acting; line
  numbers drift.
- Stay inside the locked designs in ROADMAP.md. If a request conflicts
  with a locked decision, surface the conflict instead of picking
  silently.
- Check the plan against the Hard constraints above and against
  LESSONS.md, and state what you will NOT do before implementing.
- Keep tests honest: behavioral cases in run_tests.luau, source-shape
  guards in the CI workflow greps.
- A second agent (Vibe) verifies landings against the repo after you
  push; DEV-STATE.md is what it reads, so keep it truthful.
