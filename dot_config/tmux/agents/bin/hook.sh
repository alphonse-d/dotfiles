#!/usr/bin/env bash
# Agent hook (Claude Code, Codex) -> tags the tmux pane running the agent with its state.
# The sidebar (sidebar.sh) reads these pane options.
#
#   @agent_state  waiting | done | working | idle
#   @agent_since  epoch seconds the state was entered
#   @agent_msg    short reason (e.g. the permission prompt text)
#   @agent_kind  claude | codex
#
# Usage: hook.sh <event> [agent]
#   Claude: claude/hooks/hooks.json (local plugin)   Codex: codex/hooks.json (merged into ~/.codex/hooks.json)
#   Both are installed by ../install.sh; see ../README.md.
# Must stay fast, print nothing (stdout can reach the model), and never fail the session.

input=$(cat 2>/dev/null)
[ -n "$TMUX_PANE" ] || exit 0
command -v tmux >/dev/null || exit 0

[ -n "$AGENT_HOOK_LOG" ] && echo "$(date +%T) ${2:-claude} $1 $TMUX_PANE" >>"$AGENT_HOOK_LOG"

set_state() {
  tmux set -p -t "$TMUX_PANE" @agent_kind "${AGENT:-claude}" \; \
       set -p -t "$TMUX_PANE" @agent_state "$1" \; \
       set -p -t "$TMUX_PANE" @agent_since "$(date +%s)" \; \
       set -p -t "$TMUX_PANE" @agent_msg "$2" 2>/dev/null
}

if command -v jq >/dev/null; then
  field() { printf '%s' "$input" | jq -r --arg k "$1" '.[$k] // empty | tostring' 2>/dev/null; }
else
  field() { # crude fallback: top-level string fields without escaped quotes
    printf '%s' "$input" | grep -o "\"$1\" *: *\"[^\"]*\"" | head -1 | sed 's/.*: *"\(.*\)"/\1/'
  }
fi

AGENT=${2:-claude}

case "$1" in
  SessionStart)     set_state idle "" ;;
  UserPromptSubmit) set_state working "" ;;
  PostToolUse)      set_state working "" ;;       # clears "waiting" after an approval/answer
  PreToolUse)       set_state waiting "$(field tool_name)" ;;  # matcher limits this to questions/plan approval
  Notification)
    type=$(field notification_type)
    # idle_prompt fires ~60s after Stop; the pane is already "done", keep its timestamp.
    [ "$type" = "idle_prompt" ] && exit 0
    set_state waiting "$(field message | sed "s/^Claude needs your permission to use /approve /")" ;;
  PermissionRequest) set_state waiting "approve $(field tool_name)" ;;   # Codex approval prompt
  Stop)             set_state done "" ;;
  Interrupt)        set_state done "interrupted" ;;                     # Codex: you pressed Esc
  SessionEnd)
    tmux set -pu -t "$TMUX_PANE" @agent_kind \; \
         set -pu -t "$TMUX_PANE" @agent_state \; \
         set -pu -t "$TMUX_PANE" @agent_since \; \
         set -pu -t "$TMUX_PANE" @agent_msg 2>/dev/null ;;
esac
exit 0
