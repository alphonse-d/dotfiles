#!/usr/bin/env bash
# Antigravity (agy) window title script (configured in ~/.gemini/antigravity-cli/settings.json).
# Receives JSON on stdin, stores conversation_title on @agent_title for sidebar.sh,
# and prints a single-line title on stdout for agy's terminal window title.
shopt -s extglob

input=$(cat 2>/dev/null)

if command -v jq >/dev/null; then
  field() { printf '%s' "$input" | jq -r --arg k "$1" '.[$k] // empty | tostring' 2>/dev/null; }
else
  field() {
    printf '%s' "$input" | grep -o "\"$1\" *: *\"[^\"]*\"" | head -1 | sed 's/.*: *"\(.*\)"/\1/'
  }
fi

# oneline <text> <max chars> -> REPLY: a single line with single spaces, cut with … if longer.
oneline() {
  local s=${1//[$'\n\r\t\x1f']/ }
  s=${s//+( )/ }; s=${s# }; s=${s% }
  (( ${#s} > $2 )) && s="${s:0:$2}…"
  REPLY=$s
}

oneline "$(field conversation_title)" 200
title=$REPLY

if [ -n "$TMUX_PANE" ] && command -v tmux >/dev/null; then
  if [ -n "$title" ]; then
    tmux_title=$title
    [[ $tmux_title == *';' ]] && tmux_title+=' '   # tmux would treat a trailing ; as a command separator
    tmux set -p -t "$TMUX_PANE" @agent_title "$tmux_title" 2>/dev/null
  else
    tmux set -pu -t "$TMUX_PANE" @agent_title 2>/dev/null
  fi
fi

if [ -n "$title" ]; then
  printf '%s\n' "$title"
else
  cwd=$(field cwd)
  if [ -n "$cwd" ]; then
    base=${cwd##*/}
    printf '%s\n' "${base:-$cwd}"
  fi
fi
exit 0
