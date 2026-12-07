#!/bin/bash
# AC16b: an idle Claude whose composer shows only its suggested next prompt
# (drawn faint, which ghostel keeps only as a blended colour) receives mail at
# once, with nobody typing into its pane and no delivery pass run by hand.
. "$(dirname "$0")/lib.sh"
keel_begin AC16b
emacs_env
proj=$KEEL_PROJECT
test_project "$proj"

new_shell "$proj" || fail AC16b "no shell for claude"
a_oid=$oid; a_buf=$buf; a_sid=$sid
# Claude offers suggestions on its own when it judges one useful; this asks
# for them every turn.
pane_run "$a_buf" "CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=1 $KEEL_CLAUDE"
wait_for "pane_text $a_oid | grep -qi trust || [ \"\$(row_field $a_sid status)\" = stopped ]" 60 || fail AC16b "claude did not start"
answer_trust "$a_oid" "$a_buf"
wait_for "[ \"\$(row_field $a_sid status)\" = stopped ]" 60 || fail AC16b "no 'stopped' after SessionStart"
claude_settle

# composer_state: "empty", "suggestion", "draft" or "unknown".
composer_state() {
  ev "(let* ((s (list :agent-type \"claude\" :buffer (get-buffer \"$a_buf\")))
             (c (rsr/agent-orchestration--claude-composer-text s)))
        (cond ((null c) \"unknown\")
              ((string-empty-p (rsr/agent-orchestration--claude-normalize-prompt c)) \"empty\")
              ((rsr/agent-orchestration--claude-ghost-completion-p c) \"suggestion\")
              (t \"draft\")))" | tr -d '"'
}

state=empty
for q in "Say the word alpha. Answer in the terminal only: create no files and no artifacts." \
         "Now say the word beta. Answer in the terminal only: create no files and no artifacts." \
         "Now say the word gamma. Answer in the terminal only: create no files and no artifacts."; do
  pane_run "$a_buf" "$q"
  wait_for '[ "$(row_field "$a_sid" status)" = running ]' 60 || true
  wait_for '[ "$(row_field "$a_sid" status)" != running ]' 180 || fail AC16b "a turn never finished"
  wait_for '[ "$(composer_state)" = suggestion ]' 20 && { state=suggestion; break; }
done
if [ "$state" != suggestion ]; then
  # Claude did not offer one: draw the bytes of one it drew in an earlier run
  # (2.1.309) at its cursor, which rests at the composer's start.
  echo "AC16b: NOTE Claude offered no suggestion; writing a recorded one into the pane"
  ev "(with-current-buffer (get-buffer \"$a_buf\")
        (ghostel-write-output (encode-coding-string \"\\e[2mAppend the word beta to notes.txt\\e[22m\" 'utf-8)) t)" >/dev/null
  wait_for '[ "$(composer_state)" = suggestion ]' 5 || { pane_text "$a_oid" >&2; fail AC16b "no suggestion in the composer ($(composer_state))"; }
fi
echo "AC16b: composer shows a suggestion: $(pane_text "$a_oid" | grep '❯' | tail -1)"

new_shell "$proj" || fail AC16b "no second shell"
b_buf=$buf
n1=$(pane_count "$a_oid" "agent mail arrived")
pane_run "$b_buf" "emacs-agent send --to $a_sid --subject hi --body there"
wait_for '[ "$(pane_count "$a_oid" "agent mail arrived")" -gt "'"$n1"'" ]' 30 || {
  pane_text "$a_oid" >&2
  fail AC16b "the mail was held over a suggestion (pending: $(ev "(length (rsr/agent-orchestration--pending \"$a_sid\" nil))"))"
}
echo "AC16b: mails shown $n1 -> $(pane_count "$a_oid" "agent mail arrived")"
wait_for '[ "$(row_field "$a_sid" status)" = running ]' 30 || true
wait_for '[ "$(row_field "$a_sid" status)" != running ]' 120 || true
pane_run "$a_buf" "/exit"
sleep 2
pass AC16b
