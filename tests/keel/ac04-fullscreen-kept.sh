#!/bin/bash
# AC4: a full-screen program is kept.  Lines printed in a shell, then vim; the
# pane's buffer is killed (answering "n": only detach); the reattached pane
# shows the same vim screen, vim is still usable, :q! returns to the shell and
# the lines printed before vim are above the prompt.
. "$(dirname "$0")/lib.sh"
keel_begin AC4
new_shell "$keel_dir/repo" || fail AC4 "no shell"
pane_run "$buf" "echo before-vim-one; echo before-vim-two"
wait_for 'pane_text "$oid" | grep -q before-vim-two' 10 || fail AC4 "the shell did not print"
printf 'line-in-file\n' > "$keel_dir/f.txt"
pane_run "$buf" "vim -u NONE -N $keel_dir/f.txt"
wait_for 'pane_all "$oid" | grep -q line-in-file' 10 || { pane_text "$oid" >&2; fail AC4 "vim did not draw"; }
keel write --raw "$oid" "ihello-from-insert" >/dev/null
keel write --raw "$oid" $'\e' >/dev/null
wait_for 'pane_all "$oid" | grep -q hello-from-insert' 10 || fail AC4 "vim did not take the insert"
sleep 1; before=$(pane_all "$oid")

detach_pane "$oid" || fail AC4 "no pane after the detach"
wait_for 'pane_all "$oid" | grep -q hello-from-insert' 10 || { pane_text "$oid" >&2; fail AC4 "the vim screen is not back"; }
after=$(pane_all "$oid")
[ "$before" = "$after" ] || { diff <(echo "$before") <(echo "$after") >&2; fail AC4 "the screen differs after reattach"; }
echo "AC4: same screen after reattach ($(echo "$after" | wc -l | tr -d ' ') lines)"

# still usable: another insert, then quit without saving
keel write --raw "$oid" "oSECOND-LINE" >/dev/null
keel write --raw "$oid" $'\e' >/dev/null
wait_for 'pane_all "$oid" | grep -q SECOND-LINE' 10 || fail AC4 "vim no longer takes keys"
keel write --raw "$oid" $':q!\r' >/dev/null
wait_for 'pane_all "$oid" | grep -q before-vim-two && ! pane_all "$oid" | grep -q SECOND-LINE' 10 \
  || { pane_all "$oid" >&2; fail AC4 "no shell after :q!"; }
pane_all "$oid" | grep -q before-vim-one || fail AC4 "the lines printed before vim are gone"
pane_run "$buf" "echo shell-works-$$"
wait_for "pane_text $oid | grep -q shell-works-$$" 10 || fail AC4 "the shell does not answer after vim"
pass AC4
