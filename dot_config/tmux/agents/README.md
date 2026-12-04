# tmux agent sidebar

A left sidebar (`prefix + e`) listing every Claude Code and Codex session across
all tmux sessions, sorted by who needs you.

## How it fits together

```
agent event ──► hook.sh ──► tmux pane options ──► sidebar.sh
(Claude/Codex)   bin/        @agent_state/_since/    bin/, redraws every 1s
                             _msg/_kind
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
