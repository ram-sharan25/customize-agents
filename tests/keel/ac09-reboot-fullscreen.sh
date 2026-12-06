#!/bin/bash
# AC9: reboot replay of a full-screen program.  vim open in a shell when its
# terminal is killed (file kept); a new terminal started from it by
# `rsr/agent-keel-open' with the old one as its seed: the pane is not stuck in
# full-screen, the new shell works, and the old shell lines are above it.
. "$(dirname "$0")/lib.sh"
keel_begin AC9
printf 'line-in-file\n' > "$keel_dir/f.txt"
# A pane answers vim's terminal queries (with no viewer it never draws).
new_shell "$keel_dir/repo" || fail AC9 "no shell"
pane_run "$buf" "echo before-vim-one; echo before-vim-two"
wait_for 'pane_text "$oid" | grep -q before-vim-two' 10 || fail AC9 "the shell did not print"
pane_run "$buf" "vim -u NONE -N $keel_dir/f.txt"
wait_for 'pane_all "$oid" | grep -q line-in-file' 15 || fail AC9 "vim did not draw"
old=$oid
# The reboot: the program ends by a signal from outside keel, the file stays.
# Not `keel kill`: that is an explicit kill, which the dashboard answers by
# forgetting the terminal and its file; a signal leaves the stopped row.
pid=$(keel list | awk -v id="$old" '$1==id { for (i = 2; i <= NF; i++) if ($i ~ /^pid=/) print substr($i, 5) }')
[ -n "$pid" ] || fail AC9 "no pid for $old"
kill -HUP "$pid"
wait_for 'keel list | grep -q "^$old ended"' 5 || fail AC9 "$old did not end"
sleep 2
keel list | grep -q "^$old ended" || fail AC9 "the dashboard forgot $old: a signal is not a kill"
ev "(let ((rsr/agent-keel--seed \"$old\")) (rsr/agent-keel-open \"$keel_dir/repo\" \"ac9-pane\") t)" >/dev/null
wait_for '[ "$(ev "(and (get-buffer \"ac9-pane\") t)")" = t ]' 10 || fail AC9 "no new pane"
sleep 3
[ "$(ev '(with-current-buffer "ac9-pane" (format "%s" (ghostel-alt-screen-p)))' | tr -d '"')" = nil ] || fail AC9 "the pane is stuck in full-screen"
new=$(keel_ids | grep -vx "$old" | head -1)
keel write "$new" "echo new-shell-works" >/dev/null
wait_for 'pane_all "$new" | grep -q new-shell-works' 10 || { pane_all "$new" >&2; fail AC9 "the new shell does not answer"; }
if pane_all "$new" | grep -q before-vim-two; then
  echo "AC9: the old shell lines are above the new shell"
else
  echo "AC9: FAIL the old shell lines (before-vim-two) are not in the pane; the owner's replay has them: $(keel attach --replay-only $(keel_ids | grep -vx "$old" | head -1) | strings | grep -c before-vim-two) times"
  keel_cleanup; exit 1
fi
pass AC9
