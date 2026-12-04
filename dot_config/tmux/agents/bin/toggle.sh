#!/usr/bin/env bash
# Toggle the agent sidebar in the current window.
# There is at most one sidebar: if it is open in another window it is moved here.
# In this window, prefix+e focuses the sidebar, or closes it if it already has focus.

dir=$(dirname "$(readlink -f "$0")")
read -r here active <<<"$(tmux display -p '#{window_id} #{pane_id}')"
width=$(tmux show -gv @agent_sidebar_width 2>/dev/null); width=${width:-64}   # set in tmux.conf

existing=$(tmux list-panes -a -F '#{pane_id} #{window_id} #{@agent_sidebar}' | awk '$3==1 {print $1, $2; exit}')
read -r sb_pane sb_win <<<"$existing"

if [ -n "$sb_pane" ] && [ "$sb_win" = "$here" ]; then
  if [ "$sb_pane" = "$active" ]; then
    tmux kill-pane -t "$sb_pane"
  else
    tmux select-pane -t "$sb_pane"
  fi
elif [ -n "$sb_pane" ]; then
  tmux join-pane -hbf -l "$width" -s "$sb_pane" -t "$here"
else
  pane=$(tmux split-window -hbf -l "$width" -P -F '#{pane_id}' "bash '$dir/sidebar.sh'")
  tmux set -p -t "$pane" @agent_sidebar 1
fi
