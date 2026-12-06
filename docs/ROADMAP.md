# Esper roadmap and locked decisions

Agreed direction, plus the decisions that must not be silently re-litigated
(propose a change to the user instead of picking one). Landed phases are
DELETED from this file - `git log` is the record. Current state:
`docs/DEV-STATE.md`. Verified root causes and shell/provider contracts:
`docs/LESSONS.md`.

## Next

**Phase 4 - clarifying questions (`ask_user`).** Designed, not scheduled.

Builtin tool `ask_user(question, options[])`: the service publishes a state
key, the panel renders option chips, a click returns the choice as a user turn
and continues the pass. Structurally the approval-banner flow
(pushProposal -> tool_proposal state -> panel buttons -> tool_approve watch)
minus the verdict, with several buttons. Panel closed: the options ride a
desktop toast via notification actions (plugin_api 56). Doctrine: ask only
when a wrong assumption is costly, 2-4 short options, no "Other" (the user can
just type), one question at a time. Not a skill by itself - rendering UI and
capturing clicks is execution, so the capability is a tool and only the
when-to-ask policy is skill-shaped.

## Standing architecture principle: control/data-plane split

The PLUGIN is the control plane: conversation state, UI, policy
(`isPublicWebUrl`, per-hop redirect re-validation + DNS pinning, secret scrub
at the delivery boundary, allowlists, budgets, cooldowns). The DAEMON is the
data plane: everything that touches megabytes - fetch, extract, embed decode,
scoring, streaming, playback - plus sqlite, process execution and the audio
device.

The 25 ms callback CPU budget is the scarcest resource in the stack; a 1-2 MB
`json.decode` inside a callback is the canonical violation. Big-string work
never runs in a callback: it rides a data-dir file to the daemon and is parsed
in Rust. Since 1.78.0 the budget is guarded CENTRALLY in `safe.luau`
(`safe.guard` / `safe.watch` / `safe.left`): every new callback MUST ride the
guard - no raw `noctalia.state.watch`, no bare http callback.

## The daemon is mandatory for chat / search / fetch

There is no second tier and no escape hatch: the spawned curl/python transport
was physically deleted (PROTOCOL 14). When the probe says the daemon is down,
those paths answer instantly and honestly ("daemon down") after one auto
`systemctl --user restart` - never a silent downgrade. Do not add a new
fallback implementation or a second transport; new capabilities are
daemon-mandatory with honest degradation notices. Voice, TTS/STT and every
tool exec path are on the same footing (PROTOCOL 15-18). PROTOCOL 19 moved the
last big-string stages over too: web_search's provider hops + result parsing
(daemon `/search`), memory vector scoring (store `recall`/`embed_missing`), the
batched file-edit apply (`/fs/edit`) and MCP tools/list + tools/call reply
shaping - the plugin keeps policy (provider chain, thresholds, budgets,
UNTRUSTED wrapping) and maps the daemon's envelope onto the same strings.

## Provider-agnostic

`defs.luau` `PROVIDER` is the DEFAULTS table behind the `plugin.toml` settings
(api_endpoint, api_key_scheme, model, title_model, embed_model, tts_model,
tts_voice, stt_model, stt_realtime_model, voice_extras); `cfg()` reads the
settings into the same field names over those defaults, so a stock install is
Mistral with nothing configured. Locked limitations: the endpoint must be
https (daemon egress policy); vision presets and effort ladders match by MODEL
ID, so another host serving the same ids inherits them while unknown ids get
the default ladder and no vision; `/audio/voices` clone/list only works where
the provider serves it; live-mic realtime rides the configured endpoint's
`/audio/transcriptions/realtime` with Voxtral-shaped events, so it stays behind
`voice_extras`.

## Security decisions

- **The daemon owns `keys.json` exclusively** (PROTOCOL 17). The plugin POSTs
  `host -> { key, scheme }` to `/keys/set`; the daemon validates the shape,
  writes the file 0600 itself and answers with a count only. The key is never
  returned and never logged, and the plugin holds it in memory only.
  Credential files are enforced, not warned: the daemon refuses to start and
  re-checks on every read when `keys.json` / `token.txt` is group/world
  readable.
- **Secret scrubbing lives only in `scrub.luau`** - named pattern classes plus
  a default-deny shape layer (>=32-byte token, Shannon entropy >= 4.5
  bits/byte) - and also runs at rest (history, conversations, memory.db and
  search.db payloads). Extend the library; never weaken the untrusted wrapping
  of tool and web content.
- **The shipped daemon binary is pinned**: `DAEMON_BIN_SHA256` must be
  refreshed in the same commit as any rebuild (CI fails on drift), and
  `daemon-v*` tags publish minisign-signed `SHA256SUMS` against the pinned
  pubkey. A mismatch is the `tampered` verdict - fail closed, never
  install/restart over it.
