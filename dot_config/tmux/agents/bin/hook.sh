#!/usr/bin/env bash
# Agent hook (Claude Code, Codex) -> tags the tmux pane running the agent with its state.
# The sidebar (sidebar.sh) reads these pane options.
#
#   @agent_state       waiting | done | working | idle
#   @agent_since       epoch seconds the state was entered
#   @agent_msg         short reason (e.g. the permission prompt text)
#   @agent_kind        claude | codex
#   @agent_prompt      your last prompt, or the start of the agent's last reply (one line)
#   @agent_prompt_src  user | response
#
# Every tool call is also appended to an activity log, one file per pane (see ACT_LOG):
#   HH:MM <US> tool <US> label        (<US> = \x1f)
#
# Usage: hook.sh <event> [agent]
#   Claude: claude/hooks.json (merged into ~/.claude/settings.json)   Codex: codex/hooks.json (merged into ~/.codex/hooks.json)
#   Both are installed by ../install.sh; see ../README.md.
# Must stay fast, print nothing (stdout can reach the model), and never fail the session.

shopt -s extglob

input=$(cat 2>/dev/null)
[ -n "$TMUX_PANE" ] || exit 0
command -v tmux >/dev/null || exit 0

[ -n "$AGENT_HOOK_LOG" ] && echo "$(date +%T) ${2:-claude} $1 $TMUX_PANE" >>"$AGENT_HOOK_LOG"

# Keep in sync with sidebar.sh. Pane ids are per tmux server, so the socket name is part of the path.
sock=${TMUX%%,*}; sock=${sock##*/}
ACT_DIR=/tmp/tmux-agents-$UID-${sock:-default}
ACT_LOG=$ACT_DIR/${TMUX_PANE#%}.log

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

# oneline <text> <max chars> -> REPLY: a single line with single spaces, cut with … if longer.
oneline() {
  local s=${1//[$'\n\r\t\x1f']/ }
  s=${s//+( )/ }; s=${s# }; s=${s% }
  (( ${#s} > $2 )) && s="${s:0:$2}…"
  REPLY=$s
}

# set_prompt <text> <user|response>: an empty text keeps the previous one.
set_prompt() {
  oneline "$1" 300
  [ -n "$REPLY" ] || return
  [[ $REPLY == *';' ]] && REPLY+=' '   # tmux would treat a trailing ; as a command separator
  tmux set -p -t "$TMUX_PANE" @agent_prompt "$REPLY" \; \
       set -p -t "$TMUX_PANE" @agent_prompt_src "$2" 2>/dev/null
}

clear_prompt() {
  tmux set -pu -t "$TMUX_PANE" @agent_prompt \; \
       set -pu -t "$TMUX_PANE" @agent_prompt_src 2>/dev/null
}

# jq: "<tool><US><label>" for a PostToolUse payload. Labels follow tmux-agent-sidebar:
# file tools show the file name, shell tools the command, web tools the URL or query.
ACT_JQ='
def s: if type == "string" then . elif type == "array" then map(tostring) | join(" ") else "" end;
def base: s | sub(".*/"; "");
def cmd: if type == "array" and length >= 3 and (.[1] | tostring | test("^-l?c$")) then .[-1] | s else s end;
def patch_files: [scan("\\*\\*\\* (?:Add|Update|Delete) File: ([^\n]+)") | .[0] | sub(".*/"; "")] | join(", ");
(.tool_name // "" | tostring) as $t
| (.tool_input | if type == "object" then . else {} end) as $i
| ($t | sub("^mcp__"; "") | sub("__"; ":")) + "\u001f" + (
    if   $t | test("^(Read|Edit|MultiEdit|Write)$") then $i.file_path | base
    elif $t == "NotebookEdit"    then $i.notebook_path | base
    elif $t == "WebFetch"        then $i.url | s | sub("^https?://"; "")
    elif $t == "TaskUpdate"      then "\($i.status | s) #\($i.taskId | s)"
    elif $t == "TodoWrite"       then "\($i.todos | length) todos"
    elif $t == "AskUserQuestion" then $i.questions[0].question | s
    elif $t == "Agent" or $t == "Task" then $i.description | s
    else
      ([$i.command, $i.input, $i.patch] | map(s) | map(select(test("\\*\\*\\* (Add|Update|Delete) File: ")))) as $p
      | if ($p | length) > 0 then $p[0] | patch_files    # Codex apply_patch
        else first(($i.command | cmd), ($i.cmd | cmd),
                   ($i.file_path, $i.path, $i.pattern, $i.query, $i.url, $i.description,
                    $i.subject, $i.skill, $i.message, $i.prompt, $i.name | s)
                   | select(. != "")) // ""
        end
    end)'

log_activity() {
  command -v jq >/dev/null || return
  local entry ts
  entry=$(printf '%s' "$input" | jq -r "$ACT_JQ" 2>/dev/null) || return
  [ -n "${entry%%$'\x1f'*}" ] || return
  oneline "${entry#*$'\x1f'}" 200
  printf -v ts '%(%H:%M)T' -1
  mkdir -p -m 700 "$ACT_DIR" 2>/dev/null
  printf '%s\x1f%s\x1f%s\n' "$ts" "${entry%%$'\x1f'*}" "$REPLY" >>"$ACT_LOG" 2>/dev/null
  # Keep the newest 100 entries. Trimming now and then is enough and saves a tail per call.
  if (( RANDOM % 20 == 0 )); then
    tail -n 100 "$ACT_LOG" >"$ACT_LOG.$$" 2>/dev/null && mv -f "$ACT_LOG.$$" "$ACT_LOG"
  fi
}

AGENT=${2:-claude}

case "$1" in
  SessionStart)
    set_state idle ""
    # A new session or /clear starts fresh; resume and compact keep the prompt and activity.
    case $(field source) in
      ""|startup|clear) clear_prompt; rm -f "$ACT_LOG" ;;
    esac ;;
  UserPromptSubmit)
    set_state working ""
    prompt=$(field prompt)
    # Text the harness injects is not something you typed.
    [[ $prompt == *'<system-reminder>'* || $prompt == *'<task-'* ]] || set_prompt "$prompt" user ;;
  PostToolUse)      set_state working ""; log_activity ;;   # also clears "waiting" after an approval/answer
  PreToolUse)       set_state waiting "$(field tool_name)" ;;  # matcher limits this to questions/plan approval
  Notification)
    type=$(field notification_type)
    # idle_prompt fires ~60s after Stop; the pane is already "done", keep its timestamp.
    [ "$type" = "idle_prompt" ] && exit 0
    set_state waiting "$(field message | sed "s/^Claude needs your permission to use /approve /")" ;;
  PermissionRequest) set_state waiting "approve $(field tool_name)" ;;   # Codex approval prompt
  Stop)
    set_state done ""
    reply=$(field last_assistant_message)
    reply=${reply//'**'/}; reply=${reply//'`'/}   # drop markdown bold and code marks
    set_prompt "$reply" response ;;
  Interrupt)        set_state done "interrupted" ;;                     # Codex: you pressed Esc
  SessionEnd)
    tmux set -pu -t "$TMUX_PANE" @agent_kind \; \
         set -pu -t "$TMUX_PANE" @agent_state \; \
         set -pu -t "$TMUX_PANE" @agent_since \; \
         set -pu -t "$TMUX_PANE" @agent_msg 2>/dev/null
    clear_prompt
    rm -f "$ACT_LOG" ;;
esac
exit 0
