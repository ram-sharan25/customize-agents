#!/bin/bash
# AC17: from a coordinator pane, `emacs-agent spawn` starts a real Claude worker
# under the owner without rearranging Emacs's windows, the worker's `done`
# reaches the coordinator's inbox, and `agent-launch` (--child, --top) opens
# rows through Emacs and never touches the user's tmux.
. "$(dirname "$0")/lib.sh"
keel_begin AC17
emacs_env
proj=$KEEL_PROJECT
test_project "$proj"
mkdir -p "$keel_dir/out"; echo "check the build" > "$keel_dir/brief.md"

new_shell "$proj" || fail AC17 "no coordinator shell"
c_oid=$oid; c_buf=$buf; c_sid=$sid
windows() { ev "(prin1-to-string (mapcar #'buffer-name (mapcar #'window-buffer (window-list))))"; }
nsessions() { ev "(hash-table-count rsr/agent-session-id->buffer)" | tr -d '"'; }
w_before=$(windows)

# --- spawn -------------------------------------------------------------------
pane_run "$c_buf" "emacs-agent spawn --type claude --worktree $proj --task 'reply done' > $keel_dir/spawn.out 2>&1"
wait_for "grep -q '^Spawned' $keel_dir/spawn.out" 30 || { cat "$keel_dir/spawn.out" >&2; fail AC17 "spawn did not report"; }
w_sid=$(sed -n 's/^Spawned \([^ ]*\) .*/\1/p' "$keel_dir/spawn.out")
[ -n "$w_sid" ] || fail AC17 "no worker id in: $(cat "$keel_dir/spawn.out")"
w_after=$(windows)
[ "$w_before" = "$w_after" ] || fail AC17 "the window layout changed: $w_before -> $w_after"
w_buf=$(ev "(buffer-name (gethash \"$w_sid\" rsr/agent-session-id->buffer))" | tr -d '"')
parent=$(ev "(buffer-local-value 'rsr/agent-orchestration-coordinator (get-buffer \"$w_buf\"))" | tr -d '"')
[ "$parent" = "$c_sid" ] || fail AC17 "the worker's parent is '$parent', not $c_sid"
echo "AC17: worker $w_sid in $w_buf, parent $parent, windows unchanged"

# Only the first run in $KEEL_PROJECT is asked to trust it: answer it then.
wait_for "pane_text '$w_buf' | grep -q 'Quick safety check'" 60 && {
  ev "(rsr/agent-sessions--terminal-send (get-buffer \"$w_buf\") \"\\e[B\")" >/dev/null; }
done_count() { ev "(length (seq-filter (lambda (m) (equal (plist-get m :type) \"done\")) (rsr/agent-orchestration--messages \"$c_sid\")))" | tr -d '"'; }
wait_for '[ "$(done_count)" -ge 1 ]' 240 || { pane_text "$w_buf" >&2; fail AC17 "the worker's done never reached the coordinator's inbox"; }
echo "AC17: done in the coordinator's inbox; unread now: $(ev "(length (rsr/agent-orchestration--pending \"$c_sid\" nil))" | tr -d '"')"
w_after=$(windows)
[ "$w_before" = "$w_after" ] || fail AC17 "the window layout changed after the worker's report: $w_before -> $w_after"

# --- agent-launch ------------------------------------------------------------
n0=$(nsessions)
pane_run "$c_buf" "agent-launch --child --skill understand --slug t --dir $keel_dir/out --brief $keel_dir/brief.md --no-focus > $keel_dir/l1.out 2>&1; echo rc=\$? >> $keel_dir/l1.out"
wait_for "grep -q '^rc=' $keel_dir/l1.out" 30 || { cat "$keel_dir/l1.out" >&2; fail AC17 "child launch did not finish"; }
grep -q '^rc=0' "$keel_dir/l1.out" && grep -q '^via: *emacs' "$keel_dir/l1.out" || { cat "$keel_dir/l1.out" >&2; fail AC17 "child launch: not 'via: emacs'"; }
n1=$(nsessions)
[ "$n1" -gt "$n0" ] || fail AC17 "no row for the child ($n0 -> $n1)"
pane_run "$c_buf" "agent-launch --top --skill understand --task $proj > $keel_dir/l2.out 2>&1; echo rc=\$? >> $keel_dir/l2.out"
wait_for "grep -q '^rc=' $keel_dir/l2.out" 30 || { cat "$keel_dir/l2.out" >&2; fail AC17 "top launch did not finish"; }
grep -q '^rc=0' "$keel_dir/l2.out" && grep -q '^via: *emacs' "$keel_dir/l2.out" || { cat "$keel_dir/l2.out" >&2; fail AC17 "top launch: not 'via: emacs'"; }
n2=$(nsessions)
[ "$n2" -gt "$n1" ] || fail AC17 "no row for the top-level session ($n1 -> $n2)"
grep -h '^via:' "$keel_dir/l1.out" "$keel_dir/l2.out"
w_after=$(windows)
[ "$w_before" = "$w_after" ] || fail AC17 "the window layout changed after agent-launch"

# Nothing of this run on the user's tmux server.
mine=$(scrub tmux list-windows -a -F '#{session_name}:#{window_id} #{pane_current_path} #{pane_start_command}' 2>/dev/null | grep -F -e "$keel_dir" -e "$KEEL_TMUX_SOCKET" -e "$KEEL_PROJECT" || true)
[ -z "$mine" ] || fail AC17 "windows of this run on the user's tmux: $mine"
pass AC17
