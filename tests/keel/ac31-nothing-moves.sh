#!/bin/bash
# AC31 (AC10): nothing else moves.  A and S are a set on screen beside
# notes.txt.  A spawn, a hook event, a sync that adopts a terminal, a layout
# save and `R' on a not-running row in another workspace each leave every
# window as it was.  Only the spawn, the adoption and `R' change the owner's list.
. "$(dirname "$0")/lib.sh"
keel_begin AC31
emacs_env
ev '(require (quote ace-window))' >/dev/null
make_repo "$keel_dir/alpha"; make_repo "$keel_dir/beta"
: > "$keel_dir/notes.txt"

new_shell "$keel_dir/alpha" || fail AC31 "no shell in alpha"; oa=$oid; ba=$buf; sa=$sid
split_below "$ba" || fail AC31 "no second shell in alpha"; os=$oid; bs=$buf; ss=$sid
[ "$(set_of "$ba")" = "$(set_of "$bs")" ] && [ "$(set_of "$ba")" != nil ] || fail AC31 "A and S are not a set"
main_only
ev "(progn (switch-to-buffer (find-file-noselect \"$keel_dir/notes.txt\"))
           (set-window-buffer (split-window (selected-window) nil 'right) (get-buffer-create \"*scratch*\"))
           (display-buffer-in-side-window (get-buffer \"*Agent Sessions*\") '((side . left) (slot . 0))) t)" >/dev/null
pick_window '*scratch*'; dash_key "$sa" RET; sleep 0.5
[ "$(shown notes.txt)" = t ] || fail AC31 "no notes window beside the set"
[ "$(shown "$ba")" = t ] && [ "$(shown "$bs")" = t ] || fail AC31 "A and S are not both on screen: $(shown_panes)"
rec=$(win_record); ids=$(keel_ids | sort)
echo "AC31: windows:"; echo "$rec"
same_windows() { # STEP
  [ "$(win_record)" = "$rec" ] || { diff <(echo "$rec") <(win_record) >&2; fail AC31 "the windows changed: $1"; }
}
same_ids() { [ "$(keel_ids | sort)" = "$ids" ] || fail AC31 "the owner's list changed: $1"; }

# (1) a spawn
ev "(rsr/agent-sessions-launch-spawn \"$sa\" nil \"$keel_dir/alpha\" \"w\" \"\" \"spawn test\" \"sleep 30\" nil t \"test\")" >/dev/null
wait_for '[ "$(keel_ids | wc -l | tr -d " ")" -gt "$(echo "$ids" | grep -c .)" ]' 10 || fail AC31 "the spawn started nothing"
sleep 1
[ "$(keel_ids | sort | wc -l | tr -d ' ')" = $(( $(echo "$ids" | grep -c .) + 1 )) ] || fail AC31 "the spawn did not add exactly one terminal"
same_windows spawn
ids=$(keel_ids | sort); rec=$(win_record)

# (2) a hook event on A's row
asid=$(uuidgen | tr A-Z a-z)
printf '{"hook_event_name":"SessionStart","session_id":"%s","cwd":"%s"}' "$asid" "$keel_dir/alpha" > "$keel_dir/hook.json"
ev "(rsr/agent-hook-notify \"$sa\" \"claude\" \"$keel_dir/hook.json\")" >/dev/null
sleep 1
same_windows "hook event"; same_ids "hook event"

# (3) a sync that adopts a terminal
keel start --cwd "$keel_dir/alpha" -- /bin/zsh -l >/dev/null || fail AC31 "keel start failed"
ev "(rsr/agent-keel--sync)" >/dev/null
sleep 1
same_windows "adoption"
[ "$(keel_ids | sort | wc -l | tr -d ' ')" = $(( $(echo "$ids" | grep -c .) + 1 )) ] || fail AC31 "the adoption changed the list by more than one"
ids=$(keel_ids | sort); rec=$(win_record)

# (4) a layout save
ev "(rsr/agent-keel-save-layout)" >/dev/null
sleep 1
same_windows "layout save"; same_ids "layout save"

# (5) R on a not-running row in another workspace.
db=$keel_dir/agent-sessions.db
now=$(date +%s)
sqlite3 "$db" "INSERT INTO keel_terminals (owner_id, id, group_name, cwd, title, status, updated_at, instance, ended)
               VALUES ('lostb-owner', 'lostb', 'ac31-lost', '$keel_dir/beta', 'lostb', 'stopped', $now, 'old', 0);
               INSERT INTO sessions (emacs_sid, agent_type, worktree, opened_at)
               VALUES ('lostb', NULL, '$keel_dir/beta', $now);" || fail AC31 "could not insert the not-running row"
# Give the lost shell a member row, then reconcile and redraw the dashboard.
[ "$(ev_with '(let ((workspace (rsr/agent-workspace--create "ac31-lost" "@D@")))
                 (rsr/agent-workspace--member-set (rsr/agent-keel--owner-key "lostb-owner") workspace)
                 (rsr/agent-keel--reconcile-records (mapcar (lambda (tm) (alist-get (quote id) tm)) (rsr/agent-keel-list)) nil)
                 (rsr/agent-sessions--refresh-if-visible) t)' D "$(elisp_str "$keel_dir/beta")")" = t ] \
  || fail AC31 "could not register the not-running shell in its workspace"
alive=$(keel_alive)
dash_key lostb R || fail AC31 "no row lostb on the dashboard"
wait_for "[ \"\$(keel_alive)\" -gt $alive ]" 10 || fail AC31 "R on lostb started nothing: $(keel list)"
sleep 1
same_windows "R on a not-running row"
pass AC31
