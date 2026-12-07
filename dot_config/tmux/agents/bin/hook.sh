#!/usr/bin/env bash
# Agent hook (Claude Code, Codex, Antigravity, OpenCode) -> tags the tmux pane running the agent with its state.
# The sidebar (sidebar.sh) reads these pane options.
#
#   @agent_state       waiting | done | working | idle
#   @agent_since       epoch seconds the state was entered
#   @agent_msg         short reason (e.g. the permission prompt text)
#   @agent_kind        claude | codex | agy | opencode
#   @agent_prompt      your last prompt, or the start of the agent's last reply (one line)
#   @agent_prompt_src  user | response
#   @agent_title       agy conversation title (set/cleared by agy-title.sh)
#
# Every tool call is also appended to an activity log, one file per pane (see ACT_LOG):
#   HH:MM <US> tool <US> label        (<US> = \x1f)
#
# Usage: hook.sh <event> <agent>
#   Claude:   claude/hooks.json (merged into ~/.claude/settings.json)
#   Codex:    codex/hooks.json  (merged into ~/.codex/hooks.json)
#   Agy:      agy/hooks.json    (merged into ~/.gemini/config/hooks.json)
#   OpenCode: opencode/tmux-agent-sidebar.js (symlinked into ~/.config/opencode/plugins/)
#   All are installed by ../install.sh; see ../README.md.
# Must stay fast, print nothing for Claude/Codex (stdout can reach the model),
# print valid JSON for agy, and never fail the session.

shopt -s extglob

case ${2:-} in
  claude|codex|agy|opencode) AGENT=$2 ;;
  *)                         AGENT=${2:-unknown} ;;
esac

reply_and_exit() {
  # agy expects a JSON object on stdout; Claude/Codex treat stdout as context.
  if [ "$AGENT" = agy ]; then
    case ${1:-} in
      Stop) printf '{"decision":"allow"}\n' ;;
      *)    printf '{}\n' ;;
    esac
  fi
  exit 0
}

input=$(cat 2>/dev/null)
[ -n "$TMUX_PANE" ] || reply_and_exit "${1:-}"
command -v tmux >/dev/null || reply_and_exit "${1:-}"

[ -n "$AGENT_HOOK_LOG" ] && echo "$(date +%T) $AGENT $1 $TMUX_PANE" >>"$AGENT_HOOK_LOG"

# Keep in sync with sidebar.sh. Pane ids are per tmux server, so the socket name is part of the path.
sock=${TMUX%%,*}; sock=${sock##*/}
ACT_DIR=/tmp/tmux-agents-$UID-${sock:-default}
ACT_LOG=$ACT_DIR/${TMUX_PANE#%}.log

# set_state <state> <msg> [reset]: mark the pane's state. @agent_since is when the pane
# entered the state, so it only moves on a real transition (or with reset), not on every
# tool call within the same "working" state.
set_state() {
  local state=$1 msg=$2 reset=${3:-} since prev
  if [ -z "$reset" ]; then
    prev=$(tmux show -p -t "$TMUX_PANE" -v @agent_state 2>/dev/null)
    [ "$prev" = "$state" ] && since=$(tmux show -p -t "$TMUX_PANE" -v @agent_since 2>/dev/null)
  fi
  [ -n "$since" ] || since=$(date +%s)
  tmux set -p -t "$TMUX_PANE" @agent_kind "$AGENT" \; \
       set -p -t "$TMUX_PANE" @agent_state "$state" \; \
       set -p -t "$TMUX_PANE" @agent_since "$since" \; \
       set -p -t "$TMUX_PANE" @agent_msg "$msg" 2>/dev/null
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

# set_reply <text>: strip common inline markdown and store as the agent's last reply.
set_reply() {
  local reply=${1//'**'/}
  set_prompt "${reply//'`'/}" response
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
(.tool_name // .toolCall.name // "" | tostring) as $t
| ((.tool_input // .toolCall.args) | if type == "object" then . else {} end) as $i
| ($t | sub("^mcp__"; "") | sub("__"; ":")) + "\u001f" + (
    if   $t | test("^(Read|Edit|MultiEdit|Write|read|edit|multiedit|write)$") then ($i.file_path // $i.filePath) | base
    elif $t | test("^(read_file|edit_file|write_file)$") then $i.Path | base
    elif $t | test("^(view_file|view_file_outline)$") then $i.AbsolutePath | base
    elif $t | test("^(replace_file_content|multi_replace_file_content|write_to_file)$") then $i.TargetFile | base
    elif $t == "NotebookEdit"    then $i.notebook_path | base
    elif $t == "WebFetch" or $t == "webfetch" then $i.url | s | sub("^https?://"; "")
    elif $t == "read_url_content" then $i.Url | s | sub("^https?://"; "")
    elif $t == "TaskUpdate"      then "\($i.status | s) #\($i.taskId | s)"
    elif $t == "TodoWrite" or $t == "todowrite" then "\($i.todos | length) todos"
    elif $t == "AskUserQuestion" or $t == "ask_question" then $i.questions[0].question | s
    elif $t == "question"        then ($i.questions[0].question // $i.header // "") | s
    elif $t == "Agent" or $t == "Task" or $t == "task" then $i.description | s
    elif $t == "invoke_subagent" then $i.Role | s
    else
      ([$i.command, $i.input, $i.patch] | map(s) | map(select(test("\\*\\*\\* (Add|Update|Delete) File: ")))) as $p
      | if ($p | length) > 0 then $p[0] | patch_files    # Codex apply_patch
        else first(($i.command | cmd), ($i.cmd | cmd), ($i.CommandLine | cmd),
                   ($i.file_path, $i.filePath, $i.path, $i.Path, $i.AbsolutePath, $i.TargetFile,
                    $i.DirectoryPath, $i.SearchDirectory,
                    $i.pattern, $i.Pattern, $i.query, $i.Query, $i.url, $i.Url,
                    $i.description, $i.Description,
                    $i.subject, $i.skill, $i.message, $i.prompt, $i.name, $i.Name | s)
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

case "$1" in
  SessionStart)
    set_state idle ""
    # A new session or /clear starts fresh; resume and compact keep the prompt and activity.
    case $(field source) in
      ""|startup|clear) clear_prompt; rm -f "$ACT_LOG" ;;
    esac ;;
  UserPromptSubmit)
    set_state working "" reset
    prompt=$(field prompt)
    # Text the harness injects is not something you typed.
    [[ $prompt == *'<system-reminder>'* || $prompt == *'<task-'* ]] || set_prompt "$prompt" user ;;
  PreInvocation)
    set_state working ""
    set_prompt "$(field lastUserInput)" user ;;
  # PostToolUseFailure: Claude reports failed tool calls separately; log them the same way.
  PostToolUse|PostToolUseFailure) set_state working ""; log_activity ;;   # also clears "waiting" after an approval/answer
  PreToolUse)       set_state waiting "$(field tool_name)" ;;  # matcher limits this to questions/plan approval
  Notification)
    type=$(field notification_type)
    # claude/hooks.json limits this with a matcher; keep the guard for older installs.
    # idle_prompt fires ~60s after Stop; the pane is already "done", don't flip it to waiting.
    [ "$type" = "idle_prompt" ] && reply_and_exit "$1"
    set_state waiting "$(field message | sed "s/^Claude needs your permission to use /approve /")" ;;
  PermissionRequest) set_state waiting "approve $(field tool_name)" ;;   # Claude/Codex approval prompt (fires at once)
  Stop)
    case $AGENT in
      agy)
        case $(field terminationReason) in
          USER_CANCELED) set_state done "interrupted" ;;
          ERROR)
            err=$(field error)
            oneline "$err" 80
            set_state done "${REPLY:-error}" ;;
          *)
            set_state done ""
            tpath=$(field transcriptPath)
            if [ -r "$tpath" ] && command -v jq >/dev/null; then
              reply=$(tail -n 20 "$tpath" 2>/dev/null | jq -rs '[.[] | select(.type == "PLANNER_RESPONSE" and (.content // "") != "")] | last | .content // empty' 2>/dev/null)
              set_reply "$reply"
            fi ;;
        esac ;;
      claude|codex|opencode)
        # Only the OpenCode bridge sends .error here; Claude uses StopFailure. Codex fires no Stop
        # on an API error, so its pane stays "working" until the next prompt.
        err=$(field error)
        if [ -n "$err" ]; then
          oneline "$err" 80
          set_state done "$REPLY"
        else
          set_state done ""
          set_reply "$(field last_assistant_message)"
        fi ;;
      *)
        set_state done "" ;;
    esac ;;
  StopFailure)      # Claude: the turn ended on an API error (rate limit, overload, auth); Stop does not fire
    err=$(field last_assistant_message)
    oneline "${err:-$(field error)}" 80
    set_state done "${REPLY:-error}" ;;
  Interrupt)        set_state done "interrupted" ;;                     # Claude/Codex/OpenCode: you pressed Esc
  # agy has no SessionEnd hook yet (https://github.com/google-antigravity/antigravity-cli/issues/1829);
  # add SessionEnd to agy/hooks.json and rerun install.sh once available.
  SessionEnd)
    tmux set -pu -t "$TMUX_PANE" @agent_kind \; \
         set -pu -t "$TMUX_PANE" @agent_state \; \
         set -pu -t "$TMUX_PANE" @agent_since \; \
         set -pu -t "$TMUX_PANE" @agent_msg \; \
         set -pu -t "$TMUX_PANE" @agent_title 2>/dev/null
    clear_prompt
    rm -f "$ACT_LOG" ;;
esac
reply_and_exit "$1"
