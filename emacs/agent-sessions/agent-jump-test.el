;;; agent-jump-test.el --- Tests for the C-c s keys  -*- lexical-binding: t; -*-

(require 'cl-lib)
(require 'ert)
(require 'agent-sessions)
(require 'agent-jump)
(require 'agent-attachments-test)

(defmacro rsr/agent-jump-test--with-tree (&rest body)
  "Run BODY with workspace W current, folder F in it, agents A1 and A2 in F.
`w' is W's id, `ws' W's owner, `f', `a1' and `a2' the others' owners."
  (declare (indent 0))
  `(let* ((jump-test-root (file-name-as-directory (make-temp-file "jump-" t)))
          (default-directory jump-test-root)
          (rsr/agent-sessions-db-file (expand-file-name "test.db" jump-test-root))
          (rsr/agent-sessions--db nil)
          (rsr/agent-sessions--db-failed nil)
          (rsr/agent-workspace-current nil)
          (rsr/agent-workspace--current-name nil)
          (rsr/agent-sessions--folders-loaded-p nil)
          (rsr/agent-sessions--folders nil)
          (rsr/agent-sessions--folder-assignments nil)
          (rsr/agent-sessions--workspace-assignments nil))
     (unwind-protect
         (let* ((w (rsr/agent-workspace--create "W"))
                (ws (rsr/agent-attachments--owner 'workspace w))
                (folder (rsr/agent-sessions--folder-create "F" w))
                (f (rsr/agent-attachments--owner 'folder (plist-get folder :id)))
                (a1 (rsr/agent-attachments--owner 'session "sid1"))
                (a2 (rsr/agent-attachments--owner 'session "sid2")))
           (setq rsr/agent-workspace-current w)
           (rsr/agent-workspace--member-set "sid1" w (plist-get folder :id))
           (rsr/agent-workspace--member-set "sid2" w (plist-get folder :id))
           (ignore ws f a1 a2)
           ,@body)
       (when (sqlitep rsr/agent-sessions--db) (sqlite-close rsr/agent-sessions--db))
       ;; Not `default-directory': it is buffer-local, and by now another buffer
       ;; may be current, one whose directory is the repository's.
       (delete-directory jump-test-root t))))

(defmacro rsr/agent-jump-test--at (owner &rest body)
  "Run BODY with the level at point being OWNER."
  (declare (indent 1))
  `(cl-letf (((symbol-function 'rsr/agent-attachments--level) (lambda () ,owner)))
     ,@body))

(defun rsr/agent-jump-test--targets (owner &optional kind)
  "The targets of the attachments of OWNER, of KIND."
  (mapcar (lambda (r) (plist-get r :target))
          (rsr/agent-attachments--rows (list owner) (and kind (list kind)) 'attachment)))

(ert-deftest rsr/agent-jump-keys-are-bound-but-not-global ()
  (should-not (lookup-key global-map (kbd "C-c s")))
  (should-not (lookup-key global-map (kbd "C-c S")))
  (should (keymapp rsr/agent-jump-map))
  (should (keymapp rsr/agent-jump-all-map))
  ;; Lowercase finds, uppercase attaches (A both an agent and a shell; T is a new shell).
  (dolist (kind rsr/agent-attachments-kinds)
    (let ((name (plist-get kind :kind)) (key (plist-get kind :key)))
      (should (eq (intern (format "rsr/agent-jump-find-%s" name)) (keymap-lookup rsr/agent-jump-map key)))
      (should (eq (intern (format "rsr/agent-jump-find-all-%s" name))
                  (keymap-lookup rsr/agent-jump-all-map key)))
      (unless (eq name 'terminal)
        (should (eq (intern (format "rsr/agent-jump-attach-%s" name))
                    (keymap-lookup rsr/agent-jump-map (upcase key)))))))
  (dolist (case '(("SPC" . rsr/agent-jump-list) ("b" . rsr/agent-jump-inbox)
                  ("e" . rsr/agent-jump-edit) ("l" . rsr/agent-jump-attach)
                  ("s" . rsr/agent-jump-switch) ("m" . rsr/agent-jump-move)
                  ("h" . rsr/agent-jump-history) ("d" . rsr/agent-jump-dashboard)
                  ("v" . rsr/agent-jump-working-view) ("T" . rsr/agent-jump-new-terminal)))
    (should (eq (cdr case) (keymap-lookup rsr/agent-jump-map (car case))))
    (should (commandp (cdr case))))
  (should-not (keymap-lookup rsr/agent-jump-map "D"))
  (should (eq 'rsr/agent-jump-list-all (keymap-lookup rsr/agent-jump-all-map "SPC")))
  (should-not (keymap-lookup rsr/agent-jump-all-map "l"))
  (should-not (keymap-lookup rsr/agent-jump-all-map "P"))
  (dolist (key '("p" "c" "w" "a" "t" "g" "n" "i" "r" "f" "o" "P" "C" "W" "A" "G" "N" "I" "R" "F" "O"))
    (should (commandp (keymap-lookup rsr/agent-jump-map key))))
  (should (equal "terminal" (plist-get (rsr/agent-attachments--kind 'terminal) :label)))
  (unwind-protect
      (progn (keymap-global-set "C-c s" 'rsr/agent-jump-map)
             (should (eq 'rsr/agent-jump-find-plan (key-binding (kbd "C-c s p")))))
    (keymap-global-unset "C-c s")))

(ert-deftest rsr/agent-jump-a-reload-drops-keys-the-new-code-no-longer-sets ()
  "Loading the file again leaves the maps as the new code builds them."
  (keymap-set rsr/agent-jump-all-map "s" #'ignore)
  (keymap-set rsr/agent-jump-map "Z" #'ignore)
  (define-key rsr/agent-keel-prefix-map (kbd "s") #'ignore)
  (define-key rsr/agent-keel-prefix-map (kbd "f") #'ignore)
  (let ((load-prefer-newer t) (inhibit-message t))
    (load (locate-library "agent-jump.el") nil t)
    (load (locate-library "agent-sessions-keel-layout.el") nil t))
  (should-not (keymap-lookup rsr/agent-jump-all-map "s"))
  (should-not (keymap-lookup rsr/agent-jump-map "Z"))
  (should (eq 'rsr/agent-jump-find-plan (keymap-lookup rsr/agent-jump-map "p")))
  (should (eq 'rsr/agent-workspace-switch (lookup-key rsr/agent-keel-prefix-map (kbd "s"))))
  (should (eq 'rsr/agent-keel-find-project (lookup-key rsr/agent-keel-prefix-map (kbd "f")))))

(ert-deftest rsr/agent-jump-find-a-single-attachment-opens-and-stamps-without-search ()
  (rsr/agent-jump-test--with-tree
    (let* ((target (concat "file:" (file-truename default-directory)))
           (id (plist-get (rsr/agent-attachments--attach a1 'plan target "One") :id))
           (inbox-id (plist-get (rsr/agent-attachments--attach a2 'plan "file:/zz/sent/" "Sent" 'inbox) :id))
           opened)
      (rsr/agent-attachments--attach a1 'other "https://example.invalid/x")
      (cl-letf (((symbol-function 'rsr/agent-workspace--before-jump) #'ignore)
                ((symbol-function 'rsr/agent-attachments--open-plan)
                 (lambda (row)
                   (should-not (plist-get (rsr/agent-attachments--row id) :visited-at))
                   (push (plist-get row :target) opened)))
                ((symbol-function 'rsr/agent-search--read) (lambda (&rest _) (ert-fail "opened search")))
                ((symbol-function 'y-or-n-p) (lambda (&rest _) (ert-fail "asked instead of opening"))))
        (rsr/agent-jump-test--at f (call-interactively #'rsr/agent-jump-find-plan)))
        (should (equal (list target) opened))
        (should (plist-get (rsr/agent-attachments--row id) :visited-at))
        (should-not (plist-get (rsr/agent-attachments--row inbox-id) :read-at))
      ;; A single missing attachment opens nothing and leaves visited_at nil.
      (let ((missing-id (plist-get (rsr/agent-attachments--attach a2 'note "file:/zz/missing-note.org" "Missing") :id)))
        (cl-letf (((symbol-function 'rsr/agent-search--read) (lambda (&rest _) (ert-fail "opened search"))))
          (rsr/agent-jump-test--at a2
            (should-not (call-interactively #'rsr/agent-jump-find-note))))
        (should-not (plist-get (rsr/agent-attachments--row missing-id) :visited-at))))))

(ert-deftest rsr/agent-jump-find-zero-or-several-opens-filtered-search ()
  (rsr/agent-jump-test--with-tree
    (let (opened)
      (cl-letf (((symbol-function 'rsr/agent-attachments--open)
                 (lambda (row) (push (plist-get row :target) opened)))
                ((symbol-function 'y-or-n-p) (lambda (&rest _) (ert-fail "asked instead of searching"))))
        ;; An inbox row doesn't count toward the shortcut, even if it's the only match.
        (rsr/agent-attachments--attach a2 'pr "https://github.com/o/r/pull/1" "Sent" 'inbox)
        (rsr/agent-jump-test--at a2
          (dolist (entry '(("b" . "@inbox ") ("r" . "@pr ")))
            (let ((picker (rsr/agent-attachments-test--inspect-search
                           (lambda () (call-interactively (keymap-lookup rsr/agent-jump-map (car entry)))))))
              (should (equal (concat "W › F › sid2 › " (cdr entry)) (plist-get picker :prompt)))
              (should (equal '("Sent") (rsr/agent-attachments-test--labels picker))))))
        ;; Zero matches of a kind opens the search prefilled with zero attachment candidates.
        (rsr/agent-jump-test--at a1
          (let ((picker (rsr/agent-attachments-test--inspect-search #'rsr/agent-jump-find-note)))
            (should (equal "W › F › sid1 › @note " (plist-get picker :prompt)))
            (should-not (rsr/agent-attachments-test--labels picker))))
        (should-not opened)
        (rsr/agent-attachments--attach a1 'plan "file:/zz/one/" "One")
        (rsr/agent-attachments--attach a1 'plan "file:/zz/two/" "Two")
        (rsr/agent-attachments--attach a1 'other "https://example.invalid/x" "Other")
        (rsr/agent-jump-test--at a1
          (let ((picker (rsr/agent-attachments-test--inspect-search
                         #'rsr/agent-jump-find-plan
                         (lambda (candidates) (rsr/agent-attachments-test--candidate "^Two " candidates)))))
            (should (equal "W › F › sid1 › @plan " (plist-get picker :prompt)))
            (should (eq 'agent-attachment (plist-get picker :category)))
            (should (equal '("One" "Two") (sort (rsr/agent-attachments-test--labels picker) #'string<)))))
        (should (equal '("file:/zz/two/") opened))))))

(defmacro rsr/agent-jump-test--with-members (&rest body)
  "Run BODY in the tree with agent sid3 and shell t9 loose in W, the dashboard
knowing all four.  Agents A1 and A2 are in F."
  (declare (indent 0))
  `(rsr/agent-jump-test--with-tree
     (let ((shell (generate-new-buffer " *jump-shell*")))
       (unwind-protect
           (progn
             (with-current-buffer shell (setq-local rsr/agent-session-id "t9"))
             (rsr/agent-workspace--member-set "sid3" w)
             (rsr/agent-workspace--member-set "t9" w)
             (cl-letf (((symbol-function 'rsr/agent-sessions--live-entries)
                        (lambda ()
                          (append
                           (mapcar (lambda (sid)
                                     (list :id (concat "id-" sid) :title (concat "title " sid)
                                           :session (list :agent-session-id sid :agent-type "claude"
                                                          :worktree-path "/zz/repo/")))
                                   '("sid1" "sid2" "sid3"))
                           (list (list :id "t9" :title "a shell"
                                       :session (list :buffer shell)))))))
               ,@body))
         (kill-buffer shell)))))

(ert-deftest rsr/agent-jump-members-are-found-as-agents-and-shells ()
  "C-c s a and C-c s t reach the level's own agents and shells (derived rows)."
  (rsr/agent-jump-test--with-members
    (cl-flet ((targets (owner kind)
                (mapcar (lambda (r) (plist-get r :target))
                        (rsr/agent-attachments--collect
                         (rsr/agent-attachments--below owner) (list kind) 'attachment))))
      ;; At the workspace: its loose agent and the folder's two; its shell.
      (should (equal (seq-sort #'string<
                               '("agent-session:claude::sid1::/zz/repo/"
                                 "agent-session:claude::sid2::/zz/repo/"
                                 "agent-session:claude::sid3::/zz/repo/"))
                     (seq-sort #'string< (targets ws 'agent))))
      (should (equal '("agent-terminal:t9") (targets ws 'terminal)))
      ;; At the folder: its two agents and no shell.
      (should (= 2 (length (targets f 'agent))))
      (should-not (targets f 'terminal))
      ;; An agent holds no members.
      (should-not (targets a1 'agent))
      (dolist (row (rsr/agent-attachments--collect (rsr/agent-attachments--below ws) '(agent terminal)))
        (should (plist-get row :derived))
        (should-not (plist-get row :id)))
      ;; An agent attached to its own workspace is not listed twice, wherever
      ;; its link says it was.
      (rsr/agent-attachments--attach ws 'agent "agent-session:claude::sid3::/other/" "Mine")
      (should (= 3 (length (targets ws 'agent)))))
    ;; One shell opens; several agents list.
    (let (opened)
      (cl-letf (((symbol-function 'rsr/agent-attachments--open)
                 (lambda (row) (push (plist-get row :target) opened) t)))
        (rsr/agent-jump-test--at ws (call-interactively #'rsr/agent-jump-find-terminal))
        (should (equal '("agent-terminal:t9") opened))
        (rsr/agent-jump-test--at f
          (let ((picker (rsr/agent-attachments-test--inspect-search #'rsr/agent-jump-find-agent)))
            (should (equal '("title sid1" "title sid2") (rsr/agent-attachments-test--labels picker)))))))))

(ert-deftest rsr/agent-jump-find-with-a-prefix-starts-at-the-workspace ()
  (rsr/agent-jump-test--with-tree
    (let (opened lines)
      (cl-letf (((symbol-function 'rsr/agent-attachments--open)
                 (lambda (row) (push (plist-get row :target) opened)))
                ((symbol-function 'rsr/agent-search--read) (lambda (line) (push line lines) nil)))
        (rsr/agent-attachments--attach f 'plan "file:/zz/folder-plan/" "In F")
        ;; From A1, the folder's plan is above. Both workspace variants can reach it.
        (rsr/agent-jump-test--at a1
          (call-interactively #'rsr/agent-jump-find-plan)
          ;; Zero matches of a kind opens the search prefilled with zero attachment candidates.
        (rsr/agent-jump-test--at a1
          (let ((picker (rsr/agent-attachments-test--inspect-search #'rsr/agent-jump-find-note)))
            (should (equal "W › F › sid1 › @note " (plist-get picker :prompt)))
            (should-not (rsr/agent-attachments-test--labels picker))))
        (should-not opened)
          (let ((current-prefix-arg '(4)))
            (call-interactively #'rsr/agent-jump-find-plan))
          (rsr/agent-jump-find-all-plan))
        (should (equal '("W › F › sid1 › @plan ") lines))
        (should (equal '("file:/zz/folder-plan/" "file:/zz/folder-plan/") opened))))))

(ert-deftest rsr/agent-jump-every-find-key-prefills-its-search-line ()
  (rsr/agent-jump-test--with-tree
    (let (lines)
      (cl-letf (((symbol-function 'rsr/agent-sessions--live-entries) #'ignore)
                ((symbol-function 'rsr/agent-search--read) (lambda (line) (push line lines) nil))
                ((symbol-function 'y-or-n-p) (lambda (&rest _) (ert-fail "asked instead of searching"))))
        (rsr/agent-jump-test--at a1
          (dolist (entry '(("SPC" . "") ("e" . "") ("b" . "@inbox ")
                           ("p" . "@plan ") ("c" . "@codebase ") ("w" . "@worktree ")
                           ("a" . "@agent ") ("t" . "@terminal ") ("g" . "@agenda ")
                           ("n" . "@note ") ("i" . "@issue ") ("r" . "@pr ")
                           ("f" . "@file ") ("o" . "@other ")))
            (let ((local (keymap-lookup rsr/agent-jump-map (car entry)))
                  (workspace (keymap-lookup rsr/agent-jump-all-map (car entry)))
                  (filter (cdr entry)))
              (setq lines nil)
              (call-interactively local)
              (let ((current-prefix-arg '(4))) (call-interactively local))
              (call-interactively workspace)
              (should (equal (list (concat "W › " filter) (concat "W › " filter)
                                   (concat "W › F › sid1 › " filter)) lines)))))))))

(ert-deftest rsr/agent-jump-find-scans-live-entries-once-per-open ()
  (rsr/agent-jump-test--with-members
    (let ((calls 0)
          (orig (symbol-function 'rsr/agent-sessions--live-entries)))
      (cl-letf (((symbol-function 'rsr/agent-sessions--live-entries)
                 (lambda () (cl-incf calls) (funcall orig)))
                ((symbol-function 'rsr/agent-search--read)
                 (lambda (line)
                   (rsr/agent-search--table line nil t)
                   nil))
                ((symbol-function 'rsr/agent-attachments--open-plan) #'ignore))
        (rsr/agent-jump-test--at ws (call-interactively #'rsr/agent-jump-list))
        (should (= 1 calls))
        (setq calls 0)
        (rsr/agent-jump-test--at ws (call-interactively #'rsr/agent-jump-find-plan))
        (should (= 1 calls))
        (setq calls 0)
        (rsr/agent-attachments--attach a1 'plan "file:/zz/one/" "One")
        (rsr/agent-jump-test--at a1 (call-interactively #'rsr/agent-jump-find-plan))
        (should (= 1 calls))))))

(ert-deftest rsr/agent-jump-list-uses-cursor-context ()
  (rsr/agent-jump-test--with-tree
    (let* ((terminal (generate-new-buffer " *jump-term*"))
           (session (list :buffer terminal :agent-session-id "sid1" :agent-type "claude"
                          :status 'stopped :repo "r" :repo-root "/tmp/" :worktree-path "/tmp/"))
           (entries (list (list :id "t1" :session session :title "Task")))
           (other (rsr/agent-workspace--create "Other"))
           lines)
      (unwind-protect
          (cl-letf (((symbol-function 'rsr/agent-sessions--live-entries) (lambda () entries))
                    ((symbol-function 'rsr/agent-search--read) (lambda (line) (push line lines) nil)))
            (puthash "t1" terminal rsr/agent-session-id->buffer)
            (puthash "t1" session rsr/agent-sessions)
            (rsr/agent-workspace--member-set "sid3" other)
            (with-current-buffer terminal
              (setq-local rsr/agent-session-id "t1")
              (call-interactively #'rsr/agent-jump-list)
              (let ((current-prefix-arg '(4))) (call-interactively #'rsr/agent-jump-list))
              (call-interactively #'rsr/agent-jump-list-all))
            (with-temp-buffer
              (call-interactively #'rsr/agent-jump-list))
            (rsr/agent-attachments-test--with-dashboard
              (rsr/agent-sessions--refresh)
              (rsr/agent-attachments-test--goto 'rsr/agent-session-row)
              (call-interactively #'rsr/agent-jump-list)
              (call-interactively #'rsr/agent-jump-list-all)
              (rsr/agent-attachments-test--goto 'rsr/agent-session-folder
                                                (rsr/agent-attachments--owner-id f))
              (call-interactively #'rsr/agent-jump-list)
              (let ((current-prefix-arg '(4))) (call-interactively #'rsr/agent-jump-list))
              (rsr/agent-attachments-test--goto 'rsr/agent-session-workspace
                                                (list :id other :name "Other"))
              (call-interactively #'rsr/agent-jump-list)
              (call-interactively #'rsr/agent-jump-list-all))
            (should (equal '("W › " "Other › "
                             "W › " "W › F › "
                             "W › " "W › F › Task › "
                             "W › "
                             "W › " "W › " "W › F › Task › ")
                           lines)))
        (remhash "t1" rsr/agent-session-id->buffer)
        (remhash "t1" rsr/agent-sessions)
        (kill-buffer terminal)))))

(ert-deftest rsr/agent-jump-attach-uppercase-attaches-here ()
  (rsr/agent-jump-test--with-tree
    (let ((thing (list :kind 'plan :target "file:/zz/p/" :label "Plan P"))
          picked messages)
      (cl-letf (((symbol-function 'rsr/agent-attachments--read-new-item)
                 (lambda (kind owner) (push (list kind owner) picked) thing))
                ((symbol-function 'message)
                 (lambda (fmt &rest args) (push (apply #'format fmt args) messages))))
        (rsr/agent-jump-test--at a1
          (call-interactively #'rsr/agent-jump-attach-plan))
        (should (equal (list (list 'plan a1)) picked))
        (should (equal '("file:/zz/p/") (rsr/agent-jump-test--targets a1 'plan)))
        (should (string-match-p "Attached plan to agent sid1 in folder F in workspace W; C-c s p opens it"
                                (car messages)))
        ;; Again: said, not duplicated.
        (rsr/agent-jump-test--at a1 (call-interactively #'rsr/agent-jump-attach-plan))
        (should (string-match-p "Already attached" (car messages)))
        (should (= 1 (length (rsr/agent-jump-test--targets a1))))
        ;; A prefix argument asks for the owner first, with the level preselected.
        (let (default)
          (cl-letf (((symbol-function 'rsr/agent-attachments--read-owner)
                     (lambda (&optional d) (setq default d) f)))
            (rsr/agent-jump-test--at a1
              (let ((current-prefix-arg '(4)))
                (call-interactively #'rsr/agent-jump-attach-plan))))
          (should (equal a1 default))
          (should (equal '("file:/zz/p/") (rsr/agent-jump-test--targets f 'plan))))
        ;; C-g in the picker attaches nothing.
        (cl-letf (((symbol-function 'rsr/agent-attachments--read-new-item) (lambda (&rest _) nil)))
          (rsr/agent-jump-test--at a2 (call-interactively #'rsr/agent-jump-attach-plan)))
        (should-not (rsr/agent-jump-test--targets a2))
        ;; The agent key picks an agent or a shell, and names its own find key.
        (cl-letf (((symbol-function 'rsr/agent-attachments--read-new-item)
                   (lambda (kind _owner) (push kind picked)
                     (list :kind 'terminal :target "agent-terminal:t1" :label "Shell"))))
          (rsr/agent-jump-test--at a2 (call-interactively #'rsr/agent-jump-attach-agent)))
        (should (eq 'both (car picked)))
        (should (string-match-p "Attached terminal to .*; C-c s t opens it" (car messages)))))))

(ert-deftest rsr/agent-jump-attach-message-names-the-key-that-reaches-the-owner ()
  "A find looks down from the level at point, so an owner above needs C-u."
  (rsr/agent-jump-test--with-tree
    (let ((thing (list :kind 'plan :target "file:/zz/up/" :label "Up")) messages)
      (cl-letf (((symbol-function 'message)
                 (lambda (fmt &rest args) (push (apply #'format fmt args) messages)))
                ((symbol-function 'rsr/agent-attachments--read-owner) (lambda (&optional _) ws)))
        ;; Same level or below it: the plain key.
        (rsr/agent-jump-test--at f (rsr/agent-jump--attach-thing a1 'plan thing))
        (should (string-match-p "; C-c s p opens it" (car messages)))
        ;; Above the level, in the current workspace: C-u reaches it.
        (rsr/agent-jump-test--at a1 (rsr/agent-jump--attach-thing ws 'plan thing))
        (should (string-match-p "; C-u C-c s p opens it" (car messages)))
        ;; In another workspace: no key reaches it from here, and it says so.
        (let ((other (rsr/agent-attachments--owner
                      'workspace (rsr/agent-workspace--create "Other"))))
          (rsr/agent-jump-test--at a1 (rsr/agent-jump--attach-thing other 'plan thing))
          (should (string-match-p "in another workspace" (car messages)))
          (should-not (string-match-p "opens it" (car messages))))))))

(ert-deftest rsr/agent-jump-attach-the-thing-at-point-to-a-chosen-owner ()
  (rsr/agent-jump-test--with-tree
    (let* ((plans (file-name-as-directory (expand-file-name "plans" default-directory)))
           (file (expand-file-name "task/plan.org" plans))
           buf default)
      (make-directory (file-name-directory file) t)
      (write-region "* TODO Work\n" nil file)
      (cl-letf (((symbol-function 'rsr/agent-sessions-config)
                 (lambda (key) (when (equal key "PLANS_DIR") (directory-file-name plans))))
                ((symbol-function 'rsr/agent-attachments--read-owner)
                 (lambda (&optional d) (setq default d) a2))
                ((symbol-function 'message) #'ignore)
                ((symbol-function 'org-id-find) #'ignore))
        (setq buf (find-file-noselect file))
        (unwind-protect
            (with-current-buffer buf
              (rsr/agent-jump-test--at f (rsr/agent-jump-attach))
              (should (equal f default))
              (let ((rows (rsr/agent-attachments--rows (list a2))))
                (should (= 1 (length rows)))
                (should (eq 'plan (plist-get (car rows) :kind)))
                ;; Stored at the heading the cursor is on.
                (should (equal (concat "file:" (file-truename file) "::*Work")
                               (plist-get (car rows) :target)))
                (should (eq 'session (plist-get (car rows) :owner-kind)))))
          (kill-buffer buf)))
      ;; Nothing there to attach.
      (with-temp-buffer
        (should (equal "Nothing to attach here"
                       (cadr (should-error (rsr/agent-jump-attach) :type 'user-error))))))))

(ert-deftest rsr/agent-jump-switch-creates-a-new-name-and-switches-to-an-old-one ()
  (rsr/agent-jump-test--with-tree
    (let ((other (rsr/agent-workspace--create "Other"))
          (load-feature (symbol-function 'require))
          opened initials)
      (save-window-excursion
        (cl-letf (((symbol-function 'rsr/agent-sessions--terminal-open)
                   (lambda (path _name) (push path opened) (generate-new-buffer " *jump-shell*")))
                  ((symbol-function 'rsr/agent-workspace--arrive) #'ignore)
                  ((symbol-function 'rsr/agent-workspace--leave) #'ignore)
                  ((symbol-function 'require)
                   (lambda (feature &rest args)
                     (unless (eq feature 'consult) (apply load-feature feature args)))))
          (cl-letf (((symbol-function 'completing-read)
                     (lambda (_ _ _ _ initial &rest _)
                       (push initial initials)
                       (concat initial "Other"))))
            (call-interactively (keymap-lookup rsr/agent-jump-map "s")))
          (should (eql other rsr/agent-workspace-current))
          (should-not opened)
          (cl-letf (((symbol-function 'completing-read)
                     (lambda (_ _ _ _ initial &rest _)
                       (push initial initials)
                       (concat initial "Create workspace “Brand new”"))))
            (call-interactively (lookup-key rsr/agent-keel-prefix-map (kbd "s"))))
          (let ((created (rsr/agent-workspace--by-name "Brand new")))
            (should created)
            (should (eql (plist-get created :id) rsr/agent-workspace-current))
            (should (= 1 (length opened)))
            (should (equal '("all › @workspace " "all › @workspace ") initials))))))))

(ert-deftest rsr/agent-jump-move-sends-the-agent-to-another-workspace-and-folder ()
  (rsr/agent-jump-test--with-tree
    (let ((other (rsr/agent-workspace--create "Other")))
      (rsr/agent-attachments--attach a1 'plan "file:/zz/mine/" "Mine")
      (cl-letf (((symbol-function 'rsr/agent-sessions--read-move-destination)
                 (lambda (own) (should (eql w own)) (list other nil))))
        (rsr/agent-jump-test--at a1 (rsr/agent-jump-move)))
      (should (eql other (plist-get (rsr/agent-workspace--member "sid1") :workspace-id)))
      (should-not (plist-get (rsr/agent-workspace--member "sid1") :folder-id))
      ;; Its attachments went with it; the other agent stayed.
      (should (equal '("file:/zz/mine/") (rsr/agent-jump-test--targets a1 'plan)))
      (should (eql w (plist-get (rsr/agent-workspace--member "sid2") :workspace-id)))
      ;; Not on an agent: refused.
      (rsr/agent-jump-test--at f
        (should-error (rsr/agent-jump-move) :type 'user-error)))))

(ert-deftest rsr/agent-jump-history-dashboard-and-working-view-delegate ()
  (rsr/agent-jump-test--with-tree
    (let (calls)
      (cl-letf (((symbol-function 'rsr/agent-attachments-history) (lambda (name) (push (list 'history name) calls)))
                ((symbol-function 'rsr/agent-sessions-working-view-pick) (lambda () (push 'working-pick calls)))
                ((symbol-function 'rsr/agent-sessions-working-view) (lambda () (push 'working-sidebar calls)))
                ((symbol-function 'rsr/agent-sessions-list) (lambda () (push 'dashboard calls))))
        (rsr/agent-jump-history)
        (call-interactively #'rsr/agent-jump-working-view)
        (let ((current-prefix-arg '(4)))
          (call-interactively #'rsr/agent-jump-working-view))
        (rsr/agent-jump-dashboard))
      (should (equal '(dashboard working-sidebar working-pick (history "W")) calls)))))

(ert-deftest rsr/agent-jump-working-view-picker-lists-groups-affixes-previews-and-jumps ()
  "C-c s v lists working-view members in folder order, then previews and jumps."
  (rsr/agent-jump-test--with-tree
    (let* ((w2 (rsr/agent-workspace--create "Other"))
           (f2 (plist-get (rsr/agent-sessions--folder-create "ui" w2) :id))
           (f3 (plist-get (rsr/agent-sessions--folder-create "api" w2) :id))
           (w3 (rsr/agent-workspace--create "Hidden"))
           (b1 (generate-new-buffer " *wv-pick-1*"))
           (b2 (generate-new-buffer " *wv-pick-2*"))
           (b3 (generate-new-buffer " *wv-pick-3*"))
           (b4 (generate-new-buffer " *wv-pick-4*"))
           (b5 (generate-new-buffer " *wv-pick-5*"))
           (rsr/agent-sessions-icons nil)
           (rsr/agent-sessions-picker-preview t)
           (rsr/agent-sessions--order nil)
           (completion-styles '(basic))
           shown previewed messages)
      (unwind-protect
          (save-window-excursion
            (delete-other-windows)
            (set-window-buffer (selected-window) b1)
            (with-current-buffer b2 (setq-local rsr/agent-session-id "t-shell"))
            (with-current-buffer b5 (setq-local rsr/agent-session-id "t-api"))
            (rsr/agent-workspace--working-view-set w t)
            (rsr/agent-workspace--working-view-set w2 t)
            (rsr/agent-workspace--working-view-set w3 nil)
            (puthash rsr/agent-sessions--workspaces-scope
                     (mapcar #'number-to-string (list w w2 w3))
                     (rsr/agent-sessions--order-table))
            (puthash (rsr/agent-sessions--folders-scope w2)
                     (mapcar #'number-to-string (list f2 f3))
                     (rsr/agent-sessions--order-table))
            (rsr/agent-workspace--member-set "sid2" w2 f2)
            (rsr/agent-workspace--member-set "t-api" w2 f3)
            (rsr/agent-workspace--member-set "t-shell" w)
            (rsr/agent-workspace--member-set "keel:lost1" w2)
            (rsr/agent-workspace--member-set "sid-hidden" w3)
            (rsr/agent-attachments--attach a1 'file "file:/zz/inbox-1" "One" 'inbox)
            (rsr/agent-attachments--attach a1 'file "file:/zz/inbox-2" "Two" 'inbox)
            (rsr/agent-attachments--attach (rsr/agent-attachments--owner 'session "sid2")
                                           'file "file:/zz/inbox-3" "Three" 'inbox)
            (let ((entries
                   (list (list :id "e1" :title "Agent One"
                               :session (list :buffer b1 :agent-session-id "sid1"
                                              :agent-type "claude" :status 'running))
                         (list :id "t-shell" :title "Shell Loose"
                               :session (list :buffer b2 :status 'idle))
                         (list :id "e2" :title "Agent Two"
                               :session (list :buffer b3 :agent-session-id "sid2"
                                              :agent-type "pi" :status 'needs-attention))
                         (list :id "lost1" :title "Other Lost Term" :lost t
                               :session (list :buffer nil :status 'not-running
                                              :lost t :owner-id "lost1"))
                         (list :id "t-api" :title "Service Shell"
                               :session (list :buffer b5 :status 'error))
                         (list :id "e3" :title "Hidden Agent"
                               :session (list :buffer b4 :agent-session-id "sid-hidden"
                                              :agent-type "claude" :status 'running)))))
              (cl-letf (((symbol-function 'rsr/agent-sessions--live-entries) (lambda () entries))
                        ((symbol-function 'rsr/agent-sessions--show-terminal)
                         (lambda (&rest args) (push args shown)))
                        ((symbol-function 'rsr/agent-attachments--preview-in-window)
                         (lambda (win buf) (push (list win buf) previewed)))
                        ((symbol-function 'message)
                         (lambda (fmt &rest args) (push (apply #'format fmt args) messages))))
                ;; Standard completion metadata, grouping, affixation, and RET target.
                (cl-letf (((symbol-function 'rsr/agent-sessions--picker-consult-p) #'ignore)
                          ((symbol-function 'completing-read)
                           (lambda (prompt table pred _match _init _history _default)
                             (let* ((meta (completion-metadata "" table pred))
                                    (cands (all-completions "" table pred))
                                    (group (completion-metadata-get meta 'group-function))
                                    (affix (completion-metadata-get meta 'affixation-function))
                                    (rows (funcall affix cands)))
                               (should (equal "Working view › " prompt))
                               (should (eq 'agent-working-view (completion-metadata-get meta 'category)))
                               (should (eq #'identity (completion-metadata-get meta 'display-sort-function)))
                               (should (eq #'identity (completion-metadata-get meta 'cycle-sort-function)))
                               (should (equal '("W" "W › F" "Other" "Other › ui" "Other › api")
                                              (mapcar (lambda (c) (funcall group c nil)) cands)))
                               (should-not (seq-find (lambda (c) (string-prefix-p "Hidden Agent" c)) cands))
                               (dolist (search '("ui" "Other" "Two" "pi"))
                                 (should (member (nth 3 cands)
                                                 (completion-all-completions search table pred
                                                                             (length search) meta))))
                               (pcase-let ((`(,sh-row ,a1-row ,lost-row ,a2-row ,api-row) rows))
                                 (should (string-match-p "● C " (nth 1 a1-row)))
                                 (should (string-match-p "●" (nth 2 a1-row)))
                                 (should (string-match-p "✉2" (nth 2 a1-row)))
                                 (should (string-match-p "◐ T " (nth 1 sh-row)))
                                 (should (eq 'rsr/agent-session-on-screen
                                             (get-text-property 0 'face (car a1-row))))
                                 (should (eq 'rsr/agent-session-needs-attention
                                             (get-text-property 0 'face (car a2-row))))
                                 (should (eq 'rsr/agent-session-error
                                             (get-text-property 0 'face (car api-row))))
                                 (should (string-match-p "pi" (nth 2 a2-row)))
                                 (should-not (string-match-p "ui" (nth 2 a2-row)))
                                 (should (string-match-p "!" (nth 2 a2-row)))
                                 (should (string-match-p "✉1" (nth 2 a2-row)))
                                 (should (string-match-p "◌ T " (nth 1 lost-row)))
                                 (should (string-match-p "stopped" (nth 2 lost-row)))
                                 (should (get-text-property (length "Agent One")
                                                            'invisible (car a1-row))))
                               (nth 1 cands)))))
                  (rsr/agent-jump-working-view))
                (should (equal (list (list b1 nil t)) shown))
                ;; Selecting a lost/not-running entry warns and does not jump.
                (setq shown nil)
                (cl-letf (((symbol-function 'rsr/agent-sessions--picker-consult-p) #'ignore)
                          ((symbol-function 'completing-read)
                           (lambda (_ table pred &rest _)
                             (seq-find (lambda (c) (string-prefix-p "Other Lost Term" c))
                                       (all-completions "" table pred)))))
                  (rsr/agent-jump-working-view))
                (should-not shown)
                (should (string-match-p "Not running: R restarts it, k removes it" (car messages)))
                ;; Consult on-demand preview (M-.) previews live buffers and skips lost ones.
                (cl-letf (((symbol-function 'rsr/agent-sessions--picker-consult-p) (lambda () t))
                          ((symbol-function 'consult--read)
                           (lambda (cands &rest opts)
                             (should (eq 'agent-working-view (plist-get opts :category)))
                             (should (equal "M-." (plist-get opts :preview-key)))
                             (let* ((narrow (plist-get opts :narrow))
                                    (predicate (plist-get narrow :predicate))
                                    (state (plist-get opts :state))
                                    (lookup (plist-get opts :lookup)))
                               (should (equal '(?w ?f ?s ?t) (mapcar #'car (plist-get narrow :keys))))
                               (cl-loop for (key positions) in '((?w (0 2)) (?f (1 3 4))
                                                                   (?s (1 3)) (?t (0 2 4)))
                                        do (cl-progv '(consult--narrow) (list key)
                                             (should (equal (mapcar (lambda (i) (nth i cands)) positions)
                                                            (seq-filter predicate cands)))))
                               (funcall state 'setup nil)
                               (funcall state 'preview (funcall lookup (nth 3 cands)))
                               (funcall state 'preview (funcall lookup (nth 2 cands)))
                               (funcall state 'exit nil)
                               (funcall state 'return nil))
                             nil)))
                  (rsr/agent-jump-working-view))
                (should (= 1 (length previewed)))
                (should (eq b3 (cadar previewed))))))
        (mapc #'kill-buffer (list b1 b2 b3 b4 b5))))))

(ert-deftest rsr/agent-jump-working-view-picker-reuses-dashboard-icons ()
  (let ((rsr/agent-sessions-icons t)
        (require-original (symbol-function 'require)))
    ;; Exercise the real icon dispatch even when nerd-icons isn't installed.
    (cl-letf (((symbol-function 'require)
               (lambda (feature &rest args)
                 (if (eq feature 'nerd-icons) feature
                   (apply require-original feature args))))
              ((symbol-function 'nerd-icons-codicon)
               (lambda (name) (propertize (char-to-string (aref name 7)) 'face 'bold)))
              ((symbol-function 'nerd-icons-mdicon)
               (lambda (name) (propertize (char-to-string (aref name 6)) 'face 'italic))))
      (dolist (kind '("claude" "pi" "codex" "agy" "future" terminal))
        (let* ((item (list :unread 0
                           :entry (list :session (list :agent-type (and (stringp kind) kind)
                                                       :status 'idle))))
               (prefix (nth 1 (rsr/agent-sessions--working-view-affix "Title" item nil)))
               (icon (rsr/agent-sessions--icon kind)))
          (should (string-prefix-p (concat " ◐ " icon) prefix))
          (should (equal (get-text-property 0 'font-lock-face icon)
                         (get-text-property 3 'face prefix)))
          (when (eq kind 'terminal)
            (should-not (equal icon (rsr/agent-sessions--icon 'agent))))))
      (should (equal (rsr/agent-sessions--icon "future")
                     (rsr/agent-sessions--icon 'agent)))
      (let ((icon (rsr/agent-sessions--icon 'folder nil 'face)))
        (should (equal (concat "W › " icon "F")
                       (rsr/agent-sessions--working-view-group
                        '(:workspace (:name "W") :folder "F") icon)))))))

(ert-deftest rsr/agent-jump-working-view-picker-distinguishes-lost-agents-and-terminals ()
  (rsr/agent-jump-test--with-tree
    (let ((db (rsr/agent-sessions--db))
          (rsr/agent-sessions-icons nil)
          rsr/agent-keel--lost)
      (sqlite-execute db "INSERT INTO sessions (emacs_sid, agent_sid, agent_type,
                                                worktree, opened_at)
                           VALUES ('previous', 'known', 'pi', '/tmp', 1),
                                  ('lost', 'known', NULL, '/tmp', 2)")
      (setq rsr/agent-keel--lost
            (list (rsr/agent-keel--lost-entry '(:id "lost")
                                              (rsr/agent-keel--log-row-for "lost"))
                  (rsr/agent-keel--lost-entry '(:id "unknown") '(:agent-sid "unknown"))))
      (with-temp-buffer
        (cl-letf (((symbol-function 'rsr/agent-sessions--foreground-command) (lambda (_) "zsh")))
          (let* ((shell (rsr/agent-sessions--terminal-session (current-buffer)))
                 (entries (append (rsr/agent-keel-lost-entries) (list (list :session shell)))))
            (should (equal "pi" (plist-get (plist-get (car entries) :session) :agent-type)))
            ;; The dashboard still sees the process name; only this picker treats it as a shell.
            (should (equal "zsh" (plist-get shell :agent-type)))
            (cl-loop for entry in entries for prefix in '(" P " " A " " T ")
                     for is-agent in '(t t nil)
                     for item = (list :entry entry :unread 0)
                     do (should (rsr/agent-sessions--working-view-narrow-p (if is-agent ?s ?t) item))
                     do (should-not (rsr/agent-sessions--working-view-narrow-p (if is-agent ?t ?s) item))
                     do (should (string-suffix-p
                                 prefix (nth 1 (rsr/agent-sessions--working-view-affix
                                                "Title" item nil)))))))))))

(ert-deftest rsr/agent-jump-working-view-picker-handles-empty-working-view ()
  (rsr/agent-jump-test--with-tree
    (rsr/agent-workspace--working-view-set w nil)
    (let (seen-choices)
      (cl-letf (((symbol-function 'rsr/agent-sessions--live-entries) #'ignore)
                ((symbol-function 'rsr/agent-sessions--picker-consult-p) #'ignore)
                ((symbol-function 'completing-read)
                 (lambda (_prompt table pred _match _init _history default)
                   (setq seen-choices (all-completions "" table pred))
                   (should (equal "" default))
                   "")))
        (should-not (rsr/agent-jump-working-view))
        (should-not seen-choices)))))

(ert-deftest rsr/agent-jump-new-terminal-lands-at-the-level-and-starts-at-the-root ()
  (rsr/agent-jump-test--with-tree
    (let* ((root (file-name-as-directory (expand-file-name "repo" default-directory)))
           (sub (expand-file-name "src/" root))
           started landing)
      (make-directory (expand-file-name ".git" root) t)
      (make-directory sub t)
      (cl-letf (((symbol-function 'rsr/agent-workspace--landing-interactive)
                 (lambda () (list :workspace-id w :folder-id 7)))
                ((symbol-function 'rsr/agent-sessions--create-terminal)
                 (lambda (dir &rest _) (setq started dir landing rsr/agent-workspace--landing-override)
                   nil)))
        (let ((default-directory sub))
          (rsr/agent-jump-new-terminal)))
      (should (equal (file-truename root) (file-truename started)))
      (should (equal (list :workspace-id w :folder-id 7) landing)))))

(ert-deftest rsr/agent-jump-new-terminal-lands-by-the-real-cursor-rule ()
  "From a member's terminal the shell joins that member's folder, silent and
beside; from a file it joins the current workspace, and nothing is asked."
  (rsr/agent-jump-test--with-tree
    (let ((term (generate-new-buffer " *jump-new*"))
          (member (generate-new-buffer " *jump-member*"))
          (file (generate-new-buffer " *jump-file*"))
          (other (rsr/agent-workspace--create "Current"))
          created silent filed shown)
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
                    ((symbol-function 'completing-read) (lambda (&rest _) (ert-fail "asked"))))
            (with-current-buffer member (setq-local rsr/agent-session-id "t1"))
            (rsr/agent-workspace--member-set "t1" w (rsr/agent-attachments--owner-id f))
            (with-current-buffer member
              (rsr/agent-jump-new-terminal))
            (should created)
            (should silent)
            (should (equal (list term '(display-buffer-in-direction)) shown))
            (should (equal (list w (rsr/agent-attachments--owner-id f))
                           (list (plist-get filed :workspace-id) (plist-get filed :folder-id))))
            ;; From a file: the current workspace, no folder.
            (setq filed nil rsr/agent-workspace-current other)
            (with-current-buffer file
              (rsr/agent-jump-new-terminal))
            (should (equal (list :workspace-id other) filed)))
        (mapc #'kill-buffer (list term member file))))))

(ert-deftest rsr/agent-jump-with-no-workspace-offers-to-create-one ()
  (rsr/agent-jump-test--with-tree
    (rsr/agent-workspace--end w)
    (setq rsr/agent-workspace-current nil)
    (let (initial)
      (cl-letf (((symbol-function 'rsr/agent-attachments--level) (lambda () nil))
                ((symbol-function 'consult--read)
                 (lambda (_ &rest opts)
                   (setq initial (plist-get opts :initial))
                   'no-row))
                ((symbol-function 'completing-read)
                 (lambda (_ _ _ _ init &rest _) (setq initial init) "")))
        (should-error (call-interactively #'rsr/agent-jump-find-plan) :type 'user-error)
        (should (equal "all › @workspace " initial))))))

(ert-deftest rsr/agent-jump-attach-and-move-with-no-workspace-offer-to-create-one ()
  "Every workspace key says there is no workspace and opens the workspace list."
  (rsr/agent-jump-test--with-tree
    (rsr/agent-workspace--end w)
    (setq rsr/agent-workspace-current nil)
    (dolist (command '(rsr/agent-jump-attach rsr/agent-jump-move))
      (let (initial)
        (cl-letf (((symbol-function 'rsr/agent-attachments--thing-at-point)
                   (lambda () (list :kind 'plan :target "file:/zz/p/" :label "P")))
                  ((symbol-function 'consult--read)
                   (lambda (_ &rest opts)
                     (setq initial (plist-get opts :initial))
                     'no-row))
                  ((symbol-function 'completing-read)
                   (lambda (_ _ _ _ init &rest _) (setq initial init) "")))
          (should-error (call-interactively command) :type 'user-error)
          (should (equal "all › @workspace " initial)))))))

(ert-deftest rsr/agent-jump-history-shows-the-current-names-history ()
  (rsr/agent-jump-test--with-tree
    (rsr/agent-attachments--attach ws 'plan "file:/zz/past/" "Past plan")
    (rsr/agent-workspace--end w)
    (setq rsr/agent-workspace-current (rsr/agent-workspace--create "W"))
    (let ((picker (rsr/agent-attachments-test--inspect-picker (rsr/agent-jump-history))))
      (should (equal '("Past plan") (plist-get picker :candidates))))))
