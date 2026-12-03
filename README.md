# noctalia-esper

A plugin source for [Noctalia](https://noctalia.dev) v5 shipping one plugin:

- [`esper/`](esper/) — `nikitapz/esper`: a sidebar chatbot companion for
  Mistral La Plateforme, with tool calling: web search, page fetch,
  persistent memory, file tools, a tiered shell tool, reminders, and
  user-defined manifest tools.
  Voice in/out via Mistral's audio API. See
  [`esper/README.md`](esper/README.md) for details and settings. An optional
  Rust sidecar (systemd user unit, loopback only) rides along; it is not
  required and everything transparently falls back to the spawned
  curl/python transport without it.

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

You need a Mistral La Plateforme API key (paste it in
Settings > Plugins > Esper) and `curl` on PATH for the web tools. Open the
sidebar with `noctalia msg panel-toggle nikitapz/esper:chat` or the bar widget.

Layout note: this repo follows the Noctalia source convention. Each plugin
lives in a subdirectory named after the part of its id after `/`
(`nikitapz/esper` -> `esper/`), and `catalog.toml` at the root indexes it so the
shell can list the source.

## License

MIT, see [LICENSE](LICENSE).
