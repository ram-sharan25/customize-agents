#!/bin/bash
# AC22: the keys.  C-b % and C-b " split and open a new terminal in the same
# directory, each with a dashboard row; C-b c, n and p make and cycle the
# terminals of one workspace; C-b s the workspace switch (live workspaces by
# name); C-b f searches the live workspaces and Magit's
# repositories and Projectile's known projects, never a disk search (AC9); C-x 2, 3, 1; C-b C-b sends a literal
# C-b; a user binding added to the prefix map works.  The keys are called through `key-binding' with the pane current,
# so the pane's own keymap is what is looked up.  Task 31 types them in a
# graphical Emacs.
. "$(dirname "$0")/lib.sh"
keel_begin AC22
make_repo "$keel_dir/alpha"
new_shell "$keel_dir/alpha" || fail AC22 "no shell"; o1=$oid; b1=$buf; s1=$sid
ws_alpha=$(ev 'rsr/agent-workspace-current')
mkdir -p "$keel_dir/beta"; make_repo "$keel_dir/beta"
before_b=$(keel_ids | sort)
ev "(rsr/agent-workspace-from-repo \"$keel_dir/beta\")" >/dev/null || fail AC22 "no workspace for beta"
wait_for '[ "$(keel_ids | sort | wc -l)" -gt "$(echo "$before_b" | grep -c .)" ]' 10 || fail AC22 "no shell in beta"
ob=$(comm -13 <(echo "$before_b") <(keel_ids | sort) | head -1)
bb=$(ev "(buffer-name (rsr/agent-keel--buffer-for-owner-id \"$ob\"))" | tr -d '"')
sleep 1.5
ev '(rsr/agent-workspace-switch "alpha")' >/dev/null || fail AC22 "could not switch back to alpha"

# key BUF SEQ: run the command SEQ is bound to, in the pane BUF, selected.
key() { ev_with "(progn (select-window (or (get-buffer-window \"@B@\" t) (progn (switch-to-buffer \"@B@\") (selected-window))))
                   (call-interactively (key-binding (kbd \"@K@\"))) t)" B "$1" K "$(elisp_str "$2")" >/dev/null; }
bound() { ev_with "(with-current-buffer \"@B@\" (format \"%s\" (key-binding (kbd \"@K@\"))))" B "$b1" K "$(elisp_str "$1")" | tr -d '"'; }
for kb in "C-b %:rsr/agent-keel-split-right" 'C-b ":rsr/agent-keel-split-below' "C-b s:rsr/agent-workspace-switch" \
          "C-b f:rsr/agent-keel-find-project" "C-b C-b:rsr/agent-keel-send-prefix" "C-b c:rsr/agent-keel-new-terminal" \
          "C-b n:rsr/agent-keel-next-terminal" "C-b p:rsr/agent-keel-previous-terminal" "C-b x:rsr/agent-keel-kill-pane"; do
  [ "$(bound "${kb%%:*}")" = "${kb#*:}" ] || fail AC22 "${kb%%:*} is bound to $(bound "${kb%%:*}")"
done
echo "AC22: the nine C-b keys are bound"

# --- C-b c, n, p: the terminals of the workspace ------------------------------
# Three terminals of alpha (A, T2, T3) in the first workspace and one of beta
# in a second workspace.  The window-wise checks run with the splits above
# gone: A beside notes.txt.
new_shell "$keel_dir/alpha" || fail AC22 "no shell T2"; b2t=$buf
new_shell "$keel_dir/alpha" || fail AC22 "no shell T3"; b3t=$buf
echo notes > "$keel_dir/notes.txt"
notes_rec() { win_record | awk 'index($0, "notes.txt ") == 1'; }
main_only
ev "(progn (find-file \"$keel_dir/notes.txt\")
           (set-window-buffer (split-window (selected-window) nil 'right) (get-buffer \"$b1\"))
           t)" >/dev/null
[ "$(shown_panes)" = "$b1" ] || fail AC22 "A is not alone on screen: [$(shown_panes)]"
notes0=$(notes_rec); [ -n "$notes0" ] || { win_record >&2; fail AC22 "no notes window"; }
cur=$b1
for want in "$b2t" "$b3t" "$b1"; do
  pane_key "$cur" "C-b n"; sleep 0.5
  [ "$(shown_panes)" = "$want" ] || fail AC22 "C-b n from $cur shows [$(shown_panes)], wanted $want"
  [ "$(notes_rec)" = "$notes0" ] || fail AC22 "C-b n changed the notes window"
  [ "$(shown_panes)" != "$bb" ] || fail AC22 "C-b n showed the beta pane"
  [ "$(ev 'rsr/agent-workspace-current')" = "$ws_alpha" ] || fail AC22 "C-b n left workspace alpha ($ws_alpha)"
  cur=$want
done
echo "AC22: C-b n went T2, T3, A and never left alpha's workspace"
# T2 already in a third window: C-b n from A jumps there.
ev "(progn (set-window-buffer (split-window (get-buffer-window \"$b1\" t) nil 'below) (get-buffer \"$b2t\")) t)" >/dev/null
rec0=$(win_record)
pane_key "$b1" "C-b n"; sleep 0.5
[ "$(ev '(buffer-name (window-buffer (selected-window)))' | tr -d '"')" = "$b2t" ] || fail AC22 "C-b n did not jump to T2's window"
[ "$(win_record)" = "$rec0" ] || fail AC22 "C-b n to a shown terminal changed the windows"
# C-b c: a new shell of alpha, in A's window, with a row.
main_only
ev "(progn (set-window-buffer (selected-window) (get-buffer \"$b1\")) t)" >/dev/null
before=$(keel_ids | sort)
pane_key "$b1" "C-b c"
wait_for "[ \"\$(keel_ids | wc -l | tr -d ' ')\" -gt $(echo "$before" | grep -c .) ]" 10 || fail AC22 "C-b c started no terminal"
sleep 1
oc=$(comm -13 <(echo "$before") <(keel_ids | sort) | head -1)
cwdc=$(keel list | awk -v id="$oc" '$1==id{for(i=1;i<=NF;i++) if($i=="--"){print $(i-1)}}')
case "$cwdc" in *"/alpha"|*"/alpha/") ;; *) fail AC22 "C-b c: the new terminal's cwd is $cwdc, wanted alpha" ;; esac
bc=$(ev_with '(buffer-name (rsr/agent-keel--buffer-for-owner-id "@O@"))' O "$oc" | tr -d '"')
[ "$(shown_panes)" = "$bc" ] || fail AC22 "C-b c: the new shell is not in A's window: [$(shown_panes)]"
sc=$(ev_with '(buffer-local-value (quote rsr/agent-session-id) (get-buffer "@B@"))' B "$bc" | tr -d '"')
[ "$(ev_with '(and (rsr/agent-sessions--session-for-id "@S@") t)' S "$sc")" = t ] || fail AC22 "C-b c: no dashboard row"
echo "AC22: C-b c made $oc under alpha"

ev "(progn (delete-other-windows) (switch-to-buffer \"$b1\") t)" >/dev/null
# C-b %: a new terminal, a row, the same directory, a window beside.
ids0=$(keel_ids | sort)
before=$(echo "$ids0" | wc -l | tr -d ' ')
key "$b1" "C-b %"
wait_for "[ \"\$(keel_ids | wc -l | tr -d ' ')\" -gt $before ]" 10 || fail AC22 "C-b % started no terminal"
o2=$(comm -13 <(echo "$ids0") <(keel_ids | sort) | head -1)
sleep 1
[ "$(ev '(length (window-list))')" = 2 ] || fail AC22 "C-b % left $(ev '(length (window-list))') windows"
s2=$(ev_with '(buffer-local-value (quote rsr/agent-session-id) (rsr/agent-keel--buffer-for-owner-id "@O@"))' O "$o2" | tr -d '"')
[ "$(ev_with '(and (rsr/agent-sessions--session-for-id "@S@") t)' S "$s2")" = t ] || fail AC22 "C-b %: no dashboard row for the new terminal"
cwd2=$(keel list | awk -v id="$o2" '$1==id{for(i=1;i<=NF;i++) if($i=="--"){print $(i-1)}}')
case "$cwd2" in *"/alpha"|*"/alpha/") ;; *) fail AC22 "C-b %: the new terminal's cwd is $cwd2, wanted alpha" ;; esac
# C-b ": below
ids1=$(keel_ids | sort)
before=$(echo "$ids1" | wc -l | tr -d ' ')
key "$b1" 'C-b "'
wait_for "[ \"\$(keel_ids | wc -l | tr -d ' ')\" -gt $before ]" 10 || fail AC22 'C-b " started no terminal'
sleep 1
[ "$(ev '(length (window-list))')" = 3 ] || fail AC22 "C-b \" left $(ev '(length (window-list))') windows"
o3=$(comm -13 <(echo "$ids1") <(keel_ids | sort) | head -1)
s3=$(ev_with '(buffer-local-value (quote rsr/agent-session-id) (rsr/agent-keel--buffer-for-owner-id "@O@"))' O "$o3" | tr -d '"')
[ "$(ev_with '(and (rsr/agent-sessions--session-for-id "@S@") t)' S "$s3")" = t ] || fail AC22 'C-b ": no dashboard row for the new terminal'
echo "AC22: C-b % and C-b \" made $o2 and $o3 with rows"

# C-x 2, 3, 1 on the pane windows.
ev '(progn (delete-other-windows) t)' >/dev/null
ev "(progn (switch-to-buffer \"$b1\") (split-window-right) t)" >/dev/null; [ "$(ev '(length (window-list))')" = 2 ] || fail AC22 "C-x 3"
ev '(progn (split-window-below) t)' >/dev/null; [ "$(ev '(length (window-list))')" = 3 ] || fail AC22 "C-x 2"
ev '(progn (delete-other-windows) t)' >/dev/null; [ "$(ev '(length (window-list))')" = 1 ] || fail AC22 "C-x 1"
[ "$(ev_with "(with-current-buffer \"@B@\" (list (key-binding (kbd \"C-x 2\")) (key-binding (kbd \"C-x 3\")) (key-binding (kbd \"C-x 1\"))))" B "$b1")" = "(split-window-below split-window-right delete-other-windows)" ] \
  || fail AC22 "the C-x 2/3/1 keys are not the window commands in a pane: $(ev_with "(with-current-buffer \"@B@\" (list (key-binding (kbd \"C-x 2\")) (key-binding (kbd \"C-x 3\")) (key-binding (kbd \"C-x 1\"))))" B "$b1")"

# C-b s: the workspace search (agent-sessions CLAUDE.md, "Workspace search").
# completing-read (the search without Consult) is stubbed to record the initial input and the candidates of
# the search's table, then answer with INITIAL + $1 (nothing: empty RET).
# The rows are the live workspaces by name, never terminals or repositories.
search_pick() {
  ev_with "(progn (switch-to-buffer \"@B@\")
   (let (seen init extra)
     (cl-letf* ((load-feature (symbol-function (quote require)))
                (choose (lambda (coll initial)
                          (let* ((all (all-completions initial coll))
                                 (pick (and (not (string-empty-p \"@P@\"))
                                            (seq-find (lambda (c) (string-prefix-p \"@P@\" (substring-no-properties c))) all))))
                            (setq init initial seen (mapcar (function substring-no-properties) all))
                            (when (not (string-empty-p \"@T@\"))
                              (setq extra (mapcar (function substring-no-properties) (all-completions (concat initial \"@T@\") coll))))
                            (concat initial (or pick \"@P@\")))))
                ((symbol-function (quote require))
                 (lambda (f &rest a) (unless (eq f (quote consult)) (apply load-feature f a))))
                ((symbol-function (quote completing-read))
                 (lambda (_p coll _pred _req initial &rest _)
                   (funcall choose coll initial))))
       (call-interactively (key-binding (kbd \"C-b s\"))))
     (format \"%S\" (list init (or extra seen)))))" B "$b1" P "$1" T "${2:-}"
}
cws() { ev 'rsr/agent-workspace-current'; }
ws_beta=$(ev '(plist-get (rsr/agent-workspace--by-name "beta") :id)')
[ "$(cws)" = "$ws_alpha" ] || fail AC22 "not in alpha before C-b s"
cands=$(search_pick "beta")
echo "$cands" | grep -qF 'all › @workspace ' || fail AC22 "C-b s did not open at 'all › @workspace ': $cands"
echo "$cands" | grep -q '"alpha' || fail AC22 "the workspace search lacks the workspace alpha: $cands"
echo "$cands" | grep -q '"beta' || fail AC22 "the workspace search lacks the workspace beta: $cands"
echo "$cands" | grep -q 'terminal ' && fail AC22 "the workspace search lists a terminal: $cands"
echo "$cands" | grep -q 'group' && fail AC22 "the workspace search lists a group: $cands"
echo "AC22: C-b s opens at all › @workspace and lists the live workspaces by name"
[ "$(cws)" = "$ws_beta" ] || fail AC22 "RET on beta did not switch to it (current $(cws), beta $ws_beta)"
echo "AC22: RET on a workspace row switched to it"
search_pick "" >/dev/null
[ "$(cws)" = "$ws_alpha" ] || fail AC22 "an empty RET did not go to the previous workspace (current $(cws), alpha $ws_alpha)"
echo "AC22: an empty RET went back to the previous workspace"
# the Create row is a candidate of the table once "gamma" is typed, and not for
# an exact live name such as beta (the table, inside the open search)
tg=$(search_pick "" gamma)
echo "$tg" | grep -qF 'Create workspace “gamma”' || fail AC22 "typing gamma did not offer the Create workspace “gamma” candidate: $tg"
tb=$(search_pick "" beta)
echo "$tb" | grep -q 'Create workspace' && fail AC22 "typing the exact name beta offered a Create row: $tb"
echo "AC22: typing gamma offers Create workspace “gamma”; the exact name beta offers none"
before=$(keel_ids | wc -l | tr -d ' ')
cands=$(search_pick "Create workspace “gamma”")
echo "$cands" | grep -q 'gamma' && echo "$cands" | grep -q 'Create' && fail AC22 "an empty query already offered a Create row: $cands"
ws_gamma=$(ev '(plist-get (rsr/agent-workspace--by-name "gamma") :id)')
[ "$ws_gamma" != nil ] || fail AC22 "the Create workspace row made no workspace gamma"
[ "$(cws)" = "$ws_gamma" ] || fail AC22 "the new workspace is not current (current $(cws), gamma $ws_gamma)"
wait_for "[ \"\$(keel_ids | wc -l | tr -d ' ')\" -gt $before ]" 10 || fail AC22 "creating gamma opened no shell"
echo "AC22: the Create workspace row made gamma, switched to it and opened a shell"
ev '(rsr/agent-workspace-switch "alpha")' >/dev/null
# search_cands KEY PICK-REGEXP: read the unified search at its prefilled line,
# return the first row matching PICK-REGEXP (if any), and print the candidates.
search_cands() {
  ev_with "(let (seen) (switch-to-buffer \"@B@\") (require 'agent-search)
   (cl-letf (((symbol-function 'rsr/agent-search--read-prompt)
              (lambda (line _resume)
                (setq seen (mapcar #'substring-no-properties (all-completions line #'rsr/agent-search--table)))
                (when-let ((choice (seq-find (lambda (c) (string-match-p \"@P@\" c)) seen)))
                  (rsr/agent-search--lookup (concat line choice) nil line)))))
     (call-interactively (key-binding (kbd \"@K@\"))))
   (format \"%S\" seen))" B "$b1" K "$1" P "$2"
}

# --- AC9: C-b f, from Magit's and Projectile's lists --------------------------
[ "$(ev "(featurep 'projectile)")" = nil ] || fail AC22 "Projectile is loaded before the Projectile step"
mkdir -p "$keel_dir/roots"; make_repo "$keel_dir/roots/newproj"
ev "(progn (setq magit-repository-directories (quote ((\"$keel_dir/roots\" . 1)))) t)" >/dev/null
before=$(keel_ids | wc -l | tr -d ' ')
ev "(with-current-buffer \"*Messages*\" (goto-char (point-max)) (point))" >/dev/null
cands=$(search_cands 'C-b f' 'NOMATCH-AT-ALL')
echo "$cands" | grep -q 'alpha' || fail AC22 "C-b f lacks the workspace alpha: $cands"
echo "$cands" | grep -q '/roots/newproj' || fail AC22 "C-b f lacks the project newproj: $cands"
[ "$(ev "(with-current-buffer \"*Messages*\" (and (string-match-p \"error\" (buffer-string)) t))")" = nil ] || fail AC22 "an error is in *Messages* after C-b f"
echo "AC22: C-b f lists alpha and newproj with Projectile not loaded"

mkdir -p "$keel_dir/elsewhere"; make_repo "$keel_dir/elsewhere/other"
printf '("%s/elsewhere/other/")\n' "$keel_dir" > "$keel_dir/projectile-bookmarks.eld"
ev "(progn (require 'projectile) (projectile-load-known-projects) t)" >/dev/null
cands=$(search_cands 'C-b f' '/elsewhere/other')
echo "$cands" | grep -q '/roots/newproj' || fail AC22 "C-b f lost newproj after Projectile loaded: $cands"
echo "$cands" | grep -q '/elsewhere/other' || fail AC22 "C-b f lacks the Projectile project other: $cands"
[ "$(ev "(seq-some (lambda (p) (string-match-p \"find\" (process-name p))) (process-list))")" = nil ] || fail AC22 "a find process exists"
grep -q '"find"' "$KEEL_WORKTREE/emacs/agent-sessions/agent-search.el" && fail AC22 "workspace search names \"find\""
wait_for "keel list | grep -q 'elsewhere/other'" 10 || fail AC22 "picking other started no shell there: $(keel list)"
oo=$(keel list | awk '/elsewhere\/other/{print $1; exit}')
bo=$(ev_with '(buffer-name (rsr/agent-keel--buffer-for-owner-id "@O@"))' O "$oo" | tr -d '"')
so=$(ev_with '(buffer-local-value (quote rsr/agent-session-id) (get-buffer "@B@"))' B "$bo" | tr -d '"')
[ "$(ev_with '(and (rsr/agent-sessions--session-for-id "@S@") t)' S "$so")" = t ] || fail AC22 "the shell in other has no row"
echo "AC22: C-b f saw Projectile's project, ran no find, and opened a shell in other"

# Speed: 81 repositories under Magit's directory and 91 known projects.
mkdir -p "$keel_dir/many"
for i in $(seq 1 81); do make_repo "$keel_dir/many/r$i"; done
mkdir -p "$keel_dir/pk"
kp=""; for i in $(seq 1 91); do mkdir -p "$keel_dir/pk/p$i"; kp="$kp \"$keel_dir/pk/p$i/\""; done
ev "(progn (setq magit-repository-directories (quote ((\"$keel_dir/many\" . 1)))
                 projectile-known-projects (list $kp))
           t)" >/dev/null
secs=$(ev '(let* ((line "all › @workspace @project ")
                 (rsr/agent-search--tree (plist-get (rsr/agent-search--snapshot line) :tree)))
             (car (benchmark-run 1 (all-completions line (function rsr/agent-search--table)))))')
awk -v s="$secs" 'BEGIN{exit !(s+0 < 0.1)}' || fail AC22 "the candidates took $secs seconds, wanted under 0.1"
echo "AC22: 172 sources in $secs seconds"

# C-b C-b: a literal C-b reaches the program (cat -v shows ^B).
pane_run "$b1" "cat -v"
sleep 1
key "$b1" "C-b C-b"
ev_with '(rsr/agent-sessions--terminal-send (get-buffer "@B@") "xyz")' B "$b1" >/dev/null
wait_for "pane_text $o1 | grep -q '\\^Bxyz'" 10 || { pane_text "$o1" >&2; fail AC22 "cat -v did not show ^B"; }

# A user binding added to the prefix map, with no change to the package.
ev '(define-key rsr/agent-keel-prefix-map (kbd "z") (lambda () (interactive) (setq keel-test-z t)))' >/dev/null
ev_with '(with-current-buffer "@B@" (select-window (get-buffer-window "@B@" t)) (call-interactively (key-binding (kbd "C-b z"))) keel-test-z)' B "$b1" | grep -q '^t$' || fail AC22 "the user binding C-b z did not run"
pass AC22
