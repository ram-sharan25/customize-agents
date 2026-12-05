;;; agent-jump-test.el --- Tests for the workspace jump  -*- lexical-binding: t; -*-

(require 'ert)
(require 'agent-sessions)
(require 'agent-workflow)
(require 'agent-jump)
(require 'org-id)

(defvar projectile-known-projects)
(defvar magit-repository-directories)

(defvar rsr/agent-jump-test--clock 0
  "The `shared_at' of the last registration a test made.")

(defmacro rsr/agent-jump-test--with-db (&rest body)
  "Run BODY with an isolated database and empty dashboard caches.
Afterwards the database must hold the same tables, the current schema version
and the `attachments' columns it started with: the jump adds no migration."
  (declare (indent 0) (debug t))
  `(let* ((db-file (make-temp-file "agent-jump-test-"))
          (rsr/agent-sessions-db-file db-file)
          (rsr/agent-sessions--db nil)
          (rsr/agent-workspace-current nil)
          (rsr/agent-workspace--current-name nil)
          (rsr/agent-sessions--shared-links nil)
          (rsr/agent-sessions--registered-folders nil)
          (rsr/agent-sessions--folders-loaded-p nil)
          (rsr/agent-sessions--folders nil)
          (rsr/agent-sessions--folder-assignments nil)
          (rsr/agent-sessions--workspace-assignments nil)
          (rsr/agent-sessions--order nil)
          (rsr/agent-sessions--notes nil)
          (rsr/agent-sessions--states nil)
          (rsr/agent-sessions--shared-files nil)
          (rsr/agent-sessions-icons nil)
          (rsr/agent-jump--registered nil)
          (org-id-locations-file (make-temp-file "agent-jump-ids-" nil ".el"))
          (org-id-locations nil))
     (unwind-protect
         (let* ((db (rsr/agent-sessions--db))
                (tables (sqlite-select db "SELECT name FROM sqlite_master WHERE type='table'"))
                (columns (sqlite-select db "PRAGMA table_info(attachments)")))
           ,@body
           (let ((db (rsr/agent-sessions--db)))
             (should (equal tables
                            (sqlite-select db "SELECT name FROM sqlite_master WHERE type='table'")))
             (should (equal (number-to-string rsr/agent-sessions--schema-version)
                            (caar (sqlite-select
                                   db "SELECT value FROM meta WHERE key = 'schema_version'"))))
             (should (equal columns (sqlite-select db "PRAGMA table_info(attachments)")))))
       (when (sqlitep rsr/agent-sessions--db)
         (sqlite-close rsr/agent-sessions--db))
       (dolist (path (list db-file (concat db-file "-wal") (concat db-file "-shm")
                           org-id-locations-file))
         (when (file-exists-p path) (delete-file path))))))

(defmacro rsr/agent-jump-test--with-session (id session &rest body)
  "Run BODY with SESSION live under terminal ID, its buffer naming ID."
  (declare (indent 2) (debug t))
  `(let ((id ,id) (session ,session))
     (puthash id (plist-get session :buffer) rsr/agent-session-id->buffer)
     (puthash id session rsr/agent-sessions)
     (with-current-buffer (plist-get session :buffer)
       (setq-local rsr/agent-session-id id))
     (unwind-protect (progn ,@body)
       (remhash id rsr/agent-session-id->buffer)
       (remhash id rsr/agent-sessions))))

(defun rsr/agent-jump-test--checkout (dir)
  "Make DIR a main checkout, as `rsr/agent-sessions--checkout' reads one."
  (make-directory (expand-file-name ".git" dir) t)
  (write-region "" nil (expand-file-name ".git/config" dir))
  (rsr/agent-jump--dir dir))

(defun rsr/agent-jump-test--worktree (dir main)
  "Make DIR a linked worktree of the main checkout MAIN."
  (make-directory dir t)
  (write-region (format "gitdir: %s.git/worktrees/x\n" (file-name-as-directory main))
                nil (expand-file-name ".git" dir))
  (rsr/agent-jump--dir dir))

(defun rsr/agent-jump-test--seed (owner-kind owner-key kind target &optional label time)
  "Store attachment TARGET of KIND on OWNER-KIND OWNER-KEY, attached at TIME.
Written as the store keeps it, in a workspace of its own; the jump reads rows
by owner."
  (let ((db (rsr/agent-sessions--db))
        (time (or time (rsr/agent-sessions--now))))
    (sqlite-execute db "INSERT INTO attachments (owner_kind, owner_key, workspace_id, kind,
                                                 target, label, attached_at, updated_at)
                        VALUES (?, ?, 0, ?, ?, ?, ?, ?)"
                    (list owner-kind owner-key kind
                          (rsr/agent-sessions--canonical-target target) label time time))
    (rsr/agent-attachments--changed)))

(defun rsr/agent-jump-test--register (key kind path)
  "Record that session KEY registered PATH as KIND, newer than the last.
A registration is a plan or code folder attachment of the session."
  (let ((dir (file-name-as-directory path)))
    (rsr/agent-jump-test--seed
     "session" key
     (if (equal kind "plans") "plan"
       (symbol-name (or (rsr/agent-sessions--checkout-kind dir) 'file)))
     (concat "file:" dir) nil (cl-incf rsr/agent-jump-test--clock))))

(defun rsr/agent-jump-test--place-in (dir)
  "The place of a plain buffer whose `default-directory' is DIR."
  (with-temp-buffer
    (setq default-directory dir)
    (rsr/agent-jump--place)))

(defmacro rsr/agent-jump-test--with-dirs (names &rest body)
  "Bind each of NAMES to a fresh temporary directory around BODY."
  (declare (indent 1) (debug t))
  `(let ,(mapcar (lambda (name)
                   `(,name (file-name-as-directory
                            (file-truename (make-temp-file ,(format "jump-%s-" name) t)))))
                 names)
     (unwind-protect (progn ,@body)
       (dolist (dir (list ,@names)) (delete-directory dir t)))))

;;;; The place

(ert-deftest rsr/agent-jump-place-in-a-checkout-and-its-worktree ()
  (rsr/agent-jump-test--with-db
    (rsr/agent-jump-test--with-dirs (main wt)
      (let ((main (rsr/agent-jump-test--checkout main)))
        (rsr/agent-jump-test--worktree wt main)
        (make-directory (expand-file-name "sub" main))
        (should (equal (list main)
                       (plist-get (rsr/agent-jump-test--place-in
                                   (expand-file-name "sub/" main))
                                  :workspaces)))
        (should (equal (list main)
                       (plist-get (rsr/agent-jump-test--place-in wt) :workspaces)))))))

(ert-deftest rsr/agent-jump-place-outside-git-is-nowhere ()
  (rsr/agent-jump-test--with-db
    (rsr/agent-jump-test--with-dirs (dir)
      (should-not (rsr/agent-jump-test--place-in dir)))))

(ert-deftest rsr/agent-jump-place-of-a-registered-plans-folder ()
  (rsr/agent-jump-test--with-db
    (rsr/agent-jump-test--with-dirs (plans main)
      (let ((main (rsr/agent-jump-test--checkout main))
            (plans (rsr/agent-jump--dir plans)))
        (rsr/agent-jump-test--register "s1" "plans" plans)
        (rsr/agent-jump-test--register "s1" "code" main)
        (make-directory (expand-file-name "artifacts" plans))
        (dolist (dir (list (expand-file-name "artifacts/" plans) plans))
          (let ((place (rsr/agent-jump-test--place-in dir)))
            (should (equal '("s1") (plist-get place :sessions)))
            (should (equal (list main) (plist-get place :workspaces)))))))))

(ert-deftest rsr/agent-jump-registrations-match-the-checkout-root-exactly ()
  (rsr/agent-jump-test--with-db
    (rsr/agent-jump-test--with-dirs (main wt)
      (let* ((main (rsr/agent-jump-test--checkout main))
             (wt (rsr/agent-jump-test--worktree wt main)))
        (rsr/agent-jump-test--register "s1" "code" main)
        (let ((place (rsr/agent-jump-test--place-in wt)))
          (should-not (plist-get place :sessions))
          (should (equal (list main) (plist-get place :workspaces))))
        (rsr/agent-jump-test--register "s2" "code" wt)
        (should (equal '("s1") (plist-get (rsr/agent-jump-test--place-in main)
                                          :sessions)))))))

(ert-deftest rsr/agent-jump-place-of-a-remote-directory-is-nowhere ()
  (rsr/agent-jump-test--with-db
    (let ((fail (lambda (&rest _) (ert-fail "file test on a remote path"))))
      (with-temp-buffer
        (setq default-directory "/ssh:host:/tmp/")
        (cl-letf (((symbol-function 'locate-dominating-file) fail)
                  ((symbol-function 'file-exists-p) fail)
                  ((symbol-function 'file-truename) fail))
          (should-not (rsr/agent-jump--place))
          (should (equal "/ssh:host:/tmp/x.txt"
                         (rsr/agent-jump--identity "file:/ssh:host:/tmp/x.txt"))))))))

(ert-deftest rsr/agent-jump-place-in-a-terminal ()
  (rsr/agent-jump-test--with-db
    (rsr/agent-jump-test--with-dirs (main plans)
      (let* ((main (rsr/agent-jump-test--checkout main))
             (plans (rsr/agent-jump--dir plans))
             (buf (generate-new-buffer " *jump-terminal*")))
        (unwind-protect
            (progn
              (with-current-buffer buf (setq default-directory main))
              (rsr/agent-jump-test--with-session "t1"
                  (list :buffer buf :agent-session-id "sid1"
                        :repo-root main :worktree-path main)
                (let ((folder (rsr/agent-sessions--folder-create "Task" (rsr/agent-workspace--for-home main))))
                  (rsr/agent-sessions--folder-set session (plist-get folder :id))
                  (with-current-buffer buf
                    (let ((place (rsr/agent-jump--place)))
                      (should (equal '("sid1" "t1") (plist-get place :self)))
                      (should (equal '("sid1" "t1") (plist-get place :sessions)))
                      (should (equal (list (plist-get folder :id))
                                     (plist-get place :folders)))
                      (should (equal (list main) (plist-get place :workspaces)))))))
              ;; Its own directory is a registered Plans folder, not a checkout.
              (rsr/agent-jump-test--register "s9" "plans" plans)
              (rsr/agent-jump-test--register "s9" "code" main)
              (with-current-buffer buf (setq default-directory plans))
              (rsr/agent-jump-test--with-session "t1"
                  (list :buffer buf :agent-session-id "sid1"
                        :repo-root main :worktree-path nil)
                (with-current-buffer buf
                  (let ((place (rsr/agent-jump--place)))
                    (should (equal (list main) (plist-get place :workspaces)))
                    (should (equal '("sid1" "t1") (plist-get place :sessions)))))))
          (kill-buffer buf))))))

(defun rsr/agent-jump-test--goto (type &optional value)
  "Move point to the first section of TYPE (with VALUE when given)."
  (let (found)
    (cl-labels ((walk (section)
                  (unless found
                    (when (and (eq (oref section type) type)
                               (or (null value) (equal value (oref section value))))
                      (setq found section))
                    (mapc #'walk (oref section children)))))
      (walk magit-root-section))
    (should found)
    (goto-char (oref found start))))

(ert-deftest rsr/agent-jump-place-on-the-dashboard ()
  (rsr/agent-jump-test--with-db
    (rsr/agent-jump-test--with-dirs (main plain)
      (let* ((main (rsr/agent-jump-test--checkout main))
             (plain (rsr/agent-jump--dir plain))
             (terminal (generate-new-buffer " *jump-terminal*"))
             (dashboard (generate-new-buffer " *jump-dashboard*"))
             (session (list :buffer terminal :agent-session-id "sid1"
                            :agent-type "codex" :status 'stopped
                            :repo "sample-repo" :repo-root main
                            :worktree-path main))
             entries)
        (unwind-protect
            (rsr/agent-jump-test--with-session "t1" session
              (let ((folder (rsr/agent-sessions--folder-create "Task" (rsr/agent-workspace--for-home main))))
                (rsr/agent-sessions--folder-set session (plist-get folder :id))
                (setq entries (list (list :id "t1" :session session :title "Task")))
                (with-current-buffer dashboard
                  (rsr/agent-sessions-mode)
                  (cl-letf (((symbol-function 'rsr/agent-sessions--live-entries)
                             (lambda () entries)))
                    (rsr/agent-sessions--refresh)
                    (rsr/agent-jump-test--goto 'rsr/agent-session-workspace)
                    (let ((place (rsr/agent-jump--place)))
                      (should (equal (list main) (plist-get place :workspaces)))
                      (should-not (plist-get place :folders))
                      (should-not (plist-get place :sessions)))
                    (rsr/agent-jump-test--goto 'rsr/agent-session-folder
                                               (plist-get folder :id))
                    (let ((place (rsr/agent-jump--place)))
                      (should (equal (list (plist-get folder :id))
                                     (plist-get place :folders)))
                      (should (equal (list main) (plist-get place :workspaces)))
                      (should-not (plist-get place :sessions)))
                    (rsr/agent-jump-test--goto 'rsr/agent-session-row)
                    (let ((place (rsr/agent-jump--place)))
                      (should (equal '("sid1" "t1") (plist-get place :sessions)))
                      (should (equal (list (plist-get folder :id))
                                     (plist-get place :folders)))
                      (should (equal (list main) (plist-get place :workspaces))))
                    ;; A repository heading that is no checkout has no workspace.
                    (let ((other (list :buffer terminal :agent-session-id "sid2"
                                       :agent-type "codex" :status 'stopped
                                       :repo "plain" :repo-root plain
                                       :worktree-path plain)))
                      (rsr/agent-jump-test--with-session "t2" other
                        (let ((folder (rsr/agent-sessions--folder-create "Other" (rsr/agent-workspace--for-home plain))))
                          (rsr/agent-sessions--folder-set other (plist-get folder :id))
                          (setq entries (list (list :id "t2" :session other
                                                    :title "Other")))
                          (rsr/agent-sessions--refresh)
                          (rsr/agent-jump-test--goto 'rsr/agent-session-workspace)
                          (should-not (plist-get (rsr/agent-jump--place) :workspaces))
                          (rsr/agent-jump-test--goto 'rsr/agent-session-folder
                                                     (plist-get folder :id))
                          (should-not (plist-get (rsr/agent-jump--place)
                                                 :workspaces)))))
                    (dolist (w (rsr/agent-workspace--live))
                      (rsr/agent-workspace--end (plist-get w :id)))
                    (setq entries nil)
                    (rsr/agent-sessions--refresh)
                    (goto-char (point-min))
                    (should (looking-at-p "No active sessions"))
                    (should-not (rsr/agent-jump--place))))))
          (mapc #'kill-buffer (list terminal dashboard)))))))

(ert-deftest rsr/agent-jump-place-on-a-not-running-row ()
  (rsr/agent-jump-test--with-db
    (rsr/agent-jump-test--with-dirs (main)
      (let* ((main (rsr/agent-jump-test--checkout main))
             (ws (rsr/agent-workspace--for-home main))
             (rsr/agent-keel--lost
              (list (list :id "t7" :agent-sid "sid7" :cwd main :group "g"
                          :kind 'agent :title "Lost")))
             (dashboard (generate-new-buffer " *jump-dashboard*")))
        (rsr/agent-workspace--member-set "sid7" ws)
        (unwind-protect
            (with-current-buffer dashboard
              (rsr/agent-sessions-mode)
              (cl-letf (((symbol-function 'rsr/agent-sessions--live-entries)
                         #'rsr/agent-keel-lost-entries))
                (rsr/agent-sessions--refresh)
                (rsr/agent-jump-test--goto 'rsr/agent-session-row "t7")
                (let ((place (rsr/agent-jump--place)))
                  (should (equal '("sid7") (plist-get place :sessions)))
                  (should (equal (list main) (plist-get place :workspaces))))))
          (kill-buffer dashboard))))))

;;;; Links and kinds

(ert-deftest rsr/agent-jump-kind-rules ()
  (dolist (case `(("agent-session:claude::x::/tmp/" . "agent")
                  (,(concat "file:" rsr/agent-workflow-plans-directory "x/") . "plan")
                  (,(concat "file:" rsr/agent-jump-brain-directory "Areas/Craft/thing.org") . "agenda")
                  (,(concat "file:" rsr/agent-jump-brain-directory "Areas/Craft/Craft.org") . "note")
                  (,(concat "file:" rsr/agent-jump-brain-directory "Resources/x.org") . "note")
                  ("orgit-rev:/x/::abc" . "code")
                  ("https://flask.palletsprojects.com/" . "other")
                  ("man:ls" . "other")))
    (should (equal (cdr case) (rsr/agent-jump--kind-of (car case)))))
  (rsr/agent-jump-test--with-dirs (c)
    (rsr/agent-jump-test--checkout c)
    (write-region "" nil (expand-file-name "a.el" c))
    (should (equal "code" (rsr/agent-jump--kind-of
                           (concat "file:" (expand-file-name "a.el" c))))))
  (let* ((file (make-temp-file "jump-" nil ".org" "* TODO One\n* Two\n"))
         (buf (find-file-noselect file)))
    (unwind-protect
        (with-current-buffer buf
          (goto-char (point-min))
          (should (equal "agenda" (rsr/agent-jump--kind-of
                                   (concat "file:" file "::*One"))))
          (should (equal "agenda" (rsr/agent-jump--kind-of "id:ABC")))
          (forward-line 1)
          (should (equal "note" (rsr/agent-jump--kind-of
                                 (concat "file:" file "::*Two")))))
      (kill-buffer buf)
      (delete-file file))))

(ert-deftest rsr/agent-jump-normalises-file-links ()
  (should (equal (concat "file:" (expand-file-name "~/x/b.el"))
                 (rsr/agent-jump--normalise "file:~/x/b.el::1)")))
  (dolist (link '("file:/tmp/a.org::*Head" "file:/tmp/a.org::#id" "id:ABC" "https://x/"))
    (should (equal link (rsr/agent-jump--normalise link))))
  (rsr/agent-jump-test--with-dirs (d)
    (should (equal (concat "file:" d)
                   (rsr/agent-jump--normalise (concat "file:" (directory-file-name d)))))
    (should (equal (rsr/agent-jump--dir d)
                   (rsr/agent-jump--identity (concat "file:" d)))))
  (should (equal (rsr/agent-jump--identity "agent-session:claude::sid1::/a/")
                 (rsr/agent-jump--identity "agent-session:claude::sid1::/b/")))
  (should (equal '("file:/a.org::*H" . "desc")
                 (rsr/agent-jump--split-stored "[[file:/a.org::*H][desc]]")))
  (should (equal '("id:ABC") (rsr/agent-jump--split-stored "[[id:ABC]]")))
  (should (equal '("https://x/") (rsr/agent-jump--split-stored "https://x/"))))

;;;; Rows

(ert-deftest rsr/agent-jump-rows-insert-once-and-skip-the-dashboards ()
  (rsr/agent-jump-test--with-db
    (let ((w "/w/"))
      (setq rsr/agent-sessions--shared-links (make-hash-table :test #'equal))
      (should (rsr/agent-jump--attach "workspace" w "plan" "file:/p/" nil))
      (should-not rsr/agent-sessions--shared-links)
      (should-not (rsr/agent-jump--attach "workspace" w "plan" "file:/p/" nil))
      (should (equal '((1)) (sqlite-select (rsr/agent-sessions--db)
                                           "SELECT count(*) FROM attachments")))
      (let ((rows (rsr/agent-jump--rows "workspace" (list w))))
        (should (= 1 (length rows)))
        (should (equal "plan" (plist-get (car rows) :kind)))
        (should (equal "file:/p/" (plist-get (car rows) :link)))
        (should (eq 'attachment (plist-get (car rows) :source))))
      (rsr/agent-jump-test--seed "session" "x" "pr" "https://pr/" nil 1)
      (should-not (rsr/agent-jump--rows "session" '("x")))
      (rsr/agent-jump--update "workspace" w "file:/p/" 'visited_at 42)
      (should (= 42 (plist-get (car (rsr/agent-jump--rows "workspace" (list w))) :time)))
      (rsr/agent-jump--update "workspace" w "file:/p/" 'label "L")
      (let ((row (car (rsr/agent-jump--rows "workspace" (list w)))))
        (should (equal "L" (plist-get row :label)))
        (should (= 42 (plist-get row :time))))
      (should-error (rsr/agent-jump--update "workspace" w "file:/p/" 'kind "note"))
      (rsr/agent-jump--remove "workspace" w "file:/p/")
      (should-not (rsr/agent-jump--rows "workspace" (list w))))))

;;;; Levels

;; A live session's folder is set with `rsr/agent-sessions--folder-set'; a
;; closed one's with SQL, dropping the folder cache, which loads once.

(defmacro rsr/agent-jump-test--without-processes (&rest body)
  "Run BODY with every way to start a process stubbed, and assert none ran."
  (declare (indent 0) (debug t))
  `(let* (ran
          (stub (lambda (&rest args) (push args ran) nil)))
     (cl-letf (((symbol-function 'call-process) stub)
               ((symbol-function 'call-process-region) stub)
               ((symbol-function 'process-file) stub)
               ((symbol-function 'make-process) stub))
       ,@body)
     (should (null ran))))

(defmacro rsr/agent-jump-test--with-live (main specs &rest body)
  "Run BODY with a live session in MAIN for each (TID SID STATUS) of SPECS.
`entries' holds their dashboard entries, the live list in BODY."
  (declare (indent 2) (debug t))
  `(let ((entries
          (mapcar (lambda (spec)
                    (let ((buf (generate-new-buffer " *jump-live*"))
                          (session (list :agent-session-id (nth 1 spec)
                                         :agent-type "claude" :status (nth 2 spec)
                                         :repo-root ,main :worktree-path ,main)))
                      (with-current-buffer buf
                        (setq default-directory ,main)
                        (setq-local rsr/agent-session-id (car spec)))
                      (setq session (plist-put session :buffer buf))
                      (puthash (car spec) buf rsr/agent-session-id->buffer)
                      (puthash (car spec) session rsr/agent-sessions)
                      (list :id (car spec) :session session :title "T")))
                  ,specs)))
     (unwind-protect
         (cl-letf (((symbol-function 'rsr/agent-sessions--live-entries)
                    (lambda () entries)))
           ,@body)
       (dolist (entry entries)
         (remhash (plist-get entry :id) rsr/agent-sessions)
         (remhash (plist-get entry :id) rsr/agent-session-id->buffer)
         (kill-buffer (plist-get (plist-get entry :session) :buffer))))))

(defun rsr/agent-jump-test--closed (sid main folder-id)
  "Record a closed session SID in MAIN, in folder FOLDER-ID.
Its row stays a member of the folder until it is removed."
  (let ((db (rsr/agent-sessions--db)))
    (sqlite-execute db "INSERT INTO sessions (emacs_sid, agent_type, agent_sid, worktree,
                                              repo, opened_at, closed_at)
                        VALUES ('e', 'claude', ?, ?, ?, 1, 1)"
                    (list sid main main))
    (rsr/agent-workspace--member-set
     sid (plist-get (rsr/agent-sessions--folder folder-id) :workspace-id) folder-id)
    (setq rsr/agent-sessions--folders-loaded-p nil)))

(defun rsr/agent-jump-test--attach (owner-kind key kind link &optional time)
  "Attach LINK as KIND to OWNER-KIND KEY, shared at TIME (by default now)."
  (rsr/agent-jump--attach owner-kind key kind link nil)
  (when time
    (sqlite-execute (rsr/agent-sessions--db)
                    "UPDATE attachments SET attached_at = ? WHERE target = ?"
                    (list time (rsr/agent-sessions--canonical-target link)))))

(defun rsr/agent-jump-test--candidates (place kind &optional all)
  "The candidates of PLACE's levels of KIND, groups flattened."
  (apply #'append (mapcar #'cdr (rsr/agent-jump--levels place kind all))))

(defun rsr/agent-jump-test--links (place kind &optional all)
  "The links of PLACE's levels of KIND, groups flattened."
  (mapcar (lambda (c) (plist-get c :link))
          (rsr/agent-jump-test--candidates place kind all)))

(ert-deftest rsr/agent-jump-the-dashboards-list-runs-no-process-when-warm ()
  (rsr/agent-jump-test--with-dirs (main)
    (let ((buf (generate-new-buffer " *jump-terminal*")))
      (unwind-protect
          (progn
            (with-current-buffer buf
              (setq default-directory main)
              (setq-local rsr/agent-session-id "t1")
              (setq-local rsr/agent-sessions--repo-info-cache
                          (cons default-directory
                                (list :repo "m" :repo-root main :worktree "m"
                                      :worktree-name "m" :branch "main"
                                      :worktree-path main))))
            (puthash "t1" buf rsr/agent-session-id->buffer)
            (rsr/agent-jump-test--without-processes
              (should (equal (list buf)
                             (mapcar (lambda (e) (plist-get (plist-get e :session) :buffer))
                                     (rsr/agent-sessions--live-entries))))))
        (remhash "t1" rsr/agent-session-id->buffer)
        (kill-buffer buf)))))

(ert-deftest rsr/agent-jump-nearest-level-wins ()
  (rsr/agent-jump-test--with-db
    (rsr/agent-jump-test--with-dirs (w)
      (let* ((w (rsr/agent-jump-test--checkout w))
             (f (plist-get (rsr/agent-sessions--folder-create "F" (rsr/agent-workspace--for-home w)) :id))
             (at-s (list :self '("s1") :sessions '("s1") :folders (list f)
                         :workspaces (list w)))
             (at-f (list :folders (list f) :workspaces (list w)))
             (at-w (list :workspaces (list w))))
        (rsr/agent-jump-test--attach "workspace" w "plan" "file:/P1/" 200)
        (rsr/agent-jump-test--attach "folder" (number-to-string f) "plan" "file:/P2/" 100)
        (rsr/agent-jump-test--closed "s1" w f)
        (should (equal '("file:/P2/") (rsr/agent-jump-test--links at-s "plan")))
        (should (equal '("file:/P2/") (rsr/agent-jump-test--links at-f "plan")))
        (should (equal '("file:/P1/" "file:/P2/") (rsr/agent-jump-test--links at-w "plan")))
        (rsr/agent-jump-test--attach "session" "s1" "plan" "file:/P3/")
        (should (equal '("file:/P3/") (rsr/agent-jump-test--links at-s "plan")))
        (let ((names (mapcar #'car (rsr/agent-jump--levels at-s "plan" t))))
          (should (equal '("session" "folder F") (butlast names)))
          (should (string-prefix-p "workspace " (nth 2 names))))
        (should (equal '("file:/P3/" "file:/P2/" "file:/P1/")
                       (rsr/agent-jump-test--links at-s "plan" t)))
        (rsr/agent-jump-test--attach "workspace" w "view" "https://view/")
        (should (member "https://view/" (rsr/agent-jump-test--links at-w "other")))
        (should (member "https://view/" (rsr/agent-jump-test--links at-w nil)))
        (should-not (member "https://view/" (rsr/agent-jump-test--links at-w "plan")))))))

(ert-deftest rsr/agent-jump-order-is-last-visited-then-registered ()
  (rsr/agent-jump-test--with-db
    (rsr/agent-jump-test--with-dirs (w r)
      (let* ((w (rsr/agent-jump-test--checkout w))
             (r (rsr/agent-jump--dir r))
             (at-w (list :workspaces (list w))))
        (rsr/agent-jump-test--attach "workspace" w "plan" "file:/A/" 10)
        (rsr/agent-jump-test--attach "workspace" w "plan" "file:/B/" 20)
        (rsr/agent-jump--update "workspace" w "file:/B/" 'visited_at 30)
        (should (equal '("file:/B/" "file:/A/") (rsr/agent-jump-test--links at-w "plan")))
        (rsr/agent-jump--update "workspace" w "file:/A/" 'visited_at 40)
        (should (equal '("file:/A/" "file:/B/") (rsr/agent-jump-test--links at-w "plan")))
        (rsr/agent-jump-test--register "s1" "code" w)
        (rsr/agent-jump-test--register "s1" "plans" r)
        (should (equal (list "file:/A/" "file:/B/" (concat "file:" r))
                       (rsr/agent-jump-test--links at-w "plan")))))))

(ert-deftest rsr/agent-jump-several-registrants-are-taken-together ()
  (rsr/agent-jump-test--with-db
    (rsr/agent-jump-test--with-dirs (w r1 r2)
      (let ((w (rsr/agent-jump-test--checkout w))
            (r1 (rsr/agent-jump--dir r1))
            (r2 (rsr/agent-jump--dir r2)))
        (rsr/agent-jump-test--closed
         "s1" w (plist-get (rsr/agent-sessions--folder-create "F1" (rsr/agent-workspace--for-home w)) :id))
        (rsr/agent-jump-test--closed
         "s2" w (plist-get (rsr/agent-sessions--folder-create "F2" (rsr/agent-workspace--for-home w)) :id))
        (rsr/agent-jump-test--register "s1" "code" w)
        (rsr/agent-jump-test--register "s1" "plans" r1)
        (rsr/agent-jump-test--register "s2" "code" w)
        (rsr/agent-jump-test--register "s2" "plans" r2)
        (let ((place (rsr/agent-jump-test--place-in w)))
          (should (equal '("s2" "s1") (plist-get place :sessions)))
          (should (equal (list (concat "file:" r2) (concat "file:" r1))
                         (rsr/agent-jump-test--links place "plan"))))))))

(ert-deftest rsr/agent-jump-a-directory-lists-only-its-workspaces-code ()
  (rsr/agent-jump-test--with-db
    (rsr/agent-jump-test--with-dirs (w1 w2)
      (let ((w1 (rsr/agent-jump-test--checkout w1))
            (w2 (rsr/agent-jump-test--checkout w2))
            (buf (generate-new-buffer " *jump-terminal*")))
        (rsr/agent-jump-test--register "sid1" "code" w1)
        (rsr/agent-jump-test--register "sid1" "code" w2)
        (unwind-protect
            (progn
              (let ((place (rsr/agent-jump-test--place-in w1)))
                (dolist (all '(nil t))
                  (should (member (concat "file:" w1) (rsr/agent-jump-test--links place "code" all)))
                  (should-not (member (concat "file:" w2)
                                      (rsr/agent-jump-test--links place "code" all)))))
              (with-current-buffer buf (setq default-directory w1))
              (rsr/agent-jump-test--with-session "t1"
                  (list :buffer buf :agent-session-id "sid1" :repo-root w1 :worktree-path w1)
                (let ((links (rsr/agent-jump-test--links
                              (with-current-buffer buf (rsr/agent-jump--place)) "code")))
                  (should (member (concat "file:" w1) links))
                  (should (member (concat "file:" w2) links)))))
          (kill-buffer buf))))))

(ert-deftest rsr/agent-jump-agents-of-a-level ()
  (rsr/agent-jump-test--with-db
    (rsr/agent-jump-test--with-dirs (w)
      (let* ((w (rsr/agent-jump-test--checkout w))
             (f (plist-get (rsr/agent-sessions--folder-create "F" (rsr/agent-workspace--for-home w)) :id))
             (keys '("sid1" "t1"))
             (at-s1 (list :self keys :sessions keys :folders (list f))))
        (rsr/agent-jump-test--with-live w '(("t1" "sid1" running)
                                            ("t2" "sid2" needs-attention)
                                            ("t4" "sid4" stopped))
          (cl-flet ((buf (n) (plist-get (plist-get (nth n entries) :session) :buffer))
                    (agents (place) (rsr/agent-jump-test--candidates place "agent"))
                    (with-sid (sid cs) (seq-filter (lambda (c) (equal sid (rsr/agent-jump--identity
                                                                           (plist-get c :link))))
                                                   cs)))
            (dolist (entry entries)
              (rsr/agent-sessions--folder-set (plist-get entry :session) f))
            (rsr/agent-jump-test--closed "s3" w f)
            (with-current-buffer (buf 1)
              (setq-local rsr/agent-session--viewed-at (current-time)))
            (with-current-buffer (buf 2)
              (setq-local rsr/agent-session--viewed-at (time-subtract (current-time) 60)))
            (should (equal (list (list (buf 1) "waiting") (list (buf 2) "stopped"))
                           (mapcar (lambda (c) (list (plist-get c :buffer) (plist-get c :status)))
                                   (agents at-s1))))
            (should (equal '("running")
                           (mapcar (lambda (c) (plist-get c :status))
                                   (with-sid "sid1" (agents (list :folders (list f)))))))
            (rsr/agent-jump-test--attach "folder" (number-to-string f) "agent"
                                         (concat "agent-session:claude::s3::" w))
            (should (equal '("not running")
                           (mapcar (lambda (c) (plist-get c :status))
                                   (with-sid "s3" (agents at-s1)))))
            (should (= 1 (length (with-sid "sid2" (agents at-s1)))))
            (rsr/agent-jump-test--register "sid1" "code" w)
            (should (equal (list (buf 0))
                           (mapcar (lambda (c) (plist-get c :buffer))
                                   (agents (list :sessions keys :workspaces (list w))))))
            (rsr/agent-jump-test--attach "folder" (number-to-string f) "agent"
                                         "agent-session:claude::sid2::/elsewhere/")
            (should (= 1 (length (with-sid "sid2" (agents at-s1)))))))))))

;; A shell is a live terminal with no session id: `t' lists it and `a' does not.
(ert-deftest rsr/agent-jump-terminals-are-not-agents ()
  (rsr/agent-jump-test--with-db
    (rsr/agent-jump-test--with-dirs (w)
      (let* ((w (rsr/agent-jump-test--checkout w))
             (f (plist-get (rsr/agent-sessions--folder-create "F" (rsr/agent-workspace--for-home w)) :id))
             (at-f (list :folders (list f))))
        (rsr/agent-jump-test--with-live w '(("t1" "sid1" running) ("t2" nil idle))
          (dolist (entry entries)
            (rsr/agent-sessions--folder-set (plist-get entry :session) f))
          (cl-flet ((bufs (kind) (mapcar (lambda (c) (plist-get c :buffer))
                                         (rsr/agent-jump-test--candidates at-f kind)))
                    (buf (n) (plist-get (plist-get (nth n entries) :session) :buffer)))
            (should (equal (list (buf 0)) (bufs "agent")))
            (should (equal (list (buf 1)) (bufs "terminal")))
            (should-not (plist-get (car (rsr/agent-jump-test--candidates at-f "terminal"))
                                   :status))
            (should (= 2 (length (bufs nil))))))))))

(ert-deftest rsr/agent-jump-code-lists-the-main-checkout-last ()
  (rsr/agent-jump-test--with-db
    (rsr/agent-jump-test--with-dirs (w r c)
      (let* ((w (rsr/agent-jump-test--checkout w))
             (r (rsr/agent-jump-test--worktree r w))
             (at-w (list :workspaces (list w))))
        (rsr/agent-jump-test--attach "workspace" w "code" (concat "file:" c))
        (rsr/agent-jump-test--register "s1" "code" r)
        (let ((code (rsr/agent-jump-test--candidates at-w "code")))
          (should (equal (mapcar (lambda (d) (concat "file:" d)) (list c r w))
                         (mapcar (lambda (x) (plist-get x :link)) code)))
          (should (eq 'main (plist-get (car (last code)) :source))))
        (should-not (member (concat "file:" w) (rsr/agent-jump-test--links at-w "plan")))))))

(ert-deftest rsr/agent-jump-dead-links-are-marked ()
  (rsr/agent-jump-test--with-db
    (let ((file (file-truename (make-temp-file "jump-" nil ".txt"))))
      (delete-file file)
      (rsr/agent-jump-test--attach "workspace" "/w/" "note" (concat "file:" file))
      (should (plist-get (car (rsr/agent-jump-test--candidates '(:workspaces ("/w/")) "note"))
                         :missing))
      (should (rsr/agent-jump--rows "workspace" '("/w/"))))))

(ert-deftest rsr/agent-jump-dashboard-links-are-not-listed ()
  (rsr/agent-jump-test--with-db
    (rsr/agent-jump-test--seed "session" "s1" "pr" "https://pr/" nil 1)
    (rsr/agent-jump-test--member "s1")
    (rsr/agent-jump-test--attach "session" "s1" "plan" "file:/p/")
    (should (equal '("file:/p/")
                   (rsr/agent-jump-test--links '(:self ("s1") :sessions ("s1")) nil)))
    (should (equal '((nil)) (sqlite-select (rsr/agent-sessions--db)
                                           "SELECT visited_at FROM attachments
                                             WHERE target = 'https://pr/'")))))

(ert-deftest rsr/agent-jump-listing-runs-no-process ()
  (rsr/agent-jump-test--with-db
    (rsr/agent-jump-test--with-dirs (w)
      (let* ((w (rsr/agent-jump-test--checkout w))
             (f (plist-get (rsr/agent-sessions--folder-create "F" (rsr/agent-workspace--for-home w)) :id)))
        (rsr/agent-jump-test--attach "workspace" w "plan" "file:/P1/")
        (rsr/agent-jump-test--closed "s1" w f)
        (rsr/agent-jump-test--register "sid1" "code" w)
        (rsr/agent-jump-test--with-live w '(("t1" "sid1" running) ("t2" "sid2" stopped))
          (dolist (entry entries)
            (rsr/agent-sessions--folder-set (plist-get entry :session) f))
          (rsr/agent-jump-test--without-processes
            (dolist (place (list (list :self '("s1") :sessions '("s1") :folders (list f)
                                       :workspaces (list w))
                                 (list :self '("sid1" "t1") :sessions '("sid1" "t1")
                                       :folders (list f))
                                 (rsr/agent-jump-test--place-in w)))
              (should (rsr/agent-jump--levels place nil t)))))))))

;;;; Opening

(defmacro rsr/agent-jump-test--in (dir &rest body)
  "Run BODY in a buffer whose `default-directory' is DIR, killing what it opened."
  (declare (indent 1) (debug t))
  `(let ((before (buffer-list)))
     (unwind-protect
         (with-temp-buffer
           (setq default-directory ,dir)
           ,@body)
       (dolist (buf (buffer-list))
         (unless (memq buf before) (kill-buffer buf))))))

(defun rsr/agent-jump-test--line (dir kind n)
  "The line of the Nth candidate of KIND a jump from DIR lists."
  (rsr/agent-jump--line
   (nth n (rsr/agent-jump-test--candidates (rsr/agent-jump-test--place-in dir) kind t))))

(defun rsr/agent-jump-test--visited (link)
  "The `visited_at' of LINK's row."
  (rsr/agent-sessions--attachment-time
   (caar (sqlite-select (rsr/agent-sessions--db)
                        "SELECT visited_at FROM attachments WHERE target = ?"
                        (list (rsr/agent-sessions--canonical-target link))))))

(ert-deftest rsr/agent-jump-one-opens-several-list ()
  (rsr/agent-jump-test--with-db
    (rsr/agent-jump-test--with-dirs (w)
      (let* ((w (rsr/agent-jump-test--checkout w))
             (a (concat "file:" (file-truename (make-temp-file "jump-" nil ".txt"))))
             (b (concat "file:" (file-truename (make-temp-file "jump-" nil ".txt"))))
             opened asked)
        (unwind-protect
            (cl-letf (((symbol-function 'org-link-open-from-string)
                       (lambda (link &rest _) (push link opened))))
              (rsr/agent-jump-test--attach "workspace" w "plan" a 10)
              (cl-letf (((symbol-function 'completing-read)
                         (lambda (&rest _) (ert-fail "asked with one match"))))
                (rsr/agent-jump-test--in w
                  (rsr/agent-jump "plan")
                  (rsr/agent-jump "plan" t)))
              (should (equal (list a a) opened))
              (rsr/agent-jump-test--attach "workspace" w "plan" b 20)
              (setq opened nil)
              (let ((second (nth 1 (rsr/agent-jump-test--candidates
                                    (rsr/agent-jump-test--place-in w) "plan"))))
                (cl-letf (((symbol-function 'completing-read)
                           (lambda (&rest _) (cl-incf asked) (rsr/agent-jump--line second))))
                  (setq asked 0)
                  (rsr/agent-jump-test--in w (rsr/agent-jump "plan")))
                (should (= 1 asked))
                (should (equal (list (plist-get second :link)) opened))))
          (dolist (link (list a b)) (delete-file (substring link 5))))))))

(ert-deftest rsr/agent-jump-opens-in-the-selected-window ()
  (rsr/agent-jump-test--with-db
    (rsr/agent-jump-test--with-dirs (w)
      (let* ((w (rsr/agent-jump-test--checkout w))
             (file (file-truename (make-temp-file "jump-" nil ".txt")))
             (other (file-truename (make-temp-file "jump-" nil ".txt"))))
        ;; Each jump starts from W: an opened file's buffer is in another directory.
        (cl-flet ((jump () (with-temp-buffer (setq default-directory w) (rsr/agent-jump "note"))))
          (unwind-protect
              (rsr/agent-jump-test--in w
                (rsr/agent-jump-test--attach "workspace" w "note" (concat "file:" file))
                (delete-other-windows)
                (let ((window (selected-window)))
                  (jump)
                  (should (eq window (selected-window)))
                  (should (equal file (buffer-file-name (window-buffer window))))
                  (delete-other-windows)
                  (other-window-prefix)
                  (jump)
                  (should-not (eq window (selected-window)))
                  (should (= 2 (length (window-list))))
                  (rsr/agent-jump-test--attach "workspace" w "note" (concat "file:" other))
                  (let ((line (rsr/agent-jump-test--line w "note" 0)))
                    (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) line)))
                      (select-window window)
                      (delete-other-windows)
                      (other-window-prefix)
                      (jump)
                      (should-not (eq window (selected-window)))
                      (should (= 2 (length (window-list))))))
                  (delete-other-windows)))
            (delete-file file)
            (delete-file other)))))))

(ert-deftest rsr/agent-jump-opens-code-in-magit-and-plans-in-dired ()
  (require 'magit)
  (rsr/agent-jump-test--with-db
    (rsr/agent-jump-test--with-dirs (g p)
      (let ((default-directory g))
        (call-process "git" nil nil nil "init" "-q" "-b" "main")
        (call-process "git" nil nil nil "-c" "user.name=t" "-c" "user.email=t@t"
                      "commit" "-q" "--allow-empty" "-m" "init"))
      (let* ((g (rsr/agent-jump--dir g))
             (p (rsr/agent-jump--dir p))
             (magit-display-buffer-function #'magit-display-buffer-same-window-except-diff-v1)
             followed)
        (rsr/agent-jump-test--in g
          (rsr/agent-jump "code")
          (should (eq major-mode 'magit-status-mode)))
        (rsr/agent-jump-test--attach "workspace" g "plan" (concat "file:" p))
        (rsr/agent-jump-test--in g
          (rsr/agent-jump "plan")
          (should (eq major-mode 'dired-mode)))
        (rsr/agent-jump-test--attach "workspace" g "agent" (concat "agent-session:claude::sid9::" p))
        (unwind-protect
            (cl-letf (((symbol-function 'rsr/agent-sessions--org-follow-link)
                       (lambda (link &rest _) (push link followed))))
              (org-link-set-parameters "agent-session" :follow #'rsr/agent-sessions--org-follow-link)
              (rsr/agent-jump-test--in g (rsr/agent-jump "agent")))
          (org-link-set-parameters "agent-session" :follow nil :store nil))
        (should (= 1 (length followed)))
        (should (string-prefix-p (concat "claude::sid9::" p) (car followed)))))))

(ert-deftest rsr/agent-jump-visits-are-stamped-every-time ()
  (rsr/agent-jump-test--with-db
    (rsr/agent-jump-test--with-dirs (w)
      (let* ((w (rsr/agent-jump-test--checkout w))
             (link (concat "file:" (file-truename (make-temp-file "jump-" nil ".txt"))))
             (times (list 100 200)))
        (unwind-protect
            (progn
              (rsr/agent-jump-test--attach "workspace" w "note" link)
              (cl-letf (((symbol-function 'org-link-open-from-string) #'ignore)
                        ((symbol-function 'rsr/agent-sessions--now) (lambda () (pop times))))
                (rsr/agent-jump-test--in w
                  (rsr/agent-jump "note")
                  (should (= 100 (rsr/agent-jump-test--visited link)))
                  (rsr/agent-jump "note")))
              (should (= 200 (rsr/agent-jump-test--visited link))))
          (delete-file (substring link 5)))))))

(ert-deftest rsr/agent-jump-missing-file-opens-nothing ()
  (rsr/agent-jump-test--with-db
    (rsr/agent-jump-test--with-dirs (w)
      (let* ((w (rsr/agent-jump-test--checkout w))
             (gone (file-truename (make-temp-file "jump-" nil ".txt")))
             (kept (file-truename (make-temp-file "jump-" nil ".txt")))
             messages)
        (delete-file gone)
        (unwind-protect
            (progn
              (rsr/agent-jump-test--attach "workspace" w "note" (concat "file:" kept) 10)
              (rsr/agent-jump-test--attach "workspace" w "note" (concat "file:" gone) 20)
              (let ((line (rsr/agent-jump-test--line w "note" 0)))
                (should (eq 'shadow (get-text-property 0 'face line)))
                (rsr/agent-jump-test--in w
                  (let ((buffers (buffer-list)))
                    (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) line))
                              ((symbol-function 'message)
                               (lambda (&rest args) (push (apply #'format args) messages))))
                      (should-not (rsr/agent-jump "note")))
                    (should (equal buffers (buffer-list))))))
              (should (string-match-p (regexp-quote gone) (car messages)))
              (should (equal '((nil)) (sqlite-select (rsr/agent-sessions--db)
                                                     "SELECT visited_at FROM attachments WHERE target = ?"
                                                     (list (rsr/agent-sessions--canonical-target
                                                            (concat "file:" gone)))))))
          (delete-file kept))))))

(ert-deftest rsr/agent-jump-nothing-attached-here ()
  (rsr/agent-jump-test--with-db
    (rsr/agent-jump-test--with-dirs (dir)
      (let (messages)
        (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) (ert-fail "asked")))
                  ((symbol-function 'message)
                   (lambda (&rest args) (push (apply #'format args) messages))))
          (rsr/agent-jump-test--in dir (rsr/agent-jump "plan")))
        (should (equal '("Nothing attached here") messages))))))

(ert-deftest rsr/agent-jump-leaves-the-side-window ()
  (rsr/agent-jump-test--with-db
    (rsr/agent-jump-test--with-dirs (w p)
      (let* ((w (rsr/agent-jump-test--checkout w))
             (p (rsr/agent-jump--dir p))
             (link (concat "file:" (file-truename (make-temp-file "jump-" nil ".txt"))))
             calls)
        (unwind-protect
            (cl-letf (((symbol-function 'rsr/agent-workflow--select-main-window)
                       (lambda () (push 'select calls)))
                      ((symbol-function 'org-link-open-from-string)
                       (lambda (&rest _) (push 'open calls)))
                      ((symbol-function 'rsr/agent-workflow--open-dir)
                       (lambda (&rest args) (push args calls))))
              (rsr/agent-jump-test--attach "workspace" w "note" link)
              (rsr/agent-jump-test--attach "workspace" w "plan" (concat "file:" p))
              (rsr/agent-jump-test--in w
                (rsr/agent-jump "note")
                (should (equal '(open select) calls))
                (setq calls nil)
                (rsr/agent-jump "plan")
                (should (equal (list (list "plans" p)) calls))))
          (delete-file (substring link 5)))))))

;;;; A new terminal

(defvar rsr/agent-jump-test--cursor-id nil)

(defmacro rsr/agent-jump-test--new-terminal (dir &rest body)
  "Run `rsr/agent-jump-new-terminal' from DIR, then BODY.
`created' is the directory the terminal opened in and `shown' how it was
shown; `filed' is the placement passed to the constructor."
  (declare (indent 1) (debug t))
  `(let ((term (generate-new-buffer " *jump-new*")) created shown filed silent)
     (unwind-protect
         (cl-letf (((symbol-function 'rsr/agent-sessions--create-terminal)
                    (lambda (d &rest _)
                      (setq created d
                            silent (plist-get rsr/agent-sessions--open-options :silent)
                            filed rsr/agent-workspace--landing-override)
                      term))
                   ((symbol-function 'rsr/agent-sessions--show-terminal)
                    (lambda (buf &rest _)
                      (setq shown (list buf (car display-buffer-overriding-action)))))
                   ((symbol-function 'rsr/agent-sessions--refresh-if-visible) #'ignore))
           (with-temp-buffer
             (setq default-directory ,dir)
             (setq-local rsr/agent-session-id rsr/agent-jump-test--cursor-id)
             (rsr/agent-jump-new-terminal))
           ,@body)
       (kill-buffer term))))

(ert-deftest rsr/agent-jump-new-terminal-at-the-root-beside-in-the-folder ()
  (rsr/agent-jump-test--with-db
    (rsr/agent-jump-test--with-dirs (w)
      (let* ((w (rsr/agent-jump-test--checkout w))
             (workspace (rsr/agent-workspace--for-home w))
             (f (plist-get (rsr/agent-sessions--folder-create "F" workspace) :id))
             (rsr/agent-jump-test--cursor-id "s1"))
        (make-directory (expand-file-name "sub" w))
        (rsr/agent-workspace--member-set "s1" workspace f)
        (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) (ert-fail "asked"))))
          (rsr/agent-jump-test--new-terminal (expand-file-name "sub/" w)
            (should (equal w created))
            (should silent)
            (should (equal (list term '(display-buffer-in-direction)) shown))
            (should (= workspace (plist-get filed :workspace-id)))
            (should (= f (plist-get filed :folder-id)))))))))

(ert-deftest rsr/agent-jump-new-terminal-from-file-uses-current-without-asking ()
  (rsr/agent-jump-test--with-db
    (rsr/agent-jump-test--with-dirs (w)
      (let* ((w (rsr/agent-jump-test--checkout w))
             (f (plist-get (rsr/agent-sessions--folder-create "F" (rsr/agent-workspace--for-home w)) :id))
             (g (plist-get (rsr/agent-sessions--folder-create "G" (rsr/agent-workspace--for-home w)) :id))
             (current (rsr/agent-workspace--create "Unrelated current")))
        (rsr/agent-jump-test--closed "s1" w f)
        (rsr/agent-jump-test--closed "s2" w g)
        (rsr/agent-jump-test--register "s1" "code" w)
        (rsr/agent-jump-test--register "s2" "code" w)
        (rsr/agent-workspace--set-current current)
        (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) (ert-fail "asked"))))
          (rsr/agent-jump-test--new-terminal w
            (should (equal (list :workspace-id current) filed))))))))

(ert-deftest rsr/agent-jump-new-terminal-with-no-folder ()
  "A checkout no session registered, and a directory outside git: no folder."
  (rsr/agent-jump-test--with-db
    (rsr/agent-jump-test--with-dirs (w plain)
      (let ((w (rsr/agent-jump-test--checkout w)))
        (rsr/agent-sessions--folder-create "F" (rsr/agent-workspace--for-home w))
        (rsr/agent-jump-test--new-terminal w
          (should (equal w created))
          (should-not filed))
        (rsr/agent-jump-test--new-terminal plain
          (should (equal plain created))
          (should-not filed))))))

;;;; Attaching and editing

(defun rsr/agent-jump-test--said (command &rest args)
  "The last message COMMAND shows when called with ARGS."
  (let (said)
    (cl-letf (((symbol-function 'message)
               (lambda (&rest a) (setq said (apply #'format a)))))
      (apply command args))
    said))

(defun rsr/agent-jump-test--shared ()
  "Every attachment as the jump names it: (OWNER-KIND OWNER-KEY KIND LINK LABEL).
A workspace is its home, a kind the jump's name for it; a session's
registered folder is not one of them."
  (delq nil
   (mapcar (lambda (row)
            (pcase-let ((`(,owner-kind ,owner-key ,kind ,target ,label ,home) row))
              (unless (rsr/agent-jump--registration-row-p
                       owner-kind (list :kind (intern kind) :target target))
                (list owner-kind (if (equal owner-kind "workspace") home owner-key)
                      (rsr/agent-jump--row-kind (list :kind (intern kind)))
                      target label))))
          (sqlite-select (rsr/agent-sessions--db)
                         "SELECT a.owner_kind, a.owner_key, a.kind, a.target, a.label, w.home
                            FROM attachments a
                            LEFT JOIN workspaces w ON a.owner_kind = 'workspace'
                                                  AND w.id = CAST(a.owner_key AS INTEGER)
                           WHERE a.category = 'attachment' ORDER BY a.id"))))

(defun rsr/agent-jump-test--member (key)
  "Make session KEY a member: what is attached to a session needs one."
  (rsr/agent-workspace--member-set
   key (rsr/agent-workspace--for-home temporary-file-directory)))

(defmacro rsr/agent-jump-test--answering (answer &rest body)
  "Run BODY with `completing-read' returning ANSWER; `asked' counts the calls."
  (declare (indent 1) (debug t))
  `(let ((asked 0))
     (cl-letf (((symbol-function 'completing-read)
                (lambda (&rest _) (cl-incf asked) ,answer)))
       ,@body)))

(defmacro rsr/agent-jump-test--accepting (&rest body)
  "Run BODY with `completing-read' taking its default, as RET would.
`asked' counts the calls and `candidates' is the last list offered; the first
one is the one a vertical UI preselects."
  (declare (indent 0) (debug t))
  `(let ((asked 0) candidates)
     (cl-letf (((symbol-function 'completing-read)
                (lambda (_prompt collection _pred _req _init _hist def)
                  (cl-incf asked)
                  (setq candidates (all-completions "" collection))
                  (or def (car candidates)))))
       ,@body)))

(ert-deftest rsr/agent-jump-attach-from-a-code-file ()
  (rsr/agent-jump-test--with-db
    (rsr/agent-jump-test--with-dirs (w)
      (let* ((w (rsr/agent-jump-test--checkout w))
             (file (expand-file-name "x.el" w))
             (org-stored-links nil))
        (write-region ";;; x\n(foo)\n" nil file)
        (rsr/agent-jump-test--in w
          (with-current-buffer (find-file-noselect file)
            (should (equal (format "Attached code \"x.el\" to workspace %s"
                                   (rsr/agent-sessions--repo-name w))
                           (rsr/agent-jump-test--accepting
                             (rsr/agent-jump-test--said #'rsr/agent-jump-attach))))
            (should (equal `(("workspace" ,w "code" ,(concat "file:" file) nil))
                           (rsr/agent-jump-test--shared)))
            (should-not org-stored-links)
            (forward-line 1)
            (should (string-prefix-p "Already attached"
                                     (rsr/agent-jump-test--accepting
                                       (rsr/agent-jump-test--said #'rsr/agent-jump-attach))))
            (should (= 1 (length (rsr/agent-jump-test--shared))))))))))

(ert-deftest rsr/agent-jump-attach-keeps-an-org-heading ()
  (rsr/agent-jump-test--with-db
    (rsr/agent-jump-test--with-dirs (w)
      (let* ((w (rsr/agent-jump-test--checkout w))
             (file (expand-file-name "a.org" w)))
        (write-region "* TODO One\n" nil file)
        (rsr/agent-jump-test--in w
          (with-current-buffer (find-file-noselect file)
            (rsr/agent-jump-test--accepting (rsr/agent-jump-attach))
            (pcase-let ((`(,_ ,_ ,kind ,url ,label) (car (rsr/agent-jump-test--shared))))
              (should (string-suffix-p "::*One" url))
              (should (equal "agenda" kind))
              (should (equal "One" label)))
            (let ((org-id-link-to-org-use-id t))
              (rsr/agent-jump-test--accepting (rsr/agent-jump-attach)))
            (should (string-prefix-p "id:" (nth 3 (cadr (rsr/agent-jump-test--shared)))))
            (should (org-entry-get nil "ID"))
            (set-buffer-modified-p nil)))))))

(ert-deftest rsr/agent-jump-attach-a-session-asks-for-the-owner ()
  (rsr/agent-jump-test--with-db
    (rsr/agent-jump-test--with-dirs (w)
      (let ((w (rsr/agent-jump-test--checkout w)))
        (rsr/agent-jump-test--with-live w '(("t1" "sid1" stopped))
          (unwind-protect
              (progn
                (org-link-set-parameters "agent-session"
                                         :store #'rsr/agent-sessions--org-store-link)
                (rsr/agent-jump-test--answering (rsr/agent-sessions--repo-name w)
                  (with-current-buffer (plist-get (plist-get (car entries) :session) :buffer)
                    (rsr/agent-jump-attach))
                  (should (= 1 asked))))
            (org-link-set-parameters "agent-session" :store nil :follow nil))
          (pcase-let ((`((,_ ,key ,kind ,url ,_)) (rsr/agent-jump-test--shared)))
            (should (equal w key))
            (should (equal "agent" kind))
            (should (string-prefix-p "agent-session:claude::sid1::" url))))))))

(ert-deftest rsr/agent-jump-attach-asks-when-the-place-spans-workspaces ()
  (rsr/agent-jump-test--with-db
    (rsr/agent-jump-test--with-dirs (pl w1 w2)
      (let ((w1 (rsr/agent-jump-test--checkout w1))
            (w2 (rsr/agent-jump-test--checkout w2))
            (pl (rsr/agent-jump--dir pl)))
        (rsr/agent-jump-test--register "s1" "code" w1)
        (rsr/agent-jump-test--register "s1" "plans" pl)
        (rsr/agent-jump-test--register "s2" "code" w2)
        (rsr/agent-jump-test--register "s2" "plans" pl)
        (write-region "x\n" nil (expand-file-name "a.txt" pl))
        (rsr/agent-jump-test--answering (rsr/agent-sessions--repo-name w1)
          (rsr/agent-jump-test--in pl
            (with-current-buffer (find-file-noselect (expand-file-name "a.txt" pl))
              (rsr/agent-jump-attach)))
          (should (= 1 asked)))
        (should (equal w1 (nth 1 (car (rsr/agent-jump-test--shared)))))))))

(ert-deftest rsr/agent-jump-attach-in-scratch-says-nothing-to-attach ()
  (rsr/agent-jump-test--with-db
    (with-current-buffer (get-buffer-create "*scratch*")
      (should (equal "Nothing to attach here"
                     (rsr/agent-jump-test--said #'rsr/agent-jump-attach))))
    (should-not (rsr/agent-jump-test--shared))))

(ert-deftest rsr/agent-jump-attach-with-no-owner-says-nothing-to-attach-to ()
  (rsr/agent-jump-test--with-db
    (rsr/agent-jump-test--with-dirs (d)
      (let ((file (expand-file-name "a.txt" d)))
        (write-region "x\n" nil file)
        (cl-letf (((symbol-function 'rsr/agent-sessions--live-entries) #'ignore)
                  ((symbol-function 'completing-read) (lambda (&rest _) (error "Asked"))))
          (with-current-buffer (find-file-noselect file)
            (should (equal "Nothing to attach to"
                           (rsr/agent-jump-test--said #'rsr/agent-jump-attach)))))
        (should-not (rsr/agent-jump-test--shared))))))

(ert-deftest rsr/agent-jump-attach-asks-even-with-one-workspace ()
  (rsr/agent-jump-test--with-db
    (rsr/agent-jump-test--with-dirs (w)
      (let* ((w (rsr/agent-jump-test--checkout w))
             (file (expand-file-name "x.el" w))
             (folder (rsr/agent-sessions--folder-create "Task" (rsr/agent-workspace--for-home w))))
        (write-region "(foo)\n" nil file)
        (rsr/agent-jump-test--answering (format "%s / Task" (rsr/agent-sessions--repo-name w))
          (rsr/agent-jump-test--in w
            (with-current-buffer (find-file-noselect file)
              (rsr/agent-jump-attach)))
          (should (= 1 asked)))
        (should (equal (list "folder" (number-to-string (plist-get folder :id)))
                       (seq-take (car (rsr/agent-jump-test--shared)) 2)))))))

(ert-deftest rsr/agent-jump-attach-preselects-the-places-one-workspace ()
  (rsr/agent-jump-test--with-db
    (rsr/agent-jump-test--with-dirs (w)
      (let* ((w (rsr/agent-jump-test--checkout w))
             (file (expand-file-name "x.el" w)))
        (write-region "(foo)\n" nil file)
        (rsr/agent-sessions--folder-create "Task" (rsr/agent-workspace--for-home w))
        (rsr/agent-jump-test--accepting
          (rsr/agent-jump-test--in w
            (with-current-buffer (find-file-noselect file)
              (rsr/agent-jump-attach)))
          (should (= 1 asked))
          (should (equal (rsr/agent-sessions--repo-name w) (car candidates))))
        (should (equal (list "workspace" w) (seq-take (car (rsr/agent-jump-test--shared)) 2)))))))

(ert-deftest rsr/agent-jump-attach-preselects-the-workspace-named-like-a-brain-file ()
  (rsr/agent-jump-test--with-db
    (rsr/agent-jump-test--with-dirs (brain w1 w2)
      (let* ((rsr/agent-jump-brain-directory (rsr/agent-jump--dir brain))
             (w1 (rsr/agent-jump-test--checkout w1))
             (w2 (rsr/agent-jump-test--checkout w2))
             (file (expand-file-name (format "Areas/Impact/%s.org"
                                             (rsr/agent-sessions--repo-name w2))
                                     brain)))
        (make-directory (file-name-directory file) t)
        (write-region "* TODO One\n" nil file)
        ;; Both workspaces are offered and the place has no single one, so only the file
        ;; name picks w2.
        (rsr/agent-jump-test--register "s1" "code" w1)
        (rsr/agent-jump-test--register "s1" "plans" (rsr/agent-jump--dir brain))
        (rsr/agent-jump-test--register "s2" "code" w2)
        (rsr/agent-jump-test--register "s2" "plans" (rsr/agent-jump--dir brain))
        (rsr/agent-jump-test--accepting
          (with-current-buffer (find-file-noselect file)
            (rsr/agent-jump-attach)
            (set-buffer-modified-p nil))
          (should (= 1 asked))
          (should (equal (rsr/agent-sessions--repo-name w2) (car candidates))))
        (should (equal (list "workspace" w2) (seq-take (car (rsr/agent-jump-test--shared)) 2)))))))

(ert-deftest rsr/agent-jump-attach-guesses-nothing-for-an-agent-session ()
  (rsr/agent-jump-test--with-db
    (rsr/agent-jump-test--with-dirs (w)
      (let ((w (rsr/agent-jump-test--checkout w)))
        (should-not (rsr/agent-jump--default-owner
                     (list :workspaces (list w)) "agent-session:claude::sid1::/x"))
        (should-not (rsr/agent-jump--guess-owner
                     (list :workspaces (list w)) "agent-session:claude::sid1::/x"
                     (list (cons "workspace"
                                 (list (cons (rsr/agent-sessions--repo-name w)
                                             (cons "workspace" w)))))))))))

(ert-deftest rsr/agent-jump-attach-follows-the-agents-id ()
  (rsr/agent-jump-test--with-db
    (let ((buf (generate-new-buffer " *jump-terminal*")))
      (unwind-protect
          (rsr/agent-jump-test--with-session "t1" (list :buffer buf)
            (rsr/agent-sessions--shared-links-table)
            (rsr/agent-jump--attach "session" "t1" "note" "file:/tmp/n.txt" nil)
            (rsr/agent-sessions--adopt-agent-id (list :buffer buf :agent-session-id "sid1"))
            (should (equal '(("session" "sid1"))
                           (mapcar (lambda (row) (seq-take row 2))
                                   (rsr/agent-jump-test--shared)))))
        (kill-buffer buf)))))

(defun rsr/agent-jump-test--edit-list (dir)
  "The lines `rsr/agent-jump-edit' offers from DIR, each as (GROUP . LINE)."
  (catch 'listed
    (cl-letf (((symbol-function 'completing-read)
               (lambda (_prompt table &rest _)
                 (let ((group (alist-get 'group-function
                                         (cdr (funcall table "" nil 'metadata)))))
                   (throw 'listed (mapcar (lambda (line) (cons (funcall group line nil) line))
                                          (all-completions "" table)))))))
      (rsr/agent-jump-test--in dir (rsr/agent-jump-edit)))))

(ert-deftest rsr/agent-jump-edit-removes-rekinds-relabels ()
  (rsr/agent-jump-test--with-db
    (rsr/agent-jump-test--with-dirs (w p d)
      (let* ((w (rsr/agent-jump-test--checkout w))
             (file (file-truename (make-temp-file "jump-" nil ".txt")))
             (link (concat "file:" file))
             (db (rsr/agent-sessions--db))
             choice kind label)
        (cl-flet ((attach ()
                    (rsr/agent-jump-test--attach "workspace" w "other" link)
                    (sqlite-execute db "UPDATE attachments SET visited_at = 7 WHERE target = ?"
                                    (list (rsr/agent-sessions--canonical-target link))))
                  (edit ()
                    (let ((line (rsr/agent-jump--line
                                 (car (rsr/agent-jump--rows "workspace" (list w))))))
                      (cl-letf (((symbol-function 'completing-read)
                                 (lambda (prompt &rest _)
                                   (if (equal prompt "Kind: ") kind line)))
                                ((symbol-function 'read-char-choice) (lambda (&rest _) choice))
                                ((symbol-function 'read-string) (lambda (&rest _) label)))
                        (rsr/agent-jump-test--in w (rsr/agent-jump-edit)))))
                  (row () (car (sqlite-select db "SELECT kind, label, CAST(visited_at AS INTEGER)
                                                    FROM attachments WHERE target = ?"
                                              (list (rsr/agent-sessions--canonical-target link))))))
          (unwind-protect
              (progn
                (attach)
                (setq choice ?r)
                (edit)
                (should-not (row))
                (should (file-exists-p file))
                (attach)
                (setq choice ?k kind "agenda")
                (edit)
                (should (equal '("agenda" nil 7) (row)))
                (dolist (own '("linear" "pr"))
                  (setq kind own)
                  (should-error (edit) :type 'user-error)
                  (should (equal '("agenda" nil 7) (row))))
                (setq choice ?l label "Flask docs")
                (edit)
                (should (equal '("agenda" "Flask docs" 7) (row)))
                ;; A registration is not listed, and is left alone.
                (rsr/agent-jump-test--register "s1" "code" w)
                (rsr/agent-jump-test--register "s1" "plans" (rsr/agent-jump--dir p))
                (let ((registered (sqlite-select db "SELECT * FROM attachments
                                                      WHERE owner_kind = 'session'")))
                  (should-not (seq-find (lambda (line) (string-match-p
                                                        (regexp-quote (abbreviate-file-name p))
                                                        (cdr line)))
                                        (rsr/agent-jump-test--edit-list w)))
                  (should (equal registered
                                 (sqlite-select db "SELECT * FROM attachments
                                                     WHERE owner_kind = 'session'"))))
                ;; The same thing on two levels is listed on both.  A file: a
                ;; session's plan or code folder is its registration, which
                ;; the jump lists apart and does not edit.
                (let ((d (concat "file:" (expand-file-name "notes.org" (rsr/agent-jump--dir d)))))
                  (write-region "" nil (substring d 5))
                  (rsr/agent-jump-test--attach "workspace" w "note" d)
                  (rsr/agent-jump-test--member "s1")
                  (rsr/agent-jump-test--attach "session" "s1" "note" d)
                  (should (equal (list "session" (concat "workspace "
                                                         (rsr/agent-sessions--repo-name w)))
                                 (mapcar #'car
                                         (seq-filter (lambda (line)
                                                       (string-match-p (regexp-quote
                                                                        (abbreviate-file-name
                                                                         (substring d 5)))
                                                                       (cdr line)))
                                                     (rsr/agent-jump-test--edit-list w)))))))
            (delete-file file)))))))

;;; Keys and the dashboard -------------------------------------------------

(ert-deftest rsr/agent-jump-keys-are-bound-but-not-global ()
  (should-not (lookup-key global-map (kbd "C-c s")))
  (should-not (lookup-key global-map (kbd "C-c S")))
  (should (keymapp rsr/agent-jump-map))
  (should (keymapp rsr/agent-jump-all-map))
  (should (eq 'rsr/agent-jump-attach (keymap-lookup rsr/agent-jump-map "l")))
  (should (eq 'rsr/agent-jump-edit (keymap-lookup rsr/agent-jump-map "e")))
  (should-not (keymap-lookup rsr/agent-jump-all-map "l"))
  (should-not (keymap-lookup rsr/agent-jump-all-map "e"))
  (should (eq 'rsr/agent-jump-new-terminal (keymap-lookup rsr/agent-jump-map "T")))
  (pcase-dolist (`(,key ,name) '(("p" "plan") ("c" "code") ("a" "agent") ("t" "terminal")
                                 ("g" "agenda")
                                 ("n" "note") ("o" "other") ("s" "everything")))
    (should (eq (intern (concat "rsr/agent-jump-" name)) (keymap-lookup rsr/agent-jump-map key)))
    (should (eq (intern (concat "rsr/agent-jump-all-" name))
                (keymap-lookup rsr/agent-jump-all-map key)))
    (should (commandp (keymap-lookup rsr/agent-jump-map key)))
    (should (commandp (keymap-lookup rsr/agent-jump-all-map key))))
  (unwind-protect
      (progn (keymap-global-set "C-c s" 'rsr/agent-jump-map)
             (should (eq 'rsr/agent-jump-plan (key-binding (kbd "C-c s p")))))
    (keymap-global-unset "C-c s")))

(ert-deftest rsr/agent-jump-dashboard-draws-only-its-own-links ()
  (rsr/agent-jump-test--with-db
    (let ((terminal (generate-new-buffer " *jump-terminal*"))
          (dashboard (generate-new-buffer " *jump-dashboard*")))
      (unwind-protect
          (let ((session (list :buffer terminal :agent-session-id "x"
                               :agent-type "codex" :status 'stopped)))
            (rsr/agent-jump-test--with-session "t1" session
              (rsr/agent-workspace--member-set "x" (rsr/agent-workspace--create "W"))
              (dolist (row '(("pr" "https://example.com/1") ("plan" "file:/tmp/jump-plan/")))
                (rsr/agent-jump-test--seed "session" "x" (car row) (cadr row) nil 1))
              (with-current-buffer dashboard
                (rsr/agent-sessions-mode)
                (cl-letf (((symbol-function 'rsr/agent-sessions--live-entries)
                           (lambda () (list (list :id "t1" :session session :title "T")))))
                  (rsr/agent-sessions--refresh))
                (let ((text (buffer-string))
                      (links (rsr/agent-sessions--session-links session)))
                  (should (= 1 (length links)))
                  (should (equal "https://example.com/1" (plist-get (car links) :url)))
                  (should-not (string-match-p "https://example.com/1" text))
                  (should-not (string-match-p "/tmp/jump-plan" text)))
                (should (= 1 (length rsr/agent-sessions--row-status)))
                (should (eq 'rsr/agent-workflow-open-menu
                            (lookup-key rsr/agent-sessions-mode-map (kbd "O")))))))
        (kill-buffer terminal)
        (kill-buffer dashboard)))))

(ert-deftest rsr/agent-jump-folder-delete-takes-its-attachments ()
  (rsr/agent-jump-test--with-db
    (let* ((w "/tmp/jump-w/")
           (f (rsr/agent-sessions--folder-create "F" (rsr/agent-workspace--for-home w)))
           (count "SELECT COUNT(*) FROM attachments WHERE owner_kind = 'folder' AND owner_key = ?"))
      (dolist (url '("https://a.example/" "https://b.example/"))
        (rsr/agent-jump--attach "folder" (number-to-string (plist-get f :id)) "other" url nil))
      (rsr/agent-sessions--folder-delete f)
      (should (= 0 (caar (sqlite-select (rsr/agent-sessions--db) count
                                        (list (number-to-string (plist-get f :id)))))))
      (let ((g (rsr/agent-sessions--folder-create "G" (rsr/agent-workspace--for-home w))))
        (should-not (rsr/agent-jump--rows "folder" (list (number-to-string (plist-get g :id)))))))))

;;; agent-jump-test.el ends here
