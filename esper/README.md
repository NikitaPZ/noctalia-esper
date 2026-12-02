# Esper

A sidebar chatbot companion for [Noctalia](https://noctalia.dev) v5, pinned
to [Mistral La Plateforme](https://mistral.ai): chat via `/chat/completions`,
embeddings via `/embeddings`, and voice in/out via `/audio/speech` and
`/audio/transcriptions`. Ships with tool calling: web search, page fetch,
time, persistent memory, file tools, system tools (pacman / user systemd),
reminders and desktop notifications. Vision-capable models also
accept image attachments (paperclip button).

## Requirements

- Noctalia v5.5+ (native C++ shell, Luau plugins). v4 (Quickshell/QML) is
  legacy and does not run this plugin.
- A Mistral La Plateforme API key. Paste it in Settings > Plugins > Esper.
- `curl` on PATH for web search/fetch and the audio transports. The chat API
  itself uses Noctalia's native HTTP client, so the API key never appears in
  a process command line.

## Install

Noctalia runs a materialized copy exported from a registered source, not a
raw git clone. Install via a source:

```sh
noctalia msg plugins source add nikitapz git https://github.com/NikitaPZ/noctalia-esper
noctalia msg plugins enable nikitapz/esper
```

To run from a local checkout instead (`.luau` edits hot-reload on save):

```sh
git clone https://github.com/NikitaPZ/noctalia-esper /tmp/noctalia-esper
cp -r /tmp/noctalia-esper/esper ~/.local/share/noctalia/plugins/
noctalia msg plugins enable nikitapz/esper
```

`plugin.toml` changes (new settings, dependencies, version bumps) need a
disable/enable or `noctalia msg config-reload` before the shell picks them
up.

## Updating

`git pull` inside a manual clone changes nothing while the shell runs: the
shell keeps executing the materialized copy. Update with:

```sh
noctalia msg plugins update nikitapz
```

Fish users can install the bundled helper once, then just run `esper-update`
after each change (it updates the source or your local clone, then
disables + enables the plugin to force a reload):

```sh
curl -sL https://raw.githubusercontent.com/NikitaPZ/noctalia-esper/main/esper-update.fish -o ~/.config/fish/functions/esper-update.fish
```

## Setup

Esper is pinned to Mistral La Plateforme (see the `PROVIDER` table in
`defs.luau`; the pin is one commit to revert).

1. Paste your API key and optionally pick the default model in
   Settings > Plugins > Esper.
2. Add the Esper widget to your bar, or open the panel directly:

   ```sh
   noctalia msg panel-toggle nikitapz/esper:chat
   ```

3. Chat in the input at the bottom (Enter sends, Shift+Enter newline). Panel
   placement and position are configurable under Settings > Plugins, like any
   built-in panel. The stop button cancels a reply and keeps the partial
   answer.

## Voice

- The mic button records push-to-talk (pw-record/arecord ->
  `/audio/transcriptions`) and submits the transcript.
- The panel's **Voxtral** view has a **Live mic** toggle: the mic then starts a
  realtime session (`stt_realtime.py` bridge -> `/audio/transcriptions/realtime`,
  model pinned in `defs.luau` `PROVIDER.sttRealtimeModel`). The transcript
  streams live into a caption bubble above the input, the server's turn
  detection ends the utterance, and the final transcript lands in the input
  box - **Auto-send transcript** submits it directly instead. Starting to
  speak cancels any TTS playback. Context bias from memory is sent with the
  session, same as the file endpoint.
- TTS (speaker button, auto-speak) plays replies chunk-by-chunk as opus;
  voices can be cloned from audio files (max 10 MiB) in the **Voxtral** view.

## Tools

Every tool has an on/off toggle in the panel's **Tools** view.

| Tool | What it does |
| --- | --- |
| `web_search(query)` | Web search via your enabled providers, configured in the panel's **Search providers** view (order, on/off, per-provider keys). DuckDuckGo works keyless; Brave/Tavily/Exa need keys. Results are reranked, cached, and treated as untrusted. |
| `wikipedia_search(query)` | Encyclopedic facts/background (what/who is X). For current events use web_search. Cite URLs. |
| `web_fetch(url)` | Fetches a public HTTPS page and extracts readable text (HTML, JSON/text, PDF if `pdftotext` is installed). SSRF-safe: non-public URLs are refused and every redirect hop is re-validated before connecting. |
| `memory_save(key, content)` | Remembers a fact about you across conversations. |
| `memory_recall(query?)` | Lists remembered facts; with a query, matches semantically. |
| `memory_forget(key)` | Deletes a remembered fact. |
| `list_dir(path)` | Lists a directory (read-only, under `$HOME` or `/etc`). |
| `read_file(path)` | Reads a text/config file (read-only, ~20KB cap, sensitive paths refused). |
| `search_files(query, path?)` | Searches file contents with ripgrep (grep fallback), read-only. |
| `write_file(path, content, overwrite?)` | Writes a text file. Auto-runs inside the workspace dir (`workspace_dir`, default `~/EsperWorkspace`); anywhere else under `$HOME` it is proposed as a card and runs only on your approval. Never overwrites without `overwrite=true`. |
| `edit_file(path, search, replace)` | Replaces a single unique occurrence in an existing file. Same zones and approval rules as `write_file`. |
| `run_command(cmd)` | Shell command in three tiers: read-only allowlisted commands auto-run (including as the inner command of a `$()` substitution, e.g. `readlink -f /proc/$(pgrep -f x)/exe`), everything else needs an approval tap in the panel, destructive commands (sudo, rm of system paths, pipe-to-shell, ...) are hard-blocked and can never run. |
| `package_info(package)` | Installed-package info via `pacman -Qi` (Arch-family). Read-only, auto-runs; needs `pacman` on PATH. |
| `package_search(term)` | Search the pacman repos (`pacman -Ss`). Read-only, auto-runs. |
| `service_status(unit)` | Reads a **user** systemd unit's properties and enabled state (`systemctl --user show/is-enabled`). System units are unreachable; the tool can never start/stop/enable/disable anything. Auto-runs. |
| `set_reminder(text, in_minutes)` | Desktop notification in N minutes (1..1440) that fires even while the panel is closed. Stored in a `reminders` table in `memory.db`, deleted before it fires (exactly-once). |
| `notify(title, body)` | Posts a desktop notification (title ≤ 80, body ≤ 200 chars, both secret-scrubbed). Auto-runs, rate-capped at 3 per conversation turn. |

The workspace auto-run zone is classified by path text, so a symlink placed
inside `workspace_dir` could otherwise escape it. A spawned python3 scan
therefore walks the workspace on the first update tick and every 15 minutes for
symlinks whose resolved target leaves it; while one exists, workspace writes and
edits drop to the approval tier (with an in-chat notice on both transitions).
Undecidable scan failures (timeout, non-zero exit, unparseable output) keep the
previous verdict, and a workspace too large to scan is treated as unsafe.

## Memory and history

- **Memory**: facts saved via `memory_save` persist in `memory.db` (SQLite)
  across restarts, capped at `MEMORY_MAX_ENTRIES`. The model gets a keys-only
  index each turn and reads contents on demand. Manage memories from the
  panel's notes button: Up/Down (or hover) select a memory chip, Enter (or a
  click) edits its value inline, Enter again saves.
- **History**: the current conversation persists to `history.json`; archived
  conversations (max 50) are stored one file per conversation under
  `conversations/<id>.json` (full messages) plus a metadata-only
  `conversations/index.json` (id/title/created_at/model/message count, never
  bodies) - a save rewrites only the changed conversation's file and the tiny
  index, so archive growth can't blow the callback CPU budget. A legacy
  monolithic `conversations.json` is migrated to the split layout on first
  load (write-then-remove) and never written again. Older tool outputs are
  stored capped at the same limit the API view already applies, so
  `history.json` stays bounded; the current tool result is always stored and
  shown in full. Chat history is stored unencrypted, use Clear (or delete the
  files) to remove it.
  The history view has a filter input above the day groups: it searches titles
  and message text across archived conversations (case-insensitive, run in a
  spawned `python3` over the per-conversation files so the panel callback
  never scans a big JSON) and shows a one-line match snippet per conversation.
- **Export**: the download button on each history card, or next to the version
  label in the chat view's status strip, exports the conversation to
  `esper-export-YYYYMMDD-HHMMSS.md` in the workspace dir (`## You` / `## Esper`
  sections, tool calls as `> tool: <name>` lines, images as markdown links to
  their absolute paths) and toasts with Open / Show-in-folder actions.
- **Per-message actions**: each message header carries small icon buttons (while
  the chat is idle): a regenerate button on assistant replies drops that reply
  (and any tool rounds after it) and re-runs the turn, and a trash button on
  user messages deletes the message together with all model responses to it -
  both update `history.json`, so removed exchanges never reach the API context
  again.

## Vision and attachments

- Models whose preset is verified multimodal on La Plateforme (Mistral Large 4,
  Mistral Small 4, all Ministral 3 sizes, GLM 5.3 Flash - see the `vision`
  flags in `defs.luau` `MODEL_PRESETS`) accept images: the paperclip button in
  the input row offers **Paste image from clipboard** (`wl-paste --type
  image/png`, greyed out on non-vision models) and **Attach file…**. Image
  extensions (png/jpg/jpeg/webp, max 2 per message, 4 MiB each) are sent to the
  chat API as `image_url` data parts; base64 encoding happens in a spawned
  `python3` at send time. History images re-sent from older turns ride
  newest-first under `HISTORY_IMAGE_BUDGET_BYTES` (8 MiB raw on-disk bytes):
  the most recent image turn always keeps all its images, older turns stop
  being re-sent once their cumulative kept size exceeds the budget (dropped
  paths are logged like missing files). Any other attached file
  (under `$HOME` or `/etc`, ≤ 20 KiB) is read with the `read_file` guards and
  injected into the turn as a labeled UNTRUSTED section.
- **Paste in edit fields**: Ctrl+V is a captured chord, so the native input
  paste never fires; with a provider API-key field or a memory edit open,
  Ctrl+V pastes plain clipboard text into that field instead (capped at
  `PASTE_MAX_BYTES` in the spawned process). Other non-chat views ignore it.
- **Long pastes**: Ctrl+V text larger than `PASTE_AS_FILE_BYTES` (1.5 KiB)
  does not flood the composer - it is staged as a `paste-*.txt` chip under
  `attachments/staging` (file capped at the 20 KiB text-attachment cap, with
  an in-file truncation sentinel) and rides the next send as a normal file
  chip; a chip-only send works with an empty composer. In the chat, a user
  message longer than `MSG_COLLAPSE_CHARS` renders collapsed (a
  `MSG_COLLAPSE_PREVIEW_CHARS` preview plus a "Show more" toggle); the stored
  and sent text stays full.
- Attachments persist as **file references** under
  `<data dir>/attachments/<conv-id>/` (never base64 in history.json), are
  swept when their conversation is deleted, and the attachments dir is pruned
  oldest-first at ~50 MiB. The panel renders them as filename+size chips;
  clicking a chip opens the file via `xdg-open`.

## Notifications and reminders

- `notify(title, body)` and `set_reminder` both deliver through the shell's own
  notification API (`noctalia.notify` - the same primitive as the file-write
  toast), which posts a desktop notification and works while the panel is
  closed; at `plugin_api` 57 there is no separate IPC notification path, so no
  fallback toast state is needed. `notify` is rate-capped at 3 per turn;
  reminders fire exactly once (the row is deleted before the notification is
  sent). While the panel is closed, fired notifications and pending reminders
  are reflected in the bar widget's tooltip.

## Security

- Noctalia plugins are trusted, unsandboxed Luau. Esper makes outbound HTTPS
  requests only to Mistral La Plateforme, enabled search providers,
  and fetched pages.
- The main API key is a `secret` setting (redacted on config export) and goes
  only to Mistral La Plateforme. Search-provider keys live in plaintext in
  `providers.json` and go only to their providers. curl transports send keys
  via per-request header files that are deleted as soon as the request
  completes.
- `web_fetch` refuses non-HTTPS, userinfo, localhost, `.local`, and
  private/loopback/link-local addresses, including hosts whose DNS resolves
  to a private IP (DNS pinning + redirect re-validation).
- Bot-wall retry ladder for `web_fetch` on a 401/403/429 response: plain curl,
  then one honest-UA retry (403/429 only), then one retry through an optional
  `curl-impersonate` wrapper binary (Arch `extra/curl-impersonate`, e.g.
  `curl_chrome150`) that presents a full browser TLS/HTTP2 fingerprint while
  keeping the hop local with the same DNS pinning. `curl-impersonate` is an
  optional system tool like `pdftotext`, never a plugin dependency; without
  it that tier is skipped.
- **Deep fetch failover** (panel setting, default off): after the local retry
  tiers, retries a bot-blocked or empty page through Tavily/Exa's extract API,
  sending that provider the URL; the result is marked accordingly.
- Web search results and page contents are wrapped as UNTRUSTED before being
  handed to the model, and (search output, fetch and deep-fetch pages alike)
  secret-scrubbed at that delivery boundary exactly like `run_command` output
  and notifications, so a page quoting a leaked credential reaches the
  conversation, history and search cache as `[redacted]`.

## Troubleshooting

Noctalia's log is at `~/.cache/noctalia/noctalia.log`:

```sh
tail -n 300 ~/.cache/noctalia/noctalia.log | grep esper
```

Every web request is logged with a classified one-line failure, and a hung
request fails after at most ~15s, so the panel never stays stuck on a web
call.

## Architecture

Three entries, each in its own Luau VM, coordinated via `noctalia.state`
(`esper.*` keys): `service.luau` (chat loop, tool dispatch, SSE streaming,
timeouts), `panel.luau` (the sidebar UI), and `widget.luau` (bar icon).
Supporting modules: `web.luau` (search providers, `web_fetch`, embeddings and
semantic cache), `memory.luau` (memory and conversation history), `tools.luau`
(file and shell tools with path guards and command tiers), `voice.luau`
(TTS/STT), `store.luau` (python3 + sqlite3 bridge), `defs.luau` (shared
constants, tool schemas, default system prompt). You can also drive it from
scripts via `noctalia msg ipc call ...` with the `input` event.

## Publishing

To list the plugin in the built-in store, PR it to
[noctalia-dev/community-plugins](https://github.com/noctalia-dev/community-plugins)
(one directory per plugin, plus `README.md`, `thumbnail.webp`,
`translations/en.json`; use your GitHub username as the id namespace).

## License

MIT, see [LICENSE](../LICENSE).
