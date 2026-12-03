#!/bin/bash
# AC20: reboot.  The owner is stopped and started empty (its terminals ended,
# their files kept, as a reboot leaves them), then a new test Emacs; the
# restore offers the last batch of sessions and, once confirmed, puts the layout
# back: each shell pane shows its old output above a fresh shell in the cwd it
# last had (one shell had cd'd to /tmp), each agent pane has `claude --resume
# <id>' typed.  The command runs a real `claude', but with CLAUDE_CONFIG_DIR
# pointing at a scratch directory (no account, nothing of ~/.claude touched).
# Terminal B is given its
# agent identity by the hook script's entry point, as AC19 does.
. "$(dirname "$0")/lib.sh"
keel_begin AC20
make_repo "$keel_dir/alpha"
new_shell "$keel_dir/alpha" || fail AC20 "no shell"; oa=$oid; ba=$buf; sa=$sid
new_shell "$KEEL_PROJECT"   || fail AC20 "no agent shell"; ob=$oid; bb=$buf; sb=$sid
# C: a second pane in alpha, by C-b %
ev_with "(progn (delete-other-windows) (switch-to-buffer \"@B@\") (call-interactively (key-binding (kbd \"C-b %\"))) t)" B "$ba" >/dev/null
wait_for '[ "$(keel_ids | wc -l | tr -d " ")" = 3 ]' 10 || fail AC20 "no third terminal"
oc=$(keel_ids | sort | grep -vxF -e "$oa" -e "$ob" | head -1)
bc=$(ev_with '(buffer-name (rsr/agent-keel--buffer-for-owner-id "@O@"))' O "$oc" | tr -d '"')
sleep 1.5
pane_run "$ba" "cd /tmp; echo old-line-a-$$"
pane_run "$bc" "echo old-line-c-$$"
asid=$(uuidgen | tr A-Z a-z)
# `R' offers only a conversation whose file exists; the Emacs is pointed at a
# scratch Claude directory holding one, so nothing of ~/.claude is touched.
mkdir -p "$keel_dir/claude/projects/x"; echo '{}' > "$keel_dir/claude/projects/x/$asid.jsonl"
ev "(progn (setenv \"CLAUDE_CONFIG_DIR\" \"$keel_dir/claude\") t)" >/dev/null
printf '{"hook_event_name":"SessionStart","session_id":"%s","cwd":"%s"}' "$asid" "$KEEL_PROJECT" > "$keel_dir/hook.json"
ev "(rsr/agent-hook-notify \"$sb\" \"claude\" \"$keel_dir/hook.json\")" >/dev/null
printf '{"hook_event_name":"UserPromptSubmit","session_id":"%s","cwd":"%s"}' "$asid" "$KEEL_PROJECT" > "$keel_dir/hook2.json"
ev "(rsr/agent-hook-notify \"$sb\" \"claude\" \"$keel_dir/hook2.json\")" >/dev/null
pane_run "$bb" "echo old-line-b-$$"
wait_for "pane_text $oa | grep -q old-line-a-$$ && pane_text $oc | grep -q old-line-c-$$ && pane_text $ob | grep -q old-line-b-$$" 10 || fail AC20 "the shells did not print"
# The adapter learns a shell's directory at its sync (every 60 s) and the exit
# record writes the last known one: run the sync now, as the timer would have.
ev '(rsr/agent-keel--sync)' >/dev/null
sleep 2
cwd_a=$(keel list | awk -v id="$oa" '$1==id{for(i=1;i<=NF;i++) if($i=="--"){print $(i-1)}}')
case "$cwd_a" in /tmp*|/private/tmp*) ;; *) fail AC20 "the owner does not know that shell went to /tmp (cwd $cwd_a)" ;; esac
wins_before=$(ev '(mapcar (function buffer-name) (seq-filter (function rsr/agent-keel-pane-p) (mapcar (function window-buffer) (window-list))))')
echo "AC20: before: windows $wins_before; cwd of A: $cwd_a"
sleep 2
emacs_stop

# The reboot: every program ends, the files stay, the owner starts empty.
for id in $(keel_ids); do keel kill "$id" >/dev/null 2>&1; done
sleep 1
ls "$keel_dir/state/terminals" | head -3
bash "$KEEL_SRC/scripts/test-owner.sh" stop "$keel_dir"
sleep 1
owner_start || fail AC20 "the owner did not start again"
[ "$(keel list | wc -l | tr -d ' ')" = 1 ] || fail AC20 "the new owner is not empty: $(keel list)"
echo "AC20: files after the owner restarted: $(ls "$keel_dir/state/terminals" | tr '\n' ' ')"
emacs_start || fail AC20 "Emacs did not start"
ev "(progn (setenv \"CLAUDE_CONFIG_DIR\" \"$keel_dir/claude\") t)" >/dev/null

ev "(cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)) ((symbol-function 'yes-or-no-p) (lambda (&rest _) t))) (rsr/agent-keel-restore-previous) t)" >/dev/null
echo "AC20: restore offered: $(ev '(and (get-buffer "*Agent Sessions Restore*") (with-current-buffer "*Agent Sessions Restore*" (buffer-string)))' | tr -s ' ' | head -c 600)"
sleep 3; : ev '(with-current-buffer "*Messages*" (buffer-substring-no-properties (max (point-min) (- (point-max) 1500)) (point-max)))' | sed 's/\\n/\
/g' >&2
wait_for '[ "$(keel_alive)" = 3 ]' 40 || { keel list >&2; fail AC20 "the restore did not start three terminals: $(keel_alive)"; }
sleep 8
# which owner id is which: by their cwd, what they show and what was typed
new_a=; new_b=
for id in $(keel_ids); do
  # typed into the pane (the command line wraps in a narrow pane: spaces and newlines are dropped)
  pane_all "$id" | tr -d ' \n' | grep -q "claude--resume$asid" && new_b=$id
  case "$(keel list | awk -v i="$id" '$1==i{for(k=1;k<=NF;k++) if($k=="--"){print $(k-1)}}')" in
    /tmp|/private/tmp) new_a=$id ;;
  esac
done
softfail=
soft() { echo "AC20: FAIL(soft) $1"; softfail="$softfail; $1"; }
[ -n "$new_b" ] || { for id in $(keel_ids); do pane_all "$id" >&2; done; fail AC20 "no pane has claude --resume $asid typed"; }
[ -n "$new_a" ] || fail AC20 "no restored shell started in /tmp (shell A had cd'd there)"
# a fresh shell that works, in the recorded cwd
pane_run "$(ev_with '(buffer-name (rsr/agent-keel--buffer-for-owner-id "@O@"))' O "$new_a" | tr -d '"')" "pwd; echo fresh-a-$$"
wait_for "pane_text $new_a | grep -q fresh-a-$$" 10 || fail AC20 "the restored shell A does not answer"
# the old output above the fresh prompt: every restored shell
for pair in "a:$new_a" "c:$(keel_ids | grep -vxF -e "$new_a" -e "$new_b" | head -1)"; do
  k=${pair%%:*}; o=${pair#*:}
  pane_all "$o" | grep -q "old-line-$k-$$" || soft "the old line of shell $k ('old-line-$k') is not in the restored pane's text (owner replay has it: $(keel attach --replay-only "$o" | strings | grep -c "old-line-$k"))"
done
wins_after=$(ev '(mapcar (function buffer-name) (seq-filter (function rsr/agent-keel-pane-p) (mapcar (function window-buffer) (window-list))))')
echo "AC20: after: windows $wins_after"
[ "$(echo "$wins_after" | wc -w | tr -d ' ')" = "$(echo "$wins_before" | wc -w | tr -d ' ')" ] || fail AC20 "the layout is not back: before $wins_before, after $wins_after"
[ -z "$softfail" ] || { echo "AC20: FAIL$softfail"; keel_cleanup; exit 1; }
pass AC20
