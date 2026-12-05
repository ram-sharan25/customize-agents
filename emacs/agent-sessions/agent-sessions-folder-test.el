;;; agent-sessions-folder-test.el --- Folder tests -*- lexical-binding: t; -*-

(require 'ert)
(require 'agent-sessions)

(defmacro rsr/folder-test-with-db (&rest body)
  "Run BODY with an isolated database."
  (declare (indent 0))
  `(let* ((rsr/agent-sessions-db-file (make-temp-file "agent-folders-"))
          (rsr/agent-sessions--db nil)
          (rsr/agent-workspace-current nil)
          (rsr/agent-workspace--current-name nil)
          (rsr/agent-sessions--folders-loaded-p nil)
          (rsr/agent-sessions--folders-cache-version nil)
          (rsr/agent-sessions--folders nil)
          (rsr/agent-sessions--folder-assignments nil)
          (rsr/agent-sessions--workspace-assignments nil)
          (rsr/agent-sessions--order nil))
     (unwind-protect (progn ,@body)
       (when (sqlitep rsr/agent-sessions--db)
         (sqlite-close rsr/agent-sessions--db))
       (dolist (path (list rsr/agent-sessions-db-file
                          (concat rsr/agent-sessions-db-file "-wal")
                          (concat rsr/agent-sessions-db-file "-shm")))
         (when (file-exists-p path) (delete-file path))))))

(ert-deftest rsr/folders-repo-scoping-and-persistence ()
  (rsr/folder-test-with-db
    (let* ((a-root (make-temp-file "repo-a-" t))
           (b-root (make-temp-file "repo-b-" t))
           (a-buf (generate-new-buffer " *a*"))
           (b-buf (generate-new-buffer " *b*")))
      (unwind-protect
          (let* ((a-repo (rsr/agent-sessions--canonical-path a-root))
                 (b-repo (rsr/agent-sessions--canonical-path b-root))
                 (a-folder (rsr/agent-sessions--folder-create "Work" (rsr/agent-workspace--for-home a-repo)))
                 (b-folder (rsr/agent-sessions--folder-create "Work" (rsr/agent-workspace--for-home b-repo)))
                 (a (list :buffer a-buf :agent-session-id "a" :repo-root a-root))
                 (b (list :buffer b-buf :agent-session-id "b" :repo-root b-root)))
            (should-not (equal (plist-get a-folder :id) (plist-get b-folder :id)))
            (rsr/agent-sessions--folder-set a (plist-get a-folder :id))
            (rsr/agent-sessions--folder-set b (plist-get b-folder :id))
            (should-error (rsr/agent-sessions--folder-set a (plist-get b-folder :id)))
            (rsr/agent-sessions--folder-rename a-folder "Renamed")
            (sqlite-close rsr/agent-sessions--db)
            (setq rsr/agent-sessions--db nil
                  rsr/agent-sessions--folders-loaded-p nil)
            (should (equal "Renamed" (plist-get
                                       (rsr/agent-sessions--folder
                                        (plist-get a-folder :id)) :name)))
            (should (equal (plist-get b-folder :id)
                           (rsr/agent-sessions--folder-for-session b)))
            (rsr/agent-sessions--folder-delete
             (rsr/agent-sessions--folder (plist-get a-folder :id)))
            (should-not (rsr/agent-sessions--folder-for-session a))
            (should (rsr/agent-sessions--folder-for-session b)))
        (mapc #'kill-buffer (list a-buf b-buf))
        (delete-directory a-root t)
        (delete-directory b-root t)))))

(ert-deftest rsr/folders-create-recovers-stale-cache ()
  (rsr/folder-test-with-db
    (let* ((root (make-temp-file "repo-stale-cache-" t))
           (repo (rsr/agent-sessions--canonical-path root)))
      (unwind-protect
          (let* ((ws (rsr/agent-workspace--for-home repo))
                 (existing (rsr/agent-sessions--folder-create "Work" ws))
                 (id (plist-get existing :id)))
            ;; A module reload can leave the old global-folder cache in Emacs.
            (setq rsr/agent-sessions--folders (list (list :id id :name "Work"))
                  rsr/agent-sessions--folders-loaded-p t)
            (should (equal id (plist-get
                               (rsr/agent-sessions--folder-create "work" (rsr/agent-workspace--for-home repo))
                               :id)))
            (should (equal repo (plist-get (car rsr/agent-sessions--folders)
                                           :repo)))
            ;; A second Emacs may create a folder after this cache was loaded.
            (sqlite-execute (rsr/agent-sessions--db)
                            "INSERT INTO folders (workspace_id, name) VALUES (?, ?)"
                            (list ws "Other"))
            (let ((other (rsr/agent-sessions--folder-create "other" (rsr/agent-workspace--for-home repo))))
              (should (equal "Other" (plist-get other :name)))
              (should (equal 2 (length rsr/agent-sessions--folders))))
            (setq rsr/agent-sessions--folders nil
                  rsr/agent-sessions--folders-loaded-p t
                  rsr/agent-sessions--folders-cache-version nil)
            (should (equal 2 (length (rsr/agent-sessions--folders-for-repo repo)))))
        (delete-directory root t)))))

(ert-deftest rsr/folders-render-repo-folder-and-worktree-label ()
  (rsr/folder-test-with-db
    (let* ((root (make-temp-file "repo-render-" t))
           (terminal (generate-new-buffer " *render-terminal*"))
           (dashboard (generate-new-buffer " *render-dashboard*"))
           (rsr/agent-sessions-icons nil)
           (rsr/agent-sessions--states nil)
           (rsr/agent-sessions--notes nil)
           (rsr/agent-sessions--shared-files nil))
      (unwind-protect
          (let* ((ws (rsr/agent-workspace--create "sample-repo" root))
                 (folder (rsr/agent-sessions--folder-create "Tasks" ws))
                 (session (list :buffer terminal :agent-session-id "render"
                                :agent-type "codex" :status 'stopped
                                :repo "sample-repo" :repo-root root
                                :worktree "sample-worktree (feature/test)"
                                :worktree-name "sample-worktree"
                                :branch "feature/test" :worktree-path root))
                 (entry (list :id "render" :session session :title "Task")))
            (rsr/agent-sessions--folder-set session (plist-get folder :id))
            (with-current-buffer dashboard
              (rsr/agent-sessions-mode)
              (cl-letf (((symbol-function 'rsr/agent-sessions--live-entries)
                         (lambda () (list entry))))
                (rsr/agent-sessions--refresh)
                ;; The folder heading names the worktree its rows share.
                (should (string-match-p "sample-repo\n  Tasks (1)  @feature/test\n"
                                        (buffer-string)))
                ;; No session is outside a folder, so nothing stands for one.
                (should-not (string-match-p "No folder" (buffer-string)))
                ;; The row does not repeat it.
                (let ((row (seq-find
                            (lambda (line) (string-match-p "Task  " line))
                            (split-string (buffer-string) "\n" t))))
                  (should-not (string-match-p "feature/test" row))
                  ;; The agent comes last, after the title.
                  (should (string-match-p "Task  codex$" row)))
                (setq rsr/agent-sessions--overview-level 1)
                (rsr/agent-sessions--show-overview-level 1)
                (rsr/agent-sessions--refresh)
                (let* ((repo-section (car (oref magit-root-section children)))
                       (folder-section
                        (seq-find (lambda (child) (oref child value))
                                  (oref repo-section children)))
                       (row-section (car (oref folder-section children))))
                  (should-not (oref repo-section hidden))
                  (should (oref folder-section hidden))
                  (should (oref row-section hidden))))))
        (mapc #'kill-buffer (list terminal dashboard))
        (delete-directory root t)))))

(ert-deftest rsr/folders-unassigned-sessions-sit-under-the-repo ()
  "A session in no folder renders under the repo, before the folders."
  (rsr/folder-test-with-db
    (let* ((root (make-temp-file "repo-loose-" t))
           (repo (rsr/agent-sessions--canonical-path root))
           (a (generate-new-buffer " *loose-a*"))
           (b (generate-new-buffer " *loose-b*"))
           (dashboard (generate-new-buffer " *loose-dashboard*"))
           (rsr/agent-sessions-icons nil)
           (ws (rsr/agent-workspace--create "repo" repo))
           (folder (rsr/agent-sessions--folder-create "Tasks" ws))
           (filed (list :buffer a :repo "repo" :repo-root root
                        :worktree-name "wt" :worktree-path root
                        :agent-session-id "filed"))
           (loose (list :buffer b :repo "repo" :repo-root root
                        :worktree-name "wt" :worktree-path root
                        :agent-session-id "loose"))
           (entries (list (list :id "filed" :title "Filed task" :session filed)
                          (list :id "loose" :title "Loose task" :session loose))))
      (unwind-protect
          (progn
            (rsr/agent-workspace--member-set "loose" ws)
            (rsr/agent-sessions--folder-set filed (plist-get folder :id))
            (with-current-buffer dashboard
              (rsr/agent-sessions-mode)
              (progn
                (cl-letf (((symbol-function 'rsr/agent-sessions--live-entries)
                           (lambda () entries)))
                  (rsr/agent-sessions--refresh)
                  (should-not (string-match-p "No folder" (buffer-string)))
                  (should (string-match-p
                           "^repo  @wt\n    .*Loose task\n  Tasks (1)  @wt\n    .*Filed task"
                           (buffer-string)))
                  ;; The loose row folds with the repo's children, as a
                  ;; headingless group has no line of its own to fold to.
                  (setq rsr/agent-sessions--overview-level 1)
                  (rsr/agent-sessions--show-overview-level 1)
                  (let* ((repo-section (car (oref magit-root-section children)))
                         (loose-group (car (oref repo-section children))))
                    (should-not (oref loose-group value))
                    (should-not (oref loose-group hidden))
                    (should (oref (car (oref loose-group children)) hidden)))))))
        (mapc #'kill-buffer (list a b dashboard))
        (delete-directory root t)))))

(ert-deftest rsr/folders-loose-rows-name-only-a-different-worktree ()
  (rsr/folder-test-with-db
    (let* ((root (make-temp-file "repo-width-" t))
           (a (generate-new-buffer " *width-a*"))
           (b (generate-new-buffer " *width-b*"))
           (dashboard (generate-new-buffer " *width-dashboard*"))
           (rsr/agent-sessions-icons nil)
           (entries (list
                     (list :id "a" :title "First task"
                           :session (list :buffer a :repo "repo" :repo-root root
                                          :worktree-name "short" :worktree-path root))
                     (list :id "b" :title "Second task"
                           :session (list :buffer b :repo "repo" :repo-root root
                                          :worktree-name "long-worktree-name"
                                          :worktree-path root)))))
      (unwind-protect
          (let ((ws (rsr/agent-workspace--create "repo" root)))
            (with-current-buffer a (setq-local rsr/agent-session-id "a"))
            (with-current-buffer b (setq-local rsr/agent-session-id "b"))
            (rsr/agent-workspace--member-set "a" ws)
            (rsr/agent-workspace--member-set "b" ws)
            (with-current-buffer dashboard
              (rsr/agent-sessions-mode)
              (cl-letf (((symbol-function 'rsr/agent-sessions--live-entries)
                         (lambda () entries)))
                (rsr/agent-sessions--refresh)
                ;; The workspace heading names one worktree; only the row in the
                ;; other one names its own, after the title.
                (let* ((text (buffer-string))
                       (heading (and (string-match "^repo  \\(@[^\n]+\\)$" text)
                                     (match-string 1 text)))
                       (lines (split-string text "\n" t)))
                  (should (member heading '("@short" "@long-worktree-name")))
                  (should (= 1 (seq-count
                                (lambda (line)
                                  (string-match-p
                                   "^    .*task  @\\(short\\|long-worktree-name\\)$"
                                   line))
                                lines)))
                  (should-not (string-match-p (concat "task  " heading) text))))))
        (mapc #'kill-buffer (list a b dashboard))
        (delete-directory root t)))))

(ert-deftest rsr/folders-manual-order-is-persisted-per-folder ()
  (rsr/folder-test-with-db
    (let* ((repo (rsr/agent-sessions--canonical-path
                  (make-temp-file "folder-order-repo-" t)))
           (a (generate-new-buffer " *folder-order-a*"))
           (b (generate-new-buffer " *folder-order-b*"))
           (c (generate-new-buffer " *folder-order-c*"))
           (dashboard (generate-new-buffer " *folder-order-dashboard*"))
           (one (rsr/agent-sessions--folder-create "One" (rsr/agent-workspace--for-home repo)))
           (two (rsr/agent-sessions--folder-create "Two" (rsr/agent-workspace--for-home repo)))
           (_empty (rsr/agent-sessions--folder-create "Empty" (rsr/agent-workspace--for-home repo)))
           (a-session (list :buffer a :repo "repo" :repo-root repo
                            :worktree-path repo :agent-session-id "a"))
           (b-session (list :buffer b :repo "repo" :repo-root repo
                            :worktree-path repo :agent-session-id "b"))
           (c-session (list :buffer c :repo "repo" :repo-root repo
                            :worktree-path repo :agent-session-id "c"))
           (rsr/agent-sessions (make-hash-table :test 'equal))
           (entries (list (list :id "a" :title "First" :session a-session)
                          (list :id "b" :title "Second" :session b-session)
                          (list :id "c" :title "Third" :session c-session))))
      (unwind-protect
          (progn
            (puthash "a" a-session rsr/agent-sessions)
            (puthash "b" b-session rsr/agent-sessions)
            (puthash "c" c-session rsr/agent-sessions)
            (rsr/agent-sessions--folder-set a-session (plist-get one :id))
            (rsr/agent-sessions--folder-set b-session (plist-get one :id))
            (rsr/agent-sessions--folder-set c-session (plist-get two :id))
            (with-current-buffer dashboard
              (rsr/agent-sessions-mode)
              (progn
                (cl-letf (((symbol-function 'rsr/agent-sessions--live-entries)
                           (lambda () entries)))
                  (rsr/agent-sessions--refresh)
                  ;; Empty folders are shown dimmed so F works on them.
                  (should (string-match-p "Empty (0)" (buffer-string)))
                  (should (rsr/agent-sessions--folder (plist-get _empty :id)))
                  (should (< (save-excursion (goto-char (point-min))
                                             (search-forward "One (2)"))
                             (save-excursion (goto-char (point-min))
                                             (search-forward "Two (1)"))))
                  (goto-char (point-min))
                  (search-forward "Two (1)")
                  (beginning-of-line)
                  (rsr/agent-sessions-move-up)
                  (should (< (save-excursion (goto-char (point-min))
                                             (search-forward "Two (1)"))
                             (save-excursion (goto-char (point-min))
                                             (search-forward "One (2)"))))
                  (should (< (save-excursion (goto-char (point-min))
                                             (search-forward "First"))
                             (save-excursion (goto-char (point-min))
                                             (search-forward "Second"))))
                  (goto-char (point-min))
                  (search-forward "First")
                  (beginning-of-line)
                  (rsr/agent-sessions-move-down)
                  (should (< (save-excursion (goto-char (point-min))
                                             (search-forward "Second"))
                             (save-excursion (goto-char (point-min))
                                             (search-forward "First"))))
                  (setq rsr/agent-sessions--order nil)
                  (rsr/agent-sessions--refresh)
                  (should (< (save-excursion (goto-char (point-min))
                                             (search-forward "Second"))
                             (save-excursion (goto-char (point-min))
                                             (search-forward "First"))))))))
        (mapc #'kill-buffer (list a b c dashboard))
        (delete-directory repo t)))))

(ert-deftest rsr/folders-shift-tab-cycles-hierarchy-depth ()
  (with-temp-buffer
    (rsr/agent-sessions-mode)
    (let ((inhibit-read-only t))
      (magit-insert-section (rsr/agent-sessions-root)
        (magit-insert-section (rsr/agent-session-workspace '(:id 1 :name "ws"))
          (magit-insert-heading "ws")
          (magit-insert-section (rsr/agent-session-folder 1)
            (magit-insert-heading "folder")
            (magit-insert-section (rsr/agent-session-row "s")
              (magit-insert-heading "session")
              (magit-insert-section (rsr/agent-session-note '("session" "s"))
                (magit-insert-heading "note")))))))
    (let* ((ws (car (oref magit-root-section children)))
           (folder (car (oref ws children)))
           (session (car (oref folder children)))
           (note (car (oref session children))))
      (cl-labels ((visible (heading)
                    (save-excursion
                      (goto-char (point-min))
                      (search-forward heading)
                      (not (invisible-p (1- (point)))))))
        (should (eq (lookup-key rsr/agent-sessions-mode-map (kbd "<backtab>"))
                    #'rsr/agent-sessions-toggle-overview))
        (should (eq (lookup-key rsr/agent-sessions-mode-map (kbd "<S-tab>"))
                    #'rsr/agent-sessions-toggle-overview))
        (rsr/agent-sessions--show-overview-level 0)
        (should (oref ws hidden))
        (should (visible "ws"))
        (should-not (visible "folder"))
        (rsr/agent-sessions-toggle-overview)
        (should (= rsr/agent-sessions--overview-level 1))
        (should-not (oref ws hidden))
        (should (oref folder hidden))
        (should (visible "folder"))
        (should-not (visible "session"))
        (rsr/agent-sessions-toggle-overview)
        (should (= rsr/agent-sessions--overview-level 2))
        (should-not (oref folder hidden))
        (should-not (oref session hidden))
        (should-not (oref note hidden))
        (should (visible "session"))
        (should (visible "note"))
        (rsr/agent-sessions-toggle-overview)
        (should (= rsr/agent-sessions--overview-level 0))
        (should (oref ws hidden))))))

(ert-deftest rsr/folders-shift-tab-skips-absent-attachment-level ()
  (with-temp-buffer
    (rsr/agent-sessions-mode)
    (let ((inhibit-read-only t))
      (magit-insert-section (rsr/agent-sessions-root)
        (magit-insert-section (rsr/agent-session-workspace '(:id 1 :name "ws"))
          (magit-insert-heading "ws")
          (magit-insert-section (rsr/agent-session-folder 1)
            (magit-insert-heading "folder")
            (magit-insert-section (rsr/agent-session-row "s")
              (magit-insert-heading "session"))))))
    (let* ((ws (car (oref magit-root-section children)))
           (worktree (car (oref ws children)))
           (session (car (oref worktree children))))
      (should (= (rsr/agent-sessions--overview-max-level) 2))
      (rsr/agent-sessions--show-overview-level 0)
      (dotimes (level 2)
        (rsr/agent-sessions-toggle-overview)
        (should (= rsr/agent-sessions--overview-level (1+ level))))
      (should-not (oref ws hidden))
      (should-not (oref worktree hidden))
      (should-not (oref session hidden))
      (rsr/agent-sessions-toggle-overview)
      (should (= rsr/agent-sessions--overview-level 0))
      (should (oref ws hidden)))))

(ert-deftest rsr/folders-manually-opened-session-survives-refresh ()
  (rsr/folder-test-with-db
    (let* ((root (make-temp-file "repo-visible-" t))
           (terminal (generate-new-buffer " *visible-terminal*"))
           (dashboard (generate-new-buffer " *visible-dashboard*"))
           (rsr/agent-sessions--notes nil)
           (session (list :buffer terminal :agent-session-id "visible"
                          :repo "repo" :repo-root root :worktree "worktree"
                          :worktree-path root))
           (entry (list :id "visible" :title "Task" :session session)))
      (unwind-protect
          (let ((ws (rsr/agent-workspace--for-home root)))
            (rsr/agent-workspace--member-set "visible" ws)
            (rsr/agent-sessions--note-set '(("session" "visible")) "keep-folded-body\nsecond line")
            (with-current-buffer dashboard
              (rsr/agent-sessions-mode)
              (cl-letf (((symbol-function 'rsr/agent-sessions--live-entries)
                         (lambda () (list entry))))
                (rsr/agent-sessions--refresh)
                (setq rsr/agent-sessions--overview-level 2)
                (rsr/agent-sessions--show-overview-level 2)
                (let* ((repo (car (oref magit-root-section children)))
                       (loose (car (oref repo children)))
                       (row (car (oref loose children)))
                       (note (car (oref row children))))
                  (magit-section-hide note)
                  (should (oref note hidden))
                  (magit-section-show note))
                (rsr/agent-sessions--refresh)
                (let* ((repo (car (oref magit-root-section children)))
                       (loose (car (oref repo children)))
                       (row (car (oref loose children)))
                       (note (car (oref row children))))
                  (should-not (oref note hidden))
                  (goto-char (point-min))
                  (search-forward "second line")
                  (should-not (invisible-p (1- (point))))))))
        (mapc #'kill-buffer (list terminal dashboard))
        (delete-directory root t)))))

(ert-deftest rsr/folders-action-creates-in-session-repo ()
  (rsr/folder-test-with-db
    (let* ((root (make-temp-file "repo-action-" t))
           (terminal (generate-new-buffer " *action-terminal*"))
           (dashboard (generate-new-buffer " *action-dashboard*"))
           (rsr/agent-sessions (make-hash-table :test 'equal))
           (session (list :buffer terminal :agent-session-id "action"
                          :repo-root root :worktree-path root)))
      (unwind-protect
          (let* ((ws (rsr/agent-workspace--for-home root))
                 (ws-name (plist-get (rsr/agent-workspace--get ws) :name)))
            (rsr/agent-workspace--member-set "action" ws)
            (puthash "action" session rsr/agent-sessions)
            (with-current-buffer dashboard
              (rsr/agent-sessions-mode)
              (let ((inhibit-read-only t))
                (magit-insert-section (rsr/agent-sessions-root)
                  (magit-insert-section (rsr/agent-session-row "action")
                    (magit-insert-heading "session\n"))))
              (goto-char (point-min))
              (cl-letf (((symbol-function 'completing-read)
                         (lambda (&rest _) (format "%s / new folder…" ws-name)))
                        ((symbol-function 'read-string)
                         (lambda (&rest _) "New task"))
                        ((symbol-function 'rsr/agent-sessions--refresh-if-visible) #'ignore))
                (rsr/agent-sessions-folder-action))
              (should (equal (rsr/agent-sessions--canonical-path root)
                             (plist-get (car rsr/agent-sessions--folders) :repo)))
              (should (rsr/agent-sessions--folder-for-session session))))
        (mapc #'kill-buffer (list terminal dashboard))
        (delete-directory root t)))))

(ert-deftest rsr/folders-migrate-global-assignments-by-repo ()
  (rsr/folder-test-with-db
    (let ((db (sqlite-open rsr/agent-sessions-db-file)))
      (unwind-protect
          (progn
            (sqlite-execute db "CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT)")
            (sqlite-execute db "INSERT INTO meta VALUES ('schema_version', '2')")
            (sqlite-execute db "CREATE TABLE folders (
              id INTEGER PRIMARY KEY, name TEXT NOT NULL UNIQUE COLLATE NOCASE)")
            (sqlite-execute db "CREATE TABLE session_folders (
              agent_sid TEXT PRIMARY KEY, folder_id INTEGER NOT NULL)")
            (sqlite-execute db "CREATE TABLE sessions (
              id INTEGER PRIMARY KEY, agent_sid TEXT, repo TEXT)")
            (sqlite-execute db "INSERT INTO folders VALUES (1, 'Work')")
            (sqlite-execute db "INSERT INTO session_folders VALUES ('a', 1), ('b', 1)")
            (sqlite-execute db "INSERT INTO sessions VALUES
              (1, 'a', '/repo-a/'), (2, 'b', '/repo-b/')")
            (rsr/agent-sessions--db-migrate db)
            (should (equal '(3) (car (sqlite-select db
               "SELECT COUNT(*) FROM folders"))))
            (should (equal '(("/repo-a/") ("/repo-b/"))
                           (sqlite-select db "SELECT f.repo FROM session_folders sf
                             JOIN folders f ON f.id = sf.folder_id
                             ORDER BY sf.agent_sid"))))
        (sqlite-close db)))))

(ert-deftest rsr/folders-keel-shell-keeps-its-place-across-reattaches ()
  "A keel shell is known by its owner's id, which outlives a restart.
Its folder, its attachments and what was sent to it stay through two
reattaches, each giving it a new dashboard id."
  (rsr/folder-test-with-db
    (let* ((root (file-truename (make-temp-file "repo-shell-" t)))
           (file (expand-file-name "notes.md" root))
           (buf (generate-new-buffer " *keel-shell*"))
           (rsr/agent-sessions (make-hash-table :test 'equal))
           (rsr/agent-session-id->buffer (make-hash-table :test 'equal))
           (rsr/agent-sessions--shared-files nil)
           (rsr/agent-sessions-file-snapshot-directory (make-temp-file "snapshots-" t))
           ;; Never the user's keel: nothing here may reach a real owner.
           (rsr/agent-keel-socket "/nonexistent-keel-dir/none.sock"))
      (write-region "x" nil file)
      (unwind-protect
          (let* ((folder (rsr/agent-sessions--folder-create
                          "F" (rsr/agent-workspace--for-home root)))
                 (session (list :buffer buf :repo-root root)))
            (with-current-buffer buf
              (setq default-directory (file-name-as-directory root))
              (setq-local rsr/agent-keel--id "own-1")
              (setq-local rsr/agent-session-id "e-1"))
            (should (equal '(("session" "keel:own-1") ("session" "e-1"))
                           (rsr/agent-sessions--session-note-keys session)))
            (rsr/agent-sessions--folder-set session (plist-get folder :id))
            (rsr/agent-sessions--attach-to session (quote pr) "https://example.com/pull/1" "PR" nil)
            (rsr/agent-sessions--share-file session file "notes")
            (dolist (ids '(("e-2" . "e-1") ("e-3" . "e-2")))
              (cl-letf (((symbol-function 'rsr/agent-keel-group-of) (lambda (_) "repo")))
                (rsr/agent-keel--register buf (car ids) (cdr ids)))
              (setq rsr/agent-sessions--folders-loaded-p nil)
              (should (equal "keel:own-1" (rsr/agent-workspace--session-key session)))
              (should (equal (plist-get folder :id)
                             (rsr/agent-sessions--folder-for-session session)))
              (should (equal '("https://example.com/pull/1")
                             (mapcar (lambda (row) (plist-get row :target))
                                     (rsr/agent-attachments--rows
                                      (list (rsr/agent-attachments--owner
                                             'session "keel:own-1"))
                                      nil 'attachment))))
              (should (equal (list file)
                             (mapcar (lambda (f) (plist-get f :path))
                                     (rsr/agent-sessions--session-files session)))))
            (should (equal '(("keel:own-1"))
                           (sqlite-select (rsr/agent-sessions--db) "SELECT key FROM members"))))
        ;; Registering added keel's kill hooks, which would end the terminal.
        (with-current-buffer buf (setq-local kill-buffer-hook nil))
        (let ((kill-buffer-query-functions nil)) (kill-buffer buf))
        (delete-directory root t)
        (delete-directory rsr/agent-sessions-file-snapshot-directory t)))))

(ert-deftest rsr/folders-carry-terminal-choice-into-agent-id ()
  (rsr/folder-test-with-db
    (let* ((root (make-temp-file "repo-hydrate-" t))
           (buf (generate-new-buffer " *hydrate*"))
           (rsr/agent-sessions (make-hash-table :test 'equal))
           (terminal-id "terminal"))
      (unwind-protect
          (let* ((folder (rsr/agent-sessions--folder-create
                          "Work" (rsr/agent-workspace--for-home root)))
                 (session (list :buffer buf :repo-root root :worktree-path root)))
            (with-current-buffer buf (setq-local rsr/agent-session-id terminal-id))
            (puthash terminal-id session rsr/agent-sessions)
            (rsr/agent-sessions--folder-set session (plist-get folder :id))
            (rsr/agent-sessions--folder-hydrate buf "agent-id")
            (should (equal (plist-get folder :id)
                           (rsr/agent-sessions--folder-for-session
                            (plist-put (copy-sequence session)
                                       :agent-session-id "agent-id")))))
        (kill-buffer buf)
        (delete-directory root t)))))

(ert-deftest rsr/folders-fork-inherits-parent-folder ()
  (rsr/folder-test-with-db
    (let* ((root (make-temp-file "repo-fork-" t))
           (other-root (make-temp-file "repo-fork-other-" t))
           (parent-buf (generate-new-buffer " *parent*"))
           (child-buf (generate-new-buffer " *child*"))
           (chosen-buf (generate-new-buffer " *chosen*"))
           (rsr/agent-sessions (make-hash-table :test 'equal)))
      (unwind-protect
          (let* ((repo (rsr/agent-sessions--canonical-path root))
                 (work (rsr/agent-sessions--folder-create "Work" (rsr/agent-workspace--for-home repo)))
                 (mine (rsr/agent-sessions--folder-create "Mine" (rsr/agent-workspace--for-home repo)))
                 (parent (list :buffer parent-buf :agent-session-id "parent"
                               :repo-root root))
                 (child (list :buffer child-buf :repo-root root
                              :worktree-path root))
                 (from-parent '("parent" . "parent label")))
            (rsr/agent-sessions--folder-set parent (plist-get work :id))
            (with-current-buffer child-buf
              (setq-local rsr/agent-session-id "child-terminal"))
            (puthash "child-terminal" child rsr/agent-sessions)
            ;; A fork lands in its parent's folder, persisted under its own id.
            (rsr/agent-sessions--folder-inherit child-buf from-parent repo)
            (rsr/agent-sessions--folder-hydrate child-buf "child")
            (should (equal (plist-get work :id)
                           (rsr/agent-sessions--folder-for-session
                            (list :agent-session-id "child" :repo-root root))))
            ;; A folder already chosen for the terminal wins over the parent's.
            (with-current-buffer chosen-buf
              (setq-local rsr/agent-session--folder-id (plist-get mine :id)))
            (rsr/agent-sessions--folder-inherit chosen-buf from-parent repo)
            (should (equal (plist-get mine :id)
                           (buffer-local-value 'rsr/agent-session--folder-id
                                               chosen-buf)))
            ;; A parent's folder never crosses into another repo.
            (with-current-buffer chosen-buf
              (setq-local rsr/agent-session--folder-id nil))
            (rsr/agent-sessions--folder-inherit
             chosen-buf from-parent
             (rsr/agent-sessions--canonical-path other-root))
            (should-not (buffer-local-value 'rsr/agent-session--folder-id
                                            chosen-buf)))
        (mapc #'kill-buffer (list parent-buf child-buf chosen-buf))
        (delete-directory root t)
        (delete-directory other-root t)))))

(ert-deftest rsr/folders-new-terminal-placed-from-point ()
  "`+' takes the worktree and folder from point, asking only on a repo."
  (rsr/folder-test-with-db
    (let* ((root (make-temp-file "repo-new-" t))
           (repo (rsr/agent-sessions--canonical-path root))
           (terminal (generate-new-buffer " *new-terminal*"))
           (dashboard (generate-new-buffer " *new-dashboard*"))
           (rsr/agent-sessions-icons nil)
           (rsr/agent-sessions (make-hash-table :test 'equal))
           (folder (rsr/agent-sessions--folder-create
                    "Tasks" (rsr/agent-workspace--create "main" repo)))
           (session (list :buffer terminal :repo "main" :repo-root root
                          :worktree-name "main" :worktree-path root
                          :agent-session-id "filed"))
           (entries (list (list :id "filed" :title "Filed task"
                                :session session)))
           targets assigned prompts
           (current (rsr/agent-workspace--create "Another current workspace")))
      (unwind-protect
          (progn
            (rsr/agent-workspace--set-current current)
            (puthash "filed" session rsr/agent-sessions)
            (rsr/agent-sessions--folder-set session (plist-get folder :id))
            (with-current-buffer dashboard
              (rsr/agent-sessions-mode)
              (cl-letf (((symbol-function 'rsr/agent-sessions--live-entries)
                         (lambda () entries))
                        ((symbol-function 'rsr/agent-sessions--all-worktrees)
                         #'ignore)
                        ((symbol-function 'rsr/agent-sessions--create-terminal)
                         (lambda (dir &rest _)
                           (push dir targets)
                           (push (plist-get rsr/agent-workspace--landing-override :folder-id) assigned)
                           (should (plist-get rsr/agent-sessions--open-options :silent))
                           (should (eql current rsr/agent-workspace-current))
                           (generate-new-buffer " *created*")))
                        ((symbol-function 'completing-read)
                         (lambda (prompt &rest _) (push prompt prompts) "Tasks"))
                        ((symbol-function 'rsr/agent-sessions--refresh-if-visible)
                         #'ignore)
                        ((symbol-function 'rsr/agent-sessions--goto-terminal-row)
                         #'ignore))
                (rsr/agent-sessions--refresh)
                (dolist (where '("^main" "^  Tasks" "Filed task"))
                  (goto-char (point-min))
                  (re-search-forward where)
                  (beginning-of-line)
                  (rsr/agent-sessions-new-vterm))
                ;; The repo's checkout every time, never asked for.
                (should (equal (make-list 3 repo)
                               (mapcar #'rsr/agent-sessions--canonical-path
                                       targets)))
                ;; Every terminal lands at its level; workspace heading has no folder prompt.
                (should (equal (list nil (plist-get folder :id) (plist-get folder :id))
                               (reverse assigned)))
                (should (null prompts)))))
        (dolist (buf (buffer-list))
          (when (string-prefix-p " *created*" (buffer-name buf))
            (kill-buffer buf)))
        (mapc #'kill-buffer (list terminal dashboard))
        (delete-directory root t)))))

(ert-deftest rsr/folders-new-terminal-folder-worktree ()
  "`+' on a folder takes its sessions' worktree, asking when they span several."
  (rsr/folder-test-with-db
    (let* ((root (make-temp-file "repo-fwt-" t))
           (side (make-temp-file "repo-fwt-side-" t))
           (repo (rsr/agent-sessions--canonical-path root))
           (side-path (rsr/agent-sessions--canonical-path side))
           (terminal (generate-new-buffer " *fwt-terminal*"))
           (other (generate-new-buffer " *fwt-other*"))
           (dashboard (generate-new-buffer " *fwt-dashboard*"))
           (rsr/agent-sessions-icons nil)
           (rsr/agent-sessions (make-hash-table :test 'equal))
           (folder (rsr/agent-sessions--folder-create "Tasks" (rsr/agent-workspace--for-home repo)))
           (worktrees (list (list :label "main" :path repo)
                            (list :label "side (side)" :path side-path)))
           (session (list :buffer terminal :repo "main" :repo-root root
                          :worktree-name "main" :worktree-path root
                          :agent-session-id "one"))
           (session2 (list :buffer other :repo "main" :repo-root root
                           :worktree-name "side" :worktree-path side
                           :agent-session-id "two"))
           (entries (list (list :id "one" :title "First" :session session)))
           targets prompts)
      (unwind-protect
          (progn
            (puthash "one" session rsr/agent-sessions)
            (puthash "two" session2 rsr/agent-sessions)
            (rsr/agent-sessions--folder-set session (plist-get folder :id))
            (rsr/agent-sessions--folder-set session2 (plist-get folder :id))
            (with-current-buffer dashboard
              (rsr/agent-sessions-mode)
              (cl-letf (((symbol-function 'rsr/agent-sessions--live-entries)
                         (lambda () entries))
                        ((symbol-function 'rsr/agent-sessions--all-worktrees)
                         (lambda (_) worktrees))
                        ((symbol-function 'rsr/agent-sessions--create-terminal)
                         (lambda (dir &rest _)
                           (push dir targets)
                           (generate-new-buffer " *fwt-created*")))
                        ((symbol-function 'rsr/agent-sessions--folder-set)
                         #'ignore)
                        ((symbol-function 'completing-read)
                         (lambda (prompt &rest _)
                           (push prompt prompts) "side (side)"))
                        ((symbol-function 'rsr/agent-sessions--refresh-if-visible)
                         #'ignore)
                        ((symbol-function 'rsr/agent-sessions--goto-terminal-row)
                         #'ignore))
                (cl-flet ((plus-on-folder (&optional ask)
                            (rsr/agent-sessions--refresh)
                            (goto-char (point-min))
                            (re-search-forward "^  Tasks")
                            (beginning-of-line)
                            (rsr/agent-sessions-new-vterm ask))
                          (last-dir ()
                            (rsr/agent-sessions--canonical-path
                             (car targets))))
                  ;; The folder's sessions share one worktree: taken, not asked.
                  (plus-on-folder)
                  (should (null prompts))
                  (should (equal repo (last-dir)))
                  ;; C-u asks anyway.
                  (plus-on-folder t)
                  (should (equal '("Worktree: ") prompts))
                  (should (equal side-path (last-dir)))
                  ;; Sessions in two worktrees: asked.
                  (setq entries (list (list :id "one" :title "First"
                                            :session session)
                                      (list :id "two" :title "Second"
                                            :session session2))
                        prompts nil)
                  (plus-on-folder)
                  (should (equal '("Worktree: ") prompts))
                  (should (equal side-path (last-dir)))))))
        (dolist (buf (buffer-list))
          (when (string-prefix-p " *fwt-created*" (buffer-name buf))
            (kill-buffer buf)))
        (mapc #'kill-buffer (list terminal other dashboard))
        (delete-directory root t)
        (delete-directory side t)))))

(ert-deftest rsr/folders-keel-agent-uses-current-outside-dashboard ()
  "`C-c i i' outside the dashboard uses current, without a folder prompt."
  (rsr/folder-test-with-db
    (let* ((root (make-temp-file "repo-cii-" t))
           (repo (rsr/agent-sessions--canonical-path root))
           (workspace (rsr/agent-workspace--for-home repo))
           (created (generate-new-buffer " *cii-created*"))
           at-point assigned sent)
      (rsr/agent-workspace--set-current workspace)
      (unwind-protect
          (cl-letf (((symbol-function 'rsr/agent-sessions--create-terminal)
                     (lambda (&rest _)
                       (setq assigned rsr/agent-workspace--landing-override)
                       created))
                    ((symbol-function 'rsr/agent-sessions--new-terminal-at-point)
                     (lambda () (push t at-point) created))
                    ((symbol-function 'rsr/agent-sessions--terminal-send)
                     (lambda (_ program) (push program sent)))
                    ((symbol-function 'completing-read) (lambda (&rest _) (ert-fail "asked")))
                    ((symbol-function 'rsr/agent-sessions--refresh-if-visible)
                     #'ignore))
            (with-temp-buffer
              (rsr/agent-keel-agent "claude"))
            (should (equal (list :workspace-id workspace) assigned))
            (should-not at-point)
            (with-temp-buffer
              (rsr/agent-sessions-mode)
              (rsr/agent-keel-agent "claude"))
            ;; In the dashboard `+''s placement ran instead of the prompt.
            (should (equal '(t) at-point))
            (should (equal '("claude" "claude") sent)))
        (kill-buffer created)
        (delete-directory root t)))))

;;; agent-sessions-folder-test.el ends here

(ert-deftest rsr/folders-F-on-a-workspace-heading-renames ()
  "`F' on a workspace heading renames that workspace."
  (rsr/folder-test-with-db
    (let* ((ws (rsr/agent-workspace--create "Alpha"))
           (dashboard (generate-new-buffer " *rename-dashboard*")))
      (unwind-protect
          (with-current-buffer dashboard
            (rsr/agent-sessions-mode)
            (let ((inhibit-read-only t))
              (magit-insert-section (rsr/agent-sessions-root)
                (magit-insert-section (rsr/agent-session-workspace
                                       (list :id ws :name "Alpha"))
                  (magit-insert-heading "Alpha\n"))))
            (goto-char (point-min))
            (cl-letf (((symbol-function 'read-string)
                       (lambda (_prompt initial &rest _)
                         (should (equal "Alpha" initial))
                         "Beta"))
                      ((symbol-function 'rsr/agent-sessions--refresh-if-visible) #'ignore))
              (rsr/agent-sessions-folder-action))
            (should (equal "Beta" (plist-get (rsr/agent-workspace--get ws) :name))))
        (kill-buffer dashboard)))))

(ert-deftest rsr/folders-move-across-workspaces ()
  "`F' on a row offers other workspaces' folders and moves member and attachments."
  (rsr/folder-test-with-db
    (let* ((w1 (rsr/agent-workspace--create "First"))
           (w2 (rsr/agent-workspace--create "Second"))
           (f2 (rsr/agent-sessions--folder-create "Target" w2))
           (buf (generate-new-buffer " *move-ws-buf*"))
           (dashboard (generate-new-buffer " *move-ws-dash*"))
           (rsr/agent-sessions (make-hash-table :test 'equal))
           (session (list :buffer buf :agent-session-id "sid-m"))
           (file (make-temp-file "move-ws-file-"))
           offered)
      (unwind-protect
          (progn
            (puthash "tm" session rsr/agent-sessions)
            (rsr/agent-workspace--member-set "sid-m" w1)
            (rsr/agent-attachments--attach
             (rsr/agent-attachments--owner 'session "sid-m")
             'file (concat "file:" file) "Note")
            (with-current-buffer dashboard
              (rsr/agent-sessions-mode)
              (let ((inhibit-read-only t))
                (magit-insert-section (rsr/agent-sessions-root)
                  (magit-insert-section (rsr/agent-session-workspace
                                         (list :id w1 :name "First"))
                    (magit-insert-heading "First\n")
                    (magit-insert-section (rsr/agent-session-row "tm")
                      (magit-insert-heading "Row\n")))))
              (goto-char (point-min))
              (search-forward "Row")
              (beginning-of-line)
              (cl-letf (((symbol-function 'completing-read)
                         (lambda (prompt candidates &rest _)
                           (should (equal "Move to: " prompt))
                           (setq offered (mapcar (lambda (c) (if (consp c) (car c) c))
                                                 (all-completions "" candidates)))
                           "Second / Target"))
                        ((symbol-function 'rsr/agent-sessions--refresh-if-visible) #'ignore))
                (rsr/agent-sessions-folder-action)))
            (should (equal "First" (car offered)))
            (should (member "Second / Target" offered))
            (should (equal (list :key "sid-m" :workspace-id w2 :folder-id (plist-get f2 :id))
                           (rsr/agent-workspace--member "sid-m")))
            (let ((rows (rsr/agent-attachments--rows
                         (list (rsr/agent-attachments--owner 'session "sid-m")))))
              (should (= 1 (length rows)))
              (should (eql w2 (plist-get (car rows) :workspace-id)))))
        (mapc #'kill-buffer (list buf dashboard))
        (delete-file file)))))

(defun rsr/folder-test--stopped-row-dashboard (buffer workspace)
  "Fill BUFFER with WORKSPACE's heading and one row, \"lost-1\", of a stopped terminal."
  (with-current-buffer buffer
    (rsr/agent-sessions-mode)
    (let ((inhibit-read-only t))
      (magit-insert-section (rsr/agent-sessions-root)
        (magit-insert-section (rsr/agent-session-workspace (list :id workspace :name "First"))
          (magit-insert-heading "First\n")
          (magit-insert-section (rsr/agent-session-row "lost-1")
            (magit-insert-heading "Stopped row\n")))))
    (goto-char (point-min))
    (search-forward "Stopped row")
    (beginning-of-line)))

(ert-deftest rsr/folders-F-on-a-stopped-row-moves-it ()
  "`F' on a lone not-running row moves its member and ends the emptied source."
  (rsr/folder-test-with-db
    (let* ((w1 (rsr/agent-workspace--create "First"))
           (w2 (rsr/agent-workspace--create "Second"))
           (dashboard (generate-new-buffer " *stopped-f-dash*"))
           (rsr/agent-sessions (make-hash-table :test 'equal))
           (rsr/agent-keel--lost (list (list :id "lost-1" :owner-id "own-s"))))
      (unwind-protect
          (progn
            (rsr/agent-workspace--member-set (rsr/agent-keel--owner-key "own-s") w1)
            (rsr/folder-test--stopped-row-dashboard dashboard w1)
            (with-current-buffer dashboard
              (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "Second"))
                        ((symbol-function 'rsr/agent-sessions--refresh-all) #'ignore))
                (rsr/agent-sessions-folder-action)))
            (should (equal (list :key (rsr/agent-keel--owner-key "own-s")
                                 :workspace-id w2 :folder-id nil)
                           (rsr/agent-workspace--member (rsr/agent-keel--owner-key "own-s"))))
            (should (plist-get (rsr/agent-workspace--get w1) :ended-at)))
        (kill-buffer dashboard)))))

(ert-deftest rsr/agent-sessions-y-on-a-stopped-row-says-it-is-not-running ()
  "`y' on a not-running row with an inbox item refuses and leaves the item."
  (rsr/folder-test-with-db
    (let* ((w (rsr/agent-workspace--create "First"))
           (key (rsr/agent-keel--owner-key "own-s"))
           (owner (rsr/agent-attachments--owner 'session key))
           (dashboard (generate-new-buffer " *stopped-y-dash*"))
           (rsr/agent-sessions (make-hash-table :test 'equal))
           (rsr/agent-keel--lost (list (list :id "lost-1" :owner-id "own-s"))))
      (unwind-protect
          (progn
            (rsr/agent-workspace--member-set key w)
            (rsr/agent-attachments--attach owner 'file "file:/tmp/stopped-y" "Findings" 'inbox)
            (rsr/folder-test--stopped-row-dashboard dashboard w)
            (with-current-buffer dashboard
              (cl-letf (((symbol-function 'rsr/agent-sessions--live-entries) #'ignore))
                (let ((err (should-error (rsr/agent-sessions-bring-in) :type 'user-error)))
                  (should (string-match-p "not running" (cadr err))))))
            (should (= 1 (length (rsr/agent-attachments--rows (list owner) nil 'inbox)))))
        (kill-buffer dashboard)))))

(ert-deftest rsr/agent-sessions-W-toggles-the-working-view ()
  "`W' adds and removes the workspace at point from the working view."
  (rsr/folder-test-with-db
    (let* ((w (rsr/agent-workspace--create "Focus"))
           (dashboard (generate-new-buffer " *w-dash*")))
      (unwind-protect
          (with-current-buffer dashboard
            (rsr/agent-sessions-mode)
            (cl-letf (((symbol-function 'rsr/agent-sessions--live-entries) #'ignore))
              (rsr/agent-sessions--refresh)
              (goto-char (point-min))
              (rsr/agent-sessions-toggle-working-view)
              (should (memq w (rsr/agent-workspace--working-view)))
              (should (string-match-p "\\[view\\]" (buffer-string)))
              (rsr/agent-sessions-toggle-working-view)
              (should-not (memq w (rsr/agent-workspace--working-view)))
              (should-not (string-match-p "\\[view\\]" (buffer-string)))))
        (kill-buffer dashboard)))))

(ert-deftest rsr/agent-sessions-RET-on-a-workspace-switches ()
  "`RET' on a workspace heading switches to that workspace."
  (rsr/folder-test-with-db
    (let* ((w1 (rsr/agent-workspace--create "One"))
           (w2 (rsr/agent-workspace--create "Two"))
           (dashboard (generate-new-buffer " *ret-ws-dash*"))
           switched)
      (unwind-protect
          (progn
            (rsr/agent-workspace--set-current w1)
            (with-current-buffer dashboard
              (rsr/agent-sessions-mode)
              (let ((inhibit-read-only t))
                (magit-insert-section (rsr/agent-sessions-root)
                  (magit-insert-section (rsr/agent-session-workspace
                                         (list :id w2 :name "Two"))
                    (magit-insert-heading "Two\n"))))
              (goto-char (point-min))
              (cl-letf (((symbol-function 'rsr/agent-workspace--switch-to)
                         (lambda (id) (setq switched id))))
                (rsr/agent-sessions-jump))
              (should (eql w2 switched))))
        (kill-buffer dashboard)))))

(ert-deftest rsr/folders-move-picker-annotates-counts ()
  "The move picker's annotations still read the counts once it has returned."
  (rsr/folder-test-with-db
    (let* ((root (make-temp-file "repo-folder-move-" t))
           (terminal (generate-new-buffer " *folder-move-terminal*"))
           (dashboard (generate-new-buffer " *folder-move-dash*"))
           (rsr/agent-sessions (make-hash-table :test 'equal))
           (session (list :buffer terminal :repo-root root :worktree-path root
                          :agent-session-id "live"))
           (entries (list (list :id "live" :title "Working" :session session)))
           annotations)
      (unwind-protect
          (let* ((repo (rsr/agent-sessions--canonical-path root))
                 (ws (rsr/agent-workspace--for-home repo))
                 (ws-name (plist-get (rsr/agent-workspace--get ws) :name))
                 (busy (rsr/agent-sessions--folder-create "Busy" ws)))
            (rsr/agent-sessions--folder-create "Stale" ws)
            (rsr/agent-sessions--folder-set session (plist-get busy :id))
            (puthash "live" session rsr/agent-sessions)
            (with-current-buffer dashboard
              (rsr/agent-sessions-mode)
              (let ((inhibit-read-only t))
                (magit-insert-section (rsr/agent-sessions-root)
                  (magit-insert-section (rsr/agent-session-row "live")
                    (magit-insert-heading "Working\n"))))
              (goto-char (point-min))
              (cl-letf (((symbol-function 'rsr/agent-sessions--live-entries)
                         (lambda () entries))
                        ((symbol-function 'rsr/agent-sessions--refresh-if-visible) #'ignore)
                        ((symbol-function 'completing-read)
                         (lambda (_prompt collection &rest _)
                           (let* ((props (if (functionp collection)
                                             (funcall collection "" nil 'metadata)
                                           completion-extra-properties))
                                  (annotate (or (cdr (assq 'annotation-function (cdr props)))
                                                (plist-get completion-extra-properties
                                                           :annotation-function)))
                                  (candidates (all-completions "" collection)))
                             (setq annotations
                                   (mapcar (lambda (c)
                                             (cons c (when-let ((a (and annotate (funcall annotate c))))
                                                       (substring-no-properties a))))
                                           candidates)))
                           (format "%s / Busy" ws-name))))
                (rsr/agent-sessions-folder-action)))
            (should (equal "  1 session"
                           (alist-get (format "%s / Busy" ws-name) annotations nil nil #'equal)))
            (should (equal "  empty"
                           (alist-get (format "%s / Stale" ws-name) annotations nil nil #'equal))))
        (mapc #'kill-buffer (list terminal dashboard))
        (delete-directory root t)))))
