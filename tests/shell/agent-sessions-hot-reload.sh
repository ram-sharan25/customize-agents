#!/usr/bin/env bash
# A hot reload replaces every file the dashboard loaded, keel's included.
# The release before the changeover (2398bee) is loaded and opens its
# database; this checkout's entry is then loaded over it, the way
# `rsr/agent-sessions-reload' does in a running Emacs.  The keel registrar
# must then be this checkout's, so a reattach moves the member row to the
# pane's durable key, and the retired `O' menu, `s' and `S' sort keys must be gone from the live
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
  (princ (format "s before %s\n" (if (lookup-key rsr/agent-sessions-mode-map (kbd "s")) "bound" "unbound")))
  (princ (format "S before %s\n" (if (lookup-key rsr/agent-sessions-mode-map (kbd "S")) "bound" "unbound")))
  (let ((inhibit-message t))
    (load-file (expand-file-name "agent-sessions.el" (getenv "HOT_RELOAD_NEW"))))
  (fset (quote rsr/agent-keel-group-of) (lambda (&rest _) "g"))
  (princ (format "O after %s\n" (if (lookup-key rsr/agent-sessions-mode-map (kbd "O")) "bound" "unbound")))
  (princ (format "s after %s\n" (if (lookup-key rsr/agent-sessions-mode-map (kbd "s")) "bound" "unbound")))
  (princ (format "S after %s\n" (if (lookup-key rsr/agent-sessions-mode-map (kbd "S")) "bound" "unbound")))
  (princ (format "version %s\n" (rsr/agent-sessions--meta-get (rsr/agent-sessions--db)
                                                              "schema_version")))
  (dolist (fn (quote (rsr/agent-keel--register rsr/agent-keel--lost-entry
                      rsr/agent-keel-show rsr/agent-search--line
                      rsr/agent-jump--owner rsr/agent-workflow-menu)))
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
  for line in 'O before bound' 'O after unbound' 's before bound' 's after unbound' 'S before bound' 'S after unbound' 'version 4' 'rsr/agent-keel--register new' 'rsr/agent-keel--lost-entry new' \
              'rsr/agent-keel-show new' 'rsr/agent-search--line new' \
              'rsr/agent-jump--owner new' 'rsr/agent-workflow-menu new' 'member ("keel:own-1")'; do
    grep -qxF -- "$line" <<<"$out" || fail "hot reload: expected '$line'; got: $(tail -n 8 <<<"$out")"
  done
fi

# The release a running Emacs is most likely on is main's (e8fe991): its init
# has called `rsr/agent-session-setup', and no reload command exists there.
# Loading this checkout's entry over it must leave a working dashboard: the
# workspace state, hooks, mode line and Org link installed by the load itself,
# not by a later setup call, and a second load must not install anything twice.
main_release=e8fe991
if ! git -C "$repo" cat-file -e "$main_release^{commit}" 2>/dev/null; then
  fail "hot reload: release $main_release is not in this repository's history"
elif ! test_emacs_check magit; then
  fail 'hot reload: batch Emacs prerequisites missing'
else
  rm -rf "$tmp/main" && mkdir "$tmp/main"
  git -C "$repo" archive "$main_release" emacs/agent-sessions | tar -x -C "$tmp/main"
  out=$(cd "$tmp/main" && HOT_RELOAD_NEW="$repo/emacs/agent-sessions" "$EMACS_BIN" -Q --batch \
    --eval "$TEST_EMACS_ISOLATE" \
    --eval '(progn (setq package-user-dir (getenv "EMACS_PACKAGE_DIR")) (package-initialize))' \
    -L "$tmp/main/emacs/agent-sessions" -l agent-sessions \
    --eval '(progn
  (require (quote ol))
  (fset (quote server-start) (function ignore))
  (fset (quote rsr/agent-keel-group-of) (lambda (&rest _) "g"))
  (setq rsr/agent-sessions-terminal (quote native))
  (rsr/agent-session-setup)
  ;; The pull: the files of this checkout replace those of main on the load-path.
  (call-process "cp" nil nil nil "-R" (concat (getenv "HOT_RELOAD_NEW") "/.")
                (file-name-directory (locate-library "agent-sessions")))
  (let ((inhibit-message t))
    (load-file (locate-library "agent-sessions.el")))
  (let ((count (lambda (hook fn) (length (seq-filter (lambda (f) (eq f fn)) (symbol-value hook))))))
    (princ (format "startup %s\n" rsr/agent-workspace--startup-state))
    (princ (format "mode-line %s\n"
                   (length (seq-filter (lambda (e) (equal e (quote (:eval (rsr/agent-workspace-mode-line)))))
                                       global-mode-string))))
    (princ (format "track %s\n" (funcall count (quote window-configuration-change-hook)
                                          (quote rsr/agent-workspace--track))))
    (princ (format "on-window %s\n" (funcall count (quote window-selection-change-functions)
                                              (quote rsr/agent-workspace--on-window-change))))
    (princ (format "save-on-exit %s\n" (funcall count (quote kill-emacs-hook)
                                                 (quote rsr/agent-workspace--save-on-exit))))
    (princ (format "terminal-link %s\n" (and (org-link-get-parameter "agent-terminal" :follow) t)))
    (princ (format "heartbeat timers %s\n"
                   (length (seq-filter (lambda (tm) (eq (timer--function tm) (quote rsr/agent-sessions--db-heartbeat)))
                                       timer-list)))))
  (let ((inhibit-message t))
    (load-file (locate-library "agent-sessions.el")))
  (princ (format "second load mode-line %s\n"
                 (length (seq-filter (lambda (e) (equal e (quote (:eval (rsr/agent-workspace-mode-line)))))
                                     global-mode-string))))
  (princ (format "second load redraw-dirty %s %s\n"
                 (length (seq-filter (lambda (f) (eq f (quote rsr/agent-sessions--redraw-dirty)))
                                     window-buffer-change-functions))
                 (length (seq-filter (lambda (f) (eq f (quote rsr/agent-sessions--redraw-dirty)))
                                     window-configuration-change-hook))))
  (princ (format "second load track %s\n"
                 (length (seq-filter (lambda (f) (eq f (quote rsr/agent-workspace--track)))
                                     window-configuration-change-hook)))))' 2>&1)
  for line in 'startup waiting' 'mode-line 1' 'track 1' 'on-window 1' 'save-on-exit 1' \
              'terminal-link t' 'heartbeat timers 1' 'second load mode-line 1' 'second load track 1' 'second load redraw-dirty 1 1'; do
    grep -qxF -- "$line" <<<"$out" || fail "hot reload over main: expected '$line'; got: $(tail -n 12 <<<"$out")"
  done
fi

# The release with the subagent count (16c2422), with a dashboard open: the
# defcustom keeps the row parts that release set, and a dashboard keeps the
# settings its mode made then.  After loading this checkout over it, the row
# parts are today's (the retired part gone, the subagent count and progress
# there), and the open dashboard counts rows in its mode name and gives eldoc
# the row's message, without its mode being run again.
count_release=16c2422
if ! git -C "$repo" cat-file -e "$count_release^{commit}" 2>/dev/null; then
  fail "hot reload: release $count_release is not in this repository's history"
elif ! test_emacs_check magit; then
  fail 'hot reload: batch Emacs prerequisites missing'
else
  rm -rf "$tmp/count" && mkdir "$tmp/count"
  git -C "$repo" archive "$count_release" emacs/agent-sessions | tar -x -C "$tmp/count"
  out=$(cd "$tmp/count" && HOT_RELOAD_NEW="$repo/emacs/agent-sessions" "$EMACS_BIN" -Q --batch \
    --eval "$TEST_EMACS_ISOLATE" \
    --eval '(progn (setq package-user-dir (getenv "EMACS_PACKAGE_DIR")) (package-initialize))' \
    -L "$tmp/count/emacs/agent-sessions" -l agent-sessions \
    --eval '(progn
  (global-eldoc-mode 1)
  (with-current-buffer (get-buffer-create rsr/agent-sessions-buffer-name)
    (rsr/agent-sessions-mode)
    (setq-local rsr/agent-sessions--view-filter (quote kept)))
  (let ((inhibit-message t))
    (load-file (expand-file-name "agent-sessions.el" (getenv "HOT_RELOAD_NEW"))))
  (princ (format "children %s\n" (and (memq (quote rsr/agent-sessions--row-part-children)
                                            rsr/agent-sessions-row-parts) t)))
  (princ (format "subagents %s\n" (and (memq (quote rsr/agent-sessions--row-part-subagents)
                                             rsr/agent-sessions-row-parts) t)))
  (princ (format "progress %s\n" (and (memq (quote rsr/agent-sessions--row-part-progress)
                                            rsr/agent-sessions-row-parts) t)))
  (with-current-buffer rsr/agent-sessions-buffer-name
    (princ (format "mode-name %s\n" (and (consp mode-name)
                                          (memq (quote rsr/agent-sessions--mode-line-counts) mode-name)
                                          t)))
    (princ (format "eldoc %s %s\n"
                   (and (memq (quote rsr/agent-sessions--eldoc) eldoc-documentation-functions) t)
                   (and eldoc-mode t)))
    (princ (format "view %s\n" rsr/agent-sessions--view-filter))))' 2>&1)
  for line in 'children nil' 'subagents t' 'progress t' 'mode-name t' 'eldoc t t' 'view kept'; do
    grep -qxF -- "$line" <<<"$out" || fail "hot reload over $count_release: expected '$line'; got: $(tail -n 8 <<<"$out")"
  done
fi
finish
