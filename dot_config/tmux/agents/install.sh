#!/usr/bin/env bash
# Install the agent hooks that feed the tmux sidebar. Safe to rerun.
#
#   Claude Code: merges claude/hooks.json into ~/.claude/settings.json
#                (local plugin marketplaces are blocked by enterprise policy).
#   Codex:       merges codex/hooks.json into ~/.codex/hooks.json. Codex asks you
#                to trust changed hooks in /hooks.
#   Antigravity: merges agy/hooks.json into ~/.gemini/config/hooks.json, and
#                agy/settings.json (.title) into ~/.gemini/antigravity-cli/settings.json.
#   OpenCode:    symlinks opencode/tmux-agent-sidebar.js into ~/.config/opencode/plugins/tmux-agent-sidebar.js.
#   All keep any other hooks, plugins, and settings already in those files.
#
# Our hooks are recognised by their command path (tmux/agents/bin/hook.sh), so
# reruns replace them instead of adding duplicates. Every edited file gets a
# timestamped .bak copy first.
set -eu

AGENTS_DIR=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
OURS_RE='tmux/(agents|claude)/(bin/)?hook\.sh'   # also matches the older paths
TITLE_RE='tmux/agents/bin/agy-title\.sh'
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

# merge_agy_hooks <installed file> <our hooks file>: agy puts named hook groups at top level,
# with either flat handler arrays or grouped matcher+hooks arrays per event.
merge_agy_hooks() {
  local current=$1 tmp
  if [ -f "$1" ]; then
    jq empty "$1" 2>/dev/null || die "$1 is not valid JSON; fix it and rerun (nothing was changed)"
  else
    current=/dev/null   # jq -n below starts from {}
  fi
  tmp=$(mktemp) || die "mktemp failed"
  if ! jq --arg re "$OURS_RE" --slurpfile ours "$2" --slurpfile cur "$current" -n '
      def strip_event($re):
        map(
          if has("hooks") then
            .hooks |= map(select((.command // "") | test($re) | not))
            | select(.hooks | length > 0)
          else
            select((.command // "") | test($re) | not)
          end
        );
      def strip_group($re):
        with_entries(
          if .key == "enabled" then .
          elif (.value | type) == "array" then .value |= strip_event($re) | select(.value | length > 0)
          else .
          end
        );
      ($cur[0] // {})
      | with_entries(
          .value |= strip_group($re)
          | select((.value | keys - ["enabled"]) | length > 0)
        )
      + $ours[0]' > "$tmp"; then
    rm -f "$tmp"; die "merging $2 into $1 failed (nothing was changed)"
  fi
  replace_file "$1" "$tmp"
}

# merge_agy_settings <installed file> <our settings file>: set .title unless the user
# already configured a different title command. Returns 0=written, 1=unchanged, 2=skipped.
merge_agy_settings() {
  local current=$1 tmp
  if [ -f "$1" ]; then
    jq empty "$1" 2>/dev/null || die "$1 is not valid JSON; fix it and rerun (nothing was changed)"
    if ! jq -e --arg re "$TITLE_RE" '(.title == null) or ((.title.command // "") | test($re))' "$1" >/dev/null 2>&1; then
      warn "agy: $1 already has a custom title command; skipping"
      return 2
    fi
  else
    current=/dev/null
  fi
  tmp=$(mktemp) || die "mktemp failed"
  if ! jq --slurpfile ours "$2" --slurpfile cur "$current" -n '
      ($cur[0] // {}) + {title: $ours[0].title}' > "$tmp"; then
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

install_agy() {
  command -v agy >/dev/null || { say "agy: not installed, skipping"; return; }
  local hooks=~/.gemini/config/hooks.json
  mkdir -p ~/.gemini/config
  if merge_agy_hooks "$hooks" "$AGENTS_DIR/agy/hooks.json"; then
    say "agy: merged sidebar hooks into $hooks"
  else
    say "agy: hooks already up to date"
  fi
  local settings=~/.gemini/antigravity-cli/settings.json rc=0
  mkdir -p ~/.gemini/antigravity-cli
  merge_agy_settings "$settings" "$AGENTS_DIR/agy/settings.json" || rc=$?
  case $rc in
    0) say "agy: configured window title in $settings" ;;
    1) say "agy: title already up to date" ;;
    2) ;;
  esac
}

install_opencode() {
  command -v opencode >/dev/null || { say "opencode: not installed, skipping"; return; }
  local src=$AGENTS_DIR/opencode/tmux-agent-sidebar.js
  local dst=~/.config/opencode/plugins/tmux-agent-sidebar.js
  mkdir -p ~/.config/opencode/plugins
  if [ -L "$dst" ] && [ "$(readlink -f "$dst")" = "$(readlink -f "$src")" ]; then
    say "opencode: plugin already up to date"
    return
  fi
  if [ -e "$dst" ] || [ -L "$dst" ]; then
    cp -pL "$dst" "$dst.bak-$STAMP" 2>/dev/null || true
    [ -e "$dst.bak-$STAMP" ] && say "  backup: $dst.bak-$STAMP"
    rm -f "$dst"
  fi
  ln -s "$src" "$dst"
  say "opencode: linked sidebar plugin into $dst"
}

install_claude
install_codex
install_agy
install_opencode
say "done. Restart running Claude/Codex/agy/OpenCode sessions; reload tmux with prefix R."
