#!/bin/bash
# AC27: moving one agent from tmux to keel and back.  A real Claude in a tmux
# window of the run's private server, with a title, a note and a mail, is moved
# to keel with `rsr/agent-keel-move-from-tmux': its tmux window closes, a keel
# pane resumes the conversation (it still knows the first prompt), and the row
# keeps the title, note and mail.  `rsr/agent-keel-move-to-tmux' then ends the
# keel terminal and resumes it in tmux again.  The user's tmux is only listed.
. "$(dirname "$0")/lib.sh"
keel_begin AC27
emacs_env
proj=$KEEL_PROJECT
test_project "$proj"
DASH='"*Agent Sessions*"'
TITLE="ac27 moved agent"
# A tmux window gets the tmux server's environment; as tmux_open_terminal
# does, hand it the test Emacs's socket, spool and owner.
TMUX_ENV='(list (format "EMACS_SOCKET_NAME=%s" (expand-file-name server-name server-socket-dir))
                (format "EMACS_AGENT_SPOOL=%s" (getenv "EMACS_AGENT_SPOOL"))
                (format "KEEL_SOCKET=%s" (getenv "KEEL_SOCKET")))'

# move FN ID: run FN with point on the dashboard row of session ID, answering y.
move() {
  ev_with "(with-current-buffer (get-buffer-create $DASH)
             (unless (derived-mode-p 'rsr/agent-sessions-mode) (rsr/agent-sessions-mode))
             (rsr/agent-sessions--refresh)
             (unless (rsr/agent-sessions--goto-session-id \"@I@\") (error \"no row for @I@\"))
             (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
               (let ((rsr/agent-sessions--extra-terminal-env $TMUX_ENV))
                 (@F@)))
             t)" F "$1" I "$2"
}
# note_of ID: the note of session ID's row, as the dashboard finds it.
note_of() {
  ev "(cdr (rsr/agent-sessions--note-find (rsr/agent-sessions--session-note-keys (rsr/agent-sessions--session-for-id \"$1\"))))" | tr -d '"'
}

# 1. A real Claude in tmux, told something to remember.
tmux_open_terminal "$proj" || fail AC27 "no tmux terminal ($tbuf)"
echo "AC27: tmux terminal $tbuf id $tsid window $twin"
ev "(rsr/agent-sessions--terminal-send (get-buffer \"$tbuf\") \"claude\")" >/dev/null
wait_for "tmux_text $twin | grep -qi trust || [ \"\$(row_field $tsid status)\" = stopped ]" 60 || { tmux_text "$twin" >&2; fail AC27 "claude did not start in tmux (status: $(row_field "$tsid" status))"; }
if tmux_text "$twin" | grep -qi "trust"; then
  tmux_p send-keys -t "$twin" Down
  sleep 1
fi
wait_for "[ \"\$(row_field $tsid status)\" = stopped ]" 60 || fail AC27 "no 'stopped' for the tmux agent"
claude_settle
ev "(rsr/agent-sessions--terminal-send (get-buffer \"$tbuf\") \"Remember the word PELICAN. Reply with OK only.\")" >/dev/null
wait_for "[ \"\$(row_field $tsid status)\" = running ]" 60 || fail AC27 "the first prompt never ran"
wait_for "[ \"\$(row_field $tsid status)\" != running ]" 120 || fail AC27 "the first answer never finished"
asid=$(row_field "$tsid" agent-session-id)
[ -n "$asid" ] && [ "$asid" != nil ] || fail AC27 "the tmux agent has no session id"
echo "AC27: tmux agent $asid answered the first prompt"

# 2. A title, a note and a mail, all on the tmux row.
ev_with "(progn
  (with-current-buffer (get-buffer \"@B@\") (setq-local rsr/agent-session-title-override \"@T@\"))
  (rsr/agent-sessions--note-set (rsr/agent-sessions--session-note-keys (gethash \"@S@\" rsr/agent-sessions)) \"ac27 note\")
  (rsr/agent-orchestration--mail-insert
   (list :id \"msg-ac27-$$\" :from-key '(\"terminal\" \"ac27\") :from-label \"ac27\"
         :to-key '(\"session\" \"@A@\") :type \"status\" :subject \"ac27 mail\" :body \"kept\"
         :files \"\" :report \"\" :sent-at (rsr/agent-sessions--now)))
  t)" B "$tbuf" T "$TITLE" S "$tsid" A "$asid" >/dev/null
[ "$(note_of "$tsid")" = "ac27 note" ] || fail AC27 "the note did not take on the tmux row"

# 3. tmux -> keel.
move rsr/agent-keel-move-from-tmux "$tsid" >/dev/null || fail AC27 "move-from-tmux signalled"
sleep 1
tmux_p list-windows -a -F '#{window_id}' | grep -qx "$twin" && fail AC27 "the tmux window $twin is still there"
kbuf=$(ev "(buffer-name (rsr/agent-sessions--buffer-for-agent-session \"$asid\"))" | tr -d '"')
[ -n "$kbuf" ] && [ "$kbuf" != nil ] || fail AC27 "no buffer holds $asid after the move"
[ "$(ev "(rsr/agent-keel-pane-p (get-buffer \"$kbuf\"))")" = t ] || fail AC27 "$kbuf is not a keel pane"
ksid=$(ev "(buffer-local-value 'rsr/agent-session-id (get-buffer \"$kbuf\"))" | tr -d '"')
koid=$(ev "(buffer-local-value 'rsr/agent-keel--id (get-buffer \"$kbuf\"))" | tr -d '"')
echo "AC27: tmux window gone; keel pane $kbuf (owner $koid, row $ksid)"
[ "$(ev "(buffer-local-value 'rsr/agent-session-title-override (get-buffer \"$kbuf\"))" | tr -d '"')" = "$TITLE" ] \
  || fail AC27 "the keel row lost the title"
[ "$(note_of "$ksid")" = "ac27 note" ] || fail AC27 "the keel row lost the note"
mail=$(ev "(progn (rsr/agent-orchestration--hydrate \"$ksid\")
                  (or (seq-find (lambda (m) (equal (plist-get m :id) \"msg-ac27-$$\")) (rsr/agent-orchestration--messages \"$ksid\"))
                      (car (sqlite-select (rsr/agent-sessions--db) \"SELECT id FROM mail WHERE id = ? AND to_key = ?\" (list \"msg-ac27-$$\" \"$asid\"))))
                  t)")
[ "$mail" = t ] || fail AC27 "the keel row lost the mail"
echo "AC27: the keel row keeps title, note and mail"
# The mail is delivered into the resumed Claude: it must be submitted as a
# turn, not left in the composer.  The test Emacs's frame has no focus and
# nothing types a focus-in: a keel pane never reports focus, as tmux does not.
wait_for "[ \"\$(row_field $ksid status)\" = stopped ]" 90 || { pane_text "$koid" >&2; fail AC27 "the resumed Claude never reported (status: $(row_field "$ksid" status))"; }
claude_settle
if ! wait_for '[ "$(pane_count "$koid" "agent mail arrived")" -ge 1 ]' 15; then
  ev "(rsr/agent-orchestration-deliver \"$ksid\")" >/dev/null
fi
wait_for '[ "$(pane_count "$koid" "agent mail arrived")" -ge 1 ]' 30 || { pane_all "$koid" >&2; fail AC27 "the mail was never delivered to the keel pane"; }
# A submitted prompt is written to Claude's transcript; text left in the
# composer is not.  The tmux turns never saw a delivered mail.
transcript=$(row_field "$ksid" transcript-path)
[ -f "$transcript" ] || fail AC27 "no transcript for the keel row: $transcript"
wait_for "grep -q 'agent mail arrived' '$transcript'" 30 \
  || { pane_text "$koid" >&2; fail AC27 "the delivered mail was left in the composer (status: $(row_field "$ksid" status))"; }
wait_for "[ \"\$(row_field $ksid status)\" != running ]" 120 || fail AC27 "the mail's turn never finished"
echo "AC27: the mail was delivered and submitted in the keel pane"

# A typed question, with one Enter.
claude_settle
pane_run "$kbuf" "What word did I ask you to remember? Reply with it spelled backwards in capitals, nothing else."
wait_for "[ \"\$(row_field $ksid status)\" = running ]" 60 || { pane_text "$koid" >&2; fail AC27 "the question never ran in keel (status: $(row_field "$ksid" status))"; }
wait_for "[ \"\$(row_field $ksid status)\" != running ]" 120 || fail AC27 "the answer in keel never finished"
# From the transcript: emacsclient can split a long pane_all reply mid-word.
wait_for "grep -q NACILEP '$transcript'" 10 || { pane_all "$koid" >&2; fail AC27 "the keel pane did not answer from the earlier conversation"; }
echo "AC27: the keel pane resumed the conversation (NACILEP)"

# 4. keel -> tmux.
move rsr/agent-keel-move-to-tmux "$ksid" >/dev/null || fail AC27 "move-to-tmux signalled"
sleep 1
keel_ids | grep -qx "$koid" && fail AC27 "the keel terminal $koid was not forgotten"
tbuf2=$(ev "(buffer-name (rsr/agent-sessions--buffer-for-agent-session \"$asid\"))" | tr -d '"')
[ "$(ev "(rsr/agent-tmux-proxy-p (get-buffer \"$tbuf2\"))")" = t ] || fail AC27 "$tbuf2 is not a tmux proxy"
tsid2=$(ev "(buffer-local-value 'rsr/agent-session-id (get-buffer \"$tbuf2\"))" | tr -d '"')
twin2=$(ev "(buffer-local-value 'rsr/agent-tmux-window (get-buffer \"$tbuf2\"))" | tr -d '"')
tmux_p list-windows -a -F '#{window_id}' | grep -qx "$twin2" || fail AC27 "no tmux window $twin2"
[ "$(ev "(buffer-local-value 'rsr/agent-session-title-override (get-buffer \"$tbuf2\"))" | tr -d '"')" = "$TITLE" ] \
  || fail AC27 "the tmux row lost the title"
[ "$(note_of "$tsid2")" = "ac27 note" ] || fail AC27 "the tmux row lost the note"
wait_for "[ \"\$(row_field $tsid2 status)\" = stopped ]" 90 || { tmux_text "$twin2" >&2; fail AC27 "the Claude resumed in tmux never reported"; }
[ "$(row_field "$tsid2" agent-session-id)" = "$asid" ] || fail AC27 "the tmux row resumed another conversation"
echo "AC27: back in tmux as $tbuf2 (window $twin2), same conversation, title and note"

# 5. End the agent and the private server.
tmux_p send-keys -t "$twin2" -l "/exit"; tmux_p send-keys -t "$twin2" Enter
sleep 2
for id in $(keel_ids); do keel kill --forget "$id" >/dev/null 2>&1 || true; done
tmux_p kill-server 2>/dev/null || true
pass AC27
