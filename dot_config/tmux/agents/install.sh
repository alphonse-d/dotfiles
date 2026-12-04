#!/usr/bin/env bash
# Install the agent hooks that feed the tmux sidebar. Safe to rerun.
#
#   Claude Code: merges claude/hooks.json into ~/.claude/settings.json
#                (local plugin marketplaces are blocked by enterprise policy).
#   Codex:       merges codex/hooks.json into ~/.codex/hooks.json. Codex asks you
#                to trust changed hooks in /hooks.
#   Both keep any other hooks and settings already in those files.
#
# Our hooks are recognised by their command path (tmux/agents/bin/hook.sh), so
# reruns replace them instead of adding duplicates. Every edited file gets a
# timestamped .bak copy first.
set -eu

AGENTS_DIR=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
OURS_RE='tmux/(agents|claude)/(bin/)?hook\.sh'   # also matches the older paths
STAMP=$(date +%Y%m%d-%H%M%S)

say()  { printf '%s\n' "$*"; }
warn() { printf 'warning: %s\n' "$*" >&2; }
die()  { printf 'error: %s\n' "$*" >&2; exit 1; }

command -v jq   >/dev/null || die "jq is required to install the hooks"
command -v tmux >/dev/null || warn "tmux not found; the sidebar needs it"

# jq: remove our handlers from a hooks object, then drop emptied groups and events.
JQ_STRIP='def strip_ours($re):
  with_entries(.value |= (map(.hooks |= map(select((.command // "") | test($re) | not))
                              | select(.hooks | length > 0))))
  | with_entries(select(.value | length > 0));'

# replace_file <target> <new>: install <new> as <target> only if the content differs.
#   returns 0 = written, 1 = unchanged (and <new> is deleted either way).
#   An existing target is copied to <target>.bak-<timestamp> first, then overwritten
#   in place with cat so it keeps its permissions. A missing target is just created.
#   Exits the script if the backup or the write fails.
replace_file() {
  local note="nothing was changed"
  if [ -f "$1" ] && cmp -s "$1" "$2"; then rm -f "$2"; return 1; fi
  if [ -f "$1" ]; then
    cp -p "$1" "$1.bak-$STAMP" || { rm -f "$2"; die "could not back up $1 (nothing was changed)"; }
    say "  backup: $1.bak-$STAMP"
    note="if it was damaged, restore from $1.bak-$STAMP"
  fi
  cat "$2" > "$1" || { rm -f "$2"; die "could not write $1 ($note)"; }
  rm -f "$2"
}

# merge_hooks <installed file> <our hooks file>: rebuild only the "hooks" key of the
# installed file: drop our old entries, then append ours per event. Every other key
# and every other hook stays as it was. A missing installed file is treated as {}.
#   returns like replace_file. Exits the script if the installed file isn't valid JSON.
# Errors are handled explicitly: set -e does not apply inside a function called from "if".
merge_hooks() {
  local current=$1 tmp
  if [ -f "$1" ]; then
    jq empty "$1" 2>/dev/null || die "$1 is not valid JSON; fix it and rerun (nothing was changed)"
  else
    current=/dev/null   # jq -n below starts from {}
  fi
  tmp=$(mktemp) || die "mktemp failed"
  if ! jq --arg re "$OURS_RE" --slurpfile ours "$2" --slurpfile cur "$current" -n "$JQ_STRIP"'
      ($cur[0] // {})
      | .hooks = reduce ($ours[0].hooks | to_entries[]) as $e
          ((.hooks // {}) | strip_ours($re); .[$e.key] = ((.[$e.key] // []) + $e.value))' > "$tmp"; then
    rm -f "$tmp"; die "merging $2 into $1 failed (nothing was changed)"
  fi
  replace_file "$1" "$tmp"
}

install_claude() {
  command -v claude >/dev/null || { say "claude: not installed, skipping"; return; }
  local settings=~/.claude/settings.json
  mkdir -p ~/.claude
  if merge_hooks "$settings" "$AGENTS_DIR/claude/hooks.json"; then
    say "claude: merged sidebar hooks into $settings"
  else
    say "claude: hooks already up to date"
  fi
}

install_codex() {
  command -v codex >/dev/null || { say "codex: not installed, skipping"; return; }
  local hooks=~/.codex/hooks.json
  mkdir -p ~/.codex
  if merge_hooks "$hooks" "$AGENTS_DIR/codex/hooks.json"; then
    say "codex: merged sidebar hooks into $hooks"
    say "codex: open /hooks in Codex and trust the new or changed hooks"
  else
    say "codex: hooks already up to date"
  fi
}

install_claude
install_codex
say "done. Restart running Claude/Codex sessions; reload tmux with prefix R."
