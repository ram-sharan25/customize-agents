#!/usr/bin/env bash
# A hot reload replaces every file the dashboard loaded, keel's included.
# The release before the changeover (2398bee) is loaded and opens its
# database; this checkout's entry is then loaded over it, the way
# `rsr/agent-sessions-reload' does in a running Emacs.  The keel registrar
# must then be this checkout's, so a reattach moves the member row to the
# pane's durable key, and the retired `O' menu key must be gone from the live
# keymap, which loading over it does not clear by itself.  `require' alone does
# not replace a provided feature.
# The extensions that sit on the dashboard (agent-jump, agent-workflow) are
# replaced too, when they were loaded.
source "$(dirname "$0")/../skills/lib.sh"
source "$repo/tests/emacs.sh"

old_release=2398bee
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

if ! git -C "$repo" cat-file -e "$old_release^{commit}" 2>/dev/null; then
  fail "hot reload: release $old_release is not in this repository's history"
elif ! test_emacs_check magit; then
  fail 'hot reload: batch Emacs prerequisites missing'
else
  git -C "$repo" archive "$old_release" emacs/agent-sessions | tar -x -C "$tmp"
  out=$(cd "$tmp" && HOT_RELOAD_NEW="$repo/emacs/agent-sessions" "$EMACS_BIN" -Q --batch \
    --eval "$TEST_EMACS_ISOLATE" \
    --eval '(progn (setq package-user-dir (getenv "EMACS_PACKAGE_DIR")) (package-initialize))' \
    -L "$tmp/emacs/agent-sessions" -l agent-sessions -l agent-jump \
    --eval '(progn
  (fset (quote rsr/agent-keel-group-of) (lambda (&rest _) "g"))
  (rsr/agent-sessions--db)
  (princ (format "O before %s\n" (if (lookup-key rsr/agent-sessions-mode-map (kbd "O")) "bound" "unbound")))
  (let ((inhibit-message t))
    (load-file (expand-file-name "agent-sessions.el" (getenv "HOT_RELOAD_NEW"))))
  (fset (quote rsr/agent-keel-group-of) (lambda (&rest _) "g"))
  (princ (format "O after %s\n" (if (lookup-key rsr/agent-sessions-mode-map (kbd "O")) "bound" "unbound")))
  (princ (format "version %s\n" (rsr/agent-sessions--meta-get (rsr/agent-sessions--db)
                                                              "schema_version")))
  (dolist (fn (quote (rsr/agent-keel--register rsr/agent-keel--lost-entry
                      rsr/agent-keel-show rsr/agent-jump--owner
                      rsr/agent-workflow-menu)))
    (princ (format "%s %s\n" fn (if (and (symbol-file fn (quote defun))
                                         (string-prefix-p (file-truename (getenv "HOT_RELOAD_NEW"))
                                                          (file-truename (symbol-file fn (quote defun)))))
                                    "new" "old"))))
  (let ((buf (generate-new-buffer " *pane*")))
    (with-current-buffer buf (setq-local rsr/agent-keel--id "own-1"))
    (rsr/agent-workspace--member-set "old-id" (rsr/agent-workspace--create "W"))
    (rsr/agent-keel--register buf "new-id" "old-id")
    (princ (format "member %S\n" (mapcar (function car)
                                         (sqlite-select (rsr/agent-sessions--db)
                                                        "SELECT key FROM members"))))))' 2>&1)
  for line in 'O before bound' 'O after unbound' 'version 4' 'rsr/agent-keel--register new' 'rsr/agent-keel--lost-entry new' \
              'rsr/agent-keel-show new' 'rsr/agent-jump--owner new' \
              'rsr/agent-workflow-menu new' 'member ("keel:own-1")'; do
    grep -qxF -- "$line" <<<"$out" || fail "hot reload: expected '$line'; got: $(tail -n 8 <<<"$out")"
  done
fi
finish
