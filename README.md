# noctalia-mistral-chat

A plugin **source** for [Noctalia](https://noctalia.dev) v5 shipping one plugin:

- [`mistral-chat/`](mistral-chat/) — `me/mistral-chat`: a sidebar chatbot
  companion powered by Mistral AI (La Plateforme) with tool calling
  (web search, page fetch, current time). See
  [`mistral-chat/README.md`](mistral-chat/README.md) for details and settings.

## Install in Noctalia

```sh
noctalia msg plugins source add nikitapz git https://github.com/NikitaPZ/noctalia-mistral-chat
noctalia msg plugins enable me/mistral-chat
```

Update later with:

```sh
noctalia msg plugins update nikitapz
```

Or install the fish helper shipped in this repo for a one-command update+reload:

```sh
curl -sL https://raw.githubusercontent.com/NikitaPZ/noctalia-mistral-chat/main/mchat-update.fish -o ~/.config/fish/functions/mchat-update.fish
mchat-update        # pulls the source (or your local clone), then disable+enable to hot-reload
```

The plugin needs a Mistral **La Plateforme API key** (a Le Chat subscription
does not include API access) — paste it in Settings > Plugins > Mistral Chat.
`curl` is required on PATH for the web tools. Open the sidebar with
`noctalia msg panel-toggle me/mistral-chat:chat` or the bar widget.

Layout note: this repo follows the Noctalia source convention — each plugin
lives in a subdirectory named after the part of its id after `/`
(`me/mistral-chat` -> `mistral-chat/`), and `catalog.toml` at the root indexes
it so the shell can list the source.

## License

MIT — see [LICENSE](LICENSE).
