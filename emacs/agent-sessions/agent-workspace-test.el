;;; agent-workspace-test.el --- Workspace store tests -*- lexical-binding: t; -*-

(require 'cl-lib)
(require 'ert)
(require 'agent-workspace)
(require 'agent-attachments)
(require 'agent-sessions-shared)
(require 'agent-sessions-restore)

(defvar rsr/agent-sessions-hook-refresh-delay)

(defmacro rsr/agent-workspace-test--with-db (&rest body)
  "Run BODY with a fresh on-disk database, removed afterwards."
  (declare (indent 0))
  `(let* ((dir (make-temp-file "agent-workspace-" t))
          (rsr/agent-sessions-db-file (expand-file-name "test.db" dir))
          (rsr/agent-sessions--db nil)
          (rsr/agent-sessions--db-data-version nil)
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
          (rsr/agent-sessions-hook-refresh-delay 60))
     (unwind-protect (progn ,@body)
       (rsr/agent-sessions--cancel-hook-refresh)
       (when rsr/agent-workspace--screen-timer
         (cancel-timer rsr/agent-workspace--screen-timer))
       (when (sqlitep rsr/agent-sessions--db)
         (sqlite-close rsr/agent-sessions--db))
       (delete-directory dir t))))

(ert-deftest rsr/agent-workspace-store-names-home-and-renaming ()
  (rsr/agent-workspace-test--with-db
    (let* ((home (expand-file-name "repo" dir))
           (a (progn (make-directory home)
                     (rsr/agent-workspace--create "A" (concat home "/."))))
           (b (rsr/agent-workspace--create "B")))
      (should (integerp a))
      (should (equal (rsr/agent-workspace--get a)
                     (rsr/agent-workspace--by-name "A")))
      (should (equal "B" (plist-get (rsr/agent-workspace--get b) :name)))
      (should-not (plist-get (rsr/agent-workspace--get b) :home))
      (should (equal (rsr/agent-sessions--canonical-path home)
                     (plist-get (rsr/agent-workspace--by-home home) :home)))
      (should-not (rsr/agent-workspace--by-home nil))
      (should-error (rsr/agent-workspace--create "A") :type 'user-error)
      (should-error (rsr/agent-workspace--rename b "A") :type 'user-error)
      (should (eq t (rsr/agent-workspace--rename a "A")))
      (should (eq t (rsr/agent-workspace--rename a "C")))
      (should-not (rsr/agent-workspace--by-name "A"))
      (should (= a (plist-get (rsr/agent-workspace--by-name "C") :id)))
      (rsr/agent-workspace--end a)
      (should-not (rsr/agent-workspace--by-home home))
      (should-not (rsr/agent-workspace--by-name "C"))
      (should (/= a (rsr/agent-workspace--create "C")))
      (should (equal (list a) (mapcar (lambda (w) (plist-get w :id))
                                     (rsr/agent-workspace--history "C")))))))

(ert-deftest rsr/agent-workspace-store-recency-within-one-second ()
  (rsr/agent-workspace-test--with-db
    (cl-letf (((symbol-function 'rsr/agent-sessions--now) (lambda () 100)))
      (let ((a (rsr/agent-workspace--create "A"))
            (b (rsr/agent-workspace--create "B")))
        (should (equal (list "B" "A") (mapcar (lambda (w) (plist-get w :name))
                                             (rsr/agent-workspace--live))))
        (rsr/agent-workspace--touch a)
        (should (equal (list "A" "B") (mapcar (lambda (w) (plist-get w :name))
                                             (rsr/agent-workspace--live))))
        (rsr/agent-workspace--end b)
        (should (equal (list (rsr/agent-workspace--get a)) (rsr/agent-workspace--live)))))))

(ert-deftest rsr/agent-workspace-store-members ()
  (rsr/agent-workspace-test--with-db
    (let ((a (rsr/agent-workspace--create "A"))
          (b (rsr/agent-workspace--create "B")))
      (rsr/agent-workspace--member-set "agent" a)
      (should (equal (list :key "agent" :workspace-id a :folder-id nil)
                     (rsr/agent-workspace--member "agent")))
      (rsr/agent-workspace--member-set "agent" b)
      (should (= 0 (rsr/agent-workspace--member-count a)))
      (rsr/agent-workspace--member-rekey "agent" "new")
      (rsr/agent-workspace--member-rekey "missing" "new")
      (rsr/agent-workspace--member-rekey "new" "new")
      (rsr/agent-workspace--member-set "temporary" a)
      (rsr/agent-workspace--member-rekey "temporary" "new")
      (should-not (rsr/agent-workspace--member "agent"))
      (should-not (rsr/agent-workspace--member "temporary"))
      (should (= 1 (rsr/agent-workspace--member-count b)))
      (should (equal (list (list :key "new" :workspace-id b :folder-id nil))
                     (rsr/agent-workspace--members b)))
      (rsr/agent-workspace--member-remove "new")
      (should-not (rsr/agent-workspace--member "new"))
      (should (= 0 (rsr/agent-workspace--member-count b))))))

(ert-deftest rsr/agent-workspace-member-writers-keep-cache-in-sync ()
  "Every writer of `members' keeps `--workspace-members-cached' equal to SQL."
  (rsr/agent-workspace-test--with-db
    (let* ((rsr/agent-sessions--folders-loaded-p nil)
           (rsr/agent-sessions--folders nil)
           (rsr/agent-sessions--folder-assignments nil)
           (rsr/agent-sessions--workspace-assignments nil)
           (a (rsr/agent-workspace--create "Alpha"))
           (b (rsr/agent-workspace--create "Beta"))
           (fa (rsr/agent-sessions--folder-create "FA" a))
           (fb (rsr/agent-sessions--folder-create "FB" b))
           (sort-members (lambda (rows)
                           (sort (copy-sequence rows)
                                 (lambda (x y)
                                   (string< (plist-get x :key)
                                            (plist-get y :key))))))
           (assert-sync
            (lambda ()
              (dolist (ws (list a b))
                (should (equal (funcall sort-members (rsr/agent-workspace--members ws))
                               (funcall sort-members
                                        (rsr/agent-sessions--workspace-members-cached ws))))))))
      ;; Load the cache before any writes so we test live write-through/invalidation.
      (rsr/agent-sessions--load-folders)
      (funcall assert-sync)
      ;; --member-set: add, change folder, move across workspaces.
      (rsr/agent-workspace--member-set "m1" a (plist-get fa :id))
      (rsr/agent-workspace--member-set "m2" a (plist-get fa :id))
      (funcall assert-sync)
      (rsr/agent-workspace--member-set "m2" a nil)
      (funcall assert-sync)
      (rsr/agent-workspace--member-set "m2" b (plist-get fb :id))
      (funcall assert-sync)
      ;; --folder-delete: clears folder_id in both DB and loaded map.
      (rsr/agent-sessions--folder-delete fa)
      (funcall assert-sync)
      (should-not (plist-get (car (rsr/agent-sessions--workspace-members-cached a)) :folder-id))
      ;; --folder-delete also handles nil assignment map safely, invalidating
      ;; the cache so `assert-sync' reloads fresh from SQLite.
      (let ((rsr/agent-sessions--folder-assignments nil))
        (rsr/agent-sessions--folder-delete fb))
      (should-not rsr/agent-sessions--folders-loaded-p)
      (funcall assert-sync)
      ;; --load-folders guards on both assignment maps being hash tables.
      (let ((rsr/agent-sessions--folder-assignments nil))
        (should rsr/agent-sessions--folders-loaded-p)
        (rsr/agent-sessions--load-folders)
        (should (hash-table-p rsr/agent-sessions--folder-assignments)))
      ;; --member-remove
      (rsr/agent-workspace--member-remove "m1")
      (funcall assert-sync)
      ;; --member-rekey onto fresh key, then onto existing key.
      (rsr/agent-workspace--member-set "m1" a)
      (rsr/agent-workspace--member-rekey "m1" "m1-new")
      (funcall assert-sync)
      (rsr/agent-workspace--member-rekey "m1-new" "m2")
      (funcall assert-sync)
      ;; --member-ended: removing one member keeps workspace; last ends it.
      (let ((c (rsr/agent-workspace--create "Gamma")))
        (rsr/agent-workspace--member-set "c1" c)
        (rsr/agent-workspace--member-set "c2" c)
        (rsr/agent-workspace--member-ended "c1" "C1")
        (should (equal (list (list :key "c2" :workspace-id c :folder-id nil))
                       (rsr/agent-sessions--workspace-members-cached c)))
        (rsr/agent-workspace--member-ended "c2" "C2")
        (should-not (rsr/agent-sessions--workspace-members-cached c)))
      ;; rsr/agent-workspace-move + --end-in-db.
      (rsr/agent-workspace--member-set "m3" b)
      (let ((d (rsr/agent-workspace--create "Delta")))
        (rsr/agent-workspace-move "m3" d)
        (should (equal (list (list :key "m3" :workspace-id d :folder-id nil))
                       (rsr/agent-sessions--workspace-members-cached d)))
        (funcall assert-sync)
        (with-sqlite-transaction (rsr/agent-sessions--db)
          (rsr/agent-workspace--end-in-db (rsr/agent-sessions--db) d))
        (should-not (rsr/agent-sessions--workspace-members-cached d))))))

(ert-deftest rsr/agent-workspace-store-session-key ()
  (with-temp-buffer
    (let ((session (list :buffer (current-buffer))))
      (should (equal (buffer-name) (rsr/agent-workspace--session-key session)))
      (setq-local rsr/agent-session-id "tid")
      (should (equal "tid" (rsr/agent-workspace--session-key session)))
      (setq-local rsr/agent-keel--id "owner")
      (should (equal "keel:owner" (rsr/agent-workspace--session-key session)))
      (setq-local rsr/agent-session-id "reattached")
      (should (equal "keel:owner" (rsr/agent-workspace--session-key session)))
      (should (equal "sid" (rsr/agent-workspace--session-key
                            (plist-put session :agent-session-id "sid")))))))

(ert-deftest rsr/agent-workspace-store-screen-view-and-current-persist ()
  (rsr/agent-workspace-test--with-db
    (let ((id (rsr/agent-workspace--create "A"))
          (state '(root (child "file") (child (buffer . "term")))))
      (should-not (rsr/agent-workspace--current))
      (should-not (rsr/agent-workspace--screen id))
      (rsr/agent-workspace--working-view-set id t)
      (rsr/agent-workspace--working-view-set id t)
      (should (equal (list id) (rsr/agent-workspace--working-view)))
      (rsr/agent-workspace--working-view-set id nil)
      (should-not (rsr/agent-workspace--working-view))
      (rsr/agent-workspace--member-set "agent" id)
      (rsr/agent-workspace--working-view-set id t)
      (rsr/agent-workspace--screen-save id state)
      (rsr/agent-workspace--set-current id)
      (sqlite-close rsr/agent-sessions--db)
      (setq rsr/agent-sessions--db nil)
      (should (eq id (rsr/agent-workspace--current)))
      (should (equal state (rsr/agent-workspace--screen id)))
      (should (equal (list id) (rsr/agent-workspace--working-view)))
      (should (= id (plist-get (rsr/agent-workspace--member "agent") :workspace-id)))
      (rsr/agent-workspace--end id)
      (should-not (rsr/agent-workspace--working-view))
      (should-not (rsr/agent-workspace--screen id))
      (should-not (rsr/agent-workspace--members id))
      (rsr/agent-workspace--set-current nil)
      (should-not (rsr/agent-workspace--current)))))

(ert-deftest rsr/agent-workspace-store-history-clear-is-scoped ()
  (rsr/agent-workspace-test--with-db
    (let* ((db (rsr/agent-sessions--db))
           (a (rsr/agent-workspace--create "A"))
           (b (rsr/agent-workspace--create "B")))
      (dolist (id (list a b))
        (sqlite-execute db (format "INSERT INTO %s (workspace_id, name) VALUES (?, 'F')"
                                   rsr/agent-workspace--folders-table)
                        (list id))
        (sqlite-execute db "INSERT INTO attachments
                            (owner_kind, owner_key, workspace_id, kind, target,
                             attached_at, updated_at)
                            VALUES ('workspace', ?, ?, 'file', 'file:/tmp/a', 1, 1)"
                        (list (number-to-string id) id))
        (rsr/agent-workspace--end id))
      (should (equal (list (list a) (list b))
                     (sqlite-select db "SELECT workspace_id FROM attachments ORDER BY workspace_id")))
      (should (equal (list (list a) (list b))
                     (sqlite-select db (format "SELECT workspace_id FROM %s ORDER BY workspace_id"
                                               rsr/agent-workspace--folders-table))))
      (let ((fresh (rsr/agent-workspace--create "A")))
        (rsr/agent-workspace--history-clear "A")
        (should-not (rsr/agent-workspace--history "A"))
        (should (= fresh (plist-get (rsr/agent-workspace--by-name "A") :id)))
        (should (equal (list (rsr/agent-workspace--get b)) (rsr/agent-workspace--history "B")))
        (should (equal (list (list b)) (sqlite-select db "SELECT workspace_id FROM attachments")))
        (should (equal (list (list b))
                       (sqlite-select db (format "SELECT workspace_id FROM %s"
                                                 rsr/agent-workspace--folders-table))))))))

(ert-deftest rsr/agent-workspace-store-history-clear-leaves-no-note-for-a-reused-id ()
  "A workspace made after a history clear does not inherit the old one's note or place."
  (rsr/agent-workspace-test--with-db
    (let* ((db (rsr/agent-sessions--db))
           (keep (rsr/agent-workspace--create "Keep"))
           (old (rsr/agent-workspace--create "Old"))
           (old-key (rsr/agent-sessions--workspace-key (list :id old)))
           (keep-key (rsr/agent-sessions--workspace-key (list :id keep)))
           (rsr/agent-sessions--notes nil)
           (rsr/agent-sessions--order nil))
      (rsr/agent-sessions--note-set (list (list "workspace" old-key)) "OLD TASK NOTE")
      (rsr/agent-sessions--note-set (list (list "workspace" keep-key)) "keep this note")
      (rsr/agent-sessions--order-write-group rsr/agent-sessions--workspaces-scope nil
                                             (list old-key keep-key))
      (rsr/agent-sessions--order-write-group (rsr/agent-sessions--folders-scope old) nil
                                             (list "7" "8"))
      (rsr/agent-sessions--order-write-group (rsr/agent-sessions--folder-sessions-scope old 7) nil
                                             (list "buf"))
      (rsr/agent-sessions--order-write-group (rsr/agent-sessions--folders-scope keep) nil
                                             (list "9"))
      (rsr/agent-workspace--end old)
      ;; Ending keeps the note with the workspace's history.
      (should (equal "OLD TASK NOTE"
                     (gethash (list "workspace" old-key) (rsr/agent-sessions--notes-table))))
      (rsr/agent-workspace--history-clear "Old")
      (let ((fresh (rsr/agent-workspace--create "Fresh")))
        (should (= old fresh))
        (should-not (gethash (list "workspace" old-key) (rsr/agent-sessions--notes-table)))
        (should (equal '(("workspace" "keep this note"))
                       (list (list (caar (sqlite-select db "SELECT kind FROM notes"))
                                   (caar (sqlite-select db "SELECT note FROM notes"))))))
        (should (equal (list keep-key)
                       (cl-remove old-key
                                  (gethash rsr/agent-sessions--workspaces-scope
                                           (rsr/agent-sessions--order-table))
                                  :test #'equal)))
        (should-not (member old-key
                            (gethash rsr/agent-sessions--workspaces-scope
                                     (rsr/agent-sessions--order-table))))
        (should-not (gethash (rsr/agent-sessions--folders-scope fresh)
                             (rsr/agent-sessions--order-table)))
        (should-not (gethash (rsr/agent-sessions--folder-sessions-scope fresh 7)
                             (rsr/agent-sessions--order-table)))
        (should (equal '(("folders" 1))
                       (sqlite-select db "SELECT kind, COUNT(*) FROM order_entries
                                           WHERE kind = 'folders'")))))))

;;;; Current workspace and creation

(ert-deftest rsr/agent-workspace-current-switches-and-restores ()
  (rsr/agent-workspace-test--with-db
    (let ((shell (generate-new-buffer " *workspace-shell*"))
          (note (generate-new-buffer " *workspace-note*"))
          (scratch (get-buffer-create "*scratch*"))
          opened)
      (unwind-protect
          (save-window-excursion
            (delete-other-windows)
            (set-window-buffer (selected-window) scratch)
            (cl-letf (((symbol-function 'rsr/agent-sessions--terminal-open)
                       (lambda (dir _name)
                         (push dir opened)
                         (set-window-buffer (selected-window) shell)
                         shell)))
              (let ((a (rsr/agent-workspace-switch "A")))
                (should (equal '("~/") opened))
                (should (eq a (rsr/agent-workspace--current)))
                (should (equal " [A]" (rsr/agent-workspace-mode-line)))
                (should (= 1 (rsr/agent-workspace--member-count a)))
                (set-window-buffer (split-window-right) note)
                (let ((b (rsr/agent-workspace--create "B")))
                  (rsr/agent-workspace-switch "B")
                  (should (eq b rsr/agent-workspace-current))
                  (delete-other-windows)
                  (set-window-buffer (selected-window) scratch)
                  (rsr/agent-workspace-switch "A")
                  (should (get-buffer-window shell))
                  (should (get-buffer-window note))
                  (should-error (rsr/agent-workspace-rename b "A") :type 'user-error)
                  (rsr/agent-workspace-rename a "Renamed")
                  (should (equal " [Renamed]" (rsr/agent-workspace-mode-line)))
                  (should (= a (plist-get (car (rsr/agent-workspace--live)) :id)))))))
        (kill-buffer shell)
        (kill-buffer note)))))

(ert-deftest rsr/agent-workspace-switch-picker-shares-dashboard-metadata ()
  (rsr/agent-workspace-test--with-db
    (let* ((a (rsr/agent-workspace--create "A" dir))
           (_ (rsr/agent-workspace--create "B"))
           (owner (rsr/agent-attachments--owner 'workspace a))
           (rsr/agent-sessions-icons nil))
      (rsr/agent-workspace--set-current a)
      (rsr/agent-workspace--working-view-set a t)
      (rsr/agent-workspace--member-set "one" a)
      (rsr/agent-attachments--attach owner 'other "https://example.invalid/report" nil 'inbox)
      (cl-letf (((symbol-function 'rsr/agent-sessions--live-entries)
                 (lambda () '((:session (:agent-session-id "one" :status needs-attention)))))
                ((symbol-function 'consult--read)
                 (lambda (table &rest opts)
                   (let* ((initial (plist-get opts :initial))
                          (cands (all-completions initial table))
                          (cand-a (cl-find-if (lambda (s) (string-prefix-p "A" s)) cands))
                          (group (plist-get opts :group))
                          (annotate (plist-get opts :annotate))
                          (row (funcall annotate cand-a)))
                     (should (equal initial "all › @workspace "))
                     (should (eq 'agent-attachment (plist-get opts :category)))
                     (should (equal "Live workspaces" (funcall group cand-a nil)))
                     (should (equal "W " (nth 1 row)))
                     (should (string-match-p (regexp-quote (abbreviate-file-name dir)) (nth 2 row)))
                     (should (string-match-p "1 member.*●.*\\[view\\].*!.*✉1" (nth 2 row)))
                     (funcall (plist-get opts :lookup) (concat initial "Create workspace “Brand new”")
                              nil (concat initial "Brand new")))))
                ((symbol-function 'rsr/agent-workspace-new)
                 (lambda (name &optional _home)
                   (should (equal name "Brand new"))
                   (rsr/agent-workspace--create name))))
        (should (integerp (call-interactively #'rsr/agent-workspace-switch)))
        (should (rsr/agent-workspace--by-name "Brand new"))))))

(ert-deftest rsr/agent-workspace-picker-orders-unread-before-most-recent-use ()
  (rsr/agent-workspace-test--with-db
    (let ((old (rsr/agent-workspace--create "Old unread"))
          (new (rsr/agent-workspace--create "New unread"))
          (read (rsr/agent-workspace--create "Most recent read")))
      (dolist (id (list old new))
        (rsr/agent-attachments--attach (rsr/agent-attachments--owner 'workspace id)
                                       'other "https://example.invalid/msg" nil 'inbox))
      (cl-letf (((symbol-function 'rsr/agent-sessions--picker-consult-p) #'ignore)
                ((symbol-function 'completing-read)
                 (lambda (_ table _pred _match _initial _history default &rest _)
                   (should-not default) ; Vertico would move it ahead of the unread choices.
                   (should (equal '("New unread" "Old unread" "Most recent read")
                                  (all-completions "" table)))
                   "New unread")))
        (rsr/agent-workspace--pick "Pick › " 'agent-sessionizer (rsr/agent-workspace--live)))
      (rsr/agent-workspace--touch old)
      (rsr/agent-workspace--touch read)
      (cl-letf (((symbol-function 'rsr/agent-sessions--picker-consult-p) #'ignore)
                ((symbol-function 'completing-read)
                 (lambda (_ table &rest _)
                   (should (equal '("Old unread" "New unread" "Most recent read")
                                  (all-completions "" table)))
                   "Old unread")))
        (rsr/agent-workspace--pick "Pick › " 'agent-sessionizer (rsr/agent-workspace--live))))))

(ert-deftest rsr/agent-workspace-switch-ret-selects-previous-workspace ()
  (rsr/agent-workspace-test--with-db
    (let ((old (rsr/agent-workspace--create "Old"))
          (previous (rsr/agent-workspace--create "Previous"))
          (current (rsr/agent-workspace--create "Current"))
          (load-feature (symbol-function 'require)))
      (dolist (id (list old previous current))
        (rsr/agent-workspace--touch id))
      (rsr/agent-workspace--set-current current)
      (cl-letf (((symbol-function 'rsr/agent-workspace--switch-to) #'identity)
                ((symbol-function 'require)
                 (lambda (feature &rest args)
                   (unless (eq feature 'consult) (apply load-feature feature args))))
                ((symbol-function 'completing-read)
                 (lambda (_ table _pred _rm initial &rest _)
                   (should (equal initial "all › @workspace "))
                   (should (equal '("Previous" "Old" "Current")
                                  (mapcar #'substring-no-properties (all-completions initial table))))
                   initial)))
        (should (eql previous (call-interactively #'rsr/agent-workspace-switch))))
      (cl-letf (((symbol-function 'rsr/agent-workspace--switch-to) #'identity)
                ((symbol-function 'consult--read)
                 (lambda (table &rest opts)
                   (let ((initial (plist-get opts :initial)))
                     (should (equal initial "all › @workspace "))
                     (should-not (plist-get opts :default))
                     (should (equal '("Previous" "Old" "Current")
                                    (mapcar #'substring-no-properties (all-completions initial table))))
                     (funcall (plist-get opts :lookup) initial)))))
        (should (eql previous (call-interactively #'rsr/agent-workspace-switch)))))))

(ert-deftest rsr/agent-workspace-picker-options-are-independent-of-category ()
  (cl-letf (((symbol-function 'rsr/agent-sessions--workspace-summaries)
             (lambda (_)
               (let ((summaries (make-hash-table)))
                 (puthash 1 '(:unread 0) summaries)
                 summaries)))
            ((symbol-function 'rsr/agent-sessions--picker-consult-p) #'ignore)
            ((symbol-function 'completing-read)
             (lambda (_prompt table pred match &rest _)
               (let ((group (completion-metadata-get (completion-metadata "" table pred)
                                                     'group-function)))
                 (should match)
                 (should (equal '("workspace A" "project /repo-b" "project /repo-a")
                                (all-completions "" table)))
                 (should (equal "Projects" (funcall group "project /repo-b" nil))))
               "project /repo-b")))
    (should (equal "/repo-b" (rsr/agent-workspace--pick
                                    "Pick › " 'example '((:id 1 :name "A"))
                                    :prefix "workspace " :projects '("/repo-b" "/repo-a") :require-match t)))))

(ert-deftest rsr/agent-workspace-picker-preview-abort-restores-exact-screen ()
  (rsr/agent-workspace-test--with-db
    (let* ((a (rsr/agent-workspace--create "A"))
           (b (rsr/agent-workspace--create "B"))
           (db (rsr/agent-sessions--db))
           (rsr/agent-workspace--startup-state 'done)
           (shown (generate-new-buffer " *workspace-preview*"))
           (original (generate-new-buffer " *workspace-original*")))
      (unwind-protect
          (save-window-excursion
            (delete-other-windows)
            (set-window-configuration (current-window-configuration))
            (set-window-buffer (selected-window) shown)
            (rsr/agent-workspace--screen-save b (rsr/agent-workspace--screen-capture))
            (set-window-buffer (selected-window) original)
            (with-current-buffer original (insert "123456789"))
            (set-window-point (selected-window) 4)
            (set-window-buffer (split-window-right) (get-buffer-create "*scratch*"))
            (rsr/agent-workspace--set-current a)
            (rsr/agent-workspace--arrive-seed a nil)
            (rsr/agent-workspace--flush-screen)
            (let ((before (current-window-configuration))
                  (screens (sqlite-select db "SELECT * FROM screens ORDER BY workspace_id"))
                  (rows (sqlite-select db "SELECT * FROM workspaces ORDER BY id"))
                  (reads 0)
                  (read-screen (symbol-function 'rsr/agent-workspace--screen)))
              (cl-letf (((symbol-function 'rsr/agent-sessions--picker-consult-p) (lambda () t))
                        ((symbol-function 'rsr/agent-workspace--screen)
                         (lambda (id) (cl-incf reads) (funcall read-screen id)))
                        ((symbol-function 'consult--read)
                         (lambda (_ &rest opts)
                           (should (equal "M-." (plist-get opts :preview-key)))
                           (let* ((state (plist-get opts :state))
                                  (lookup (plist-get opts :lookup))
                                  (row (funcall lookup "B")))
                             (funcall state 'setup nil)
                             (funcall state 'preview row)
                             (should (eq shown (window-buffer (selected-window))))
                             (should (= 1 (length (window-list nil 'nomini))))
                             (rsr/agent-workspace--track)
                             (rsr/agent-workspace--on-window-change (selected-frame))
                             (rsr/agent-workspace--flush-screen)
                             (funcall state 'preview (funcall lookup "made up"))
                             (should (get-buffer-window original))
                             (funcall state 'preview row)
                             (should (= reads 1))
                             (funcall state 'exit nil)
                             (funcall state 'return nil))
                           (signal 'quit nil))))
                (should (eq 'quit (condition-case nil
                                      (rsr/agent-workspace--pick "Pick › " 'agent-sessionizer (rsr/agent-workspace--live))
                                    (quit 'quit)))))
              (should (compare-window-configurations before (current-window-configuration)))
              (should (= 4 (window-point)))
              (should (eql a (rsr/agent-workspace--current)))
              (should (eql a rsr/agent-workspace-current))
              (should (equal screens (sqlite-select db "SELECT * FROM screens ORDER BY workspace_id")))
              (should (equal rows (sqlite-select db "SELECT * FROM workspaces ORDER BY id")))))
        (kill-buffer shown)
        (kill-buffer original)))))

(ert-deftest rsr/agent-workspace-picker-preview-preserves-attention-and-db ()
  "An aborted workspace preview must not clear attention or write the db."
  (rsr/agent-workspace-test--with-db
    (let* ((a (rsr/agent-workspace--create "A"))
           (b (rsr/agent-workspace--create "B"))
           (db (rsr/agent-sessions--db))
           (rsr/agent-workspace--startup-state 'done)
           (rsr/agent-sessions (make-hash-table :test 'equal))
           (rsr/agent-session-id->buffer (make-hash-table :test 'equal))
           (shared-file (make-temp-file "preview-shared-"))
           (shared-buf (find-file-noselect shared-file))
           (agent-buf (generate-new-buffer " *attention-agent*"))
           (orig-buf (generate-new-buffer " *original-buf*")))
      (unwind-protect
          (save-window-excursion
            (delete-other-windows)
            (set-window-configuration (current-window-configuration))
            (with-current-buffer agent-buf
              (setq-local rsr/agent-session-id "tid-b")
              (setq-local rsr/agent-session--marked-unread t))
            (puthash "tid-b" agent-buf rsr/agent-session-id->buffer)
            (puthash "tid-b" (list :status 'needs-attention :agent-session-id "sid-b"
                                   :agent-type "claude" :buffer agent-buf)
                     rsr/agent-sessions)
            (rsr/agent-workspace--member-set "tid-a" a)
            (rsr/agent-workspace--member-set "sid-b" b)
            (rsr/agent-attachments--attach (rsr/agent-attachments--owner 'session "sid-b")
                                           'file (concat "file:" shared-file) "Shared" 'inbox)
            (set-window-buffer (selected-window) agent-buf)
            (set-window-buffer (split-window-right) shared-buf)
            (rsr/agent-workspace--screen-save b (rsr/agent-workspace--screen-capture))
            (delete-other-windows)
            (set-window-buffer (selected-window) orig-buf)
            (rsr/agent-workspace--set-current a)
            (rsr/agent-workspace--arrive-seed a nil)
            (rsr/agent-workspace--flush-screen)
            (cl-labels ((dump ()
                          (mapcar (lambda (row)
                                    (cons (car row)
                                          (sqlite-select db (format "SELECT * FROM \"%s\" ORDER BY rowid"
                                                                    (car row)))))
                                  (sqlite-select db "SELECT name FROM sqlite_master
                                                     WHERE type = 'table' AND name NOT LIKE 'sqlite_%'
                                                     ORDER BY name"))))
              (let ((buffer-list-update-hook
                     (cons #'rsr/agent-session--clear-attention-on-focus buffer-list-update-hook))
                    (window-configuration-change-hook
                     (cons #'rsr/agent-workspace--track window-configuration-change-hook))
                    (window-selection-change-functions
                     (cons #'rsr/agent-workspace--on-window-change window-selection-change-functions))
                    (window-buffer-change-functions
                     (cons #'rsr/agent-workspace--on-window-change window-buffer-change-functions))
                    (rsr/agent-sessions--last-focused-buffer orig-buf)
                    (before (current-window-configuration))
                    (before-db (dump)))
                (cl-letf (((symbol-function 'rsr/agent-sessions--picker-consult-p) (lambda () t))
                          ((symbol-function 'consult--read)
                           (lambda (_ &rest opts)
                             (let ((state (plist-get opts :state)))
                               (funcall state 'setup nil)
                               (funcall state 'preview (funcall (plist-get opts :lookup) "B"))
                               (should (eq agent-buf (window-buffer (selected-window))))
                               (funcall state 'exit nil)
                               (funcall state 'return nil))
                             (signal 'quit nil))))
                  (should (eq 'quit (condition-case nil
                                        (rsr/agent-workspace--pick "Pick › " 'agent-sessionizer (rsr/agent-workspace--live))
                                      (quit 'quit)))))
                (should (eq 'needs-attention (plist-get (gethash "tid-b" rsr/agent-sessions) :status)))
                (should (buffer-local-value 'rsr/agent-session--marked-unread agent-buf))
                (should (eq orig-buf rsr/agent-sessions--last-focused-buffer))
                (should (compare-window-configurations before (current-window-configuration)))
                (should (eql a rsr/agent-workspace-current))
                (should (eql a (rsr/agent-workspace--current)))
                (should (equal before-db (dump))))))
        (kill-buffer shared-buf)
        (delete-file shared-file)
        (kill-buffer agent-buf)
        (kill-buffer orig-buf)))))

(ert-deftest rsr/agent-workspace-non-preview-minibuffer-does-not-inhibit-hooks ()
  "An ordinary minibuffer must not block `--before-jump', `--flush-screen', or attention."
  (rsr/agent-workspace-test--with-db
    (let* ((a (rsr/agent-workspace--create "A"))
           (rsr/agent-workspace--startup-state 'done)
           (rsr/agent-sessions (make-hash-table :test 'equal))
           (agent-buf (generate-new-buffer " *minibuf-agent*")))
      (unwind-protect
          (save-window-excursion
            (delete-other-windows)
            (with-current-buffer agent-buf
              (setq-local rsr/agent-session-id "tid-a"))
            (puthash "tid-a" (list :status 'needs-attention :buffer agent-buf) rsr/agent-sessions)
            (set-window-buffer (selected-window) agent-buf)
            (rsr/agent-workspace--set-current a)
            (rsr/agent-workspace--arrive-seed a nil)
            (cl-letf (((symbol-function 'active-minibuffer-window) (lambda () (selected-window))))
              (rsr/agent-workspace--before-jump)
              (should (rsr/agent-workspace--screen a))
              (rsr/agent-session--clear-attention-on-focus)
              (should (eq 'stopped (plist-get (gethash "tid-a" rsr/agent-sessions) :status)))))
        (kill-buffer agent-buf)))))

(ert-deftest rsr/agent-workspace-current-no-workspace-opens-list ()
  (rsr/agent-workspace-test--with-db
    (let (initial)
      (cl-letf (((symbol-function 'rsr/agent-search)
                 (lambda (&optional start &rest _) (setq initial start) nil)))
        (should (equal " [no workspace]" (rsr/agent-workspace-mode-line)))
        (should-error (rsr/agent-workspace--require-current) :type 'user-error)
        (should (equal "all › @workspace " initial))))))

(ert-deftest rsr/agent-workspace-current-from-main-and-linked-checkout ()
  (rsr/agent-workspace-test--with-db
    (let* ((places (rsr/agent-workspace-test--places dir))
           (root (cdr (assoc "@ROOT@" places)))
           (linked (cdr (assoc "@WT@" places)))
           (other (cdr (assoc "@OTHER@" places)))
           buffers opened)
      (unwind-protect
          (save-window-excursion
            (cl-letf (((symbol-function 'rsr/agent-sessions--terminal-open)
                       (lambda (path _name)
                         (push (rsr/agent-sessions--canonical-path path) opened)
                         (car (push (generate-new-buffer " *workspace-shell*") buffers))))
                      ((symbol-function 'read-string)
                       (lambda (prompt &rest _)
                         (should (equal "Name in use; another name: " prompt))
                         "Other repo")))
              (let ((id (rsr/agent-workspace-from-repo linked)))
                (should (equal "repo" (plist-get (rsr/agent-workspace--get id) :name)))
                (should (eq id (rsr/agent-workspace-from-repo root)))
                (should (equal (list root) opened))
                (let ((other-id (rsr/agent-workspace-from-repo other)))
                  (should (/= id other-id))
                  (should (equal "Other repo" (plist-get (rsr/agent-workspace--get other-id) :name)))
                  (should (equal (list other root) opened))))))
        (mapc #'kill-buffer buffers)))))

(ert-deftest rsr/agent-workspace-landing-window-change-saves-old-screen ()
  (rsr/agent-workspace-test--with-db
    (let ((a (rsr/agent-workspace--create "First"))
          (b (rsr/agent-workspace--create "Second"))
          (shell (generate-new-buffer " *landing-shell*"))
          (note (generate-new-buffer " *landing-note*")))
      (unwind-protect
          (save-window-excursion
            (delete-other-windows)
            (with-current-buffer shell (setq-local rsr/agent-session-id "landing-test"))
            (rsr/agent-workspace--member-set "landing-test" b)
            (set-window-buffer (selected-window) note)
            (rsr/agent-workspace--set-current a)
            (rsr/agent-workspace--track)
            (let ((saved (rsr/agent-workspace--screen-capture)))
              (set-window-buffer (selected-window) shell)
              (rsr/agent-workspace--on-window-change (selected-frame))
              (should (eql b rsr/agent-workspace-current))
              (should (equal saved (rsr/agent-workspace--screen a)))
              (should (eq shell (window-buffer)))
              (set-window-buffer (selected-window) note)
              (rsr/agent-workspace--on-window-change (selected-frame))
              (should (eql b rsr/agent-workspace-current))
              (rsr/agent-workspace--switch-to a)
              (should (eq note (window-buffer)))))
        (kill-buffer shell)
        (kill-buffer note)))))

(ert-deftest rsr/agent-workspace-lifecycle-close-passes-up-and-ends ()
  (rsr/agent-workspace-test--with-db
    (let* ((a (rsr/agent-workspace--create "A"))
           (b (rsr/agent-workspace--create "B"))
           (folder (plist-get (rsr/agent-sessions--folder-create "F" a) :id))
           (owner (rsr/agent-attachments--owner 'session "first"))
           (parent (rsr/agent-attachments--owner 'folder folder))
           (note (generate-new-buffer " *fallback*")))
      (unwind-protect
          (save-window-excursion
            (delete-other-windows)
            (rsr/agent-workspace--member-set "first" a folder)
            (rsr/agent-workspace--member-set "last" a)
            (rsr/agent-workspace--member-set "other" b)
            (rsr/agent-workspace--working-view-set a t)
            (rsr/agent-workspace--set-current a)
            (set-window-buffer (selected-window) note)
            (rsr/agent-workspace--leave b)
            (set-window-buffer (selected-window) (get-buffer-create "*scratch*"))
            (rsr/agent-attachments--attach owner 'file "file:/tmp/first" "findings")
            (rsr/agent-attachments--attach owner 'file "file:/tmp/second" "second" 'inbox)
            (rsr/agent-workspace--member-ended "first" "The first")
            (should (eql a rsr/agent-workspace-current))
            (should-not (rsr/agent-workspace--member "first"))
            (let ((items (rsr/agent-attachments--rows (list parent))))
              (should (= 2 (length items)))
              (should (equal '("from The first: findings" "from The first: second")
                             (sort (mapcar (lambda (row) (plist-get row :label)) items) #'string<)))
              (should (= 1 (rsr/agent-attachments--unread-count parent))))
            (rsr/agent-workspace--member-ended "last" "The last")
            (should (eql b rsr/agent-workspace-current))
            (should (eq note (window-buffer)))
            (should-not (memq a (rsr/agent-workspace--working-view)))
            (should (= 2 (length (rsr/agent-attachments--history "A"))))
            (rsr/agent-workspace--member-ended "other" "Other")
            (should-not rsr/agent-workspace-current)
            (should (eq note (window-buffer)))
            (let ((fresh (rsr/agent-workspace--create "A")))
              (should-not (rsr/agent-sessions--folders-for-workspace fresh))
              (should (= 1 (length (rsr/agent-workspace--history "A"))))))
        (kill-buffer note)))))

(ert-deftest rsr/agent-workspace-lifecycle-move-takes-attachments ()
  (rsr/agent-workspace-test--with-db
    (let* ((a (rsr/agent-workspace--create "A"))
           (b (rsr/agent-workspace--create "B"))
           (folder (rsr/agent-sessions--folder-create "B folder" b))
           (folder-id (plist-get folder :id))
           (owner (rsr/agent-attachments--owner 'session "moving"))
           (file (make-temp-file "move-attachment-")))
      (unwind-protect
          (progn
            (rsr/agent-workspace--set-current a)
            (rsr/agent-workspace--member-set "moving" a)
            (rsr/agent-attachments--attach owner 'file (concat "file:" file) "Changed" 'inbox)
            (should-error (rsr/agent-workspace-move "moving" a folder-id) :type 'user-error)
            (rsr/agent-workspace-move "moving" b folder-id)
            (should (eql b rsr/agent-workspace-current))
            (should (rsr/agent-workspace--history "A"))
            (should-not (rsr/agent-attachments--history "A"))
            (let ((row (car (rsr/agent-attachments--rows (list owner)))))
              (should (eql b (plist-get row :workspace-id)))
              (should (equal "Changed" (plist-get row :label)))
              (should-not (plist-get row :read-at)))
            (let ((folder-owner (rsr/agent-attachments--owner 'folder folder-id)))
              (rsr/agent-attachments--attach folder-owner 'file (concat "file:" file))
              (rsr/agent-sessions--folder-delete folder)
              (should-not (rsr/agent-attachments--rows (list folder-owner)))
              (should-not (plist-get (rsr/agent-workspace--member "moving") :folder-id))
              (should (file-exists-p file))))
        (delete-file file)))))

(ert-deftest rsr/agent-workspace-alerts-gate-not-status-or-mail ()
  (rsr/agent-workspace-test--with-db
    (let* ((a (rsr/agent-workspace--create "A"))
           (b (rsr/agent-workspace--create "B"))
           (term (generate-new-buffer " *alerts-terminal*"))
           (tid "alerts-terminal")
           (sid "alerts-agent")
           (rsr/agent-sessions (make-hash-table :test 'equal))
           (rsr/agent-session-id->buffer (make-hash-table :test 'equal))
           (rsr/agent-session-notify-on-attention t)
           alerts mail)
      (unwind-protect
          (cl-letf (((symbol-function 'rsr/agent-session--notify-attention)
                     (lambda (&rest args) (push args alerts)))
                    ((symbol-function 'rsr/agent-orchestration-deliver)
                     (lambda (id &rest _) (push id mail))))
            (with-current-buffer term (setq-local rsr/agent-session-id tid))
            (puthash tid term rsr/agent-session-id->buffer)
            (rsr/agent-workspace--member-set tid a)
            (rsr/agent-workspace--set-current b)
            (rsr/agent-workspace--working-view-set b t)
            (cl-labels ((event (name)
                          (let ((file (make-temp-file "workspace-event-")))
                            (with-temp-file file
                              (insert (json-serialize `((hook_event_name . ,name) (session_id . ,sid)))))
                            (rsr/agent-hook-notify tid "claude" file))))
              (event "Stop")
              (should-not alerts)
              (should (eq 'needs-attention (plist-get (gethash tid rsr/agent-sessions) :status)))
              (should (equal (list tid) mail))
              (should (eql a (plist-get (rsr/agent-workspace--member sid) :workspace-id)))
              (rsr/agent-workspace--working-view-set a t)
              (event "UserPromptSubmit")
              (event "Stop")
              (event "Stop")
              (should (= 1 (length alerts)))
              (should (= 4 (length mail)))
              (should (rsr/agent-workspace--alerts-p "unknown"))))
        (kill-buffer term)))))

(defmacro rsr/agent-workspace-test--with-hook-terminal (spec &rest body)
  "Run BODY with a terminal buffer and the hook tables bound for a test.
SPEC is (BUFFER TID EVENT): BUFFER is bound to the terminal, TID to its id,
and (EVENT SID NAME) sends the terminal's hook NAME for agent session SID."
  (declare (indent 1))
  (pcase-let ((`(,term ,tid ,event) spec))
    `(let* ((,term (generate-new-buffer " *hook-terminal*"))
            (,tid "hook-terminal")
            (rsr/agent-sessions (make-hash-table :test 'equal))
            (rsr/agent-session-id->buffer (make-hash-table :test 'equal))
            (rsr/agent-session-notify-on-attention nil))
       (unwind-protect
           (cl-letf (((symbol-function 'rsr/agent-orchestration-deliver) #'ignore))
             (with-current-buffer ,term (setq-local rsr/agent-session-id ,tid))
             (puthash ,tid ,term rsr/agent-session-id->buffer)
             (cl-flet ((,event (sid name)
                         (let ((file (make-temp-file "workspace-event-")))
                           (with-temp-file file
                             (insert (json-serialize `((hook_event_name . ,name)
                                                       (session_id . ,sid)))))
                           (rsr/agent-hook-notify ,tid "claude" file))))
               ,@body))
         (kill-buffer ,term)))))

(ert-deftest rsr/agent-workspace-takeover-new-agent-keeps-the-terminals-place ()
  "A new agent in a terminal whose agent ended is filed where the old one was."
  (rsr/agent-workspace-test--with-db
    (rsr/agent-workspace-test--with-hook-terminal (term tid event)
      (let* ((a (rsr/agent-workspace--create "A"))
             (b (rsr/agent-workspace--create "B"))
             (folder (plist-get (rsr/agent-sessions--folder-create "F" a) :id)))
        (rsr/agent-workspace--member-set tid a folder)
        (rsr/agent-workspace--working-view-set a t)
        (rsr/agent-workspace--set-current b)
        (event "sid-1" "SessionStart")
        (should (equal (list :key "sid-1" :workspace-id a :folder-id folder)
                       (rsr/agent-workspace--member "sid-1")))
        (rsr/agent-attachments--attach (rsr/agent-attachments--owner 'session "sid-1")
                                       'file "file:/tmp/kept" "kept")
        (event "sid-1" "SessionEnd")
        (event "sid-2" "SessionStart")
        (should-not (rsr/agent-workspace--member "sid-1"))
        (should (equal (list :key "sid-2" :workspace-id a :folder-id folder)
                       (rsr/agent-workspace--member "sid-2")))
        (should (= 1 (rsr/agent-workspace--member-count a)))
        (should (eql folder (buffer-local-value 'rsr/agent-session--folder-id term)))
        (should (equal '("kept")
                       (mapcar (lambda (row) (plist-get row :label))
                               (rsr/agent-attachments--rows
                                (list (rsr/agent-attachments--owner 'session "sid-2"))))))
        (should (eql b rsr/agent-workspace-current))))))

(ert-deftest rsr/agent-workspace-placement-variables-belong-to-the-opened-terminal ()
  "A hook for another terminal inside a bound extent never uses its placement."
  (rsr/agent-workspace-test--with-db
    (rsr/agent-workspace-test--with-hook-terminal (other tid event)
      (let* ((a (rsr/agent-workspace--create "A"))
             (b (rsr/agent-workspace--create "B"))
             (owner (rsr/agent-attachments--owner 'session "replaced"))
             (fresh (generate-new-buffer " *replacement*")))
        (unwind-protect
            (progn
              (rsr/agent-workspace--member-set "replaced" a)
              (rsr/agent-attachments--attach owner 'file "file:/tmp/keep" "keep me")
              (rsr/agent-workspace--member-set tid b)
              (rsr/agent-workspace--set-current b)
              (with-current-buffer fresh (setq-local rsr/agent-session-id "fresh-tid"))
              (let ((rsr/agent-workspace--replace-key "replaced")
                    (rsr/agent-workspace--resume-key "resumed")
                    (rsr/agent-workspace--landing-override (list :workspace-id a)))
                ;; The relocation waits for the owner; other agents' hooks run.
                (event "sid-x" "SessionStart")
                (should (equal (list :key "replaced" :workspace-id a :folder-id nil)
                               (rsr/agent-workspace--member "replaced")))
                (should (equal '("keep me")
                               (mapcar (lambda (row) (plist-get row :label))
                                       (rsr/agent-attachments--rows (list owner)))))
                (should (eql b (plist-get (rsr/agent-workspace--member "sid-x") :workspace-id)))
                (should-not (buffer-local-value 'rsr/agent-session--resuming-session-id other))
                ;; The terminal being opened is the one that takes them.
                (rsr/agent-workspace--register-terminal fresh t)
                (should-not (rsr/agent-workspace--member "replaced"))
                (should (eql a (plist-get (rsr/agent-workspace--member "resumed") :workspace-id)))
                (should (equal "resumed" (buffer-local-value
                                          'rsr/agent-session--resuming-session-id fresh)))
                (should (equal '("keep me")
                               (mapcar (lambda (row) (plist-get row :label))
                                       (rsr/agent-attachments--rows
                                        (list (rsr/agent-attachments--owner 'session "resumed"))))))))
          (kill-buffer fresh))))))

(ert-deftest rsr/agent-workspace-rekey-onto-a-known-session-ends-the-emptied-workspace ()
  "A shell that turns out to be a known agent leaves no live workspace without rows."
  (rsr/agent-workspace-test--with-db
    (let* ((v (rsr/agent-workspace--create "V"))
           (w (rsr/agent-workspace--create "W"))
           (shell (rsr/agent-attachments--owner 'session "keel:O"))
           (agent (rsr/agent-attachments--owner 'session "A")))
      (rsr/agent-workspace--member-set "keel:O" v)
      (rsr/agent-workspace--member-set "A" w)
      (rsr/agent-workspace--working-view-set v t)
      (rsr/agent-workspace--set-current v)
      (rsr/agent-attachments--attach shell 'file "file:/tmp/shell-note" "shell note")
      (rsr/agent-sessions--rekey-session "keel:O" "A")
      (should-not (rsr/agent-workspace--member "keel:O"))
      (should (eql w (plist-get (rsr/agent-workspace--member "A") :workspace-id)))
      (should (equal (list w) (mapcar (lambda (row) (plist-get row :id))
                                      (rsr/agent-workspace--live))))
      (should (eql w rsr/agent-workspace-current))
      (should (rsr/agent-workspace--history "V"))
      (should-not (memq v (rsr/agent-workspace--working-view)))
      (should (equal '("shell note")
                     (mapcar (lambda (row) (plist-get row :label))
                             (rsr/agent-attachments--rows (list agent)))))
      ;; Merging within one workspace ends nothing.
      (rsr/agent-workspace--member-set "extra" w)
      (rsr/agent-workspace--member-rekey "extra" "A")
      (should (equal (list w) (mapcar (lambda (row) (plist-get row :id))
                                      (rsr/agent-workspace--live)))))))

(ert-deftest rsr/agent-workspace-startup-prunes-members-nothing-can-show ()
  "Rows of terminals that died with Emacs end at startup; every other row stays."
  (rsr/agent-workspace-test--with-db
    (let* ((a (rsr/agent-workspace--create "A"))
           (b (rsr/agent-workspace--create "B"))
           (db (rsr/agent-sessions--db))
           (live (generate-new-buffer " *prune-live*"))
           (mine (format "%d-7" (emacs-pid)))
           (rsr/agent-sessions (make-hash-table :test 'equal))
           (rsr/agent-session-id->buffer (make-hash-table :test 'equal)))
      (unwind-protect
          (progn
            (sqlite-execute db "CREATE TABLE IF NOT EXISTS keel_terminals (
  owner_id TEXT PRIMARY KEY, id TEXT NOT NULL, ended INTEGER NOT NULL DEFAULT 0)")
            (sqlite-execute db "INSERT INTO keel_terminals (owner_id, id) VALUES ('listed', 'tid-k')")
            (sqlite-execute db "INSERT INTO sessions (emacs_sid, agent_sid, worktree, opened_at)
                                VALUES ('tid-k', 'sid-keel', '/tmp', 1)")
            (sqlite-execute db "INSERT INTO sessions (emacs_sid, agent_sid, worktree, title, opened_at)
                                VALUES ('4000000-2', 'sid-dead', '/tmp', 'The dead', 1)")
            (with-current-buffer live (setq-local rsr/agent-session-id mine))
            (puthash mine live rsr/agent-session-id->buffer)
            (puthash mine (list :buffer live :agent-session-id "sid-live") rsr/agent-sessions)
            (dolist (key '("4000000-1" "keel:gone" "sid-dead"))
              (rsr/agent-workspace--member-set key a))
            (dolist (key '("keel:listed" "sid-keel" "sid-live"))
              (rsr/agent-workspace--member-set key a))
            (rsr/agent-workspace--member-set "4000000-3" b)
            (rsr/agent-workspace--working-view-set a t)
            (rsr/agent-workspace--working-view-set b t)
            (rsr/agent-workspace--set-current b)
            (rsr/agent-attachments--attach (rsr/agent-attachments--owner 'session "sid-dead")
                                           'file "file:/tmp/left" "left")
            (rsr/agent-workspace--prune-orphans)
            (should (equal '("keel:listed" "sid-keel" "sid-live")
                           (sort (mapcar (lambda (m) (plist-get m :key))
                                         (rsr/agent-workspace--members a))
                                 #'string<)))
            (should (equal (list a) (mapcar (lambda (row) (plist-get row :id))
                                            (rsr/agent-workspace--live))))
            (should (eql a rsr/agent-workspace-current))
            (should (equal '("from The dead: left")
                           (mapcar (lambda (row) (plist-get row :label))
                                   (rsr/agent-attachments--rows
                                    (list (rsr/agent-attachments--owner 'workspace a)))))))
        (kill-buffer live)))))

(ert-deftest rsr/agent-workspace-rename-regroups-its-keel-panes ()
  (rsr/agent-workspace-test--with-db
    (let* ((a (rsr/agent-workspace--create "A"))
           (b (rsr/agent-workspace--create "B"))
           (rsr/agent-sessions (make-hash-table :test 'equal))
           (rsr/agent-session-id->buffer (make-hash-table :test 'equal))
           (panes (mapcar (lambda (n) (generate-new-buffer (format " *pane-%s*" n)))
                          '(1 2 3)))
           recorded)
      (unwind-protect
          (cl-letf (((symbol-function 'rsr/agent-keel--record)
                     (lambda (buf &optional _) (push buf recorded))))
            (cl-loop for buf in panes for n from 1
                     for ws in (list a a b)
                     do (with-current-buffer buf
                          (setq-local rsr/agent-session-id (format "tid-%d" n))
                          (setq-local rsr/agent-keel--id (format "o%d" n))
                          (setq rsr/agent-keel--group (plist-get (rsr/agent-workspace--get ws) :name)))
                     (rsr/agent-workspace--member-set (format "keel:o%d" n) ws))
            (rsr/agent-workspace--set-current b)
            (rsr/agent-workspace-rename a "A2")
            (should (equal '("A2" "A2" "B")
                           (mapcar (lambda (buf) (buffer-local-value 'rsr/agent-keel--group buf))
                                   panes)))
            (should (equal (list (nth 0 panes) (nth 1 panes))
                           (sort recorded (lambda (x y) (string< (buffer-name x) (buffer-name y)))))))
        (let ((kill-buffer-query-functions nil)) (mapc #'kill-buffer panes))))))

(ert-deftest rsr/agent-workspace-startup-waiting-has-an-escape ()
  "Tracking resumes, without restoring, when startup never finishes."
  (rsr/agent-workspace-test--with-db
    (let ((rsr/agent-workspace--startup-state nil)
          (rsr/agent-workspace--startup-timer nil)
          (note (generate-new-buffer " *startup-note*")))
      (unwind-protect
          (save-window-excursion
            (delete-other-windows)
            (set-window-buffer (selected-window) note)
            (rsr/agent-workspace--set-current (rsr/agent-workspace--create "A"))
            (should (rsr/agent-workspace--startup-begin))
            (should (timerp rsr/agent-workspace--startup-timer))
            (rsr/agent-workspace--track)
            (should-not rsr/agent-workspace--state-now)
            (cl-letf (((symbol-function 'display-warning) #'ignore))
              (rsr/agent-workspace--startup-give-up))
            (should (eq 'done rsr/agent-workspace--startup-state))
            (should-not rsr/agent-workspace--startup-timer)
            (rsr/agent-workspace--track)
            (should rsr/agent-workspace--state-now)
            ;; A give-up after startup finished changes nothing.
            (rsr/agent-workspace--startup-give-up)
            (should (eq 'done rsr/agent-workspace--startup-state)))
        (when (timerp rsr/agent-workspace--startup-timer)
          (cancel-timer rsr/agent-workspace--startup-timer))
        (kill-buffer note)))))

(ert-deftest rsr/agent-workspace-startup-error-in-keel-does-not-leave-it-waiting ()
  (rsr/agent-workspace-test--with-db
    (let ((rsr/agent-workspace--startup-state nil)
          (rsr/agent-workspace--startup-timer nil))
      (unwind-protect
          (cl-letf (((symbol-function 'rsr/agent-keel--db-ensure) #'ignore)
                    ((symbol-function 'rsr/agent-keel-reattach)
                     (lambda () (error "Reattach failed"))))
            (rsr/agent-workspace--set-current (rsr/agent-workspace--create "A"))
            (should-error (rsr/agent-keel-startup))
            (should (eq 'done rsr/agent-workspace--startup-state)))
        (when (timerp rsr/agent-workspace--startup-timer)
          (cancel-timer rsr/agent-workspace--startup-timer))))))

(ert-deftest rsr/agent-workspace-ending-error-does-not-half-kill-the-terminal ()
  "An error ending a member neither aborts the kill nor turns it into a detach."
  (rsr/agent-workspace-test--with-db
    (let* ((a (rsr/agent-workspace--create "A"))
           (rsr/agent-sessions (make-hash-table :test 'equal))
           (rsr/agent-session-id->buffer (make-hash-table :test 'equal))
           (term (generate-new-buffer " *kill-native*")))
      (rsr/agent-workspace--member-set "kill-native" a)
      (rsr/agent-workspace--member-set "keel:kill-owner" a)
      (cl-letf (((symbol-function 'rsr/agent-workspace--member-ended)
                 (lambda (&rest _) (error "Database is locked")))
                ((symbol-function 'message) #'ignore))
        (with-current-buffer term
          (setq-local rsr/agent-session-id "kill-native")
          (add-hook 'kill-buffer-hook #'rsr/agent-session--cleanup nil t))
        (puthash "kill-native" term rsr/agent-session-id->buffer)
        (should (kill-buffer term))
        (should-not (buffer-live-p term))
        (cl-letf (((symbol-function 'rsr/agent-keel--call) (lambda (&rest _) t))
                  ((symbol-function 'rsr/agent-keel--mark-ended) #'ignore)
                  ((symbol-function 'rsr/agent-keel--log-row-for) #'ignore)
                  ((symbol-function 'rsr/agent-keel--buffer-for-owner-id) #'ignore))
          (should (eq t (rsr/agent-keel-kill-terminal "kill-owner"))))))))

(ert-deftest rsr/agent-workspace-save-skipped-while-restoring-is-retried ()
  (rsr/agent-workspace-test--with-db
    (let ((id (rsr/agent-workspace--create "A"))
          (state '(root (buffer . "kept"))))
      (rsr/agent-workspace--set-current id)
      (setq rsr/agent-workspace--state-now state
            rsr/agent-workspace--state-workspace id)
      (let ((rsr/agent-workspace--restoring t))
        (rsr/agent-workspace--save-screen-soon)
        (should-not (rsr/agent-workspace--screen id))
        (should (timerp rsr/agent-workspace--screen-timer)))
      (cancel-timer rsr/agent-workspace--screen-timer)
      (setq rsr/agent-workspace--screen-timer nil)
      (rsr/agent-workspace--save-screen-soon)
      (should (equal state (rsr/agent-workspace--screen id)))
      (should-not rsr/agent-workspace--screen-timer))))

(ert-deftest rsr/agent-workspace-failed-restore-keeps-the-stored-screen ()
  (rsr/agent-workspace-test--with-db
    (let* ((a (rsr/agent-workspace--create "A"))
           (b (rsr/agent-workspace--create "B"))
           (stored '(root (buffer . "stored-b")))
           (rsr/agent-workspace--unrestored nil)
           (note (generate-new-buffer " *failed-restore*"))
           warned)
      (unwind-protect
          (save-window-excursion
            (delete-other-windows)
            (set-window-buffer (selected-window) note)
            (rsr/agent-workspace--set-current a)
            (rsr/agent-workspace--track)
            (rsr/agent-workspace--screen-save b stored)
            (cl-letf (((symbol-function 'rsr/agent-workspace--screen-restore)
                       (lambda (&rest _) (error "Not a window state")))
                      ((symbol-function 'display-warning)
                       (lambda (&rest args) (setq warned args))))
              (rsr/agent-workspace--switch-to b))
            (should warned)
            (should (eql b rsr/agent-workspace-current))
            (should (eql b rsr/agent-workspace--state-workspace))
            (rsr/agent-workspace--track)
            (rsr/agent-workspace--flush-screen)
            (rsr/agent-workspace--save-on-exit)
            (should (equal stored (rsr/agent-workspace--screen b)))
            ;; A real change afterwards is the user's screen and is kept.
            (set-window-buffer (selected-window) (get-buffer-create " *changed*"))
            (rsr/agent-workspace--track)
            (rsr/agent-workspace--flush-screen)
            (should-not (equal stored (rsr/agent-workspace--screen b))))
        (when rsr/agent-workspace--screen-timer
          (cancel-timer rsr/agent-workspace--screen-timer)
          (setq rsr/agent-workspace--screen-timer nil))
        (kill-buffer " *changed*")
        (kill-buffer note)))))

(ert-deftest rsr/agent-workspace-redisplay-hooks-demote-database-errors ()
  "An error in a hook run from redisplay would remove the hook; neither signals."
  (rsr/agent-workspace-test--with-db
    (let* ((a (rsr/agent-workspace--create "A"))
           (b (rsr/agent-workspace--create "B"))
           (shell (generate-new-buffer " *hook-error-shell*")))
      (unwind-protect
          (save-window-excursion
            (with-current-buffer shell (setq-local rsr/agent-session-id "hook-error"))
            (rsr/agent-workspace--member-set "hook-error" b)
            (rsr/agent-workspace--set-current a)
            (set-window-buffer (selected-window) shell)
            (cl-letf (((symbol-function 'sqlite-select) (lambda (&rest _) (error "Database is locked")))
                      ((symbol-function 'sqlite-execute) (lambda (&rest _) (error "Database is locked")))
                      ((symbol-function 'message) #'ignore))
              (should-not (condition-case err (progn (rsr/agent-workspace--track) nil) (error err)))
              (should-not (condition-case err
                              (progn (rsr/agent-workspace--on-window-change (selected-frame)) nil)
                            (error err)))))
        (when rsr/agent-workspace--screen-timer
          (cancel-timer rsr/agent-workspace--screen-timer)
          (setq rsr/agent-workspace--screen-timer nil))
        (kill-buffer shell)))))

(ert-deftest rsr/agent-workspace-setup-in-a-live-emacs-keeps-the-windows ()
  "Loading the package into a running Emacs seeds tracking, never restores."
  (rsr/agent-workspace-test--with-db
    (let ((rsr/agent-workspace--startup-state nil)
          (rsr/agent-workspace--startup-timer nil)
          (rsr/agent-workspace--unrestored nil)
          (after-init-time (current-time))
          (a (rsr/agent-workspace--create "A"))
          (note (generate-new-buffer " *live-note*")))
      (unwind-protect
          (save-window-excursion
            (delete-other-windows)
            (set-window-buffer (selected-window) note)
            (rsr/agent-workspace--set-current a)
            (rsr/agent-workspace--screen-save a '(root (buffer . "*scratch*")))
            (should (rsr/agent-workspace--startup-begin))
            (rsr/agent-workspace--startup-restore)
            (should (eq note (window-buffer (selected-window))))
            (should (eql a rsr/agent-workspace--state-workspace))
            (should rsr/agent-workspace--state-now))
        (when (timerp rsr/agent-workspace--startup-timer)
          (cancel-timer rsr/agent-workspace--startup-timer))
        (kill-buffer note)))))

(ert-deftest rsr/agent-workspace-dashboard-kill-refreshes-the-dashboard-after-a-switch ()
  "Ending the current workspace by `k' leaves another buffer current; refresh the dashboard."
  (let ((dash (generate-new-buffer " *dash*"))
        (victim (generate-new-buffer " *victim*"))
        (other (generate-new-buffer " *other-workspace-file*"))
        refreshed gone)
    (unwind-protect
        (cl-letf (((symbol-function 'magit-current-section) #'ignore)
                  ((symbol-function 'rsr/agent-sessions--session-at-point)
                   (lambda () (list :buffer victim)))
                  ((symbol-function 'rsr/agent-sessions--nearby-session-id) (lambda () "near"))
                  ((symbol-function 'kill-buffer)
                   (lambda (&rest _)
                     ;; The workspace ended; its successor's screen took the window.
                     (set-buffer other)
                     t))
                  ((symbol-function 'rsr/agent-sessions--refresh)
                   (lambda () (push (current-buffer) refreshed)))
                  ((symbol-function 'rsr/agent-sessions--goto-session-id)
                   (lambda (id) (push (cons id (current-buffer)) gone))))
          (with-current-buffer dash (rsr/agent-sessions--kill-session))
          (should (equal (list dash) refreshed))
          (should (equal (list (cons "near" dash)) gone)))
      (dolist (buf (list dash victim other)) (kill-buffer buf)))))

(ert-deftest rsr/agent-workspace-killing-a-native-terminal-ends-its-member ()
  (rsr/agent-workspace-test--with-db
    (let* ((a (rsr/agent-workspace--create "A"))
           (b (rsr/agent-workspace--create "B"))
           (rsr/agent-sessions (make-hash-table :test 'equal))
           (rsr/agent-session-id->buffer (make-hash-table :test 'equal))
           (first (generate-new-buffer " *native-1*"))
           (last (generate-new-buffer " *native-2*")))
      (rsr/agent-workspace--set-current b)
      (rsr/agent-workspace--member-set "native-1" a)
      (rsr/agent-workspace--member-set "native-2" a)
      (rsr/agent-attachments--attach (rsr/agent-attachments--owner 'session "native-1")
                                     'file "file:/tmp/native" "findings")
      (rsr/agent-workspace--member-set "other" b)
      (dolist (pair (list (cons first "native-1") (cons last "native-2")))
        (with-current-buffer (car pair)
          (setq-local rsr/agent-session-id (cdr pair))
          (add-hook 'kill-buffer-hook #'rsr/agent-session--cleanup nil t))
        (puthash (cdr pair) (car pair) rsr/agent-session-id->buffer))
      (kill-buffer first)
      (should-not (rsr/agent-workspace--member "native-1"))
      ;; A session with no title is named by its buffer.
      
      (should (= 1 (rsr/agent-workspace--member-count a)))
      (should (equal '("from  *native-1*: findings")
                     (mapcar (lambda (row) (plist-get row :label))
                             (rsr/agent-attachments--rows
                              (list (rsr/agent-attachments--owner 'workspace a))))))
      (kill-buffer last)
      (should-not (rsr/agent-workspace--member "native-2"))
      (should (rsr/agent-workspace--history "A"))
      (should (equal (list b) (mapcar (lambda (row) (plist-get row :id))
                                      (rsr/agent-workspace--live)))))))

(ert-deftest rsr/agent-workspace-background-landing-ignores-a-stale-current ()
  "With no live workspace, a started terminal makes one named after its directory."
  (rsr/agent-workspace-test--with-db
    (let* ((stale (rsr/agent-workspace--create "Gone"))
           (parent (make-temp-file "landing-" t))
           (dir (file-name-as-directory (expand-file-name "fresh-repo" parent))))
      (make-directory dir)
      (unwind-protect
          (let ((default-directory dir))
            (rsr/agent-workspace--set-current stale)
            (rsr/agent-workspace--end stale)
            (let* ((placement (rsr/agent-workspace--landing-background))
                   (id (plist-get placement :workspace-id)))
              (should (/= id stale))
              (should (equal "fresh-repo" (plist-get (rsr/agent-workspace--get id) :name)))
              (should-not (plist-get (rsr/agent-workspace--get id) :ended-at))
              (should (eql id rsr/agent-workspace-current))))
        (delete-directory parent t)))))

;;;; Final review fixes

(ert-deftest rsr/agent-sessions-branch-lands-beside-the-parent ()
  "`b' files the child in the parent's workspace and folder, not the current one."
  (rsr/agent-workspace-test--with-db
    (let* ((other (rsr/agent-workspace--create "Parent ws"))
           (here (rsr/agent-workspace--create "Here"))
           (folder (plist-get (rsr/agent-sessions--folder-create "F" other) :id))
           (dir (file-name-as-directory dir))
           (landing :unset))
      (rsr/agent-workspace--member-set "parent-sid" other folder)
      (rsr/agent-workspace--set-current here)
      (cl-letf (((symbol-function 'rsr/agent-sessions--session-at-point)
                 (lambda () (list :agent-type 'claude :agent-session-id "parent-sid"
                                  :worktree-path dir)))
                ((symbol-function 'rsr/agent-sessions--create-terminal)
                 (lambda (&rest _)
                   (setq landing rsr/agent-workspace--landing-override)
                   nil))
                ((symbol-function 'rsr/agent-sessions--terminal-send) #'ignore))
        (rsr/agent-sessions-branch))
      (should (eql other (plist-get landing :workspace-id)))
      (should (eql folder (plist-get landing :folder-id))))))

(ert-deftest rsr/agent-workspace-move-follows-the-terminal-in-view ()
  "Moving the terminal on screen to another workspace makes that workspace current,
with the source still live and the screen left alone; moving one off screen does not."
  (rsr/agent-workspace-test--with-db
    (let ((a (rsr/agent-workspace--create "Source"))
          (b (rsr/agent-workspace--create "Dest"))
          (shell (generate-new-buffer " *move-shell*"))
          (note (generate-new-buffer " *move-note*")))
      (unwind-protect
          (save-window-excursion
            (delete-other-windows)
            (with-current-buffer shell (setq-local rsr/agent-session-id "move-view"))
            (rsr/agent-workspace--member-set "move-view" a)
            (rsr/agent-workspace--member-set "move-stay" a)
            (rsr/agent-workspace--member-set "move-away" a)
            (rsr/agent-workspace--set-current a)
            (set-window-buffer (selected-window) note)
            (rsr/agent-workspace-move "move-away" b)
            (should (eql a rsr/agent-workspace-current))
            (set-window-buffer (selected-window) shell)
            (rsr/agent-workspace-move "move-view" b)
            (should (eql b rsr/agent-workspace-current))
            (should (equal "Dest" rsr/agent-workspace--current-name))
            (should (eq shell (window-buffer)))
            (should-not (plist-get (rsr/agent-workspace--get a) :ended-at)))
        (kill-buffer shell)
        (kill-buffer note)))))

(ert-deftest rsr/agent-workspace-move-of-the-last-terminal-in-view-lands-on-the-destination ()
  "Ending the source by the move must not send Emacs to some other workspace."
  (rsr/agent-workspace-test--with-db
    (let ((a (rsr/agent-workspace--create "Source"))
          (b (rsr/agent-workspace--create "Dest"))
          (c (rsr/agent-workspace--create "Third"))
          (shell (generate-new-buffer " *move-last*")))
      (unwind-protect
          (save-window-excursion
            (delete-other-windows)
            (with-current-buffer shell (setq-local rsr/agent-session-id "move-last"))
            (rsr/agent-workspace--member-set "move-last" a)
            (rsr/agent-workspace--set-current a)
            (rsr/agent-workspace--touch c)
            (set-window-buffer (selected-window) shell)
            (rsr/agent-workspace-move "move-last" b)
            (should (plist-get (rsr/agent-workspace--get a) :ended-at))
            (should (eql b rsr/agent-workspace-current))
            (should (eq shell (window-buffer))))
        (kill-buffer shell)))))

;;;; The schema and the changeover from schema 3

(ert-deftest rsr/agent-workspace-store-schema-is-version-4 ()
  (rsr/agent-workspace-test--with-db
    (let* ((db (rsr/agent-sessions--db))
           (tables (mapcar #'car (sqlite-select db "SELECT name FROM sqlite_master WHERE type='table'"))))
      (should (= 4 rsr/agent-sessions--schema-version))
      (should (equal "4" (rsr/agent-sessions--meta-get db "schema_version")))
      (should (equal "folders" rsr/agent-workspace--folders-table))
      (dolist (table '("workspaces" "members" "working_view" "screens" "attachments"
                       "attachment_snapshots" "folders" "shared_file_snapshots"))
        (should (member table tables)))
      (dolist (table '("shared_links" "shared_files" "registered_folders" "session_folders"
                       "folders_v4"))
        (should-not (member table tables)))
      (dolist (statement rsr/agent-sessions--db-schema)
        (dolist (old '("shared_links" "shared_files " "registered_folders" "session_folders"
                       "folders_v4"))
          (should-not (string-search old statement))))
      (should (equal '("id" "workspace_id" "name")
                     (mapcar #'cadr (sqlite-select db "PRAGMA table_info(folders)")))))))

(defconst rsr/agent-workspace-test--fixture
  (expand-file-name "../../tests/fixtures/agent-sessions-v3.sql"
                    (file-name-directory (or load-file-name buffer-file-name)))
  "The schema-3 database the changeover tests start from.")

(defun rsr/agent-workspace-test--git (dir &rest args)
  "Run git ARGS in DIR, failing the test unless it succeeds."
  (let ((default-directory (file-name-as-directory dir))
        (process-environment (append '("GIT_AUTHOR_NAME=t" "GIT_AUTHOR_EMAIL=t@t"
                                       "GIT_COMMITTER_NAME=t" "GIT_COMMITTER_EMAIL=t@t"
                                       "GIT_CONFIG_GLOBAL=/dev/null")
                                     process-environment)))
    (should (eq 0 (apply #'call-process "git" nil nil nil args)))))

(defun rsr/agent-workspace-test--repo (dir branch)
  "Make a git repository at DIR on BRANCH with one commit; return DIR canonical."
  (make-directory dir t)
  (rsr/agent-workspace-test--git dir "init" "-q" "-b" branch)
  (write-region "x" nil (expand-file-name "file.txt" dir))
  (rsr/agent-workspace-test--git dir "add" "file.txt")
  (rsr/agent-workspace-test--git dir "commit" "-q" "-m" "init")
  (rsr/agent-sessions--canonical-path dir))

(defun rsr/agent-workspace-test--places (dir)
  "Make the fixture's files under DIR; return the placeholder alist.
The repository is laid out as REPO/main/ with a linked worktree REPO/feature/
and its name recorded in git config, so the name is computed, not assumed."
  (let* ((root (rsr/agent-workspace-test--repo (expand-file-name "repo/main" dir) "main"))
         (wt (expand-file-name "repo/feature/" dir))
         (link (expand-file-name "feature-link" dir))
         (plans (expand-file-name "plans/task/" dir))
         (file (expand-file-name "findings.md" plans))
         (snaps (expand-file-name "snaps/" dir))
         ;; A second repository whose folder has the same name, in plain layout.
         (other (rsr/agent-workspace-test--repo (expand-file-name "other/repo" dir) "main"))
         (elsewhere (expand-file-name "elsewhere/" dir))
         (lost (rsr/agent-workspace-test--repo (expand-file-name "lost" dir) "main")))
    (rsr/agent-workspace-test--git root "worktree" "add" "-q" "-b" "feature" wt)
    (rsr/agent-workspace-test--git root "config" "agent-sessions.repo-name" "repo")
    (make-symbolic-link wt link)
    (make-directory plans t)
    (make-directory snaps t)
    (make-directory elsewhere t)
    (write-region "v2" nil file)
    (write-region "v1" nil (expand-file-name "previous--findings.md" snaps))
    (write-region "v2" nil (expand-file-name "current--findings.md" snaps))
    (list (cons "@ROOT@" root)
          (cons "@WT@" (rsr/agent-sessions--canonical-path wt))
          (cons "@LINK@" link)
          (cons "@PLANS@" (rsr/agent-sessions--canonical-path plans))
          (cons "@FILE@" (file-truename file))
          (cons "@SNAP1@" (expand-file-name "previous--findings.md" snaps))
          (cons "@SNAP2@" (expand-file-name "current--findings.md" snaps))
          (cons "@OTHER@" other)
          (cons "@ELSEWHERE@" (rsr/agent-sessions--canonical-path elsewhere))
          (cons "@LOST@" (rsr/agent-sessions--canonical-path lost))
          (cons "@PID@" (number-to-string (emacs-pid))))))

(defun rsr/agent-workspace-test--sql (sql places)
  "SQL with PLACES substituted, split into its statements."
  (dolist (place places)
    (setq sql (string-replace (car place) (cdr place) sql)))
  (seq-remove (lambda (statement) (string-blank-p statement))
              (split-string
               (replace-regexp-in-string "^--.*$" "" sql)
               ";[ \t]*\n")))

(defun rsr/agent-workspace-test--load-v3 (file places &optional extra)
  "Write the schema-3 fixture, then EXTRA statements, into FILE; return the handle.
The handle stays open in WAL mode with checkpoints off, so the caller decides
when the log reaches the main file."
  (let ((db (sqlite-open file)))
    (sqlite-execute db "PRAGMA journal_mode=WAL")
    (sqlite-execute db "PRAGMA wal_autocheckpoint=0")
    (dolist (statement (rsr/agent-workspace-test--sql
                        (with-temp-buffer
                          (insert-file-contents rsr/agent-workspace-test--fixture)
                          (buffer-string))
                        places))
      (sqlite-execute db statement))
    (dolist (statement (rsr/agent-workspace-test--sql (or extra "") places))
      (sqlite-execute db statement))
    db))

(defmacro rsr/agent-workspace-test--with-v3 (extra &rest body)
  "Run BODY with `dir', `places' and the fixture database (plus EXTRA SQL).
The fixture's own handle is closed before BODY, as a previous Emacs leaves it."
  (declare (indent 1))
  `(rsr/agent-workspace-test--with-db
     (let* ((dir (file-name-as-directory (file-truename dir)))
            (rsr/agent-sessions-db-file (expand-file-name "test.db" dir))
            (places (rsr/agent-workspace-test--places dir))
            (messages nil))
       (sqlite-close (rsr/agent-workspace-test--load-v3
                      rsr/agent-sessions-db-file places ,extra))
       (cl-letf (((symbol-function 'message)
                  (lambda (format &rest args)
                    (when format (push (apply #'format format args) messages)))))
         ,@body))))

(defun rsr/agent-workspace-test--place (name places)
  (cdr (assoc name places)))

(defun rsr/agent-workspace-test--counts (db)
  "Every table of DB with its row count."
  (mapcar (lambda (table)
            (cons table (caar (sqlite-select db (format "SELECT COUNT(*) FROM %s" table)))))
          (mapcar #'car (sqlite-select db "SELECT name FROM sqlite_master
                                            WHERE type = 'table' ORDER BY name"))))

(defun rsr/agent-workspace-test--rows (db)
  "The attachments of DB as (OWNER-KIND OWNER-KEY KIND TARGET LABEL CATEGORY)."
  (sqlite-select db "SELECT owner_kind, owner_key, kind, target, label, category
                       FROM attachments ORDER BY owner_kind, owner_key, kind, target"))

(defun rsr/agent-workspace-test--backups (file)
  (directory-files (file-name-directory file) t
                   (concat "\\`" (regexp-quote (file-name-nondirectory file))
                           "\\.v3-[0-9T]+\\(-[0-9]+\\)?\\.bak\\'")))

(defun rsr/agent-workspace-test--open-read-only (file)
  (let ((db (sqlite-open file)))
    (sqlite-execute db "PRAGMA query_only=ON")
    db))

(ert-deftest rsr/agent-workspace-changeover-converts-a-v3-database ()
  (rsr/agent-workspace-test--with-v3 nil
    (let* ((rsr/agent-sessions--folders-loaded-p t)
           (rsr/agent-sessions--folder-assignments (make-hash-table))
           (rsr/agent-sessions--workspace-assignments (make-hash-table))
           (db (rsr/agent-sessions--db))
           (root (rsr/agent-workspace-test--place "@ROOT@" places))
           (plans (concat "file:" (rsr/agent-workspace-test--place "@PLANS@" places)))
           (file (rsr/agent-workspace-test--place "@FILE@" places))
           (live (rsr/agent-workspace--live))
           (w (plist-get (car live) :id))
           (ws (number-to-string w)))
      ;; Changeover drops stale pre-v4 caches, including --workspace-assignments.
      (should-not rsr/agent-sessions--folders-loaded-p)
      (should-not rsr/agent-sessions--folder-assignments)
      (should-not rsr/agent-sessions--workspace-assignments)
      ;; One live workspace, named after the repository folder, at its home.
      (should (equal '("repo") (mapcar (lambda (p) (plist-get p :name)) live)))
      (should (equal root (plist-get (car live) :home)))
      (should (equal "4" (rsr/agent-sessions--meta-get db "schema_version")))
      ;; The folder keeps its id, under the workspace.
      (should (equal (list (list 1 w "F")) (sqlite-select db "SELECT id, workspace_id, name FROM folders")))
      ;; Four members: the two agents in F, the shell and the stopped terminal in none.
      (should (equal (list (list "keel:own-sh" w nil) (list "sid-a1" w 1)
                           (list "sid-a2" w 1) (list "sid-stop" w nil))
                     (sqlite-select db "SELECT key, workspace_id, folder_id FROM members ORDER BY key")))
      ;; Links at the same levels; Linear is an issue, the Plans folder a plan,
      ;; the sent file an unread inbox item, the twice-spelled directory one row.
      (should (equal (list (list "folder" "1" "agenda" "id:FIXTURE-HEADING" "Do the thing" "attachment")
                           (list "session" "sid-a1" "issue" "https://linear.app/team/issue/AB-1" "AB-1" "attachment")
                           (list "session" "sid-a1" "plan" plans nil "attachment")
                           (list "session" "sid-a2" "file" (concat "file:" file) "findings" "inbox")
                           (list "session" "sid-a2" "worktree"
                                 (concat "file:" (rsr/agent-workspace-test--place "@WT@" places))
                                 "newer label" "attachment")
                           (list "workspace" ws "plan" plans "The task" "attachment"))
                     (rsr/agent-workspace-test--rows db)))
      (should (equal (list (list nil "session" "sid-a2" file))
                     (sqlite-select db "SELECT read_at, snapshot_kind, snapshot_key, snapshot_path
                                          FROM attachments WHERE category = 'inbox'")))
      (should (equal '((31)) (sqlite-select db "SELECT CAST(visited_at AS INTEGER) FROM attachments
                                                  WHERE kind = 'issue'")))
      ;; The two versions stay where they were.
      (should (equal (list (list "session" "sid-a2" file
                                 (rsr/agent-workspace-test--place "@SNAP1@" places)
                                 (rsr/agent-workspace-test--place "@SNAP2@" places)))
                     (sqlite-select db "SELECT kind, key, path, previous_path, current_path
                                          FROM shared_file_snapshots")))
      (should (equal (list w) (rsr/agent-workspace--working-view)))
      (should (eql w (rsr/agent-workspace--current)))
      ;; The backup is the old database, whole.
      (let ((backups (rsr/agent-workspace-test--backups rsr/agent-sessions-db-file)))
        (should (= 1 (length backups)))
        (let ((old (rsr/agent-workspace-test--open-read-only (car backups))))
          (unwind-protect
              (progn
                (should (equal "3" (rsr/agent-sessions--meta-get old "schema_version")))
                (should (equal '(("ok")) (sqlite-select old "PRAGMA integrity_check")))
                (should (equal '((5)) (sqlite-select old "SELECT COUNT(*) FROM shared_links"))))
            (sqlite-close old))))
      ;; Opening again, after a real close, changes nothing.
      (let ((before (rsr/agent-workspace-test--counts db))
            (rows (rsr/agent-workspace-test--rows db)))
        (sqlite-close db)
        (setq rsr/agent-sessions--db nil)
        (let ((db (rsr/agent-sessions--db)))
          (should (equal before (rsr/agent-workspace-test--counts db)))
          (should (equal rows (rsr/agent-workspace-test--rows db)))
          (should (= 1 (length (rsr/agent-workspace-test--backups rsr/agent-sessions-db-file)))))))))

(ert-deftest rsr/agent-workspace-changeover-carries-notes-and-manual-order ()
  "A note on a repository heading and the user's M-n/M-p order go with the group."
  (rsr/agent-workspace-test--with-v3
      "INSERT INTO notes VALUES ('repo', '@ROOT@', 'REPO NOTE', 5);
INSERT INTO notes VALUES ('repo', rtrim('@ROOT@', '/'), 'SECOND SPELLING', 9);
INSERT INTO notes VALUES ('repo', '/no/such/repo/', 'ORPHAN', 5);
INSERT INTO notes VALUES ('worktree', '@WT@', 'WT NOTE', 5);
INSERT INTO order_entries VALUES ('repos', '', '', '@ROOT@', 3);
INSERT INTO order_entries VALUES ('repos', '', '', '/no/such/repo/', 0);
INSERT INTO order_entries VALUES ('folders', '@ROOT@', '', '1', 0);
INSERT INTO order_entries VALUES ('folder-sessions', '@ROOT@', '1', 'buf-a1', 0);
INSERT INTO order_entries VALUES ('folder-sessions', '@ROOT@', '1', 'buf-a2', 1);
INSERT INTO order_entries VALUES ('folder-sessions', '@ROOT@', 'none', 'buf-sh', 0);
INSERT INTO order_entries VALUES ('sessions', '@ROOT@', '', 'buf-a2', 0);"
    (let* ((db (rsr/agent-sessions--db))
           (w (plist-get (car (rsr/agent-workspace--live)) :id))
           (ws (number-to-string w)))
      ;; The two spellings of the repository are one workspace: one note.
      (should (equal (list (list "workspace" ws "REPO NOTE\n\nSECOND SPELLING"))
                     (sqlite-select db "SELECT kind, key, note FROM notes
                                         WHERE kind = 'workspace'")))
      (should (equal "REPO NOTE\n\nSECOND SPELLING"
                     (gethash (list "workspace" ws) (rsr/agent-sessions--notes-table))))
      ;; Nothing is invented for a repository with no workspace, and other
      ;; kinds are left alone.
      (should (equal '(("repo" "/no/such/repo/" "ORPHAN") ("worktree" "WT NOTE"))
                     (mapcar (lambda (row) (if (equal (car row) "repo")
                                               row
                                             (list (car row) (nth 2 row))))
                             (sqlite-select db "SELECT kind, key, note FROM notes
                                                 WHERE kind != 'workspace' ORDER BY kind"))))
      (should (equal (list (list "folder-sessions" ws "1" "buf-a1" 0)
                           (list "folder-sessions" ws "1" "buf-a2" 1)
                           (list "folder-sessions" ws "none" "buf-sh" 0)
                           (list "folders" ws "" "1" 0)
                           (list "repos" "" "" "/no/such/repo/" 0)
                           (list "sessions" ws "" "buf-a2" 0)
                           (list "workspaces" "" "" ws 3))
                     (sqlite-select db "SELECT kind, scope_repo, scope_worktree, member, position
                                          FROM order_entries ORDER BY kind, scope_repo,
                                                                      scope_worktree, position")))
      (should (equal '("buf-a1" "buf-a2")
                     (gethash (rsr/agent-sessions--folder-sessions-scope w 1)
                              (rsr/agent-sessions--order-table))))
      (should (equal (list ws) (gethash rsr/agent-sessions--workspaces-scope
                                        (rsr/agent-sessions--order-table)))))))

(ert-deftest rsr/agent-workspace-changeover-reconciles-identities ()
  (rsr/agent-workspace-test--with-v3
      "INSERT INTO shared_files VALUES ('session', '@PID@-1', '@FILE@', 'early', 61, 61, 62);
INSERT INTO sessions (emacs_sid, agent_type, agent_sid, worktree, repo, label, title, opened_at)
  VALUES ('@PID@-4', 'claude', 'sid-a3', '@ROOT@', '@ROOT@', 'main (main)', 'Agent three', 130);
INSERT INTO keel_terminals (owner_id, id, group_name, cwd, updated_at, ended)
  VALUES ('own-a3', '@PID@-4', 'repo', '@ROOT@', 125, 0);
INSERT INTO shared_links VALUES
  ('session', 'sid-a3', 'pr', 'https://github.com/o/r/pull/3', 'PR three', 70, 70, NULL);
INSERT INTO sessions (emacs_sid, agent_type, agent_sid, worktree, repo, label, title,
                      opened_at, closed_at, close_reason) VALUES
  ('old-1', 'claude', 'sid-gone', '@ROOT@', '@ROOT@', 'main (main)', 'Gone agent', 60, 65, 'killed'),
  ('old-2', 'claude', 'sid-gone2', '@ROOT@', '@ROOT@', 'main (main)', 'Gone two', 62, 66, 'killed');
INSERT INTO session_folders VALUES ('sid-gone', 1);
INSERT INTO shared_links VALUES
  ('session', 'sid-gone', 'pr', 'https://github.com/o/r/pull/1', 'PR one', 61, 61, NULL),
  ('session', 'nobody', 'other', 'https://example.com/x', NULL, 5, 5, NULL),
  ('workspace', '@ELSEWHERE@', 'note', 'file:@ELSEWHERE@notes.org', NULL, 6, 6, NULL);
INSERT INTO registered_folders VALUES ('session', 'sid-gone2', 'plans', '@PLANS@', 63);
-- Stamped as late as the first repository's last use: the tie goes to the
-- later session start, which only the first has.
INSERT INTO keel_terminals (owner_id, id, group_name, cwd, updated_at, ended)
  VALUES ('own-other', '@PID@-5', 'repo', '@OTHER@', 130, 0);
-- A repository whose only row is a stopped terminal: keel lost its process,
-- the row is still there to restart, so the workspace lives.
INSERT INTO sessions (emacs_sid, agent_type, agent_sid, worktree, repo, label, title,
                      opened_at, closed_at, close_reason)
  VALUES ('old-7', 'claude', 'sid-lost', '@LOST@', '@LOST@', 'lost', 'Lost one', 50, 55, 'crash');
INSERT INTO keel_terminals (owner_id, id, group_name, cwd, updated_at, ended)
  VALUES ('own-lost', 'old-7', 'lost', '@LOST@', 55, 0);
"
    (let* ((db (rsr/agent-sessions--db))
           (root (rsr/agent-workspace-test--place "@ROOT@" places))
           (other (rsr/agent-workspace-test--place "@OTHER@" places))
           (elsewhere (rsr/agent-workspace-test--place "@ELSEWHERE@" places))
           (w (plist-get (rsr/agent-workspace--by-home root) :id))
           (v (plist-get (rsr/agent-workspace--by-home other) :id))
           (row (lambda (target)
                  (car (sqlite-select db "SELECT owner_kind, owner_key, kind, label, from_key,
                                                 label_generated, category
                                            FROM attachments WHERE target = ?"
                                      (list target))))))
      ;; Two homes named repo: the one used last keeps the name, the other
      ;; takes its parent folder's, and a message lists the rename.
      (should (equal "repo" (plist-get (rsr/agent-workspace--get w) :name)))
      (should (equal "repo (other)" (plist-get (rsr/agent-workspace--get v) :name)))
      (should (seq-find (lambda (m) (string-match-p "repo (other)" m)) messages))
      (should (eql w (rsr/agent-workspace--current)))
      (should (equal (sort (list w v (plist-get (rsr/agent-workspace--by-home
                                                  (rsr/agent-workspace-test--place "@LOST@" places))
                                                 :id))
                           #'<)
                     (rsr/agent-workspace--working-view)))
      ;; A stopped terminal is a row until it is removed: its workspace lives.
      (let ((lost (rsr/agent-workspace--by-home (rsr/agent-workspace-test--place "@LOST@" places))))
        (should (equal "lost" (plist-get lost :name)))
        (should (eql (plist-get lost :id)
                     (plist-get (rsr/agent-workspace--member "sid-lost") :workspace-id))))
      ;; The shell of the other repository is its member.
      (should (eql v (plist-get (rsr/agent-workspace--member "keel:own-other") :workspace-id)))
      ;; A terminal known under its terminal id and its agent id is one member,
      ;; and what was filed under the terminal id is that member's.
      (should-not (rsr/agent-workspace--member (format "%d-1" (emacs-pid))))
      (should (equal (list (list "session" "sid-a1" "early" "inbox" "62"))
                     (sqlite-select db "SELECT owner_kind, owner_key, label, category,
                                               CAST(read_at AS TEXT)
                                          FROM attachments WHERE category = 'inbox'
                                           AND owner_key = 'sid-a1'")))
      ;; An agent in no folder keeps its link.
      (should (equal (list :key "sid-a3" :workspace-id w :folder-id nil)
                     (rsr/agent-workspace--member "sid-a3")))
      (should (equal '("session" "sid-a3" "pr" "PR three" nil 0 "attachment")
                     (funcall row "https://github.com/o/r/pull/3")))
      ;; A closed agent's things pass up: to its folder, else its workspace.
      (should-not (rsr/agent-workspace--member "sid-gone"))
      (should (equal '("folder" "1" "pr" "from Gone agent: PR one" "sid-gone" 0 "attachment")
                     (funcall row "https://github.com/o/r/pull/1")))
      (should (equal (list "workspace" (number-to-string w) "plan" "from Gone two" "sid-gone2" 1
                           "attachment")
                     (car (sqlite-select db "SELECT owner_kind, owner_key, kind, label, from_key,
                                                    label_generated, category
                                               FROM attachments WHERE from_key = 'sid-gone2'"))))
      ;; Gone and with no repository: an ended workspace of its own.
      (pcase-let ((`(,kind ,key ,_ ,label ,from) (funcall row "https://example.com/x")))
        (should (equal '("workspace" "from nobody" "nobody") (list kind label from)))
        (let ((unsorted (rsr/agent-workspace--get (string-to-number key))))
          (should (equal "(unsorted)" (plist-get unsorted :name)))
          (should (plist-get unsorted :ended-at))))
      ;; A workspace's link whose repository nothing ran in: an ended workspace there.
      (pcase-let ((`(,kind ,key) (funcall row (concat "file:" elsewhere "notes.org"))))
        (should (equal "workspace" kind))
        (let ((ended (rsr/agent-workspace--get (string-to-number key))))
          (should (equal elsewhere (plist-get ended :home)))
          (should (equal "elsewhere" (plist-get ended :name)))
          (should (plist-get ended :ended-at)))))))

(defconst rsr/agent-workspace-test--unreachable-snapshots
  "SELECT count(*) FROM old.shared_file_snapshots s
     JOIN old.shared_files f USING (kind, key, path)
    WHERE NOT EXISTS (SELECT 1 FROM main.attachments a
                       WHERE a.snapshot_kind = s.kind AND a.snapshot_key = s.key
                         AND a.snapshot_path = s.path)
      AND NOT EXISTS (SELECT 1 FROM main.attachment_snapshots x
                        JOIN main.attachments a ON a.id = x.attachment_id
                       WHERE x.kind = s.kind AND x.key = s.key AND x.path = s.path)"
  "How many saved-version histories a sent file of the old database had that
no attachment reaches: the reviewer's check, with a merged item's other
histories.  Run with the old database attached as `old'.")

(defun rsr/agent-workspace-test--unreachable (db backup)
  "Run `rsr/agent-workspace-test--unreachable-snapshots' on DB against BACKUP."
  (sqlite-execute db "ATTACH DATABASE ? AS old" (list backup))
  (unwind-protect (caar (sqlite-select db rsr/agent-workspace-test--unreachable-snapshots))
    (sqlite-execute db "DETACH DATABASE old")))

(ert-deftest rsr/agent-workspace-changeover-keeps-every-saved-version ()
  "Two closed agents of one folder sent the same file, each with versions of
its own: the one inbox item they merge into reaches all of them."
  (rsr/agent-workspace-test--with-v3
      "INSERT INTO sessions (emacs_sid, agent_type, agent_sid, worktree, repo, label, title,
                      opened_at, closed_at, close_reason) VALUES
  ('old-1', 'claude', 'sid-g1', '@ROOT@', '@ROOT@', 'main (main)', 'Gone one', 60, 65, 'killed'),
  ('old-2', 'claude', 'sid-g2', '@ROOT@', '@ROOT@', 'main (main)', 'Gone two', 62, 66, 'killed');
INSERT INTO session_folders VALUES ('sid-g1', 1), ('sid-g2', 1);
INSERT INTO shared_files VALUES
  ('session', 'sid-g1', '@FILE@', 'first', 61, 63, 64),
  ('session', 'sid-g2', '@FILE@', 'second', 62, 64, NULL);
INSERT INTO shared_file_snapshots VALUES
  ('session', 'sid-g1', '@FILE@', '@SNAP1@', '@SNAP2@', 63),
  ('session', 'sid-g2', '@FILE@', NULL, '@ELSEWHERE@g2-current.md', 64);
"
    (write-region "v3" nil (expand-file-name "g2-current.md"
                                             (rsr/agent-workspace-test--place "@ELSEWHERE@" places)))
    (let* ((db (rsr/agent-sessions--db))
           (file (rsr/agent-workspace-test--place "@FILE@" places))
           (backup (car (rsr/agent-workspace-test--backups rsr/agent-sessions-db-file)))
           (items (sqlite-select db "SELECT id, snapshot_key FROM attachments
                                      WHERE owner_kind = 'folder' AND category = 'inbox'")))
      (should (equal "4" (rsr/agent-sessions--meta-get db "schema_version")))
      ;; One item; the newest history is the one new versions go to.
      (should (equal 1 (length items)))
      (should (equal "sid-g2" (cadr (car items))))
      (should (equal (list (list "session" "sid-g1" file))
                     (rsr/agent-attachments--snapshots (caar items))))
      (should (eql 0 (rsr/agent-workspace-test--unreachable db backup))))))

(ert-deftest rsr/agent-workspace-changeover-stops-before-losing-a-version ()
  "A changeover that would leave a sent file's saved versions unreachable is
undone: the old tables stay."
  (rsr/agent-workspace-test--with-v3
      "INSERT INTO shared_files VALUES ('session', '@PID@-2', '@FILE@', 'early', 61, 61, NULL);
INSERT INTO shared_file_snapshots VALUES
  ('session', '@PID@-2', '@FILE@', NULL, '@SNAP1@', 61);
"
    (let (warnings)
      (cl-letf* ((merge (symbol-function 'rsr/agent-sessions--cv-merge))
                 ((symbol-function 'rsr/agent-sessions--cv-merge)
                  (lambda (group) (plist-put (funcall merge group) :snapshots nil)))
                 ((symbol-function 'display-warning)
                  (lambda (_type text &rest _) (push text warnings))))
        (ignore-errors (rsr/agent-sessions--db)))
      (should (string-match-p "would be unreachable" (car warnings)))
      (let ((db (rsr/agent-workspace-test--open-read-only rsr/agent-sessions-db-file)))
        (unwind-protect
            (progn
              (should (equal "3" (rsr/agent-sessions--meta-get db "schema_version")))
              (should (equal '((2)) (sqlite-select db "SELECT COUNT(*) FROM shared_files"))))
          (sqlite-close db))))))

(ert-deftest rsr/agent-workspace-changeover-backup-holds-what-is-only-in-the-log ()
  (rsr/agent-workspace-test--with-db
    (let* ((dir (file-name-as-directory (file-truename dir)))
           (rsr/agent-sessions-db-file (expand-file-name "test.db" dir))
           (places (rsr/agent-workspace-test--places dir))
           ;; Kept open with checkpoints off: its rows are only in the WAL.
           (writer (rsr/agent-workspace-test--load-v3 rsr/agent-sessions-db-file places))
           (main-only (expand-file-name "main-only.db" dir)))
      (unwind-protect
          (progn
            (copy-file rsr/agent-sessions-db-file main-only)
            (let ((copy (rsr/agent-workspace-test--open-read-only main-only)))
              (unwind-protect
                  (should-not (ignore-errors
                                (caar (sqlite-select copy "SELECT COUNT(*) FROM shared_links"))))
                (sqlite-close copy)))
            (cl-letf (((symbol-function 'message) #'ignore))
              (rsr/agent-sessions--db))
            (let ((old (rsr/agent-workspace-test--open-read-only
                        (car (rsr/agent-workspace-test--backups rsr/agent-sessions-db-file)))))
              (unwind-protect
                  (progn
                    (should (equal "3" (rsr/agent-sessions--meta-get old "schema_version")))
                    (should (equal '((5)) (sqlite-select old "SELECT COUNT(*) FROM shared_links")))
                    (should (equal '((1)) (sqlite-select old "SELECT COUNT(*) FROM shared_files"))))
                (sqlite-close old))))
        (sqlite-close writer)))))

(defun rsr/agent-workspace-test--additive (file sql places)
  "Give the schema-3 database FILE the additive schema-4 tables, then SQL.
That is what the code between Tasks 6 and 8 left in a database it opened."
  (let ((db (sqlite-open file)))
    (unwind-protect
        (progn
          (dolist (statement rsr/agent-sessions--db-schema)
            (sqlite-execute db statement))
          (dolist (statement (rsr/agent-workspace-test--sql sql places))
            (sqlite-execute db statement)))
      (sqlite-close db))))

(ert-deftest rsr/agent-workspace-changeover-reconciles-existing-rows ()
  "Rows the additive schema already holds are merged with the old ones, not
kept over them: the old folder of a member, the newer label and the saved
versions of a sent file.  An assignment to a folder that is gone leaves a
running agent in no folder."
  (rsr/agent-workspace-test--with-v3
      "INSERT INTO sessions (emacs_sid, agent_type, agent_sid, worktree, repo, label, title, opened_at)
  VALUES ('@PID@-4', 'claude', 'sid-a3', '@ROOT@', '@ROOT@', 'main (main)', 'Agent three', 130);
INSERT INTO keel_terminals (owner_id, id, group_name, cwd, updated_at, ended)
  VALUES ('own-a3', '@PID@-4', 'repo', '@ROOT@', 125, 0);
INSERT INTO session_folders VALUES ('sid-a3', 99), ('sid-nobody', 98);
"
    (rsr/agent-workspace-test--additive
     rsr/agent-sessions-db-file
     "INSERT INTO workspaces (id, name, home, created_at, used_at, used_seq)
  VALUES (1, 'repo', '@ROOT@', '1', '1', 1);
INSERT INTO members VALUES ('sid-a1', 1, NULL, '1'), ('sid-a3', 1, NULL, '1');
INSERT INTO attachments (owner_kind, owner_key, workspace_id, kind, target, label, category,
                         attached_at, updated_at)
  VALUES ('session', 'sid-a2', 1, 'file', 'file:@FILE@', 'stale', 'inbox', '50', '50');
"
     places)
    (let* ((db (rsr/agent-sessions--db))
           (root (rsr/agent-workspace-test--place "@ROOT@" places))
           (file (rsr/agent-workspace-test--place "@FILE@" places))
           (w (plist-get (rsr/agent-workspace--by-home root) :id)))
      (should (equal "4" (rsr/agent-sessions--meta-get db "schema_version")))
      ;; The workspace that was there is the repository's, under its own name.
      (should (eql 1 w))
      (should (equal "repo" (plist-get (rsr/agent-workspace--get w) :name)))
      (should-not (seq-find (lambda (m) (string-match-p "renamed" m)) messages))
      (should (equal (list :key "sid-a1" :workspace-id w :folder-id 1)
                     (rsr/agent-workspace--member "sid-a1")))
      (should (equal (list :key "sid-a3" :workspace-id w :folder-id nil)
                     (rsr/agent-workspace--member "sid-a3")))
      (should (equal (list (list "findings" nil "session" "sid-a2" file))
                     (sqlite-select db "SELECT label, read_at, snapshot_kind, snapshot_key,
                                               snapshot_path
                                          FROM attachments WHERE category = 'inbox'"))))))

(defun rsr/agent-workspace-test--members (db)
  (mapcar #'car (sqlite-select db "SELECT key FROM members ORDER BY key")))

(ert-deftest rsr/agent-workspace-changeover-takes-the-first-v3-release ()
  "The first schema-3 release had no `registered_folders': nothing to convert."
  (rsr/agent-workspace-test--with-v3 "DROP TABLE registered_folders;"
    (let ((db (rsr/agent-sessions--db)))
      (should (equal "4" (rsr/agent-sessions--meta-get db "schema_version")))
      (should (equal '("keel:own-sh" "sid-a1" "sid-a2" "sid-stop")
                     (rsr/agent-workspace-test--members db)))
      (should (equal '((5)) (sqlite-select db "SELECT COUNT(*) FROM attachments")))
      (should-not (rsr/agent-sessions--db-table-p db "registered_folders")))))

(ert-deftest rsr/agent-workspace-changeover-takes-keel-records-before-ended ()
  "Keel's record had no `ended', `instance' or `set_id' at first: every row
is a terminal the owner may still hold, as keel's own installer reads it."
  (rsr/agent-workspace-test--with-v3
      "CREATE TABLE keel_old AS SELECT owner_id, id, group_name, cwd, title, status,
                                 last_event, updated_at
                            FROM keel_terminals WHERE ended = 0;
DROP TABLE keel_terminals;
ALTER TABLE keel_old RENAME TO keel_terminals;
"
    (let ((db (rsr/agent-sessions--db)))
      (should (equal "4" (rsr/agent-sessions--meta-get db "schema_version")))
      (should (equal '("keel:own-sh" "sid-a1" "sid-a2" "sid-stop")
                     (rsr/agent-workspace-test--members db)))
      (should (equal '(("ended") ("instance") ("set_id"))
                     (sqlite-select db "SELECT name FROM pragma_table_info('keel_terminals')
                                         WHERE name IN ('ended', 'instance', 'set_id')
                                         ORDER BY name"))))))

(ert-deftest rsr/agent-workspace-changeover-refuses-a-shape-no-release-wrote ()
  "An old table missing a column every release had is not converted."
  (rsr/agent-workspace-test--with-v3
      "CREATE TABLE files_old AS SELECT kind, key, path, label, shared_at, updated_at
                             FROM shared_files;
DROP TABLE shared_files;
ALTER TABLE files_old RENAME TO shared_files;
"
    (let (warnings)
      (cl-letf (((symbol-function 'display-warning)
                 (lambda (_type text &rest _) (push text warnings))))
        (ignore-errors (rsr/agent-sessions--db)))
      (should (string-match-p "shared_files.*visited_at" (car warnings)))
      (let ((db (rsr/agent-workspace-test--open-read-only rsr/agent-sessions-db-file)))
        (unwind-protect
            (should (equal "3" (rsr/agent-sessions--meta-get db "schema_version")))
          (sqlite-close db))))))

(ert-deftest rsr/agent-workspace-changeover-quit-agent-leaves-a-shell ()
  "An agent that quit left its keel terminal a shell: the shell is the member,
the agent's things pass up, and restarting the shell keeps what is its own."
  (rsr/agent-workspace-test--with-v3
      "INSERT INTO sessions (emacs_sid, agent_type, agent_sid, worktree, repo, label, title,
                      opened_at, closed_at, close_reason)
  VALUES ('@PID@-6', 'claude', 'sid-q', '@ROOT@', '@ROOT@', 'main (main)', 'Quitter',
          140, 150, 'agent-exit');
INSERT INTO keel_terminals (owner_id, id, group_name, cwd, updated_at, ended)
  VALUES ('own-q', '@PID@-6', 'repo', '@ROOT@', 150, 0);
INSERT INTO session_folders VALUES ('sid-q', 1);
INSERT INTO shared_links VALUES
  ('session', 'sid-q', 'pr', 'https://github.com/o/r/pull/9', 'PR nine', 141, 141, NULL),
  ('session', '@PID@-6', 'other', 'https://example.com/shell', 'shell link', 151, 151, NULL);
"
    (let* ((db (rsr/agent-sessions--db))
           (root (rsr/agent-workspace-test--place "@ROOT@" places))
           (w (plist-get (rsr/agent-workspace--by-home root) :id))
           (owner-of (lambda (target)
                       (car (sqlite-select db "SELECT owner_kind, owner_key, label FROM attachments
                                                WHERE target = ?" (list target))))))
      (should (equal (list :key "keel:own-q" :workspace-id w :folder-id nil)
                     (rsr/agent-workspace--member "keel:own-q")))
      (should-not (rsr/agent-workspace--member "sid-q"))
      (should (equal '("folder" "1" "from Quitter: PR nine")
                     (funcall owner-of "https://github.com/o/r/pull/9")))
      (should (equal '("session" "keel:own-q" "shell link")
                     (funcall owner-of "https://example.com/shell")))
      ;; `R' restarts the shell under a new owner and dashboard id.
      (let ((buf (generate-new-buffer " *restarted-shell*"))
            (rsr/agent-sessions (make-hash-table :test 'equal))
            (rsr/agent-keel-socket "/nonexistent-keel-dir/none.sock"))
        (unwind-protect
            (progn
              (with-current-buffer buf
                (setq-local rsr/agent-keel--id "own-q2")
                (setq-local rsr/agent-session-id "e-7"))
              (cl-letf (((symbol-function 'rsr/agent-sessions--refresh-if-visible) #'ignore))
                (rsr/agent-sessions--take-lost-place
                 buf (list :owner-id "own-q" :id (format "%d-6" (emacs-pid)) :title "shell")))
              (should-not (rsr/agent-workspace--member "keel:own-q"))
              (should (equal (list :key "keel:own-q2" :workspace-id w :folder-id nil)
                             (rsr/agent-workspace--member "keel:own-q2")))
              (should (equal '("session" "keel:own-q2" "shell link")
                             (funcall owner-of "https://example.com/shell"))))
          ;; A keel pane's kill asks whether to end the terminal.
          (let ((kill-buffer-query-functions nil))
            (kill-buffer buf)))))))

(ert-deftest rsr/agent-workspace-changeover-places-what-has-no-repository ()
  "A directory is not a repository: a closed session with none passes its
things up to the ended (unsorted); a live terminal with none is in a
workspace of its keel group, without a home, one per group."
  (rsr/agent-workspace-test--with-v3
      "INSERT INTO sessions (emacs_sid, agent_type, agent_sid, worktree, repo, label, title,
                      opened_at, closed_at, close_reason) VALUES
  ('old-n1', 'claude', 'sid-n1', '@ELSEWHERE@', NULL, NULL, 'No repo', 40, 45, 'killed'),
  ('old-n2', 'claude', 'sid-n2', '@ELSEWHERE@', '', NULL, 'Empty repo', 41, 46, 'killed'),
  ('@PID@-8', NULL, NULL, '@ELSEWHERE@', '@ELSEWHERE@', 'repo', NULL, 160, NULL, NULL);
INSERT INTO shared_links VALUES
  ('session', 'sid-n1', 'weird', 'https://example.com/n1', NULL, 42, 42, NULL),
  ('session', 'sid-n2', 'pr', 'https://example.com/n2', NULL, 43, 43, NULL),
  ('workspace', '@ELSEWHERE@', 'note', 'file:@ELSEWHERE@c.org', NULL, 44, 44, NULL);
INSERT INTO keel_terminals (owner_id, id, group_name, cwd, updated_at, ended) VALUES
  ('own-na', 'gone-1', 'grp-a', NULL, 150, 0),
  ('own-nb', 'gone-2', 'grp-b', NULL, 151, 0),
  ('own-nc', '@PID@-8', 'repo', '@ELSEWHERE@', 160, 0);
"
    (let* ((db (rsr/agent-sessions--db))
           (elsewhere (rsr/agent-workspace-test--place "@ELSEWHERE@" places))
           (ws-of (lambda (key)
                    (rsr/agent-workspace--get
                     (plist-get (rsr/agent-workspace--member key) :workspace-id))))
           (owner-of (lambda (target)
                       (car (sqlite-select db "SELECT owner_kind, owner_key, kind FROM attachments
                                                WHERE target = ?" (list target))))))
      (should (equal "4" (rsr/agent-sessions--meta-get db "schema_version")))
      (should-not (rsr/agent-workspace--by-home elsewhere))
      (dolist (link '("https://example.com/n1" "https://example.com/n2"))
        (pcase-let ((`(,kind ,key) (funcall owner-of link)))
          (should (equal "workspace" kind))
          (let ((unsorted (rsr/agent-workspace--get (string-to-number key))))
            (should (equal "(unsorted)" (plist-get unsorted :name)))
            (should (plist-get unsorted :ended-at)))))
      (should (equal "other" (nth 2 (funcall owner-of "https://example.com/n1"))))
      ;; Each group its own live workspace, without a home; one named like a
      ;; repository is told apart by the folder its terminal is in.
      (pcase-dolist (`(,key ,name) '(("keel:own-na" "grp-a") ("keel:own-nb" "grp-b")
                                     ("keel:own-nc" "repo (elsewhere)")))
        (let ((w (funcall ws-of key)))
          (should (equal name (plist-get w :name)))
          (should-not (plist-get w :home))
          (should-not (plist-get w :ended-at))))
      ;; What the group's directory owned is that group's.
      (should (equal (list "workspace"
                           (number-to-string (plist-get (funcall ws-of "keel:own-nc") :id))
                           "note")
                     (funcall owner-of (concat "file:" elsewhere "c.org")))))))

(defvar rsr/agent-workspace-test--remote-touched nil
  "The file operations the remote stand-in was asked for that reach a host.")

(defun rsr/agent-workspace-test--remote (operation &rest args)
  "A remote host that is never reached: `/ssh:' names work, nothing else does.
OPERATION and ARGS as for a file name handler."
  (cond ((eq operation 'file-remote-p) "/ssh:nonexistent:")
        ((memq operation '(expand-file-name file-name-directory file-name-nondirectory
                           file-name-as-directory directory-file-name substitute-in-file-name
                           file-name-sans-versions file-name-case-insensitive-p
                           abbreviate-file-name unhandled-file-name-directory))
         (let ((inhibit-file-name-handlers (cons #'rsr/agent-workspace-test--remote
                                                 inhibit-file-name-handlers))
               (inhibit-file-name-operation operation))
           (apply operation args)))
        (t (push operation rsr/agent-workspace-test--remote-touched)
           (error "Reached the remote host: %s" operation))))

(ert-deftest rsr/agent-workspace-changeover-never-reaches-a-remote-host ()
  "Remote paths are kept as written, never probed: a code link, a terminal's
directory and a session's repository on another host."
  (rsr/agent-workspace-test--with-v3
      "INSERT INTO shared_links VALUES
  ('session', 'sid-a1', 'code', 'file:/ssh:nonexistent:/repo/', 'remote code', 80, 80, NULL),
  ('session', 'sid-r', 'pr', 'https://example.com/r', NULL, 81, 81, NULL);
INSERT INTO sessions (emacs_sid, agent_type, agent_sid, worktree, repo, label, title,
                      opened_at, closed_at, close_reason)
  VALUES ('old-r', 'claude', 'sid-r', '/ssh:nonexistent:/repo/', '/ssh:nonexistent:/repo/',
          'repo', 'Remote one', 70, 75, 'killed');
INSERT INTO keel_terminals (owner_id, id, group_name, cwd, updated_at, ended)
  VALUES ('own-r', 'gone-r', 'far', '/ssh:nonexistent:/home/', 170, 0);
"
    (let ((rsr/agent-workspace-test--remote-touched nil)
          (file-name-handler-alist (list (cons "\\`/ssh:" #'rsr/agent-workspace-test--remote)))
          warnings)
      (cl-letf (((symbol-function 'display-warning)
                 (lambda (_type text &rest _) (push text warnings))))
        (ignore-errors (rsr/agent-sessions--db)))
      (should-not warnings)
      (should-not rsr/agent-workspace-test--remote-touched)
      (let ((db rsr/agent-sessions--db))
        (should (equal "4" (rsr/agent-sessions--meta-get db "schema_version")))
        (should (equal '(("session" "sid-a1" "file" "remote code"))
                       (sqlite-select db "SELECT owner_kind, owner_key, kind, label FROM attachments
                                           WHERE target = 'file:/ssh:nonexistent:/repo/'")))
        (should (equal '(("/ssh:nonexistent:/repo/" 1))
                       (sqlite-select db "SELECT w.home, w.ended_at IS NOT NULL FROM attachments a
                                            JOIN workspaces w ON w.id = a.workspace_id
                                           WHERE a.target = 'https://example.com/r'")))
        (should (equal '(("far" nil))
                       (sqlite-select db "SELECT w.name, w.home FROM members m
                                            JOIN workspaces w ON w.id = m.workspace_id
                                           WHERE m.key = 'keel:own-r'")))))))

(ert-deftest rsr/agent-workspace-changeover-names-go-by-recency ()
  "Two homes with one name: the one used last keeps it, live or not (R2).
A workspace without a home never takes a name from one."
  (rsr/agent-workspace-test--with-v3
      "INSERT INTO sessions (emacs_sid, agent_type, agent_sid, worktree, repo, label, title,
                      opened_at, closed_at, close_reason)
  VALUES ('old-o', 'claude', 'sid-o', '@OTHER@', '@OTHER@', 'repo', 'Other one', 900, 905, 'killed');
INSERT INTO keel_terminals (owner_id, id, group_name, cwd, updated_at, ended)
  VALUES ('own-g', 'gone-g', 'repo', NULL, 950, 0);
"
    (let* ((root (rsr/agent-workspace-test--place "@ROOT@" places))
           (other (rsr/agent-workspace-test--place "@OTHER@" places))
           (live (rsr/agent-workspace--by-home root))
           (variant (rsr/agent-sessions--workspace-name-variant "repo" root)))
      (rsr/agent-sessions--db)
      (should (equal variant (plist-get live :name)))
      (should-not (plist-get live :ended-at))
      (should (equal '(("repo" 1))
                     (sqlite-select rsr/agent-sessions--db
                                    "SELECT name, ended_at IS NOT NULL FROM workspaces
                                      WHERE home = ?" (list other))))
      (should (equal "repo (no home)"
                     (plist-get (rsr/agent-workspace--get
                                 (plist-get (rsr/agent-workspace--member "keel:own-g") :workspace-id))
                                :name)))
      (should (seq-find (lambda (m) (string-search variant m)) messages)))))

(ert-deftest rsr/agent-workspace-changeover-counts-each-old-row ()
  "Two ledger entries for one old row do not hide another row's loss."
  (rsr/agent-workspace-test--with-v3 nil
    (let (warnings)
      (cl-letf* ((attach (symbol-function 'rsr/agent-sessions--cv-attachments))
                 ((symbol-function 'rsr/agent-sessions--cv-attachments)
                  (lambda (cv candidates)
                    (funcall attach cv candidates)
                    (let ((entries (gethash "shared_links" (gethash 'ledger cv))))
                      (setcar (car entries) (car (cadr entries))))))
                 ((symbol-function 'display-warning)
                  (lambda (_type text &rest _) (push text warnings))))
        (ignore-errors (rsr/agent-sessions--db)))
      (should (string-match-p "shared_links" (car warnings)))
      (let ((db (rsr/agent-workspace-test--open-read-only rsr/agent-sessions-db-file)))
        (unwind-protect
            (should (equal "3" (rsr/agent-sessions--meta-get db "schema_version")))
          (sqlite-close db))))))

;; A dead Emacs's open session (pid 1 is never an Emacs) and its heartbeat:
;; opening reaps such a row, so it shows whether anything ran after a failure.
(defconst rsr/agent-workspace-test--stale
  "INSERT INTO sessions (emacs_sid, agent_type, agent_sid, worktree, repo, label, title, opened_at)
  VALUES ('1-1', 'claude', 'sid-dead', '@ROOT@', '@ROOT@', 'main (main)', 'Dead one', 3);
INSERT INTO meta VALUES ('last_seen', '5');
")

(defun rsr/agent-workspace-test--dump (file)
  "Everything in the database FILE: its schema and every row of every table."
  (let ((db (rsr/agent-workspace-test--open-read-only file)))
    (unwind-protect
        (cons (sqlite-select db "SELECT type, name, sql FROM sqlite_master ORDER BY name")
              (mapcar (lambda (table)
                        (cons table (sqlite-select db (format "SELECT * FROM %s ORDER BY rowid"
                                                              table))))
                      (mapcar #'car (sqlite-select db "SELECT name FROM sqlite_master
                                                        WHERE type = 'table' ORDER BY name"))))
      (sqlite-close db))))

(defun rsr/agent-workspace-test--fails-closed (before)
  "Check that the database file still holds BEFORE and no handle is kept:
opening again refuses without a second try, and the heartbeat writes nothing."
  (should-not rsr/agent-sessions--db)
  (should rsr/agent-sessions--db-failed)
  (should (equal before (rsr/agent-workspace-test--dump rsr/agent-sessions-db-file)))
  (let ((tries 0))
    (cl-letf (((symbol-function 'rsr/agent-sessions--db-backup)
               (lambda (&rest _) (cl-incf tries) nil)))
      (should-error (rsr/agent-sessions--db))
      (rsr/agent-sessions--db-heartbeat))
    (should (= 0 tries)))
  (should (equal before (rsr/agent-workspace-test--dump rsr/agent-sessions-db-file))))

(ert-deftest rsr/agent-workspace-changeover-error-leaves-the-database-at-3 ()
  "A changeover that fails half-way is undone, and the old database is not
used by code that expects the new one: no handle, no reap, no retry."
  (rsr/agent-workspace-test--with-v3 rsr/agent-workspace-test--stale
    (let ((calls 0) (before (rsr/agent-workspace-test--dump rsr/agent-sessions-db-file))
          warnings)
      (cl-letf* ((insert (symbol-function 'rsr/agent-sessions--changeover-insert))
                 ((symbol-function 'rsr/agent-sessions--changeover-insert)
                  (lambda (&rest args)
                    (when (= 3 (cl-incf calls)) (error "Injected failure"))
                    (apply insert args)))
                 ((symbol-function 'display-warning)
                  (lambda (_type text &rest _) (push text warnings))))
        (should-error (rsr/agent-sessions--db))
        (should (= 3 calls))
        (should (string-match-p "Injected failure" (car warnings)))
        (rsr/agent-workspace-test--fails-closed before)))))

(ert-deftest rsr/agent-workspace-changeover-waits-for-a-backup ()
  "Without a verified backup nothing runs, not even the reap."
  (rsr/agent-workspace-test--with-v3 rsr/agent-workspace-test--stale
    (let ((before (rsr/agent-workspace-test--dump rsr/agent-sessions-db-file))
          warnings)
      ;; A backup that does not read back as the old database is no backup.
      (cl-letf (((symbol-function 'rsr/agent-sessions--db-backup-verified-p)
                 (lambda (&rest _) nil))
                ((symbol-function 'display-warning)
                 (lambda (_type text &rest _) (push text warnings))))
        (should-error (rsr/agent-sessions--db))
        (should (string-match-p "backed up" (car warnings)))
        (should-not (rsr/agent-workspace-test--backups rsr/agent-sessions-db-file))
        (rsr/agent-workspace-test--fails-closed before))
      ;; A reload tries again.
      (rsr/agent-sessions--db-reload)
      (should-not rsr/agent-sessions--db-failed)
      (cl-letf (((symbol-function 'message) #'ignore))
        (should (equal "4" (rsr/agent-sessions--meta-get (rsr/agent-sessions--db)
                                                         "schema_version")))))))

(ert-deftest rsr/agent-workspace-changeover-failed-reload-keeps-no-handle ()
  "Loading the new code into an Emacs that holds the old database: a failed
changeover closes that handle rather than leave it to the new code."
  (rsr/agent-workspace-test--with-v3 rsr/agent-workspace-test--stale
    (let ((before (rsr/agent-workspace-test--dump rsr/agent-sessions-db-file))
          warnings)
      (setq rsr/agent-sessions--db (sqlite-open rsr/agent-sessions-db-file))
      (cl-letf (((symbol-function 'rsr/agent-sessions--changeover-insert)
                 (lambda (&rest _) (error "Injected failure")))
                ((symbol-function 'display-warning)
                 (lambda (_type text &rest _) (push text warnings))))
        (rsr/agent-sessions--db-reload)
        (should (string-match-p "Injected failure" (car warnings)))
        (rsr/agent-workspace-test--fails-closed before)))))

(ert-deftest rsr/agent-workspace-changeover-refused-leaves-a-delete-mode-file-byte-identical ()
  "Only a database that is up to date is switched to WAL."
  (rsr/agent-workspace-test--with-v3 rsr/agent-workspace-test--stale
    (let* ((file rsr/agent-sessions-db-file)
           (db (sqlite-open file)))
      (sqlite-execute db "PRAGMA journal_mode=DELETE")
      (sqlite-close db)
      (dolist (side '("-wal" "-shm"))
        (when (file-exists-p (concat file side)) (delete-file (concat file side))))
      (let ((before (with-temp-buffer
                      (set-buffer-multibyte nil)
                      (insert-file-contents-literally file)
                      (secure-hash 'sha256 (current-buffer)))))
        (cl-letf (((symbol-function 'rsr/agent-sessions--db-backup-verified-p)
                   (lambda (&rest _) nil))
                  ((symbol-function 'display-warning) #'ignore))
          (should-error (rsr/agent-sessions--db)))
        (should (equal before (with-temp-buffer
                                (set-buffer-multibyte nil)
                                (insert-file-contents-literally file)
                                (secure-hash 'sha256 (current-buffer)))))
        (should-not (file-exists-p (concat file "-wal")))
        (should-not (file-exists-p (concat file "-shm")))
        ;; A reload that succeeds changes it over and keeps it in WAL.
        (rsr/agent-sessions--db-reload)
        (should (equal "wal" (caar (sqlite-select (rsr/agent-sessions--db)
                                                  "PRAGMA journal_mode"))))))))

(provide 'agent-workspace-test)
;;; agent-workspace-test.el ends here
