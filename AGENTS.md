# noctalia-esper

A Noctalia v5 **plugin source** (not just a single plugin): the shell lists this
repo via `catalog.toml`, and each plugin lives in a subdirectory named after the
part of its id after `/` (`me/esper` -> `esper/`). Currently ships one plugin:
Esper, a sidebar chatbot companion for any OpenAI-compatible API (Mistral La
Plateforme by default) with tool calling, web search, voice, memory, and file
tools. Luau, zero runtime deps beyond the system `curl` / `python3` /
`xdg-open` declared in `esper/plugin.toml`.

Key manifest facts (`esper/plugin.toml`): id `me/esper`, version 2.0.0,
`plugin_api = 47`, `min_noctalia = "5.5.0"`. Deploy/update flow is in
`esper-update.fish`: pull the source (or a local clone), then disable+enable to
hot-reload.

## Module map (esper/)

- `service.luau` — main service entry: chat loop (`chatPass`), tool dispatch
  (`runToolBatch`), SSE stream parsing, title generation, reasoning_effort
  gating per model family. Largest file.
- `memory.luau` — conversation history (`history.json`), long-term memory store
  (`memory.db`, legacy `memory.json` fallback + migration), archived
  conversations (`conversations.json`), memory digest/index.
- `web.luau` — search providers (DuckDuckGo keyless, Brave/Tavily/Exa keyed,
  failover chain), `web_fetch` with DNS pinning + redirect re-validation,
  embeddings (`mistral-embed`), semantic search cache (`search.db`).
- `tools.luau` — file tools (write_file/edit_file, approval-gated outside the
  workspace) and the three-tier run_command validator
  (blocked / approval / auto-run).
- `store.luau` — shared python3+sqlite3 bridge (Luau has no sqlite binding):
  modes dump/sync/import/upsert/delete/prune, first column is the primary key,
  a column named `emb` is JSON-encoded vectors. Also the shared BM25 + RRF
  retrieval helpers used by BOTH memory recall and the search semantic cache.
- `defs.luau` — shared constants, `DEFAULT_SYSTEM_PROMPT`, tool JSON schemas.
- `panel.luau` — chat panel UI. `widget.luau` — bar widget.
- `voice.luau` — TTS/STT. `translations/en.json` — UI strings.
- `README.md` in this dir is the detailed per-plugin doc.

**Factory pattern**: every module returns `function(noctalia, D)`; `D.M` /
`D.PREFIX` / `D.defs` / `D.store` are set before require; `D.<fn>` forwarders
resolve at call time. Don't restructure this.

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
  (e.g. `mistral-medium-latest` retires 2027-04-30). `reasoning_effort` is
  gated per model family in `chatPass`; a new model id may need the gate
  updated, and tool schemas assume function calling.
- Style: 2-space indent, `local function`, comments explain the "why".

## Versions

`esper/plugin.toml` `version` is authoritative; keep root `catalog.toml`
(`version` + `updated_at`) in sync with it. Bump in the same commit as the
change: patch = fixes/refactors, minor = features/behavior, major = breaking
(setting removed/renamed, plugin_api bump, schema migration). Never bump
`plugin_api`/`min_noctalia` for ordinary code changes.

## Workflow

- One focused commit per task. No test framework exists: verify with grep +
  `luau-analyze`/`luau-lsp` if installed, otherwise careful full-diff review;
  throwaway standalone scripts are fine but never commit them.
- Documentation lives in READMEs and may lag the code (known drift in the
search-architecture and naming sections): code is the source of truth, and
  keep docs in sync when changing behavior.
