# noctalia-esper

A plugin source for [Noctalia](https://noctalia.dev) v5 shipping one plugin:

- [`esper/`](esper/) — `nikitapz/esper`: a sidebar chatbot companion for
  Mistral La Plateforme, with tool calling: web search, page fetch,
  persistent memory, file tools, a tiered shell tool, reminders, and
  user-defined manifest tools.
  Voice in/out via Mistral's audio API. See
  [`esper/README.md`](esper/README.md) for details and settings. A Rust
  daemon (systemd user unit, loopback only) is REQUIRED: chat, search,
  fetch, voice and all process execution (PROTOCOL 18) ride it, and boot
  auto-installs/restarts it. There
  is no spawned curl/python fallback (deleted at PROTOCOL 14) - when the
  daemon is down, those paths fail instantly and honestly. The shipped
  binary's SHA-256 is pinned in `esper/defs.luau` and verified before any
  install/restart (fail closed on mismatch), and `daemon-v*` tags publish
  minisign-signed release checksums.

## Install in Noctalia

```sh
noctalia msg plugins source add nikitapz git https://github.com/NikitaPZ/noctalia-esper
noctalia msg plugins enable nikitapz/esper
```

Update later with:

```sh
noctalia msg plugins update nikitapz
```

Or install the fish helper shipped in this repo for a one-command
update + hot-reload:

```sh
curl -sL https://raw.githubusercontent.com/NikitaPZ/noctalia-esper/main/esper-update.fish -o ~/.config/fish/functions/esper-update.fish
esper-update
```

You need an API key for the configured endpoint (Mistral La Plateforme by
default; paste it in Settings > Plugins > Esper). The declared system
dependencies (`curl`, `xdg-open`, `sha256sum` in `plugin.toml`) must be on
PATH. Open the
sidebar with `noctalia msg panel-toggle nikitapz/esper:chat` or the bar widget.

Layout note: this repo follows the Noctalia source convention. Each plugin
lives in a subdirectory named after the part of its id after `/`
(`nikitapz/esper` -> `esper/`), and `catalog.toml` at the root indexes it so the
shell can list the source.

## License

MIT, see [LICENSE](LICENSE).
