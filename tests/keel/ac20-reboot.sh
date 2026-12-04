#!/bin/bash
# AC20 (AC5 and AC12): the return after a reboot.  The owner is stopped and
# started empty (its terminals ended, their files kept, as a reboot leaves
# them), then a new test Emacs.  Nothing is started and nothing is shown: every
# terminal that was running is a not-running row on the dashboard (a lost
# terminal); one that was ended by hand (D) is not.  `R' on a row, or on a
# heading, restarts it: a shell in its last directory with its old output above
# a fresh prompt, an agent with `claude --resume <id>' typed.  The command runs
# a real `claude', but with CLAUDE_CONFIG_DIR pointing at a scratch directory
# (no account, nothing of ~/.claude touched).  Terminal B is given its agent
# identity by the hook script's entry point, as AC19 does.
. "$(dirname "$0")/lib.sh"
keel_need_src
keel_begin AC20
make_repo "$keel_dir/alpha"; make_repo "$keel_dir/beta"; make_repo "$keel_dir/gamma"
mkdir -p "$keel_dir/scratch"

# --- helpers of this script ---------------------------------------------------
# msg_mark: a marker in *Messages*; msg_has TEXT: TEXT was messaged since it.
msg_mark() { ev '(progn (message "ac20-mark") t)' >/dev/null; }
msg_has() {
  [ "$(ev_with '(with-current-buffer "*Messages*"
                   (save-excursion (goto-char (point-max))
                     (and (re-search-backward "ac20-mark" nil t) (search-forward "@T@" nil t) t)))' T "$1")" = t ]
}
# stub_yes / unstub_yes: both confirmation prompts answer yes.
stub_yes() {
  ev '(progn (advice-add (quote yes-or-no-p) :override (lambda (&rest _) t) (quote ((name . keel-yes))))
             (advice-add (quote y-or-n-p) :override (lambda (&rest _) t) (quote ((name . keel-yes2)))) t)' >/dev/null
}
unstub_yes() {
  ev '(progn (advice-remove (quote yes-or-no-p) (quote keel-yes)) (advice-remove (quote y-or-n-p) (quote keel-yes2)) t)' >/dev/null
}
# lost_field OWNER-ID FIELD: a field of OWNER-ID's lost entry.
lost_field() {
  ev_with '(format "%s" (plist-get (seq-find (lambda (e) (equal (plist-get e :owner-id) "@O@")) rsr/agent-keel--lost) :@F@))' O "$1" F "$2" | tr -d '"'
}
# row_lost_glyph SID: t when SID's dashboard row begins with the not-running mark.
row_lost_glyph() {
  ev_with '(with-current-buffer "*Agent Sessions*"
             (and (rsr/agent-sessions--goto-session-id "@S@")
                  (save-excursion
                    (beginning-of-line) (skip-chars-forward " \t")
                    (let ((f (get-text-property (point) (quote font-lock-face))))
                      (and (= (char-after) #x25cc)
                           (or (eq f (quote rsr/agent-session-status-not-running))
                               (and (listp f) (memq (quote rsr/agent-session-status-not-running) f))
                               ) t)))))' S "$1"
}
# heading_line NAME: the text of the first repository or folder heading naming NAME ("" when none).
heading_line() {
  ev_with '(with-current-buffer "*Agent Sessions*"
             (goto-char (point-min))
             (let (found)
               (while (and (not found) (not (eobp)))
                 (let ((s (magit-section-at))
                       (l (buffer-substring-no-properties (line-beginning-position) (line-end-position))))
                   (if (and s (memq (oref s type) (quote (rsr/agent-session-repo rsr/agent-session-folder)))
                            (string-search "@N@" l))
                       (setq found l)
                     (forward-line 1))))
               (or found "")))' N "$(elisp_str "$1")" | sed -e 's/^"//' -e 's/"$//'
}
# owner_cwd ID: the owner's directory for terminal ID.
owner_cwd() { keel list | awk -v i="$1" '$1==i{for(k=1;k<=NF;k++) if($k=="--"){print $(k-1)}}'; }
# new_alive_ids: the alive owner ids.
alive_ids() { keel list | awk 'NR>1 && $2=="alive"{print $1}'; }
# buf_of OWNER-ID: the pane buffer's name.
buf_of() { ev_with '(buffer-name (rsr/agent-keel--buffer-for-owner-id "@O@"))' O "$1" | tr -d '"'; }

# --- the terminals -------------------------------------------------------------
# A and C: a set in alpha (C-b " from A); B: an agent in $KEEL_PROJECT; D in beta; E in gamma.
new_shell "$keel_dir/alpha" || fail AC20 "no shell in alpha"; oa=$oid; ba=$buf; sa=$sid
split_below "$ba" || fail AC20 "no second shell in alpha"; oc=$oid; bc=$buf; sc=$sid
[ "$(set_of "$ba")" = "$(set_of "$bc")" ] && [ "$(set_of "$ba")" != nil ] || fail AC20 "A and C are not a set"
new_shell "$KEEL_PROJECT"   || fail AC20 "no agent shell"; ob=$oid; bb=$buf; sb=$sid
new_shell "$keel_dir/beta"  || fail AC20 "no shell in beta"; od=$oid; bd=$buf; sd=$sid
new_shell "$keel_dir/gamma" || fail AC20 "no shell in gamma"; oe=$oid; be=$buf; se=$sid

pane_run "$ba" "cd /tmp; echo old-line-a-$$"
pane_run "$bc" "cd $keel_dir/scratch; echo old-line-c-$$"
asid=$(uuidgen | tr A-Z a-z)
# `R' offers only a conversation whose file exists; the Emacs is pointed at a
# scratch Claude directory holding one, so nothing of ~/.claude is touched.
mkdir -p "$keel_dir/claude/projects/x"; echo '{}' > "$keel_dir/claude/projects/x/$asid.jsonl"
ev "(progn (setenv \"CLAUDE_CONFIG_DIR\" \"$keel_dir/claude\") t)" >/dev/null
printf '{"hook_event_name":"SessionStart","session_id":"%s","cwd":"%s"}' "$asid" "$KEEL_PROJECT" > "$keel_dir/hook.json"
ev "(rsr/agent-hook-notify \"$sb\" \"claude\" \"$keel_dir/hook.json\")" >/dev/null
printf '{"hook_event_name":"UserPromptSubmit","session_id":"%s","cwd":"%s"}' "$asid" "$KEEL_PROJECT" > "$keel_dir/hook2.json"
ev "(rsr/agent-hook-notify \"$sb\" \"claude\" \"$keel_dir/hook2.json\")" >/dev/null
# B in a folder, as AC19 does
ev_with '(let* ((s (rsr/agent-sessions--session-for-id "@S@")) (f (rsr/agent-sessions--folder-create "ac20-folder" (rsr/agent-sessions--session-repo s)))) (rsr/agent-sessions--folder-set s (plist-get f :id)) t)' S "$sb" >/dev/null
pane_run "$bb" "echo old-line-b-$$"
wait_for "pane_text $oa | grep -q old-line-a-$$ && pane_text $oc | grep -q old-line-c-$$ && pane_text $ob | grep -q old-line-b-$$" 10 || fail AC20 "the shells did not print"
# No sync is run: the exit record must ask the owner for each directory itself.
sleep 2
case "$(owner_cwd "$oa")" in /tmp*|/private/tmp*) ;; *) fail AC20 "the owner does not know A went to /tmp (cwd $(owner_cwd "$oa"))" ;; esac
case "$(owner_cwd "$oc")" in */scratch) ;; *) fail AC20 "the owner does not know C went to scratch (cwd $(owner_cwd "$oc"))" ;; esac
rm -rf "$keel_dir/scratch"

# D is ended by hand from the dashboard: it leaves the owner and is not offered after the reboot.
ev '(progn (rsr/agent-sessions-list) t)' >/dev/null
stub_yes
dash_key "$sd" k
unstub_yes
wait_for "! keel_ids | grep -qxF $od" 10 || fail AC20 "D is still on the owner after k: $(keel_ids | tr '\n' ' ')"
sleep 2
emacs_stop

# --- the reboot: every program ends, the files stay, the owner starts empty ----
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
ev '(progn (rsr/agent-sessions-list) t)' >/dev/null

# --- AC5: four lost rows, nothing started, nothing shown ------------------------
wait_for '[ -n "$(lost_ids)" ]' 20
lost=$(lost_ids)
echo "AC20: lost: $lost"
[ "$(echo $lost | wc -w | tr -d ' ')" = 4 ] || fail AC20 "not four lost terminals (lost: $lost)"
for o in "$oa" "$oc" "$ob" "$oe"; do
  case " $lost " in *" $o "*) ;; *) fail AC20 "owner id $o is not lost (lost: $lost)" ;; esac
done
case " $lost " in *" $od "*) fail AC20 "D, ended by hand, is lost: $lost" ;; esac
[ -n "$(heading_line alpha)" ] || fail AC20 "no alpha heading"
[ -n "$(heading_line gamma)" ] || fail AC20 "no gamma heading"
[ -n "$(heading_line "${KEEL_PROJECT##*/}")" ] || fail AC20 "no heading for the project repository"
[ -z "$(heading_line beta)" ] || fail AC20 "a beta heading (D's repository has no row): $(heading_line beta)"
[ "$(ev '(with-current-buffer "*Agent Sessions*" (how-many (char-to-string #x25cc) (point-min) (point-max)))')" = 4 ] \
  || fail AC20 "the dashboard does not show four not-running marks"
[ "$(keel_alive)" = 0 ] || fail AC20 "something was started: $(keel list)"
[ -z "$(shown_panes)" ] || fail AC20 "a pane is on screen: ($(shown_panes))"
sleep 3
[ "$(keel_alive)" = 0 ] && [ -z "$(shown_panes)" ] || fail AC20 "something started or appeared after 3 s"

# --- AC12: the rows say so, RET says so, folders count, N skips -----------------
la=$(lost_field "$oa" id); lc=$(lost_field "$oc" id); lb=$(lost_field "$ob" id); le=$(lost_field "$oe" id)
for s in "$la" "$lc" "$lb" "$le"; do
  [ "$(row_lost_glyph "$s")" = t ] || fail AC20 "row $s does not show the not-running mark: $(row_glyph "$s")"
done
msg_mark
dash_key "$la" RET
msg_has "Not running" || fail AC20 "RET on a lost row does not say \"Not running\""
[ "$(keel_alive)" = 0 ] || fail AC20 "RET on a lost row started something"
[[ "$(heading_line ac20-folder)" == *"(0)"* ]] || fail AC20 "the folder heading does not read (0): $(heading_line ac20-folder)"
# N from the top lands on no lost row
dash_select
ev '(with-current-buffer "*Agent Sessions*" (goto-char (point-min)) t)' >/dev/null
for i in 1 2 3; do
  ev '(with-current-buffer "*Agent Sessions*" (condition-case nil (call-interactively (key-binding (kbd "N"))) (error nil)) t)' >/dev/null
  on=$(ev '(with-current-buffer "*Agent Sessions*" (let ((r (rsr/agent-sessions--session-at-point))) (if r (plist-get r :id) "none")))' | tr -d '"')
  case " $la $lc $lb $le " in *" $on "*) fail AC20 "N stopped on the lost row $on" ;; esac
done

# C: restarts in the repository's directory (its scratch directory is gone)
dash_key "$lc" R
wait_for '[ "$(keel_alive)" = 1 ]' 10 || fail AC20 "R on C did not start one terminal: $(keel list)"
sleep 2
nc=$(alive_ids | head -1)
case "$(owner_cwd "$nc")" in */"${keel_dir##*/}"/alpha) ;; *) fail AC20 "C restarted in $(owner_cwd "$nc"), wanted $keel_dir/alpha" ;; esac
# A: in /tmp, its old line above a fresh prompt
dash_key "$la" R
wait_for '[ "$(keel_alive)" = 2 ]' 10 || fail AC20 "R on A did not start a second terminal: $(keel list)"
# R again at once: nothing more starts
dash_key "$la" R || true
sleep 3
[ "$(keel_alive)" = 2 ] || fail AC20 "the second R on A started another terminal: $(keel list)"
na=$(alive_ids | grep -vxF "$nc" | head -1)
case "$(owner_cwd "$na")" in /tmp|/private/tmp) ;; *) fail AC20 "A restarted in $(owner_cwd "$na"), wanted /tmp" ;; esac
wait_for "pane_all $na | grep -q old-line-a-$$" 10 || fail AC20 "the old line of A is not in its restarted pane"
[ -n "$(pane_all "$na" | awk -v m="old-line-a-$$" 'index($0,m){f=NR} NF && f && NR>f{print "x"; exit}')" ] \
  || fail AC20 "no fresh prompt below A's old line"
case " $(lost_ids) " in *" $ob "*) ;; *) fail AC20 "B is no longer lost after A and C were restarted: $(lost_ids)" ;; esac

# B: by its repository's heading; its folder heading counts it once it runs
msg_mark
dash_heading_key "${KEEL_PROJECT##*/}" R || fail AC20 "no heading for the project repository"
wait_for '[ "$(keel_alive)" = 3 ]' 6 || fail AC20 "R on the project heading did not restart B within 6 s: $(keel list)"
nb=$(alive_ids | grep -vxF -e "$nc" -e "$na" | head -1)
wait_for "pane_all $nb | tr -d ' \n' | grep -q claude--resume$asid" 15 \
  || { pane_all "$nb" >&2; fail AC20 "B's pane has no claude --resume $asid typed"; }
# the restarted row joins its folder a moment after its pane opens
wait_for '[[ "$(heading_line ac20-folder)" == *"(1)"* ]]' 15 \
  || fail AC20 "the folder heading does not read (1): $(heading_line ac20-folder)"
msg_mark
dash_heading_key "${KEEL_PROJECT##*/}" R || fail AC20 "no heading for the project repository (second R)"
msg_has "Nothing to restart" || fail AC20 "R on the heading again does not say \"Nothing to restart\""
[ "$(keel_alive)" = 3 ] || fail AC20 "the second R on the heading started something: $(keel list)"

# RET on A: A and C in two windows, in the old places
main_only
ev "(progn (switch-to-buffer \"*scratch*\") (display-buffer-in-side-window (get-buffer \"*Agent Sessions*\") '((side . left) (slot . 0))) t)" >/dev/null
pick_window '*scratch*'
ba2=$(buf_of "$na"); bc2=$(buf_of "$nc")
dash_key "$(row_id "$ba2")" RET; sleep 1
[ "$(sorted_panes)" = "$(sorted_of "$ba2" "$bc2")" ] || fail AC20 "RET on A shows [$(shown_panes)], wanted A and C"
[ "$(ev '(length (seq-filter (lambda (w) (rsr/agent-keel-pane-p (window-buffer w))) (window-list nil (quote nomini))))')" = 2 ] \
  || fail AC20 "A and C are not in two windows"

# E: still a row after a refresh; ended by hand, gone, its record kept
dash_select
ev '(with-current-buffer "*Agent Sessions*" (call-interactively (key-binding (kbd "g"))) t)' >/dev/null
dash_goto "$le" || fail AC20 "E's row is gone after g"
stub_yes
dash_key "$le" k
unstub_yes
[ "$(dash_goto "$le" && echo t || echo nil)" = nil ] || fail AC20 "E's row is still on the dashboard after k"
case " $(lost_ids) " in *" $oe "*) fail AC20 "E is still lost after k: $(lost_ids)" ;; esac
[ "$(sqlite3 "$keel_dir/agent-sessions.db" "SELECT count(*) FROM sessions WHERE emacs_sid = '$le'")" = 1 ] \
  || fail AC20 "E's row of the sessions table is gone"

# R on a live row opens the picker (here quit at once)
ev '(progn (setq keel-test-picked nil)
           (advice-add (quote completing-read) :override
                       (lambda (&rest a) (setq keel-test-picked (or a t)) (signal (quote quit) nil))
                       (quote ((name . keel-quit-read)))) t)' >/dev/null
dash_key "$(row_id "$ba2")" R || true
[ "$(ev '(and keel-test-picked t)')" = t ] || fail AC20 "R on a live row did not open the picker"
ev '(progn (advice-remove (quote completing-read) (quote keel-quit-read)) t)' >/dev/null

# restore-previous no longer restores: it points at the dashboard and asks nothing
alive_before=$(keel_alive)
msg_mark
ev '(progn (setq keel-test-asked nil)
           (advice-add (quote y-or-n-p) :override (lambda (&rest _) (setq keel-test-asked t) nil) (quote ((name . keel-no-ask))))
           (advice-add (quote yes-or-no-p) :override (lambda (&rest _) (setq keel-test-asked t) nil) (quote ((name . keel-no-ask2))))
           (condition-case e (call-interactively (quote rsr/agent-sessions-restore-previous)) (error (message "restore-previous: %S" e)))
           (advice-remove (quote y-or-n-p) (quote keel-no-ask)) (advice-remove (quote yes-or-no-p) (quote keel-no-ask2)) t)' >/dev/null
[ "$(ev '(and keel-test-asked t)')" = nil ] || fail AC20 "restore-previous asked a question"
msg_has "dashboard" || fail AC20 "restore-previous does not point at the dashboard"
[ "$(keel_alive)" = "$alive_before" ] || fail AC20 "restore-previous started something: $(keel list)"
pass AC20
