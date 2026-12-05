name: create-skill
description: Create, update, or inspect Esper skills - the named instruction files you can load on demand with skill_load.

# Creating a skill

A skill is a single markdown file in the skills directory named in your system prompt (the user skills dir under Esper's config dir, `~/.config/noctalia/esper/skills/`). Builtin skills ship inside the plugin itself and cannot be edited there; to replace one, create a user skill with the SAME name - the user copy wins.

File format - a two-line header, then ONE blank line, then the body:

```
name: my-skill
description: One line (10..200 chars) shown in the system-prompt skill index.

# Body
Everything from here on is the instruction body (max 16 KB for the whole file).
```

Rules for the header:

- `name`: 3..40 chars of kebab-case `[a-z][a-z0-9_-]`, starting with a letter. It must not equal a builtin tool id (web_search, run_command, skill_load, ...) and must not start with `mcp_`. The file name should be `<name>.md`.
- `description`: one line, 10..200 chars. This is the ONLY thing visible before loading, so make it say exactly when the skill applies.
- Exactly one blank line separates header from body; the body must not be empty.

Write the file with the `write_file` tool (path `<skills dir>/<name>.md`, full content; pass `overwrite=true` when updating an existing skill). Writing outside the workspace dir needs the user's approval in the panel - that approval IS the review step, so make the body final before proposing it.

Body writing guidance:

- The body is instruction prose for you, the assistant - write it as directives ("When the user asks X, do Y"), not as a document about the skill.
- Keep it focused: one skill = one job. 16 KB hard cap per file.
- Never put secrets, API keys, or tokens in a skill body.
- Skills compose with tools; a skill tells you WHEN and HOW to use tools, it does not add new ones.

# Verifying

After writing, call `skill_load` with the exact name. skill_load rescans the skills directory when the name is unknown, so a just-written skill loads immediately. If it returns an error, the file was rejected (the error says why - usually a bad name, a missing blank line, or the 16 KB cap); fix the file with `edit_file`/`write_file` and load again. Do NOT claim the skill works until skill_load has returned its body.

# Managing

- The user can toggle each skill on/off in Settings > Tools > Skills (the panel's Tools section); a disabled skill is hidden from your index and skill_load refuses it.
- To update a skill, rewrite the file (overwrite=true) and skill_load it again to confirm.
- To remove one, delete the file with run_command (`rm <skills dir>/<name>.md` - needs approval like any non-read-only command) and rescan via the panel Refresh or by calling skill_load with the old name (the rescan drops it).
- Never invent skill names: only names listed in the system-prompt index exist.
