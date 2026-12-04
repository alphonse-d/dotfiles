#!/usr/bin/env bash
# Toggle the agent sidebar in the current window.
# There is at most one sidebar: if it is open in another window it is moved here.

dir=$(dirname "$(readlink -f "$0")")
here=$(tmux display -p '#{window_id}')

existing=$(tmux list-panes -a -F '#{pane_id} #{window_id} #{@agent_sidebar}' | awk '$3==1 {print $1, $2; exit}')
read -r sb_pane sb_win <<<"$existing"

if [ -n "$sb_pane" ] && [ "$sb_win" = "$here" ]; then
  tmux kill-pane -t "$sb_pane"
elif [ -n "$sb_pane" ]; then
  tmux join-pane -hbf -l 32 -s "$sb_pane" -t "$here"
else
  pane=$(tmux split-window -hbf -l 32 -P -F '#{pane_id}' "bash '$dir/sidebar.sh'")
  tmux set -p -t "$pane" @agent_sidebar 1
fi
