#!/usr/bin/env bash
# Left sidebar listing every Claude Code / Codex pane across all tmux sessions,
# ordered by who needs you: waiting > done > working > idle.
# Pane state comes from hook.sh; colors come from conf/colors.conf via tmux.
#
# Keys:  j/k or arrows  move      Enter  jump to pane (sidebar follows)
#        1-9            jump      n      jump to next pane needing you
#        Esc/Tab        back to previous pane     q  close sidebar

SELF=$TMUX_PANE
AGENTS_DIR=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)
MARKER="tmux/agents/bin/hook.sh"   # every hook command we install contains this
sel_id=""      # pane id of the selected row, kept stable across refreshes

R=$'\e[0m' B=$'\e[1m' DIM=$'\e[2m' REV=$'\e[7m'

# Truecolor escape for a palette entry from conf/colors.conf (%hidden tmux vars),
# falling back to the built-in hex if tmux doesn't have it.
theme_color() { # $1 = thm_name, $2 = fallback #rrggbb
  local hex
  hex=$(tmux show-environment -gh "$1" 2>/dev/null) && hex=${hex#*=} || hex=$2
  [[ $hex =~ ^#[0-9a-fA-F]{6}$ ]] || hex=$2
  printf '\e[38;2;%d;%d;%dm' "0x${hex:1:2}" "0x${hex:3:2}" "0x${hex:5:2}"
}
C_WAIT=$(theme_color thm_red     '#ff757f')
C_DONE=$(theme_color thm_yellow  '#ffc777')
C_WORK=$(theme_color thm_blue    '#82aaff')
C_IDLE=$(theme_color thm_black4  '#444a73')
C_HEAD=$(theme_color thm_magenta '#c099ff')

# Setup problems shown under the header. Re-checked every 10s, not every frame.
notices=() notices_at=-100
# hooks_installed <installed file> <our hooks file>: every event we ship has one of our commands.
hooks_installed() {
  [ -f "$1" ] || return 1
  if command -v jq >/dev/null; then
    jq -e --arg m "$MARKER" --slurpfile want "$2" '
      . as $in | [ $want[0].hooks | keys[] as $ev
        | ($in.hooks[$ev] // []) | any(.[].hooks[]?; (.command // "") | contains($m)) ] | all
    ' "$1" >/dev/null 2>&1
  else
    grep -q "$MARKER" "$1"
  fi
}
check_notices() {
  (( SECONDS - notices_at < 10 )) && return
  notices_at=$SECONDS notices=()
  # hook.sh falls back to a grep parser without jq (hook stdout would reach the model, so nag here)
  command -v jq >/dev/null || notices+=("jq missing: hooks use grep")
  command -v claude >/dev/null && ! hooks_installed ~/.claude/settings.json "$AGENTS_DIR/claude/hooks.json" &&
    notices+=("claude hooks not installed")
  command -v codex >/dev/null && ! hooks_installed ~/.codex/hooks.json "$AGENTS_DIR/codex/hooks.json" &&
    notices+=("codex hooks not installed")
}

cleanup() { printf '\e[?25h'; }
trap cleanup EXIT
printf '\e[?25l'

ago() {
  local s=$(( $(date +%s) - ${1:-0} ))
  if   (( s < 60 ));   then echo "${s}s"
  elif (( s < 3600 )); then echo "$((s/60))m"
  else                      echo "$((s/3600))h"
  fi
}

load() {
  ids=() rows=()
  local line
  while IFS= read -r line; do
    ids+=("${line%%$'\t'*}")
    rows+=("$line")
  done < <(
    tmux list-panes -a -F '#{pane_id}	#{@agent_state}	#{@agent_since}	#{session_name}:#{window_index}	#{pane_title}	#{b:pane_current_path}	#{@agent_msg}	#{@agent_kind}' 2>/dev/null |
      awk -F'\t' '$2!="" {
        p = ($2=="waiting")?0:($2=="done")?1:($2=="working")?2:3
        print p "\t" $0 }' |
      sort -t$'\t' -k1,1n -k4,4n | cut -f2-
  )
}

jump() {
  local target=$1
  [ -n "$target" ] || return
  local here there
  here=$(tmux display -p -t "$SELF" '#{session_id}:#{window_id}')
  there=$(tmux display -p -t "$target" '#{session_id}:#{window_id}')
  tmux switch-client -t "$target" 2>/dev/null
  if [ "$here" != "$there" ]; then
    # Carry the sidebar along so it stays open in the window you land in.
    tmux join-pane -d -hbf -l 32 -s "$SELF" -t "$target"
  fi
  tmux select-window -t "$target" \; select-pane -t "$target"
}

render() {
  local cols lines n=${#rows[@]} i=0 out="" sel_idx=0
  cols=$(tput cols) lines=$(tput lines)
  local w=$((cols - 2)) rule=""
  for ((i=0; i<w; i++)); do rule+="─"; done
  local nwait=0 ndone=0
  for r in "${rows[@]}"; do
    case $(cut -f2 <<<"$r") in waiting) ((nwait++));; done) ((ndone++));; esac
  done

  # keep the selection on the same pane; fall back to the top row
  for ((i=0; i<n; i++)); do [ "${ids[i]}" = "$sel_id" ] && sel_idx=$i; done
  sel_id=${ids[sel_idx]:-}

  out+="\e[H${C_HEAD}${B} Agents${R} ${C_WAIT}${nwait} need you${R}${DIM} · ${R}${C_DONE}${ndone} done${R}\e[K\n"
  out+="${DIM}${rule}${R}\e[K\n"

  if (( n == 0 )); then
    out+="${DIM} no agent sessions${R}\e[K\n"
  fi

  local used=2 note
  for note in "${notices[@]}"; do
    out+="${C_DONE} ⚠ ${note:0:w-3}${R}\e[K\n"
    ((used++))
  done
  (( ${#notices[@]} )) && { out+="\e[K\n"; ((used++)); }
  for ((i=0; i<n && used+3<=lines; i++)); do
    IFS=$'\t' read -r pid state since loc title dir msg agent <<<"${rows[i]}"
    local color label
    case $state in
      waiting) color=$C_WAIT label="needs you" ;;
      done)    color=$C_DONE label="your turn" ;;
      working) color=$C_WORK label="working" ;;
      *)       color=$C_IDLE label="idle" ;;
    esac
    # Claude titles its pane "<glyph> <topic>"; anything else is a shell title, ignore it.
    if (( $(printf "%d" "'${title:0:1}") < 128 )); then title=""; else title=${title#* }; fi
    local num=" " hl=""
    (( i < 9 )) && num=$((i+1))
    (( i == sel_idx )) && hl=$REV
    local l1 l2
    local tag=""; [ "$agent" = codex ] && tag="[cx] "
    l1=$(printf '%s %s %s%s' "$num" "$loc" "$tag" "${title:-$dir}")
    l2=$(printf '   %s · %s' "$label" "$(ago "$since")")
    [ "$state" = waiting ] && [ -n "$msg" ] && l2+=" · $msg"
    l1=${l1:0:w-2}
    out+="${hl}${color}●${R}${hl}${B} $(printf '%-*s' $((w-2)) "$l1")${R}\e[K\n"
    out+="${color}${l2:0:w}${R}\e[K\n"
    out+="\e[K\n"
    ((used+=3))
  done
  out+="\e[J"
  out+="\e[$((lines));1H${DIM} ⏎ jump  n next  q close${R}\e[K"
  printf '%b' "$out"
  SEL_IDX=$sel_idx
}

move() { # $1 = +1 / -1
  local n=${#ids[@]}; (( n )) || return
  local i=$(( (SEL_IDX + $1 + n) % n ))
  sel_id=${ids[i]}
}

while :; do
  check_notices
  load
  render
  key=""
  IFS= read -rsn1 -t 1 key || { [ -z "$key" ] && continue; }
  if [ "$key" = $'\e' ]; then
    IFS= read -rsn2 -t 0.01 rest
    case $rest in
      '[A') key=k ;; '[B') key=j ;; '') key=ESC ;; *) key="" ;;
    esac
  fi
  case $key in
    j) move 1 ;;
    k) move -1 ;;
    ""|$'\n') jump "$sel_id" ;;   # Enter
    [1-9]) jump "${ids[key-1]}" ;;
    n) for i in "${!rows[@]}"; do
         [[ $(cut -f2 <<<"${rows[i]}") == waiting || $(cut -f2 <<<"${rows[i]}") == done ]] && { jump "${ids[i]}"; break; }
       done ;;
    ESC|$'\t') tmux last-pane 2>/dev/null || tmux select-pane -R ;;
    q) exit 0 ;;
  esac
done
