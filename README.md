# noctalia-esper

A plugin **source** for [Noctalia](https://noctalia.dev) v5 shipping one plugin:

- [`esper/`](esper/) — `me/esper`: a sidebar chatbot
  companion powered by Mistral AI (La Plateforme) with tool calling:
  web search (keyless DuckDuckGo + Jina, then keyed Brave/Tavily/Exa in a
  failover chain), Wikipedia search, page fetch, current time, persistent memory,
  read-only file tools, workspace file write/edit (approval-gated outside the
  workspace), and a shell tool with auto-run/approval/hard-block tiers.
  See [`esper/README.md`](esper/README.md) for details and settings.

## Install in Noctalia

```sh
noctalia msg plugins source add nikitapz git https://github.com/NikitaPZ/noctalia-esper
noctalia msg plugins enable me/esper
```

Update later with:

```sh
noctalia msg plugins update nikitapz
```

Or install the fish helper shipped in this repo for a one-command update+reload:

```sh
curl -sL https://raw.githubusercontent.com/NikitaPZ/noctalia-esper/main/esper-update.fish -o ~/.config/fish/functions/esper-update.fish
esper-update        # pulls the source (or your local clone), then disable+enable to hot-reload
```

The plugin needs a Mistral **La Plateforme API key** (a Le Chat subscription
does not include API access) — paste it in Settings > Plugins > Esper.
`curl` is required on PATH for the web tools. Open the sidebar with
`noctalia msg panel-toggle me/esper:chat` or the bar widget.

Layout note: this repo follows the Noctalia source convention — each plugin
lives in a subdirectory named after the part of its id after `/`
(`me/esper` -> `esper/`), and `catalog.toml` at the root indexes
it so the shell can list the source.

## License

MIT — see [LICENSE](LICENSE).
