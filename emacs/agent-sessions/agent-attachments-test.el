;;; agent-attachments-test.el --- Attachment store tests -*- lexical-binding: t; -*-

(require 'cl-lib)
(require 'ert)
(require 'agent-attachments)
(require 'agent-sessions)
(require 'agent-search)
(require 'org)
(require 'org-id)
(require 'agent-workflow)

(defvar projectile-known-projects)
(defvar embark-confirm-act-all)
(defvar embark-indicators)
(defvar embark-keymap-alist)
(defvar embark-prompter)
(defvar embark-quit-after-action)
(defvar embark-transformer-alist)
(declare-function embark--act "embark" (action target &optional quit))

(defmacro rsr/agent-attachments-test--with-db (&rest body)
  "Run BODY in a temp directory with a fresh workspace W and session S."
  (declare (indent 0))
  `(let* ((rsr/agent-attachments-test--root (file-name-as-directory (make-temp-file "attachments-" t)))
          (default-directory rsr/agent-attachments-test--root)
          (rsr/agent-sessions-db-file (expand-file-name "test.db" rsr/agent-attachments-test--root))
          (rsr/agent-sessions--db nil))
     (unwind-protect
         (let* ((w (rsr/agent-workspace--create "A"))
                (s (rsr/agent-attachments--owner 'session "sid")))
           (rsr/agent-workspace--member-set "sid" w)
           (ignore s)
           ,@body)
       (when (sqlitep rsr/agent-sessions--db)
         (sqlite-close rsr/agent-sessions--db))
       ;; The directory this macro made, not one derived from a variable a test may set.
       (delete-directory rsr/agent-attachments-test--root t))))

(defun rsr/agent-attachments-test--folder (workspace-id)
  "Seed and return a folder owner in WORKSPACE-ID."
  (let ((db (rsr/agent-sessions--db)))
    (sqlite-execute db (format "INSERT INTO %s (workspace_id, name) VALUES (?, 'F')"
                               rsr/agent-workspace--folders-table)
                    (list workspace-id))
    (rsr/agent-attachments--owner 'folder (caar (sqlite-select db "SELECT last_insert_rowid()")))))

(ert-deftest rsr/agent-attachments-store-canonical-target ()
  (rsr/agent-attachments-test--with-db
    (make-directory "x")
    (make-symbolic-link "x" "alias")
    (write-region "" nil "x/plan.org")
    (let* ((process-environment (copy-sequence process-environment))
           (expected (concat "file:" (file-truename "x") "/")))
      (setenv "HOME" default-directory)
      (should (equal expected (rsr/agent-attachments--canonical 'plan "file:~/x/")))
      (should (equal expected (rsr/agent-attachments--canonical 'plan "file:alias")))
      (should (equal (concat expected "plan.org::*Next")
                     (rsr/agent-attachments--canonical 'plan "file:alias/plan.org::*Next")))
      (should (equal "https://example.invalid/a::b"
                     (rsr/agent-attachments--canonical 'other "https://example.invalid/a::b"))))))

(ert-deftest rsr/agent-attachments-store-agent-identity-ignores-the-directory ()
  "One agent attached twice from two directories is one entry, with the newest."
  (rsr/agent-attachments-test--with-db
    (let* ((f (rsr/agent-attachments-test--folder w))
           (first (rsr/agent-attachments--attach s 'agent "agent-session:claude::sidZ::/repo/main/" "Z"))
           (second (rsr/agent-attachments--attach s 'agent "agent-session:claude::sidZ::/repo/main/sub/"))
           (rows (rsr/agent-attachments--rows (list s))))
      (should (eq 'added (plist-get first :result)))
      (should (eq 'kept (plist-get second :result)))
      (should (= (plist-get first :id) (plist-get second :id)))
      (should (= 1 (length rows)))
      (should (equal "agent-session:claude::sidZ::/repo/main/sub/" (plist-get (car rows) :target)))
      (should (equal "Z" (plist-get (car rows) :label)))
      ;; Another agent, another type and another owner are other things.
      (rsr/agent-attachments--attach s 'agent "agent-session:claude::sidY::/repo/main/")
      (rsr/agent-attachments--attach s 'agent "agent-session:codex::sidZ::/repo/main/")
      (rsr/agent-attachments--attach f 'agent "agent-session:claude::sidZ::/repo/main/")
      (should (= 3 (length (rsr/agent-attachments--rows (list s)))))
      (should (= 1 (length (rsr/agent-attachments--rows (list f))))))))

(ert-deftest rsr/agent-attachments-store-owners-and-deduplication ()
  (rsr/agent-attachments-test--with-db
    (make-directory "plan")
    (let* ((f (rsr/agent-attachments-test--folder w))
           (one (rsr/agent-attachments--attach s 'plan "file:plan" "My label"))
           (id (plist-get one :id))
           (two (rsr/agent-attachments--attach f 'plan "file:plan/" "Folder label")))
      (should (stringp (cdr f)))
      (should (= w (rsr/agent-attachments--owner-workspace f)))
      (should (= w (rsr/agent-attachments--owner-workspace s)))
      (should (= w (rsr/agent-attachments--owner-workspace
                    (rsr/agent-attachments--owner 'workspace w))))
      (should (eq 'added (plist-get one :result)))
      (should (equal (list :id id :result 'kept)
                     (rsr/agent-attachments--attach s 'plan "file:plan/" "Retry")))
      (should (equal "My label" (plist-get (rsr/agent-attachments--row id) :label)))
      (should (= 2 (length (rsr/agent-attachments--rows (list s f)))))
      (rsr/agent-attachments--set id 'label "Renamed")
      (should (equal "Folder label"
                     (plist-get (rsr/agent-attachments--row (plist-get two :id)) :label)))
      (should (equal "Renamed" (plist-get (rsr/agent-attachments--row id) :label)))
      (dolist (owner (list '(session . "unknown") '(folder . "1000") '(workspace . "1000")))
        (should-not (rsr/agent-attachments--owner-workspace owner))
        (should-error (rsr/agent-attachments--attach owner 'plan "file:plan") :type 'user-error)))))

(ert-deftest rsr/agent-attachments-store-retries-and-unread ()
  (rsr/agent-attachments-test--with-db
    (let ((target "https://example.invalid/link"))
      (cl-letf (((symbol-function 'rsr/agent-sessions--now) (lambda () 1)))
        (rsr/agent-attachments--attach s 'other target nil)
        (rsr/agent-attachments--attach s 'other target "Sent" 'inbox "sender"))
      (let ((plain (car (rsr/agent-attachments--rows (list s) nil 'attachment)))
            (inbox (car (rsr/agent-attachments--rows (list s) nil 'inbox))))
        (cl-letf (((symbol-function 'rsr/agent-sessions--now) (lambda () 20)))
          (should (eq 'relabelled (plist-get (rsr/agent-attachments--attach s 'other target "Plain") :result)))
          (should (eq 'kept (plist-get (rsr/agent-attachments--attach s 'other target "Retry") :result)))
          (should (= 1 (rsr/agent-attachments--unread-count s)))
          (rsr/agent-attachments--set (plist-get inbox :id) 'read_at 10)
          (should (= 0 (rsr/agent-attachments--unread-count s)))
          (should (equal (list :id (plist-get inbox :id) :result 'kept)
                         (rsr/agent-attachments--attach s 'other target "Retry" 'inbox)))
          (should (= 1 (rsr/agent-attachments--unread-count s)))
          (let ((row (rsr/agent-attachments--row (plist-get inbox :id))))
            (should-not (plist-get row :read-at))
            (should (equal "Sent" (plist-get row :label)))
            (should (equal "sender" (plist-get row :from-key)))
            (should (equal "20" (plist-get row :updated-at))))
          (should (equal "Plain" (plist-get (rsr/agent-attachments--row (plist-get plain :id)) :label))))))))

(ert-deftest rsr/agent-attachments-store-filters-and-orders ()
  (rsr/agent-attachments-test--with-db
    (let ((a (plist-get (rsr/agent-attachments--attach s 'file "file:a") :id))
          (b (plist-get (rsr/agent-attachments--attach s 'file "file:b") :id)))
      (rsr/agent-attachments--attach s 'note "id:z")
      (rsr/agent-attachments--attach s 'file "file:c" nil 'inbox)
      (rsr/agent-attachments--set a 'visited_at 100)
      (rsr/agent-attachments--set b 'visited_at 99)
      (should (equal (list a b) (mapcar (lambda (row) (plist-get row :id))
                                       (rsr/agent-attachments--rows (list s) '(file) 'attachment))))
      (should-not (rsr/agent-attachments--rows nil))
      (should-error (rsr/agent-attachments--set a 'owner_key "wrong")))))

(ert-deftest rsr/agent-attachments-store-pass-up-and-move-merge ()
  (rsr/agent-attachments-test--with-db
    (let* ((f (rsr/agent-attachments-test--folder w))
           (id (plist-get (rsr/agent-attachments--attach s 'file "file:report" nil 'inbox) :id))
           (plain (plist-get (rsr/agent-attachments--attach s 'file "file:main" "Main") :id))
           (db (rsr/agent-sessions--db)))
      (sqlite-execute db "UPDATE attachments SET snapshot_kind = 'files', snapshot_key = 'sid',
                           snapshot_path = '/report' WHERE id = ?" (list id))
      (rsr/agent-attachments--pass-up "sid" f "Sender")
      (should-not (rsr/agent-attachments--rows (list s)))
      (should (equal "from Sender: Main" (plist-get (rsr/agent-attachments--row plain) :label)))
      (should (equal "from Sender" (plist-get (rsr/agent-attachments--row id) :label)))
      (should (= 1 (rsr/agent-attachments--unread-count f)))
      (let* ((next (rsr/agent-workspace--create "Next"))
             (owner (rsr/agent-attachments--owner 'workspace next))
             (stay (plist-get (rsr/agent-attachments--attach owner 'file "file:report" "User label" 'inbox) :id)))
        (rsr/agent-attachments--set stay 'read_at 1)
        (rsr/agent-attachments--move-many (list id) owner)
        (should-not (rsr/agent-attachments--row id))
        (should (= 0 (rsr/agent-attachments--unread-count f)))
        (should (= 1 (rsr/agent-attachments--unread-count owner)))
        (let ((row (rsr/agent-attachments--row stay)))
          (should (= next (plist-get row :workspace-id)))
          (should (equal "User label" (plist-get row :label)))
          (should (equal "sid" (plist-get row :from-key)))
          (should (equal '("files" "sid" "/report")
                         (mapcar (lambda (key) (plist-get row key))
                                 '(:snapshot-kind :snapshot-key :snapshot-path)))))))))

(ert-deftest rsr/agent-attachments-store-merge-keeps-every-saved-version ()
  "A merge keeps the staying row's versions as its own; the incoming row's,
and any it carried from an earlier merge, stay reachable from it."
  (rsr/agent-attachments-test--with-db
    (rsr/agent-workspace--member-set "sid2" w)
    (let* ((f (rsr/agent-attachments-test--folder w))
           (s2 (rsr/agent-attachments--owner 'session "sid2"))
           (owner (rsr/agent-attachments--owner 'workspace w))
           (a (plist-get (rsr/agent-attachments--attach s 'file "file:report" nil 'inbox) :id))
           (b (plist-get (rsr/agent-attachments--attach s2 'file "file:report" nil 'inbox) :id))
           (c (plist-get (rsr/agent-attachments--attach owner 'file "file:report" nil 'inbox) :id))
           (db (rsr/agent-sessions--db)))
      (rsr/agent-attachments--set-snapshot a "session" "sid" "/report")
      (rsr/agent-attachments--set-snapshot b "session" "sid2" "/report")
      (rsr/agent-attachments--set-snapshot c "session" "sid3" "/report")
      (rsr/agent-attachments--pass-up "sid" f "One")
      (rsr/agent-attachments--pass-up "sid2" f "Two")
      (should-not (rsr/agent-attachments--row b))
      (should (equal "sid" (plist-get (rsr/agent-attachments--row a) :snapshot-key)))
      (should (equal '(("session" "sid2" "/report")) (rsr/agent-attachments--snapshots a)))
      ;; The merged row merges again, into a row with versions of its own.
      (rsr/agent-attachments--move-many (list a) owner)
      (should-not (rsr/agent-attachments--row a))
      (should (equal "sid3" (plist-get (rsr/agent-attachments--row c) :snapshot-key)))
      (should (equal '(("session" "sid" "/report") ("session" "sid2" "/report"))
                     (sort (rsr/agent-attachments--snapshots c)
                           (lambda (x y) (string< (cadr x) (cadr y))))))
      ;; Removing the row forgets its histories, not the versions themselves.
      (rsr/agent-attachments--dismiss c)
      (should (equal '((0)) (sqlite-select db "SELECT COUNT(*) FROM attachment_snapshots"))))))

(ert-deftest rsr/agent-attachments-store-generated-label-yields-to-user-label ()
  (rsr/agent-attachments-test--with-db
    (let* ((f (rsr/agent-attachments-test--folder w))
           (id (plist-get (rsr/agent-attachments--attach s 'file "file:report" nil) :id)))
      (rsr/agent-attachments--pass-up "sid" f "Sender")
      (should (equal (list :id id :result 'kept)
                     (rsr/agent-attachments--attach f 'file "file:report" nil)))
      (should (plist-get (rsr/agent-attachments--row id) :label-generated))
      (should (equal (list :id id :result 'relabelled)
                     (rsr/agent-attachments--attach f 'file "file:report" "Sprint Plan")))
      (let ((updated (rsr/agent-attachments--row id)))
        (should (equal "Sprint Plan" (plist-get updated :label)))
        (should-not (plist-get updated :label-generated)))
      (let ((id2 (plist-get (rsr/agent-attachments--attach s 'file "file:other" nil) :id)))
        (rsr/agent-attachments--pass-up "sid" f "Sender")
        (let ((source (plist-get (rsr/agent-attachments--attach s 'file "file:other" "from my notes") :id)))
          (rsr/agent-attachments--move-many (list source) f)
          (should (equal "from my notes" (plist-get (rsr/agent-attachments--row id2) :label)))
          (should-not (rsr/agent-attachments--row source)))))))

(ert-deftest rsr/agent-attachments-store-ended-workspace-rejects-mutations ()
  (rsr/agent-attachments-test--with-db
    (let* ((w2 (rsr/agent-workspace--create "Ended"))
           (w2-owner (rsr/agent-attachments--owner 'workspace w2))
           (f2 (rsr/agent-attachments-test--folder w2))
           (live-id (plist-get (rsr/agent-attachments--attach s 'file "file:report") :id)))
      (rsr/agent-attachments--attach w2-owner 'file "file:old" "Old")
      (rsr/agent-workspace--end w2)
      (dolist (owner (list w2-owner f2))
        (should (equal "No workspace for this owner"
                       (cadr (should-error
                              (rsr/agent-attachments--attach owner 'file "file:new")
                              :type 'user-error))))
        (should (equal "No workspace for this owner"
                       (cadr (should-error
                              (rsr/agent-attachments--move-many (list live-id) owner)
                              :type 'user-error))))
        (should (equal "No workspace for this owner"
                       (cadr (should-error
                              (rsr/agent-attachments--pass-up "sid" owner "Sender")
                              :type 'user-error)))))
      (should (rsr/agent-attachments--row live-id))
      (should (= 1 (length (rsr/agent-attachments--history "Ended")))))))

(ert-deftest rsr/agent-attachments-store-bring-in-sends-before-merging ()
  (rsr/agent-attachments-test--with-db
    (with-temp-buffer
      (let* ((buf (current-buffer))
             (entry (list :title "Recipient" :session (list :buffer buf :agent-session-id "sid")))
             (owner (rsr/agent-attachments--owner 'workspace w))
             (target "https://example.invalid/report")
             (stay (plist-get (rsr/agent-attachments--attach s 'other target) :id))
             (id (plist-get (rsr/agent-attachments--attach owner 'other target "Report" 'inbox) :id))
             sent)
        (cl-letf (((symbol-function 'rsr/agent-sessions--live-entries) (lambda () (list entry)))
                  ((symbol-function 'rsr/agent-sessions--prompt-agent-p) (lambda (_) t))
                  ((symbol-function 'completing-read)
                   (lambda (_prompt choices &rest _) (caar choices)))
                  ((symbol-function 'rsr/agent-sessions--terminal-send)
                   (lambda (to text)
                     (should (eq to buf))
                     (should (= 1 (rsr/agent-attachments--unread-count owner)))
                     (setq sent text))))
          (rsr/agent-attachments-bring-in id)
          (should (equal "Open and read https://example.invalid/report (Report)" sent))
          (should (= 0 (rsr/agent-attachments--unread-count owner)))
          (should-not (rsr/agent-attachments--row id))
          (let ((row (rsr/agent-attachments--row stay)))
            (should (equal "Report" (plist-get row :label)))
            (should (plist-get row :read-at))
            (should (eq 'attachment (plist-get row :category)))))))))

(ert-deftest rsr/agent-attachments-store-stopped-or-failed-send-keeps-inbox ()
  (rsr/agent-attachments-test--with-db
    (with-temp-buffer
      (let* ((buf (current-buffer))
             (entry (list :title "Recipient" :session (list :buffer buf :agent-session-id "sid")))
             (id (plist-get (rsr/agent-attachments--attach s 'file "file:report" "Report" 'inbox) :id))
             (before (rsr/agent-attachments--row id))
             (running nil))
        (cl-letf (((symbol-function 'rsr/agent-sessions--live-entries) (lambda () (list entry)))
                  ((symbol-function 'rsr/agent-sessions--prompt-agent-p) (lambda (_) running))
                  ((symbol-function 'rsr/agent-sessions--terminal-send)
                   (lambda (_ text)
                     (should running)
                     (should (equal (format "Read %s (Report)" (file-truename "report")) text))
                     (error "Disconnected"))))
          (should (equal "Recipient is not running; start it, or dismiss"
                         (cadr (should-error (rsr/agent-attachments-bring-in id) :type 'user-error))))
          (setq running t)
          (should (equal "Disconnected" (cadr (should-error (rsr/agent-attachments-bring-in id)))))
          (should (equal before (rsr/agent-attachments--row id))))))))

(ert-deftest rsr/agent-attachments-store-dismiss-and-history ()
  (rsr/agent-attachments-test--with-db
    (write-region "report" nil "report")
    (let* ((owner (rsr/agent-attachments--owner 'workspace w))
           (id (plist-get (rsr/agent-attachments--attach owner 'file "file:report" nil 'inbox) :id))
           (archived (plist-get (rsr/agent-attachments--attach owner 'other "https://example.invalid/old") :id)))
      (rsr/agent-attachments--dismiss id)
      (should (file-exists-p "report"))
      (should-not (rsr/agent-attachments--row id))
      (rsr/agent-workspace--end w)
      (let* ((live (rsr/agent-workspace--create "A"))
             (new (rsr/agent-attachments--owner 'workspace live)))
        (rsr/agent-attachments--attach new 'file "file:report")
        (should (equal (list archived) (mapcar (lambda (row) (plist-get row :id))
                                              (rsr/agent-attachments--history "A"))))))))

(ert-deftest rsr/agent-attachments-store-rekey-session-and-references ()
  (rsr/agent-attachments-test--with-db
    (let* ((dest (rsr/agent-workspace--create "B"))
           (new (rsr/agent-attachments--owner 'session "new"))
           (owner (rsr/agent-attachments--owner 'workspace w))
           (target "file:report")
           (ref (plist-get (rsr/agent-attachments--attach owner 'file target nil 'inbox "sid") :id)))
      (rsr/agent-workspace--member-set "new" dest)
      (rsr/agent-attachments--attach s 'file target "Source label")
      (rsr/agent-attachments--attach new 'file target)
      (rsr/agent-attachments--rekey "sid" "new")
      (should-not (rsr/agent-attachments--rows (list s)))
      (let ((row (car (rsr/agent-attachments--rows (list new)))))
        (should (= dest (plist-get row :workspace-id)))
        (should (equal "Source label" (plist-get row :label))))
      (should (equal "new" (plist-get (rsr/agent-attachments--row ref) :from-key))))))

(provide 'agent-attachments-test)
;;; agent-attachments-test.el ends here

;;;; The kind registry

(defmacro rsr/agent-attachments-test--with-dirs (names &rest body)
  "Bind each of NAMES to a fresh canonical temporary directory around BODY."
  (declare (indent 1))
  `(let ,(mapcar (lambda (name)
                   `(,name (file-name-as-directory
                            (file-truename (make-temp-file ,(format "att-%s-" name) t)))))
                 names)
     (unwind-protect (progn ,@body)
       (dolist (dir (list ,@names)) (delete-directory dir t)))))

(defun rsr/agent-attachments-test--git (dir &rest args)
  "Run git ARGS in DIR, failing the test unless it succeeds."
  (let ((default-directory (file-name-as-directory dir))
        (process-environment (append '("GIT_AUTHOR_NAME=t" "GIT_AUTHOR_EMAIL=t@t"
                                       "GIT_COMMITTER_NAME=t" "GIT_COMMITTER_EMAIL=t@t"
                                       "GIT_CONFIG_GLOBAL=/dev/null")
                                     process-environment)))
    (should (eq 0 (apply #'call-process "git" nil nil nil args)))))

(defun rsr/agent-attachments-test--repo (base)
  "Make REPO/main with a linked worktree REPO/feature under BASE.
Return (MAIN . WORKTREE), canonical directory names."
  (let ((main (expand-file-name "repo/main" base))
        (wt (expand-file-name "repo/feature" base)))
    (make-directory main t)
    (rsr/agent-attachments-test--git main "init" "-q" "-b" "main")
    (write-region "x" nil (expand-file-name "file.txt" main))
    (rsr/agent-attachments-test--git main "add" "file.txt")
    (rsr/agent-attachments-test--git main "commit" "-q" "-m" "init")
    (rsr/agent-attachments-test--git main "worktree" "add" "-q" "-b" "feature" wt)
    (cons (file-name-as-directory (file-truename main))
          (file-name-as-directory (file-truename wt)))))

(defmacro rsr/agent-attachments-test--with-config (plans notes &rest body)
  "Run BODY with PLANS and NOTES as the configured Plans and Notes folders."
  (declare (indent 2))
  `(cl-letf (((symbol-function 'rsr/agent-sessions-config)
              (lambda (key) (pcase key ("PLANS_DIR" (directory-file-name ,plans))
                                       ("NOTES_DIR" (directory-file-name ,notes))))))
     ,@body))

(ert-deftest rsr/agent-attachments-kind-registry ()
  (should (equal '(worktree agent terminal plan codebase issue pr note agenda file other)
                 (mapcar (lambda (k) (plist-get k :kind)) rsr/agent-attachments-kinds)))
  (should (equal '("w" "a" "t" "p" "c" "i" "r" "n" "g" "f" "o")
                 (mapcar (lambda (k) (plist-get k :key)) rsr/agent-attachments-kinds)))
  (dolist (kind rsr/agent-attachments-kinds)
    (should (stringp (plist-get kind :label)))
    (dolist (slot '(:at-point :pick :open :missing-p))
      (should (symbolp (plist-get kind slot)))
      (should (plist-get kind slot)))
    (should (eq kind (rsr/agent-attachments--kind (plist-get kind :kind)))))
  (should-not (rsr/agent-attachments--kind 'nonsense)))

(ert-deftest rsr/agent-attachments-kind-classify-never-resolves-a-remote-path ()
  "Classifying a remote link must not connect: no truename, existence or directory test."
  (rsr/agent-attachments-test--with-db
    (let (touched)
      (dolist (fn '(file-truename file-exists-p file-directory-p file-readable-p))
        (advice-add fn :around
                    (lambda (f file &rest args)
                      (when (and (stringp file) (file-remote-p file))
                        (push (cons fn file) touched))
                      (apply f file args))
                    '((name . remote-guard))))
      (unwind-protect
          (dolist (case '(("file:/ssh:host:/tmp/x.txt" . file)
                          ("file:/ssh:host:/tmp/x.txt::*Head" . note)
                          ("file:/ssh:host:/tmp/dir/" . file)))
            (should (eq (cdr case) (plist-get (rsr/agent-attachments--classify (car case)) :kind))))
        (dolist (fn '(file-truename file-exists-p file-directory-p file-readable-p))
          (advice-remove fn 'remote-guard)))
      (should-not touched))))

(ert-deftest rsr/agent-attachments-kind-classify-rules ()
  (rsr/agent-attachments-test--with-dirs (base plans notes)
    (rsr/agent-attachments-test--with-config plans notes
      (let* ((repo (rsr/agent-attachments-test--repo base))
             (main (car repo)) (wt (cdr repo))
             (org (expand-file-name "todo.org" base))
             (area (expand-file-name "Areas/Craft/" notes)))
        (make-directory (expand-file-name "x" plans))
        (write-region "" nil (expand-file-name "x/plan.org" plans))
        (make-directory area t)
        (write-region "* TODO One\n* Two\n" nil org)
        (dolist (case
                 `(("agent-session:claude::sid::/tmp/" agent "agent-session:claude::sid::/tmp/")
                   ("agent-terminal:keel:abc" terminal "agent-terminal:keel:abc")
                   ("https://linear.app/acme/issue/ENG-1/t" issue "https://linear.app/acme/issue/ENG-1/t")
                   ("https://github.com/o/r/pull/9" pr "https://github.com/o/r/pull/9")
                   ("https://github.com/o/r/issues/9" other "https://github.com/o/r/issues/9")
                   (,(concat "file:" plans "x") plan ,(concat "file:" plans "x/"))
                   (,(concat "file:" plans "x/plan.org") plan ,(concat "file:" plans "x/plan.org"))
                   (,(concat "file:" area "thing.org") agenda ,(concat "file:" area "thing.org"))
                   (,(concat "file:" area "Craft.org") note ,(concat "file:" area "Craft.org"))
                   (,(concat "file:" notes "Resources/x.org") note
                    ,(concat "file:" notes "Resources/x.org"))
                   (,(concat "file:" (directory-file-name wt)) worktree ,(concat "file:" wt))
                   (,(concat "file:" main) codebase ,(concat "file:" main))
                   (,(concat "orgit:" main) codebase ,(concat "file:" main))
                   (,(concat "orgit:" wt) worktree ,(concat "file:" wt))
                   (,(concat "file:" main "file.txt") file ,(concat "file:" main "file.txt"))
                   (,(concat "file:" main "file.txt::42") file ,(concat "file:" main "file.txt"))
                   (,(concat "orgit-rev:" main "::abc") file ,(concat "orgit-rev:" main "::abc"))
                   (,(concat "file:" org "::*One") agenda ,(concat "file:" (file-truename org) "::*One"))
                   (,(concat "file:" org "::*Two") note ,(concat "file:" (file-truename org) "::*Two"))
                   ("man:ls" other "man:ls")
                   ("https://flask.palletsprojects.com/" other "https://flask.palletsprojects.com/")))
          (let ((got (rsr/agent-attachments--classify (car case))))
            (should (equal (list (cadr case) (nth 2 case))
                           (list (plist-get got :kind) (plist-get got :target))))))
        ;; Orgit's default description is the directory with "(magit-status)":
        ;; a checkout is labelled by its repository's name, as the pickers and
        ;; the derived rows label it.  A description someone wrote stays.
        (should (equal (rsr/agent-sessions--repo-name main)
                       (plist-get (rsr/agent-attachments--classify
                                   (format "[[orgit:%s][%s (magit-status)]]" main main))
                                  :label)))
        (should (equal (rsr/agent-attachments--worktree-label wt "feature")
                       (plist-get (rsr/agent-attachments--classify
                                   (format "[[orgit:%s][%s (magit-status)]]" wt wt))
                                  :label)))
        (should (equal "Mine"
                       (plist-get (rsr/agent-attachments--classify
                                   (format "[[orgit:%s][Mine]]" main))
                                  :label)))
        ;; A bracketed Org link carries its description as the label.
        (should (equal "My plan"
                       (plist-get (rsr/agent-attachments--classify
                                   (concat "[[file:" plans "x/][My plan]]"))
                                  :label)))
        (should (equal "Given"
                       (plist-get (rsr/agent-attachments--classify "man:ls" "Given") :label)))
        ;; An id link is read where point is: a TODO heading is agenda.
        (cl-letf (((symbol-function 'org-id-find) #'ignore))
         (with-temp-buffer
          (insert "* TODO Task\n")
          (org-mode)
          (goto-char (point-min))
          (should (eq 'agenda (plist-get (rsr/agent-attachments--classify "id:ABC") :kind))))
        (with-temp-buffer
          (insert "* Plain\n")
          (org-mode)
          (goto-char (point-min))
          (should (eq 'note (plist-get (rsr/agent-attachments--classify "id:ABC") :kind)))))))))

(defun rsr/agent-attachments-test--shell (id)
  "A live shell buffer registered under terminal ID."
  (let ((buf (generate-new-buffer (format " *att-shell-%s*" id))))
    (puthash id buf rsr/agent-session-id->buffer)
    (with-current-buffer buf (setq-local rsr/agent-session-id id))
    buf))

(ert-deftest rsr/agent-attachments-kind-thing-in-a-terminal ()
  (rsr/agent-attachments-test--with-db
    (rsr/agent-attachments-test--with-dirs (dir)
      (let ((shell (rsr/agent-attachments-test--shell "t9"))
            (agent (generate-new-buffer " *att-agent*")))
        (unwind-protect
            (progn
              (with-current-buffer shell (setq default-directory dir))
              (with-current-buffer shell
                (should (equal (list :kind 'terminal :target "agent-terminal:t9"
                                     :label (buffer-name shell))
                               (rsr/agent-attachments--thing-at-point))))
              (with-current-buffer agent (setq default-directory dir))
              (let ((session (list :buffer agent :agent-type "claude" :agent-session-id "sid1"
                                   :worktree-path dir)))
                (puthash "t1" agent rsr/agent-session-id->buffer)
                (puthash "t1" session rsr/agent-sessions)
                (with-current-buffer agent (setq-local rsr/agent-session-id "t1"))
                (unwind-protect
                    (with-current-buffer agent
                      (let ((thing (rsr/agent-attachments--thing-at-point)))
                        (should (eq 'agent (plist-get thing :kind)))
                        (should (equal (format "agent-session:claude::sid1::%s" dir)
                                       (plist-get thing :target)))))
                  (remhash "t1" rsr/agent-session-id->buffer)
                  (remhash "t1" rsr/agent-sessions))))
          (remhash "t9" rsr/agent-session-id->buffer)
          (mapc #'kill-buffer (list shell agent)))))))

(ert-deftest rsr/agent-attachments-kind-org-link-of-a-shell ()
  "`org-store-link' in a shell terminal gives agent-terminal:ID; following it shows the buffer."
  (rsr/agent-attachments-test--with-db
    (let ((shell (rsr/agent-attachments-test--shell "t8"))
          (org-link-parameters (copy-tree org-link-parameters))
          shown)
      (unwind-protect
          (progn
            (rsr/agent-sessions--register-org-links)
            (with-current-buffer shell
              (let ((stored (org-store-link nil)))
                (should (string-match "\\[\\[agent-terminal:t8\\]" stored))))
            (cl-letf (((symbol-function 'rsr/agent-sessions--show-terminal)
                       (lambda (buf &rest _) (setq shown buf))))
              (org-link-open-from-string "agent-terminal:t8"))
            (should (eq shown shell))
            (should-error (org-link-open-from-string "agent-terminal:gone")
                          :type 'user-error))
        (remhash "t8" rsr/agent-session-id->buffer)
        (kill-buffer shell)))))

(defmacro rsr/agent-attachments-test--with-dashboard (&rest body)
  "Run BODY in a dashboard buffer, with empty folder caches and no live entries."
  (declare (indent 0))
  `(let ((rsr/agent-sessions--folders-loaded-p nil)
         (rsr/agent-sessions--folders nil)
         (rsr/agent-sessions--folder-assignments nil)
         (rsr/agent-sessions--workspace-assignments nil)
         (rsr/agent-sessions--order nil)
         (rsr/agent-sessions--notes nil)
         (rsr/agent-sessions--states nil)
         (rsr/agent-sessions-icons nil)
         (dashboard (generate-new-buffer " *att-dashboard*")))
     (unwind-protect (with-current-buffer dashboard (rsr/agent-sessions-mode) ,@body)
       (kill-buffer dashboard))))

(defun rsr/agent-attachments-test--goto (type &optional value)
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

(ert-deftest rsr/agent-attachments-kind-thing-on-the-dashboard ()
  (rsr/agent-attachments-test--with-db
    (rsr/agent-attachments-test--with-dirs (base)
      (let* ((main (car (rsr/agent-attachments-test--repo base)))
             (ws (rsr/agent-workspace--for-home main))
             (terminal (generate-new-buffer " *att-terminal*"))
             (session (list :buffer terminal :agent-session-id "sid1" :agent-type "codex"
                            :status 'stopped :repo "repo" :repo-root main :worktree-path main))
             (entries (list (list :id "t1" :session session :title "Task")))
             folder)
        (unwind-protect
            (progn
              (puthash "t1" terminal rsr/agent-session-id->buffer)
              (puthash "t1" session rsr/agent-sessions)
              (with-current-buffer terminal (setq-local rsr/agent-session-id "t1"))
              (rsr/agent-attachments-test--with-dashboard
                (setq folder (rsr/agent-sessions--folder-create "Task" ws))
                (rsr/agent-workspace--member-set "sid1" ws (plist-get folder :id))
                (cl-letf (((symbol-function 'rsr/agent-sessions--live-entries)
                           (lambda () entries)))
                  (rsr/agent-sessions--refresh)
                  (rsr/agent-attachments-test--goto 'rsr/agent-session-row)
                  (let ((thing (rsr/agent-attachments--thing-at-point)))
                    (should (eq 'agent (plist-get thing :kind)))
                    (should (equal (format "agent-session:codex::sid1::%s" main)
                                   (plist-get thing :target))))
                  (rsr/agent-attachments-test--goto 'rsr/agent-session-workspace)
                  (let ((thing (rsr/agent-attachments--thing-at-point)))
                    (should (eq 'codebase (plist-get thing :kind)))
                    (should (equal (concat "file:" main) (plist-get thing :target))))
                  (rsr/agent-attachments-test--goto 'rsr/agent-session-folder
                                                    (plist-get folder :id))
                  (should-not (rsr/agent-attachments--thing-at-point)))))
          (remhash "t1" rsr/agent-session-id->buffer)
          (remhash "t1" rsr/agent-sessions)
          (kill-buffer terminal))))))

(ert-deftest rsr/agent-attachments-kind-missing ()
  (rsr/agent-attachments-test--with-db
    (rsr/agent-attachments-test--with-dirs (dir)
      (let ((shell (rsr/agent-attachments-test--shell "t7"))
            (file (expand-file-name "here.txt" dir)))
        (unwind-protect
            (progn
              (write-region "" nil file)
              (cl-flet ((missing (kind target) (rsr/agent-attachments--missing-p
                                                (list :kind kind :target target))))
                (should-not (missing 'file (concat "file:" file)))
                (should (missing 'file (concat "file:" dir "gone.txt::*H")))
                (should-not (missing 'plan (concat "file:" dir)))
                (should-not (missing 'issue "https://linear.app/a/issue/E-1"))
                (should-not (missing 'terminal "agent-terminal:t7"))
                (should (missing 'terminal "agent-terminal:t-dead"))
                (should (missing 'terminal "agent-terminal:keel:nowhere"))
                (should (missing 'agent "agent-session:claude::unknown::/tmp/"))
                ;; A resumed pane is already live, even before its first agent hook.
                (with-current-buffer shell (setq-local rsr/agent-session--resuming-session-id "resuming"))
                (should-not (missing 'agent "agent-session:claude::resuming::/tmp/"))
                ;; An agent the log knows is not missing, running or not.
                (sqlite-execute (rsr/agent-sessions--db)
                                "INSERT INTO sessions (emacs_sid, agent_type, agent_sid, worktree, opened_at)
                                 VALUES ('e', 'claude', 'logged', '/tmp', 1)")
                (should-not (missing 'agent "agent-session:claude::logged::/tmp/"))))
          (remhash "t7" rsr/agent-session-id->buffer)
          (kill-buffer shell))))))

(ert-deftest rsr/agent-attachments-kind-open-stamps-and-reads ()
  (rsr/agent-attachments-test--with-db
    (let ((opened nil)
          (plain (plist-get (rsr/agent-attachments--attach
                             s 'other "https://example.invalid/a" "A") :id))
          (sent (plist-get (rsr/agent-attachments--attach
                            s 'other "https://example.invalid/b" "B" 'inbox "sender") :id)))
      (cl-letf (((symbol-function 'browse-url) (lambda (url &rest _) (push url opened)))
                ((symbol-function 'rsr/agent-workspace--before-jump) #'ignore))
        (should (rsr/agent-attachments--open (rsr/agent-attachments--row plain)))
        (let ((row (rsr/agent-attachments--row plain)))
          (should (plist-get row :visited-at))
          (should-not (plist-get row :read-at)))
        (should (rsr/agent-attachments--open (rsr/agent-attachments--row sent)))
        (let ((row (rsr/agent-attachments--row sent)))
          (should (plist-get row :visited-at))
          (should (plist-get row :read-at)))
        (should (equal '("https://example.invalid/b" "https://example.invalid/a") opened))
        ;; Quitting the opener stamps nothing.
        (let ((quiet (plist-get (rsr/agent-attachments--attach
                                 s 'other "https://example.invalid/c") :id)))
          (cl-letf (((symbol-function 'browse-url) (lambda (&rest _) (signal 'quit nil))))
            (should (eq 'quit (condition-case nil
                                  (rsr/agent-attachments--open (rsr/agent-attachments--row quiet))
                                (quit 'quit)))))
          (should-not (plist-get (rsr/agent-attachments--row quiet) :visited-at)))
        ;; A derived row (no id) opens and stamps nothing.
        (should (rsr/agent-attachments--open
                 (list :id nil :derived t :kind 'other :target "https://example.invalid/d")))))))

(ert-deftest rsr/agent-attachments-kind-open-by-kind ()
  (rsr/agent-attachments-test--with-db
    (rsr/agent-attachments-test--with-dirs (base)
      (let* ((repo (rsr/agent-attachments-test--repo base))
             (main (car repo))
             (file (expand-file-name "note.org" base))
             calls)
        (write-region "hello" nil file)
        (sqlite-execute (rsr/agent-sessions--db)
                        "INSERT INTO sessions (emacs_sid, agent_type, agent_sid, worktree, opened_at)
                         VALUES ('e', 'claude', 's', '/tmp', 1)")
        (cl-letf (((symbol-function 'rsr/agent-workspace--before-jump) #'ignore)
                  ((symbol-function 'dired) (lambda (d &rest _) (push (list 'dired d) calls)))
                  ((symbol-function 'magit-status) (lambda (d &rest _) (push (list 'magit d) calls)))
                  ((symbol-function 'rsr/agent-sessions--org-follow-link)
                   (lambda (l &rest _) (push (list 'agent l) calls)))
                  ((symbol-function 'rsr/agent-sessions--show-terminal)
                   (lambda (b &rest _) (push (list 'terminal b) calls)))
                  ((symbol-function 'rsr/agent-sessions--open-url)
                   (lambda (url kind &rest _) (push (list 'url url kind) calls))))
          (let ((shell (rsr/agent-attachments-test--shell "t5")))
            (unwind-protect
                (progn
                  (rsr/agent-attachments--open (list :kind 'plan :target (concat "file:" base)))
                  (rsr/agent-attachments--open (list :kind 'codebase :target (concat "file:" main)))
                  (rsr/agent-attachments--open (list :kind 'agent :target "agent-session:claude::s::/tmp/"))
                  (rsr/agent-attachments--open (list :kind 'terminal :target "agent-terminal:t5"))
                  (rsr/agent-attachments--open (list :kind 'issue :target "https://linear.app/a/issue/E-1"))
                  (rsr/agent-attachments--open (list :kind 'pr :target "https://github.com/o/r/pull/1"))
                  (should (equal `((url "https://github.com/o/r/pull/1" pr)
                                   (url "https://linear.app/a/issue/E-1" issue)
                                   (terminal ,shell)
                                   (agent "agent-session:claude::s::/tmp/")
                                   (magit ,main)
                                   (dired ,base))
                                 calls))
                  ;; A file opens in the selected window with find-file.
                  (rsr/agent-attachments--open (list :kind 'file :target (concat "file:" file)))
                  (should (equal file (buffer-file-name))))
              (when (get-file-buffer file) (kill-buffer (get-file-buffer file)))
              (remhash "t5" rsr/agent-session-id->buffer)
              (kill-buffer shell))))))))

(ert-deftest rsr/agent-attachments-kind-open-agent-shows-only-that-pane ()
  "A live agent opens its one pane, never its keel split set (R5)."
  (rsr/agent-attachments-test--with-db
    (let ((pane (generate-new-buffer " *att-pane*"))
          calls)
      (dolist (sid '("s1" "gone"))
        (sqlite-execute (rsr/agent-sessions--db)
                        "INSERT INTO sessions (emacs_sid, agent_type, agent_sid, worktree, opened_at)
                         VALUES ('e', 'claude', ?, '/tmp', 1)" (list sid)))
      (unwind-protect
          (cl-letf (((symbol-function 'rsr/agent-workspace--before-jump) #'ignore)
                    ((symbol-function 'rsr/agent-sessions--buffer-for-agent-session)
                     (lambda (sid) (and (equal sid "s1") pane)))
                    ((symbol-function 'rsr/agent-keel-pane-p) (lambda (&optional _) t))
                    ((symbol-function 'rsr/agent-keel--show-here)
                     (lambda (&rest _) (push 'show-here calls)))
                    ((symbol-function 'rsr/agent-keel-show)
                     (lambda (&rest _) (push 'keel-show-brings-set calls)))
                    ((symbol-function 'rsr/agent-session--clear-attention) #'ignore)
                    ((symbol-function 'rsr/agent-sessions--mark-on-screen-soon) #'ignore)
                    ((symbol-function 'rsr/agent-session-start)
                     (lambda (&rest _) (push 'resumed calls))))
            (rsr/agent-attachments--open
             (list :kind 'agent :target "agent-session:claude::s1::/tmp/"))
            (should (equal '(show-here) calls))
            ;; An agent with no live buffer is resumed as before.
            (setq calls nil)
            (rsr/agent-attachments--open
             (list :kind 'agent :target "agent-session:claude::gone::/tmp/"))
            (should (equal '(resumed) calls)))
        (kill-buffer pane)))))

(ert-deftest rsr/agent-attachments-open-leaves-the-dashboards-side-window ()
  "A note or a folder is opened from the window beside the dashboard's side window."
  (rsr/agent-attachments-test--with-db
    (rsr/agent-attachments-test--with-dirs (base)
      (let ((file (expand-file-name "n.txt" base)) calls)
        (write-region "x" nil file)
        (cl-letf (((symbol-function 'rsr/agent-workspace--before-jump) #'ignore)
                  ((symbol-function 'rsr/agent-workflow--select-main-window)
                   (lambda () (push 'select calls)))
                  ((symbol-function 'org-link-open-from-string)
                   (lambda (&rest _) (push 'open calls)))
                  ((symbol-function 'rsr/agent-workflow--open-dir)
                   (lambda (&rest args) (push args calls))))
          (rsr/agent-attachments--open (list :kind 'note :target (concat "file:" file)))
          (should (equal '(open select) calls))
          (setq calls nil)
          (rsr/agent-attachments--open (list :kind 'plan :target (concat "file:" base)))
          (should (equal (list (list "plans" base)) calls)))))))

(ert-deftest rsr/agent-attachments-open-honours-the-other-window-prefix ()
  "C-x 4 4 before an open shows the file in another window; otherwise this one."
  (rsr/agent-attachments-test--with-db
    (rsr/agent-attachments-test--with-dirs (base)
      (let ((file (expand-file-name "n.txt" base))
            (row nil))
        (write-region "x" nil file)
        (setq row (list :kind 'file :target (concat "file:" file)))
        (cl-letf (((symbol-function 'rsr/agent-workspace--before-jump) #'ignore))
          (unwind-protect
              (save-window-excursion
                (delete-other-windows)
                (let ((window (selected-window)))
                  (rsr/agent-attachments--open row)
                  (should (eq window (selected-window)))
                  (should (equal file (buffer-file-name (window-buffer window))))
                  (switch-to-buffer (get-buffer-create "*att-scratch*"))
                  (delete-other-windows)
                  (other-window-prefix)
                  (rsr/agent-attachments--open row)
                  (should-not (eq window (selected-window)))
                  (should (= 2 (length (window-list))))))
            (when (get-file-buffer file) (kill-buffer (get-file-buffer file)))
            (when (get-buffer "*att-scratch*") (kill-buffer "*att-scratch*"))))))))

(ert-deftest rsr/agent-attachments-kind-missing-opens-nothing ()
  (rsr/agent-attachments-test--with-db
    (let ((id (plist-get (rsr/agent-attachments--attach s 'file "file:/nonexistent/zzz.txt") :id)))
      (should-not (rsr/agent-attachments--open (rsr/agent-attachments--row id)))
      (should-not (plist-get (rsr/agent-attachments--row id) :visited-at)))))

(ert-deftest rsr/agent-attachments-kind-open-url ()
  "One opener for links: a Linear issue to its heading, anything else to the browser."
  (let (calls)
    (cl-letf (((symbol-function 'rsr/agent-sessions--show-linear-heading)
               (lambda (url _display) (push (list 'heading url) calls)))
              ((symbol-function 'browse-url) (lambda (url &rest _) (push (list 'browse url) calls))))
      (rsr/agent-sessions--open-url "https://linear.app/a/issue/ENG-1/x" 'issue)
      (rsr/agent-sessions--open-url "https://linear.app/a/issue/ENG-2/x" "linear"
                                    (lambda (url) (push (list 'app url) calls)))
      (rsr/agent-sessions--open-url "https://github.com/o/r/pull/3" 'pr)
      (rsr/agent-sessions--open-url "https://linear.app/a/" 'issue)
      (should (equal '((browse "https://linear.app/a/")
                       (browse "https://github.com/o/r/pull/3")
                       (app "https://linear.app/a/issue/ENG-2/x")
                       (heading "https://linear.app/a/issue/ENG-1/x"))
                     calls)))))

;;;; The pickers

(defvar rsr/agent-attachments-test--offered nil
  "The candidates the last stubbed `completing-read' was offered.")

(defmacro rsr/agent-attachments-test--choosing (regexp &rest body)
  "Run BODY with `completing-read' taking the first candidate matching REGEXP.
The candidates it was offered are left in `rsr/agent-attachments-test--offered'."
  (declare (indent 1))
  `(progn
     (cl-letf (((symbol-function 'completing-read)
                (lambda (_prompt table &rest _)
                  (setq rsr/agent-attachments-test--offered (all-completions "" table))
                  (or (seq-find (lambda (line) (string-match-p ,regexp line)) rsr/agent-attachments-test--offered)
                      (ert-fail (format "No candidate matches %S among %S" ,regexp rsr/agent-attachments-test--offered))))))
       ,@body)))

(ert-deftest rsr/agent-attachments-pick-plan ()
  (rsr/agent-attachments-test--with-db
    (rsr/agent-attachments-test--with-dirs (plans other)
      (let ((rsr/agent-workflow-plans-directory plans))
        (make-directory (expand-file-name "task-a" plans))
        (write-region "" nil (expand-file-name "task-a/plan.org" plans))
        (let ((thing (rsr/agent-attachments-test--choosing "\\`task-a\\'"
                       (rsr/agent-attachments--read-new-item 'plan s))))
          (should (member "task-a" rsr/agent-attachments-test--offered))
          (should (member "[a file…]" rsr/agent-attachments-test--offered))
          (should (equal (list 'plan (concat "file:" plans "task-a/") "task-a")
                         (list (plist-get thing :kind) (plist-get thing :target)
                               (plist-get thing :label)))))
        (let ((file (expand-file-name "loose.org" other)))
          (write-region "" nil file)
          (cl-letf (((symbol-function 'read-file-name) (lambda (&rest _) file)))
            (let ((thing (rsr/agent-attachments-test--choosing "file…"
                           (rsr/agent-attachments--read-new-item 'plan s))))
              (should (eq 'plan (plist-get thing :kind)))
              (should (equal (concat "file:" file) (plist-get thing :target))))))))))

(ert-deftest rsr/agent-attachments-pick-codebase-and-worktree ()
  (rsr/agent-attachments-test--with-db
    (rsr/agent-attachments-test--with-dirs (base plain)
      (let* ((repo (rsr/agent-attachments-test--repo base))
             (main (car repo)) (wt (cdr repo))
             (projectile-known-projects (list wt plain))
             (home (rsr/agent-workspace--create "Home" main))
             (owner (rsr/agent-attachments--owner 'workspace home)))
        ;; The worktree is rsr/agent-attachments-test--offered as its main checkout, once; a plain
        ;; directory is no checkout; the workspace's home is there too.
        (let ((thing (rsr/agent-attachments-test--choosing "main"
                       (rsr/agent-attachments--read-new-item 'codebase owner))))
          (should (= 1 (length (seq-filter (lambda (l) (string-search main l)) rsr/agent-attachments-test--offered))))
          (should-not (seq-find (lambda (l) (string-search "feature" l)) rsr/agent-attachments-test--offered))
          (should-not (seq-find (lambda (l) (string-search plain l)) rsr/agent-attachments-test--offered))
          (should (member "[a path…]" rsr/agent-attachments-test--offered))
          (should (equal (list 'codebase (concat "file:" main))
                         (list (plist-get thing :kind) (plist-get thing :target)))))
        ;; The worktree picker lists the owner's linked worktrees, not the main checkout.
        (let ((thing (rsr/agent-attachments-test--choosing "feature"
                       (rsr/agent-attachments--read-new-item 'worktree owner))))
          (should (= 1 (length rsr/agent-attachments-test--offered)))
          (should (string-match-p "\\`feature (feature)\\'" (car rsr/agent-attachments-test--offered)))
          (should (equal (list 'worktree (concat "file:" wt))
                         (list (plist-get thing :kind) (plist-get thing :target)))))
        ;; A typed path.
        (cl-letf (((symbol-function 'read-directory-name) (lambda (&rest _) main)))
          (let ((thing (rsr/agent-attachments-test--choosing "path…"
                         (rsr/agent-attachments--read-new-item 'codebase owner))))
            (should (equal (concat "file:" main) (plist-get thing :target)))))))))

(ert-deftest rsr/agent-attachments-pick-worktree-without-a-home-asks-for-the-codebase ()
  (rsr/agent-attachments-test--with-db
    (rsr/agent-attachments-test--with-dirs (base)
      (let* ((repo (rsr/agent-attachments-test--repo base))
             (asked nil))
        (cl-letf (((symbol-function 'rsr/agent-attachments--pick-codebase)
                   (lambda (_owner) (setq asked t)
                     (list :kind 'codebase :target (concat "file:" (car repo))))))
          (let ((thing (rsr/agent-attachments-test--choosing "feature"
                         (rsr/agent-attachments--read-new-item 'worktree s))))
            (should asked)
            (should (equal (concat "file:" (cdr repo)) (plist-get thing :target)))))))))

(ert-deftest rsr/agent-attachments-pick-agents-and-shells ()
  (rsr/agent-attachments-test--with-db
    (let* ((self (generate-new-buffer " *att-self*"))
           (other (generate-new-buffer " *att-other*"))
           (shell (rsr/agent-attachments-test--shell "t3"))
           (mk (lambda (buf sid)
                 (list :buffer buf :agent-session-id sid :agent-type "claude" :worktree-path "/tmp/")))
           (entries (list (list :id "t1" :title "Me" :session (funcall mk self "sid"))
                          (list :id "t2" :title "Other" :session (funcall mk other "sid2"))
                          (list :id "t3" :title "A shell"
                                :session (list :buffer shell))
                          (list :id "t4" :title "Lost" :lost t
                                :session (list :buffer nil :agent-session-id "gone")))))
      (unwind-protect
          (cl-letf (((symbol-function 'rsr/agent-sessions--live-entries) (lambda () entries)))
            ;; The owner itself ("sid") is never rsr/agent-attachments-test--offered.
            (let ((thing (rsr/agent-attachments-test--choosing "Other"
                           (rsr/agent-attachments--read-new-item 'agent s))))
              (should (= 1 (length rsr/agent-attachments-test--offered)))
              (should (eq 'agent (plist-get thing :kind)))
              (should (equal "agent-session:claude::sid2::/tmp/" (plist-get thing :target)))
              (should (equal "Other" (plist-get thing :label))))
            (let ((thing (rsr/agent-attachments-test--choosing "shell"
                           (rsr/agent-attachments--read-new-item 'terminal s))))
              (should (= 1 (length rsr/agent-attachments-test--offered)))
              (should (equal (list 'terminal "agent-terminal:t3")
                             (list (plist-get thing :kind) (plist-get thing :target)))))
            (rsr/agent-attachments-test--choosing "shell"
              (rsr/agent-attachments--read-new-item 'both s))
            (should (= 2 (length rsr/agent-attachments-test--offered))))
        (remhash "t3" rsr/agent-session-id->buffer)
        (mapc #'kill-buffer (list self other shell))))))

(ert-deftest rsr/agent-attachments-pick-agenda-and-note ()
  (rsr/agent-attachments-test--with-db
    (rsr/agent-attachments-test--with-dirs (dir notes)
      (let* ((file (expand-file-name "todo.org" dir))
             (note (expand-file-name "idea.org" notes)))
        (write-region "* TODO One\n** Sub\n* DONE Closed\n* Plain\n* TODO Two\n" nil file)
        (write-region "x" nil note)
        (unwind-protect
            (cl-letf (((symbol-function 'org-agenda-files) (lambda (&rest _) (list file)))
                      ((symbol-function 'org-id-find) #'ignore))
              (let ((thing (rsr/agent-attachments-test--choosing "One"
                             (rsr/agent-attachments--read-new-item 'agenda s))))
                (should (equal '("todo.org / One" "todo.org / Two") rsr/agent-attachments-test--offered))
                (should (equal (list 'agenda (concat "file:" (file-truename file) "::*One"))
                               (list (plist-get thing :kind) (plist-get thing :target))))
                (should (equal "One" (plist-get thing :label))))
              ;; A note: files under NOTES_DIR without org-roam.
              (rsr/agent-attachments-test--with-config dir notes
                (cl-letf (((symbol-function 'read-file-name) (lambda (&rest _) note)))
                  (let ((thing (rsr/agent-attachments--read-new-item 'note s)))
                    (should (eq 'note (plist-get thing :kind)))
                    (should (equal (concat "file:" (file-truename note)) (plist-get thing :target)))))
                ;; With org-roam loaded, its node reader decides.
                (cl-letf (((symbol-function 'org-roam-node-read) (lambda (&rest _) 'node))
                          ((symbol-function 'org-roam-node-id) (lambda (_) "ID-1"))
                          ((symbol-function 'org-roam-node-title) (lambda (_) "An idea"))
                          ((symbol-function 'featurep)
                           (let ((orig (symbol-function 'featurep)))
                             (lambda (f &rest r) (or (eq f 'org-roam) (apply orig f r))))))
                  (let ((thing (rsr/agent-attachments--read-new-item 'note s)))
                    (should (equal (list 'note "id:ID-1" "An idea")
                                   (list (plist-get thing :kind) (plist-get thing :target)
                                         (plist-get thing :label))))))))
          (when (get-file-buffer file) (kill-buffer (get-file-buffer file))))))))

(ert-deftest rsr/agent-attachments-pick-urls-files-and-other ()
  (rsr/agent-attachments-test--with-db
    (rsr/agent-attachments-test--with-dirs (dir)
      ;; A typed Linear URL comes back as kind issue; one that is not Linear is refused.
      (cl-letf (((symbol-function 'read-string)
                 (lambda (&rest _) "https://linear.app/acme/issue/ENG-2/x")))
        (let ((thing (rsr/agent-attachments--read-new-item 'issue s)))
          (should (equal (list 'issue "https://linear.app/acme/issue/ENG-2/x")
                         (list (plist-get thing :kind) (plist-get thing :target))))))
      (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "https://example.invalid/x")))
        (should-error (rsr/agent-attachments--read-new-item 'issue s) :type 'user-error)
        (should-error (rsr/agent-attachments--read-new-item 'pr s) :type 'user-error))
      (cl-letf (((symbol-function 'read-string)
                 (lambda (&rest _) "https://github.com/o/r/pull/4")))
        (should (eq 'pr (plist-get (rsr/agent-attachments--read-new-item 'pr s) :kind))))
      (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "")))
        (should-not (rsr/agent-attachments--read-new-item 'pr s)))
      ;; A file is read at the owner's directory: the workspace's home.
      (let* ((home (rsr/agent-workspace--create "Home" dir))
             (owner (rsr/agent-attachments--owner 'workspace home))
             (file (expand-file-name "f.txt" dir))
             start)
        (write-region "" nil file)
        (cl-letf (((symbol-function 'read-file-name)
                   (lambda (_prompt directory &rest _) (setq start directory) file)))
          (let ((thing (rsr/agent-attachments--read-new-item 'file owner)))
            (should (equal dir (file-name-as-directory start)))
            (should (equal (list 'file (concat "file:" file))
                           (list (plist-get thing :kind) (plist-get thing :target))))))
        ;; A directory picked as a file stays a file, whatever it looks like.
        (cl-letf (((symbol-function 'read-file-name) (lambda (&rest _) dir)))
          (should (eq 'file (plist-get (rsr/agent-attachments--read-new-item 'file owner) :kind)))))
      ;; Other: a typed link, or a stored one.
      (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "man:ls")))
        (let ((thing (rsr/agent-attachments--read-new-item 'other s)))
          (should (equal (list 'other "man:ls")
                         (list (plist-get thing :kind) (plist-get thing :target)))))))))

(ert-deftest rsr/agent-attachments-pick-quit-returns-nil-and-writes-nothing ()
  (rsr/agent-attachments-test--with-db
    (rsr/agent-attachments-test--with-dirs (base)
      (let* ((repo (rsr/agent-attachments-test--repo base))
             (home (rsr/agent-workspace--create "Home" (car repo)))
             (owner (rsr/agent-attachments--owner 'workspace home))
             (todo (expand-file-name "todo.org" base))
             (buf (generate-new-buffer " *att-quit*"))
             (entries (list (list :id "q1" :title "Other"
                                  :session (list :buffer buf :agent-session-id "sid2"
                                                 :agent-type "claude" :worktree-path "/tmp/"))
                            (list :id "q2" :title "Shell" :session (list :buffer buf)))))
        (write-region "* TODO One\n" nil todo)
        (unwind-protect
            (cl-letf (((symbol-function 'org-agenda-files) (lambda (&rest _) (list todo)))
                      ((symbol-function 'rsr/agent-sessions--live-entries) (lambda () entries)))
              (let ((before (rsr/agent-attachments--rows (list owner))))
                (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) (signal 'quit nil)))
                          ((symbol-function 'read-string) (lambda (&rest _) (signal 'quit nil)))
                          ((symbol-function 'read-file-name) (lambda (&rest _) (signal 'quit nil)))
                          ((symbol-function 'read-directory-name) (lambda (&rest _) (signal 'quit nil))))
                  (dolist (kind '(plan codebase worktree agent terminal both agenda note
                                       issue pr file other))
                    (should-not (rsr/agent-attachments--read-new-item kind owner))))
                (should (equal before (rsr/agent-attachments--rows (list owner))))))
          (when (get-file-buffer todo) (kill-buffer (get-file-buffer todo)))
          (kill-buffer buf))))))

(ert-deftest rsr/agent-attachments-pick-read-groups-and-repeats ()
  "The shared reader: groups, a repeated line gets (N), the default is first."
  (let ((groups '(("one" ("same" . 1) ("other" . 2)) ("two" ("same" . 3))))
        rsr/agent-attachments-test--offered)
    (cl-letf (((symbol-function 'completing-read)
               (lambda (_p table &rest args)
                 (should (eq 'agent-attachment-choice
                             (completion-metadata-get (completion-metadata "" table nil) 'category)))
                 (setq rsr/agent-attachments-test--offered (all-completions "" table))
                 (should (equal "same (2)" (nth 4 args)))
                 "same (2)")))
      (should (= 3 (rsr/agent-attachments--read "Pick: " groups nil 3)))
      (should (equal '("same (2)" "same" "other") rsr/agent-attachments-test--offered)))))

;;;; The level at point and the picker

(defmacro rsr/agent-attachments-test--with-tree (&rest body)
  "Run BODY with workspace W (\"A\"), folder F in it, agent A1 (\"sid\") in F and
agent A2 (\"sid2\") in F; `f' is F's owner, `a1' and `a2' the agents' owners."
  (declare (indent 0))
  `(rsr/agent-attachments-test--with-db
     (let* ((f (rsr/agent-attachments-test--folder w))
            (a1 s)
            (a2 (rsr/agent-attachments--owner 'session "sid2"))
            (rsr/agent-workspace-current w))
       (rsr/agent-workspace--member-set "sid" w (rsr/agent-attachments--owner-id f))
       (rsr/agent-workspace--member-set "sid2" w (rsr/agent-attachments--owner-id f))
       (ignore a1 a2)
       ,@body)))

(defun rsr/agent-attachments-test--inspect (command &optional choose)
  "Run COMMAND and capture the real completion table and its annotations.
CHOOSE takes the candidates and may select one or invoke a prompt-local key."
  (let (picker (minibuffer-setup-hook nil) (rsr/agent-sessions-icons nil))
    (cl-letf (((symbol-function 'rsr/agent-sessions--picker-consult-p) #'ignore)
              ((symbol-function 'completing-read)
               (lambda (prompt table &rest _)
                 (let* ((metadata (completion-metadata "" table nil))
                        (category (completion-metadata-get metadata 'category))
                        (candidates (all-completions "" table))
                        (affix (completion-metadata-get metadata 'affixation-function)))
                   (setq picker (list :prompt prompt :category category :candidates candidates
                                      :affixes (funcall affix candidates)))
                   (if choose (funcall choose candidates) "")))))
      (funcall command))
    picker))

(defmacro rsr/agent-attachments-test--inspect-picker (&rest body)
  `(rsr/agent-attachments-test--inspect (lambda () ,@body)))

(defun rsr/agent-attachments-test--inspect-search (command &optional choose)
  "Run COMMAND and inspect its search line and real completion candidates.
If CHOOSE is supplied, select the candidate it returns."
  (let (picker (rsr/agent-sessions-icons nil))
    (cl-letf (((symbol-function 'rsr/agent-search--read)
               (lambda (line)
                 (rsr/agent-search--scope (rsr/agent-search--path (rsr/agent-search--parse line)))
                 (let* ((table #'rsr/agent-search--table)
                        (metadata (completion-metadata line table nil))
                        (candidates (all-completions line table))
                        (affix (completion-metadata-get metadata 'affixation-function)))
                   (setq picker (list :prompt line :category (completion-metadata-get metadata 'category)
                                      :candidates candidates :affixes (funcall affix candidates)))
                   (when-let ((candidate (and choose (funcall choose candidates))))
                     (rsr/agent-search--lookup (concat line candidate) nil line))))))
      (funcall command))
    picker))

(defun rsr/agent-attachments-test--search-at (owner &rest filters)
  "Inspect search at OWNER with FILTERS."
  (rsr/agent-attachments-test--inspect-search
   (lambda () (rsr/agent-search (rsr/agent-search--line owner filters)))))

(defun rsr/agent-attachments-test--labels (picker)
  "Return just the attachment labels in the captured search PICKER."
  (delq nil (mapcar (lambda (candidate) (plist-get (rsr/agent-search--value candidate) :label))
                   (plist-get picker :candidates))))

(defun rsr/agent-attachments-test--picker-text (picker)
  "The prompt and affixed candidates captured in PICKER."
  (concat (plist-get picker :prompt) "\n"
          (mapconcat (lambda (item) (concat (nth 1 item) (car item) (nth 2 item)))
                     (plist-get picker :affixes) "\n")))

(defun rsr/agent-attachments-test--candidate (regexp candidates)
  (or (seq-find (lambda (s) (string-match-p regexp s)) candidates)
      (ert-fail (list :missing regexp :candidates candidates))))

(defun rsr/agent-attachments-test--act (picker regexp key)
  "Invoke action KEY on the candidate matching REGEXP in PICKER."
  (let* ((map (if (eq (plist-get picker :category) 'agent-attachment-history)
                  rsr/agent-attachments-history-action-map
                rsr/agent-attachments-action-map))
         (rows (seq-filter (lambda (s) (get-text-property 0 'rsr/agent-attachment-row s))
                           (plist-get picker :candidates)))
         (target (rsr/agent-attachments-test--candidate regexp rows)))
    (funcall (keymap-lookup map key) target)))

(defun rsr/agent-attachments-test--prompt-key (key)
  "In a simulated minibuffer, run KEY from the current reader's setup hook."
  (with-temp-buffer
    (run-hooks 'minibuffer-setup-hook)
    (call-interactively (key-binding (kbd key)))))

(ert-deftest rsr/agent-attachments-list-level-in-a-terminal-and-by-default ()
  (rsr/agent-attachments-test--with-tree
    (let ((buf (generate-new-buffer " *att-a1*"))
          (rsr/agent-workspace-current nil))
      (unwind-protect
          (progn
            (puthash "t1" buf rsr/agent-session-id->buffer)
            (puthash "t1" (list :buffer buf :agent-session-id "sid" :agent-type "claude"
                                :worktree-path "/tmp/")
                     rsr/agent-sessions)
            (with-current-buffer buf (setq-local rsr/agent-session-id "t1")
                                 (should (equal a1 (rsr/agent-attachments--level))))
            ;; Elsewhere: the current workspace, else nothing.
            (with-temp-buffer
              (should-not (rsr/agent-attachments--level))
              (let ((rsr/agent-workspace-current w))
                (should (equal (cons 'workspace (number-to-string w))
                               (rsr/agent-attachments--level))))))
        (remhash "t1" rsr/agent-session-id->buffer)
        (remhash "t1" rsr/agent-sessions)
        (kill-buffer buf)))))

(ert-deftest rsr/agent-attachments-list-level-on-the-dashboard ()
  (rsr/agent-attachments-test--with-tree
    (let* ((terminal (generate-new-buffer " *att-term*"))
           (session (list :buffer terminal :agent-session-id "sid" :agent-type "codex"
                          :status 'stopped :repo "r" :repo-root "/tmp/" :worktree-path "/tmp/"))
           (entries (list (list :id "t1" :session session :title "Task")))
           (other (rsr/agent-workspace--create "Other")))
      (unwind-protect
          (progn
            (puthash "t1" terminal rsr/agent-session-id->buffer)
            (puthash "t1" session rsr/agent-sessions)
            (rsr/agent-workspace--member-set "sid3" other)
            (rsr/agent-attachments-test--with-dashboard
              (cl-letf (((symbol-function 'rsr/agent-sessions--live-entries) (lambda () entries)))
                (rsr/agent-sessions--refresh)
                (rsr/agent-attachments-test--goto 'rsr/agent-session-row)
                (should (equal a1 (rsr/agent-attachments--level)))
                (rsr/agent-attachments-test--goto 'rsr/agent-session-folder
                                                  (rsr/agent-attachments--owner-id f))
                (should (equal f (rsr/agent-attachments--level)))
                ;; A heading of another workspace is that workspace, and the
                ;; current workspace stays as it was.
                (rsr/agent-attachments-test--goto 'rsr/agent-session-workspace
                                                  (list :id other :name "Other"))
                (should (equal (cons 'workspace (number-to-string other))
                               (rsr/agent-attachments--level)))
                (should (eql w rsr/agent-workspace-current)))))
        (remhash "t1" rsr/agent-session-id->buffer)
        (remhash "t1" rsr/agent-sessions)
        (kill-buffer terminal)))))

(ert-deftest rsr/agent-attachments-list-level-on-a-not-running-row ()
  "A row of a terminal that is not running is its session, by its keel key."
  (rsr/agent-attachments-test--with-tree
    (let ((rsr/agent-keel--lost (list (list :id "t7" :agent-sid "sid7" :cwd "/zz/repo/" :group "g"
                                            :kind 'agent :title "Lost"))))
      (rsr/agent-workspace--member-set "sid7" w)
      (rsr/agent-attachments-test--with-dashboard
        (cl-letf (((symbol-function 'rsr/agent-sessions--live-entries)
                   #'rsr/agent-keel-lost-entries))
          (rsr/agent-sessions--refresh)
          (rsr/agent-attachments-test--goto 'rsr/agent-session-row "t7")
          (should (equal '(session . "sid7") (rsr/agent-attachments--level))))))))

(defmacro rsr/agent-attachments-test--without-processes (&rest body)
  "Run BODY with every way to start a process stubbed, and assert none ran."
  (declare (indent 0) (debug t))
  `(let* (ran
          (stub (lambda (&rest args) (push args ran) nil)))
     (cl-letf (((symbol-function 'call-process) stub)
               ((symbol-function 'call-process-region) stub)
               ((symbol-function 'process-file) stub)
               ((symbol-function 'start-process) stub)
               ((symbol-function 'make-process) stub))
       ,@body)
     (should (null ran))))

(ert-deftest rsr/agent-attachments-listing-runs-no-process ()
  "Reading and annotating picker candidates runs no process."
  (rsr/agent-attachments-test--with-db
    (rsr/agent-attachments-test--with-dirs (base)
      (let* ((repo (rsr/agent-attachments-test--repo base))
             (main (car repo)) (wt (cdr repo))
             (home (rsr/agent-workspace--create "Repo" main))
             (ws (rsr/agent-attachments--owner 'workspace home))
             (rsr/agent-workspace-current home)
             (buf (generate-new-buffer " *att-wt*")))
        (unwind-protect
            (progn
              (with-current-buffer buf (setq default-directory wt))
              (rsr/agent-workspace--member-set "wsid" home)
              (rsr/agent-attachments--attach ws 'agent "agent-session:claude::unknown::/tmp/" "Missing")
              (rsr/agent-attachments--attach ws 'file (concat "file:" main "file.txt"))
              (cl-letf (((symbol-function 'rsr/agent-sessions--live-entries)
                         (lambda () (list (list :id "w1" :title "In wt"
                                                :session (list :buffer buf :agent-session-id "wsid"
                                                               :agent-type "claude"
                                                               :worktree-path wt))))))
                (rsr/agent-attachments-test--without-processes
                  (let ((picker (rsr/agent-attachments-test--search-at ws)))
                    (should (string-match-p "feature" (rsr/agent-attachments-test--picker-text picker))))
                  (rsr/agent-attachments-test--search-at
                   (rsr/agent-attachments--owner 'session "wsid"))
                  (should (rsr/agent-attachments--collect (rsr/agent-attachments--below ws))))))
          (kill-buffer buf))))))

(ert-deftest rsr/agent-attachments-the-dashboards-live-list-runs-no-process-when-warm ()
  (rsr/agent-attachments-test--with-dirs (main)
    (let ((buf (generate-new-buffer " *att-terminal*")))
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
            (rsr/agent-attachments-test--without-processes
              (should (equal (list buf)
                             (mapcar (lambda (e) (plist-get (plist-get e :session) :buffer))
                                     (rsr/agent-sessions--live-entries))))))
        (remhash "t1" rsr/agent-session-id->buffer)
        (kill-buffer buf)))))

(ert-deftest rsr/agent-attachments-list-below-up-and-read-owner ()
  (rsr/agent-attachments-test--with-tree
    (let ((ws (rsr/agent-attachments--owner 'workspace w))
          (other (rsr/agent-workspace--create "Other")))
      (should (equal (list ws f a1 a2) (rsr/agent-attachments--below ws)))
      (should (equal (list f a1 a2) (rsr/agent-attachments--below f)))
      (should (equal (list a1) (rsr/agent-attachments--below a1)))
      (should (equal f (rsr/agent-attachments--up a1)))
      (should (equal ws (rsr/agent-attachments--up f)))
      (should-not (rsr/agent-attachments--up ws))
      (rsr/agent-workspace--member-set "loose" w)
      (should (equal ws (rsr/agent-attachments--up (rsr/agent-attachments--owner 'session "loose"))))
      (should-not (rsr/agent-attachments--up '(session . "nobody")))
      ;; The reader: workspace, then folder or the workspace itself, then agent or the folder.
      (cl-letf (((symbol-function 'rsr/agent-sessions--live-entries)
                 (lambda () (list (list :id "x" :title "Agent two"
                                        :session (list :buffer nil :agent-session-id "sid2"))))))
        (let ((n 0) asked)
          (cl-letf (((symbol-function 'completing-read)
                     (lambda (_p table &rest args)
                       (cl-incf n)
                       (let ((lines (all-completions "" table)))
                         (push (cons lines (nth 4 args)) asked)
                         (pcase n
                           (1 "A")
                           (2 (seq-find (lambda (l) (string-match-p "\\`F" l)) lines))
                           (3 (seq-find (lambda (l) (string-match-p "Agent two" l)) lines)))))))
            (should (equal a2 (rsr/agent-attachments--read-owner f)))
            (should (= 3 n))
            ;; The default's workspace, then its folder, are preselected.
            (should (equal "A" (cdr (nth 2 asked))))
            (should (equal "F" (cdr (nth 1 asked))))
            (should (member "[the workspace]" (car (nth 1 asked))))
            (should (member "[the folder]" (car (nth 0 asked))))))
        ;; A workspace with nothing in it is the answer without a second question.
        (rsr/agent-attachments-test--choosing "\\`Other\\'"
          (should (equal (cons 'workspace (number-to-string other))
                         (rsr/agent-attachments--read-owner)))
          (should (equal '("A" "Other")
                         (seq-sort #'string< rsr/agent-attachments-test--offered))))))))

(ert-deftest rsr/agent-attachments-picker-lists-the-level-and-its-descendants ()
  (rsr/agent-attachments-test--with-tree
    (let ((ws (rsr/agent-attachments--owner 'workspace w)))
      (rsr/agent-attachments--attach ws 'plan "file:/zz/wplan/" "W plan")
      (rsr/agent-attachments--attach f 'plan "file:/zz/fplan/" "F plan")
      (rsr/agent-attachments--attach a1 'other "https://example.invalid/a1" "A1 link")
      (rsr/agent-attachments--attach a1 'other "https://example.invalid/sent" "Sent" 'inbox "sid2")
      (rsr/agent-attachments--attach a2 'plan "file:/zz/two/" "A2 plan")
      (let* ((picker (rsr/agent-attachments-test--search-at ws))
             (text (rsr/agent-attachments-test--picker-text picker))
             (labels (rsr/agent-attachments-test--labels picker)))
        (should (equal "A › " (plist-get picker :prompt)))
        (dolist (label '("W plan" "F plan" "A1 link" "A2 plan"))
          (should (member label labels)))
        (should (equal "Sent" (car labels)))
        (should (string-match-p "Sent.*from sid2.*unread" text)))
      (let ((picker (rsr/agent-attachments-test--search-at ws 'inbox)))
        (should (equal '("Sent") (rsr/agent-attachments-test--labels picker)))
        (should (equal "A › @inbox " (plist-get picker :prompt))))
      (should (equal '("Sent" "A1 link")
                     (rsr/agent-attachments-test--labels
                      (rsr/agent-attachments-test--search-at a1)))))))

(ert-deftest rsr/agent-attachments-search-can-attach-when-there-are-no-candidates ()
  (rsr/agent-attachments-test--with-tree
    (cl-letf (((symbol-function 'read-char-choice) (lambda (&rest _) ?r))
              ((symbol-function 'rsr/agent-attachments--read-new-item)
               (lambda (kind owner)
                 (should (eq kind 'pr))
                 (should (equal owner a1))
                 (list :kind 'pr :target "https://github.com/o/r/pull/2" :label "PR two")))
              ((symbol-function 'rsr/agent-search--read)
               (lambda (line)
                 (rsr/agent-search--scope (rsr/agent-search--path (rsr/agent-search--parse line)))
                 (should-not (all-completions line #'rsr/agent-search--table))
                 (cl-letf (((symbol-function 'minibuffer-contents-no-properties) (lambda () line))
                           ((symbol-function 'exit-minibuffer) #'ignore))
                   (call-interactively (keymap-lookup rsr/agent-search--map "C-c +"))))))
      (rsr/agent-search (rsr/agent-search--line a1 '(pr))))
    (should (equal '("PR two")
                   (rsr/agent-attachments-test--labels
                    (rsr/agent-attachments-test--search-at a1 'pr))))))

(ert-deftest rsr/agent-attachments-picker-y-brings-the-selected-inbox-row-in ()
  (rsr/agent-attachments-test--with-tree
    (with-temp-buffer
      (let* ((buf (current-buffer))
             (entry (list :title "Agent two" :session (list :buffer buf :agent-session-id "sid2")))
             sent)
        (rsr/agent-attachments--attach f 'other "https://example.invalid/r" "Report" 'inbox)
        (let ((picker (rsr/agent-attachments-test--search-at f)))
          (cl-letf (((symbol-function 'rsr/agent-sessions--live-entries) (lambda () (list entry)))
                    ((symbol-function 'rsr/agent-sessions--prompt-agent-p) (lambda (_) t))
                    ((symbol-function 'completing-read) (lambda (_p choices &rest _) (caar choices)))
                    ((symbol-function 'rsr/agent-sessions--terminal-send)
                     (lambda (_to text) (setq sent text))))
            (rsr/agent-attachments-test--act picker "Report" "y")))
        (should (equal "Open and read https://example.invalid/r (Report)" sent))
        (should-not (rsr/agent-attachments--rows (list f) nil 'inbox))
        (should (= 1 (length (rsr/agent-attachments--rows (list a2) nil 'attachment))))))))

(ert-deftest rsr/agent-attachments-picker-does-not-mark-items-visited-or-read ()
  (rsr/agent-attachments-test--with-tree
    (let* ((id (plist-get (rsr/agent-attachments--attach
                           a1 'other "https://example.invalid/s" "Sent" 'inbox "sid2") :id))
           (plain (plist-get (rsr/agent-attachments--attach a1 'other "https://example.invalid/p") :id))
           (before (mapcar #'rsr/agent-attachments--row (list id plain))))
      (rsr/agent-attachments-test--search-at a1)
      (should (equal before (mapcar #'rsr/agent-attachments--row (list id plain)))))))

(ert-deftest rsr/agent-attachments-picker-relabel-and-rekind-keep-the-visit ()
  (rsr/agent-attachments-test--with-tree
    (let ((id (plist-get (rsr/agent-attachments--attach a1 'other "https://example.invalid/v" "Seen") :id)))
      (rsr/agent-attachments--set id 'visited_at 7)
      (let ((picker (rsr/agent-attachments-test--search-at a1)))
        (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "Renamed"))
                  ((symbol-function 'completing-read) (lambda (&rest _) "note")))
          (rsr/agent-attachments-test--act picker "Seen" "l")
          (rsr/agent-attachments-test--act picker "Seen" "K")))
      (let ((row (rsr/agent-attachments--row id)))
        (should (equal "Renamed" (plist-get row :label)))
        (should (eq 'note (plist-get row :kind)))
        (should (equal "7" (format "%s" (plist-get row :visited-at))))))))

(ert-deftest rsr/agent-attachments-picker-member-rows-are-derived-and-not-editable ()
  (rsr/agent-attachments-test--with-tree
    (cl-letf (((symbol-function 'rsr/agent-sessions--live-entries)
               (lambda ()
                 (list (list :id "i1" :title "First"
                             :session (list :agent-session-id "sid" :agent-type "claude"
                                            :worktree-path "/zz/repo/"))))))
      (let ((picker (rsr/agent-attachments-test--search-at f)))
        (should (string-match-p "First.*(member)" (rsr/agent-attachments-test--picker-text picker)))
        (dolist (key '("k" "l" "K" "m"))
          (should (equal "A member of this level, not attached; nothing to edit"
                         (cadr (should-error (rsr/agent-attachments-test--act picker "First" key)
                                             :type 'user-error))))))
      ;; A member the dashboard does not know has no row.
      (should (= 1 (length (rsr/agent-attachments--collect (list f) '(agent))))))))

(ert-deftest rsr/agent-attachments-collect-drops-a-derived-row-only-for-the-same-kind ()
  "The home attached as a `file' does not hide its codebase, filtered or not."
  (rsr/agent-attachments-test--with-db
    (rsr/agent-attachments-test--with-dirs (base)
      (let* ((main (car (rsr/agent-attachments-test--repo base)))
             (home (rsr/agent-workspace--create "Repo" main))
             (ws (rsr/agent-attachments--owner 'workspace home)))
        (rsr/agent-attachments--attach ws 'file (concat "file:" main) "As a file")
        (cl-flet ((kinds (&optional only)
                    (mapcar (lambda (r) (plist-get r :kind))
                            (seq-filter (lambda (r) (equal (concat "file:" main) (plist-get r :target)))
                                        (rsr/agent-attachments--collect (list ws) only)))))
          (should (equal '(file codebase) (seq-sort-by #'symbol-name #'string> (kinds))))
          (should (equal '(codebase) (kinds '(codebase))))
          ;; Attached as what it is, the file row changes its kind and the
          ;; stored row stands alone.
          (rsr/agent-attachments--attach ws 'codebase (concat "file:" main) "Mine")
          (should (equal '(codebase) (kinds)))
          (should (= 1 (length (rsr/agent-attachments--collect (list ws) '(codebase))))))))))

(ert-deftest rsr/agent-attachments-list-derived-rows-of-a-home ()
  (rsr/agent-attachments-test--with-db
    (rsr/agent-attachments-test--with-dirs (base)
      (let* ((repo (rsr/agent-attachments-test--repo base))
             (main (car repo)) (wt (cdr repo))
             (home (rsr/agent-workspace--create "Repo" main))
             (ws (rsr/agent-attachments--owner 'workspace home))
             (rsr/agent-workspace-current home))
        (rsr/agent-attachments-test--git main "worktree" "add" "-q" "-b" "second"
                                         (expand-file-name "repo/second" base))
        (let ((second (file-name-as-directory (file-truename (expand-file-name "repo/second" base)))))
          ;; Nothing attached, and the codebase and both worktrees are there.
          (cl-flet ((targets () (mapcar (lambda (r) (plist-get r :target))
                                        (rsr/agent-attachments--collect (list ws)))))
            (should (equal (seq-sort #'string< (list (concat "file:" main) (concat "file:" wt)
                                                     (concat "file:" second)))
                           (seq-sort #'string< (targets))))
            (dolist (row (rsr/agent-attachments--collect (list ws)))
              (should (plist-get row :derived))
              (should-not (plist-get row :id)))
            ;; After a restart: the store is closed and opened again.
            (sqlite-close (rsr/agent-sessions--db))
            (setq rsr/agent-sessions--db nil)
            (should (= 3 (length (targets))))
            ;; A stored row of the same target wins; there is still one.
            (rsr/agent-attachments--attach ws 'codebase (concat "file:" main) "Mine")
            (let ((rows (rsr/agent-attachments--collect (list ws) '(codebase))))
              (should (= 1 (length rows)))
              (should (plist-get (car rows) :id))
              (should (equal "Mine" (plist-get (car rows) :label))))
            (should (= 3 (length (targets))))
            ;; Filters apply to derived rows, and the inbox has none.
            (should (= 2 (length (rsr/agent-attachments--collect (list ws) '(worktree)))))
            (should-not (rsr/agent-attachments--collect (list ws) nil 'inbox)))
          ;; The picker shows them; k, l, K and m refuse.
          (let ((picker (rsr/agent-attachments-test--search-at ws 'worktree)))
            (should (string-match-p "feature" (rsr/agent-attachments-test--picker-text picker)))
            (dolist (key '("k" "l" "K" "m"))
              (should (equal "Comes from the workspace's repository; nothing to edit"
                             (cadr (should-error (rsr/agent-attachments-test--act picker "feature" key)
                                                 :type 'user-error))))))
          ;; A session in a linked worktree has that worktree, and nothing else.
          (let ((buf (generate-new-buffer " *att-wt*")))
            (unwind-protect
                (progn
                  (with-current-buffer buf (setq default-directory wt))
                  (cl-letf (((symbol-function 'rsr/agent-sessions--live-entries)
                             (lambda () (list (list :id "w1" :title "In wt"
                                                    :session (list :buffer buf
                                                                   :agent-session-id "wsid"
                                                                   :worktree-path wt))))))
                    (rsr/agent-workspace--member-set "wsid" home)
                    (let ((rows (rsr/agent-attachments--collect
                                 (list (rsr/agent-attachments--owner 'session "wsid")))))
                      (should (equal (list (concat "file:" wt)) (mapcar (lambda (r) (plist-get r :target)) rows)))
                      (should (eq 'worktree (plist-get (car rows) :kind))))))
              (kill-buffer buf))))
        ;; A named workspace with a codebase attached later: that one, no worktrees.
        (let* ((named (rsr/agent-workspace--create "Named"))
               (owner (rsr/agent-attachments--owner 'workspace named)))
          (should-not (rsr/agent-attachments--collect (list owner)))
          (rsr/agent-attachments--attach owner 'codebase (concat "file:" main))
          (let ((rows (rsr/agent-attachments--collect (list owner))))
            (should (= 1 (length rows)))
            (should-not (seq-some (lambda (r) (eq 'worktree (plist-get r :kind))) rows))))))))

;;;; Completion metadata

(ert-deftest rsr/agent-attachments-picker-metadata-and-unique-candidates ()
  (let* ((path (expand-file-name (concat (make-string 55 ?x) "/end.md") "~/"))
         (file (list :kind 'file :target (concat "file:" path) :label "Same"))
         (member (list :kind 'agent :target "agent-session:claude::sid::/tmp/"
                       :derived t :member t :label "Same"))
         (inbox (list :kind 'pr :category 'inbox :target "https://example.invalid/p"
                      :label "Same (2)"))
         (worktree (list :kind 'worktree :target "file:/zz/tree/" :label "Tree"))
         (rsr/agent-sessions-icons nil))
    (cl-letf (((symbol-function 'rsr/agent-sessions--picker-consult-p) #'ignore)
              ((symbol-function 'rsr/agent-attachments--missing-p)
               (lambda (row) (eq row file)))
              ((symbol-function 'completing-read)
               (lambda (_prompt table _predicate require-match &rest _)
                 (let* ((md (completion-metadata "" table nil))
                        (group (completion-metadata-get md 'group-function))
                        (affix (completion-metadata-get md 'affixation-function))
                        (candidates (all-completions "" table))
                        (annotations (funcall affix candidates)))
                   (should require-match)
                   (should (eq 'agent-attachment (completion-metadata-get md 'category)))
                   (dolist (property '(display-sort-function cycle-sort-function))
                     (should (eq 'identity (completion-metadata-get md property))))
                   (should (= 4 (length (delete-dups (copy-sequence candidates)))))
                   (should (equal '("Inbox" "Worktrees" "Agents" "Files")
                                  (mapcar (lambda (c) (funcall group c nil)) candidates)))
                   (should (equal (car candidates) (funcall group (car candidates) t)))
                   (should (equal '("r " "w " "a " "f ") (mapcar #'cadr annotations)))
                   (cl-loop for (_ _ suffix) in annotations
                            for (state . face) in '(("unread" . warning) nil
                                                   ("member" . success) ("missing" . error))
                            when state do
                            (should (eq face (get-text-property (string-search state suffix) 'face suffix))))
                   (should (string-match-p "…[x]+/end\\.md" (nth 2 (car (last annotations)))))
                   ;; RET can accept typed text with different case and no properties.
                   (downcase (substring-no-properties (car (last candidates))))))))
      (should (eq file (rsr/agent-attachments--select-row
                        "Pick: " (list file member worktree inbox) 'agent-attachment))))))

(ert-deftest rsr/agent-attachments-picker-does-not-load-consult ()
  (let ((orig (symbol-function 'require))
        (rsr/agent-sessions-icons nil))
    (cl-letf (((symbol-function 'rsr/agent-sessions--picker-consult-p) #'ignore)
              ((symbol-function 'require)
               (lambda (feature &optional filename noerror)
                 (should-not (eq feature 'consult))
                 (funcall orig feature filename noerror)))
              ((symbol-function 'completing-read) (lambda (&rest _) "")))
      (should-not (rsr/agent-attachments--select-row "Pick: " nil 'agent-attachment)))))

(ert-deftest rsr/agent-attachments-picker-consult-narrow-and-affixation ()
  (let ((file '(:kind file :target "file:/zz/report" :label "Report"))
        (issue '(:kind issue :target "https://example.invalid/i" :label "Issue"))
        (inbox '(:kind file :category inbox :target "file:/zz/sent" :label "Sent"))
        (unknown '(:kind retired :category inbox :target "https://example.invalid/old" :label "Old"))
        (rsr/agent-sessions-icons nil))
    (cl-letf (((symbol-function 'rsr/agent-sessions--picker-consult-p) (lambda () t))
              ((symbol-function 'consult--read)
               (lambda (candidates &rest opts)
                 (let* ((narrow (plist-get opts :narrow))
                        (pred (plist-get narrow :predicate))
                        (group (plist-get opts :group)))
                   (should (eq 'agent-attachment-history (plist-get opts :category)))
                   (should (equal '(?b ?w ?a ?t ?p ?c ?i ?r ?n ?g ?f ?o)
                                  (mapcar #'car (plist-get narrow :keys))))
                   (should-not (plist-get opts :sort))
                   (should (equal '("Inbox" "Inbox" "Issues" "Files")
                                  (mapcar (lambda (c) (funcall group c nil)) candidates)))
                   (with-temp-buffer
                     (setq-local consult--narrow ?f)
                     (should (equal '("Sent" "Report") (seq-filter pred candidates)))
                     ;; An inbox row from a retired kind still belongs in Inbox.
                     (setq-local consult--narrow ?b)
                     (should (equal '("Sent" "Old") (seq-filter pred candidates))))
                   (should (equal "i " (cadr (funcall (plist-get opts :annotate) "Issue"))))
                   (should (equal "? " (cadr (funcall (plist-get opts :annotate) "Old"))))
                   (funcall (plist-get opts :lookup) "Issue")))))
      (should (eq issue (rsr/agent-attachments--select-row
                         "History: " (list file issue inbox unknown) 'agent-attachment-history))))))

(ert-deftest rsr/agent-attachments-picker-respects-icons-setting ()
  (let ((rsr/agent-sessions-icons nil)
        (row '(:kind file :target "file:/zz/report" :label "Report")))
    (cl-letf (((symbol-function 'nerd-icons-octicon)
               (lambda (&rest _) (ert-fail "called nerd-icons when icons disabled")))
              ((symbol-function 'rsr/agent-sessions--picker-consult-p) #'ignore)
              ((symbol-function 'completing-read)
               (lambda (_ table &rest _)
                 (let ((affix (completion-metadata-get (completion-metadata "" table nil)
                                                       'affixation-function)))
                   (should (equal "f " (cadr (car (funcall affix '("Report")))))))
                 "Report")))
      (should (eq row (rsr/agent-attachments--select-row "Pick: " (list row) 'agent-attachment))))))

(ert-deftest rsr/agent-attachments-picker-orders-unread-then-visits-within-kind ()
  (let* ((rows (append
                (mapcar (lambda (spec)
                          (pcase-let ((`(,label ,read ,visited) spec))
                            (list :kind 'other :label label :target (concat "https://example.invalid/" label)
                                  :category 'inbox :read-at read :visited-at visited)))
                        '(("Read-recent" "1" "100") ("Unread-old" nil "2")
                          ("Read-unvisited" "1" nil) ("Unread-recent" nil "9")
                          ("Unread-tie" nil "2") ("Read-old" "1" "8")))
                (list (list :kind 'file :label "File-older" :target "file:/zz/old" :visited-at "10")
                      (list :kind 'file :label "File-newer" :target "file:/zz/new" :visited-at "500"))))
         (picker (rsr/agent-attachments-test--inspect-picker
                   (rsr/agent-attachments--select-row "Pick: " rows 'agent-attachment))))
    (should (equal '("Unread-recent" "Unread-old" "Unread-tie"
                     "Read-recent" "Read-old" "Read-unvisited"
                     "File-newer" "File-older")
                   (plist-get picker :candidates)))))

(ert-deftest rsr/agent-attachments-picker-embark-keymaps ()
  (skip-unless (require 'embark nil t))
  (let ((live (symbol-value (alist-get 'agent-attachment embark-keymap-alist)))
        (history (symbol-value (alist-get 'agent-attachment-history embark-keymap-alist))))
    (dolist (binding '(("=" . rsr/agent-attachments-submission-diff)
                       ("y" . rsr/agent-attachments-list-bring-in)
                       ("l" . rsr/agent-attachments-relabel) ("K" . rsr/agent-attachments-rekind)
                       ("m" . rsr/agent-attachments-move-row) ("k" . rsr/agent-attachments-remove)
                       ("w" . rsr/agent-attachments-copy-target)))
      (should (eq (cdr binding) (keymap-lookup live (car binding)))))
    (should (eq #'rsr/agent-attachments-history-add (keymap-lookup history "a")))
    (should (eq #'rsr/agent-attachments-submission-diff (keymap-lookup history "=")))
    (should-not (keymap-lookup history "k"))))

(ert-deftest rsr/agent-attachments-picker-embark-preserves-the-row-after-the-prompt ()
  (skip-unless (require 'embark nil t))
  (let ((row '(:kind other :target "https://example.invalid/target" :label "Duplicate"))
        target)
    (rsr/agent-attachments-test--inspect
     (lambda () (rsr/agent-attachments--select-row "Pick: " (list row) 'agent-attachment))
     (lambda (candidates)
       (with-temp-buffer
         (run-hooks 'minibuffer-setup-hook)
         (setq target (funcall (alist-get 'agent-attachment embark-transformer-alist)
                               'agent-attachment (substring-no-properties (car candidates)))))
       ""))
    (should (eq 'agent-attachment (car target)))
    (let ((kill-ring nil)
          (interprogram-cut-function nil))
      (embark--act (keymap-lookup rsr/agent-attachments-action-map "w")
                   (list :type (car target) :target (cdr target)))
      (should (equal "https://example.invalid/target" (car kill-ring))))))

(ert-deftest rsr/agent-attachments-picker-consult-exposes-standard-completion-metadata ()
  (skip-unless (require 'consult nil t))
  (let ((row '(:kind file :target "file:/tmp/here.txt" :label "A file")))
    (cl-letf (((symbol-function 'completing-read)
               (lambda (_prompt table &rest _)
                 (let* ((met (completion-metadata "" table nil))
                        (group (completion-metadata-get met 'group-function))
                        (affix (completion-metadata-get met 'affixation-function))
                        (candidates (all-completions "" table)))
                   (should (eq 'agent-attachment (completion-metadata-get met 'category)))
                   (should (eq 'identity (completion-metadata-get met 'cycle-sort-function)))
                   (should (equal "Files" (funcall group (car candidates) nil)))
                   (should (string-match-p "/tmp/here.txt" (nth 2 (car (funcall affix candidates)))))
                   (car candidates)))))
      (should (eq row (rsr/agent-attachments--select-row "Pick: " (list row) 'agent-attachment))))))

(ert-deftest rsr/agent-attachments-picker-previews-targets-without-opening-them ()
  (skip-unless (require 'consult nil t))
  (rsr/agent-attachments-test--with-db
    (let ((file (make-temp-file "attachment-preview-"))
          (pane (generate-new-buffer " *attachment-preview-pane*"))
          (rsr/agent-sessions-picker-preview t))
      (unwind-protect
          (save-window-excursion
            (delete-other-windows)
            (set-window-configuration (current-window-configuration))
            (let* ((behind (selected-window))
                   (original (window-buffer behind))
                   (before (current-window-configuration))
                   (_ (write-region "preview text" nil file nil 'silent))
                   (id (plist-get (rsr/agent-attachments--attach
                                    s 'file (concat "file:" file) "Report" 'inbox) :id))
                   (row (rsr/agent-attachments--row id))
                   (shell '(:kind terminal :target "agent-terminal:123" :label "Shell"))
                   (dead-shell '(:kind terminal :target "agent-terminal:dead-shell" :label "Dead Shell"))
                   (dead-agent '(:kind agent :target "agent-session:claude::dead-sid::/tmp/" :label "Dead Agent"))
                   (missing-file '(:kind file :target "file:/nonexistent/missing-preview-file" :label "Missing"))
                   (issue '(:kind issue :target "https://example.invalid/ENG-1" :label "Issue")))
              (cl-letf (((symbol-function 'rsr/agent-attachments--terminal-buffer)
                         (lambda (key) (and (equal key "123") pane)))
                        ((symbol-function 'rsr/agent-sessions--buffer-for-agent-session) #'ignore)
                        ((symbol-function 'rsr/agent-attachments--open) (lambda (_) (ert-fail "opened a row")))
                        ((symbol-function 'rsr/agent-sessions--org-follow-link) (lambda (&rest _) (ert-fail "started agent")))
                        ((symbol-function 'rsr/agent-sessions--create-terminal) (lambda (&rest _) (ert-fail "started terminal")))
                        ((symbol-function 'browse-url) (lambda (&rest _) (ert-fail "browsed url")))
                        ((symbol-function 'consult--read)
                         (lambda (_ &rest opts)
                           (let ((state (plist-get opts :state))
                                 (lookup (plist-get opts :lookup)))
                             (should state)
                             ;; Attachment pickers use Consult's auto preview (no :preview-key override).
                             (should-not (plist-member opts :preview-key))
                             (funcall state 'setup nil)
                             (funcall state 'preview (funcall lookup "Report"))
                             (should (eq original (window-buffer behind)))
                             (should (member "preview text" (mapcar (lambda (win)
                                                                      (with-current-buffer (window-buffer win)
                                                                        (buffer-string)))
                                                                    (window-list nil 'nomini))))
                             (funcall state 'preview (funcall lookup "Shell"))
                             (should (eq pane (window-buffer behind)))
                             ;; Dead/missing/URL targets preview nothing and never start anything.
                             (dolist (label '("Dead Shell" "Dead Agent" "Missing" "Issue"))
                               (funcall state 'preview (funcall lookup label))
                               (should (eq original (window-buffer behind))))
                             (funcall state 'preview nil)
                             (funcall state 'exit nil)
                             (funcall state 'return nil))
                           (funcall (plist-get opts :lookup) ""))))
                (should-not (rsr/agent-attachments--select-row
                             "Preview: " (list row shell dead-shell dead-agent missing-file issue)
                             'agent-attachment)))
              (should (window-configuration-equal-p before (current-window-configuration)))
              (should (buffer-live-p pane))
              (should (equal row (rsr/agent-attachments--row id)))))
        (kill-buffer pane)
        (delete-file file)))))

(ert-deftest rsr/agent-attachments-kind-registry-preview-default-and-override ()
  (should (eq 'rsr/agent-attachments--preview-target
              (plist-get (rsr/agent-attachments--kind 'file) :preview)))
  (should (eq 'rsr/agent-attachments--preview-target
              (plist-get (rsr/agent-attachments--kind 'plan) :preview)))
  (should (eq 'rsr/agent-attachments--preview-agent
              (plist-get (rsr/agent-attachments--kind 'agent) :preview)))
  (should (eq 'rsr/agent-attachments--preview-terminal
              (plist-get (rsr/agent-attachments--kind 'terminal) :preview)))
  (let* ((seen nil)
         (rsr/agent-attachments-kinds
          (cons (list :kind 'custom :key "x" :label "custom" :group "Custom" :icon "file"
                      :at-point #'ignore :pick #'ignore :open #'ignore :missing-p #'ignore
                      :preview (lambda (row) (push row seen)))
                rsr/agent-attachments-kinds))
         (row '(:kind custom :target "custom:1" :label "C")))
    (rsr/agent-attachments--preview row)
    (should (equal seen (list row))))
  (cl-letf (((symbol-function 'rsr/agent-attachments--preview-target)
             (lambda (_) (ert-fail "unknown kind fell back to target preview"))))
    (rsr/agent-attachments--preview '(:kind retired :target "file:/tmp/ignored" :label "Old"))))

(ert-deftest rsr/agent-attachments-picker-keeps-the-dashboard-visible-during-pane-preview ()
  (let ((dashboard (generate-new-buffer " *preview-dashboard*"))
        (pane (generate-new-buffer " *preview-terminal*")))
    (unwind-protect
        (save-window-excursion
          (delete-other-windows)
          (let* ((main (selected-window))
                 (side (display-buffer-in-side-window dashboard '((side . left)))))
            (with-selected-window side
              (rsr/agent-attachments--preview-in-window side pane)
              (should (eq (window-buffer side) dashboard))
              (should (eq (window-buffer main) pane)))))
      (kill-buffer dashboard)
      (kill-buffer pane))))

;;;; History

(defmacro rsr/agent-attachments-test--with-history (&rest body)
  "Run BODY after workspace \"A\" ended with things in it and a new \"A\" began.
`old' is the id of the ended workspace, `w' of the new one, `f' the old
folder F with a row, `empty' the old empty folder E, `a1' the ended agent."
  (declare (indent 0))
  `(rsr/agent-attachments-test--with-db
     (let* ((old w)
            (ws (rsr/agent-attachments--owner 'workspace old))
            (f (rsr/agent-attachments-test--folder old))
            (empty (progn
                     (sqlite-execute (rsr/agent-sessions--db)
                                     (format "INSERT INTO %s (workspace_id, name) VALUES (?, 'E')"
                                             rsr/agent-workspace--folders-table)
                                     (list old))
                     (rsr/agent-attachments--owner
                      'folder (caar (sqlite-select (rsr/agent-sessions--db)
                                                   "SELECT last_insert_rowid()")))))
            (a1 s)
            (rsr/agent-workspace-current nil))
       (ignore empty)
       (rsr/agent-attachments--attach ws 'plan "file:/zz/old-ws-plan/" "Old workspace plan")
       (rsr/agent-attachments--attach f 'plan "file:/zz/old-folder-plan/" "Old folder plan")
       (rsr/agent-attachments--attach a1 'other "https://example.invalid/old" "Old agent link")
       (rsr/agent-attachments--attach a1 'file "file:/zz/old-report.txt" "Old report" 'inbox "sender")
       (rsr/agent-workspace--end old)
       (let* ((w (rsr/agent-workspace--create "A"))
              (rsr/agent-workspace-current w))
         ,@body))))

(ert-deftest rsr/agent-attachments-history-picker-shows-old-rows-newest-first-within-kind ()
  (rsr/agent-attachments-test--with-history
    (rsr/agent-attachments--attach (rsr/agent-attachments--owner 'workspace w)
                                   'plan "file:/zz/second-gen/" "Second generation")
    (rsr/agent-workspace--end w)
    (let* ((picker (rsr/agent-attachments-test--inspect-picker (rsr/agent-attachments-history "A")))
           (text (rsr/agent-attachments-test--picker-text picker)))
      (should (eq 'agent-attachment-history (plist-get picker :category)))
      (should (equal "A (history) › " (plist-get picker :prompt)))
      (should (string-match-p "Old folder plan.*folder F.*ended 20[0-9][0-9]-" text))
      (should (string-match-p "Old report.*unread" text))
      (should (string-match-p "Old agent link" text))
      (should (< (string-match "Second generation" text) (string-match "Old workspace plan" text))))))

(ert-deftest rsr/agent-attachments-history-folders-survive-a-restart-and-leave-the-live-tree ()
  (rsr/agent-attachments-test--with-history
    (sqlite-close (rsr/agent-sessions--db))
    (setq rsr/agent-sessions--db nil)
    (should-not (rsr/agent-attachments--folder-ids w))
    (should (= 2 (length (rsr/agent-attachments--history-folders "A"))))
    (should (string-match-p "folder E" (rsr/agent-attachments--history-lines "A")))
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (_) t)))
      (rsr/agent-attachments-history-clear "A"))
    (should-not (rsr/agent-attachments--history-folders "A"))))

(ert-deftest rsr/agent-attachments-history-a-attaches-one-again-to-the-current-workspace ()
  (rsr/agent-attachments-test--with-history
    (let ((picker (rsr/agent-attachments-test--inspect-picker (rsr/agent-attachments-history "A"))))
      (rsr/agent-attachments-test--act picker "Old folder plan" "a")
      (let ((rows (rsr/agent-attachments--rows (list (rsr/agent-attachments--owner 'workspace w)))))
        (should (= 1 (length rows)))
        (should (equal "file:/zz/old-folder-plan/" (plist-get (car rows) :target)))
        (should (equal "Old folder plan" (plist-get (car rows) :label)))
        (should (eq 'plan (plist-get (car rows) :kind))))
      (should (= 4 (length (rsr/agent-attachments--history "A"))))
      (let ((rsr/agent-workspace-current nil))
        (should-error (rsr/agent-attachments-test--act picker "Old report" "a") :type 'user-error)))))

(ert-deftest rsr/agent-attachments-history-D-clears-one-name-only ()
  (rsr/agent-attachments-test--with-history
    (let* ((v (rsr/agent-workspace--create "V"))
           (owner (rsr/agent-attachments--owner 'workspace v)))
      (rsr/agent-attachments--attach owner 'plan "file:/zz/v/" "V plan")
      (rsr/agent-workspace--end v)
      (let (asked)
        (dolist (confirm '(nil t))
          (cl-letf (((symbol-function 'y-or-n-p) (lambda (p) (setq asked p) confirm)))
            (rsr/agent-attachments-test--inspect
             (lambda () (rsr/agent-attachments-history "A"))
             (lambda (_) (rsr/agent-attachments-test--prompt-key "C-c D"))))
          (should (equal "Clear the history of A? " asked))
          (should (eq confirm (null (rsr/agent-attachments--history "A"))))))
      (should (= 1 (length (rsr/agent-attachments--history "V"))))
      (should-not (plist-get (rsr/agent-attachments-test--inspect-picker
                              (rsr/agent-attachments-history "A")) :candidates))
      (should (rsr/agent-workspace--by-name "A")))))

(ert-deftest rsr/agent-attachments-history-opens-the-picked-row ()
  (rsr/agent-attachments-test--with-history
    (let (opened)
      (cl-letf (((symbol-function 'rsr/agent-attachments--open)
                 (lambda (row) (push (plist-get row :target) opened) t)))
        (rsr/agent-attachments-test--inspect
         (lambda () (rsr/agent-attachments-history "A"))
         (lambda (candidates) (rsr/agent-attachments-test--candidate "Old agent link" candidates))))
      (should (equal '("https://example.invalid/old") opened)))))

(ert-deftest rsr/agent-attachments-history-share-history-of-the-callers-workspace ()
  (rsr/agent-attachments-test--with-history
    (let ((session (list :buffer nil :agent-session-id "new-agent")))
      (rsr/agent-workspace--member-set "new-agent" w)
      (cl-letf (((symbol-function 'rsr/agent-sessions--session-for-share)
                 (lambda (terminal agent)
                   (and (equal terminal "t1") (equal agent "new-agent") session))))
        (let* ((out (rsr/agent-sessions-share-history "t1" "new-agent"))
               (lines (split-string out "\n" t)))
          ;; One line per row, tab separated: ENDED OWNER KIND LABEL TARGET.
          (let ((plan (seq-find (lambda (l) (string-search "Old folder plan" l)) lines)))
            (should plan)
            (let ((fields (split-string plan "\t")))
              (should (= 5 (length fields)))
              (should (string-match-p "\\`20[0-9][0-9]-" (nth 0 fields)))
              (should (equal "folder F" (nth 1 fields)))
              (should (equal "plan" (nth 2 fields)))
              (should (equal "Old folder plan" (nth 3 fields)))
              (should (equal "file:/zz/old-folder-plan/" (nth 4 fields)))))
          (should (seq-find (lambda (l) (string-match-p "\tagent .*\tother\tOld agent link\t" l)) lines))
          ;; Folders are listed, empty or not.
          (should (seq-find (lambda (l) (string-match-p "\tfolder E\\'" l)) lines))
          (should (seq-find (lambda (l) (string-match-p "\tfolder F\\'" l)) lines))
          ;; Oldest workspace first: add a second generation.
          (rsr/agent-attachments--attach (rsr/agent-attachments--owner 'workspace w)
                                         'plan "file:/zz/gen2/" "Gen two")
          (rsr/agent-workspace--end w)
          (rsr/agent-workspace--create "A")
          (rsr/agent-workspace--member-set "new-agent" (plist-get (rsr/agent-workspace--by-name "A") :id))
          (let ((out (rsr/agent-sessions-share-history "t1" "new-agent")))
            (should (< (string-match "Old workspace plan" out) (string-match "Gen two" out))))))
      ;; No history for a workspace with none; an unknown terminal is told so.
      (rsr/agent-workspace--history-clear "A")
      (cl-letf (((symbol-function 'rsr/agent-sessions--session-for-share)
                 (lambda (terminal _) (and (equal terminal "t1") session))))
        (should (equal "No history" (rsr/agent-sessions-share-history "t1" "")))
        (should (string-match-p "No Emacs terminal registered"
                                (rsr/agent-sessions-share-history "nope" "")))))))

;;;; The submission diff

(defmacro rsr/agent-attachments-test--with-versions (&rest body)
  "Run BODY in a tree with a snapshot directory of its own and a sent file."
  (declare (indent 0))
  `(rsr/agent-attachments-test--with-tree
     (let ((rsr/agent-sessions-file-snapshot-directory (expand-file-name "snaps/")))
       (unwind-protect (progn ,@body)
         (when (get-buffer "*Agent submission diff: report.md*")
           (kill-buffer "*Agent submission diff: report.md*"))))))

(defun rsr/agent-attachments-test--save-version (key path content)
  "Save CONTENT of PATH as the next version of history KEY.
Return PATH's true name."
  (write-region content nil path nil 'silent)
  (rsr/agent-sessions--snapshot-file key (file-truename path) path)
  (file-truename path))

(defun rsr/agent-attachments-test--sent-file (owner path histories)
  "Send PATH to OWNER as an inbox item.
The first entry in HISTORIES (KIND KEY) is the item's own history."
  (let* ((id (plist-get (rsr/agent-attachments--attach owner 'file (concat "file:" path) nil 'inbox)
                        :id)))
    (when histories
      (rsr/agent-attachments--set-snapshot id (car (car histories)) (cadr (car histories)) path))
    id))

(defun rsr/agent-attachments-test--diff (owner &optional prefix)
  "Diff OWNER's report, passing PREFIX; return (BUFFER . TEXT)."
  (let ((picker (rsr/agent-attachments-test--search-at owner))
        (current-prefix-arg prefix)
        shown)
    (cl-letf (((symbol-function 'pop-to-buffer) (lambda (buffer &rest _) (setq shown buffer))))
      (rsr/agent-attachments-test--act picker "report\\.md\\|^from " "="))
    (and shown (cons shown (with-current-buffer shown (buffer-string))))))

(ert-deftest rsr/agent-attachments-diff-latest-two-then-every-version-with-a-prefix ()
  "A merged inbox item has two histories; the diff takes the latest two versions,
and with a prefix argument any of them, across histories, against the newest."
  (rsr/agent-attachments-test--with-versions
    (let* ((file (expand-file-name "report.md"))
           (db (rsr/agent-sessions--db))
           (path (progn (rsr/agent-attachments-test--save-version '("session" "sid2") file "v1\n")
                        (rsr/agent-attachments-test--save-version '("session" "sid") file "v2\n")
                        (rsr/agent-attachments-test--save-version '("session" "sid") file "v3\n")))
           (a (rsr/agent-attachments-test--sent-file s path '(("session" "sid"))))
           (a2 (rsr/agent-attachments--owner 'session "sid2"))
           (b (rsr/agent-attachments-test--sent-file a2 path '(("session" "sid2")))))
      (sqlite-execute db "UPDATE shared_file_snapshots SET updated_at = 100 WHERE key = 'sid2'")
      (sqlite-execute db "UPDATE shared_file_snapshots SET updated_at = 200 WHERE key = 'sid'")
      (rsr/agent-attachments--pass-up "sid" f "One")
      (rsr/agent-attachments--pass-up "sid2" f "Two")
      (should-not (rsr/agent-attachments--row b))
      (should (rsr/agent-attachments--snapshots a))
      ;; No prefix: version 2 against version 3, and the item is read.
      (should-not (plist-get (rsr/agent-attachments--row a) :read-at))
      (pcase-let ((`(,buffer . ,text) (rsr/agent-attachments-test--diff f)))
        (should (string-match-p "^-v2$" text))
        (should (string-match-p "^\\+v3$" text))
        (should-not (string-match-p "v1" text))
        (should (equal "Submitted versions of" (substring (buffer-local-value 'header-line-format buffer) 0 21))))
      (should (plist-get (rsr/agent-attachments--row a) :read-at))
      ;; A prefix lists every version of every history; the first against the newest.
      (let (candidates)
        (cl-letf (((symbol-function 'completing-read)
                   (lambda (_prompt collection &rest _)
                     (setq candidates (mapcar (lambda (c) (if (consp c) (car c) c))
                                              (all-completions "" collection)))
                     (car candidates))))
          (pcase-let ((`(,_ . ,text) (rsr/agent-attachments-test--diff f '(4))))
            (should (string-match-p "^-v1$" text))
            (should (string-match-p "^\\+v3$" text))))
        ;; Every version but the newest, and the chain.
        (should (= 3 (length candidates)))
        (cl-letf (((symbol-function 'completing-read)
                   (lambda (_prompt collection &rest _)
                     (seq-find (lambda (c) (string-match-p "each against" c))
                               (all-completions "" collection)))))
          (pcase-let ((`(,_ . ,text) (rsr/agent-attachments-test--diff f '(4))))
            (should (string-match-p "^-v1$" text))
            (should (string-match-p "^\\+v2$" text))
            (should (string-match-p "^-v2$" text))
            (should (string-match-p "^\\+v3$" text))))))))

(ert-deftest rsr/agent-attachments-diff-says-when-a-file-has-one-version ()
  (rsr/agent-attachments-test--with-versions
    (let* ((file (expand-file-name "report.md"))
           (path (rsr/agent-attachments-test--save-version '("session" "sid") file "only\n"))
           (id (rsr/agent-attachments-test--sent-file s path '(("session" "sid")))))
      (let ((err (should-error (rsr/agent-attachments-test--diff s) :type 'user-error)))
        (should (string-match-p "only one submitted version" (cadr err))))
      ;; Nothing was shown, so the item is still unread.
      (should-not (plist-get (rsr/agent-attachments--row id) :read-at)))))

(ert-deftest rsr/agent-attachments-diff-reports-an-incomplete-cache ()
  (rsr/agent-attachments-test--with-versions
    (let* ((file (expand-file-name "report.md"))
           (path (progn (rsr/agent-attachments-test--save-version '("session" "sid") file "one\n")
                        (rsr/agent-attachments-test--save-version '("session" "sid") file "two\n")))
           (id (rsr/agent-attachments-test--sent-file s path '(("session" "sid"))))
           (snapshot (rsr/agent-sessions--file-snapshot-row '(("session" "sid")) path)))
      (delete-file (plist-get snapshot :previous-path))
      (let ((err (should-error (rsr/agent-attachments-test--diff s) :type 'user-error)))
        (should (string-match-p "Submitted-version cache is incomplete" (cadr err))))
      (should-not (plist-get (rsr/agent-attachments--row id) :read-at)))))

(ert-deftest rsr/agent-attachments-diff-saves-the-first-snapshot-of-an-old-item ()
  "An item sent before versions were kept saves the file as it is now, and
shows no diff, so stays unread."
  (rsr/agent-attachments-test--with-versions
    (let* ((file (expand-file-name "report.md"))
           (path (progn (write-region "now\n" nil file nil 'silent) (file-truename file)))
           (id (rsr/agent-attachments-test--sent-file s path nil))
           (message nil))
      (should-not (plist-get (rsr/agent-attachments--row id) :snapshot-key))
      (cl-letf (((symbol-function 'message) (lambda (fmt &rest args) (setq message (apply #'format fmt args)))))
        (should-not (rsr/agent-attachments-test--diff s)))
      (should (string-match-p "first submitted snapshot" message))
      (let ((row (rsr/agent-attachments--row id)))
        (should (plist-get row :snapshot-key))
        (should-not (plist-get row :read-at))
        (let ((snapshot (rsr/agent-sessions--file-snapshot-row
                         (list (list (plist-get row :snapshot-kind) (plist-get row :snapshot-key)))
                         (plist-get row :snapshot-path))))
          (should (equal "now\n" (with-temp-buffer
                                   (insert-file-contents (plist-get snapshot :current-path))
                                   (buffer-string)))))))))

(ert-deftest rsr/agent-attachments-diff-refuses-what-was-not-sent ()
  (rsr/agent-attachments-test--with-versions
    (write-region "x\n" nil "report.md" nil 'silent)
    (rsr/agent-attachments--attach s 'file (concat "file:" (file-truename "report.md")) nil)
    (should-error (rsr/agent-attachments-test--diff s) :type 'user-error)))

;;; The dashboard's inbox counts follow the list's inbox changes

(defmacro rsr/agent-attachments-test--counting-refreshes (var &rest body)
  "Run BODY, adding one to VAR for each dashboard refresh it asks for."
  (declare (indent 1))
  `(cl-letf (((symbol-function 'rsr/agent-sessions--refresh-if-visible)
              (lambda (&rest _) (setq ,var (1+ ,var)))))
     ,@body))

(ert-deftest rsr/agent-attachments-list-removing-an-inbox-item-refreshes-the-dashboard ()
  (rsr/agent-attachments-test--with-tree
    (let ((refreshes 0))
      (rsr/agent-attachments--attach s 'other "https://example.invalid/r" "Removable" 'inbox "sender")
      (let ((picker (rsr/agent-attachments-test--search-at s)) asked)
        (rsr/agent-attachments-test--counting-refreshes refreshes
          (cl-letf (((symbol-function 'y-or-n-p) (lambda (prompt) (setq asked prompt) t)))
            (rsr/agent-attachments-test--act picker "Removable" "k")))
        (should (string-prefix-p "Dismiss Removable from " asked)))
      (should (= 1 refreshes)))))

(ert-deftest rsr/agent-attachments-list-opening-an-inbox-item-refreshes-the-dashboard ()
  (rsr/agent-attachments-test--with-tree
    (let ((refreshes 0))
      (rsr/agent-attachments--attach s 'other "https://example.invalid/o" "Openable" 'inbox "sender")
      (rsr/agent-attachments-test--counting-refreshes refreshes
        (cl-letf (((symbol-function 'browse-url) #'ignore)
                  ((symbol-function 'rsr/agent-workspace--before-jump) #'ignore))
          (rsr/agent-attachments-test--inspect-search
           (lambda () (rsr/agent-search (rsr/agent-search--line s))) #'car)))
      (should (= 1 refreshes)))))

(ert-deftest rsr/agent-attachments-list-bringing-in-an-inbox-item-refreshes-the-dashboard ()
  (rsr/agent-attachments-test--with-tree
    (let ((refreshes 0))
      (rsr/agent-attachments--attach s 'other "https://example.invalid/b" "Bringable" 'inbox "sender")
      (let ((picker (rsr/agent-attachments-test--search-at s)))
        (rsr/agent-attachments-test--counting-refreshes refreshes
          (cl-letf (((symbol-function 'rsr/agent-attachments-bring-in) #'ignore))
            (rsr/agent-attachments-test--act picker "Bringable" "y"))))
      (should (= 1 refreshes)))))

(ert-deftest rsr/agent-attachments-list-moving-an-inbox-item-refreshes-the-dashboard ()
  (rsr/agent-attachments-test--with-tree
    (let ((refreshes 0))
      (rsr/agent-attachments--attach s 'other "https://example.invalid/m" "Movable" 'inbox "sender")
      (let ((picker (rsr/agent-attachments-test--search-at s)))
        (rsr/agent-attachments-test--counting-refreshes refreshes
          (cl-letf (((symbol-function 'rsr/agent-attachments--read-owner) (lambda (&rest _) a2)))
            (rsr/agent-attachments-test--act picker "Movable" "m"))))
      (should (= 1 refreshes)))))

(ert-deftest rsr/agent-attachments-diff-marking-read-refreshes-the-dashboard ()
  (rsr/agent-attachments-test--with-versions
    (let* ((file (expand-file-name "report.md"))
           (path (progn (rsr/agent-attachments-test--save-version '("session" "sid") file "one\n")
                        (rsr/agent-attachments-test--save-version '("session" "sid") file "two\n")))
           (refreshes 0))
      (rsr/agent-attachments-test--sent-file s path '(("session" "sid")))
      (rsr/agent-attachments-test--counting-refreshes refreshes
        (should (rsr/agent-attachments-test--diff s)))
      (should (= 1 refreshes)))))

(ert-deftest rsr/agent-attachments-diff-refuses-a-directory-cleanly ()
  "A file attachment that names a directory is not copied: a message, no error from copy-file."
  (rsr/agent-attachments-test--with-versions
    (make-directory "report.md")
    (let ((id (rsr/agent-attachments-test--sent-file s (file-truename "report.md") nil)))
      (let ((err (should-error (rsr/agent-attachments-test--diff s) :type 'user-error)))
        (should (string-match-p "not a regular file" (cadr err))))
      (should-not (plist-get (rsr/agent-attachments--row id) :snapshot-key)))))

;;; Bulk edit actions

(ert-deftest rsr/agent-picker-bulk-remove-confirms-filtered-matches-once ()
  (skip-unless (require 'embark nil t))
  ;; Test both Embark's own confirmation and the batch action's fallback.
  (dolist (native-confirm '(t nil))
    (rsr/agent-attachments-test--with-db
      (let* ((a (plist-get (rsr/agent-attachments--attach s 'other "https://example.invalid/a" "Drop A") :id))
             (b (plist-get (rsr/agent-attachments--attach s 'other "https://example.invalid/b" "Drop B") :id))
             (c (plist-get (rsr/agent-attachments--attach s 'other "https://example.invalid/c" "Keep C") :id))
             (embark-confirm-act-all native-confirm)
             (embark-quit-after-action nil)
             (embark-indicators nil)
             (embark-prompter (lambda (map &rest _) (keymap-lookup map "k")))
             (refreshes 0)
             questions)
        (cl-letf (((symbol-function 'rsr/agent-sessions--refresh-if-visible)
                   (lambda (&rest _) (cl-incf refreshes)))
                  ((symbol-function 'y-or-n-p)
                   (lambda (question) (push question questions) t)))
          (let ((line (rsr/agent-search--line s)))
            (rsr/agent-attachments-test--inspect-search
             (lambda () (rsr/agent-search line))
             (lambda (choices)
               (with-temp-buffer
                 (insert line)
                 (let* ((matches (seq-filter (lambda (name) (string-prefix-p "Drop" name)) choices))
                        (raw (mapcar (lambda (name) (substring-no-properties (concat line name))) matches)))
                   (setq-local embark-candidate-collectors (list (lambda () (cons 'agent-attachment raw))))
                   (cl-letf (((symbol-function 'minibuffer-prompt-end) #'point-min)
                             ((symbol-function 'minibuffer-contents-no-properties) (lambda () line)))
                     (rsr/agent-search--setup)
                     (embark-act-all))))
               nil))))
        (should (= (length questions) 1))
        (unless native-confirm (should (equal '("Remove 2 attachments? ") questions)))
        (should (= refreshes 1))
        (should-not (rsr/agent-attachments--row a))
        (should-not (rsr/agent-attachments--row b))
        (should (rsr/agent-attachments--row c))))))

(ert-deftest rsr/agent-picker-bulk-move-and-relabel-share-one-destination-and-label ()
  (rsr/agent-attachments-test--with-db
    (let* ((dest (rsr/agent-attachments--owner 'workspace w))
           (a (plist-get (rsr/agent-attachments--attach s 'other "https://example.invalid/a" "A") :id))
           (b (plist-get (rsr/agent-attachments--attach s 'other "https://example.invalid/b" "B" 'inbox) :id))
           (derived '(:derived t :target "file:/repo/"))
           (targets (cons derived (mapcar #'rsr/agent-attachments--row (list a b))))
           (refreshes 0) (destinations 0) (labels 0) messages)
      (cl-letf (((symbol-function 'rsr/agent-sessions--refresh-if-visible) (lambda (&rest _) (cl-incf refreshes)))
                ((symbol-function 'y-or-n-p) (lambda (_) (ert-fail "asked for extra confirmation")))
                ((symbol-function 'message) (lambda (fmt &rest args) (push (apply #'format fmt args) messages)))
                ((symbol-function 'rsr/agent-attachments--read-owner)
                 (lambda (&rest _) (cl-incf destinations) dest))
                ((symbol-function 'read-string) (lambda (&rest _) (cl-incf labels) "Shared")))
        (rsr/agent-attachments-move-row targets)
        (rsr/agent-attachments-relabel (cons derived (mapcar #'rsr/agent-attachments--row (list a b)))))
      (should (= 2 refreshes))
      (should (equal '("Skipped 1 derived row" "Skipped 1 derived row") messages))
      (should (= 1 destinations labels))
      (dolist (id (list a b))
        (let ((row (rsr/agent-attachments--row id)))
          (should (equal (rsr/agent-attachments--row-owner row) dest))
          (should (equal (plist-get row :label) "Shared")))))))

(ert-deftest rsr/agent-picker-bulk-remove-rolls-back-if-any-write-fails ()
  (rsr/agent-attachments-test--with-db
    (let* ((a (plist-get (rsr/agent-attachments--attach s 'other "https://example.invalid/a" "A") :id))
           (b (plist-get (rsr/agent-attachments--attach s 'other "https://example.invalid/b" "B") :id))
           (detach (symbol-function 'rsr/agent-attachments--detach)))
      (cl-letf (((symbol-function 'y-or-n-p) (lambda (_) t))
                ((symbol-function 'rsr/agent-attachments--detach)
                 (lambda (id &optional db)
                   (should db)
                   (if (= id b) (error "write failed") (funcall detach id db)))))
        (should-error (rsr/agent-attachments-remove (mapcar #'rsr/agent-attachments--row (list a b)))))
      (should (rsr/agent-attachments--row a))
      (should (rsr/agent-attachments--row b)))))
