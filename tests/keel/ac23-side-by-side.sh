#!/bin/bash
# AC23: side by side.  Two terminals of two groups on screen together through
# `rsr/agent-sessions-jump-other-window' (ace pick stubbed); no helper tmux
# session; copying in one pane takes only that pane's text.  Then `o' on a
# member of a set: the whole set appears in the new space beside the shown pane.  The mouse
# selection is checked in Task 31's graphical pass.
. "$(dirname "$0")/lib.sh"
keel_begin AC23
DASH='"*Agent Sessions*"'
PICK='(cl-letf (((symbol-function (quote aw-select)) (lambda (&rest _) (seq-find (lambda (w) (not (eq w (selected-window)))) (window-list)))))'
ev '(require (quote ace-window))' >/dev/null
make_repo "$keel_dir/alpha"; make_repo "$keel_dir/beta"
new_shell "$keel_dir/alpha" || fail AC23 "no shell in alpha"; oa=$oid; ba=$buf; sa=$sid
new_shell "$keel_dir/beta"  || fail AC23 "no shell in beta";  ob=$oid; bb=$buf; sb=$sid
ga=$(ev "(buffer-local-value 'rsr/agent-keel--group (get-buffer \"$ba\"))")
gb=$(ev "(buffer-local-value 'rsr/agent-keel--group (get-buffer \"$bb\"))")
[ "$ga" != "$gb" ] || fail AC23 "both shells are in the group $ga"
pane_run "$ba" "echo AAAA-only-in-alpha"
pane_run "$bb" "echo BBBB-only-in-beta"
wait_for 'pane_text "$oa" | grep -q AAAA-only && pane_text "$ob" | grep -q BBBB-only' 10 || fail AC23 "the shells did not print"

# Both on screen: RET-style jump to the first, then `o' to the second.
ev "(progn (delete-other-windows) (switch-to-buffer $DASH) t)" >/dev/null
ev_with "(with-current-buffer $DASH (rsr/agent-sessions--goto-session-id \"@S@\") $PICK (rsr/agent-sessions-jump)))" S "$sa" >/dev/null
ev_with "(with-current-buffer $DASH (rsr/agent-sessions--goto-session-id \"@S@\") $PICK (rsr/agent-sessions-jump-other-window)))" S "$sb" >/dev/null
[ "$(ev_with '(and (get-buffer-window "@A@" t) (get-buffer-window "@B@" t) (not (eq (get-buffer-window "@A@" t) (get-buffer-window "@B@" t))) t)' A "$ba" B "$bb")" = t ] \
  || { ev '(mapcar (lambda (w) (buffer-name (window-buffer w))) (window-list))' >&2; fail AC23 "the two panes are not both in windows"; }
echo "AC23: windows: $(ev '(mapcar (lambda (w) (buffer-name (window-buffer w))) (window-list))')"

# No helper session on any tmux: the private server holds only the test Emacs's own session "e";
# the user's server is only listed (read-only) for a ~view- session.
sess=$(scrub tmux -L "$KEEL_TMUX_SOCKET" list-sessions -F '#{session_name}' | tr '\n' ' ')
[ "$sess" = "e " ] || fail AC23 "tmux sessions on the test server: $sess"
scrub tmux list-sessions -F '#{session_name}' 2>/dev/null | grep -q '^~view-' && fail AC23 "a ~view- session exists on the user's tmux"

# Copy in one pane: the text of that pane's buffer only.
copied=$(ev_with "(with-current-buffer \"@A@\" (rsr/agent-keel-sync-screen (current-buffer)) (kill-new \"\") (kill-ring-save (point-min) (point-max)) (car kill-ring))" A "$ba")
echo "$copied" | grep -q AAAA-only-in-alpha || fail AC23 "the copy lacks pane A's text"
echo "$copied" | grep -q BBBB && fail AC23 "the copy from pane A holds pane B's text"
copied=$(ev_with "(with-current-buffer \"@B@\" (rsr/agent-keel-sync-screen (current-buffer)) (kill-new \"\") (kill-ring-save (point-min) (point-max)) (car kill-ring))" B "$bb")
echo "$copied" | grep -q BBBB-only-in-beta || fail AC23 "the copy lacks pane B's text"
echo "$copied" | grep -q AAAA && fail AC23 "the copy from pane B holds pane A's text"

# `o' on a set member makes room for the whole set.
[ "$(set_of "$ba")" = nil ] && [ "$(set_of "$bb")" = nil ] || fail AC23 "A or B is in a set: $(set_of "$ba") $(set_of "$bb")"
ev '(progn (select-window (window-main-window)) (delete-other-windows (window-main-window)) (switch-to-buffer "*scratch*")
           (display-buffer-in-side-window (get-buffer "*Agent Sessions*") (quote ((side . left) (slot . 0)))) t)' >/dev/null
pick_window '*scratch*'; dash_key "$sa" RET; sleep 0.5
split_below "$ba"; os=$oid; bs=$buf
{ [ "$(set_of "$ba")" != nil ] && [ "$(set_of "$ba")" = "$(set_of "$bs")" ]; } || fail AC23 "A and S are not a set: $(set_of "$ba") $(set_of "$bs")"
# B takes the set's place (the set hidden), then `o' on A shows A and S beside B.
pick_window "$ba"; dash_key "$sb" RET; sleep 0.5
[ "$(shown_panes)" = "$bb" ] || fail AC23 "RET on B shows [$(shown_panes)], wanted $bb only"
pick_split "$bb"; dash_key "$sa" o; sleep 0.5
[ "$(sorted_panes)" = "$(sorted_of "$bb" "$ba" "$bs")" ] || fail AC23 "o on A shows [$(shown_panes)], wanted B, A and S"
echo "AC23: o on a set member: $(shown_panes)"
pass AC23
