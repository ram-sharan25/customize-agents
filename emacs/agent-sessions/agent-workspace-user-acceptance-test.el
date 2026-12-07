;;; agent-workspace-user-acceptance-test.el --- Acceptance scenarios, end to end -*- lexical-binding: t; -*-

;; Each test plays one acceptance criterion of requirements.org as the user
;; wrote it, through the real commands, with stubs only at the edges
;; (terminals, prompts).  It uses the fixtures and macros of the other test
;; files, which it requires.  Its name sorts after theirs on purpose: the
;; suite loads the files in that order, and a file required here and loaded
;; again afterwards would define its tests twice.

(require 'cl-lib)
(require 'ert)
(require 'agent-workspace)
(require 'agent-attachments)
(require 'agent-jump)
(require 'agent-sessions)
(require 'agent-workspace-test)
(require 'agent-attachments-test)
(require 'agent-sessions-test)
(require 'agent-sessions-keel-test)

(defmacro rsr/agent-acceptance-test--with-db (&rest body)
  "Run BODY in a fresh directory `root' with an isolated database and caches."
  (declare (indent 0))
  `(let* ((root (file-name-as-directory (file-truename (make-temp-file "audit-" t))))
          (default-directory root)
          (rsr/agent-sessions-db-file (expand-file-name "test.db" root))
          (rsr/agent-sessions-file-snapshot-directory (expand-file-name "snaps/" root))
          (rsr/agent-sessions--db nil)
          (rsr/agent-sessions--db-failed nil)
          (rsr/agent-workspace-current nil)
          (rsr/agent-workspace--current-name nil)
          (rsr/agent-workspace--state-now nil)
          (rsr/agent-workspace--state-before nil)
          (rsr/agent-workspace--state-frame nil)
          (rsr/agent-workspace--state-workspace nil)
          (rsr/agent-workspace--arrival-selection nil)
          (rsr/agent-workspace--screen-timer nil)
          (rsr/agent-sessions--hook-refresh-timer nil)
          (rsr/agent-sessions-hook-refresh-delay 60)
          (rsr/agent-sessions--folders-loaded-p nil)
          (rsr/agent-sessions--folders nil)
          (rsr/agent-sessions--folder-assignments nil)
          (rsr/agent-sessions--workspace-assignments nil)
          (rsr/agent-sessions--order nil)
          (rsr/agent-sessions-icons nil))
     (unwind-protect (progn ,@body)
       (rsr/agent-sessions--cancel-hook-refresh)
       (when rsr/agent-workspace--screen-timer
         (cancel-timer rsr/agent-workspace--screen-timer))
       (when (sqlitep rsr/agent-sessions--db) (sqlite-close rsr/agent-sessions--db))
       (delete-directory root t))))

(defun rsr/agent-acceptance-test--text (buffer)
  (with-current-buffer buffer
    (buffer-substring-no-properties (point-min) (point-max))))

(defun rsr/agent-acceptance-test--ws (id) (rsr/agent-attachments--owner 'workspace id))

(defun rsr/agent-acceptance-test--terminal (id)
  "Create a live buffer registered under terminal ID."
  (let ((buf (generate-new-buffer (format " *audit-%s*" id))))
    (puthash id buf rsr/agent-session-id->buffer)
    (with-current-buffer buf (setq-local rsr/agent-session-id id))
    buf))

;;;; Workspaces

(ert-deftest rsr/agent-acceptance-workspace-from-either-worktree-lists-repo-and-both-worktrees ()
  "Starting from a worktree or the main checkout: one workspace named after the
repository folder; the lists show the repository and both worktrees, nothing attached."
  (rsr/agent-acceptance-test--with-db
    (let* ((places (rsr/agent-workspace-test--places root))
           (main (cdr (assoc "@ROOT@" places)))
           (wt (cdr (assoc "@WT@" places)))
           (second (expand-file-name "repo/second/" root))
           buffers opened)
      (rsr/agent-workspace-test--git main "worktree" "add" "-q" "-b" "second" second)
      (setq second (file-name-as-directory (file-truename second)))
      (unwind-protect
          (cl-letf (((symbol-function 'rsr/agent-sessions--terminal-open)
                     (lambda (path _name)
                       (push (rsr/agent-sessions--canonical-path path) opened)
                       (car (push (generate-new-buffer " *audit-shell*") buffers)))))
            (let* ((id (rsr/agent-workspace-from-repo wt))
                   (again (rsr/agent-workspace-from-repo second))
                   (third (rsr/agent-workspace-from-repo main)))
              (should (equal (list id id) (list again third)))
              (should (equal "repo" (plist-get (rsr/agent-workspace--get id) :name)))
              (should (= 1 (length (rsr/agent-workspace--live))))
              (should (equal (list main) opened))
              (let ((rows (rsr/agent-attachments--collect (list (rsr/agent-acceptance-test--ws id)))))
                (should (equal (seq-sort #'string< (list (concat "file:" main) (concat "file:" wt)
                                                         (concat "file:" second)))
                               (seq-sort #'string< (mapcar (lambda (r) (plist-get r :target)) rows))))
                (should (equal '(codebase worktree worktree)
                               (sort (mapcar (lambda (r) (plist-get r :kind)) rows)
                                     (lambda (a b) (string< (symbol-name a) (symbol-name b))))))
                (should-not (seq-some (lambda (r) (plist-get r :id)) rows)))
              (should-not (rsr/agent-attachments--rows (list (rsr/agent-acceptance-test--ws id))))))
        (mapc #'kill-buffer buffers)))))

(ert-deftest rsr/agent-acceptance-workspace-jump-then-switch-keeps-the-screen-left-after-the-jump ()
  "Split in W, switch to V and back: same split.  Then jump from V straight to A1,
switch to V and back to W: the screen is the one left after the jump."
  (rsr/agent-acceptance-test--with-db
    (let* ((w (rsr/agent-workspace--create "W"))
           (v (rsr/agent-workspace--create "V"))
           (a1 (rsr/agent-acceptance-test--terminal "a1"))
           (note (generate-new-buffer " *audit-plan*"))
           (scratch (get-buffer-create "*scratch*")))
      (rsr/agent-workspace--member-set "a1" w)
      (rsr/agent-workspace--member-set "vterm" v)
      (unwind-protect
          (save-window-excursion
            (delete-other-windows)
            (set-window-buffer (selected-window) a1)
            (set-window-buffer (split-window-right) note)
            (rsr/agent-workspace--set-current w)
            (rsr/agent-workspace--track)
            (rsr/agent-workspace--switch-to v)
            (delete-other-windows)
            (set-window-buffer (selected-window) scratch)
            (rsr/agent-workspace--track)
            (rsr/agent-workspace--switch-to w)
            (should (get-buffer-window a1))
            (should (get-buffer-window note))
            ;; Back in V, then jump straight to A1.
            (rsr/agent-workspace--switch-to v)
            (delete-other-windows)
            (set-window-buffer (selected-window) scratch)
            (rsr/agent-workspace--track)
            (set-window-buffer (selected-window) a1)
            (rsr/agent-workspace--on-window-change (selected-frame))
            (should (eql w rsr/agent-workspace-current))
            (should (equal " [W]" (rsr/agent-workspace-mode-line)))
            (rsr/agent-workspace--switch-to v)
            (rsr/agent-workspace--switch-to w)
            (should (eq a1 (window-buffer)))
            (should-not (get-buffer-window note))
            (should (= 1 (length (window-list nil 'no-minibuffer)))))
        (kill-buffer a1)
        (kill-buffer note)))))

(ert-deftest rsr/agent-acceptance-workspace-opening-a-file-of-a-shared-repository-keeps-the-current ()
  "Jump from W to an agent of V: V is current and the display says V.  Opening a
file of a repository attached to both changes nothing."
  (rsr/agent-acceptance-test--with-db
    (let* ((places (rsr/agent-workspace-test--places root))
           (main (cdr (assoc "@ROOT@" places)))
           (w (rsr/agent-workspace--create "W"))
           (v (rsr/agent-workspace--create "V"))
           (vagent (rsr/agent-acceptance-test--terminal "vagent"))
           (file (find-file-noselect (expand-file-name "file.txt" main))))
      (rsr/agent-workspace--member-set "vagent" v)
      (rsr/agent-workspace--member-set "wterm" w)
      (rsr/agent-attachments--attach (rsr/agent-acceptance-test--ws w) 'codebase (concat "file:" main))
      (rsr/agent-attachments--attach (rsr/agent-acceptance-test--ws v) 'codebase (concat "file:" main))
      (unwind-protect
          (save-window-excursion
            (delete-other-windows)
            (set-window-buffer (selected-window) (get-buffer-create "*scratch*"))
            (rsr/agent-workspace--set-current w)
            (rsr/agent-workspace--track)
            (set-window-buffer (selected-window) vagent)
            (rsr/agent-workspace--on-window-change (selected-frame))
            (should (eql v rsr/agent-workspace-current))
            (should (equal " [V]" (rsr/agent-workspace-mode-line)))
            (set-window-buffer (selected-window) file)
            (rsr/agent-workspace--on-window-change (selected-frame))
            (should (eql v rsr/agent-workspace-current))
            (rsr/agent-workspace--set-current w)
            (set-window-buffer (selected-window) (get-buffer-create "*scratch*"))
            (set-window-buffer (selected-window) file)
            (rsr/agent-workspace--on-window-change (selected-frame))
            (should (eql w rsr/agent-workspace-current)))
        (kill-buffer vagent)
        (kill-buffer file)))))

(ert-deftest rsr/agent-acceptance-workspace-a-stopped-terminal-keeps-its-workspace-until-its-row-goes ()
  "A terminal that stops by itself does not end its workspace; removing its row,
when it is the last, does."
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (ignore server) ; The fixture finds its process by name at teardown.
      (cl-letf (((symbol-function 'process-attributes) #'ignore))
        (rsr/agent-keel-test--with-dashboard
          (let* ((repo (rsr/agent-keel-test--repo dir))
                 (buf (rsr/agent-keel-test--open repo))
                 (id (buffer-local-value 'rsr/agent-session-id buf))
                 (oid (buffer-local-value 'rsr/agent-keel--id buf))
                 (workspace (plist-get (rsr/agent-workspace--buffer-member buf) :workspace-id)))
            (should workspace)
            (rsr/agent-keel-test--end oid 0)
            (should (rsr/agent-keel-test--wait
                     (lambda () (buffer-local-value 'rsr/agent-keel--exit buf))))
            ;; Stopped, still a row, the workspace lives.
            (should (rsr/agent-workspace--member (rsr/agent-keel--owner-key oid)))
            (should (member workspace (mapcar (lambda (w) (plist-get w :id))
                                              (rsr/agent-workspace--live))))
            (should-not (plist-get (rsr/agent-workspace--get workspace) :ended-at))
            ;; Remove its row (k on the dashboard): the last row, so it ends.
            (rsr/agent-sessions-list)
            (rsr/agent-keel-test--goto-row id)
            (rsr/agent-sessions-kill)
            (should-not (rsr/agent-workspace--member (rsr/agent-keel--owner-key oid)))
            (should-not (member workspace (mapcar (lambda (w) (plist-get w :id))
                                                  (rsr/agent-workspace--live))))
            (should (plist-get (rsr/agent-workspace--get workspace) :ended-at))))))))

;;;; Attach, list, jump, edit

(ert-deftest rsr/agent-acceptance-attach-from-inside-a1-is-listed-under-a1-f-and-w-not-a2 ()
  (rsr/agent-acceptance-test--with-db
    (let* ((w (rsr/agent-workspace--create "W"))
           (folder (plist-get (rsr/agent-sessions--folder-create "F" w) :id))
           (f (rsr/agent-attachments--owner 'folder folder))
           (ws (rsr/agent-acceptance-test--ws w))
           (a1 (rsr/agent-attachments--owner 'session "sid1"))
           (a2 (rsr/agent-attachments--owner 'session "sid2"))
           (buf (rsr/agent-acceptance-test--terminal "t1")))
      (rsr/agent-workspace--member-set "sid1" w folder)
      (rsr/agent-workspace--member-set "sid2" w folder)
      (rsr/agent-workspace--set-current w)
      (puthash "t1" (list :buffer buf :agent-session-id "sid1" :agent-type "claude"
                          :worktree-path "/tmp/")
               rsr/agent-sessions)
      (unwind-protect
          (cl-letf (((symbol-function 'rsr/agent-attachments--read-new-item)
                     (lambda (_kind _owner)
                       (list :kind 'plan :target "file:/zz/the-plan/" :label "The plan")))
                    ((symbol-function 'message) #'ignore))
            (with-current-buffer buf
              (call-interactively #'rsr/agent-jump-attach-plan))
            (cl-flet ((labels-under (owner)
                        (mapcar (lambda (r) (plist-get r :label))
                                (rsr/agent-attachments--rows (rsr/agent-attachments--below owner)
                                                             '(plan)))))
              (should (equal '("The plan") (labels-under a1)))
              (should (equal '("The plan") (labels-under f)))
              (should (equal '("The plan") (labels-under ws)))
              (should-not (labels-under a2))
              (let ((picker (rsr/agent-attachments-test--search-at a2)))
                (should-not (member "The plan" (rsr/agent-attachments-test--labels picker))))
              (let ((picker (rsr/agent-attachments-test--search-at f)))
                (should (member "The plan" (rsr/agent-attachments-test--labels picker))))))
        (remhash "t1" rsr/agent-sessions)
        (remhash "t1" rsr/agent-session-id->buffer)
        (kill-buffer buf)))))

(ert-deftest rsr/agent-acceptance-attach-on-a-folder-row-of-another-workspace-keeps-the-current ()
  "With W current and the cursor on a folder row of V in the full dashboard,
attach adds to that folder and W stays current."
  (rsr/agent-acceptance-test--with-db
    (let* ((w (rsr/agent-workspace--create "W"))
           (v (rsr/agent-workspace--create "V"))
           (fw (plist-get (rsr/agent-sessions--folder-create "FW" w) :id))
           (fv (plist-get (rsr/agent-sessions--folder-create "FV" v) :id))
           (entries (list (list :id "ow" :lost t :title "In W"
                                :session (list :buffer nil :status 'not-running
                                               :lost t :owner-id "ow"))
                          (list :id "ov" :lost t :title "In V"
                                :session (list :buffer nil :status 'not-running
                                               :lost t :owner-id "ov")))))
      (rsr/agent-workspace--member-set "keel:ow" w fw)
      (rsr/agent-workspace--member-set "keel:ov" v fv)
      (rsr/agent-workspace--set-current w)
      (rsr/agent-attachments-test--with-dashboard
        (cl-letf (((symbol-function 'rsr/agent-sessions--live-entries) (lambda () entries))
                  ((symbol-function 'rsr/agent-attachments--read-new-item)
                   (lambda (_kind _owner)
                     (list :kind 'plan :target "file:/zz/for-fv/" :label "For FV")))
                  ((symbol-function 'message) #'ignore))
          (rsr/agent-sessions--refresh)
          (rsr/agent-attachments-test--goto 'rsr/agent-session-folder fv)
          (call-interactively #'rsr/agent-jump-attach-plan)
          (should (equal '("For FV")
                         (mapcar (lambda (r) (plist-get r :label))
                                 (rsr/agent-attachments--rows
                                  (list (rsr/agent-attachments--owner 'folder fv))))))
          (should-not (rsr/agent-attachments--rows
                       (list (rsr/agent-attachments--owner 'folder fw))))
          (should-not (rsr/agent-attachments--rows (list (rsr/agent-acceptance-test--ws w))))
          (should (eql w rsr/agent-workspace-current)))))))

(ert-deftest rsr/agent-acceptance-attach-the-same-plan-three-ways-is-one-entry-with-the-label ()
  "The key from A1's window, the key at A1's row, and emacs-share, with three
spellings of the path: one entry with the user's label.  On F as well, a second
entry; relabelling one leaves the other."
  (rsr/agent-acceptance-test--with-db
    (let* ((home (file-name-as-directory (file-truename (make-temp-file "audit-home-" t))))
           (process-environment (cons (concat "HOME=" home) process-environment))
           (plans (file-name-as-directory (expand-file-name "Plans/task" home)))
           (link (expand-file-name "plans-link" home))
           (w (rsr/agent-workspace--create "W"))
           (folder (plist-get (rsr/agent-sessions--folder-create "F" w) :id))
           (f (rsr/agent-attachments--owner 'folder folder))
           (a1 (rsr/agent-attachments--owner 'session "sid1"))
           (buf (rsr/agent-acceptance-test--terminal "t1"))
           (sessions (list (cons "t1" (list :agent-session-id "sid1")))))
      (make-directory plans t)
      (make-symbolic-link (directory-file-name plans) link)
      (rsr/agent-workspace--member-set "sid1" w folder)
      (rsr/agent-workspace--set-current w)
      (puthash "t1" (list :buffer buf :agent-session-id "sid1" :agent-type "claude"
                          :worktree-path "/tmp/")
               rsr/agent-sessions)
      (unwind-protect
          (cl-letf (((symbol-function 'message) #'ignore))
            ;; 1. The key, from inside A1's window; the picker gives "~/…".
            (cl-letf (((symbol-function 'rsr/agent-attachments--read-new-item)
                       (lambda (&rest _) (list :kind 'plan :target "file:~/Plans/task"
                                               :label "My plan"))))
              (with-current-buffer buf (call-interactively #'rsr/agent-jump-attach-plan)))
            ;; 2. The key at A1's dashboard row (its level), the true spelling, another label.
            (cl-letf (((symbol-function 'rsr/agent-attachments--level) (lambda () a1))
                      ((symbol-function 'rsr/agent-attachments--read-new-item)
                       (lambda (&rest _) (list :kind 'plan :target (concat "file:" plans)
                                               :label "From the row"))))
              (call-interactively #'rsr/agent-jump-attach-plan))
            ;; 3. emacs-share from A1's terminal, through a symbolic link.
            (rsr/agent-sessions-test--with-share-sessions sessions
              (rsr/agent-sessions-share-folder "t1" "plans" link))
            (let ((rows (rsr/agent-attachments--rows (list a1))))
              (should (= 1 (length rows)))
              (should (equal "My plan" (plist-get (car rows) :label)))
              (should (equal (concat "file:" plans) (plist-get (car rows) :target))))
            ;; On F as well: a second entry.
            (cl-letf (((symbol-function 'rsr/agent-attachments--level) (lambda () f))
                      ((symbol-function 'rsr/agent-attachments--read-new-item)
                       (lambda (&rest _) (list :kind 'plan :target (concat "file:" plans)
                                               :label "F's plan"))))
              (call-interactively #'rsr/agent-jump-attach-plan))
            (let ((mine (car (rsr/agent-attachments--rows (list a1))))
                  (folders (car (rsr/agent-attachments--rows (list f)))))
              (should (/= (plist-get mine :id) (plist-get folders :id)))
              (rsr/agent-attachments--set (plist-get mine :id) 'label "Renamed")
              (should (equal "Renamed" (plist-get (rsr/agent-attachments--row (plist-get mine :id))
                                                  :label)))
              (should (equal "F's plan" (plist-get (rsr/agent-attachments--row (plist-get folders :id))
                                                   :label)))))
        (remhash "t1" rsr/agent-sessions)
        (remhash "t1" rsr/agent-session-id->buffer)
        (kill-buffer buf)
        (delete-directory home t)))))

(ert-deftest rsr/agent-acceptance-edit-changes-only-the-entry-it-was-asked-about ()
  "Relabel, re-kind and move each change one entry; its neighbours stay as they were."
  (rsr/agent-acceptance-test--with-db
    (let* ((w (rsr/agent-workspace--create "W"))
           (folder (plist-get (rsr/agent-sessions--folder-create "F" w) :id))
           (f (rsr/agent-attachments--owner 'folder folder))
           (ws (rsr/agent-acceptance-test--ws w))
           (a1 (progn (rsr/agent-workspace--member-set "sid1" w folder)
                      (rsr/agent-attachments--owner 'session "sid1")))
           (one (plist-get (rsr/agent-attachments--attach a1 'other "https://example.invalid/1" "One") :id))
           (two (plist-get (rsr/agent-attachments--attach a1 'other "https://example.invalid/2" "Two") :id))
           (three (plist-get (rsr/agent-attachments--attach a1 'other "https://example.invalid/3" "Three") :id)))
      (rsr/agent-workspace--member-set "sid1" w folder)
      (rsr/agent-workspace--set-current w)
      (cl-flet ((snap (id) (rsr/agent-attachments--row id))
                (picker () (rsr/agent-attachments-test--search-at ws)))
        (let ((one0 (snap one)) (three0 (snap three)))
          (let ((picker (picker)))
            (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "Relabelled")))
              (rsr/agent-attachments-test--act picker "Two" "l")))
          (should (equal "Relabelled" (plist-get (snap two) :label)))
          (let ((picker (picker)))
            (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "pull request")))
              (rsr/agent-attachments-test--act picker "Relabelled" "K")))
          (should (eq 'pr (plist-get (snap two) :kind)))
          (cl-letf (((symbol-function 'rsr/agent-attachments--read-owner) (lambda (&rest _) f)))
            (rsr/agent-attachments-test--act (picker) "Relabelled" "m"))
          (should (eq 'folder (plist-get (snap two) :owner-kind)))
          (should (equal one0 (snap one)))
          (should (equal three0 (snap three)))
          (let ((picker (picker)) asked)
            (cl-letf (((symbol-function 'y-or-n-p) (lambda (prompt) (setq asked prompt) t)))
              (rsr/agent-attachments-test--act picker "One" "k"))
            (should (string-prefix-p "Remove One from " asked)))
          (should-not (snap one))
          (should (equal three0 (snap three)))
          (should (snap two)))))))

(ert-deftest rsr/agent-acceptance-list-from-a-shared-repository-file-follows-the-current-workspace ()
  "A repository attached to W and V: from one of its files the list shows W's
attachments while in W, V's while in V, and never asks which."
  (rsr/agent-acceptance-test--with-db
    (let* ((places (rsr/agent-workspace-test--places root))
           (main (cdr (assoc "@ROOT@" places)))
           (w (rsr/agent-workspace--create "W"))
           (v (rsr/agent-workspace--create "V"))
           (file (find-file-noselect (expand-file-name "file.txt" main))))
      (rsr/agent-attachments--attach (rsr/agent-acceptance-test--ws w) 'codebase (concat "file:" main))
      (rsr/agent-attachments--attach (rsr/agent-acceptance-test--ws v) 'codebase (concat "file:" main))
      (rsr/agent-attachments--attach (rsr/agent-acceptance-test--ws w) 'plan "file:/zz/w-plan/" "W plan")
      (rsr/agent-attachments--attach (rsr/agent-acceptance-test--ws v) 'plan "file:/zz/v-plan/" "V plan")
      (unwind-protect
          (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) (ert-fail "asked")))
                    ((symbol-function 'read-string) (lambda (&rest _) (ert-fail "asked")))
                    ((symbol-function 'y-or-n-p) (lambda (&rest _) (ert-fail "asked"))))
            (with-current-buffer file
              (dolist (case `((,w "W plan" "V plan") (,v "V plan" "W plan")))
                (pcase-let ((`(,workspace ,shown ,hidden) case))
                  (rsr/agent-workspace--set-current workspace)
                  (let* ((picker (rsr/agent-attachments-test--inspect-search #'rsr/agent-jump-list))
                         (labels (rsr/agent-attachments-test--labels picker)))
                    (should (member shown labels))
                    (should-not (member hidden labels)))))))
        (kill-buffer file)))))

(ert-deftest rsr/agent-acceptance-list-a-deleted-worktree-stays-listed-as-missing ()
  (rsr/agent-acceptance-test--with-db
    (let* ((places (rsr/agent-workspace-test--places root))
           (main (cdr (assoc "@ROOT@" places)))
           (wt (cdr (assoc "@WT@" places)))
           (w (rsr/agent-workspace--create "Named"))
           (id (plist-get (rsr/agent-attachments--attach (rsr/agent-acceptance-test--ws w) 'worktree
                                                         (concat "file:" wt) "The worktree")
                          :id)))
      (rsr/agent-workspace--set-current w)
      (cl-flet ((picker-text () (rsr/agent-attachments-test--picker-text
                                 (rsr/agent-attachments-test--search-at (rsr/agent-acceptance-test--ws w)))))
        (should-not (string-match-p "(missing)" (picker-text)))
        (rsr/agent-workspace-test--git main "worktree" "remove" "--force" wt)
        (should-not (file-exists-p wt))
        (should (string-match-p "The worktree.*(missing)" (picker-text)))
        (should (rsr/agent-attachments--row id))))))

(ert-deftest rsr/agent-acceptance-attach-an-agent-of-another-workspace-is-a-shortcut-moving-is-separate ()
  (rsr/agent-acceptance-test--with-db
    (let* ((w (rsr/agent-workspace--create "W"))
           (v (rsr/agent-workspace--create "V"))
           (ws (rsr/agent-acceptance-test--ws w))
           (vagent (rsr/agent-attachments--owner 'session "sid-v"))
           (target "agent-session:claude::sid-v::/tmp/"))
      (rsr/agent-workspace--member-set "sid-v" v)
      (rsr/agent-workspace--member-set "sid-w" w)
      (rsr/agent-workspace--set-current w)
      (rsr/agent-attachments--attach vagent 'plan "file:/zz/v-plan/" "V's plan")
      (rsr/agent-attachments--attach vagent 'other "https://example.invalid/r" "Sent" 'inbox)
      (cl-letf (((symbol-function 'rsr/agent-attachments--read-new-item)
                 (lambda (&rest _) (list :kind 'agent :target target :label "V's agent")))
                ((symbol-function 'message) #'ignore))
        (cl-letf (((symbol-function 'rsr/agent-attachments--level) (lambda () ws)))
          (call-interactively #'rsr/agent-jump-attach-agent)))
      (should (equal (list target)
                     (mapcar (lambda (r) (plist-get r :target))
                             (rsr/agent-attachments--rows (list ws) '(agent)))))
      ;; The agent is still V's, with its things.
      (should (eql v (plist-get (rsr/agent-workspace--member "sid-v") :workspace-id)))
      (should (= 2 (length (rsr/agent-attachments--rows (list vagent)))))
      (should (= 1 (rsr/agent-attachments--unread-count vagent)))
      ;; Removing the entry leaves it untouched.
      (rsr/agent-attachments--dismiss
       (plist-get (car (rsr/agent-attachments--rows (list ws) '(agent))) :id))
      (should (eql v (plist-get (rsr/agent-workspace--member "sid-v") :workspace-id)))
      (should (= 2 (length (rsr/agent-attachments--rows (list vagent)))))
      (should (= 1 (rsr/agent-attachments--unread-count vagent)))
      ;; Moving is a different action.
      (rsr/agent-workspace-move "sid-v" w)
      (should (eql w (plist-get (rsr/agent-workspace--member "sid-v") :workspace-id)))
      (should (= 2 (length (rsr/agent-attachments--rows (list vagent)))))
      (should (= 1 (rsr/agent-attachments--unread-count vagent)))
      (should (cl-every (lambda (r) (eql w (plist-get r :workspace-id)))
                        (rsr/agent-attachments--rows (list vagent)))))))

;;;; Inbox

(ert-deftest rsr/agent-acceptance-inbox-a-summary-sent-while-in-v-is-unread-on-a1 ()
  (rsr/agent-acceptance-test--with-db
    (let* ((w (rsr/agent-workspace--create "W"))
           (v (rsr/agent-workspace--create "V"))
           (folder (plist-get (rsr/agent-sessions--folder-create "F" w) :id))
           (a1 (rsr/agent-attachments--owner 'session "sid1"))
           (source (file-truename (make-temp-file "audit-summary-" nil ".md")))
           (a1buf (rsr/agent-acceptance-test--terminal "t1"))
           (childbuf (rsr/agent-acceptance-test--terminal "t2"))
           (sessions (list (cons "t1" (list :agent-session-id "sid1"))
                           (cons "t2" (list :agent-session-id "sid-child"))))
           (entries (list (list :id "t1" :title "Agent one"
                                :session (list :buffer a1buf :agent-session-id "sid1"
                                               :agent-type "claude" :status 'stopped)))))
      (rsr/agent-workspace--member-set "sid1" w folder)
      (rsr/agent-workspace--member-set "vterm" v)
      (rsr/agent-workspace--set-current v)
      (with-temp-file source (insert "# Summary\n"))
      (unwind-protect
          (rsr/agent-sessions-test--with-share-sessions sessions
            (should (string-prefix-p "Attached file"
                                     (rsr/agent-sessions-share-attach
                                      "t2" "file" source "Findings" "sid-child" "t1")))
            (should (eql v rsr/agent-workspace-current))
            (should (= 1 (rsr/agent-attachments--unread-count a1)))
            (let ((picker (rsr/agent-attachments-test--search-at a1)))
              (should (string-match-p "Findings.*unread" (rsr/agent-attachments-test--picker-text picker))))
            ;; A1's row carries a mark; no file is drawn on it.
            (let ((dash (generate-new-buffer " *audit-dash*")))
              (unwind-protect
                  (with-current-buffer dash
                    (rsr/agent-sessions-mode)
                    (cl-letf (((symbol-function 'rsr/agent-sessions--live-entries)
                               (lambda () entries)))
                      (rsr/agent-sessions--refresh))
                    (should (string-match-p "Agent one ✉1" (buffer-string)))
                    (should-not (string-match-p (regexp-quote (file-name-nondirectory source))
                                                (buffer-string)))
                    (should-not (string-match-p "Findings" (buffer-string))))
                (kill-buffer dash)))
            ;; Opening it marks it read; it stays in the inbox.
            (cl-letf (((symbol-function 'rsr/agent-workspace--before-jump) #'ignore))
              (let ((row (car (rsr/agent-attachments--rows (list a1) nil 'inbox))))
                (should (rsr/agent-attachments--open row))
                (when (get-file-buffer source) (kill-buffer (get-file-buffer source)))))
            (should (= 0 (rsr/agent-attachments--unread-count a1)))
            (let ((rows (rsr/agent-attachments--rows (list a1) nil 'inbox)))
              (should (= 1 (length rows)))
              (should (plist-get (car rows) :read-at))))
        (delete-file source)
        (mapc (lambda (id) (remhash id rsr/agent-session-id->buffer)) '("t1" "t2"))
        (mapc #'kill-buffer (list a1buf childbuf))))))

;;;; History

(ert-deftest rsr/agent-acceptance-history-an-ended-workspace-leaves-a-clean-restart-and-its-past ()
  "Removing W's last row removes W from both views; starting it again from the
repository shows nothing hand-made and no folders; the history lists the earlier
ones, F's too, and one can be attached again."
  (rsr/agent-acceptance-test--with-db
    (let* ((places (rsr/agent-workspace-test--places root))
           (main (cdr (assoc "@ROOT@" places)))
           (v (rsr/agent-workspace--create "V"))
           (shell (generate-new-buffer " *audit-w-shell*"))
           (rsr/agent-sessions-display-side nil))
      (unwind-protect
          (cl-letf (((symbol-function 'rsr/agent-sessions--terminal-open)
                     (lambda (&rest _) shell))
                    ((symbol-function 'pop-to-buffer) #'ignore))
            (let* ((w (rsr/agent-workspace-from-repo main))
                   (folder (plist-get (rsr/agent-sessions--folder-create "F" w) :id))
                   (a1 (rsr/agent-attachments--owner 'session "sid1")))
              (rsr/agent-workspace--member-set "sid1" w folder)
              (rsr/agent-workspace--member-set "vterm" v)
              (rsr/agent-workspace--working-view-set w t)
              (rsr/agent-workspace--working-view-set v t)
              (rsr/agent-attachments--attach (rsr/agent-acceptance-test--ws w) 'plan "file:/zz/w-plan/" "W plan")
              (rsr/agent-attachments--attach (rsr/agent-attachments--owner 'folder folder)
                                             'plan "file:/zz/f-plan/" "F plan")
              (rsr/agent-attachments--attach a1 'other "https://example.invalid/a1" "A1 link")
              (let ((entries (list (list :id "vt" :title "V agent"
                                         :session (list :buffer nil :status 'not-running
                                                        :lost t :owner-id "vt"))
                                   (list :id "w1" :title "W agent"
                                         :session (list :buffer nil :status 'not-running
                                                        :lost t :owner-id "w1")))))
                (rsr/agent-workspace--member-set "keel:vt" v)
                (rsr/agent-workspace--member-remove "vterm")
                (cl-letf (((symbol-function 'rsr/agent-sessions--live-entries)
                           (lambda () (seq-filter
                                       (lambda (e) (rsr/agent-workspace--member
                                                    (concat "keel:" (plist-get e :id))))
                                       entries))))
                  (rsr/agent-workspace--member-set "keel:w1" w)
                  (rsr/agent-sessions-list)
                  (rsr/agent-sessions-working-view)
                  (rsr/agent-sessions-test--show (get-buffer rsr/agent-sessions-buffer-name)
                                                (get-buffer "*agent-sessions: working*"))
                  (should (string-match-p "^\\(● \\)?repo" (rsr/agent-acceptance-test--text rsr/agent-sessions-buffer-name)))
                  ;; The last rows of W go.
                  (dolist (m (rsr/agent-workspace--members w))
                    (should (eql w (plist-get (rsr/agent-workspace--get w) :id)))
                    (should-not (plist-get (rsr/agent-workspace--get w) :ended-at))
                    (rsr/agent-workspace--member-ended (plist-get m :key) "A row"))
                  (should-not (memq w (mapcar (lambda (x) (plist-get x :id))
                                              (rsr/agent-workspace--live))))
                  (should-not (memq w (rsr/agent-workspace--working-view)))
                  (rsr/agent-sessions--refresh-if-visible)
                  (dolist (name (list rsr/agent-sessions-buffer-name "*agent-sessions: working*"))
                    (when (get-buffer name)
                      (should-not (string-match-p "^\\(● \\)?repo" (rsr/agent-acceptance-test--text name))))))
                ;; Start it again from the repository.
                (let ((new (rsr/agent-workspace-from-repo main)))
                  (should (/= new w))
                  (should-not (rsr/agent-attachments--rows (list (rsr/agent-acceptance-test--ws new))))
                  (should-not (rsr/agent-sessions--folders-for-workspace new))
                  (let* ((picker (rsr/agent-attachments-test--inspect-picker (rsr/agent-attachments-history "repo")))
                         (text (rsr/agent-attachments-test--picker-text picker)))
                    (dolist (label '("W plan" "F plan" "A1 link" "folder F"))
                      (should (string-match-p label text)))
                    (rsr/agent-attachments-test--act picker "F plan" "a"))
                  (should (equal '("F plan")
                                 (mapcar (lambda (r) (plist-get r :label))
                                         (rsr/agent-attachments--rows (list (rsr/agent-acceptance-test--ws new))))))))))
        (dolist (b (list shell (get-buffer rsr/agent-sessions-buffer-name)
                         (get-buffer "*agent-sessions: working*")))
          (when (buffer-live-p b) (kill-buffer b)))))))

;;;; Views and silence

(ert-deftest rsr/agent-acceptance-silence-out-of-view-agent-gives-no-alert-is-marked-and-mails ()
  "With only V in the working view, an agent in W needing attention gives no
alert, its row is marked in the full dashboard, and its mail to V's agent is delivered."
  (rsr/agent-acceptance-test--with-db
    (let* ((w (rsr/agent-workspace--create "W"))
           (v (rsr/agent-workspace--create "V"))
           (wbuf (rsr/agent-acceptance-test--terminal "tw"))
           (vbuf (rsr/agent-acceptance-test--terminal "tv"))
           (rsr/agent-session-notify-on-attention t)
           (rsr/agent-sessions-display-side nil)
           (wsession (list :buffer wbuf :agent-session-id "sid-w" :agent-type "claude"
                           :status 'running))
           (vsession (list :buffer vbuf :agent-session-id "sid-v" :agent-type "claude"
                           :status 'running))
           alerts)
      (puthash "tw" wsession rsr/agent-sessions)
      (puthash "tv" vsession rsr/agent-sessions)
      (rsr/agent-workspace--member-set "tw" w)
      (rsr/agent-workspace--member-set "tv" v)
      (rsr/agent-workspace--working-view-set v t)
      (rsr/agent-workspace--set-current v)
      (unwind-protect
          (cl-letf (((symbol-function 'rsr/agent-session--notify-attention)
                     (lambda (&rest args) (push args alerts)))
                    ((symbol-function 'pop-to-buffer) #'ignore)
                    ((symbol-function 'rsr/agent-orchestration-deliver) #'ignore))
            (let ((file (make-temp-file "audit-event-")))
              (with-temp-file file
                (insert (json-serialize '((hook_event_name . "Stop") (session_id . "sid-w")))))
              (rsr/agent-hook-notify "tw" "claude" file))
            (should-not alerts)
            (should (eq 'needs-attention (plist-get (gethash "tw" rsr/agent-sessions) :status)))
            ;; The full dashboard marks the row and the workspace.
            (let ((entries (list (list :id "tw" :title "W agent" :session (gethash "tw" rsr/agent-sessions))
                                 (list :id "tv" :title "V agent" :session vsession))))
              (cl-letf (((symbol-function 'rsr/agent-sessions--live-entries) (lambda () entries)))
                (rsr/agent-sessions-list)
                (with-current-buffer rsr/agent-sessions-buffer-name
                  (let ((text (buffer-string)))
                    (should (string-match-p "^W.* !" text))
                    (goto-char (point-min))
                    (search-forward "W agent")
                    (should (memq 'rsr/agent-session-needs-attention
                                  (ensure-list (get-text-property (match-beginning 0)
                                                                  'font-lock-face))))))))
            ;; Mail from W's agent to V's agent still arrives.
            (let ((result (rsr/agent-orchestration-send "tw" "tv" "status" "From W" "hello" "" "")))
              (should (string-prefix-p "Sent status to tv" result)))
            (should (string-match-p "From W" (rsr/agent-orchestration-check "tv" nil nil))))
        (when (get-buffer rsr/agent-sessions-buffer-name)
          (kill-buffer rsr/agent-sessions-buffer-name))
        (dolist (id '("tw" "tv"))
          (remhash id rsr/agent-sessions)
          (remhash id rsr/agent-session-id->buffer))
        (mapc #'kill-buffer (list wbuf vbuf))))))

(ert-deftest rsr/agent-acceptance-working-view-runs-the-row-actions-of-the-full-dashboard ()
  "The actions on a row work the same in the working view; adding and taking out
a workspace changes only what is shown."
  (rsr/agent-acceptance-test--with-db
    (let* ((w (rsr/agent-workspace--create "W"))
           (folder (plist-get (rsr/agent-sessions--folder-create "F" w) :id))
           (buf (rsr/agent-acceptance-test--terminal "t1"))
           (session (list :buffer buf :agent-session-id "sid1" :agent-type "claude"
                          :status 'stopped :worktree-path "/tmp/"))
           (entries (list (list :id "t1" :title "Row" :session session)))
           (rsr/agent-sessions-display-side nil))
      (puthash "t1" session rsr/agent-sessions)
      (rsr/agent-workspace--member-set "sid1" w folder)
      (rsr/agent-workspace--working-view-set w t)
      (rsr/agent-workspace--set-current w)
      (unwind-protect
          (cl-letf (((symbol-function 'rsr/agent-sessions--live-entries) (lambda () entries))
                    ((symbol-function 'pop-to-buffer) #'ignore)
                    ((symbol-function 'message) #'ignore))
            (rsr/agent-sessions-list)
            (rsr/agent-sessions-working-view)
            (rsr/agent-sessions-test--show (get-buffer rsr/agent-sessions-buffer-name)
                                                (get-buffer "*agent-sessions: working*"))
            (let ((work (get-buffer "*agent-sessions: working*"))
                  (full (get-buffer rsr/agent-sessions-buffer-name))
                  (n 0))
              (dolist (b (list full work))
                (with-current-buffer b
                  (rsr/agent-attachments-test--goto 'rsr/agent-session-row "t1")
                  (should (equal (rsr/agent-attachments--owner 'session "sid1")
                                 (rsr/agent-attachments--level)))
                  (cl-letf (((symbol-function 'rsr/agent-attachments--read-new-item)
                             (lambda (&rest _)
                               (list :kind 'other
                                     :target (format "https://example.invalid/%d" (cl-incf n))
                                     :label (buffer-name b)))))
                    (call-interactively #'rsr/agent-jump-attach-other))))
              (should (= 2 (length (rsr/agent-attachments--rows
                                    (list (rsr/agent-attachments--owner 'session "sid1"))))))
              ;; The list, the folder rename and the move work from a working-view row too.
              (with-current-buffer work
                (rsr/agent-attachments-test--goto 'rsr/agent-session-folder folder)
                (should (equal (rsr/agent-attachments--owner 'folder folder)
                               (rsr/agent-attachments--level))))
              ;; Taking W out of the view changes what the working view shows, not the full one.
              (with-current-buffer work
                (rsr/agent-attachments-test--goto 'rsr/agent-session-workspace
                                                  (list :id w :name "W"))
                (rsr/agent-sessions-toggle-working-view))
              (should-not (memq w (rsr/agent-workspace--working-view)))
              (should (string-match-p "^\\(● \\)?W" (rsr/agent-acceptance-test--text full)))
              (should-not (string-match-p "^\\(● \\)?W" (rsr/agent-acceptance-test--text work)))
              (should (= 2 (length (rsr/agent-attachments--rows
                                    (list (rsr/agent-attachments--owner 'session "sid1"))))))
              (should (rsr/agent-workspace--member "sid1"))
              ;; Putting it back, from the full dashboard, shows it again.
              (with-current-buffer full
                (rsr/agent-attachments-test--goto 'rsr/agent-session-workspace
                                                  (list :id w :name "W"))
                (rsr/agent-sessions-toggle-working-view))
              (should (memq w (rsr/agent-workspace--working-view)))
              (should (string-match-p "^\\(● \\)?W" (rsr/agent-acceptance-test--text work)))))
        (remhash "t1" rsr/agent-sessions)
        (remhash "t1" rsr/agent-session-id->buffer)
        (kill-buffer buf)
        (dolist (b (list (get-buffer rsr/agent-sessions-buffer-name)
                         (get-buffer "*agent-sessions: working*")))
          (when (buffer-live-p b) (kill-buffer b)))))))

;;;; Restart

(ert-deftest rsr/agent-acceptance-restart-everything-is-as-it-was-left ()
  "After the database is closed and opened again, as a restart does: the current
workspace, each workspace's saved screen, the attachments, the inbox and the
working view are as they were left, and switching restores a saved screen."
  (rsr/agent-acceptance-test--with-db
    (let* ((w (rsr/agent-workspace--create "W"))
           (v (rsr/agent-workspace--create "V"))
           (shell (rsr/agent-acceptance-test--terminal "t-w"))
           (note (generate-new-buffer " *audit-restart-note*"))
           (scratch (get-buffer-create "*scratch*"))
           (state-w '(root (buffer . "kept-w")))
           (state-v '(root (buffer . "kept-v"))))
      (rsr/agent-workspace--member-set "t-w" w)
      (rsr/agent-workspace--member-set "t-v" v)
      (rsr/agent-workspace--member-set "sid-w" w)
      (rsr/agent-workspace--working-view-set v t)
      (rsr/agent-attachments--attach (rsr/agent-acceptance-test--ws w) 'plan "file:/zz/w/" "W plan")
      (rsr/agent-attachments--attach (rsr/agent-attachments--owner 'session "sid-w") 'other
                                     "https://example.invalid/in" "Inbox item" 'inbox "sender")
      (rsr/agent-workspace--screen-save w state-w)
      (rsr/agent-workspace--screen-save v state-v)
      (rsr/agent-workspace--set-current w)
      (unwind-protect
          (save-window-excursion
            (sqlite-close rsr/agent-sessions--db)
            (setq rsr/agent-sessions--db nil
                  rsr/agent-workspace-current nil
                  rsr/agent-workspace--current-name nil)
            (should (eql w (rsr/agent-workspace--current)))
            (rsr/agent-workspace--load-current)
            (should (eql w rsr/agent-workspace-current))
            (should (equal state-w (rsr/agent-workspace--screen w)))
            (should (equal state-v (rsr/agent-workspace--screen v)))
            (should (equal (list v) (rsr/agent-workspace--working-view)))
            (should (equal '("W plan")
                           (mapcar (lambda (r) (plist-get r :label))
                                   (rsr/agent-attachments--rows (list (rsr/agent-acceptance-test--ws w))))))
            (should (= 1 (rsr/agent-attachments--unread-count
                          (rsr/agent-attachments--owner 'session "sid-w"))))
            ;; A saved screen comes back when its workspace is switched to.
            (delete-other-windows)
            (set-window-buffer (selected-window) shell)
            (set-window-buffer (split-window-right) note)
            (rsr/agent-workspace--set-current w)
            (rsr/agent-workspace--track)
            (rsr/agent-workspace--switch-to v)
            (delete-other-windows)
            (set-window-buffer (selected-window) scratch)
            (rsr/agent-workspace--track)
            (sqlite-close rsr/agent-sessions--db)
            (setq rsr/agent-sessions--db nil)
            (rsr/agent-workspace--switch-to w)
            (should (get-buffer-window shell))
            (should (get-buffer-window note)))
        (kill-buffer shell)
        (kill-buffer note)))))

(provide 'agent-workspace-user-acceptance-test)
;;; agent-workspace-user-acceptance-test.el ends here
