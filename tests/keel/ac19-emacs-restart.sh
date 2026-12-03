#!/bin/bash
# AC19: Emacs restart.  Three terminals: A and C a set (C-b " from A), B lone in
# beta; a title, a note, a folder and a mail; a clean quit and a new Emacs:
# nothing on screen (and nothing put there for 5 s), every row back with its
# facts, RET on A shows A and C as left, each pane's last lines as they were.  Terminal B is given an
# agent identity by the hook script's own entry point (a SessionStart then a
# UserPromptSubmit, so it reads "running" and mail to it stays queued): a bare
# shell has no agent session id to file a note, folder or mail under.
. "$(dirname "$0")/lib.sh"
keel_begin AC19
make_repo "$keel_dir/alpha"; make_repo "$keel_dir/beta"
new_shell "$keel_dir/alpha" || fail AC19 "no shell in alpha"; oa=$oid; ba=$buf; sa=$sid
new_shell "$keel_dir/beta"  || fail AC19 "no shell in beta";  ob=$oid; bb=$buf; sb=$sid
# the third: C-b " from alpha's pane, so A and C are a set
split_below "$ba"; oc=$oid; bc=$buf; sc=$sid
[ "$(set_of "$ba")" = "$(set_of "$bc")" ] && [ "$(set_of "$ba")" != nil ] || fail AC19 "A and C are not a set"
# as left: A over C, and A's share of the pair's height
share() { local a c; a=$(pane_height "$ba"); c=$(pane_height "$bc"); echo $(( 100 * a / (a + c) )); }
{ [ "$(pane_top "$ba")" -lt "$(pane_top "$bc")" ] && [ "$(pane_left "$ba")" = "$(pane_left "$bc")" ]; } || fail AC19 "C is not below A"
share0=$(share)

# B gets an agent identity: hook events, as Claude's hook script sends them.
asid=$(uuidgen | tr A-Z a-z)
hook() { # EVENT
  printf '{"hook_event_name":"%s","session_id":"%s","cwd":"%s"}' "$1" "$asid" "$keel_dir/beta" > "$keel_dir/hook.json"
  ev "(rsr/agent-hook-notify \"$sb\" \"claude\" \"$keel_dir/hook.json\")" >/dev/null
  sleep 0.5
}
hook SessionStart; hook UserPromptSubmit
[ "$(row_field "$sb" status)" = running ] || fail AC19 "B is not running: $(row_field "$sb" status)"

# title on B (a bare shell keeps no title in the log), a note and a folder on B, a mail from A to B.
ev_with '(with-current-buffer "@B@" (setq-local rsr/agent-session-title-override "alpha-title") (rsr/agent-sessions--log-title (current-buffer)) (rsr/agent-sessions--refresh-if-visible) t)' B "$bb" >/dev/null
ev_with '(rsr/agent-sessions--note-set (list (list "session" "@A@")) "ac19-note")' A "$asid" >/dev/null
ev_with '(let* ((s (rsr/agent-sessions--session-for-id "@S@")) (f (rsr/agent-sessions--folder-create "ac19-folder" (rsr/agent-sessions--session-repo s)))) (rsr/agent-sessions--folder-set s (plist-get f :id)) t)' S "$sb" >/dev/null
ev_with '(rsr/agent-orchestration-send "@F@" "@T@" "status" "ac19-mail" "body" "" "")' F "$sa" T "$sb" | grep -q 'Sent' || fail AC19 "the mail was not sent"
sleep 1
rows_state() { # a comparable line per terminal
  for s in "$sa" "$sb" "$sc"; do
    ev_with '(let ((r (rsr/agent-sessions--session-for-id "@S@"))) (format "%s|%s|%s|mail=%d" (or (plist-get r :title) "") (and (plist-get r :folder) "f") (rsr/agent-sessions--session-short-label r) (length (rsr/agent-orchestration--messages "@S@"))))' S "$s"
  done
}
main_only
ev "(progn (switch-to-buffer (get-buffer \"$ba\")) t)" >/dev/null
sleep 1
wins_before=$(shown_panes)
text_a=$(pane_text "$oa"); text_b=$(pane_text "$ob"); text_c=$(pane_text "$oc")
pane_run "$ba" "echo marker-a-$$"; pane_run "$bb" "echo marker-b-$$"; sleep 1
text_a=$(pane_text "$oa"); text_b=$(pane_text "$ob"); text_c=$(pane_text "$oc")
sizes() { ev '(mapcar (lambda (w) (list (buffer-name (window-buffer w)) (window-total-width w) (window-total-height w))) (window-list))'; }
sizes_before=$(sizes)
echo "AC19: before: windows $wins_before, sizes $sizes_before"
note_before=$(ev_with '(cdr (rsr/agent-sessions--note-find (list (list "session" "@A@"))))' A "$asid")
folder_before=$(ev_with '(format "%s" (rsr/agent-sessions--folder-for-session (rsr/agent-sessions--session-for-id "@S@")))' S "$sb")
mail_before=$(ev_with '(length (rsr/agent-orchestration--messages "@S@"))' S "$sb")
[ "$mail_before" -ge 1 ] || fail AC19 "B has no mail before the quit"
title_before=alpha-title
sleep 2   # a layout save, as the old Emacs would have made one
emacs_stop
emacs_start || fail AC19 "the second Emacs did not start"
for o in "$oa" "$ob" "$oc"; do
  wait_for "[ \"\$(ev '(and (rsr/agent-keel--buffer-for-owner-id \"$o\") t)')\" = t ]" 20 || fail AC19 "no pane for $o after the restart"
done
# Nothing is put on screen at startup, and nothing appears later.
[ -z "$(shown_panes)" ] || fail AC19 "a pane is on screen at startup: ($(shown_panes))"
sleep 5
[ -z "$(shown_panes)" ] || fail AC19 "a pane appeared on screen after startup: ($(shown_panes))"
echo "AC19: after the restart: $(sizes)"

ev "(null (rsr/agent-keel--sync))" >/dev/null
# rows: the same dashboard ids, with their facts
# the new Emacs minted new dashboard ids; the panes carry them
sa2=$(row_id "$(ev_with '(buffer-name (rsr/agent-keel--buffer-for-owner-id "@O@"))' O "$oa" | tr -d '"')")
sc2=$(row_id "$(ev_with '(buffer-name (rsr/agent-keel--buffer-for-owner-id "@O@"))' O "$oc" | tr -d '"')")
for s in "$sa2" "$sc2"; do
  [ "$(ev_with '(and (rsr/agent-sessions--session-for-id "@S@") t)' S "$s")" = t ] || fail AC19 "no row for $s after the restart"
done
# RET on A's row: A and C in two windows as left; B is no set.
pick_window '*scratch*'
main_only
ev "(progn (switch-to-buffer \"*scratch*\") (display-buffer-in-side-window (get-buffer \"*Agent Sessions*\") '((side . left) (slot . 0))) t)" >/dev/null
dash_key "$sa2" RET; sleep 1
[ "$(sorted_panes)" = "$(sorted_of "$ba" "$bc")" ] || fail AC19 "RET on A shows [$(shown_panes)], wanted A and C"
[ "$(ev '(let ((ws (seq-filter (lambda (w) (rsr/agent-keel-pane-p (window-buffer w))) (window-list nil (quote nomini))))) (and (= (length ws) 2) (<= (abs (- (window-total-width (car ws)) (window-total-width (cadr ws)))) 1)))')" = t ] \
  || fail AC19 "A and C are not in two windows of equal width: $(sizes)"
{ [ "$(pane_top "$ba")" -lt "$(pane_top "$bc")" ] && [ "$(pane_left "$ba")" = "$(pane_left "$bc")" ]; } \
  || fail AC19 "after RET on A, C is not below A: $(sizes)"
d=$(( $(share) - share0 )); [ "${d#-}" -le 5 ] || fail AC19 "A's share of the height was $share0%, is $(share)%"
[ "$(set_of "$bb")" = nil ] || fail AC19 "B is in a set: $(set_of "$bb")"
echo "AC19: after RET on A: $(shown_panes), sizes $(sizes)"
t=$(ev_with '(with-current-buffer (rsr/agent-keel--buffer-for-owner-id "@O@") (or rsr/agent-session-title-override rsr/agent-session-title))' O "$ob" | tr -d '"')
echo "AC19: title after: $t (before $title_before)"
[ "$t" = "$title_before" ] || fail AC19 "the title did not come back: $t"
note=$(ev_with '(cdr (rsr/agent-sessions--note-find (list (list "session" "@A@"))))' A "$asid")
[ "$note" = "$note_before" ] || fail AC19 "note after: $note, before: $note_before"
# the dashboard ids are minted again by the new Emacs; the pane has the new one
sb2=$(ev_with '(buffer-local-value (quote rsr/agent-session-id) (rsr/agent-keel--buffer-for-owner-id "@O@"))' O "$ob" | tr -d '"')
folder=$(ev_with '(format "%s" (rsr/agent-sessions--folder-for-session (rsr/agent-sessions--session-for-id "@S@")))' S "$sb2")
[ "$folder" = "$folder_before" ] && [ "$folder" != nil ] || { ev_with '(format "%S" (rsr/agent-sessions--session-for-id "@S@"))' S "$sb2" >&2; fail AC19 "folder after: $folder, before: $folder_before"; }
mail=$(ev_with '(progn (rsr/agent-orchestration--hydrate "@S@") (length (rsr/agent-orchestration--messages "@S@")))' S "$sb2")
[ "$mail" = "$mail_before" ] || fail AC19 "mail after: $mail, before: $mail_before"
echo "AC19: after sizes $(sizes)"
# The windows differ by one column after the start window closes (79/81 for
# 80/80, see above), so a long prompt
# line wraps or shortens differently; the comparison is on what the program
# printed: the command and its output (each marker twice), and a prompt after.
for pair in "a:$oa:$text_a" "b:$ob:$text_b"; do
  k=${pair%%:*}; r=${pair#*:}; o=${r%%:*}; before=${r#*:}
  now=$(pane_text "$o")
  [ "$(echo "$now" | grep -c "marker-$k-$$")" = "$(echo "$before" | grep -c "marker-$k-$$")" ] \
    && [ "$(echo "$now" | tr -d ' \n' | grep -o "marker-$k-$$" | wc -l | tr -d ' ')" = 2 ] \
    || { diff <(echo "$before") <(echo "$now") >&2; fail AC19 "pane $k: what the shell printed is not as it was"; }
done
[ "$(pane_text "$oc" | grep -c .)" -ge 1 ] || fail AC19 "pane C is empty"
# Whatever the widths, each pane's terminal has its window's size: the window
# as the adapter computes it, the owner's size and the pty's (`stty size').
for o in "$oa" "$oc"; do
  b=$(ev_with '(buffer-name (rsr/agent-keel--buffer-for-owner-id "@O@"))' O "$o" | tr -d '"')
  win=$(win_size "$b"); owner="$(keel_rows "$o") $(keel_cols "$o")"
  pane_run "$b" "stty size"
  wait_for "pane_text $o | grep -qx '$owner'" 10 || { pane_text "$o" >&2; fail AC19 "pane $o: stty size is not the owner's size $owner"; }
  [ "$win" = "$owner" ] || fail AC19 "pane $o: window $win, owner $owner"
  echo "AC19: pane $o: window = owner = stty = $owner"
done
pass AC19
