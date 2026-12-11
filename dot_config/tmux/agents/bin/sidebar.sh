#!/usr/bin/env bash
# Left sidebar listing every Claude Code / Codex / Antigravity / OpenCode pane across all tmux sessions,
# ordered by who needs you: waiting > done > working > idle.
# Pane state comes from hook.sh; colors come from conf/colors.conf via tmux.
#
# Keys:  j/k or arrows  move      Enter  jump to pane (sidebar follows)
#        1-9            jump to visible row      n      jump to next pane needing you
#        Esc/Tab        back to previous pane     q  close sidebar

SELF=$TMUX_PANE
AGENTS_DIR=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)
MARKER="tmux/agents/bin/hook.sh"   # every hook command we install contains this
sel_id=""      # pane id of the selected row, kept stable across refreshes
scroll_top=0   # index of the first agent row shown; render() keeps the selection in view
VIS_TOP=0 VIS_END=0   # visible row range from the last render, for the 1-9 keys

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
C_GREEN=$(theme_color thm_green  '#c3e88d')
C_CYAN=$(theme_color thm_cyan    '#86e1fc')
C_ORANGE=$(theme_color thm_orange '#ff9e64')
E=$'\e' K=$'\e[K' NL=$'\n'   # escape, erase to end of line, newline

# Activity logs written by hook.sh, one per pane. Keep in sync with hook.sh.
sock=${TMUX%%,*}; sock=${sock##*/}
ACT_DIR=/tmp/tmux-agents-$UID-${sock:-default}

# wrap <text> <width> <max lines> [word|char] -> WRAPPED array. The last line ends in … if cut.
wrap() {
  local text=$1 w=$2 max=$3 mode=${4:-word} line
  WRAPPED=()
  (( w > 1 )) || return
  while [ -n "$text" ] && (( ${#WRAPPED[@]} < max )); do
    if (( ${#text} <= w )); then WRAPPED+=("$text"); break; fi
    if (( ${#WRAPPED[@]} == max - 1 )); then WRAPPED+=("${text:0:w-1}…"); break; fi
    line=${text:0:w}
    # break before the word that would be cut, unless it is the only word on the line
    if [[ $mode == word && ${text:w:1} != ' ' && $line == *' '* ]]; then line=${line% *}; fi
    WRAPPED+=("$line")
    text=${text:${#line}}; text=${text# }
  done
}

# pad <text> <width> -> REPLY: text padded with spaces to width characters.
# printf %-*s pads by bytes, which leaves lines with … or accents short.
pad() {
  local n=$(( $2 - ${#1} ))
  printf -v REPLY '%s%*s' "$1" $(( n > 0 ? n : 0 )) ""
}

# tool_color <tool> -> REPLY: the activity color for a tool name.
tool_color() {
  case $1 in
    Edit|MultiEdit|Write|NotebookEdit|apply_patch|edit_file|write_file|replace_file_content|multi_replace_file_content|write_to_file|edit|multiedit|write|patch) REPLY=$C_DONE ;;
    Bash|PowerShell|Monitor|shell|exec_command|run_command|bash)    REPLY=$C_GREEN ;;
    Read|Glob|Grep|LSP|read_file|view_file|view_file_outline|view_code_item|grep_search|find_by_name|list_dir|read|glob|grep|lsp|list) REPLY=$C_WORK ;;
    WebFetch|WebSearch|search_web|read_url_content|webfetch|websearch) REPLY=$C_CYAN ;;
    Agent|Task|Skill|invoke_subagent|define_subagent|run_workflow|task|skill|*:*) REPLY=$C_HEAD ;;   # *:* = MCP server:tool
    Task*|TodoWrite|todowrite|todoread)                        REPLY=$C_ORANGE ;;
    AskUserQuestion|EnterPlanMode|ExitPlanMode|ask_question|question) REPLY=$C_WAIT ;;
    *)                                                         REPLY=$DIM ;;
  esac
}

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
# agy_hooks_installed <installed file> <our hooks file>: agy puts named groups at top level,
# with flat event arrays (SessionStart/PreInvocation/Stop) or grouped matcher+hooks arrays (PostToolUse).
agy_hooks_installed() {
  [ -f "$1" ] || return 1
  if command -v jq >/dev/null; then
    jq -e --arg m "$MARKER" --slurpfile want "$2" '
      . as $in
      | [ $want[0] | to_entries[] | .key as $name
          | (($in[$name].enabled // true) == true)
            and ([ .value | keys[] as $ev
              | ($in[$name][$ev] // [])
              | any(.[]; ((.command // "") | contains($m)) or any(.hooks[]?; (.command // "") | contains($m)))
            ] | all)
        ] | all
    ' "$1" >/dev/null 2>&1
  else
    grep -q "$MARKER" "$1"
  fi
}
# agy_title_installed <installed settings file>: a custom title command is configured and enabled.
agy_title_installed() {
  [ -f "$1" ] || return 1
  if command -v jq >/dev/null; then
    jq -e '((.title.command // "") != "") and ((.title.enabled // true) == true)' "$1" >/dev/null 2>&1
  else
    grep -q "agy-title.sh" "$1"
  fi
}
# opencode_plugin_installed <installed plugin file>: our plugin file or symlink is present.
opencode_plugin_installed() {
  [ -f "$1" ] && grep -q "$MARKER" "$1"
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
  command -v agy >/dev/null && ! agy_hooks_installed ~/.gemini/config/hooks.json "$AGENTS_DIR/agy/hooks.json" &&
    notices+=("agy hooks not installed")
  command -v agy >/dev/null && ! agy_title_installed ~/.gemini/antigravity-cli/settings.json &&
    notices+=("agy title not installed")
  command -v opencode >/dev/null && ! opencode_plugin_installed ~/.config/opencode/plugins/tmux-agent-sidebar.js &&
    notices+=("opencode plugin not installed")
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
  ids=() states=() timestamps=() locations=() titles=() directories=() messages=() agents=()
  prompts=() prompt_srcs=() agent_titles=()
  # \x1f, not tab: tab is IFS whitespace, so read would collapse empty fields and shift the rest.
  local sep=$'\x1f'
  local format="#{pane_id}${sep}#{@agent_state}${sep}#{@agent_since}${sep}"
  format+="#{session_name}:#{window_index}${sep}#{pane_title}${sep}"
  format+="#{b:pane_current_path}${sep}#{@agent_msg}${sep}#{@agent_kind}${sep}"
  format+="#{@agent_prompt}${sep}#{@agent_prompt_src}${sep}#{@agent_title}"

  local pid state since loc title dir msg agent prompt psrc atitle
  while IFS="$sep" read -r pid state since loc title dir msg agent prompt psrc atitle; do
    ids+=("$pid")
    states+=("$state")
    timestamps+=("$since")
    locations+=("$loc")
    titles+=("$title")
    directories+=("$dir")
    messages+=("$msg")
    agents+=("$agent")
    prompts+=("$prompt")
    prompt_srcs+=("$psrc")
    agent_titles+=("$atitle")
  done < <(
    tmux list-panes -a -F "$format" 2>/dev/null |
      awk -F "$sep" -v sep="$sep" '$2 != "" {
        p = ($2 == "waiting") ? 0 : ($2 == "done") ? 1 : ($2 == "working") ? 2 : 3
        print p sep $0 }' |
      sort -t "$sep" -k1,1n -k4,4n | cut -d "$sep" -f2-
  )
}

jump() {
  local target=$1
  [ -n "$target" ] || return
  sel_id=$target
  local here there width
  here=$(tmux display -p -t "$SELF" '#{session_id}:#{window_id}')
  there=$(tmux display -p -t "$target" '#{session_id}:#{window_id}')
  tmux switch-client -t "$target" 2>/dev/null
  if [ "$here" != "$there" ]; then
    # Carry the sidebar along so it stays open in the window you land in.
    width=$(tmux show -gv @agent_sidebar_width 2>/dev/null); width=${width:-64}   # set in tmux.conf
    tmux join-pane -d -hbf -l "$width" -s "$SELF" -t "$target"
  fi
  tmux select-window -t "$target" \; select-pane -t "$target"
}

# activity_box <top line> <height> <cols> <pane index>: append the selected pane's
# recent tool calls, newest first, to $out as a box filling lines top..top+height-1.
activity_box() {
  local top=$1 h=$2 cols=$3 idx=$4 iw=$(( $3 - 4 )) body=$(( $2 - 2 ))
  local pid=${ids[idx]} title=" Activity ${locations[idx]} " fill="" bottom="" i
  for ((i=0; i < cols - 3 - ${#title}; i++)); do fill+="─"; done
  for ((i=0; i < cols - 2; i++)); do bottom+="─"; done

  local rows=() entries=()
  [ -f "$ACT_DIR/${pid#%}.log" ] && mapfile -t entries <"$ACT_DIR/${pid#%}.log"
  for ((i=${#entries[@]} - 1; i >= 0 && ${#rows[@]} < body; i--)); do
    local e=${entries[i]} ts tool label
    ts=${e%%$'\x1f'*}; e=${e#*$'\x1f'}; tool=${e%%$'\x1f'*}; label=${e#*$'\x1f'}
    [ "$label" = "$e" ] && label=""   # no label field
    tool=${tool:0:iw-6}
    tool_color "$tool"
    rows+=("${DIM}${ts}${R}$(printf '%*s' $(( iw - ${#ts} - ${#tool} )) "")${REPLY}${tool}${R}")   # tool right-aligned
    if [ -n "$label" ]; then
      wrap "$label" $(( iw - 2 )) 2 char
      local wl
      for wl in "${WRAPPED[@]}"; do
        (( ${#rows[@]} < body )) || break
        pad "$wl" $(( iw - 2 ))
        rows+=("${DIM}  ${REPLY}${R}")
      done
    fi
  done
  pad " no activity yet" "$iw"
  (( ${#entries[@]} )) || rows+=("${DIM}${REPLY}${R}")

  out+="${E}[${top};1H"
  out+="${DIM}╭─${R}${C_HEAD}${B}${title}${R}${DIM}${fill}╮${R}${K}${NL}"
  for ((i=0; i<body; i++)); do
    pad "" "$iw"
    local row=${rows[i]:-$REPLY}
    out+="${DIM}│${R} ${row} ${DIM}│${R}${K}${NL}"
  done
  out+="${DIM}╰${bottom}╯${R}${K}${NL}"
}

render() {
  local cols lines n=${#ids[@]} i=0 j out="" sel_idx=0
  cols=$(tput cols) lines=$(tput lines)
  local w=$((cols - 2)) rule=""
  for ((i=0; i<w; i++)); do rule+="─"; done
  local nwait=0 ndone=0 s
  for s in "${states[@]}"; do
    case $s in waiting) ((nwait++));; done) ((ndone++));; esac
  done

  # keep the selection on the same pane; fall back to the top row
  for ((i=0; i<n; i++)); do [ "${ids[i]}" = "$sel_id" ] && sel_idx=$i; done
  sel_id=${ids[sel_idx]:-}

  # The activity box takes the bottom 2/5 when there is an agent and room for it.
  local act_h=0
  (( n > 0 && lines >= 18 )) && act_h=$(( lines * 2 / 5 ))
  local list_end=$(( lines - 1 - act_h ))   # last screen line the agent list may use

  out+="${E}[H${C_HEAD}${B} Agents${R} ${C_WAIT}${nwait} need you${R}${DIM} · ${R}${C_DONE}${ndone} done${R}${K}${NL}"
  out+="${DIM}${rule}${R}${K}${NL}"

  if (( n == 0 )); then
    out+="${DIM} no agent sessions${R}${K}${NL}"
  fi

  local used=2 note
  for note in "${notices[@]}"; do
    out+="${C_DONE} ⚠ ${note:0:w-3}${R}${K}${NL}"
    ((used++))
  done
  (( ${#notices[@]} )) && { out+="${K}${NL}"; ((used++)); }
  # Build every row first (head line + body lines) so we can pick a scroll window.
  # The row number is added at draw time because it depends on the scroll offset.
  local heads=() hcolors=() body=() bstart=() blen=()
  for ((i=0; i<n; i++)); do
    local state=${states[i]} since=${timestamps[i]} loc=${locations[i]}
    local title=${titles[i]} dir=${directories[i]} msg=${messages[i]} agent=${agents[i]}
    local prompt=${prompts[i]} psrc=${prompt_srcs[i]} atitle=${agent_titles[i]}
    local color label
    case $state in
      waiting) color=$C_WAIT label="needs you" ;;
      done)    color=$C_DONE label="your turn" ;;
      working) color=$C_WORK label="working" ;;
      *)       color=$C_IDLE label="idle" ;;
    esac
    case $agent in
      codex|opencode) ;; # Keep Codex/OpenCode's terminal title.
      agy)   title=$atitle ;; # Set by agy-title.sh from conversation_title; empty falls back to directory.
      claude)
        # Claude uses "<glyph> <topic>"; ignore ordinary shell pane titles.
        if (( $(printf "%d" "'${title:0:1}") < 128 )); then
          title=""
        else
          title=${title#* }
        fi
        ;;
      *) title="" ;;
    esac
    local l1 l2 tag
    case $agent in
      claude)   tag="Claude" ;;
      codex)    tag="Codex" ;;
      agy)      tag="Agy" ;;
      opencode) tag="OpenCode" ;;
      *)        tag=${agent:-Agent} ;;
    esac
    l1=$(printf '%s %s' "$loc" "${title:-$dir}")
    l2=$(printf '   %s · %s' "$label" "$(ago "$since")")
    [[ $state == waiting || $state == done ]] && [ -n "$msg" ] && l2+=" · $msg"
    l1=${l1:0:w-4}   # leaves room for "<num> " prepended at draw time
    pad "$l1" $((w-4))
    heads+=("$REPLY") hcolors+=("$color")

    bstart+=(${#body[@]})
    body+=("${color}${l2:0:w}${R}")
    body+=("${DIM}   ${tag}${R}")
    # Last prompt, or the agent's reply (▷) once it stops: up to 3 wrapped lines.
    if [ -n "$prompt" ]; then
      wrap "$prompt" $((w-3)) 3
      for ((j=0; j<${#WRAPPED[@]}; j++)); do
        if [ "$psrc" = response ] && (( j == 0 )); then
          body+=(" ${C_HEAD}${B}▷${R} ${WRAPPED[j]}")
        else
          body+=("   ${WRAPPED[j]}")
        fi
      done
    fi
    blen+=($(( ${#body[@]} - bstart[i] + 1 )))   # +1 for the head line
  done

  # fit <top> -> FIT_END: first row index past the window starting at <top>.
  # Reserves a line for "↑ above" when top > 0 and for "↓ below" when rows remain.
  local avail=$(( list_end - used ))
  fit() {
    local t=$1 budget=$avail k u
    (( t > 0 )) && ((budget--))
    local pass
    for pass in 0 1; do
      u=0
      for ((k=t; k<n; k++)); do
        (( u + blen[k] <= budget )) || break
        ((u += blen[k]))
      done
      (( k >= n || pass == 1 )) && break
      ((budget--))   # rows remain: make room for "↓ below" and refit
    done
    (( k == t && t < n )) && k=$((t+1))   # always show at least one (clipped) row
    FIT_END=$k
  }

  # Scroll so the selected row is visible, without jumping when it already is.
  (( scroll_top > sel_idx )) && scroll_top=$sel_idx
  (( scroll_top >= n )) && scroll_top=$(( n > 0 ? n - 1 : 0 ))
  while (( n )); do fit "$scroll_top"; (( sel_idx < FIT_END )) && break; ((scroll_top++)); done
  # Fill empty space at the bottom (rows closed, or pane grew) by scrolling back up.
  while (( scroll_top > 0 && FIT_END == n )); do
    fit $(( scroll_top - 1 )); (( FIT_END == n )) || { fit "$scroll_top"; break; }
    ((scroll_top--))
  done

  local end=$FIT_END k clip=$list_end
  (( end < n )) && ((clip--))   # a clipped row must leave room for "↓ more"
  if (( scroll_top > 0 )); then
    out+="${DIM}   ↑ ${scroll_top} more${R}${K}${NL}"; ((used++))
  fi
  for ((i=scroll_top; i<end; i++)); do
    local num=" " hl=""
    (( i - scroll_top < 9 )) && num=$(( i - scroll_top + 1 ))
    (( i == sel_idx )) && hl=$REV
    out+="${hl}${hcolors[i]}●${R}${hl}${B} ${num} ${heads[i]}${R}${K}${NL}"; ((used++))
    for ((k=bstart[i]; k < bstart[i] + blen[i] - 1 && used < clip; k++)); do
      out+="${body[k]}${K}${NL}"; ((used++))
    done
  done
  (( end < n )) && out+="${DIM}   ↓ $(( n - end )) more${R}${K}${NL}"
  VIS_TOP=$scroll_top VIS_END=$end
  out+="${E}[J"
  (( act_h )) && activity_box $(( lines - act_h )) "$act_h" "$cols" "$sel_idx"
  out+="${E}[$((lines));1H${DIM} ⏎ jump  n next  q close${R}${K}"
  printf '%s' "$out"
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
    [1-9]) (( VIS_TOP + key - 1 < VIS_END )) && jump "${ids[VIS_TOP + key - 1]}" ;;   # numbers match the visible rows
    n) for i in "${!states[@]}"; do
         [[ ${states[i]} == waiting || ${states[i]} == done ]] && { jump "${ids[i]}"; break; }
       done ;;
    ESC|$'\t') tmux last-pane 2>/dev/null || tmux select-pane -R ;;
    q) exit 0 ;;
  esac
done
