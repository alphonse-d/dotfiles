# tmux agent sidebar

A left sidebar (`prefix + e`) listing Claude Code and Codex agent panes across
all tmux sessions, sorted by who needs you.

## How it fits together

```
agent event ──► hook.sh ──► tmux pane options ──► sidebar.sh
(Claude/Codex)   bin/   │    @agent_state/_since/    bin/, redraws every 1s
                        │    _msg/_kind/_prompt/        ▲
                        │    _prompt_src                │
                        └──► activity log ──────────────┘
                             /tmp/tmux-agents-<uid>-<socket>/<pane>.log
```

1. Each agent runs `bin/hook.sh <Event> <agent>` on its lifecycle events.
2. `hook.sh` stores the state on the agent's own tmux pane (`$TMUX_PANE`).
   It prints nothing, because hook stdout can be added to the model's context.
3. `bin/sidebar.sh` lists every pane that has a state. Colors come from
   `../conf/colors.conf`. `bin/toggle.sh` opens, closes, or moves the one sidebar.

| State      | Shown as  | Set by                                                                     |
|------------|-----------|----------------------------------------------------------------------------|
| `waiting`  | needs you | Claude `Notification`, `PreToolUse` (questions/plan); Codex `PermissionRequest` |
| `done`     | your turn | `Stop`; Codex `Interrupt`                                                  |
| `working`  | working   | `UserPromptSubmit`, `PostToolUse`                                          |
| `idle`     | idle      | `SessionStart`                                                             |

Claude rows show the topic from Claude's glyph-prefixed pane title: the sidebar
removes the leading glyph. If the title doesn't start with a non-ASCII glyph,
the sidebar shows the pane's current directory instead.

Codex rows show the full tmux pane title supplied by Codex, falling back to the
pane's current directory when no title is available. To show only the Codex
session title, configure `/title` to use the `thread-title` item.

Each row also shows your last prompt, or the start of the agent's reply
(`▷`) once it stops: the `prompt` field of `UserPromptSubmit` and the
`last_assistant_message` field of `Stop`. Under the list, the **Activity** box
shows the selected pane's recent tool calls, newest first. `PostToolUse`
appends one line per call to that pane's log, which keeps the newest ~100.
A new session or `/clear` starts both fresh; `SessionEnd` removes them.
Without `jq`, `hook.sh` falls back to extracting simple string fields with
`grep`, `head`, and `sed`. Activity logging requires `jq`, so tool calls won't
appear in the Activity box without it.

## Layout

| Path | What |
|---|---|
| `bin/` | `hook.sh`, `sidebar.sh`, `toggle.sh` |
| `claude/hooks.json` | Claude Code hook entries, merged into `~/.claude/settings.json` |
| `codex/hooks.json` | Codex hook entries, merged into `~/.codex/hooks.json` |
| `install.sh` | installs both; safe to rerun |

Hook commands call `~/.config/tmux/agents/bin/hook.sh` by absolute path, so
edits to the scripts take effect without reinstalling. Edits to a hooks file need `install.sh` to run again, and Codex
then asks you to trust the changed hooks in `/hooks`.

## Install

```sh
~/.config/tmux/install.sh       # links ~/.config/tmux, then runs agents/install.sh
```

Requires `jq` (and `tmux`). Afterwards:

- **Codex:** open `/hooks` and trust the sidebar hooks. Codex skips untrusted hooks.
- **Running sessions:** restart them so they load the hooks.

If something is missing, the sidebar header shows a `⚠` line.

Set `AGENT_HOOK_LOG=/tmp/agent-hooks.log` before starting an agent to log every
hook call.
