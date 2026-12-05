#!/bin/bash
# AC24: the picture.  AC2: one window beside the dashboard, RET shows a pane
# there and the window count stays.  AC1: notes left, pane A right; C-b "
# makes a shell below A (a set); RET on another row replaces the set whole,
# RET on A brings it back as it was left; RET on a pane that is showing
# elsewhere selects that window.  AC8 (the chooser, which listed repositories
# and showed the pane last used there) is retired: C-b s is the workspace
# switch, and a workspace's screen is restored by the workspace tests.
# AC7: C-b n / C-b c / C-b x leave a set; after C-x 0, RET on the shown member
# jumps to it and RET on the hidden one brings the pair back.
# AC7a: a hand-placed window beside a member goes and comes with the set, as
# the set was last saved whole.
. "$(dirname "$0")/lib.sh"
keel_begin AC24
DASH='*Agent Sessions*'
ev '(require (quote ace-window))' >/dev/null
make_repo "$keel_dir/alpha"; make_repo "$keel_dir/beta"
echo notes > "$keel_dir/notes.txt"
echo code-file > "$keel_dir/alpha/code.txt"
echo second-file > "$keel_dir/alpha/two.txt"
new_shell "$keel_dir/alpha" || fail AC24 "no shell in alpha"; oa=$oid; ba=$buf; sa=$sid
ws_alpha=$(ev 'rsr/agent-workspace-current')
before_b=$(keel_ids | sort)
ev "(rsr/agent-workspace-from-repo \"$keel_dir/beta\")" >/dev/null || fail AC24 "no workspace for beta"
wait_for '[ "$(keel_ids | sort | wc -l)" -gt "$(echo "$before_b" | grep -c .)" ]' 10 || fail AC24 "no shell in beta"
ob=$(comm -13 <(echo "$before_b") <(keel_ids | sort) | head -1)
bb=$(ev "(buffer-name (rsr/agent-keel--buffer-for-owner-id \"$ob\"))" | tr -d '"')
sb=$(ev "(buffer-local-value 'rsr/agent-session-id (get-buffer \"$bb\"))" | tr -d '"')
sleep 1.5
ev '(rsr/agent-workspace-switch "alpha")' >/dev/null || fail AC24 "could not switch back to alpha"
pane_run "$ba" "echo AAAA-one"; pane_run "$bb" "echo BBBB-one"

wcount() { ev '(length (window-list nil (quote nomini)))'; }
rec_of() { win_record | awk -v n="$1" 'index($0, n " ") == 1'; }
selected_buf() { ev '(buffer-name (window-buffer (selected-window)))' | tr -d '"'; }
# layout: notes left, *scratch* right, the dashboard in its side window.
layout() {
  main_only
  ev "(progn (find-file \"$keel_dir/notes.txt\")
             (let ((right (split-window (selected-window) nil 'right)))
               (set-window-buffer right (get-buffer \"*scratch*\"))
               (setq keel-test-notes (selected-window)))
             (display-buffer-in-side-window (get-buffer \"$DASH\") '((side . left) (slot . 0)))
             t)" >/dev/null
}
ret() { dash_key "$1" RET; sleep 0.5; }
# show the pane of row SID in the right-hand place
open_right() { pick_window '*scratch*'; ret "$1"; }
notes_rec() { rec_of notes.txt; }

# --- AC2: one place --------------------------------------------------------
main_only
ev "(progn (find-file \"$keel_dir/notes.txt\")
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

# RET on B while B is showing elsewhere: o puts B beside the notes, outside
# the set's place (a window put inside the place while the set is whole is
# saved with it, the hand-placed-window rule); RET selects it.
pick_split notes.txt; dash_key "$sb" o; sleep 0.5
[ "$(shown "$bb")" = t ] || fail AC24 "AC1: o did not show B"
n1=$(wcount)
pick_window "$bb"; ret "$sb"
[ "$(selected_buf)" = "$bb" ] || fail AC24 "AC1: RET on B selected $(selected_buf), wanted $bb"
[ "$(wcount)" = "$n1" ] || fail AC24 "AC1: window count $n1 became $(wcount)"
[ "$(sorted_panes)" = "$(sorted_of "$ba" "$bs" "$bb")" ] || fail AC24 "AC1: o moved the set: [$(shown_panes)]"
ev_with '(progn (delete-window (get-buffer-window "@B@" t)) t)' B "$bb" >/dev/null

# --- AC8: the group as a label --------------------------------------------
# The set of A and S is used last in alpha, then hidden by B in the right-hand
# place: a terminal on screen would only be jumped to.
layout; open_right "$sa"
ev_with '(progn (select-window (get-buffer-window "@A@" t)) (select-window keel-test-notes) t)' A "$ba" >/dev/null
pick_window "$ba"; ret "$sb"
[ "$(shown_panes)" = "$bb" ] || fail AC24 "AC8: B did not replace the set: [$(shown_panes)]"
# AC8's chooser step was here: C-b s is now the workspace switch (AC22 checks
# its key and candidates), and what a workspace switch puts on screen is the
# workspace's saved screen, which tests/run.sh's workspace tests cover.  The set
# comes back as AC1 brings it back, by RET on A's row, which AC7 starts from.
pick_window "$bb"; ret "$sa"
[ "$(sorted_panes)" = "$(sorted_of "$ba" "$bs")" ] || fail AC24 "AC8: RET on A shows [$(shown_panes)], wanted A and S"

# --- AC7: leaving a set ----------------------------------------------------
# a set of three in alpha (two C-b " from A) and a lone T.  A is still in a
# set with S from AC1: C-b x on S ends S, and A, left alone, leaves the set.
# T is made first: a new shell is shown where the user is, which in the set
# would take its whole place.
ev '(progn (fset (quote y-or-n-p) (lambda (&rest _) t)) (fset (quote yes-or-no-p) (lambda (&rest _) t)) t)' >/dev/null
pane_key "$bs" "C-b x"
wait_for '! keel_ids | grep -qx "$os"' 10 || fail AC24 "AC7: C-b x left S's terminal in the owner's list"
sleep 1
[ "$(set_of "$ba")" = nil ] || fail AC24 "AC7: A is still in a set after S ended: $(set_of "$ba")"
new_shell "$keel_dir/alpha" || fail AC24 "no shell T in alpha"; bt=$buf
layout; open_right "$sa"
split_below "$ba"; b1=$buf
split_below "$ba"; b2=$buf
three=$(sorted_of "$ba" "$b1" "$b2")
[ "$(sorted_panes)" = "$three" ] || fail AC24 "AC7: the set of three is not on screen: [$(shown_panes)]"
notes0=$(notes_rec); box0=$(place_box); n3=$(wcount)
pane_key "$ba" "C-b n"; sleep 0.5
[ "$(shown_panes)" = "$bt" ] || fail AC24 "AC7: C-b n shows [$(shown_panes)], wanted $bt alone"
[ "$(ev 'rsr/agent-workspace-current')" = "$ws_alpha" ] || fail AC24 "AC7: C-b n left workspace alpha ($ws_alpha)"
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
pane_key "$ba" "C-b x"
wait_for '! keel_ids | grep -qx "$oa"' 10 || fail AC24 "AC7: C-b x left A's terminal in the owner's list"
sleep 0.5
[ "$(sorted_panes)" = "$(sorted_of "$b1" "$b2")" ] || fail AC24 "AC7: after C-b x [$(shown_panes)] are shown, wanted $b1 and $b2"
[ "$(place_box)" = "$box0" ] || fail AC24 "AC7: the two panes do not fill the place: $(place_box) vs $box0"
# C-x 0 on one: RET on the member still shown only jumps to it; RET on the
# hidden one brings both back in that window, the asked one selected.
s1=$(row_id "$b1"); s2=$(row_id "$b2")
ev "(progn (delete-window (get-buffer-window \"$b1\" t)) t)" >/dev/null
[ "$(shown_panes)" = "$b2" ] || fail AC24 "AC7: C-x 0 left [$(shown_panes)], wanted $b2"
pick_window "$b2"; ret "$s2"
[ "$(shown_panes)" = "$b2" ] || fail AC24 "AC7: RET on the shown member shows [$(shown_panes)], wanted $b2 only"
[ "$(selected_buf)" = "$b2" ] || fail AC24 "AC7: RET on the shown member selected $(selected_buf)"
pick_window "$b2"; ret "$s1"
[ "$(sorted_panes)" = "$(sorted_of "$b1" "$b2")" ] || fail AC24 "AC7: RET on the hidden one shows [$(shown_panes)], wanted both"
[ "$(selected_buf)" = "$b1" ] || fail AC24 "AC7: the cursor is in $(selected_buf), wanted $b1"
# C-b x on one: the last is no longer in a set
pane_key "$b1" "C-b x"
sleep 1.5
[ "$(set_of "$b2")" = nil ] || fail AC24 "AC7: the last pane is still in a set: $(set_of "$b2")"

# --- AC7a: the hand-placed window ----------------------------------------
# A ended in AC7 (C-b x); a new shell of alpha stands in for it.
new_shell "$keel_dir/alpha" || fail AC24 "no new shell A in alpha"; ba=$buf; sa=$sid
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
# C-x 0 on one member and on the hand window, a second file beside the other,
# replace and reopen.  A set's layout is saved only while every member is on
# screen, so two.txt (placed while S was hidden) is not kept: the set comes
# back as it was last saved whole, A over S with code.txt beside S.
ev "(progn (delete-window (get-buffer-window \"$bs\" t)) (delete-window (get-buffer-window \"code.txt\" t)) t)" >/dev/null
ev_with '(progn (select-window (get-buffer-window "@A@" t)) (split-window-right) (other-window 1)
                (find-file "@F@") t)' A "$ba" F "$keel_dir/alpha/two.txt" >/dev/null
pick_window "$ba"; ret "$sb"
[ "$(shown_panes)" = "$bb" ] || fail AC24 "AC7a: the second replace shows [$(shown_panes)]"
pick_window "$bb"; ret "$sa"
for b in "$ba" "$bs" code.txt; do
  [ "$(shown "$b")" = t ] || fail AC24 "AC7a: $b is not on screen after the reopen: $(win_record | tr '\n' ';')"
done
{ [ "$(pane_top "$bs")" -gt "$(pane_top "$ba")" ] && [ "$(pane_left "$bs")" = "$(pane_left "$ba")" ]; } \
  || fail AC24 "AC7a: the hidden member is not below the remaining one"
[ "$(pane_top code.txt)" = "$(pane_top "$bs")" ] && [ "$(pane_left code.txt)" -gt "$(pane_left "$bs")" ] \
  || fail AC24 "AC7a: code.txt is not beside S as last saved"
pass AC24
