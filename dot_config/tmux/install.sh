#!/usr/bin/env bash
# Set up tmux from this folder on a new machine. Safe to rerun.
#   1. link ~/.config/tmux -> this folder (tmux 3.1+ reads ~/.config/tmux/tmux.conf)
#   2. install the agent sidebar hooks (agents/install.sh)
set -eu

SRC=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
DEST=${XDG_CONFIG_HOME:-$HOME/.config}/tmux

if [ -L "$DEST" ]; then
  if [ "$(readlink -f "$DEST")" != "$SRC" ]; then
    ln -sfn "$SRC" "$DEST"
    echo "tmux: relinked $DEST -> $SRC"
  fi
elif [ -e "$DEST" ]; then
  echo "error: $DEST exists and is not a symlink; move it aside and rerun" >&2
  exit 1
else
  mkdir -p "$(dirname "$DEST")"
  ln -s "$SRC" "$DEST"
  echo "tmux: linked $DEST -> $SRC"
fi

# tmux prefers ~/.tmux.conf over the XDG path, which would hide this config.
if [ -e ~/.tmux.conf ]; then
  echo "warning: ~/.tmux.conf exists and takes precedence over $DEST/tmux.conf" >&2
fi

bash "$SRC/agents/install.sh"
