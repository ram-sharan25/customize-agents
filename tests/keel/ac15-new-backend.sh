#!/bin/bash
# AC15: the dashboard's commands on keel rows: +, RET, o, k, R, b, C-x p a,
# C-c i l, and a terminal started by another client appearing as an adopted row.
# Uses one real Claude (a throwaway conversation, ended with /exit) so that R
# and b have an agent session to resume and branch.
. "$(dirname "$0")/lib.sh"
keel_begin AC15
DASH='"*Agent Sessions*"'
# A stub for ace-window's picker: the window that is not selected.
PICK='(cl-letf (((symbol-function (quote aw-select)) (lambda (&rest _) (seq-find (lambda (w) (not (eq w (selected-window)))) (window-list)))))'
YES='(cl-letf (((symbol-function (quote yes-or-no-p)) (lambda (&rest _) t)) ((symbol-function (quote y-or-n-p)) (lambda (&rest _) t)))'

ev '(require (quote ace-window))' >/dev/null
buf_of()  { ev_with '(buffer-name (rsr/agent-keel--buffer-for-owner-id "@O@"))' O "$1" | tr -d '"'; }
sid_of()  { ev_with '(buffer-local-value (quote rsr/agent-session-id) (get-buffer "@B@"))' B "$(buf_of "$1")" | tr -d '"'; }
status_of() { ev_with '(format "%s" (plist-get (gethash "@S@" rsr/agent-sessions) :status))' S "$(sid_of "$1")" | tr -d '"'; }
selected() { ev '(buffer-name (window-buffer (selected-window)))' | tr -d '"'; }
at_row()  { # run FORM with the dashboard's point on the row of owner terminal $1
  ev_with "(with-current-buffer $DASH (and (rsr/agent-sessions--goto-session-id \"@S@\") @FORM@))" S "$(sid_of "$1")" FORM "$2"; }
send()    { ev_with '(rsr/agent-sessions--terminal-send (get-buffer "@B@") "@T@")' B "$(buf_of "$1")" T "$2" >/dev/null; }
new_id()  { keel_ids | grep -vxF -f <(echo "$known") | head -1; }

# --- A real Claude in the first terminal: the row R and b work on.
ev "(rsr/agent-sessions--create-terminal \"$KEEL_PROJECT\")" >/dev/null || fail AC15 "create-terminal failed"
wait_for '[ "$(keel_alive)" = 1 ]' 10 || fail AC15 "no live terminal"
c1=$(keel_ids | head -1); known=$c1
sleep 1.5
send "$c1" "$KEEL_CLAUDE"
# The project is trusted after its first run; only a first run is asked.
wait_for 'pane_text "$c1" | grep -qi "trust" || [ "$(status_of "$c1")" = stopped ]' 60 || { pane_text "$c1" >&2; fail AC15 "claude did not start"; }
answer_trust "$c1" "$(buf_of "$c1")"
wait_for '[ "$(status_of "$c1")" = stopped ]' 60 || fail AC15 "claude did not reach 'stopped'"
claude_settle
send "$c1" "say hi. Answer in the terminal only: create no files and no artifacts."
wait_for '[ "$(status_of "$c1")" = running ]' 60 || fail AC15 "claude never ran"
wait_for '[ "$(status_of "$c1")" = needs-attention ] || [ "$(status_of "$c1")" = stopped ]' 120 || fail AC15 "claude never answered"

# --- +: a new terminal in the worktree at point, with a pane and a row.
at_row "$c1" '(rsr/agent-sessions-new-vterm)' >/dev/null
wait_for '[ "$(keel_alive)" = 2 ]' 10 || fail AC15 "+ did not start a second terminal"
s2=$(new_id); [ -n "$s2" ] || fail AC15 "+: no new terminal id"; known="$known
$s2"
[ "$(ev_with '(and (rsr/agent-sessions--session-for-id "@S@") t)' S "$(sid_of "$s2")")" = t ] || fail AC15 "+: no dashboard row for the new terminal"
sleep 1

# --- RET: jump selects the pane.
ev_with "(with-current-buffer $DASH (rsr/agent-sessions--goto-session-id \"@S@\") $PICK (rsr/agent-sessions-jump)))" S "$(sid_of "$c1")" >/dev/null
[ "$(selected)" = "$(buf_of "$c1")" ] || fail AC15 "RET: selected $(selected), wanted $(buf_of "$c1")"

# --- o: the pane beside the one already shown.
ev_with "(with-current-buffer $DASH (rsr/agent-sessions--goto-session-id \"@S@\") $PICK (rsr/agent-sessions-jump-other-window)))" S "$(sid_of "$s2")" >/dev/null
[ "$(selected)" = "$(buf_of "$s2")" ] || fail AC15 "o: selected $(selected), wanted $(buf_of "$s2")"
[ "$(ev_with '(and (get-buffer-window "@A@") (get-buffer-window "@B@") t)' A "$(buf_of "$c1")" B "$(buf_of "$s2")")" = t ] \
  || fail AC15 "o: the two panes are not both on screen"

# --- C-c i l and C-x p a: the last agent, and the project's agents.
ev_with "(progn (select-window (get-buffer-window \"@B@\")) (rsr/agent-sessions-visit-last-agent) (buffer-name (window-buffer (selected-window))))" B "$(buf_of "$s2")" >/dev/null
[ "$(selected)" = "$(buf_of "$c1")" ] || fail AC15 "C-c i l: selected $(selected), wanted $(buf_of "$c1")"
ev_with "(let ((default-directory \"@D@/\")) (cl-letf (((symbol-function (quote completing-read)) (lambda (_p coll &rest _) (car (all-completions \"\" coll))))) (rsr/agent-session-switch-or-new)))" D "$KEEL_PROJECT" >/dev/null
sel=$(selected)
{ [ "$sel" = "$(buf_of "$c1")" ]; } || fail AC15 "C-x p a: selected $sel, wanted the claude pane $(buf_of "$c1")"

# --- k: end the shell terminal at its row.
at_row "$s2" "$YES (rsr/agent-sessions-kill))" >/dev/null
wait_for '! keel_ids | grep -qx "$s2"' 10 || fail AC15 "k: the terminal $s2 is still in the owner's list"

# --- R: resume the ended Claude from the log.
send "$c1" "/exit"
# The shell outlives the agent: wait for Claude's goodbye, then end the terminal.
wait_for 'pane_text "$c1" | grep -q "Resume this session"' 30 || { pane_text "$c1" >&2; fail AC15 "claude did not exit"; }
at_row "$c1" "$YES (rsr/agent-sessions-kill))" >/dev/null
wait_for '! keel_ids | grep -qx "$c1"' 10 || fail AC15 "the ended claude row was not removed"
ev '(cl-letf (((symbol-function (quote completing-read)) (lambda (_p coll &rest _) (car (all-completions "" coll))))) (rsr/agent-sessions-restore))' >/dev/null
wait_for '[ "$(keel_alive)" = 1 ]' 20 || fail AC15 "R: no resumed terminal"
r1=$(keel_ids | head -1)
wait_for '[ "$(status_of "$r1")" = stopped ]' 90 || fail AC15 "R: the resumed claude never reached 'stopped' (status: $(status_of "$r1"))"

# --- b: branch the resumed agent.
at_row "$r1" '(rsr/agent-sessions-branch)' >/dev/null
wait_for '[ "$(keel_alive)" = 2 ]' 20 || fail AC15 "b: no branched terminal"
b1=$(keel_ids | grep -vx "$r1" | head -1)
wait_for '[ "$(status_of "$b1")" = stopped ]' 90 || fail AC15 "b: the branch never reached 'stopped' (status: $(status_of "$b1"))"
for t in "$b1" "$r1"; do send "$t" "/exit"; done
# Neither has said anything new, so there may be no goodbye line: look for the
# shell's prompt (the last line starts with the prompt mark) instead.
wait_for 'pane_text "$b1" | tail -2 | grep -q "^❯" && pane_text "$r1" | tail -2 | grep -q "^❯"' 30 \
  || { pane_text "$b1" >&2; pane_text "$r1" >&2; fail AC15 "the claudes did not exit"; }

# --- A terminal started by another client is adopted within one sync.
keel start --id ext1 --cwd "$keel_dir/repo" --size 80x24 -- /bin/sh >/dev/null || fail AC15 "keel start failed"
ev '(rsr/agent-keel--sync)' >/dev/null
[ "$(ev '(and (rsr/agent-keel--buffer-for-owner-id "ext1") t)')" = t ] || fail AC15 "ext1 was not adopted by one sync"
[ "$(ev_with '(and (rsr/agent-sessions--session-for-id "@S@") t)' S "$(sid_of ext1)")" = t ] || fail AC15 "adopted terminal has no row"
pass AC15
