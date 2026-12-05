;;; agent-workflow-test.el --- Tests for workflow v2 pieces  -*- lexical-binding: t; -*-

(require 'ert)
(require 'agent-sessions)
(require 'agent-workflow)

(defvar projectile-known-projects)
(defvar magit-repository-directories)

(defmacro rsr/agent-workflow-test--with-db (&rest body)
  "Run BODY with an isolated database and empty folder registrations."
  (declare (indent 0) (debug t))
  `(let* ((db-file (make-temp-file "agent-workflow-test-"))
          (rsr/agent-sessions-db-file db-file)
          (rsr/agent-sessions--db nil)
          (rsr/agent-sessions--registered-folders nil))
     (unwind-protect
         (progn ,@body)
       (when (sqlitep rsr/agent-sessions--db)
         (sqlite-close rsr/agent-sessions--db))
       (dolist (path (list db-file (concat db-file "-wal") (concat db-file "-shm")))
         (when (file-exists-p path) (delete-file path))))))

(defmacro rsr/agent-workflow-test--with-session (session &rest body)
  "Run BODY with every share lookup resolving to SESSION."
  (declare (indent 1) (debug t))
  `(cl-letf (((symbol-function 'rsr/agent-sessions--session-for-id)
              (lambda (_) ,session))
             ((symbol-function 'rsr/agent-sessions--refresh-if-visible) #'ignore))
     ,@body))

;;;; Folder registration

(ert-deftest rsr/agent-workflow-share-folder-stores-plans-and-code ()
  (rsr/agent-workflow-test--with-db
    (let ((session (list :agent-session-id "thread-1"))
          (plans (file-name-as-directory (file-truename (make-temp-file "plans-" t))))
          (code (file-name-as-directory (file-truename (make-temp-file "code-" t)))))
      (rsr/agent-workflow-test--with-session session
        (should (string-prefix-p "Folder plans"
                                 (rsr/agent-sessions-share-folder "t1" "plans" plans)))
        (should (string-prefix-p "Folder code"
                                 (rsr/agent-sessions-share-folder "t1" "code" code))))
      (should (equal (rsr/agent-sessions--session-folder-paths session "plans")
                     (list plans)))
      (should (equal (rsr/agent-sessions--session-folder-paths session "code")
                     (list code)))
      ;; Survives a reload from the database.
      (setq rsr/agent-sessions--registered-folders nil)
      (should (equal (rsr/agent-sessions--session-folder-paths session "code")
                     (list code))))))

(ert-deftest rsr/agent-workflow-share-folder-keeps-every-code-folder-once ()
  (rsr/agent-workflow-test--with-db
    (let ((session (list :agent-session-id "thread-2"))
          (a (file-name-as-directory (file-truename (make-temp-file "code-a-" t))))
          (b (file-name-as-directory (file-truename (make-temp-file "code-b-" t)))))
      (rsr/agent-workflow-test--with-session session
        (rsr/agent-sessions-share-folder "t2" "code" a)
        (rsr/agent-sessions-share-folder "t2" "code" b)
        (rsr/agent-sessions-share-folder "t2" "code" a))
      (should (equal (rsr/agent-sessions--session-folder-paths session "code")
                     (list a b))))))

(ert-deftest rsr/agent-workflow-share-folder-plans-replaces ()
  "A session works on one task, so a new Plans folder is its plan, first; the
old one stays attached, and registering it again makes it the plan again."
  (rsr/agent-workflow-test--with-db
    (let ((session (list :agent-session-id "thread-3"))
          (a (file-name-as-directory (file-truename (make-temp-file "plans-a-" t))))
          (b (file-name-as-directory (file-truename (make-temp-file "plans-b-" t)))))
      (rsr/agent-workflow-test--with-session session
        (rsr/agent-sessions-share-folder "t3" "plans" a)
        (rsr/agent-sessions-share-folder "t3" "plans" b)
        (should (equal (rsr/agent-sessions--session-folder-paths session "plans")
                       (list b a)))
        (cl-letf (((symbol-function 'rsr/agent-sessions--now)
                   (let ((now (rsr/agent-sessions--now))) (lambda () (1+ now)))))
          (rsr/agent-sessions-share-folder "t3" "plans" a))
        (should (equal (rsr/agent-sessions--session-folder-paths session "plans")
                       (list a b)))))))

(ert-deftest rsr/agent-workflow-share-folder-keeps-attached-plans ()
  "Registering a Plans folder through `emacs-share folder' never removes a
plan folder attached by hand: it keeps its label, and the list edits it."
  (rsr/agent-workflow-test--with-db
    (let* ((buf (generate-new-buffer " *plans-session*"))
           (session (list :agent-session-id "thread-5" :buffer buf))
           (mine (file-name-as-directory (file-truename (make-temp-file "plans-mine-" t))))
           (task (file-name-as-directory (file-truename (make-temp-file "plans-task-" t))))
           (rows (lambda ()
                   (sqlite-select (rsr/agent-sessions--db)
                                  "SELECT target, label FROM attachments
                                    WHERE owner_kind = 'session' AND owner_key = 'thread-5'
                                    ORDER BY target"))))
      (unwind-protect
          (rsr/agent-workflow-test--with-session session
            (cl-letf (((symbol-function 'rsr/agent-sessions--live-entries)
                       (lambda () (list (list :session session)))))
              (let ((owner (rsr/agent-attachments--owner 'session "thread-5")))
                (rsr/agent-workspace--ensure-member session)
                (should (eq 'added (plist-get (rsr/agent-attachments--attach
                                               owner 'plan (concat "file:" mine) "Mine")
                                              :result)))))
            (dotimes (_ 2)
              (should (string-prefix-p "Folder plans"
                                       (rsr/agent-sessions-share-folder "t5" "plans" task))))
            (should (equal (sort (list (list (concat "file:" mine) "Mine")
                                       (list (concat "file:" task) nil))
                                 (lambda (x y) (string< (car x) (car y))))
                           (funcall rows)))
            (should (equal (list task mine)
                           (rsr/agent-sessions--session-folder-paths session "plans")))
            ;; The list shows it as an attachment it can edit, under its label.
            (should (seq-find (lambda (r) (and (equal (plist-get r :label) "Mine")
                                               (plist-get r :id)
                                               (eq (plist-get r :kind) 'plan)))
                              (rsr/agent-attachments--collect
                               (list (rsr/agent-attachments--owner 'session "thread-5"))))))
        (kill-buffer buf)))))

(ert-deftest rsr/agent-workflow-share-folder-refuses-bad-input ()
  (rsr/agent-workflow-test--with-db
    (let ((session (list :agent-session-id "thread-4")))
      (rsr/agent-workflow-test--with-session session
        (should (string-prefix-p "Unknown folder kind"
                                 (rsr/agent-sessions-share-folder "t4" "bogus" "/tmp")))
        (should (string-prefix-p "No such directory"
                                 (rsr/agent-sessions-share-folder
                                  "t4" "code" "/no/such/dir/anywhere"))))
      (should-not (rsr/agent-sessions--session-folder-paths session "code")))))

;;;; Dashboard `O' removal and `y' bring-in

(ert-deftest rsr/agent-sessions-O-is-unbound ()
  (should-not (lookup-key rsr/agent-sessions-mode-map (kbd "O")))
  (should (eq (lookup-key rsr/agent-sessions-mode-map (kbd "y"))
              #'rsr/agent-sessions-bring-in))
  (should (eq (lookup-key rsr/agent-sessions-mode-map (kbd "W"))
              #'rsr/agent-sessions-toggle-working-view)))

(ert-deftest rsr/agent-workflow-reload-clears-the-retired-O ()
  "Loading agent-workflow.el over an Emacs that still has `O' bound unbinds it."
  (let ((file (locate-library "agent-workflow.el")))
    (unwind-protect
        (progn
          (define-key rsr/agent-sessions-mode-map (kbd "O") #'ignore)
          (let ((inhibit-message t)) (load-file file))
          (should-not (lookup-key rsr/agent-sessions-mode-map (kbd "O"))))
      (define-key rsr/agent-sessions-mode-map (kbd "O") nil))))

(ert-deftest rsr/agent-sessions-y-brings-an-inbox-item-in ()
  "`y' on a session row sends the read line and turns the inbox row into an attachment."
  (rsr/agent-workflow-test--with-db
    (let* ((w (rsr/agent-workspace--create "BringInWS"))
           (buf (generate-new-buffer " *bring-in-buf*"))
           (dashboard (generate-new-buffer " *bring-in-dash*"))
           (file (file-truename (make-temp-file "bring-in-")))
           (rsr/agent-sessions (make-hash-table :test 'equal))
           (session (list :buffer buf :agent-session-id "sid-y" :agent-type "claude"
                          :status 'stopped))
           (entry (list :id "ty" :title "Parent" :session session))
           sent)
      (unwind-protect
          (progn
            (puthash "ty" session rsr/agent-sessions)
            (rsr/agent-workspace--member-set "sid-y" w)
            (rsr/agent-attachments--attach
             (rsr/agent-attachments--owner 'session "sid-y")
             'file (concat "file:" file) "Findings" 'inbox)
            (with-current-buffer dashboard
              (rsr/agent-sessions-mode)
              (let ((inhibit-read-only t))
                (magit-insert-section (rsr/agent-sessions-root)
                  (magit-insert-section (rsr/agent-session-workspace
                                         (list :id w :name "BringInWS"))
                    (magit-insert-heading "BringInWS\n")
                    (magit-insert-section (rsr/agent-session-row "ty")
                      (magit-insert-heading "Parent\n")))))
              (goto-char (point-min))
              (search-forward "Parent")
              (beginning-of-line)
              (cl-letf (((symbol-function 'rsr/agent-sessions--live-entries)
                         (lambda () (list entry)))
                        ((symbol-function 'rsr/agent-sessions--prompt-agent-p)
                         (lambda (_) t))
                        ((symbol-function 'rsr/agent-sessions--terminal-send)
                         (lambda (b text) (setq sent (list b text))))
                        ((symbol-function 'rsr/agent-sessions--refresh-if-visible) #'ignore))
                (rsr/agent-sessions-bring-in)))
            (should (eq (car sent) buf))
            (should (equal (cadr sent) (format "Read %s (Findings)" file)))
            (let ((owner (rsr/agent-attachments--owner 'session "sid-y")))
              (should-not (rsr/agent-attachments--rows (list owner) nil 'inbox))
              (should (= 1 (length (rsr/agent-attachments--rows
                                    (list owner) nil 'attachment))))))
        (mapc #'kill-buffer (list buf dashboard))
        (delete-file file)))))

(defun rsr/agent-workflow-test--y-on-heading (heading-type)
  "Press `y' on a HEADING-TYPE heading whose only unread item is on a member.
HEADING-TYPE is `folder' or `workspace'.  Return the read line the agent got."
  (rsr/agent-workflow-test--with-db
    (let* ((w (rsr/agent-workspace--create "HeadingBringWS"))
           (f (rsr/agent-sessions--folder-create "Tasks" w))
           (fid (plist-get f :id))
           (buf (generate-new-buffer " *heading-y-buf*"))
           (dashboard (generate-new-buffer " *heading-y-dash*"))
           (file (file-truename (make-temp-file "heading-y-")))
           (rsr/agent-sessions (make-hash-table :test 'equal))
           (session (list :buffer buf :agent-session-id "sid-hy" :agent-type "claude"
                          :status 'stopped))
           (entry (list :id "thy" :title "Worker" :session session))
           sent)
      (unwind-protect
          (progn
            (puthash "thy" session rsr/agent-sessions)
            (rsr/agent-workspace--member-set "sid-hy" w fid)
            (rsr/agent-attachments--attach
             (rsr/agent-attachments--owner 'session "sid-hy")
             'file (concat "file:" file) "Findings" 'inbox)
            (with-current-buffer dashboard
              (rsr/agent-sessions-mode)
              (let ((inhibit-read-only t))
                (magit-insert-section (rsr/agent-sessions-root)
                  (magit-insert-section (rsr/agent-session-workspace
                                         (list :id w :name "HeadingBringWS"))
                    (magit-insert-heading "HeadingBringWS\n")
                    (magit-insert-section (rsr/agent-session-folder fid)
                      (magit-insert-heading "Tasks\n")
                      (magit-insert-section (rsr/agent-session-row "thy")
                        (magit-insert-heading "Worker\n"))))))
              (goto-char (point-min))
              (search-forward (if (eq heading-type 'folder) "Tasks" "HeadingBringWS"))
              (beginning-of-line)
              (cl-letf (((symbol-function 'rsr/agent-sessions--live-entries)
                         (lambda () (list entry)))
                        ((symbol-function 'rsr/agent-sessions--prompt-agent-p)
                         (lambda (_) t))
                        ((symbol-function 'rsr/agent-sessions--terminal-send)
                         (lambda (b text) (setq sent (list b text))))
                        ((symbol-function 'rsr/agent-sessions--refresh-if-visible) #'ignore))
                (rsr/agent-sessions-bring-in)))
            (should (eq (car sent) buf))
            (should-not (rsr/agent-attachments--rows
                         (list (rsr/agent-attachments--owner 'session "sid-hy"))
                         nil 'inbox))
            (cadr sent))
        (mapc #'kill-buffer (list buf dashboard))
        (delete-file file)))))

(ert-deftest rsr/agent-sessions-y-on-a-folder-heading-reaches-its-members ()
  "An unread item only on a member is reachable from the folder heading."
  (should (string-match-p "Findings" (rsr/agent-workflow-test--y-on-heading 'folder))))

(ert-deftest rsr/agent-sessions-y-on-a-workspace-heading-reaches-everything-in-it ()
  "An unread item only on a member is reachable from the workspace heading."
  (should (string-match-p "Findings" (rsr/agent-workflow-test--y-on-heading 'workspace))))

(ert-deftest rsr/agent-sessions-y-on-a-heading-labels-each-choice-by-owner ()
  "With items on several owners, the picker names the owner of each."
  (rsr/agent-workflow-test--with-db
    (let* ((w (rsr/agent-workspace--create "LabelWS"))
           (dashboard (generate-new-buffer " *label-y-dash*"))
           (rsr/agent-sessions (make-hash-table :test 'equal))
           choices)
      (unwind-protect
          (progn
            (rsr/agent-workspace--member-set "sid-lab" w)
            (rsr/agent-attachments--attach
             (rsr/agent-attachments--owner 'session "sid-lab")
             'file "file:/tmp/lab-a" "Findings" 'inbox)
            (rsr/agent-attachments--attach
             (rsr/agent-attachments--owner 'workspace w)
             'file "file:/tmp/lab-b" "Overview" 'inbox)
            (with-current-buffer dashboard
              (rsr/agent-sessions-mode)
              (let ((inhibit-read-only t))
                (magit-insert-section (rsr/agent-sessions-root)
                  (magit-insert-section (rsr/agent-session-workspace
                                         (list :id w :name "LabelWS"))
                    (magit-insert-heading "LabelWS\n"))))
              (goto-char (point-min))
              (cl-letf (((symbol-function 'completing-read)
                         (lambda (_prompt cs &rest _)
                           (setq choices (mapcar #'car cs))
                           (user-error "stop here")))
                        ((symbol-function 'rsr/agent-sessions--live-entries) #'ignore))
                (should-error (rsr/agent-sessions-bring-in) :type 'user-error)))
            (should (cl-some (lambda (c) (string-match-p "^LabelWS: Overview" c)) choices))
            (should (cl-some (lambda (c) (string-match-p "^sid-lab: Findings" c)) choices)))
        (kill-buffer dashboard)))))

(ert-deftest rsr/agent-sessions-y-in-a-shell-with-no-hook-yet-finds-its-member ()
  "Outside the dashboard, a member terminal the dashboard has no entry for still has its inbox."
  (rsr/agent-workflow-test--with-db
    (let* ((w (rsr/agent-workspace--create "ShellWS"))
           (buf (generate-new-buffer " *plain-shell*"))
           (rsr/agent-sessions (make-hash-table :test 'equal)))
      (unwind-protect
          (with-current-buffer buf
            (setq-local rsr/agent-session-id "term-plain")
            (let ((key (rsr/agent-workspace--session-key (list :buffer buf))))
              (rsr/agent-workspace--member-set key w)
              (should (equal (list (cons 'session key))
                             (rsr/agent-sessions--inbox-owners-at-point)))))
        (kill-buffer buf)))))

(ert-deftest rsr/agent-sessions-y-on-a-folder-asks-which-agent ()
  "`y' on a folder asks which live agent should read a folder inbox item."
  (rsr/agent-workflow-test--with-db
    (let* ((w (rsr/agent-workspace--create "FolderBringWS"))
           (f (rsr/agent-sessions--folder-create "Tasks" w))
           (fid (plist-get f :id))
           (buf (generate-new-buffer " *folder-y-buf*"))
           (dashboard (generate-new-buffer " *folder-y-dash*"))
           (file (file-truename (make-temp-file "folder-y-")))
           (rsr/agent-sessions (make-hash-table :test 'equal))
           (session (list :buffer buf :agent-session-id "sid-fy" :agent-type "claude"
                          :status 'stopped))
           (entry (list :id "tfy" :title "Worker" :session session))
           asked sent)
      (unwind-protect
          (progn
            (puthash "tfy" session rsr/agent-sessions)
            (rsr/agent-workspace--member-set "sid-fy" w fid)
            (rsr/agent-attachments--attach
             (rsr/agent-attachments--owner 'folder fid)
             'file (concat "file:" file) "from Old: summary" 'inbox)
            (with-current-buffer dashboard
              (rsr/agent-sessions-mode)
              (let ((inhibit-read-only t))
                (magit-insert-section (rsr/agent-sessions-root)
                  (magit-insert-section (rsr/agent-session-workspace
                                         (list :id w :name "FolderBringWS"))
                    (magit-insert-heading "FolderBringWS\n")
                    (magit-insert-section (rsr/agent-session-folder fid)
                      (magit-insert-heading "Tasks\n")))))
              (goto-char (point-min))
              (search-forward "Tasks")
              (beginning-of-line)
              (cl-letf (((symbol-function 'rsr/agent-sessions--live-entries)
                         (lambda () (list entry)))
                        ((symbol-function 'rsr/agent-sessions--prompt-agent-p)
                         (lambda (_) t))
                        ((symbol-function 'completing-read)
                         (lambda (prompt choices &rest _)
                           (push prompt asked)
                           (caar choices)))
                        ((symbol-function 'rsr/agent-sessions--terminal-send)
                         (lambda (b text) (setq sent (list b text))))
                        ((symbol-function 'rsr/agent-sessions--refresh-if-visible) #'ignore))
                (rsr/agent-sessions-bring-in)))
            (should asked)
            (should (eq (car sent) buf))
            (should (string-match-p (regexp-quote file) (cadr sent)))
            (should-not (rsr/agent-attachments--rows
                         (list (rsr/agent-attachments--owner 'folder fid)) nil 'inbox))
            (should (= 1 (length (rsr/agent-attachments--rows
                                  (list (rsr/agent-attachments--owner 'session "sid-fy"))
                                  nil 'attachment)))))
        (mapc #'kill-buffer (list buf dashboard))
        (delete-file file)))))

;;;; Launch keys (`C-c i w', dashboard `c' and `y')

(defconst rsr/agent-workflow-test--key-table
  '(("r" . "clarify-requirements") ("R" . "review-requirements")
    ("p" . "plan-implementation") ("P" . "review-plan")
    ("i" . "implement-plan") ("I" . "review-implementation")
    ("w" . "issue-workflow") ("e" . "explore-session") ("x" . "fix-bug"))
  "The confirmed key table (decisions.org, \"Key bindings are designed deliberately\").")

(defmacro rsr/agent-workflow-test--capturing-launch (&rest body)
  "Run BODY with launches recorded in `launched' (newest first) instead of run."
  (declare (indent 0) (debug t))
  `(let (launched)
     (cl-letf (((symbol-function 'rsr/agent-workflow--launch)
                (lambda (&rest args) (push args launched) "opened")))
       ,@body)))

(defun rsr/agent-workflow-test--plans-root ()
  "A temporary Plans root with tasks `proj/task-a' and `task-b'."
  (let ((root (file-name-as-directory (file-truename (make-temp-file "plans-root-" t)))))
    (dolist (task '("proj/task-a" "task-b"))
      (make-directory (expand-file-name task root) t)
      (with-temp-file (expand-file-name (concat task "/requirements.org") root)
        (insert "#+status: DRAFT\n")))
    (make-directory (expand-file-name "templates" root))
    (with-temp-file (expand-file-name "templates/requirements.org" root) (insert ""))
    root))

(ert-deftest rsr/agent-workflow-each-top-level-key-launches-its-skill ()
  (let* ((root (rsr/agent-workflow-test--plans-root))
         (rsr/agent-workflow-plans-directory root))
    (dolist (pair rsr/agent-workflow-test--key-table)
      (rsr/agent-workflow-test--capturing-launch
        (cl-letf (((symbol-function 'completing-read)
                   (lambda (&rest _) "task-b")))
          (call-interactively (lookup-key rsr/agent-workflow-map (kbd (car pair)))))
        (should (equal (plist-get (car launched) :skill) (cdr pair)))
        (should (equal (plist-get (car launched) :agent) "claude"))
        (should (equal (plist-get (car launched) :task)
                       (file-name-as-directory (expand-file-name "task-b" root))))
        (should-not (plist-get (car launched) :parent))))))

(ert-deftest rsr/agent-workflow-prefix-argument-selects-pi ()
  (let ((rsr/agent-workflow-plans-directory (rsr/agent-workflow-test--plans-root)))
    (rsr/agent-workflow-test--capturing-launch
      (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "task-b")))
        (let ((current-prefix-arg '(4)))
          (call-interactively #'rsr/agent-workflow-plan-implementation)))
      (should (equal (plist-get (car launched) :agent) "pi")))))

(ert-deftest rsr/agent-workflow-top-level-asks-for-the-task-with-no-prefill ()
  (let ((rsr/agent-workflow-plans-directory (rsr/agent-workflow-test--plans-root))
        calls)
    (rsr/agent-workflow-test--capturing-launch
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (_prompt collection _pred _require initial _hist default &rest _)
                   (push (list (all-completions "" collection) initial default) calls)
                   (car (all-completions "" collection)))))
        (call-interactively #'rsr/agent-workflow-plan-implementation)
        (call-interactively #'rsr/agent-workflow-clarify-requirements)))
    (pcase-let ((`((,clarify-choices ,i2 ,d2) (,plan-choices ,i1 ,d1)) calls))
      (should-not (or i1 d1 i2 d2))
      (should (equal (sort (copy-sequence plan-choices) #'string<)
                     '("proj/task-a" "task-b")))
      (should-not (member "templates" plan-choices))
      (should (member rsr/agent-workflow-new-task-choice clarify-choices))
      (should-not (member rsr/agent-workflow-new-task-choice plan-choices)))))

(ert-deftest rsr/agent-workflow-new-task-launches-without-a-task ()
  (let ((rsr/agent-workflow-plans-directory (rsr/agent-workflow-test--plans-root)))
    (rsr/agent-workflow-test--capturing-launch
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (&rest _) rsr/agent-workflow-new-task-choice)))
        (call-interactively #'rsr/agent-workflow-clarify-requirements))
      (should (equal (plist-get (car launched) :skill) "clarify-requirements"))
      (should-not (plist-get (car launched) :task)))))

(defun rsr/agent-workflow-test--plan-dir (name)
  "A fresh task folder NAME-… as a truename directory."
  (file-name-as-directory (file-truename (make-temp-file (concat name "-") t))))

(ert-deftest rsr/agent-workflow-child-asks-with-several-plans ()
  "With several plans attached the child's task is asked for, never the
first by default, and the chosen one decides the task and the brief's folder."
  (rsr/agent-workflow-test--with-db
    (let* ((a (rsr/agent-workflow-test--plan-dir "plan-a"))
           (b (rsr/agent-workflow-test--plan-dir "plan-b"))
           (parent (list :agent-session-id "thread-p" :buffer nil))
           asked)
      (rsr/agent-sessions--attach-session parent "plan" a nil 'attachment)
      (rsr/agent-sessions--attach-session parent "plan" b nil 'attachment)
      (rsr/agent-workflow-test--capturing-launch
        (cl-letf (((symbol-function 'rsr/agent-workflow--parent-session)
                   (lambda () (cons "term-p" parent)))
                  ((symbol-function 'completing-read)
                   (lambda (prompt collection &optional _pred _req _init _hist def)
                     (push (list prompt (copy-sequence collection) def) asked)
                     (car (seq-find (lambda (c) (string-match-p "plan-b" (car c))) collection)))))
          (call-interactively (lookup-key rsr/agent-workflow-map (kbd "c P"))))
        (should (= 1 (length asked)))
        (should (equal "Which plan: " (car (car asked))))
        (should (= 2 (length (nth 1 (car asked)))))
        (should-not (nth 2 (car asked)))
        (should (equal b (plist-get (car launched) :task)))
        (should (string-prefix-p b (plist-get (car launched) :dir)))))))

(ert-deftest rsr/agent-workflow-child-takes-the-one-plan ()
  (rsr/agent-workflow-test--with-db
    (let* ((a (rsr/agent-workflow-test--plan-dir "plan-a"))
           (parent (list :agent-session-id "thread-p" :buffer nil))
           asked)
      (write-region "" nil (expand-file-name "plan.org" a))
      (rsr/agent-sessions--attach-session parent "plan" a nil 'attachment)
      ;; A plan that is not a directory is not a task folder.
      (rsr/agent-sessions--attach-session parent "plan" (expand-file-name "plan.org" a) nil 'attachment)
      (rsr/agent-workflow-test--capturing-launch
        (cl-letf (((symbol-function 'rsr/agent-workflow--parent-session)
                   (lambda () (cons "term-p" parent)))
                  ((symbol-function 'completing-read)
                   (lambda (&rest _) (setq asked t) "x")))
          (call-interactively (lookup-key rsr/agent-workflow-map (kbd "c P"))))
        (should-not asked)
        (should (equal a (plist-get (car launched) :task)))))))

(ert-deftest rsr/agent-workflow-child-named-plan-is-used-without-asking ()
  "A task named at launch is used as is: plans A and B attached, launch
named B, no prompt, and the brief and the child's directory are in B."
  (rsr/agent-workflow-test--with-db
    (let* ((a (rsr/agent-workflow-test--plan-dir "plan-a"))
           (b (rsr/agent-workflow-test--plan-dir "plan-b"))
           (parent (list :agent-session-id "thread-p" :buffer nil)))
      (rsr/agent-sessions--attach-session parent "plan" a nil 'attachment)
      (rsr/agent-sessions--attach-session parent "plan" b nil 'attachment)
      (rsr/agent-workflow-test--capturing-launch
        (cl-letf (((symbol-function 'rsr/agent-workflow--parent-session)
                   (lambda () (cons "term-p" parent)))
                  ((symbol-function 'completing-read)
                   (lambda (&rest _) (ert-fail "asked although the task was named"))))
          (rsr/agent-workflow-open-child "review-plan" "claude" nil b))
        (let ((args (car launched)))
          (should (equal b (plist-get args :task)))
          (should (string-prefix-p b (plist-get args :dir)))
          (should (string-prefix-p b (plist-get args :brief)))
          (should (string-match-p (regexp-quote b)
                                  (with-temp-buffer
                                    (insert-file-contents (plist-get args :brief))
                                    (buffer-string)))))))))

(ert-deftest rsr/agent-workflow-child-with-no-plan-asks-for-a-task-folder ()
  (rsr/agent-workflow-test--with-db
    (let ((task (rsr/agent-workflow-test--plan-dir "task"))
          (parent (list :agent-session-id "thread-p" :buffer nil)))
      (rsr/agent-workflow-test--capturing-launch
        (cl-letf (((symbol-function 'rsr/agent-workflow--parent-session)
                   (lambda () (cons "term-p" parent)))
                  ((symbol-function 'rsr/agent-workflow--read-task)
                   (lambda (&rest _) task)))
          (call-interactively (lookup-key rsr/agent-workflow-map (kbd "c P"))))
        (should (equal task (plist-get (car launched) :task)))))))

(ert-deftest rsr/agent-workflow-child-inherits-the-parent-task-folder ()
  (rsr/agent-workflow-test--with-db
    (let* ((task (file-name-as-directory (file-truename (make-temp-file "task-" t))))
           (parent (list :agent-session-id "thread-p" :buffer nil))
           asked)
      (rsr/agent-sessions--attach-session parent "plan" task nil 'attachment)
      (rsr/agent-workflow-test--capturing-launch
        (cl-letf (((symbol-function 'rsr/agent-workflow--parent-session)
                   (lambda () (cons "term-p" parent)))
                  ((symbol-function 'completing-read)
                   (lambda (&rest _) (setq asked t) "x")))
          (call-interactively (lookup-key rsr/agent-workflow-map (kbd "c P"))))
        (should-not asked)
        (let ((args (car launched)))
          (should (equal (plist-get args :skill) "review-plan"))
          (should (equal (plist-get args :task) task))
          (should (equal (plist-get args :parent) "term-p"))
          (should (string-prefix-p (expand-file-name "artifacts/" task)
                                   (plist-get args :dir)))
          (should (file-exists-p (plist-get args :brief))))))))

(ert-deftest rsr/agent-workflow-dashboard-c-and-y-are-bound ()
  (should (eq (lookup-key rsr/agent-sessions-mode-map (kbd "c"))
              #'rsr/agent-workflow-child-menu))
  (should (eq (lookup-key rsr/agent-sessions-mode-map (kbd "y"))
              #'rsr/agent-sessions-bring-in))
  (should (eq (lookup-key rsr/agent-workflow-map (kbd "y"))
              #'rsr/agent-sessions-bring-in)))

(defmacro rsr/agent-workflow-test--with-menu-args (args &rest body)
  "Run BODY as if the workflow menu were open with ARGS."
  (declare (indent 1) (debug t))
  `(cl-letf (((symbol-function 'transient-args) (lambda (_) ,args)))
     ,@body))

(ert-deftest rsr/agent-workflow-menu-stage-uses-the-default-agent ()
  (let ((rsr/agent-workflow-plans-directory (rsr/agent-workflow-test--plans-root))
        (rsr/agent-sessions-default-agent 'pi)
        (rsr/agent-workflow-agent nil))
    (rsr/agent-workflow-test--capturing-launch
      (rsr/agent-workflow-test--with-menu-args nil
        (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "task-b")))
          (call-interactively #'rsr/agent-workflow-menu-plan-implementation)))
      (should (equal (plist-get (car launched) :skill) "plan-implementation"))
      (should (equal (plist-get (car launched) :agent) "pi"))
      (should-not (plist-get (car launched) :parent)))))

(ert-deftest rsr/agent-workflow-menu-agent-cycles-and-sticks ()
  (let ((rsr/agent-workflow-plans-directory (rsr/agent-workflow-test--plans-root))
        (rsr/agent-sessions-default-agent 'claude)
        (rsr/agent-workflow-agents '("claude" "pi" "agy"))
        (rsr/agent-workflow-agent nil))
    (rsr/agent-workflow-cycle-agent)
    (should (equal rsr/agent-workflow-agent "pi"))
    (rsr/agent-workflow-cycle-agent)
    (should (equal rsr/agent-workflow-agent "agy"))
    (should (string-match-p "agent \\[claude|pi|agy\\]"
                            (rsr/agent-workflow--agent-description)))
    (rsr/agent-workflow-test--capturing-launch
      (rsr/agent-workflow-test--with-menu-args nil
        (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "task-b")))
          (call-interactively #'rsr/agent-workflow-menu-review-plan)
          (call-interactively #'rsr/agent-workflow-menu-implement-plan)))
      (should (equal (mapcar (lambda (args) (plist-get args :agent)) launched)
                     '("agy" "agy"))))
    (rsr/agent-workflow-cycle-agent)
    (should (equal rsr/agent-workflow-agent "claude"))))

(ert-deftest rsr/agent-workflow-menu-without-agents-uses-the-default ()
  (let ((rsr/agent-sessions-default-agent 'pi)
        (rsr/agent-workflow-agents nil)
        (rsr/agent-workflow-agent nil))
    (should (equal (substring-no-properties (rsr/agent-workflow--agent-description))
                   "agent [pi]"))
    (rsr/agent-workflow-cycle-agent)
    (should (equal (rsr/agent-workflow--menu-agent) "pi"))))

(ert-deftest rsr/agent-workflow-menu-child-switch-opens-a-child ()
  (let ((rsr/agent-workflow-agent "pi") opened)
    (cl-letf (((symbol-function 'rsr/agent-workflow-open-child)
               (lambda (skill agent &optional model)
                 (setq opened (list 'child skill agent model))))
              ((symbol-function 'rsr/agent-workflow-open-top-level)
               (lambda (skill agent &optional model)
                 (setq opened (list 'top skill agent model)))))
      (rsr/agent-workflow-test--with-menu-args '("--child")
        (call-interactively #'rsr/agent-workflow-menu-review-plan))
      (should (equal opened '(child "review-plan" "pi" nil)))
      (rsr/agent-workflow-test--with-menu-args nil
        (call-interactively #'rsr/agent-workflow-menu-review-plan))
      (should (equal opened '(top "review-plan" "pi" nil))))))

(ert-deftest rsr/agent-workflow-menu-typed-model-wins-for-one-launch ()
  (let ((rsr/agent-workflow-agents
         '("claude" ("pi-local" :agent "pi" :model "ollama/qwen2.5-coder:32b")))
        opened)
    (cl-letf (((symbol-function 'rsr/agent-workflow-open-top-level)
               (lambda (skill agent &optional model)
                 (setq opened (list skill agent model)))))
      (let ((rsr/agent-workflow-agent "pi-local"))
        (rsr/agent-workflow-test--with-menu-args '("--model=ollama/llama3")
          (call-interactively #'rsr/agent-workflow-menu-review-plan))
        (should (equal opened '("review-plan" "pi" "ollama/llama3")))
        (rsr/agent-workflow-test--with-menu-args nil
          (call-interactively #'rsr/agent-workflow-menu-review-plan))
        (should (equal opened '("review-plan" "pi" "ollama/qwen2.5-coder:32b"))))
      (let ((rsr/agent-workflow-agent "claude"))
        (rsr/agent-workflow-test--with-menu-args nil
          (call-interactively #'rsr/agent-workflow-menu-review-plan))
        (should (equal opened '("review-plan" "claude" nil)))))))

(ert-deftest rsr/agent-workflow-menu-entry-runs-its-agent-on-its-model ()
  (let ((rsr/agent-workflow-plans-directory (rsr/agent-workflow-test--plans-root))
        (rsr/agent-sessions-default-agent 'claude)
        (rsr/agent-workflow-agents
         '("claude" ("pi-local" :agent "pi" :model "ollama/qwen2.5-coder:32b")))
        (rsr/agent-workflow-agent nil))
    (rsr/agent-workflow-cycle-agent)
    (should (equal rsr/agent-workflow-agent "pi-local"))
    (should (string-match-p "agent \\[claude|pi-local\\]"
                            (rsr/agent-workflow--agent-description)))
    (rsr/agent-workflow-test--capturing-launch
      (rsr/agent-workflow-test--with-menu-args nil
        (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "task-b")))
          (call-interactively #'rsr/agent-workflow-menu-plan-implementation)))
      (let ((args (car launched)))
        (should (equal (plist-get args :agent) "pi"))
        (should (equal (plist-get args :model) "ollama/qwen2.5-coder:32b"))
        (should (equal (member "--model" (rsr/agent-workflow--launch-argv args))
                       (append '("--model" "ollama/qwen2.5-coder:32b")
                               (cdr (member "ollama/qwen2.5-coder:32b"
                                            (rsr/agent-workflow--launch-argv args))))))))
    (rsr/agent-workflow-cycle-agent)
    (should (equal (rsr/agent-workflow--resolve rsr/agent-workflow-agent)
                   '("claude")))))

(ert-deftest rsr/agent-workflow-menu-has-every-stage-key ()
  (let ((suffixes (append (rsr/agent-workflow--stage-children nil)
                          (rsr/agent-workflow--stage-children t))))
    (should (equal (sort (mapcar (lambda (s) (plist-get (cdr s) :key)) suffixes) #'string<)
                   (sort (mapcar #'car rsr/agent-workflow-keys) #'string<)))
    (should (equal (sort (mapcar (lambda (s) (plist-get (cdr s) :key))
                                 (rsr/agent-workflow--stage-children t))
                         #'string<)
                   '("I" "P" "R")))))

(ert-deftest rsr/agent-workflow-tasks-without-a-workspace ()
  "A plans directory that does not exist yet lists no tasks."
  (let ((rsr/agent-workflow-plans-directory
         (expand-file-name "missing/" (make-temp-file "plans-" t))))
    (should-not (rsr/agent-workflow--tasks))))

(ert-deftest rsr/agent-workflow-launch-argv ()
  (should (equal (rsr/agent-workflow--launch-argv
                  (list :skill "review-plan" :task "/t/" :agent "pi" :parent "p1"
                        :slug "review-plan" :dir "/t/artifacts/r/" :brief "/t/artifacts/r/brief.md"))
                 '("--skill" "review-plan" "--agent" "pi" "--task" "/t/"
                   "--child" "--parent" "p1" "--slug" "review-plan"
                   "--dir" "/t/artifacts/r/" "--brief" "/t/artifacts/r/brief.md"
                   "--title" "review-plan")))
  (should (equal (rsr/agent-workflow--launch-argv
                  (list :skill "plan-implementation" :task "/t/" :agent "claude"))
                 '("--skill" "plan-implementation" "--agent" "claude" "--task" "/t/"
                   "--top" "--cwd" "/t/" "--title" "plan-implementation"))))

(ert-deftest rsr/agent-workflow-launch-does-not-block-emacs ()
  "The launcher calls back into Emacs, so launching must return before it exits.
The fake launcher waits for a file only this Emacs writes after `--launch'
returns, standing in for the `emacsclient' call a blocked Emacs never answers."
  (let* ((dir (make-temp-file "agent-launch-test-" t))
         (go (expand-file-name "go" dir))
         (rsr/agent-workflow-launcher (expand-file-name "agent-launch" dir))
         messages)
    (unwind-protect
        (progn
          (with-temp-file rsr/agent-workflow-launcher
            (insert "#!/bin/sh\n"
                    "i=0; while [ ! -e " (shell-quote-argument go) " ]; do\n"
                    "  i=$((i + 1)); [ $i -lt 50 ] || { echo blocked; exit 1; }; sleep 0.1\n"
                    "done\necho \"Opened $*\"\n"))
          (set-file-modes rsr/agent-workflow-launcher #o755)
          (cl-letf (((symbol-function 'message)
                     (lambda (fmt &rest args) (push (apply #'format fmt args) messages))))
            (let ((proc (rsr/agent-workflow--launch :skill "plan-implementation"
                                                    :agent "claude" :task "/t/")))
              (should (process-live-p proc))
              (write-region "" nil go nil 'silent)
              (while (process-live-p proc) (accept-process-output proc 0.1))
              (accept-process-output nil 0.1)))
          (should (equal messages '("Opened --skill plan-implementation --agent claude --task /t/ --top --cwd /t/ --title plan-implementation"))))
      (delete-directory dir t))))

(ert-deftest rsr/agent-workflow-launch-reports-failure ()
  (let* ((dir (make-temp-file "agent-launch-test-" t))
         (rsr/agent-workflow-launcher (expand-file-name "agent-launch" dir))
         messages)
    (unwind-protect
        (progn
          (with-temp-file rsr/agent-workflow-launcher
            (insert "#!/bin/sh\necho 'agent-launch: Emacs is not running' >&2\nexit 2\n"))
          (set-file-modes rsr/agent-workflow-launcher #o755)
          (cl-letf (((symbol-function 'message)
                     (lambda (fmt &rest args) (push (apply #'format fmt args) messages))))
            (let ((proc (rsr/agent-workflow--launch :skill "review-plan" :agent "pi")))
              (while (process-live-p proc) (accept-process-output proc 0.1))
              (accept-process-output nil 0.1)))
          (should (equal messages
                         '("agent-launch failed: agent-launch: Emacs is not running"))))
      (delete-directory dir t))))

;;;; `a': the user's review in Plannotator

(defun rsr/agent-workflow-test--inbox (session)
  "The inbox rows of SESSION, as plists."
  (rsr/agent-attachments--rows
   (list (rsr/agent-attachments--owner 'session (rsr/agent-workspace--session-key session)))
   nil 'inbox))

(defmacro rsr/agent-workflow-test--with-plannotator (script &rest body)
  "Run BODY with a fake Plannotator whose shell body is SCRIPT.
The fake gets the real arguments, so `$6' is the result file.  BODY sees
`task' (a task folder holding plan.org, attached to `session' as its plan),
`session', `shared' (the inbox rows of `session', read from the store each
time) and `messages'; `run' calls the command and waits."
  (declare (indent 1) (debug t))
  `(rsr/agent-workflow-test--with-db
     (let* ((bin (make-temp-file "plannotator-test-" t))
            (task (file-name-as-directory (file-truename (make-temp-file "task-" t))))
            (rsr/agent-workflow-plannotator (expand-file-name "plannotator" bin))
            (session (list :agent-session-id "thread-a"))
            messages)
       (unwind-protect
           (progn
             (with-temp-file rsr/agent-workflow-plannotator
               (insert "#!/bin/sh\n" ,script "\n"))
             (set-file-modes rsr/agent-workflow-plannotator #o755)
             (with-temp-file (expand-file-name "plan.org" task)
               (insert "#+title: Plan\n#+status: DRAFT\n"))
             (rsr/agent-sessions--attach-session session "plan" task nil 'attachment)
             (cl-letf (((symbol-function 'rsr/agent-workflow--parent-session)
                        (lambda () (cons "term-a" session)))
                       ((symbol-function 'completing-read)
                        (lambda (_prompt collection &rest _) (car (all-completions "" collection))))
                       ((symbol-function 'rsr/agent-sessions--refresh-if-visible) #'ignore)
                       ((symbol-function 'message)
                        (lambda (fmt &rest args) (push (apply #'format fmt args) messages))))
               (cl-symbol-macrolet ((shared (rsr/agent-workflow-test--inbox session)))
                 (cl-flet ((run ()
                             (let ((before (process-list)))
                               (rsr/agent-workflow-annotate)
                               (dolist (proc (seq-difference (process-list) before))
                                 (while (process-live-p proc)
                                   (accept-process-output proc 0.1)))
                               (accept-process-output nil 0.1))))
                   ,@body))))
         (delete-directory bin t)
         (delete-directory task t)))))

(defun rsr/agent-workflow-test--review-dirs (task)
  "The human-review folders under TASK's artifacts."
  (let ((artifacts (expand-file-name "artifacts" task)))
    (and (file-directory-p artifacts)
         (directory-files artifacts t "human-review"))))

(ert-deftest rsr/agent-workflow-annotate-argv ()
  (should (equal (rsr/agent-workflow--annotate-argv "/t/plan.org" "/t/r.json")
                 '("annotate" "/t/plan.org" "--gate" "--json"
                   "--result-file" "/t/r.json"))))

(ert-deftest rsr/agent-workflow-annotate-feedback-is-ready-to-bring-in ()
  (rsr/agent-workflow-test--with-plannotator
      "printf '{\"decision\":\"annotated\",\"feedback\":\"Step 2 misses the timeout.\"}' > \"$6\""
    (run)
    (let* ((dir (car (rsr/agent-workflow-test--review-dirs task)))
           (findings (with-temp-buffer
                       (insert-file-contents (expand-file-name "findings.md" dir))
                       (buffer-string))))
      (should (string-match-p "Decision: annotated" findings))
      (should (string-match-p "#\\+status: DRAFT" findings))
      (should (string-match-p "Step 2 misses the timeout\\." findings))
      (should (equal (length shared) 1))
      (let ((row (car shared)))
        (should (equal (plist-get row :target)
                       (concat "file:" (expand-file-name "summary.md" dir))))
        (should (equal (plist-get row :label) "human-review plan.org: ready to bring in"))))))

(ert-deftest rsr/agent-workflow-annotate-is-inbox ()
  "The review lands as an unread inbox item with its versions saved, never as
a plain attachment: it is something sent, and `y' brings it in."
  (rsr/agent-workflow-test--with-plannotator
      "printf '{\"decision\":\"annotated\",\"feedback\":\"Fix step 2.\"}' > \"$6\""
    (run)
    (should (equal (length shared) 1))
    (let ((row (car shared)))
      (should (eq (plist-get row :category) 'inbox))
      (should (eq (plist-get row :kind) 'file))
      (should-not (plist-get row :read-at))
      (should (plist-get row :snapshot-key))
      (should (equal 1 (caar (sqlite-select (rsr/agent-sessions--db)
                                            "SELECT COUNT(*) FROM shared_file_snapshots"))))
      ;; The plan itself is still the session's one plain attachment.
      (should (equal (list (concat "file:" task))
                     (mapcar (lambda (r) (plist-get r :target))
                             (rsr/agent-attachments--rows
                              (list (rsr/agent-attachments--owner
                                     'session (rsr/agent-workspace--session-key session)))
                              nil 'attachment)))))))

(ert-deftest rsr/agent-workflow-annotate-approval-is-recorded ()
  (rsr/agent-workflow-test--with-plannotator
      "printf '{\"decision\":\"approved\",\"feedback\":\"\"}' > \"$6\""
    (run)
    (let ((dir (car (rsr/agent-workflow-test--review-dirs task))))
      (should (string-match-p "approved, no feedback"
                              (with-temp-buffer
                                (insert-file-contents (expand-file-name "summary.md" dir))
                                (buffer-string))))
      (should (equal (length shared) 1)))))

(ert-deftest rsr/agent-workflow-annotate-dismissal-leaves-nothing ()
  (dolist (script '("printf '{\"decision\":\"dismissed\",\"feedback\":\"\"}' > \"$6\""
                    "exit 0"))
    (rsr/agent-workflow-test--with-plannotator script
      (run)
      (should-not (rsr/agent-workflow-test--review-dirs task))
      (should-not shared)
      (should (string-match-p "nothing saved" (car messages))))))

(ert-deftest rsr/agent-workflow-annotate-failure-is-reported ()
  (rsr/agent-workflow-test--with-plannotator
      "echo 'File not found' >&2; exit 2"
    (run)
    (should-not (rsr/agent-workflow-test--review-dirs task))
    (should-not shared)
    (should (equal (car messages) "Plannotator failed: File not found"))))

(ert-deftest rsr/agent-workflow-annotate-does-not-block-emacs ()
  "The review waits on the user, so the command must return while it runs."
  (rsr/agent-workflow-test--with-plannotator
      "while [ ! -e \"$6.go\" ]; do sleep 0.1; done; printf '{\"decision\":\"dismissed\"}' > \"$6\""
    (let ((before (process-list)))
      (rsr/agent-workflow-annotate)
      (let ((proc (car (seq-difference (process-list) before)))
            (dir (car (rsr/agent-workflow-test--review-dirs task))))
        (should (process-live-p proc))
        (write-region "" nil (expand-file-name "decision.json.go" dir) nil 'silent)
        (while (process-live-p proc) (accept-process-output proc 0.1))
        (accept-process-output nil 0.1)))))

(ert-deftest rsr/agent-workflow-annotate-asks-for-a-task-when-none-is-registered ()
  (rsr/agent-workflow-test--with-plannotator "exit 0"
    (setq session (list :agent-session-id "thread-unregistered"))
    (cl-letf (((symbol-function 'rsr/agent-workflow--read-task) (lambda (&rest _) task)))
      (run))
    (should (equal (rsr/agent-workflow--attached-plans session) (list task)))))

(ert-deftest rsr/agent-workflow-a-is-bound ()
  (should (eq (lookup-key rsr/agent-sessions-mode-map (kbd "a"))
              #'rsr/agent-workflow-annotate))
  (should (eq (lookup-key rsr/agent-workflow-map (kbd "a"))
              #'rsr/agent-workflow-annotate)))

(provide 'agent-workflow-test)
;;; agent-workflow-test.el ends here
