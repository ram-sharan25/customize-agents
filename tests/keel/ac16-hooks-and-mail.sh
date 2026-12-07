#!/bin/bash
# AC16: a real Claude in the test project reports through the hook script wired
# in its project settings; mail from another pane reaches it when it is idle,
# is held while a draft sits in its composer, and arrives once the draft is gone.
. "$(dirname "$0")/lib.sh"
keel_begin AC16
emacs_env
proj=$KEEL_PROJECT
test_project "$proj"
grep -q "agent-sessions-claude-hook.sh" "$proj/.claude/settings.json" || fail AC16 "settings not wired"

new_shell "$proj" || fail AC16 "no shell for claude"
a_oid=$oid; a_buf=$buf; a_sid=$sid
start_claude "$a_oid" "$a_buf" "$a_sid" || { pane_text "$a_oid" >&2; fail AC16 "no 'stopped' after SessionStart (status: $(row_field "$a_sid" status))"; }
pane_run "$a_buf" "say hi. Answer in the terminal only: create no files and no artifacts."
wait_for '[ "$(row_field "$a_sid" status)" = running ]' 60 || fail AC16 "no 'running' after the prompt (status: $(row_field "$a_sid" status))"
wait_for '[ "$(row_field "$a_sid" status)" != running ]' 120 || fail AC16 "the answer never finished"

# Mail from a second pane.
new_shell "$proj" || fail AC16 "no second shell"
b_buf=$buf
pane_run "$b_buf" "emacs-agent send --to $a_sid --subject hi --body there"
wait_for '[ "$(pane_count "$a_oid" "agent mail arrived")" -ge 1 ]' 90 || { pane_text "$a_oid" >&2; fail AC16 "the first mail never showed in the pane"; }
# Claude answers the mail; wait for it to be idle again.
wait_for '[ "$(row_field "$a_sid" status)" = running ]' 30 || true
wait_for '[ "$(row_field "$a_sid" status)" != running ]' 120 || fail AC16 "the answer to the mail never finished"

# A draft in the composer holds the next mail back.
ev "(rsr/agent-orchestration--terminal-input (get-buffer \"$a_buf\") \"draft\")" >/dev/null
sleep 1
n1=$(pane_count "$a_oid" "agent mail arrived")
pane_run "$b_buf" "emacs-agent send --to $a_sid --subject second --body held"
sleep 5
n2=$(pane_count "$a_oid" "agent mail arrived")
[ "$n1" = "$n2" ] || fail AC16 "the second mail arrived over a draft ($n1 -> $n2)"
pending=$(ev "(length (rsr/agent-orchestration--pending \"$a_sid\" nil))" | tr -d '"')
[ "${pending:-0}" -ge 1 ] || fail AC16 "the held mail is not pending ($pending)"

# Clearing the draft lets it through.
ev "(with-current-buffer (get-buffer \"$a_buf\") (ghostel-send-key \"u\" \"ctrl\"))" >/dev/null
# Nothing retries on its own when the draft goes (delivery runs on a hook event
# or on a mail's arrival, see rsr/agent-orchestration-deliver), so give it 15 s,
# then ask for the delivery pass a hook event would have run.
if ! wait_for '[ "$(pane_count "$a_oid" "agent mail arrived")" -gt "'"$n1"'" ]' 15; then
  echo "AC16: NOTE no delivery by itself after the draft was cleared; running the delivery pass"
  ev "(rsr/agent-orchestration-deliver \"$a_sid\")" >/dev/null
  wait_for '[ "$(pane_count "$a_oid" "agent mail arrived")" -gt "'"$n1"'" ]' 90 || { pane_text "$a_oid" >&2; fail AC16 "the held mail never arrived after the draft was cleared"; }
fi
echo "AC16: mails shown $n1 -> $(pane_count "$a_oid" "agent mail arrived"), pending was $pending"
wait_for '[ "$(row_field "$a_sid" status)" != running ]' 120 || true
pane_run "$a_buf" "/exit"
sleep 2
pass AC16
