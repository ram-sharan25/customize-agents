#!/bin/bash
# AC24: the picture.  AC2: one window beside the dashboard, RET shows a pane
# there and the window count stays.  AC1: notes left, pane A right; C-b "
# makes a shell below A (a set); RET on another row replaces the set whole,
# RET on A brings it back as it was left; RET on a pane that is showing
# elsewhere selects that window.  AC8: the chooser lists repositories and
# terminals, and a repository shows the pane last used there (and its set).
# AC7: C-b n / C-b c / C-b x leave a set; RET and C-x 0 bring members back.
# AC7a: a hand-placed window beside a member goes and comes with the set.
. "$(dirname "$0")/lib.sh"
keel_begin AC24
DASH='*Agent Sessions*'
ev '(require (quote ace-window))' >/dev/null
make_repo "$keel_dir/alpha"; make_repo "$keel_dir/beta"
echo notes > "$keel_dir/notes.txt"
echo code-file > "$keel_dir/alpha/code.txt"
echo second-file > "$keel_dir/alpha/two.txt"
new_shell "$keel_dir/alpha" || fail AC24 "no shell in alpha"; oa=$oid; ba=$buf; sa=$sid
new_shell "$keel_dir/beta"  || fail AC24 "no shell in beta";  ob=$oid; bb=$buf; sb=$sid
pane_run "$ba" "echo AAAA-one"; pane_run "$bb" "echo BBBB-one"

wcount() { ev '(length (window-list nil (quote nomini)))'; }
rec_of() { win_record | awk -v n="$1" 'index($0, n " ") == 1'; }
selected_buf() { ev '(buffer-name (window-buffer (selected-window)))' | tr -d '"'; }
pane_height() { ev "(window-total-height (get-buffer-window \"$1\" t))"; }
pane_left() { ev "(car (window-edges (get-buffer-window \"$1\" t)))"; }
pane_top() { ev "(nth 1 (window-edges (get-buffer-window \"$1\" t)))"; }
shown() { ev "(and (get-buffer-window \"$1\" t) t)"; }
row_id() { ev "(buffer-local-value 'rsr/agent-session-id (get-buffer \"$1\"))" | tr -d '"'; }
# the bounding box of every pane window on screen
place_box() {
  ev '(let ((es (mapcar (function window-edges)
                        (seq-filter (lambda (w) (rsr/agent-keel-pane-p (window-buffer w)))
                                    (window-list nil (quote nomini))))))
        (list (apply (function min) (mapcar (function car) es))
              (apply (function min) (mapcar (lambda (e) (nth 1 e)) es))
              (apply (function max) (mapcar (lambda (e) (nth 2 e)) es))
              (apply (function max) (mapcar (lambda (e) (nth 3 e)) es))))'
}
sorted_panes() { shown_panes | tr ' ' '\n' | sort | tr '\n' ' '; }
sorted_of() { printf '%s\n' "$@" | sort | tr '\n' ' '; }
# grab_new BEFORE: the owner id, buffer and row id of the terminal that appeared since BEFORE.
grab_new() {
  wait_for '[ "$(keel_ids | sort | wc -l)" -gt "$(echo "$1" | grep -c .)" ]' 10 || return 1
  oid=$(comm -13 <(echo "$1") <(keel_ids | sort) | head -1)
  buf=$(ev "(buffer-name (rsr/agent-keel--buffer-for-owner-id \"$oid\"))" | tr -d '"')
  sid=$(row_id "$buf")
  sleep 1
}
# split_below BUF: C-b " in BUF's window; the new shell's names land in oid, buf, sid.
split_below() {
  local before; before=$(keel_ids | sort)
  pane_key "$1" 'C-b "'
  grab_new "$before"
}
is_set_id() { [[ "$1" == \"* ]]; }
# layout: notes left, *scratch* right, the dashboard in its side window.
layout() {
  ev "(progn (select-window (window-main-window))
             (delete-other-windows (window-main-window))
             (find-file \"$keel_dir/notes.txt\")
             (let ((right (split-window (selected-window) nil 'right)))
               (set-window-buffer right (get-buffer \"*scratch*\"))
               (setq keel-test-notes (selected-window)))
             (display-buffer-in-side-window (get-buffer \"$DASH\") '((side . left) (slot . 0)))
             t)" >/dev/null
}
# dash_do SID KEY: select the dashboard's window, then point on SID's row, then KEY.
# (dash_key moves point before selecting the window, and a window keeps its own
# point, so RET would land on the heading.)
dash_do() {
  ev_with '(let ((w (get-buffer-window "*Agent Sessions*" t)))
             (select-window w)
             (and (rsr/agent-sessions--goto-session-id "@S@")
                  (progn (call-interactively (key-binding (kbd "@K@"))) t)))' S "$1" K "$2" >/dev/null
}
ret() { dash_do "$1" RET; sleep 0.5; }
# show the pane of row SID in the right-hand place
open_right() { pick_window '*scratch*'; ret "$1"; }
notes_rec() { rec_of notes.txt; }

# --- AC2: one place --------------------------------------------------------
ev "(progn (select-window (window-main-window))
           (delete-other-windows (window-main-window))
           (find-file \"$keel_dir/notes.txt\")
           (display-buffer-in-side-window (get-buffer \"$DASH\") '((side . left) (slot . 0)))
           t)" >/dev/null
n0=$(wcount)
pick_window notes.txt   # a stub, in case the dashboard asks
ret "$sa"
[ "$(shown_panes)" = "$ba" ] || fail AC24 "AC2: RET on alpha shows [$(shown_panes)], wanted $ba"
[ "$(wcount)" = "$n0" ] || fail AC24 "AC2: window count $n0 became $(wcount)"

# --- AC1: the picture ------------------------------------------------------
layout; open_right "$sa"
[ "$(shown_panes)" = "$ba" ] || fail AC24 "AC1: A is not in the right-hand window: [$(shown_panes)]"
notes0=$(notes_rec); [ -n "$notes0" ] || { win_record >&2; fail AC24 "AC1: no notes window"; }
split_below "$ba"; os=$oid; bs=$buf; ss=$sid
[ "$(notes_rec)" = "$notes0" ] || fail AC24 "AC1: C-b \" changed the notes window"
set_a=$(set_of "$ba"); set_s=$(set_of "$bs")
{ is_set_id "$set_a" && [ "$set_a" = "$set_s" ]; } || fail AC24 "A and S are not a set: A=$set_a S=$set_s"
[ "$(sorted_panes)" = "$(sorted_of "$ba" "$bs")" ] || fail AC24 "AC1: A and S are not both shown: [$(shown_panes)]"
hA=$(pane_height "$ba"); hS=$(pane_height "$bs")
box0=$(place_box)

pick_window "$ba"; ret "$sb"
[ "$(shown_panes)" = "$bb" ] || fail AC24 "AC1: RET on B shows [$(shown_panes)], wanted $bb only"
[ "$(notes_rec)" = "$notes0" ] || fail AC24 "AC1: replacing the set changed the notes window"
ids=$(keel_ids)
{ echo "$ids" | grep -qx "$oa" && echo "$ids" | grep -qx "$os"; } || fail AC24 "AC1: A or S left the owner's list: $ids"

pick_window "$bb"; ret "$sa"
[ "$(shown_panes)" = "$ba $bs" ] || fail AC24 "AC1: RET on A shows [$(shown_panes)], wanted A above S"
{ [ "$(pane_top "$ba")" -lt "$(pane_top "$bs")" ] && [ "$(pane_left "$ba")" = "$(pane_left "$bs")" ]; } \
  || fail AC24 "AC1: A is not above S"
[ "$(place_box)" = "$box0" ] || fail AC24 "AC1: the set is not in the right-hand place: $(place_box) vs $box0"
for pair in "$ba:$hA" "$bs:$hS"; do
  h=$(pane_height "${pair%%:*}"); d=$(( h - ${pair#*:} ))
  [ "${d#-}" -le 1 ] || fail AC24 "AC1: ${pair%%:*} is $h lines, was ${pair#*:}"
done
[ "$(notes_rec)" = "$notes0" ] || fail AC24 "AC1: reopening the set changed the notes window"

# RET on B while B is showing elsewhere: o puts B beside, RET selects it.
pick_split "$ba"; dash_do "$sb" o; sleep 0.5
[ "$(shown "$bb")" = t ] || fail AC24 "AC1: o did not show B"
n1=$(wcount)
pick_window "$bb"; ret "$sb"
[ "$(selected_buf)" = "$bb" ] || fail AC24 "AC1: RET on B selected $(selected_buf), wanted $bb"
[ "$(wcount)" = "$n1" ] || fail AC24 "AC1: window count $n1 became $(wcount)"

# --- AC8: the group as a label --------------------------------------------
layout; open_right "$sa"     # the set of A and S, in the right-hand place
ev_with '(progn (select-window (get-buffer-window "@A@" t)) (select-window keel-test-notes) t)' A "$ba" >/dev/null
ev '(progn (defvar keel-test-cands nil)
           (defun keel-test-capture (_p coll &rest _) (setq keel-test-cands (all-completions "" coll)))
           (advice-add (quote completing-read) :before (function keel-test-capture)) t)' >/dev/null
stub_read "repository alpha"
ev '(progn (select-window keel-test-notes) (rsr/agent-keel-choose) t)' >/dev/null; sleep 0.5
unstub_read
ev '(advice-remove (quote completing-read) (function keel-test-capture))' >/dev/null
shows=$(ev '(buffer-name (window-buffer keel-test-notes))' | tr -d '"')
[ "$shows" = "$ba" ] || fail AC24 "AC8: the notes window shows $shows, wanted $ba"
[ "$(shown "$bs")" = t ] || fail AC24 "AC8: the set's other pane S is not shown"
cands=$(ev '(mapconcat (function identity) keel-test-cands "\n")' | sed -e 's/^"//' -e 's/"$//')
echo "AC24: chooser candidates: $cands"
echo "$cands" | grep -q 'repository alpha' || fail AC24 "AC8: no repository alpha in the chooser"
echo "$cands" | grep -q 'repository beta'  || fail AC24 "AC8: no repository beta in the chooser"
echo "$cands" | grep -q 'terminal' || fail AC24 "AC8: no terminals in the chooser"
echo "$cands" | grep -q 'group' && fail AC24 "AC8: the chooser still lists a group entry"

# --- AC7: leaving a set ----------------------------------------------------
# a set of three in alpha (two C-b " from A) and a lone T
layout; open_right "$sa"
split_below "$ba"; b1=$buf
split_below "$ba"; b2=$buf
new_shell "$keel_dir/alpha" || fail AC24 "no shell T in alpha"; bt=$buf
three=$(sorted_of "$ba" "$b1" "$b2")
[ "$(sorted_panes)" = "$three" ] || fail AC24 "AC7: the set of three is not on screen: [$(shown_panes)]"
notes0=$(notes_rec); box0=$(place_box); n3=$(wcount)
pane_key "$ba" "C-b n"; sleep 0.5
[ "$(shown_panes)" = "$bt" ] || fail AC24 "AC7: C-b n shows [$(shown_panes)], wanted $bt alone"
[ "$(place_box)" = "$box0" ] || fail AC24 "AC7: T is not in the set's whole place: $(place_box) vs $box0"
[ "$(wcount)" = "$((n3 - 2))" ] || fail AC24 "AC7: window count after C-b n is $(wcount), wanted $((n3 - 2))"
[ "$(notes_rec)" = "$notes0" ] || fail AC24 "AC7: C-b n changed the notes window"
pick_window "$bt"; ret "$sa"
[ "$(sorted_panes)" = "$three" ] || fail AC24 "AC7: RET on A shows [$(shown_panes)], wanted the three"
before=$(keel_ids | sort); pane_key "$ba" "C-b c"; grab_new "$before" || fail AC24 "AC7: C-b c made no terminal"
bn=$buf; sn=$sid
[ "$(shown_panes)" = "$bn" ] || fail AC24 "AC7: C-b c shows [$(shown_panes)], wanted $bn alone"
[ "$(place_box)" = "$box0" ] || fail AC24 "AC7: the new shell is not in the whole place"
dash_goto "$sn" || fail AC24 "AC7: the new shell has no row"
pick_window "$bn"; ret "$sa"
[ "$(sorted_panes)" = "$three" ] || fail AC24 "AC7: RET on A shows [$(shown_panes)], wanted the three"
ev '(progn (fset (quote y-or-n-p) (lambda (&rest _) t)) (fset (quote yes-or-no-p) (lambda (&rest _) t)) t)' >/dev/null
pane_key "$ba" "C-b x"
wait_for '! keel_ids | grep -qx "$oa"' 10 || fail AC24 "AC7: C-b x left A's terminal in the owner's list"
sleep 0.5
[ "$(sorted_panes)" = "$(sorted_of "$b1" "$b2")" ] || fail AC24 "AC7: after C-b x [$(shown_panes)] are shown, wanted $b1 and $b2"
[ "$(place_box)" = "$box0" ] || fail AC24 "AC7: the two panes do not fill the place: $(place_box) vs $box0"
# C-x 0 on one, RET on the other: both back
s1=$(row_id "$b1"); s2=$(row_id "$b2")
ev "(progn (delete-window (get-buffer-window \"$b1\" t)) t)" >/dev/null
[ "$(shown_panes)" = "$b2" ] || fail AC24 "AC7: C-x 0 left [$(shown_panes)], wanted $b2"
pick_window "$b2"; ret "$s2"
[ "$(sorted_panes)" = "$(sorted_of "$b1" "$b2")" ] || fail AC24 "AC7: RET on the shown member shows [$(shown_panes)], wanted both"
# RET on the hidden one while the other is on screen: both in that window, the asked one selected
ev "(progn (delete-window (get-buffer-window \"$b1\" t)) t)" >/dev/null
[ "$(shown_panes)" = "$b2" ] || fail AC24 "AC7: second C-x 0 left [$(shown_panes)], wanted $b2"
pick_window "$b2"; ret "$s1"
[ "$(sorted_panes)" = "$(sorted_of "$b1" "$b2")" ] || fail AC24 "AC7: RET on the hidden one shows [$(shown_panes)], wanted both"
[ "$(selected_buf)" = "$b1" ] || fail AC24 "AC7: the cursor is in $(selected_buf), wanted $b1"
# C-b x on one: the last is no longer in a set
pane_key "$b1" "C-b x"
sleep 1.5
[ "$(set_of "$b2")" = nil ] || fail AC24 "AC7: the last pane is still in a set: $(set_of "$b2")"

# --- AC7a: the hand-placed window ----------------------------------------
layout; open_right "$sa"
split_below "$ba"; bs=$buf
ev_with '(progn (select-window (get-buffer-window "@S@" t)) (split-window-right) (other-window 1)
                (find-file "@F@") t)' S "$bs" F "$keel_dir/alpha/code.txt" >/dev/null
[ "$(shown code.txt)" = t ] || fail AC24 "AC7a: code.txt is not on screen"
notes0=$(notes_rec)
saved=$(for b in "$ba" "$bs" code.txt; do rec_of "$b"; done)
pick_window "$ba"; ret "$sb"
[ "$(shown_panes)" = "$bb" ] || fail AC24 "AC7a: RET on B shows [$(shown_panes)], wanted $bb"
[ "$(shown code.txt)" = nil ] || fail AC24 "AC7a: code.txt stayed on screen when the place was replaced"
[ "$(notes_rec)" = "$notes0" ] || fail AC24 "AC7a: the notes window changed"
pick_window "$bb"; ret "$sa"
now=$(for b in "$ba" "$bs" code.txt; do rec_of "$b"; done)
[ "$now" = "$saved" ] || fail AC24 "AC7a: the set is not back as left: [$now] vs [$saved]"
# C-x 0 on one member and on the hand window, a second file beside the other, replace and reopen
ev "(progn (delete-window (get-buffer-window \"$bs\" t)) (delete-window (get-buffer-window \"code.txt\" t)) t)" >/dev/null
ev_with '(progn (select-window (get-buffer-window "@A@" t)) (split-window-right) (other-window 1)
                (find-file "@F@") t)' A "$ba" F "$keel_dir/alpha/two.txt" >/dev/null
pick_window "$ba"; ret "$sb"
[ "$(shown_panes)" = "$bb" ] || fail AC24 "AC7a: the second replace shows [$(shown_panes)]"
pick_window "$bb"; ret "$sa"
for b in "$ba" "$bs" two.txt; do
  [ "$(shown "$b")" = t ] || fail AC24 "AC7a: $b is not on screen after the reopen: $(win_record | tr '\n' ';')"
done
{ [ "$(pane_top "$bs")" -gt "$(pane_top "$ba")" ] && [ "$(pane_left "$bs")" = "$(pane_left "$ba")" ]; } \
  || fail AC24 "AC7a: the hidden member is not below the remaining one"
pass AC24
