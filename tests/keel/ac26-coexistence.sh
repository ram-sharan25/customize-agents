#!/bin/bash
# AC26: coexistence.  One test Emacs holds a tmux-backend agent (a real Claude)
# and a keel pane together: the tmux row follows its hooks, RET on it shows its
# *tmux: ...* buffer, mail from the keel pane reaches the tmux agent, and after
# Emacs stops and starts the tmux row comes back through
# `rsr/agent-sessions-tmux-reattach' and the keel row on its own.  The tmux
# windows live on the run's private tmux server; the user's is only listed.
. "$(dirname "$0")/lib.sh"
keel_begin AC26
users_before=$(tmux_user_sessions)
emacs_env
proj=$KEEL_PROJECT
test_project "$proj"
DASH='"*Agent Sessions*"'

# 1. A tmux terminal with a real Claude in it.
tmux_open_terminal "$proj" || fail AC26 "no tmux terminal ($tbuf)"
echo "AC26: tmux terminal $tbuf id $tsid window $twin"
ev "(rsr/agent-sessions--terminal-send (get-buffer \"$tbuf\") \"claude\")" >/dev/null
wait_for "tmux_text $twin | grep -qi trust || [ \"\$(row_field $tsid status)\" = stopped ]" 60 || { tmux_text "$twin" >&2; fail AC26 "claude did not start in tmux (status: $(row_field "$tsid" status))"; }
if tmux_text "$twin" | grep -qi "trust"; then
  tmux_p send-keys -t "$twin" Down   # same answer as answer_trust gives a keel pane
  sleep 1
fi
wait_for "[ \"\$(row_field $tsid status)\" = stopped ]" 60 || { tmux_text "$twin" >&2; fail AC26 "no 'stopped' for the tmux agent (status: $(row_field "$tsid" status))"; }
claude_settle
ev "(rsr/agent-sessions--terminal-send (get-buffer \"$tbuf\") \"say hi\")" >/dev/null
wait_for "[ \"\$(row_field $tsid status)\" = running ]" 60 || fail AC26 "tmux row never went running (status: $(row_field "$tsid" status))"
wait_for "[ \"\$(row_field $tsid status)\" != running ]" 120 || fail AC26 "the tmux agent's answer never finished"
echo "AC26: tmux row followed its hooks: stopped, running, then $(row_field "$tsid" status)"

# 2. `+' with point on the tmux row opens a keel pane (the global backend).
before=$(keel_ids | sort)
ev_with "(with-current-buffer $DASH (rsr/agent-sessions--goto-session-id \"@S@\") (rsr/agent-sessions-new-vterm) t)" S "$tsid" >/dev/null
wait_for '[ "$(keel_ids | sort | wc -l)" -gt "$(echo "$before" | grep -c .)" ]' 10 || fail AC26 "+ opened no keel pane"
koid=$(comm -13 <(echo "$before") <(keel_ids | sort) | head -1)
kbuf=$(ev "(buffer-name (rsr/agent-keel--buffer-for-owner-id \"$koid\"))" | tr -d '"')
ksid=$(ev "(buffer-local-value 'rsr/agent-session-id (get-buffer \"$kbuf\"))" | tr -d '"')
sleep 1.5
echo "AC26: keel pane $kbuf (owner $koid, row $ksid)"
[ "$(ev "(and (gethash \"$tsid\" rsr/agent-sessions) (gethash \"$ksid\" rsr/agent-session-id->buffer) t)")" = t ] \
  || fail AC26 "the dashboard lacks one of the two rows"
[ "$(row_field "$tsid" status)" != "" ] || fail AC26 "the tmux row lost its status"

# 3. RET on the tmux row shows *tmux: ...*.
ev "(progn (ignore-errors (delete-other-windows)) (switch-to-buffer $DASH) t)" >/dev/null
ev_with "(with-current-buffer $DASH (rsr/agent-sessions--goto-session-id \"@S@\") (rsr/agent-sessions-jump) t)" S "$tsid" >/dev/null
shown=$(ev "(mapcar (lambda (w) (buffer-name (window-buffer w))) (window-list))")
echo "$shown" | grep -q '\*tmux: ' || fail AC26 "RET on the tmux row did not show a *tmux: ...* buffer: $shown"
echo "AC26: RET showed $shown"

# 4. Mail from the keel pane to the tmux agent.
pane_run "$kbuf" "emacs-agent send --to $tsid --subject hi --body there"
wait_for "tmux_text $twin | grep -q 'agent mail arrived'" 90 || { tmux_text "$twin" >&2; fail AC26 "the mail never reached the tmux agent"; }
echo "AC26: mail from the keel pane reached the tmux agent"
wait_for "[ \"\$(row_field $tsid status)\" = running ]" 30 || true
wait_for "[ \"\$(row_field $tsid status)\" != running ]" 120 || fail AC26 "the answer to the mail never finished"

# 5. Emacs down and up; the private tmux server must outlive it, so the
#    harness's "tmux started here" marker (which stops the server) goes first.
tmux_p list-windows -a -F '#{window_id}' | grep -qx "$twin" || fail AC26 "the tmux window is gone before the restart"
rm -f "$keel_dir/tmux-started-here"
emacs_stop
tmux_p list-windows -a -F '#{window_id}' | grep -qx "$twin" || fail AC26 "the tmux window died with Emacs"
keel_alive | grep -qx 1 || fail AC26 "the keel terminal did not outlive Emacs ($(keel_alive) alive)"
emacs_start || fail AC26 "Emacs did not start again"
emacs_env

n=$(ev '(length (rsr/agent-sessions-tmux-reattach))' | tr -d '"')
[ "$n" = 1 ] || fail AC26 "tmux-reattach returned $n proxies, not 1"
echo "AC26: tmux-reattach returned 1"
[ "$(ev "(length (rsr/agent-tmux-proxies))" | tr -d '"')" = 1 ] || fail AC26 "no tmux proxy after the reattach"
tprox=$(ev "(buffer-name (car (rsr/agent-tmux-proxies)))" | tr -d '"')
[ -n "$tprox" ] || fail AC26 "no tmux proxy buffer"
echo "AC26: tmux row is back as $tprox"
wait_for "[ \"\$(ev '(and (rsr/agent-keel--buffer-for-owner-id \"$koid\") t)')\" = t ]" 15 || fail AC26 "the keel row did not come back on its own"
echo "AC26: keel pane $koid is back on its own"

# 6. End both, drop the private server, compare the user's.
tmux_p send-keys -t "$twin" -l "/exit"; tmux_p send-keys -t "$twin" Enter
sleep 2
for id in $(keel_ids); do keel kill --forget "$id" >/dev/null 2>&1 || true; done
tmux_p kill-server 2>/dev/null || true
users_after=$(tmux_user_sessions)
if [ "$users_before" != "$users_after" ]; then
  added=$(diff <(echo "$users_before") <(echo "$users_after") | sed -n 's/^> //p')
  [ -z "$added" ] || ! echo "$added" | grep -qiE 'keel-test|^e$|^project$' \
    || fail AC26 "a session of this run appeared on the user's tmux: $added"
  echo "AC26: NOTE the user's tmux sessions changed during the run, none of them this run's"
fi
pass AC26
