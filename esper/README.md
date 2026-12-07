# Esper

A sidebar chatbot companion for [Noctalia](https://noctalia.dev) v5, speaking
the OpenAI-compatible API (`/chat/completions`, `/embeddings`,
`/audio/speech`, `/audio/transcriptions`) of any provider —
[Mistral La Plateforme](https://mistral.ai) is the default endpoint and all
default model ids are Mistral's, so a stock install needs no provider config.
Ships with tool calling: web search, page fetch,
time, persistent memory, file tools, system tools (pacman / user systemd),
reminders and desktop notifications. Vision-capable models also
accept image attachments (paperclip button).

## Requirements

- Noctalia v5.5+ (native C++ shell, Luau plugins). v4 (Quickshell/QML) is
  legacy and does not run this plugin.
- An API key for the configured endpoint (Mistral La Plateforme by default).
  Paste it in Settings > Plugins > Esper.
- `curl`, `xdg-open` and `sha256sum` on PATH (declared in `plugin.toml`;
  the probe's integrity hash spawns `sha256sum`, the daemon spawns
  `xdg-open` for link opening, and user-defined tools exec their fixed argv
  on PATH). All provider traffic - chat,
  search, fetch, TTS/STT - and all process execution (`run_command`, the
  user-defined tools, the file tools' ls/stat/mkdir/mv, the push-to-talk
  recorder, the clipboard/portal helpers) rides the daemon over loopback
  (PROTOCOL 18), so no API key ever appears in a process command line and no
  plugin callback ever spawns a process.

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

## Setup

Esper talks to any OpenAI-compatible endpoint. The provider is configured in
Settings > Plugins > Esper: **API endpoint** (`api_endpoint`, default
`https://api.mistral.ai/v1` — must be https, the daemon relay refuses
anything else), **API key**, **API key scheme** (`bearer` by default;
`header:<NAME>` / `body` for providers that want the key elsewhere), and the
model ids (**Default model**, plus the advanced `title_model`, `embed_model`,
`tts_model`, `tts_voice`, `stt_model`, `stt_realtime_model` — all defaulting to
Mistral's models/voice, so out of the box nothing changes), and the
`voice_extras` switch for the Voxtral-only speech extras (see Voice below).
The same values are the fallback defaults in the `PROVIDER` table in
`defs.luau`. Chat, embeddings, TTS, STT, the voice list and the model picker
all ride the configured endpoint; the daemon's `keys.json` is keyed by the
endpoint's host with the configured auth scheme.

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

The status strip under the input shows the turn state on the left and the
context-window usage on the right; a small dot to the right of that counter
summarizes how operational Esper is at a glance (hover for detail): green =
daemon live and models loaded, amber = still probing / daemon update pending /
no models (no API key), red = daemon down (chat, search and fetch are down).

## Voice

Voice rides the configured endpoint too: TTS via `/audio/speech` (model =
`tts_model`, voice id = the panel's Voice view or the `tts_voice` setting
seed), STT via `/audio/transcriptions` (model = `stt_model`). The panel's
**Voice** view (was "Voxtral") has a free-text **Voice id** field for
providers whose voice list API doesn't exist.

- The mic button records push-to-talk (pw-record/arecord ->
  `/audio/transcriptions`) and submits the transcript.
- The panel's **Voice** view has a **Live mic** toggle: the mic then starts a
  realtime session (the daemon's `/stt/live/*` relay ->
  `/audio/transcriptions/realtime` on the configured endpoint, model from
  the `stt_realtime_model` setting). The transcript
  streams live into a caption bubble above the input, the server's turn
  detection ends the utterance, and the final transcript lands in the input
  box - **Auto-send transcript** submits it directly instead. Starting to
  speak cancels any TTS playback. Context bias from memory is sent with the
  session, same as the file endpoint.
- TTS (speaker button, auto-speak) speaks replies sentence-by-sentence while the
  reply streams. With a live protocol-15 daemon each chunk request goes out with
  `stream=true` + `response_format=pcm` and the daemon pipes the provider's SSE
  audio deltas into one player process, so playback starts before a chunk
  finishes generating. Two daemon-side guards keep that continuous: the player
  is not started until ~1 s of audio is in hand (a finished chunk always
  starts), and if playback ever outruns delivery the session latches to
  whole-chunk playback for the rest of the reply - a slow provider stretch then
  costs a pause at the next sentence instead of a hole mid-sentence. Measured
  2026-12-05 on La Plateforme voxtral: 8-11x realtime when healthy, 2.8x for
  three concurrent chunks, with stretches of 0.18-1.2x. `"stream": false` in
  `tts.json` (data dir) forces one whole request per chunk instead. The volume
  slider (gain) is applied in the daemon, and the **Expressiveness** slider
  (1.0-5.0, `default` = omit the field) rides every chunk request. The daemon is
  required (PROTOCOL 14 deleted the spawned tier), so without one the turn fails
  honestly with "daemon down". Inline `[emotion=…]`/`[pace=…]`/disfluency tags
  reach the TTS input but are all stripped from the chat display.
- **Speech extras** (`voice_extras` setting, on by default): the Voxtral-only
  features - streaming PCM chunks, expressiveness, `phoneme_hints`
  (`tts_pronunciation_hints`), `conversation_history`, inline emotion/pace
  tags, STT `context_bias`, and the live-mic realtime websocket. Turn it OFF
  for a provider that rejects those fields: requests then carry only the
  portable `/audio/speech` fields (model/input/voice/voice_id/
  response_format=wav), tags are stripped from the TTS input, the system
  prompt forbids them, STT sends no context bias, live mic refuses honestly,
  and the panel hides the clone/expressiveness/live-mic controls.
- Contextual TTS: voice-led turns are taped to `voicetape/` (the mic recording
  per user turn, the played reply per assistant turn, newest 8 files). When the
  active voice is a preset and the last turn was voice input, up to 2 prior
  turns ride new chunk requests as `conversation_history` (the daemon base64s
  the tape files and splices them in; a cloned voice never gets history - the
  API rejects that combination).
- Voices can be cloned from audio files (max 10 MiB) in the **Voice** view; the
  list, the clone upload and the delete all go through the daemon, so no
  key file is written for them - they need the provider's `/audio/voices` API
  (Mistral-only today; without it use the free-text Voice id field). The
  clone's `languages` comes from the `stt_language` setting (empty = provider
  default).

## Tools

Every tool has an on/off toggle in the panel's **Tools** view.

User-authored config lives in the shell's config dir, `~/.config/noctalia/esper/`
(`tools/`, `skills/`, `mcp/`; honors `NOCTALIA_CONFIG_HOME`/`XDG_CONFIG_HOME`),
so it is dotfiles/backup friendly. State (history, memory, tool toggles,
attachments, the daemon incl. `keys.json`) stays in the plugin data dir under
`~/.local/state/noctalia/`. On upgrade from < 1.77.0 the existing
`tools/`/`skills/`/`mcp/` dirs are moved over automatically (rename-away
migration); `mcp/servers.json` in the config dir must be mode 0600 (the daemon
refuses a group/world-readable copy, same gate as `keys.json`).

| Tool | What it does |
| --- | --- |
| `web_search(query, source?)` | Web search via your enabled providers, configured in the panel's **Search providers** view (order, on/off, per-provider keys). DuckDuckGo works keyless; Brave/Tavily/Exa need keys. `source` selects the backend: `"web"` (default) or `"wikipedia"` for encyclopedic facts/background. Results are reranked, cached, and treated as untrusted. |
| `web_fetch(url)` | Fetches a public HTTPS page and extracts readable text (HTML, JSON/text, PDF if `pdftotext` is installed). SSRF-safe: non-public URLs are refused and every redirect hop is re-validated before connecting. |
| `memory_save(key, content)` | Remembers a fact about you across conversations. |
| `memory_recall(query?)` | Lists remembered facts; with a query, matches semantically. |
| `memory_forget(key)` | Deletes a remembered fact. |
| `list_dir(path)` | Lists a directory (read-only, under `$HOME` or `/etc`). |
| `read_file(path)` | Reads a text/config file (read-only, ~20KB cap, sensitive paths refused). |
| `search_files(query, path?)` | Searches file contents with ripgrep (grep fallback), read-only. |
| `write_file(path, content, overwrite?)` | Writes a text file. Auto-runs inside the workspace dir (`workspace_dir`, default `~/EsperWorkspace`); anywhere else under `$HOME` it is proposed as a card and runs only on your approval. Never overwrites without `overwrite=true`. |
| `edit_file(path, search, replace)` or `edit_file(path, edits)` | Replaces a single unique occurrence in an existing file - or, with `edits` (an array of `{search, replace}` pairs applied in order), several sites in one call. Same zones and approval rules as `write_file`, but outside the workspace each **call** is one approval: batch same-file changes into one `edits` call, and use the banner's **Approve all (N)** / the toast's **Approve all** to clear a whole queue in one click. |
| `run_command(cmd)` | Shell command in three tiers: read-only allowlisted commands auto-run (including as the inner command of a `$()` substitution, e.g. `readlink -f /proc/$(pgrep -f x)/exe`), everything else needs an approval tap in the panel, destructive commands (sudo, rm of system paths, pipe-to-shell, ...) are hard-blocked and can never run. On Arch-family machines pacman's read-only query forms auto-run too (exactly one query flag, no other flags): `pacman -Qi <pkg>` / `-Si <pkg>` for package info, `pacman -Ss <term>` / `-Qs <term>` for package search. Read-only runs are capped at 30s, approved ones at 120s (installs and builds routinely outlive the read-only cap); a command that is killed, or that waits on a password/stdin prompt, tells the model so instead of returning an empty result. Execution happens daemon-side (`POST /exec/run`, PROTOCOL 18): the validator and approval banner stay the only policy, the daemon kills the whole process group at the cap and never logs output; with the daemon down the tool answers `DAEMON_DOWN` honestly instead of running. |
| `service_status(unit)` | Reads a **user** systemd unit's properties and enabled state (`systemctl --user show/is-enabled`). System units are unreachable; the tool can never start/stop/enable/disable anything. Auto-runs. |
| `notify(title, body, in_minutes?)` | Posts a desktop notification (title ≤ 80, body ≤ 200 chars, both secret-scrubbed) - or, with `in_minutes` (1..1440), schedules a reminder that fires exactly once even while the panel is closed (its text is the title + body after a colon, delivered with the fixed title `Reminder`; reminders bypass the per-turn cap). Immediate notifications are rate-capped at 3 per conversation turn. |

The workspace auto-run zone is classified by path text, so a symlink placed
inside `workspace_dir` could otherwise escape it. The daemon
(`POST /fs/scan-symlinks`) therefore walks the workspace on the first update
tick and every 15 minutes for
symlinks whose resolved target leaves it; while one exists, workspace writes and
edits drop to the approval tier (with an in-chat notice on both transitions).
Undecidable scan failures (timeout, non-zero exit, unparseable output) keep the
previous verdict, and a workspace too large to scan is treated as unsafe.

A pending proposal can be answered from the keyboard in the chat view:
**Ctrl+Enter** (numpad Ctrl+Enter too) approves the oldest pending proposal and
**Ctrl+Q** rejects it - the same state writes as the banner buttons, and
held-key repeats are ignored (one press, one verdict). Both chords are captured
(Ctrl+Q has no native composer function to lose), so Ctrl+Backspace stays
uncaptured and still deletes a whole word in the composer, and every other view
ignores the chords. When several proposals are queued at once (e.g. a batch of
file edits), the banner also shows **Approve all (N)** / **Reject all** and the
approval toast gains **Approve all (N)** / **Reject all** actions - one click
resolves the whole queue and the model gets a single follow-up pass with all
the results.

## User-defined tools

You can add your own tools without touching Esper's Luau: drop a small JSON
manifest into `~/.config/noctalia/esper/tools/` (one `*.json` file per tool, at most 20
manifests, 16 KB each). The service scans that directory at startup and whenever
you press the **Refresh** button next to the user-tool list in the panel's
**Tools** view; each valid manifest becomes a model tool that runs one **fixed
argv** — arguments are substituted into the array and handed to the process as
positional parameters, never interpolated into a shell string. Output is capped,
secret-scrubbed, and marked untrusted like every other tool result. A missing
directory is the normal first-boot state: no tools, no errors.

Fields (`name`, `description`, `parameters` and `argv` are required, unknown keys
are rejected):

| Field | Meaning |
| --- | --- |
| `name` | Tool id sent to the model: 3..40 chars, `[a-z][a-z0-9_]*`. Must not collide with a builtin tool or another manifest. |
| `description` | Model-facing description, 10..300 chars. This is the contract the model follows. |
| `parameters` | JSON-Schema-ish object: `type` (`"object"` if present), `properties`, and per property `type` (`string`/`number`/`integer`/`boolean`), `description` (≤ 200), `maxLength` (string only, 1..200), `pattern` (string only). |
| `required` | Optional array of property names that must be supplied. |
| `argv` | 1..12 strings. `{property}` placeholders are replaced with the validated value (`tostring` for numbers/booleans); every brace must be a declared property. A fully literal argv is allowed (e.g. `pactl get-default-sink`), but then no property may be required. |
| `tier` | `"ask"` (default) opens the approval banner before running; `"auto"` runs immediately. |
| `timeout_s` | 1..30, default 10. |
| `output_cap` | Stdout bytes kept, 200..8000, default 4000. |
| `glyph` | Tabler glyph name for the panel row, default `terminal`. |

`pattern` is a **Lua string pattern** (applied with `string.match`, e.g.
`"^[%w_%.%-]+$"`), **not** a regular expression — `%a`, `%d`, `[^...]` and `%-`
work, `\d`/`{2,}` do not. It is enforced in the panel/service, so the model only
sees it as a description hint (a JSON-Schema `pattern` would be read as a regex
and could be rejected by the API).

Example — read the default sink's volume (save as `volume_get.json`):

```json
{
  "name": "volume_get",
  "description": "Read the current volume and mute state of a PipeWire sink.",
  "parameters": {
    "type": "object",
    "properties": {
      "sink": {
        "type": "string",
        "description": "Sink name, e.g. alsa_output.pci-0000_00_1f.3.analog-stereo",
        "maxLength": 120,
        "pattern": "^[%w_%.%-]+$"
      }
    }
  },
  "required": ["sink"],
  "argv": ["pactl", "get-sink-volume", "{sink}"],
  "tier": "auto",
  "timeout_s": 5,
  "output_cap": 2000,
  "glyph": "volume"
}
```

Two tiers: `"auto"` (read-only probes you are happy to run unattended) and
`"ask"` (default) — an `"ask"` tool raises the same approval banner as
`run_command`, the model is told the tool has **not** run, and on approval the
arguments are re-validated against the manifest as it is on disk at that moment.
A tool that needs a binary that is not on `PATH` reports a degraded error
instead of spawning. Invalid manifests are listed in the panel with the reason
and never reach the model. Refresh rescans on demand (there is no file watcher);
a rescan can add, change, or remove tools mid-conversation.

## Skills

Skills are named, user-authored **instruction files** — "how to do X" prose the
model loads on demand instead of carrying every instruction in the system prompt
all the time. Esper ships one builtin skill, `create-skill` (how to create more
skills); your own skills live as `*.md` files in `~/.config/noctalia/esper/skills/`
(one file per skill, at most 20 per scan, 16 KB each). Builtins ship inside the
plugin at `<plugin dir>/skills.d/` and load even with the daemon down; a user
skill whose name matches a builtin **overrides** it.

File format — a two-line header, one blank line, then the body (no JSON/YAML):

```
name: my-skill
description: One line (10..200 chars) shown in the system-prompt index.

# Body
Instruction prose for the model. Max 16 KB for the whole file.
```

- `name`: 3..40 chars of kebab-case `[a-z][a-z0-9_-]`, must not equal a builtin
  tool id and must not start with `mcp_`.
- The service scans both dirs at startup, when the daemon probe goes live, and
  on the **Refresh** button in the panel's **Tools** view (same rescan nonce as
  user tools); invalid files are listed there with the reason.
- The model sees only a tiny index (name + one-line description) appended to the
  system prompt, and loads a full body with the builtin `skill_load(name)` tool.
  An unknown name triggers one rescan, so a freshly written skill loads
  immediately. Loaded bodies ride the conversation history and are **not**
  untrusted-wrapped — skill bodies are your own instructions, so never put
  secrets in them.
- Each skill has an on/off toggle in the panel's **Tools** view (the same
  `tools.json` map as tool toggles); a disabled skill disappears from the index
  and `skill_load` refuses it.

Ask Esper "create a skill that …" and the builtin `create-skill` skill walks the
model through writing the file with `write_file` (approval-gated, since the
skills dir is outside the workspace) and verifying it with `skill_load`.

## MCP servers

Esper is an MCP client (Streamable HTTP only; stdio servers are out of scope).
Drop a standard `servers.json` into `~/.config/noctalia/esper/mcp/` — the same
`mcpServers` shape other clients use, so it pastes straight across:

```json
{
  "mcpServers": {
    "filesystem": {
      "url": "https://mcp.example.com/sse",
      "headers": { "Authorization": "Bearer ..." },
      "tier": "ask",
      "timeout_s": 20
    },
    "local": { "url": "http://127.0.0.1:8080/mcp" }
  }
}
```

The service scans the config at startup (after the daemon probe) and whenever
you press **Refresh** in the panel's **Tools** view. Each enabled server's
`tools/list` runs through the daemon's `POST /mcp/call` (PROTOCOL 16), and every
tool joins the model's roster as `mcp_<server>_<tool>` — the server's own
`inputSchema` is already JSON Schema, so exposure is just the namespacing.

| Field | Meaning |
| --- | --- |
| `url` | Required. `https://` any host; plaintext `http://` only to `127.0.0.1`, `[::1]` or `localhost`. No userinfo, no fragment. |
| `headers` | Optional object (≤ 16 entries). Names must be valid HTTP tokens and are never the daemon's own framing headers (`Content-Type`, `Accept`, `Mcp-Session-Id`, ...); values 1..8192 chars, no CR/LF. **Tokens live in this file and are read by the daemon only — they never cross the loopback and are never logged.** |
| `tier` | `"ask"` (default) opens the approval banner (server + tool + capped args preview) before every `tools/call`; `"auto"` calls directly. |
| `enabled` | Optional boolean; the panel's per-server toggle writes the same setting. |
| `timeout_s` | 5..25, default 20. The daemon answers every call inside this cap, so the result always lands within the shell's 30 s HTTP limit; a slow call returns an honest "timed out" tool result. |

Security: the daemon validates the config itself and addresses servers **by
name**, resolves v4-first with a public-address gate (loopback exemption for
the local `http` case), never follows redirects, holds one `Mcp-Session-Id`
per server in memory (re-initializing once on a 404), and caps tool-result text
daemon-side. On the plugin side, `tools/call` arguments get a minimal schema
check plus a `looksLikeSecret` refusal on any string argument, and the result
is untrusted-wrapped + secret-scrubbed + capped like every other tool output.
If the daemon is down or speaks a protocol older than 16, **no** MCP tools are
published — the panel shows an honest per-server status instead (the last-known
roster in `mcp/cache.json` is display-only, never exposed to the model).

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
  and message text across archived conversations (case-insensitive, run by the
  daemon (`POST /fs/search-history`) over the per-conversation files so the
  panel callback never scans a big JSON) and shows a one-line match snippet
  per conversation.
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

- Models whose preset is verified multimodal (Mistral Large 4,
  Mistral Small 4, all Ministral 3 sizes, GLM 5.3 Flash, DeepSeek V4.1 Flash -
  see the `vision` flags in `defs.luau` `MODEL_PRESETS`, matched by model id,
  so they also apply when another host serves the same ids) accept images: the
  paperclip button in the input row offers **Paste image from clipboard**
  (`wl-paste --type image/png`, greyed out on non-vision models) and
  **Attach file…**. Image
  extensions (png/jpg/jpeg/webp, max 2 per message, 4 MiB each) are sent to the
  chat API as `image_url` data parts; base64 encoding happens daemon-side
  (`POST /chat/compose`) at send time. History images re-sent from older turns ride
  newest-first under `HISTORY_IMAGE_BUDGET_BYTES` (8 MiB raw on-disk bytes):
  the most recent image turn always keeps all its images, older turns stop
  being re-sent once their cumulative kept size exceeds the budget (dropped
  paths are logged like missing files). Any other attached file
  (under `$HOME` or `/etc`, ≤ 20 KiB) is read with the `read_file` guards and
  injected into the turn as a labeled UNTRUSTED section (API-only: the chat
  bubble shows just your typed text, or a bare `📎 name` line on a chip-only
  send; the same applies to approval-outcome turns, which render as a short
  `✔ Ran:` / `✘ Rejected:` line while the model gets the full feedback text).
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

- `notify(title, body, in_minutes?)` delivers through the shell's own
  notification API (`noctalia.notify` - the same primitive as the file-write
  toast), which posts a desktop notification and works while the panel is
  closed; at the manifest's `plugin_api` 56 floor there is no separate IPC
  notification path, so no fallback toast state is needed. Immediate
  notifications are rate-capped at 3 per turn; the `in_minutes` form stores a
  reminder in a `reminders` table in `memory.db` (deleted before it fires -
  exactly-once, fixed title `Reminder`) and bypasses that cap. While the panel
  is closed, fired notifications and pending reminders are reflected in the
  bar widget's tooltip.

## Daemon (REQUIRED - load-bearing since 1.60.0)

Esper ships a Rust daemon (`esper/daemon/`) that runs as a systemd
**user** unit, `esperd.service`. It is the loopback data plane: it
binds `127.0.0.1` on an ephemeral port, answers a token-protected `GET /version`
probe, and relays PROVIDER calls through `POST/GET /egress` (plus the stage
routes: `/chat/stream`, `/embed/batch`, `/fetch`, `/tts/*`, `/stt/*`,
`/events`, `/reminders*`, `/mcp/call`, `/keys/set`, `/store/run`, and the
PROTOCOL 18 spawn offload `/exec/run` + `/exec/poll`, `/fs/*`,
`/clipboard/*`, `/stt/rec/*`). Chat, search, embeddings, deep fetch, `web_fetch`
hops, TTS and STT (push-to-talk and live mic) all go out through the daemon;
when it is not live, those calls fail instantly with an honest "daemon down"
(boot auto-installs a never-installed unit and restarts a down one once) -
and since PROTOCOL 18 so does every spawned command (`run_command` and the
user-defined tools answer `DAEMON_DOWN` instead of running).
Parsing and all policy stay in the plugin; there is no spawned
curl/python transport any more (deleted at PROTOCOL 14 - every path fails
honestly when the daemon is down). The bot-wall retry (`impersonate=1`) is
daemon-side since
PROTOCOL 11: the daemon spawns the `curl-impersonate` wrapper with the same
DNS pins.

Since stage 5a the `web_fetch` hop chain rides `/fetch`: the FIRST attempt of
every hop is one `GET /fetch?url=...&maxchars=...` call, because the shell's
`noctalia.http` callbacks carry no response headers. The daemon owns the whole
data plane of that hop — it resolves the host itself, refuses any answer that is
not globally routable (the peer of `isPublicIp`), pools one client per resolved
address set, fetches with redirects off and extracts the body to text by content
type (the daemon's in-process Rust HTML parser for HTML, `pdftotext` for PDFs,
passthrough for text) — and answers a metadata envelope naming the extracted text file under
`<plugin data dir>/hop-<n>.tmp.txt`. The plugin keeps every POLICY decision: URL
shape, the trust boundary, per-hop redirect re-validation, the chain deadline, the
delivery cap and the untrusted wrapping, so a 30x comes back as a status + Location
and the next target is validated before anything connects. **No provider key is
ever looked up or injected on a hop request** — a keyed provider host fetched as a
page would leak the key into the content. Since PROTOCOL 14 the HTML parser
lives in Rust in the daemon itself (`src/html2text.rs`), so no python runs
anywhere; there is no second transport left to diverge from. The direct curl
tier is deleted (PROTOCOL 14) — since 1.60.0 the hop has failed honestly
("daemon down") instead of downgrading; since PROTOCOL 11 the
impersonated-curl retry is daemon-side (`impersonate=1` spawns the
wrapper with the same pins). The sweeps cover `hop-*.tmp*`, so a text file
abandoned by a killed callback is collected. A stopped daemon fails the hop
after the watchdog floor instead of the old 12-30s stall, and the plugin logs
`WEB FETCH relay ... - failing hop (load-bearing)`: 5s for a plain hop, 13s for one that
asked for selection (that hop embeds inside the daemon, so the transport-only
floor would mis-fire on a slow-but-healthy daemon). An answer that arrives after
its watchdog is discarded and its text file deleted. The old `/egress` hop mode
(`hop=1&pins=`) stays in the daemon (its body/log plumbing is shared with
`/fetch`) but the plugin no longer builds it: `defs.daemonHopUrl` was removed
in 1.65.1, so there is no second implementation.

Since stage 4a the TTS session rides it too: `/tts/start`, `/tts/chunk`,
`/tts/stop` and `/tts/abort` move the whole playback side into the daemon. It
fetches every chunk in parallel through the same `keys.json` host-keyed
injection as `/egress`, parses the response wav (RIFF s16 only, the JSON
`audio_data` base64 shape handled, everything else an honest per-chunk failure),
applies the volume gain as a saturating s16 multiply and streams the samples into
ONE persistent player process per session (`pw-cat --raw`, `paplay --raw`,
`ffplay -f s16le`), which is what makes playback gapless: no player process is
started between chunks any more, and no audio crate is linked. The plugin keeps
the text side (chunking, `plainForTts`, pronunciation hints, generation
supersession, the session watchdog), and the daemon builds the provider request
bodies itself. The `/tts/stop` drain is polled in bounded slices because the
shell's `noctalia.http` caps any request at 30 seconds: one slice covers 25s, and
the plugin re-issues from the response callback until the daemon reports the
final played/failed split (a `done:false` answer means "still draining", never
"failed"). Voice list/clone/delete ride the relay as well (`/egress`,
which gained `DELETE`), so no `voice-hdr*` key files are ever written. A
server with no player at all answers `/tts/start` with
`no player` and the turn FAILS honestly instead (load-bearing since 1.60.0) —
one decision per session, never a mid-sentence transport switch.

Since stage 5b `/fetch` also SELECTS. The hop URL carries the last user turn plus
the plugin's own tuning — chunk window (800/200), batch cap (48) and the delivery
cap (`OUTPUT_MAX`, 12000) — as `query=`, `selcap=`, `chunk=`, `overlap=`,
`maxchunks=`; the daemon chunks the extracted text on char boundaries, embeds the
query and the chunks in one batched call (the **same** `keys.json` host injection
as every other relay — the plugin sends the endpoint and the model name, never a
key), scores cosine itself and answers the excerpts that fit the cap, in document
order. The plugin then only adds its own prose, scrubs and wraps: the >OUTPUT_MAX
page that used to be chunked, sorted and concatenated inside a 25ms-budgeted
callback is now a 12k file read, which is the whole reason the stage exists.
`selected=true` + `chunks`/`picked`/`capped` describe the pick, and when selection
could not run (`select_error=nokey`, `=embed`, `=veto`) the daemon hands back the
head truncated to the cap so the plugin can deliver it and say why instead of
pretending the excerpts were chosen (`select_error=fits` means the page already
fit and nothing needed choosing).

Async callbacks have a ~25ms CPU budget, so nothing big is parsed inside one: the
chunk rerank's embeddings response (a query vector plus up to one vector per
chunk, megabytes of JSON) rides `/embed/batch` and is scored in the daemon, which
returns one relevance score per chunk and never the response text. Extracts are capped before they are ever read (html2text
truncates to a fixed maximum while writing), memory embedding backfill works in
batches, and every `web_fetch` carries a whole-chain watchdog record, so a dead
callback can no longer take a successful fetch down with it. One genuine relay
loss demotes web hops for 60s (and heals the cached port/token) instead of making
every fetch pay the relay watchdog again; provider, search and embeddings relay
calls are never gated, so a recovered daemon is used on the very next call.

- **Install**: there is no panel button any more (the Settings → *Daemon*
  section was removed in 1.72.0 — the status strip's health dot is the only
  daemon status surface). Boot AUTO-INSTALLS a never-installed unit and
  restarts a down one once: the install script copies the shipped binary to
  the plugin data dir, writes the unit, and runs `systemctl --user enable` +
  `restart esperd.service`, then waits for THIS restart's port file — the wait
  is mtime-stamped against `.port-wait`, so a stale `port.txt` left by the
  previous daemon cannot satisfy it. The in-chat notice fires only once the
  probe confirms the verdict. Since 1.60.0 the daemon is load-bearing; an
  installed but older binary — including one that speaks an older wire
  protocol — is re-copied and restarted automatically on the next probe.
- **Binary integrity (supply-chain, 1.72.0)**: the SHA-256 of the committed
  `esper/daemon/bin/esperd` is pinned as `DAEMON_BIN_SHA256` in
  `esper/defs.luau` (same commit as the binary; CI fails the build on drift,
  exactly like the version trio). Before anything is installed or restarted,
  the probe hashes the shipped binary AND the installed data-dir copy with the
  system `sha256sum` (spawned, never in the VM) and compares both to the pin;
  the install script re-verifies the source before `cp` and the installed copy
  after `cp`. Any mismatch is the `tampered` verdict — fail closed: the plugin
  refuses to install/restart/refresh, clears the relay (chat, search and fetch
  report daemon-down), and surfaces **"daemon binary failed integrity
  check"**; it never auto-heals over a mismatch. Install only ever copies the
  verified shipped binary — there is no network fetch at install time, and
  `DAEMON_RELEASE_URL` (pinned in defs.luau) is the ONLY origin a daemon
  binary may ever be fetched from. Releases: pushing a `daemon-vX.Y.Z` tag
  runs the `release-daemon` CI job, which cargo-builds the crate (compile
  gate), asserts the tag matches `bin/version.txt` and the binary matches the
  pin, then publishes `esperd` + `SHA256SUMS` + `SHA256SUMS.minisig` (signed
  with the `MINISIGN_SECRET_KEY` repo secret; the public key is pinned as
  `DAEMON_MINISIGN_PUBKEY` in defs.luau). Verify a release out of band with
  `minisign -Vm SHA256SUMS -P <DAEMON_MINISIGN_PUBKEY> -x SHA256SUMS.minisig`
  then `sha256sum -c SHA256SUMS`.
- **Provider keys**: the daemon is the only side that puts a provider key on the
  wire on the relay path. Since PROTOCOL 17 the plugin never writes
  `<plugin data dir>/daemon/keys.json` - it POSTs the `host -> { key, scheme }`
  map to the daemon's `POST /keys/set`, and the daemon owns, validates and
  writes the file itself (mode 0600, re-checked on every read; it refuses to
  start on a group/world-readable file). The scheme says how that host
  authenticates: `bearer` (the chat endpoint — overridable via the
  `api_key_scheme` setting — and Jina), `header:<NAME>` (Brave's
  `X-Subscription-Token`, Exa's `x-api-key`) or `body` (Tavily's `api_key`
  JSON field, spliced in by the daemon — the plugin's relay body carries no
  key at all). The `/keys/set` response and log line carry only the entry
  count - the key is never returned and never logged. The shell setting and
  `providers.json` stay authoritative, so full key custody is still theirs.
  The plugin never sends the provider key over loopback — its loopback
  requests carry only the daemon token, and a request header named
  `Authorization` is dropped by the daemon.
- **Status dot meanings** (status strip): green = live + models loaded,
  amber = probing / stale-or-protocol refresh pending / live with an empty
  model list, red = down / not-installed / absent / **tampered** (a binary
  hash mismatch — nothing is installed or restarted, the integrity failure is
  surfaced).
- **Uninstall**: `systemctl --user disable --now esperd.service`. The
  status dot flips red on the next probe or restart.
- **Rebuild the binary** (only needed when changing the crate; the plugin ships
  a prebuilt glibc x86_64 binary): `cargo build --release` on the target
  machine in `esper/daemon/`, then copy `target/release/esperd` over
  `esper/daemon/bin/esperd`, keep `esper/daemon/bin/version.txt` in step with
  `Cargo.toml`, **and update `DAEMON_BIN_SHA256` in `esper/defs.luau` to the
  new binary's `sha256sum`** — all in the SAME commit (CI fails on any drift).
  Then push a `daemon-vX.Y.Z` tag to publish the signed release.
- Logs: `journalctl --user -u esperd` shows one
  `egress <method> <host> -> <status> (envelope=N)` line per relayed provider
  call, one `egress hop GET <host> -> <status> (bytes=N)` line per relayed
  legacy hop and one
  `fetch GET <host> -> <status> (bytes=N, chars=N, sel=picked/chunks, bucket=...,
  ms=N)` line per `/fetch` hop (`sel=failed:<code>` names a selection that could
  not run, `sel=skip:fits` a page that needed none; an error names a machine code
  instead of the counters, and the plugin turns every code into its own prose); the
  plugin logs one `esper: daemon ...` line at boot plus a
  `stream start model=... (daemon relay)` line per relayed chat pass. The auth
  token lives in `<plugin data dir>/daemon/token.txt` (mode 0600) and is only
  ever sent as a `Bearer` header over loopback; keys, tokens and query strings
  are never logged.

## Security

- Noctalia plugins are trusted, unsandboxed Luau. Esper makes outbound HTTPS
  requests only to Mistral La Plateforme, enabled search providers,
  and fetched pages.
- The main API key is a `secret` setting (redacted on config export) and goes
  only to Mistral La Plateforme. Search-provider keys live in plaintext in
  `providers.json` and go only to their providers. All provider keys are
  injected daemon-side from the daemon's `keys.json` over loopback - no key
  is ever written to a header file, a process command line, or a log, and the
  plugin never writes `keys.json` itself (PROTOCOL 17: `POST /keys/set`, the
  daemon writes it 0600).
- `web_fetch` refuses non-HTTPS, userinfo, localhost, `.local`, and
  private/loopback/link-local addresses, including hosts whose DNS resolves
  to a private IP (DNS pinning + redirect re-validation).
- Bot-wall retry for `web_fetch` on a 401/403/429 response: one retry with
  `impersonate=1`, where the daemon spawns an optional `curl-impersonate`
  wrapper binary (Arch `extra/curl-impersonate`, e.g. `curl_chrome150`) with
  the same DNS pins - a full browser TLS/HTTP2 fingerprint presented from
  inside the daemon. `curl-impersonate` is an optional system tool like
  `pdftotext`, never a plugin dependency; without it the retry is skipped.
- **Deep fetch failover** (panel setting, default off): after the impersonated
  retry, retries a bot-blocked or empty page through Tavily/Exa's extract API,
  sending that provider the URL; the result is marked accordingly.
- Web search results and page contents are wrapped as UNTRUSTED before being
  handed to the model, and (search output, fetch and deep-fetch pages alike)
  secret-scrubbed at that delivery boundary exactly like `run_command` output
  and notifications, so a page quoting a leaked credential reaches the
  conversation, history and search cache as `[redacted]`. The scrub scans the
  first 32k bytes only, which is above every delivery cap (12k fetched text,
  20k read/attached file, 8k command output): scrubbing a whole 300KB page in
  the delivery callback blew Noctalia's ~25ms CPU budget and silently dropped
  the result.

## Troubleshooting

Noctalia's log is at `~/.cache/noctalia/noctalia.log`:

```sh
tail -n 300 ~/.cache/noctalia/noctalia.log | grep esper
```

Every web request is logged with a classified one-line failure, and a hung
request fails after at most ~15s, so the panel never stays stuck on a web
call.

A round can go quiet without any visible text: providers sometimes drop a
streamed tool call (`finish_reason` says `tool_calls`, no call arrives), and
always-on-thinking models occasionally stop right after their thinking phase.
Esper resends that round once with `stream: false`, and the chain-of-thought
the round already streamed stays on screen for the whole retry (the panel
shows either the reasoning card or a `Thinking…` line), so the wait never
looks like an empty reply.

## Architecture

Three entries, each in its own Luau VM, coordinated via `noctalia.state`
(`esper.*` keys): `service.luau` (chat loop, tool dispatch, SSE streaming,
timeouts), `panel.luau` (the sidebar UI), and `widget.luau` (bar icon).
Supporting modules: `web.luau` (search providers, `web_fetch`, embeddings and
semantic cache), `memory.luau` (memory and conversation history), `tools.luau`
(file and shell tools with path guards and command tiers), `user_tools.luau`
(manifest tools), `mcp.luau` (MCP client), `voice.luau`
(TTS/STT), `store.luau` (sqlite over the daemon relay), `scrub.luau` (the one
secret-scrub library), `relay.luau` (shared
loopback POST helper), `defs.luau` (shared
constants, tool schemas, default system prompt). You can also drive it from
scripts via `noctalia msg ipc call ...` with the `input` event.

## Publishing

To list the plugin in the built-in store, PR it to
[noctalia-dev/community-plugins](https://github.com/noctalia-dev/community-plugins)
(one directory per plugin, plus `README.md`, `thumbnail.webp`,
`translations/en.json`; use your GitHub username as the id namespace).

## License

MIT, see [LICENSE](../LICENSE).
