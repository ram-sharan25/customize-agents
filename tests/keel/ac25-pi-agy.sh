#!/bin/bash
# AC25: Pi and Antigravity.  AC7's steps (the row's status follows the hooks;
# Pi's extension and agy's hooks are the user's installed ones and reach the
# test Emacs through EMACS_SOCKET_NAME) and AC4's reattach (the pane's buffer
# killed answering "n", the sync re-adopts it, the screen is back and the agent
# answers a prompt).  Real conversations on the user's own account, started in
# $KEEL_PROJECT and ended by the clean-up.  Codex is checked only if installed.
# AC25_ONLY=pi|agy limits the run.
. "$(dirname "$0")/lib.sh"
export LC_ALL=C   # sed in pane_text reads panes with non-ASCII text as bytes
keel_begin AC25
softfail=; unchecked=
soft() { echo "AC25: FAIL($1) $2"; softfail="$softfail; $1: $2"; }

check_agent() { # NAME COMMAND
  local name=$1 cmd=$2 o b s
  new_shell "$KEEL_PROJECT" || { soft "$name" "no shell"; return; }
  o=$oid; b=$buf; s=$sid
  status() { row_field "$s" status; }
  atype() { row_field "$s" agent-type; }
  pane_run "$b" "$cmd"
  # A project not yet trusted asks first.  The script does not answer: trusting
  # a folder is the user's grant in the agent's own configuration.  It records
  # the agent as UNCHECKED; trust $KEEL_PROJECT once by hand in agy, rerun.
  # agy sends no hook before its first prompt, so its wait is the screen: the
  # trust prompt, or the input box's footer when the folder is already trusted.
  if [ "$name" = agy ]; then
    wait_for 'pane_text "$o" | grep -qiF "trust this folder" || pane_text "$o" | grep -qF "? for shortcuts"' 30
  else
    wait_for 'pane_text "$o" | grep -qi "trust this folder" || [ "$(atype)" = "$name" ]' 30
  fi
  if pane_text "$o" | grep -qi "trust this folder"; then
    echo "AC25 $name: UNCHECKED (it asks to trust $KEEL_PROJECT; trust it once by hand, then rerun)"
    unchecked="$unchecked $name"; return
  fi
  # AC7: the hooks reach the row: an agent type, then a status that follows the prompt.
  # Pi sends its first event on start.  agy sends none until the first prompt
  # (its SessionStart came only with a run), so it gets the prompt first and
  # the hooks are awaited after it.
  if [ "$name" = agy ]; then
    wait_for 'pane_text "$o" | grep -qF "? for shortcuts"' 30 || {
      echo "AC25: $name: no input box on screen"; pane_text "$o" | tail -8
      soft "$name" "the input box never came up"; return; }
    ev "(rsr/agent-sessions--terminal-send (get-buffer \"$b\") \"say hi. Answer in the terminal only: create no files and no artifacts.\")" >/dev/null
    wait_for '[ "$(atype)" = "'"$name"'" ] && [ -n "$(status)" ] && [ "$(status)" != nil ]' 90 || {
      echo "AC25: $name: row after the prompt: type=$(atype) status=$(status)"; pane_text "$o" | tail -8
      soft "$name" "no hook event reached the row (type '$(atype)', status '$(status)')"; return; }
    echo "AC25: $name: hooks arrived after the first prompt, type $(atype), status $(status)"
  else
    if ! wait_for '[ "$(atype)" = "'"$name"'" ] && [ -n "$(status)" ] && [ "$(status)" != nil ]' 90; then
      echo "AC25: $name: row after 90 s: type=$(atype) status=$(status)"; pane_text "$o" | tail -8
      soft "$name" "no hook event reached the row (type '$(atype)', status '$(status)')"; return
    fi
    echo "AC25: $name: hooks arrived, type $(atype), status $(status)"
    sleep 4
    ev "(rsr/agent-sessions--terminal-send (get-buffer \"$b\") \"say hi. Answer in the terminal only: create no files and no artifacts.\")" >/dev/null
  fi
  wait_for '[ "$(status)" = running ]' 60 && echo "AC25: $name: running after the prompt" || soft "$name" "the status never read running after a prompt (status $(status))"
  wait_for '[ "$(status)" = needs-attention ] || [ "$(status)" = stopped ]' 180 \
    && echo "AC25: $name: answered, status $(status)" || { soft "$name" "no stop after the answer (status $(status))"; return; }
  pane_text "$o" | grep -qi 'hi\|hello' || soft "$name" "no answer text in the pane"
  # AC4's reattach.
  local before after
  sleep 2; before=$(pane_all "$o" | tr -d ' \n' | wc -c)
  detach_pane "$o" || { soft "$name" "no pane after the detach"; return; }
  b=$buf
  sleep 3
  after=$(pane_all "$o" | tr -d ' \n' | wc -c)
  if pane_all "$o" | grep -qi 'hi\|hello'; then echo "AC25: $name: screen back after the reattach ($before -> $after non-blank characters)"
  else soft "$name" "the screen is not back after the reattach ($before -> $after)"; fi
  # the new pane's row (a new dashboard id): the agent answers another prompt
  s=$(ev "(buffer-local-value 'rsr/agent-session-id (get-buffer \"$b\"))" | tr -d '"')
  ev "(rsr/agent-sessions--terminal-send (get-buffer \"$b\") \"say bye. Answer in the terminal only: create no files and no artifacts.\")" >/dev/null
  wait_for '[ "$(status)" = running ]' 60 && echo "AC25: $name: runs again after the reattach" || soft "$name" "after the reattach the prompt did not start a run (status $(status))"
  wait_for '[ "$(status)" = needs-attention ] || [ "$(status)" = stopped ]' 180 || soft "$name" "no answer after the reattach (status $(status))"
  pane_text "$o" | grep -qi 'bye' || soft "$name" "no 'bye' answer in the pane after the reattach"
}

for a in pi agy; do
  [ -z "${AC25_ONLY:-}" ] || [ "$AC25_ONLY" = "$a" ] || continue
  command -v "$a" >/dev/null || { echo "AC25 $a: UNCHECKED (not installed)"; continue; }
  # Pi can deny tools: no file writes or edits.  agy's CLI has no tool
  # denylist (only --dangerously-skip-permissions the other way), so its
  # prompts carry the instruction and nothing enforces it.
  case $a in pi) cmd="pi --exclude-tools write,edit" ;; *) cmd=$a ;; esac
  check_agent "$a" "$cmd"
done
if command -v codex >/dev/null; then echo "AC25 codex: installed, not driven by this script"; else echo "AC25 codex: UNCHECKED (not installed)"; fi
[ -z "$softfail" ] || { echo "AC25: FAIL$softfail"; keel_cleanup; exit 1; }
[ -z "$unchecked" ] || { echo "AC25: UNCHECKED for:$unchecked (the rest passed)"; keel_cleanup; exit 0; }
pass AC25
