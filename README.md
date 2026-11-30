# noctalia-esper

A plugin source for [Noctalia](https://noctalia.dev) v5 shipping one plugin:

- [`esper/`](esper/) — `nikitapz/esper`: a sidebar chatbot companion for any
  OpenAI-compatible chat API, with tool calling: web search, page fetch,
  current time, persistent memory, file tools, and a tiered shell tool.
  Voice in/out if your endpoint supports it. See
  [`esper/README.md`](esper/README.md) for details and settings.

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

You need an API key for whatever provider you point it at (paste it in
Settings > Plugins > Esper) and `curl` on PATH for the web tools. Open the
sidebar with `noctalia msg panel-toggle nikitapz/esper:chat` or the bar widget.

Layout note: this repo follows the Noctalia source convention. Each plugin
lives in a subdirectory named after the part of its id after `/`
(`nikitapz/esper` -> `esper/`), and `catalog.toml` at the root indexes it so the
shell can list the source.

## License

MIT, see [LICENSE](LICENSE).
