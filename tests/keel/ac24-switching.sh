#!/bin/bash
# AC24: switching.  A code window and the dashboard beside the group's area:
# RET on rows of two groups shows each group's panes as they were left, the
# code window and the dashboard are untouched; C-b n / C-b p cycle a group's
# arrangements.
. "$(dirname "$0")/lib.sh"
keel_begin AC24
DASH='"*Agent Sessions*"'
ev '(require (quote ace-window))' >/dev/null
make_repo "$keel_dir/alpha"; make_repo "$keel_dir/beta"
echo code-file > "$keel_dir/alpha/code.txt"
new_shell "$keel_dir/alpha" || fail AC24 "no shell in alpha"; oa=$oid; ba=$buf; sa=$sid
new_shell "$keel_dir/beta"  || fail AC24 "no shell in beta";  ob=$oid; bb=$buf; sb=$sid
pane_run "$ba" "echo AAAA-one"; pane_run "$bb" "echo BBBB-one"

# code | dashboard | area; the ace pick is always the area's window.
ev "(progn (delete-other-windows)
  (find-file \"$keel_dir/alpha/code.txt\")
  (let* ((code (selected-window))
         (dash (split-window code nil 'right))
         (area (progn (select-window dash) (switch-to-buffer $DASH) (split-window dash nil 'right))))
    (setq keel-test-area area)
    (select-window dash)
    (set-window-buffer area (get-buffer \"*scratch*\"))
    (defun aw-select (&rest _) keel-test-area)
    t))" >/dev/null
code_buf=$(ev '(buffer-name (window-buffer (window-in-direction (quote left) (get-buffer-window "*Agent Sessions*"))))' | tr -d '"')
[ "$code_buf" = code.txt ] || fail AC24 "setup: code window shows $code_buf"
area_shows() { ev '(buffer-name (window-buffer keel-test-area))' | tr -d '"'; }
untouched() { # the code window and the dashboard still show what they did
  [ "$(ev '(buffer-name (window-buffer (window-in-direction (quote left) (get-buffer-window "*Agent Sessions*"))))' | tr -d '"')" = code.txt ] || fail AC24 "$1: the code window changed"
  [ "$(ev '(and (get-buffer-window "*Agent Sessions*") t)')" = t ] || fail AC24 "$1: the dashboard left the screen"
}
# With no pane on screen a pane goes to the most recently used window other
# than the dashboard's: make the area's window that one before each RET.
ret() { ev_with "(progn (select-window keel-test-area) (select-window (get-buffer-window $DASH)) t)" >/dev/null
  ev_with "(with-current-buffer $DASH (rsr/agent-sessions--goto-session-id \"@S@\") (rsr/agent-sessions-jump))" S "$1" >/dev/null; sleep 0.5; }
key() { ev_with "(progn (select-window keel-test-area) (call-interactively (key-binding (kbd \"@K@\"))) (selected-window) t)" K "$1" >/dev/null; sleep 0.5; }

ret "$sa"; [ "$(area_shows)" = "$ba" ] || fail AC24 "RET on alpha: area shows $(area_shows), wanted $ba"
untouched "alpha"
# a second arrangement in alpha: C-b c, a new shell
key "C-b c"
a2=$(area_shows); [ "$a2" != "$ba" ] || fail AC24 "C-b c did not show a new pane"
key "C-b p"; [ "$(area_shows)" = "$ba" ] || fail AC24 "C-b p: area shows $(area_shows), wanted $ba"
key "C-b n"; [ "$(area_shows)" = "$a2" ] || fail AC24 "C-b n: area shows $(area_shows), wanted $a2"
untouched "cycle"

ret "$sb"; [ "$(area_shows)" = "$bb" ] || fail AC24 "RET on beta: area shows $(area_shows), wanted $bb"
untouched "beta"
# back to alpha through the chooser: as it was left (its second arrangement)
ev_with "(progn (select-window (get-buffer-window $DASH)) (cl-letf (((symbol-function (quote completing-read)) (lambda (&rest _) \"group alpha\"))) (rsr/agent-keel-choose)) t)" >/dev/null; sleep 0.5
[ "$(area_shows)" = "$a2" ] || fail AC24 "the chooser to alpha: area shows $(area_shows), wanted $a2 as left"
untouched "chooser"
ret "$sb"; [ "$(area_shows)" = "$bb" ] || fail AC24 "RET on beta again: area shows $(area_shows)"
untouched "beta again"
pass AC24
