#!/bin/bash
# AC30 (AC5a and AC5b): the owner restarts under a running Emacs.  A and S are a
# set in alpha on screen beside notes.txt; B, an agent with its hook identity,
# is on screen too; L is a lone shell in beta.  The owner is stopped and started
# empty while the test Emacs runs: the sync leaves every window as it was, each
# dead pane still shows its last lines, and the four terminals are rows that
# are not running.  Then `R' on L's row starts it again (its old title kept);
# mail to B, sent from L's new pane, wakes B (`claude --resume <id>' typed) and
# the new pane takes B's dead pane's place; `k' on S drops S from the set.
# The command runs a real `claude' with CLAUDE_CONFIG_DIR at a scratch
# directory, as AC20 does.  Mail after a reboot, before any `R', is Task 10's
# unit test; AC20 is not extended.
. "$(dirname "$0")/lib.sh"
keel_begin AC30
ev '(require (quote ace-window))' >/dev/null
make_repo "$keel_dir/alpha"; make_repo "$keel_dir/beta"
: > "$keel_dir/notes.txt"

# --- helpers of this script ---------------------------------------------------
stub_yes() {
  ev '(progn (advice-add (quote yes-or-no-p) :override (lambda (&rest _) t) (quote ((name . keel-yes))))
             (advice-add (quote y-or-n-p) :override (lambda (&rest _) t) (quote ((name . keel-yes2)))) t)' >/dev/null
}
unstub_yes() {
  ev '(progn (advice-remove (quote yes-or-no-p) (quote keel-yes)) (advice-remove (quote y-or-n-p) (quote keel-yes2)) t)' >/dev/null
}
# alive_ids: the alive owner ids.
alive_ids() { keel list | awk 'NR>1 && $2=="alive"{print $1}'; }
# buf_of OWNER-ID: the pane buffer's name.
buf_of() { ev_with '(buffer-name (rsr/agent-keel--buffer-for-owner-id "@O@"))' O "$1" | tr -d '"'; }
# row_count: the number of terminal rows on the dashboard.
row_count() {
  ev '(with-current-buffer "*Agent Sessions*"
        (let ((n 0))
          (magit-map-sections (lambda (s) (when (eq (oref s type) (quote rsr/agent-session-row)) (setq n (1+ n))))
                              magit-root-section)
          n))'
}
# edges_of RECORD: the window edges of a win_record, one per line.
edges_of() { echo "$1" | sed 's/.* (/(/'; }
# lost_has OID...: every OID is in the lost list.
lost_has() { local o; for o in "$@"; do case " $(lost_ids) " in *" $o "*) ;; *) return 1 ;; esac; done; }

# --- the terminals -------------------------------------------------------------
new_shell "$keel_dir/alpha" || fail AC30 "no shell in alpha"; oa=$oid; ba=$buf; sa=$sid
split_below "$ba" || fail AC30 "no second shell in alpha"; os=$oid; bs=$buf; ss=$sid
[ "$(set_of "$ba")" = "$(set_of "$bs")" ] && [ "$(set_of "$ba")" != nil ] || fail AC30 "A and S are not a set"
new_shell "$keel_dir/beta" || fail AC30 "no shell in beta"; ol=$oid; bl=$buf; sl=$sid
new_shell "$KEEL_PROJECT"  || fail AC30 "no agent shell"; ob=$oid; bb=$buf; sb=$sid

asid=$(uuidgen | tr A-Z a-z)
mkdir -p "$keel_dir/claude/projects/x"; echo '{}' > "$keel_dir/claude/projects/x/$asid.jsonl"
ev "(progn (setenv \"CLAUDE_CONFIG_DIR\" \"$keel_dir/claude\") t)" >/dev/null
printf '{"hook_event_name":"SessionStart","session_id":"%s","cwd":"%s"}' "$asid" "$KEEL_PROJECT" > "$keel_dir/hook.json"
ev "(rsr/agent-hook-notify \"$sb\" \"claude\" \"$keel_dir/hook.json\")" >/dev/null
printf '{"hook_event_name":"UserPromptSubmit","session_id":"%s","cwd":"%s"}' "$asid" "$KEEL_PROJECT" > "$keel_dir/hook2.json"
ev "(rsr/agent-hook-notify \"$sb\" \"claude\" \"$keel_dir/hook2.json\")" >/dev/null
# B's title and folder, as AC19 does; L's title through the log
ev_with '(with-current-buffer "@B@" (setq-local rsr/agent-session-title-override "agent-title") (rsr/agent-sessions--log-title (current-buffer)) t)' B "$bb" >/dev/null
ev_with '(let* ((s (rsr/agent-sessions--session-for-id "@S@")) (f (rsr/agent-sessions--folder-create "ac30-folder" (rsr/agent-sessions--session-repo s)))) (rsr/agent-sessions--folder-set s (plist-get f :id)) t)' S "$sb" >/dev/null
folder_before=$(ev_with '(format "%s" (rsr/agent-sessions--folder-for-session (rsr/agent-sessions--session-for-id "@S@")))' S "$sb")
[ "$folder_before" != nil ] || fail AC30 "B has no folder"
ev_with '(with-current-buffer "@B@" (setq-local rsr/agent-session-title "l-title") (rsr/agent-sessions--log-title (current-buffer)) t)' B "$bl" >/dev/null
pane_run "$ba" "echo last-a-$$"; pane_run "$bs" "echo last-s-$$"; pane_run "$bl" "echo last-l-$$"; pane_run "$bb" "echo last-b-$$"
wait_for "pane_text \"$ba\" | grep -q last-a-$$ && pane_text \"$bs\" | grep -q last-s-$$ && pane_text \"$bl\" | grep -q last-l-$$ && pane_text \"$bb\" | grep -q last-b-$$" 10 \
  || { for b in "$ba" "$bs" "$bl" "$bb"; do pane_text "$b" >&2; done; fail AC30 "the shells did not print"; }

# --- on screen: notes.txt, then A and S beside it, then B ----------------------
main_only
ev "(progn (switch-to-buffer (find-file-noselect \"$keel_dir/notes.txt\"))
           (set-window-buffer (split-window (selected-window) nil 'right) (get-buffer-create \"*scratch*\"))
           (display-buffer-in-side-window (get-buffer \"*Agent Sessions*\") '((side . left) (slot . 0))) t)" >/dev/null
pick_window '*scratch*'; dash_key "$sa" RET; sleep 0.5
[ "$(shown notes.txt)" = t ] || fail AC30 "no notes window beside the set"
pick_split "$ba"; dash_key "$sb" o; sleep 0.5
for b in "$ba" "$bs" "$bb"; do [ "$(shown "$b")" = t ] || fail AC30 "$b is not on screen: $(shown_panes)"; done
rec0=$(win_record)
echo "AC30: windows before the restart:"; echo "$rec0"
text_a=$(pane_text "$ba"); text_s=$(pane_text "$bs"); text_l=$(pane_text "$bl"); text_b=$(pane_text "$bb")

# --- the owner restarts under the running Emacs --------------------------------
sleep 2
owner_restart || fail AC30 "the owner did not start again"
[ "$(keel_alive)" = 0 ] || fail AC30 "the new owner is not empty: $(keel list)"
ev '(progn (rsr/agent-keel--sync) (rsr/agent-sessions-list) t)' >/dev/null
sleep 1
ev "(rsr/agent-keel--sync)" >/dev/null
[ "$(win_record)" = "$rec0" ] || { diff <(echo "$rec0") <(win_record) >&2; fail AC30 "the windows changed at the sync"; }
for pair in "a:$ba:$text_a" "s:$bs:$text_s" "l:$bl:$text_l" "b:$bb:$text_b"; do
  k=${pair%%:*}; r=${pair#*:}; b=${r%%:*}
  pane_text "$b" | grep -q "last-$k-$$" || fail AC30 "pane $k no longer shows its last line"
done
wait_for '[ -n "$(lost_ids)" ]' 20 || fail AC30 "no not-running rows"
lost_has "$oa" "$os" "$ol" "$ob" || fail AC30 "A, S, L and B are not all lost: $(lost_ids)"
[ "$(echo $(lost_ids) | wc -w | tr -d ' ')" = 4 ] || fail AC30 "not four lost terminals: $(lost_ids)"
[ "$(row_count)" = 4 ] || fail AC30 "the dashboard has $(row_count) rows, wanted 4"
for s in "$sa" "$ss" "$sl" "$sb"; do
  [ "$(lost_row_p "$s")" = t ] || fail AC30 "row $s is not lost"
done
[ "$(keel_alive)" = 0 ] || fail AC30 "something started: $(keel list)"
[ "$(win_record)" = "$rec0" ] || fail AC30 "the windows changed"

# --- (1) AC5a: R on the lone row ------------------------------------------------
dash_key "$sl" R
wait_for '[ "$(keel_alive)" = 1 ]' 10 || fail AC30 "R on L did not start a terminal: $(keel list)"
nl=$(alive_ids | head -1)
wait_for "[ \"\$(lost_row_p $sl)\" = nil ]" 10 || fail AC30 "L's row is still not running after R"
nbl=$(buf_of "$nl"); nsl=$(row_id "$nbl")
[ -n "$nsl" ] || fail AC30 "L's new pane has no dashboard id"
t=$(ev_with '(buffer-local-value (quote rsr/agent-session-title) (get-buffer "@B@"))' B "$nbl" | tr -d '"')
[ "$t" = l-title ] || fail AC30 "L's new pane has the title [$t], wanted l-title"
[ "$(row_count)" = 4 ] || fail AC30 "after R the dashboard has $(row_count) rows, wanted 4"
[ "$(win_record)" = "$rec0" ] || { diff <(echo "$rec0") <(win_record) >&2; fail AC30 "R on L moved a window"; }

# --- (2) AC5b: mail to the lost agent, from L's new (live, tracked) pane --------
ev_with '(rsr/agent-orchestration-send "@F@" "@T@" "status" "wake" "body" "" "")' F "$nsl" T "$asid" | grep -q 'Sent' \
  || fail AC30 "the mail was not sent"
wait_for '[ "$(keel_alive)" = 2 ]' 20 || fail AC30 "the mail did not wake B: $(keel list)"
nb=$(alive_ids | grep -vxF "$nl" | head -1)
nbb=$(buf_of "$nb")
wait_for "pane_all $nb | tr -d ' \n' | grep -q claude--resume$asid && pane_all $nb | grep -q wake" 20 \
  || { pane_all "$nb" >&2; fail AC30 "B's new pane has no claude --resume $asid and wake typed"; }
nsb=$(row_id "$nbb")
rows_b=$(ev '(with-current-buffer "*Agent Sessions*" (how-many "agent-title" (point-min) (point-max)))')
[ "$rows_b" = 1 ] || fail AC30 "B has $rows_b rows with its title, wanted 1"
[ "$(lost_row_p "$sb")" = nil ] || fail AC30 "B's row is still not running"
t=$(ev_with '(with-current-buffer "@B@" (or rsr/agent-session-title-override rsr/agent-session-title))' B "$nbb" | tr -d '"')
[ "$t" = agent-title ] || fail AC30 "B's new pane has the title [$t]"
folder=$(ev_with '(format "%s" (rsr/agent-sessions--folder-for-session (rsr/agent-sessions--session-for-id "@S@")))' S "$nsb")
[ "$folder" = "$folder_before" ] || fail AC30 "B's folder after: $folder, before: $folder_before"
[ "$(row_count)" = 4 ] || fail AC30 "after the mail the dashboard has $(row_count) rows, wanted 4"
lost_has "$oa" "$os" || fail AC30 "A and S are no longer lost: $(lost_ids)"
[ "$(echo $(lost_ids) | wc -w | tr -d ' ')" = 2 ] || fail AC30 "lost is not A and S only: $(lost_ids)"
# B's dead pane, on screen, is replaced in its window by the new pane
[ "$(shown "$bb")" = nil ] || fail AC30 "B's dead pane is still on screen"
[ "$(shown "$nbb")" = t ] || fail AC30 "B's new pane is not on screen: $(shown_panes)"
want=$(echo "$rec0" | awk -v o="$bb" -v n="$nbb" 'index($0, o " ") == 1 { $0 = n substr($0, length(o) + 1) } 1')
[ "$(win_record)" = "$want" ] || { diff <(echo "$want") <(win_record) >&2; fail AC30 "the windows differ after the mail"; }

# --- (3) k on S ------------------------------------------------------------------
stub_yes
dash_key "$ss" k
unstub_yes
[ "$(dash_goto "$ss" && echo t || echo nil)" = nil ] || fail AC30 "S's row is still on the dashboard after k"
[ "$(ev "(and (get-buffer \"$bs\") t)")" = nil ] || fail AC30 "S's dead buffer is still there"
[ "$(set_of "$ba")" = nil ] || fail AC30 "A is still in a set: $(set_of "$ba")"
[ "$(shown "$ba")" = t ] || fail AC30 "A's dead pane left its window"
pass AC30
