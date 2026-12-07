#!/bin/bash
# AC18: Emacs quits while a real Claude is still answering.  The agent's Stop
# goes to the spool; a terminal on the owner can queue mail and is refused
# plainly for ask, spawn and agent-launch; when Emacs is back the spooled event
# and the queued mail are replayed and the row is not left at "reattach".
. "$(dirname "$0")/lib.sh"
keel_begin AC18
emacs_env
proj=$KEEL_PROJECT
test_project "$proj"

new_shell "$proj" || fail AC18 "no shell for claude"
a_oid=$oid; a_buf=$buf; a_sid=$sid
new_shell "$proj" || fail AC18 "no second shell"
b_sid=$sid
start_claude "$a_oid" "$a_buf" "$a_sid" || { pane_text "$a_oid" >&2; fail AC18 "no 'stopped' after SessionStart"; }
pane_run "$a_buf" "Write the numbers from 1 to 150, one per line, then the word finished. Answer in the terminal only: create no files and no artifacts."
wait_for '[ "$(row_field "$a_sid" status)" = running ]' 60 || { pane_text "$a_oid" >&2; fail AC18 "no 'running' after the prompt (status: $(row_field "$a_sid" status))"; }
sock=$(ev '(expand-file-name server-name server-socket-dir)' | tr -d '"')
[ -n "$sock" ] || fail AC18 "no server socket path"

# A clean quit while it runs.
emacs_stop
! scrub "$EMACSCLIENT_BIN" -s "$KEEL_EMACS_SERVER" -e t >/dev/null 2>&1 || fail AC18 "Emacs is still answering"
wait_for "grep -l '\"Stop\"' $keel_dir/spool/hooks/$a_sid.claude.* " 240 || { ls "$keel_dir/spool" >&2; fail AC18 "no Stop in the spool"; }
echo "AC18: spooled while down: $(ls "$keel_dir/spool/hooks" | wc -l | tr -d ' ') events, a Stop among them"

# A terminal on the owner while Emacs is down.
d=$keel_dir
cat > "$d/down.sh" <<DOWN
t() { date +%s; }
emacs-agent send --to $a_sid --subject held --body queued > $d/send.out 2>&1; echo \$? > $d/send.rc
emacs-agent ask --question q --to $a_sid --timeout 3 > $d/ask.out 2>&1; echo \$? > $d/ask.rc
t0=\$(t)
emacs-agent spawn --type claude --worktree $proj --task t > $d/spawn.out 2>&1; echo \$? > $d/spawn.rc
t1=\$(t)
agent-launch --top --skill understand --task $proj > $d/launch.out 2>&1; echo \$? > $d/launch.rc
t2=\$(t)
echo \$((t1 - t0)) \$((t2 - t1)) > $d/times
DOWN
keel start --id down1 --cwd "$proj" -- env EMACS_AGENT_SESSION_ID="$b_sid" EMACS_AGENT_SPOOL="$d/spool" \
  EMACS_SOCKET_NAME="$sock" PATH="$KEEL_WORKTREE/emacs/agent-sessions/bin:$EMACSCLIENT_DIR:$PATH" \
  /bin/sh "$d/down.sh" >/dev/null || fail AC18 "keel start failed"
wait_for "[ -f $d/times ]" 60 || fail AC18 "the down script did not finish"
[ "$(cat $d/send.rc)" = 0 ] && grep -q '^Queued' $d/send.out || fail AC18 "send: rc $(cat $d/send.rc): $(cat $d/send.out)"
[ "$(cat $d/ask.rc)" = 1 ] && grep -q 'not reachable' $d/ask.out || fail AC18 "ask: rc $(cat $d/ask.rc): $(cat $d/ask.out)"
[ "$(cat $d/spawn.rc)" = 1 ] || fail AC18 "spawn: rc $(cat $d/spawn.rc): $(cat $d/spawn.out)"
[ "$(cat $d/launch.rc)" = 2 ] && grep -q 'Emacs is not running' $d/launch.out || fail AC18 "agent-launch: rc $(cat $d/launch.rc): $(cat $d/launch.out)"
read -r ts tl < "$d/times"
[ "$ts" -le 2 ] && [ "$tl" -le 2 ] || fail AC18 "spawn took ${ts}s, agent-launch ${tl}s: not at once"
echo "AC18: while down: send Queued, ask 'not reachable', spawn rc 1 in ${ts}s, agent-launch rc 2 in ${tl}s"
ls "$d/spool/mail" | grep -q . || fail AC18 "no queued mail file"

# Emacs comes back.
emacs_start || fail AC18 "Emacs did not restart"
emacs_env
# A pane opened again is a new dashboard id; the old one still finds its buffer.
cur() { ev "(let ((b (gethash \"$a_sid\" rsr/agent-session-id->buffer))) (and b (buffer-local-value 'rsr/agent-session-id b)))" | tr -d '"'; }
wait_for '[ -n "$(cur)" ] && [ "$(cur)" != nil ]' 30 || fail AC18 "the agent's pane did not come back"
a_old=$a_sid; a_sid=$(cur)
echo "AC18: the row is $a_sid now (was $a_old)"
wait_for '[ "$(row_field "$a_sid" last-event)" = Stop ]' 60 || fail AC18 "last-event is '$(row_field "$a_sid" last-event)', not Stop (status $(row_field "$a_sid" status))"
st=$(row_field "$a_sid" status)
case $st in stopped|needs-attention) ;; *) fail AC18 "status '$st' after the replayed Stop" ;; esac
wait_for "ev '(rsr/agent-orchestration--messages \"$a_sid\")' | grep -q held || ev '(rsr/agent-orchestration--messages \"$a_old\")' | grep -q held" 60 || {
  echo "new id: $(ev "(rsr/agent-orchestration--messages \"$a_sid\")")  old id: $(ev "(rsr/agent-orchestration--messages \"$a_old\")")" >&2
  ls -R "$d/spool" >&2; fail AC18 "the queued mail is not in the recipient's inbox"; }
wait_for "! ls $d/spool/mail/* $d/spool/hooks/* >/dev/null 2>&1" 30 || fail AC18 "the spool is not empty: $(ls $d/spool/mail $d/spool/hooks)"
echo "AC18: after restart: last-event Stop, status $st, mail 'held' in the inbox, spool empty"
pass AC18
