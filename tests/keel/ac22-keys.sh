#!/bin/bash
# AC22: the keys.  C-b % and C-b " split and open a new terminal in the same
# directory, each with a dashboard row; C-b s the chooser; C-b f the group and
# project list (a project with no group opens a shell in that repository);
# C-x 2, 3, 1; C-b C-b sends a literal C-b; a user binding added to the prefix
# map works.  The keys are called through `key-binding' with the pane current,
# so the pane's own keymap is what is looked up.  Task 31 types them in a
# graphical Emacs.
. "$(dirname "$0")/lib.sh"
keel_begin AC22
make_repo "$keel_dir/alpha"
new_shell "$keel_dir/alpha" || fail AC22 "no shell"; o1=$oid; b1=$buf; s1=$sid

# key BUF SEQ: run the command SEQ is bound to, in the pane BUF, selected.
key() { ev_with "(progn (select-window (or (get-buffer-window \"@B@\" t) (progn (switch-to-buffer \"@B@\") (selected-window))))
                   (call-interactively (key-binding (kbd \"@K@\"))) t)" B "$1" K "$(elisp_str "$2")" >/dev/null; }
bound() { ev_with "(with-current-buffer \"@B@\" (format \"%s\" (key-binding (kbd \"@K@\"))))" B "$b1" K "$(elisp_str "$1")" | tr -d '"'; }
for kb in "C-b %:rsr/agent-keel-split-right" 'C-b ":rsr/agent-keel-split-below' "C-b s:rsr/agent-keel-choose" \
          "C-b f:rsr/agent-keel-sessionizer" "C-b C-b:rsr/agent-keel-send-prefix" "C-b c:rsr/agent-keel-new-arrangement" \
          "C-b n:rsr/agent-keel-next-arrangement" "C-b p:rsr/agent-keel-previous-arrangement"; do
  [ "$(bound "${kb%%:*}")" = "${kb#*:}" ] || fail AC22 "${kb%%:*} is bound to $(bound "${kb%%:*}")"
done
echo "AC22: the eight C-b keys are bound"

ev "(progn (delete-other-windows) (switch-to-buffer \"$b1\") t)" >/dev/null
# C-b %: a new terminal, a row, the same directory, a window beside.
before=$(keel_ids | sort | wc -l | tr -d ' ')
key "$b1" "C-b %"
wait_for "[ \"\$(keel_ids | wc -l | tr -d ' ')\" -gt $before ]" 10 || fail AC22 "C-b % started no terminal"
o2=$(comm -13 <(printf '%s\n' "$o1") <(keel_ids | sort) | head -1)
sleep 1
[ "$(ev '(length (window-list))')" = 2 ] || fail AC22 "C-b % left $(ev '(length (window-list))') windows"
s2=$(ev_with '(buffer-local-value (quote rsr/agent-session-id) (rsr/agent-keel--buffer-for-owner-id "@O@"))' O "$o2" | tr -d '"')
[ "$(ev_with '(and (rsr/agent-sessions--session-for-id "@S@") t)' S "$s2")" = t ] || fail AC22 "C-b %: no dashboard row for the new terminal"
cwd2=$(keel list | awk -v id="$o2" '$1==id{for(i=1;i<=NF;i++) if($i=="--"){print $(i-1)}}')
case "$cwd2" in *"/alpha"|*"/alpha/") ;; *) fail AC22 "C-b %: the new terminal's cwd is $cwd2, wanted alpha" ;; esac
# C-b ": below
before=$(keel_ids | wc -l | tr -d ' ')
key "$b1" 'C-b "'
wait_for "[ \"\$(keel_ids | wc -l | tr -d ' ')\" -gt $before ]" 10 || fail AC22 'C-b " started no terminal'
sleep 1
[ "$(ev '(length (window-list))')" = 3 ] || fail AC22 "C-b \" left $(ev '(length (window-list))') windows"
o3=$(keel_ids | sort | grep -vxF -e "$o1" -e "$o2" | head -1)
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

# C-b s: the chooser, with completing-read bound to take a terminal.
cands=$(ev_with "(progn (switch-to-buffer \"@B@\") (let (seen) (cl-letf (((symbol-function (quote completing-read)) (lambda (_p coll &rest _) (setq seen (all-completions \"\" coll)) (car (last seen))))) (call-interactively (key-binding (kbd \"C-b s\")))) (format \"%S\" seen)))" B "$b1")
echo "$cands" | grep -q 'group alpha' || fail AC22 "the chooser lacks the group alpha: $cands"
echo "$cands" | grep -q 'terminal ' || fail AC22 "the chooser lists no terminal: $cands"

# C-b f: groups and the Git projects under the roots; pick a project with no group.
mkdir -p "$keel_dir/roots"; make_repo "$keel_dir/roots/newproj"
before=$(keel_ids | wc -l | tr -d ' ')
cands=$(ev_with "(let ((rsr/agent-keel-project-roots (list \"@R@\")) seen)
   (switch-to-buffer \"@B@\")
   (cl-letf (((symbol-function (quote completing-read)) (lambda (_p coll &rest _) (setq seen (all-completions \"\" coll)) (seq-find (lambda (c) (string-match-p \"project .*newproj\" c)) seen))))
     (call-interactively (key-binding (kbd \"C-b f\"))))
   (format \"%S\" seen))" R "$keel_dir/roots" B "$b1")
echo "$cands" | grep -q 'group alpha' || fail AC22 "C-b f lacks the group alpha: $cands"
echo "$cands" | grep -q 'project .*newproj' || fail AC22 "C-b f lacks the project newproj: $cands"
wait_for "[ \"\$(keel_ids | wc -l | tr -d ' ')\" -gt $before ]" 10 || fail AC22 "picking a project started no shell"
new=$(keel_ids | sort | tail -1)
keel list | grep -q "newproj" || fail AC22 "no terminal in newproj: $(keel list)"
echo "AC22: C-b f opened a shell in newproj"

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
