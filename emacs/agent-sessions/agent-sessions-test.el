;;; agent-sessions-test.el --- Tests for agent-sessions  -*- lexical-binding: t; -*-

(require 'ert)
(require 'agent-sessions)

(defun rsr/agent-orchestration-test--message (type subject)
  (list :id (concat "test-" subject) :from "sender" :from-label "sender"
        :type type :subject subject :body "" :files "" :report "" :read nil))

;; Dashboards no window shows are not drawn (they are marked dirty), so a test
;; that counts or reads redraws puts the buffers in windows first.
(defun rsr/agent-sessions-test--show (&rest buffers)
  "Show BUFFERS side by side in the only windows of the selected frame."
  (delete-other-windows)
  (switch-to-buffer (car buffers))
  (dolist (buf (cdr buffers))
    (set-window-buffer (split-window-right) buf)))

(defmacro rsr/agent-sessions-test--with-temp-db (&rest body)
  "Run BODY with an isolated agent-sessions database."
  (declare (indent 0) (debug t))
  `(let* ((db-file (make-temp-file "agent-sessions-test-"))
          (snapshot-directory
           (make-temp-file "agent-sessions-snapshots-test-" t))
          (rsr/agent-sessions-db-file db-file)
          (rsr/agent-sessions-file-snapshot-directory snapshot-directory)
          (rsr/agent-sessions--db nil)
          (rsr/agent-sessions--db-data-version nil)
          (rsr/agent-sessions--db-failed nil)
          (rsr/agent-sessions--shared-files nil)
          (rsr/agent-sessions--shared-paths nil)
          (rsr/agent-sessions--registered-folders nil)
          (rsr/agent-sessions--folders-loaded-p nil)
          (rsr/agent-sessions--folders-cache-version nil)
          (rsr/agent-sessions--folders nil)
          (rsr/agent-sessions--folder-assignments nil)
          (rsr/agent-sessions--workspace-assignments nil)
          (rsr/agent-sessions--order nil)
          (rsr/agent-workspace-current nil)
          (rsr/agent-workspace--current-name nil)
          (rsr/agent-sessions--hook-refresh-timer nil)
          (rsr/agent-sessions-hook-refresh-delay 60))
     (unwind-protect
         (progn ,@body)
       (rsr/agent-sessions--cancel-hook-refresh)
       (when (sqlitep rsr/agent-sessions--db)
         (sqlite-close rsr/agent-sessions--db))
       (dolist (path (list db-file (concat db-file "-wal")
                           (concat db-file "-shm")))
         (when (file-exists-p path)
           (delete-file path)))
       (delete-directory snapshot-directory t))))

(ert-deftest rsr/agent-hook-routes-stale-daemon-id-to-unresolved-terminal ()
  (rsr/agent-sessions-test--with-temp-db
   (let* ((directory (make-temp-file "agent-hook-worktree-" t))
          (target (generate-new-buffer " *agent-hook-target*"))
          (other (generate-new-buffer " *agent-hook-other*"))
          (payload-file (make-temp-file "agent-hook-payload-"))
          (rsr/agent-session-id->buffer (make-hash-table :test 'equal))
          (rsr/agent-sessions (make-hash-table :test 'equal))
          (rsr/agent-session-notify-on-attention nil)
          logged)
     (unwind-protect
         (progn
           (with-current-buffer target
             (setq-local rsr/agent-session-id "actual-terminal")
             (setq default-directory (file-name-as-directory directory)))
           (with-current-buffer other
             (setq-local rsr/agent-session-id "other-terminal")
             (setq default-directory (file-name-as-directory directory)))
           (puthash "actual-terminal" target rsr/agent-session-id->buffer)
           (puthash "other-terminal" other rsr/agent-session-id->buffer)
           ;; A terminal in the same worktree already owned by another thread
           ;; must not make routing ambiguous.
           (puthash "other-terminal"
                    (list :buffer other :agent-type "codex"
                          :agent-session-id "other-thread")
                    rsr/agent-sessions)
           (with-temp-file payload-file
             (insert
              (json-serialize
               (let ((payload (make-hash-table :test 'equal)))
                 (puthash "hook_event_name" "Stop" payload)
                 (puthash "session_id" "actual-thread" payload)
                 (puthash "cwd" directory payload)
                 payload))))
           (cl-letf (((symbol-function 'rsr/agent-sessions--foreground-command)
                      (lambda (buf)
			(and (eq buf target) "codex")))
                     ((symbol-function 'rsr/agent-session--repo-info)
                      (lambda (_)
			(list :repo "repo" :repo-root directory
                              :worktree "worktree"
                              :worktree-path directory)))
                     ((symbol-function 'rsr/agent-sessions--log-update)
                      (lambda (buf type sid)
			(setq logged (list buf type sid))))
                     ((symbol-function 'rsr/agent-orchestration--hydrate) #'ignore)
                     ((symbol-function 'rsr/agent-orchestration-deliver) #'ignore)
                     ((symbol-function 'rsr/agent-sessions--refresh-if-visible)
                      #'ignore)
                     ((symbol-function 'rsr/agent-sessions--schedule-hook-refresh)
                      #'ignore))
             ;; The inherited daemon id no longer names any live terminal.
             (rsr/agent-hook-notify "stale-terminal" "codex" payload-file))
           (let ((session (gethash "actual-terminal" rsr/agent-sessions)))
             (should (equal "actual-thread"
                            (plist-get session :agent-session-id)))
             (should (eq target (plist-get session :buffer)))
             (should (eq 'needs-attention (plist-get session :status))))
           (should-not (gethash "stale-terminal" rsr/agent-sessions))
           (should (equal (list target "codex" "actual-thread") logged)))
       (when (file-exists-p payload-file)
         (delete-file payload-file))
       (kill-buffer target)
       (kill-buffer other)
       (delete-directory directory t)))))

(defun rsr/agent-hook-test--empty-cwd (agent-type payload-json)
  "Notify PAYLOAD-JSON as AGENT-TYPE into terminal \"term\"; return its entry.
The terminal's directory is not Emacs's own, so a payload whose empty `cwd'
were read as `default-directory' would be turned away."
  (rsr/agent-sessions-test--with-temp-db
    (let* ((directory (make-temp-file "agent-hook-empty-cwd-" t))
           (term (generate-new-buffer " *agent-hook-empty-cwd*"))
           (payload-file (make-temp-file "agent-hook-payload-"))
           (rsr/agent-session-id->buffer (make-hash-table :test 'equal))
           (rsr/agent-sessions (make-hash-table :test 'equal))
           (rsr/agent-session-notify-on-attention nil))
      (unwind-protect
          (progn
            (with-current-buffer term
              (setq-local rsr/agent-session-id "term")
              (setq default-directory (file-name-as-directory directory)))
            (puthash "term" term rsr/agent-session-id->buffer)
            (with-temp-file payload-file (insert payload-json))
            (cl-letf (((symbol-function 'rsr/agent-sessions--foreground-command)
                       (lambda (_) agent-type))
                      ((symbol-function 'rsr/agent-session--repo-info)
                       (lambda (_) (list :repo "repo" :repo-root directory)))
                      ((symbol-function 'rsr/agent-sessions--log-update) #'ignore)
                      ((symbol-function 'rsr/agent-orchestration--hydrate) #'ignore)
                      ((symbol-function 'rsr/agent-orchestration-deliver) #'ignore)
                      ((symbol-function 'rsr/agent-sessions--refresh-if-visible)
                       #'ignore)
                      ((symbol-function 'rsr/agent-sessions--schedule-hook-refresh)
                       #'ignore))
              (rsr/agent-hook-notify "term" agent-type payload-file))
            (copy-sequence (gethash "term" rsr/agent-sessions)))
        (when (file-exists-p payload-file) (delete-file payload-file))
        (kill-buffer term)
        (delete-directory directory t)))))

(ert-deftest rsr/agent-hook-agy-empty-cwd-reaches-its-terminal ()
  ;; agy's real payload: camelCase keys, `cwd' "" and no workspace paths.
  (let ((pre (rsr/agent-hook-test--empty-cwd
              "agy"
              (concat "{\"hook_event_name\":\"PreInvocation\","
                      "\"conversationId\":\"agy-conv\",\"cwd\":\"\","
                      "\"workspacePaths\":[],"
                      "\"transcriptPath\":\"/tmp/agy-transcript.jsonl\"}")))
        (stop (rsr/agent-hook-test--empty-cwd
               "agy"
               "{\"hook_event_name\":\"Stop\",\"conversationId\":\"agy-conv\",\"cwd\":\"\"}")))
    (should (equal "agy" (plist-get pre :agent-type)))
    (should (eq 'running (plist-get pre :status)))
    (should (equal "agy-conv" (plist-get pre :agent-session-id)))
    (should (equal "/tmp/agy-transcript.jsonl" (plist-get pre :transcript-path)))
    (should (equal "agy" (plist-get stop :agent-type)))
    (should (eq 'needs-attention (plist-get stop :status)))))

(ert-deftest rsr/agent-hook-claude-empty-cwd-does-not-misroute ()
  (let ((session (rsr/agent-hook-test--empty-cwd
                  "claude"
                  "{\"hook_event_name\":\"UserPromptSubmit\",\"session_id\":\"c1\",\"cwd\":\"\"}")))
    (should (equal "claude" (plist-get session :agent-type)))
    (should (eq 'running (plist-get session :status)))))

(defun rsr/agent-hook-test--swap (old-event foreground)
  "Notify a claude event into a terminal whose pi last sent OLD-EVENT.
FOREGROUND is the program the terminal reports running.  Return the
terminal's registry entry afterwards."
  (rsr/agent-sessions-test--with-temp-db
    (let* ((directory (make-temp-file "agent-hook-swap-" t))
           (term (generate-new-buffer " *agent-hook-swap*"))
           (payload-file (make-temp-file "agent-hook-payload-"))
           (rsr/agent-session-id->buffer (make-hash-table :test 'equal))
           (rsr/agent-sessions (make-hash-table :test 'equal))
           (rsr/agent-session-notify-on-attention nil))
      (unwind-protect
          (progn
            (with-current-buffer term
              (setq-local rsr/agent-session-id "term")
              (setq default-directory (file-name-as-directory directory)))
            (puthash "term" term rsr/agent-session-id->buffer)
            (puthash "term" (list :buffer term :agent-type "pi"
                                  :agent-session-id "pi-sid"
                                  :last-event old-event :status 'stopped
                                  :branched-from '("parent-sid" . "parent")
                                  :submitted-prompt "old prompt")
                     rsr/agent-sessions)
            (with-temp-file payload-file
              (insert (json-serialize
                       (let ((payload (make-hash-table :test 'equal)))
                         (puthash "hook_event_name" "SessionStart" payload)
                         (puthash "session_id" "claude-sid" payload)
                         (puthash "cwd" directory payload)
                         payload))))
            (cl-letf (((symbol-function 'rsr/agent-sessions--foreground-command)
                       (lambda (_) foreground))
                      ((symbol-function 'rsr/agent-session--repo-info)
                       (lambda (_) (list :repo "repo" :repo-root directory
                                         :worktree-path directory)))
                      ((symbol-function 'rsr/agent-sessions--detect-parent) #'ignore)
                      ((symbol-function 'rsr/agent-sessions--log-update) #'ignore)
                      ((symbol-function 'rsr/agent-orchestration--hydrate) #'ignore)
                      ((symbol-function 'rsr/agent-orchestration-deliver) #'ignore)
                      ((symbol-function 'rsr/agent-sessions--refresh-if-visible)
                       #'ignore)
                      ((symbol-function 'rsr/agent-sessions--schedule-hook-refresh)
                       #'ignore))
              (rsr/agent-hook-notify "term" "claude" payload-file))
            (gethash "term" rsr/agent-sessions))
        (when (file-exists-p payload-file) (delete-file payload-file))
        (kill-buffer term)
        (delete-directory directory t)))))

(ert-deftest rsr/agent-hook-new-agent-takes-over-after-exit ()
  "Claude started where pi exited replaces pi's row, carrying nothing over."
  (let ((session (rsr/agent-hook-test--swap "SessionEnd" "claude")))
    (should (equal (plist-get session :agent-type) "claude"))
    (should (equal (plist-get session :agent-session-id) "claude-sid"))
    (should-not (plist-get session :branched-from))
    (should-not (plist-get session :submitted-prompt))))

(ert-deftest rsr/agent-hook-new-agent-takes-over-after-hard-kill ()
  "No `SessionEnd' from pi, but claude is what the terminal now runs."
  (let ((session (rsr/agent-hook-test--swap "Stop" "claude")))
    (should (equal (plist-get session :agent-type) "claude"))
    (should (equal (plist-get session :agent-session-id) "claude-sid"))))

(ert-deftest rsr/agent-hook-stray-event-still-rejected ()
  "pi is alive and running: another session's event must not take its row."
  (let ((session (rsr/agent-hook-test--swap "Stop" "pi")))
    (should (equal (plist-get session :agent-type) "pi"))
    (should (equal (plist-get session :agent-session-id) "pi-sid"))))

(defun rsr/agent-hook-test--statuses (events &optional seen-after)
  "Feed claude EVENTS to one terminal; return the status after each.
After the event named SEEN-AFTER, the user looks at the terminal."
  (rsr/agent-sessions-test--with-temp-db
    (let* ((directory (make-temp-file "agent-hook-turn-" t))
           (term (generate-new-buffer " *agent-hook-turn*"))
           (rsr/agent-session-id->buffer (make-hash-table :test 'equal))
           (rsr/agent-sessions (make-hash-table :test 'equal))
           (rsr/agent-sessions--last-focused-buffer nil)
           (rsr/agent-session-notify-on-attention nil)
           statuses)
      (unwind-protect
          (progn
            (with-current-buffer term
              (setq-local rsr/agent-session-id "term")
              (setq default-directory (file-name-as-directory directory)))
            (puthash "term" term rsr/agent-session-id->buffer)
            (cl-letf (((symbol-function 'rsr/agent-sessions--foreground-command)
                       (lambda (_) "claude"))
                      ((symbol-function 'rsr/agent-session--repo-info)
                       (lambda (_) (list :repo "repo" :repo-root directory
                                         :worktree-path directory)))
                      ((symbol-function 'rsr/agent-sessions--detect-parent) #'ignore)
                      ((symbol-function 'rsr/agent-sessions--log-update) #'ignore)
                      ((symbol-function 'rsr/agent-orchestration--hydrate) #'ignore)
                      ((symbol-function 'rsr/agent-orchestration-deliver) #'ignore)
                      ((symbol-function 'rsr/agent-sessions--refresh-if-visible)
                       #'ignore)
                      ((symbol-function 'rsr/agent-sessions--schedule-hook-refresh)
                       #'ignore))
              (dolist (event events)
                (let ((payload-file (make-temp-file "agent-hook-payload-")))
                  (with-temp-file payload-file
                    (insert (json-serialize
                             (let ((payload (make-hash-table :test 'equal)))
                               (puthash "hook_event_name" event payload)
                               (puthash "session_id" "claude-sid" payload)
                               (puthash "cwd" directory payload)
                               payload))))
                  (rsr/agent-hook-notify "term" "claude" payload-file))
                (when (equal event seen-after)
                  (rsr/agent-session--clear-attention term))
                (push (plist-get (gethash "term" rsr/agent-sessions) :status)
                      statuses)))
            (nreverse statuses))
        (kill-buffer term)
        (delete-directory directory t)))))

(ert-deftest rsr/agent-hook-answered-permission-resumes-running ()
  "A tool finishing after an answered permission puts the row back to running.
Looking at the waiting session turns it `stopped'; before this, the tool
events that followed left it there for the rest of the turn."
  (should (equal (rsr/agent-hook-test--statuses
                  '("UserPromptSubmit" "PreToolUse" "PermissionRequest"
                    "PostToolUse" "Stop")
                  "PermissionRequest")
                 '(running running stopped running needs-attention))))

(ert-deftest rsr/agent-hook-straggler-tool-event-keeps-turn-ended ()
  "A PostToolUse delivered after Stop must not bring back `running'."
  (should (equal (rsr/agent-hook-test--statuses
                  '("UserPromptSubmit" "Stop" "PostToolUse"))
                 '(running needs-attention needs-attention))))

(ert-deftest rsr/agent-sessions-share-file-prefers-durable-agent-id ()
  (let* ((source (make-temp-file "agent-share-routing-"))
         (target-buffer (generate-new-buffer " *agent-share-target*"))
         (wrong-buffer (generate-new-buffer " *agent-share-wrong*"))
         (target-session (list :buffer target-buffer
                               :agent-session-id "target-thread"))
         (wrong-session (list :buffer wrong-buffer
                              :agent-session-id "wrong-thread"))
         (rsr/agent-sessions (make-hash-table :test 'equal))
         shared-with)
    (unwind-protect
        (progn
          ;; The daemon's inherited terminal id is live, but belongs to a
          ;; different session.  The durable agent id must win.
          (puthash "actual-terminal" target-session rsr/agent-sessions)
          (puthash "stale-terminal" wrong-session rsr/agent-sessions)
          (cl-letf (((symbol-function 'rsr/agent-sessions--share-file)
                     (lambda (session _path _label)
                       (setq shared-with session)))
                    ((symbol-function
                      'rsr/agent-sessions--revert-shared-file-buffer)
                     #'ignore)
                    ((symbol-function 'rsr/agent-sessions--refresh-if-visible)
                     #'ignore))
            (should
             (string-prefix-p
              "Shared "
              (rsr/agent-sessions-share-file
               "stale-terminal" source "handoff" "target-thread")))
            (should (eq shared-with target-session))
            (setq shared-with nil)
            (should
             (equal
              "No Emacs agent session registered for agent id missing-thread"
              (rsr/agent-sessions-share-file
               "stale-terminal" source "handoff" "missing-thread")))
            (should-not shared-with)))
      (delete-file source)
      (kill-buffer target-buffer)
      (kill-buffer wrong-buffer))))

(ert-deftest rsr/agent-sessions-emacs-share-passes-codex-thread-id ()
  (let* ((directory (make-temp-file "agent-share-cli-" t))
         (source (expand-file-name "handoff.md" directory))
         (capture (expand-file-name "expression" directory))
         (fake-client (expand-file-name "emacsclient" directory))
         (script (expand-file-name "bin/emacs-share"
                                   (file-name-directory
                                    (locate-library "agent-sessions"))))
         (process-environment (copy-sequence process-environment)))
    (unwind-protect
        (progn
          (with-temp-file source (insert "handoff\n"))
          (with-temp-file fake-client
            (insert "#!/bin/sh\n"
                    "printf '%s' \"$2\" > \"$EMACS_SHARE_TEST_CAPTURE\"\n"
                    "printf '\"Shared test\"\\n'\n"))
          (set-file-modes fake-client #o755)
          (setenv "PATH" (concat directory path-separator (getenv "PATH")))
          ;; An agent's terminal sets EMACSCLIENT, which wins over PATH.
          (setenv "EMACSCLIENT" nil)
          (setenv "EMACS_AGENT_SESSION_ID" "stale-terminal")
          (setenv "CODEX_SESSION_ID" "older-codex-id")
          (setenv "CODEX_THREAD_ID" "current-thread")
          (setenv "EMACS_SHARE_TEST_CAPTURE" capture)
          (should (= 0 (call-process script nil nil nil "file" source)))
          (let ((expression (with-temp-buffer
                              (insert-file-contents capture)
                              (buffer-string))))
            (should (string-match-p
                     (concat (regexp-quote
                              "handoff.md\" \"\" \"current-thread\")")
                             "\\'")
                     expression))
            (should-not (string-match-p "older-codex-id" expression))))
      (delete-directory directory t))))

(ert-deftest rsr/agent-sessions-session-row-omits-raw-hook-event ()
  (with-temp-buffer
    (rsr/agent-sessions-mode)
    (let ((inhibit-read-only t)
          (rsr/agent-sessions--row-status nil)
          (entry (list :id "terminal"
                       :title "Investigate the issue"
                       :session (list :agent-type "codex"
                                      :status 'running
                                      :last-event "PreToolUse"))))
      (cl-letf (((symbol-function 'rsr/agent-sessions--session-state)
                 (lambda (_) nil))
                ((symbol-function 'rsr/agent-orchestration--row-badge)
                 (lambda (_) ""))
                ((symbol-function 'rsr/agent-sessions--insert-note) #'ignore))
        (rsr/agent-sessions--insert-session entry)
        (should (string-match-p "●" (buffer-string)))
        (should (string-match-p "Investigate the issue" (buffer-string)))
        (should-not (string-match-p "running" (buffer-string)))
        (should-not (string-match-p "PreToolUse" (buffer-string)))))))

(ert-deftest rsr/agent-sessions-child-row-draws-connector ()
  (with-temp-buffer
    (rsr/agent-sessions-mode)
    (let ((inhibit-read-only t)
          (rsr/agent-sessions--row-status nil)
          (entry (list :id "child" :title "Explore"
                       :session (list :agent-type "claude" :status 'stopped))))
      (cl-letf (((symbol-function 'rsr/agent-sessions--session-state)
                 (lambda (_) nil))
                ((symbol-function 'rsr/agent-orchestration--row-badge)
                 (lambda (_) ""))
                ((symbol-function 'rsr/agent-sessions--insert-note) #'ignore))
        (rsr/agent-sessions--insert-session entry 1 t)
        (should (string-match-p "\\`    └ ○ " (buffer-string)))))))

(ert-deftest rsr/agent-sessions-row-parts-reproduces-rows ()
  "Composing rows via `rsr/agent-sessions-row-parts' matches the legacy layout."
  (cl-letf (((symbol-function 'rsr/agent-sessions--icon) (lambda (_) ""))
            ((symbol-function 'rsr/agent-sessions--session-state)
             (lambda (s) (plist-get s :state)))
            ((symbol-function 'rsr/agent-orchestration--row-badge)
             (lambda (id) (if (equal id "a1") "  ✉2" "")))
            ((symbol-function 'rsr/agent-workspace--session-key)
             (lambda (s) (plist-get s :agent-session-id)))
            ((symbol-function 'rsr/agent-sessions--unread-of)
             (lambda (owner)
               (if (equal owner (rsr/agent-attachments--owner 'session "sid-1")) 3 0)))
            ((symbol-function 'rsr/agent-sessions--session-branch)
             (lambda (s) (plist-get s :branch)))
            ((symbol-function 'rsr/agent-sessions--insert-note) #'ignore))
    ;; Agent row with unread inbox, badge, @label, branch and state.
    (let* ((rsr/agent-sessions-worktree-label 'folder)
           (entry (list :id "a1" :title "✳ Build feature" :at-label "@feat"
                        :session (list :agent-type "claude"
                                       :agent-session-id "sid-1"
                                       :status 'running
                                       :branch "feat/x"
                                       :state "IMPLEMENTING")))
           (rendered (with-temp-buffer
                       (rsr/agent-sessions-mode)
                       (let ((inhibit-read-only t)
                             (rsr/agent-sessions--row-status nil)
                             (rsr/agent-sessions--row-buffers nil))
                         (rsr/agent-sessions--insert-session entry))
                       (buffer-string)))
           (expected
            (rsr/agent-sessions--row-text
             (concat "    "
                     (propertize "● " 'font-lock-face 'rsr/agent-session-status-running)
                     "Build feature"
                     " ✉3"
                     "  ✉2"
                     (propertize "  @feat" 'font-lock-face 'rsr/agent-session-worktree-name)
                     (rsr/agent-sessions--detail "  (feat/x)")
                     "  "
                     (propertize "claude" 'font-lock-face 'rsr/agent-session-agent))
             "IMPLEMENTING" "\n" 'default)))
      (should (equal-including-properties rendered expected)))
    ;; Nested child row with suppressed parent note vs unsuppressed parent note.
    (let* ((rsr/agent-sessions-worktree-label 'branch)
           (child (list :id "c1" :title "Review"
                        :session (list :agent-type "pi"
                                       :status 'stopped
                                       :branched-from '("p1" . "Parent"))))
           (render-child
            (lambda (suppress)
              (with-temp-buffer
                (rsr/agent-sessions-mode)
                (let ((inhibit-read-only t)
                      (rsr/agent-sessions--row-status nil)
                      (rsr/agent-sessions--row-buffers nil))
                  (rsr/agent-sessions--insert-session child 1 suppress))
                (buffer-string))))
           (expected-suppressed
            (rsr/agent-sessions--row-text
             (concat "    "
                     (propertize "└ " 'font-lock-face 'rsr/agent-session-detail)
                     (propertize "○ " 'font-lock-face 'rsr/agent-session-status-stopped)
                     "Review"
                     "  "
                     (propertize "pi" 'font-lock-face 'rsr/agent-session-agent))
             nil "\n" 'default))
           (expected-unsuppressed
            (rsr/agent-sessions--row-text
             (concat "    "
                     (propertize "└ " 'font-lock-face 'rsr/agent-session-detail)
                     (propertize "○ " 'font-lock-face 'rsr/agent-session-status-stopped)
                     "Review"
                     (rsr/agent-sessions--detail "  ↳ from Parent")
                     "  "
                     (propertize "pi" 'font-lock-face 'rsr/agent-session-agent))
             nil "\n" 'default)))
      (should (equal-including-properties (funcall render-child t) expected-suppressed))
      (should (equal-including-properties (funcall render-child nil) expected-unsuppressed)))
    ;; Plain row.
    (let* ((plain (list :id "p1" :title "zsh" :at-label "@main"
                        :session (list :agent-type 'keel
                                       :synthetic-terminal t
                                       :status 'idle)))
           (rendered (with-temp-buffer
                       (rsr/agent-sessions-mode)
                       (let ((inhibit-read-only t)
                             (rsr/agent-sessions--row-status nil)
                             (rsr/agent-sessions--row-buffers nil))
                         (rsr/agent-sessions--insert-session plain))
                       (buffer-string)))
           (expected
            (rsr/agent-sessions--row-text
             (concat "    "
                     (propertize "◐ " 'font-lock-face 'rsr/agent-session-status-idle)
                     "zsh"
                     (propertize "  @main" 'font-lock-face 'rsr/agent-session-worktree-name)
                     "  "
                     (propertize "keel" 'font-lock-face 'rsr/agent-session-agent))
             nil "\n" 'default)))
      (should (equal-including-properties rendered expected)))))

;;;; OSC 7501 records as a status source

(defmacro rsr/agent-sessions-test--with-records (records &rest body)
  "Run BODY with BUF a terminal buffer holding the OSC 7501 RECORDS.
No program is in front unless BODY rebinds `--foreground-command'."
  (declare (indent 1) (debug t))
  `(let ((buf (generate-new-buffer " *records*")))
     (unwind-protect
         (cl-letf (((symbol-function 'rsr/agent-sessions--foreground-groups)
                    (lambda (_) '(200 . 100))))
           (with-current-buffer buf
             (setq-local ghostel-program-status ,records))
           ,@body)
       (kill-buffer buf))))

(ert-deftest rsr/agent-sessions-record-states-map-to-statuses ()
  "Each OSC 7501 state is one of the dashboard's statuses."
  (dolist (case '((working . running) (blocked . needs-attention)
                  (done . needs-attention) (error . error) (idle . stopped)))
    (should (eq (cdr case)
                (rsr/agent-session--status-of-record (list :state (car case)))))))

(ert-deftest rsr/agent-sessions-record-wins-over-hooks ()
  "With a root record the row's status is the record's; without, the hooks'."
  (rsr/agent-sessions-test--with-records '(("" :state done :app "claude-code"))
    (let* ((session (list :status 'running :buffer buf))
           (row (rsr/agent-sessions--row-session session buf)))
      (should (eq 'needs-attention (plist-get row :status)))
      (should (eq 'done (plist-get (plist-get row :program-status) :state)))
      ;; The registry entry stays the hooks' record.
      (should (eq 'running (plist-get session :status)))
      (should-not (plist-get session :program-status)))
    (with-current-buffer buf
      (setq-local ghostel-program-status '(("" :state working))))
    (should (eq 'running
                (plist-get (rsr/agent-sessions--row-session
                            (list :status 'needs-attention :buffer buf) buf)
                           :status)))
    (with-current-buffer buf (setq-local ghostel-program-status nil))
    (let ((row (rsr/agent-sessions--row-session
                (list :status 'needs-attention :buffer buf) buf)))
      (should (eq 'needs-attention (plist-get row :status)))
      (should-not (plist-get row :program-status)))))

(ert-deftest rsr/agent-sessions-record-gives-unhooked-terminal-a-status ()
  "A terminal no hook has reported for takes its status from its record."
  (let ((rsr/agent-sessions (make-hash-table :test 'equal))
        (rsr/agent-session-id->buffer (make-hash-table :test 'equal))
        (buf (generate-new-buffer " *unhooked*")))
    (unwind-protect
        (cl-letf (((symbol-function 'rsr/agent-sessions--foreground-command)
                   (lambda (_) "pi"))
                  ((symbol-function 'rsr/agent-sessions--buffer-repo-info)
                   (lambda (_) nil))
                  ((symbol-function 'rsr/agent-keel-lost-entries) #'ignore))
          (with-current-buffer buf
            (setq-local rsr/agent-session-id "t-osc")
            (setq-local ghostel-program-status '(("" :state blocked :kind question))))
          (puthash "t-osc" buf rsr/agent-session-id->buffer)
          (let ((session (plist-get (car (rsr/agent-sessions--live-entries)) :session)))
            (should (eq 'needs-attention (plist-get session :status)))
            (should (eq 'question (plist-get (plist-get session :program-status) :kind)))))
      (kill-buffer buf))))

(ert-deftest rsr/agent-sessions-stale-running-record-falls-back-to-hooks ()
  "With the shell in front, `working' and `blocked' records no longer hold."
  (rsr/agent-sessions-test--with-records '(("" :state working) ("a" :state blocked))
    (with-current-buffer buf (setq-local rsr/agent-sessions--records-job 200))
    (cl-letf (((symbol-function 'rsr/agent-sessions--foreground-groups)
               (lambda (_) '(100 . 100))))
      (let ((row (rsr/agent-sessions--row-session (list :status 'running) buf)))
        ;; Killed mid-turn: no record, and the hooks' running is demoted too.
        (should (eq 'stopped (plist-get row :status)))
        (should-not (plist-get row :program-status))
        (should (= 0 (plist-get row :subagents))))
      ;; `done' outlives its program by design.
      (with-current-buffer buf
        (setq-local ghostel-program-status '(("" :state done))))
      (should (eq 'needs-attention
                  (plist-get (rsr/agent-sessions--row-session
                              (list :status 'stopped) buf)
                             :status))))))

(ert-deftest rsr/agent-sessions-unread-mark-drops-the-record ()
  "The `u' mark outranks a record that does not already claim attention."
  (rsr/agent-sessions-test--with-records '(("" :state working :progress 40))
    (with-current-buffer buf (setq-local rsr/agent-session--marked-unread t))
    (let ((row (rsr/agent-sessions--row-session (list :status 'running) buf)))
      (should (eq 'needs-attention (plist-get row :status)))
      (should-not (plist-get row :program-status)))
    (with-current-buffer buf
      (setq-local ghostel-program-status '(("" :state blocked :kind auth))))
    (should (eq 'auth (plist-get (plist-get (rsr/agent-sessions--row-session
                                             (list :status 'running) buf)
                                            :program-status)
                                 :kind)))))

(ert-deftest rsr/agent-sessions-subagent-count ()
  "Child records count in any state; the row part reads the row session."
  (rsr/agent-sessions-test--with-records '(("" :state working :app "claude-code"))
    (let ((count (lambda ()
                   (plist-get (rsr/agent-sessions--row-session
                               (list :status 'running :agent-type "claude") buf)
                              :subagents))))
      (should (= 0 (funcall count)))
      (with-current-buffer buf
        (setq-local ghostel-program-status
                    '(("" :state working) ("a" :state working) ("b/c" :state done))))
      (should (= 2 (funcall count)))
      (let ((entry (list :session (rsr/agent-sessions--row-session
                                   (list :status 'running) buf))))
        (should (equal "  ↳2" (rsr/agent-sessions--row-part-subagents entry nil)))
        (should (string-match-p "↳2" (rsr/agent-sessions--render-row-parts entry nil))))
      (should-not (rsr/agent-sessions--row-part-subagents
                   (list :session (list :subagents 0)) nil)))))

(ert-deftest rsr/agent-sessions-program-status-hook-installed ()
  "ghostel's record changes reach the dashboard's handler."
  (skip-unless (require 'ghostel-status nil t))
  (should (memq #'rsr/agent-sessions--program-status-changed
                ghostel-program-status-functions)))

(ert-deftest rsr/agent-sessions-program-status-redraws ()
  "Root changes and a child coming or going schedule the coalesced redraw."
  (let ((calls 0))
    (cl-letf (((symbol-function 'rsr/agent-sessions--schedule-hook-refresh)
               (lambda () (setq calls (1+ calls)))))
      (with-temp-buffer
        ;; Not a dashboard terminal: nothing.
        (rsr/agent-sessions--program-status-changed "" nil '(:state working))
        (should (= calls 0))
        (setq-local rsr/agent-session-id "t-redraw")
        (rsr/agent-sessions--program-status-changed "" nil '(:state working))
        (rsr/agent-sessions--program-status-changed
         "" '(:state working) '(:state working :progress 30))
        (should (= calls 2))
        ;; A report repeating the record changes nothing on the row.
        (rsr/agent-sessions--program-status-changed
         "" '(:state working :progress 30) '(:state working :progress 30))
        (should (= calls 2))
        (rsr/agent-sessions--program-status-changed "a" nil '(:state working))
        (rsr/agent-sessions--program-status-changed "a" '(:state working) '(:state blocked))
        (rsr/agent-sessions--program-status-changed "a" '(:state blocked) nil)
        (should (= calls 4))))))

;; One terminal, a fake alert and a way to change its root record as ghostel
;; does; the hooks run for real against a scratch database.
(defmacro rsr/agent-sessions-test--with-alerts (&rest body)
  "Run BODY with TERM a tracked terminal, ALERTS its alerts, newest first,
\(set-record RECORD) replacing its root OSC 7501 record as ghostel would, and
GROUPS the terminal's foreground pair (nil: the platform cannot say).  With
ghostel loaded, (report STATE [KIND]) is the program's report through ghostel
itself and (type) the user typing into the terminal, which acknowledges."
  (declare (indent 0) (debug t))
  `(rsr/agent-sessions-test--with-temp-db
     (let* ((directory (make-temp-file "agent-alert-" t))
            (term (generate-new-buffer " *agent-alert*"))
            (rsr/agent-session-id->buffer (make-hash-table :test 'equal))
            (rsr/agent-sessions (make-hash-table :test 'equal))
            (rsr/agent-sessions--last-focused-buffer nil)
            (rsr/agent-session-notify-on-attention t)
            (alerts nil)
            (groups nil))
       (unwind-protect
           (cl-letf (((symbol-function 'rsr/agent-sessions--foreground-command)
                      (lambda (_) "claude"))
                     ((symbol-function 'rsr/agent-sessions--foreground-groups)
                      (lambda (_) groups))
                     ((symbol-function 'rsr/agent-session--repo-info)
                      (lambda (_) (list :repo "repo" :repo-root directory
                                        :worktree-path directory)))
                     ((symbol-function 'rsr/agent-sessions--detect-parent) #'ignore)
                     ((symbol-function 'rsr/agent-sessions--log-update) #'ignore)
                     ((symbol-function 'rsr/agent-orchestration--hydrate) #'ignore)
                     ((symbol-function 'rsr/agent-orchestration-deliver) #'ignore)
                     ((symbol-function 'rsr/agent-sessions--schedule-hook-refresh)
                      #'ignore)
                     ((symbol-function 'rsr/agent-workspace--alerts-p) (lambda (_) t))
                     ((symbol-function 'rsr/agent-session--notify-attention)
                      (lambda (_buf agent _info status) (push (cons agent status) alerts))))
             (with-current-buffer term
               (setq-local rsr/agent-session-id "term")
               (setq-local ghostel-program-status nil)
               (setq default-directory (file-name-as-directory directory)))
             (puthash "term" term rsr/agent-session-id->buffer)
             (rsr/agent-sessions--take-status-alerts term)
             (cl-flet ((set-record (record)
                         (with-current-buffer term
                           (let ((old (cdr (assoc "" ghostel-program-status))))
                             (setq-local ghostel-program-status
                                         (and record (list (cons "" record))))
                             ;; As ghostel marks an OSC 7501 report, and its
                             ;; root clear.
                             (setq-local ghostel-status--osc7501-seen (and record t))
                             (rsr/agent-sessions--program-status-changed
                              "" old record))))
                       (report (state &optional kind)
                         (with-current-buffer term
                           (ghostel--osc-program-status
                            (symbol-name state) "" (and kind (symbol-name kind))
                            nil nil nil nil)))
                       (type ()
                         (with-current-buffer term (ghostel--on-user-input))))
               (ignore #'report #'type)
               ,@body))
         (kill-buffer term)
         (delete-directory directory t)))))

(ert-deftest rsr/agent-sessions-attention-alerts-once-from-either-source ()
  "A turn both sources report alerts once, on the record's move into attention."
  (rsr/agent-sessions-test--with-alerts
    (rsr/agent-hook-test--notify-event "term" "UserPromptSubmit" "sid" directory)
    (set-record '(:state working))
    ;; The hooks' Stop lands first: the row still shows the record's working.
    (rsr/agent-hook-test--notify-event "term" "Stop" "sid" directory)
    (should (null alerts))
    (set-record '(:state done))
    (should (equal alerts '(("claude" . needs-attention))))
    (rsr/agent-hook-test--notify-event "term" "Stop" "sid" directory)
    (should (= 1 (length alerts)))
    ;; A turn with no report: the hooks alert as before.
    (set-record nil)
    (rsr/agent-hook-test--notify-event "term" "UserPromptSubmit" "sid" directory)
    (rsr/agent-hook-test--notify-event "term" "StopFailure" "sid" directory)
    (should (equal (car alerts) '("claude" . error)))
    (should (= 2 (length alerts)))))

;; Seen follows ghostel: typing drops a `done' or `error' record.  What the
;; row falls back to then must be that turn seen, whatever its hooks said.
(defmacro rsr/agent-sessions-test--with-ghostel-alerts (&rest body)
  "`rsr/agent-sessions-test--with-alerts' with ghostel's own records and input."
  (declare (indent 0) (debug t))
  `(progn
     (skip-unless (require 'ghostel nil t))
     (let ((ghostel-spinner-type nil)
           (ghostel-notification-functions nil))
       (rsr/agent-sessions-test--with-alerts ,@body))))

(ert-deftest rsr/agent-sessions-typing-past-done-settles-a-stop-seen-early ()
  "Stop while the user looks, then done: typing leaves no attention behind."
  (rsr/agent-sessions-test--with-ghostel-alerts
    (rsr/agent-hook-test--notify-event "term" "UserPromptSubmit" "sid" directory)
    (rsr/agent-session--clear-attention term)
    (report 'working)
    (rsr/agent-hook-test--notify-event "term" "Stop" "sid" directory)
    (report 'done)
    (type)
    (should-not (buffer-local-value 'ghostel-program-status term))
    (should-not (rsr/agent-sessions--attention-p
                 (rsr/agent-sessions-test--row-status term)))
    (should (= 1 (length alerts)))))

(ert-deftest rsr/agent-sessions-typing-past-error-clears-it ()
  "A reported error the user typed past is not left red by the hooks' StopFailure."
  (rsr/agent-sessions-test--with-ghostel-alerts
    (rsr/agent-hook-test--notify-event "term" "UserPromptSubmit" "sid" directory)
    (report 'working)
    (rsr/agent-hook-test--notify-event "term" "StopFailure" "sid" directory)
    (report 'error)
    (should (equal alerts '(("claude" . error))))
    (rsr/agent-session--clear-attention term)
    (type)
    (should-not (buffer-local-value 'ghostel-program-status term))
    (should (eq 'stopped (rsr/agent-sessions-test--row-status term)))
    ;; The hooks' record is theirs: mail and the log still read it.
    (should (eq 'error (plist-get (gethash "term" rsr/agent-sessions) :status)))))

(ert-deftest rsr/agent-sessions-late-stop-after-typing-alerts-nothing ()
  "done, seen and typed past, then the turn's late Stop: one alert for one turn."
  (rsr/agent-sessions-test--with-ghostel-alerts
    (rsr/agent-hook-test--notify-event "term" "UserPromptSubmit" "sid" directory)
    (report 'working)
    (report 'done)
    (should (= 1 (length alerts)))
    (rsr/agent-session--clear-attention term)
    (type)
    (rsr/agent-hook-test--notify-event "term" "Stop" "sid" directory)
    (should (= 1 (length alerts)))
    (should (eq 'stopped (rsr/agent-sessions-test--row-status term)))
    ;; The next turn is the hooks' again until the program reports.
    (rsr/agent-hook-test--notify-event "term" "UserPromptSubmit" "sid" directory)
    (should (eq 'running (rsr/agent-sessions-test--row-status term)))
    (rsr/agent-hook-test--notify-event "term" "Stop" "sid" directory)
    (should (= 2 (length alerts)))))

(ert-deftest rsr/agent-sessions-killed-mid-turn-settles-the-hooks ()
  "An agent gone in the middle of a turn it reported on leaves no attention,
though the hooks' PermissionRequest was answered only in the program."
  (rsr/agent-sessions-test--with-ghostel-alerts
    (setq groups '(200 . 100))
    (rsr/agent-hook-test--notify-event "term" "UserPromptSubmit" "sid" directory)
    (report 'working)
    (rsr/agent-hook-test--notify-event "term" "PermissionRequest" "sid" directory)
    (report 'blocked 'permission)
    (report 'working)
    (should (eq 'running (rsr/agent-sessions-test--row-status term)))
    ;; Killed before its next tool event: the shell is in front.
    (setq groups '(100 . 100))
    (should (eq 'stopped (rsr/agent-sessions-test--row-status term)))
    (should (= 1 (length alerts)))
    ;; Killed while still blocked, too.
    (setq groups '(200 . 100))
    (report 'blocked 'permission)
    (setq groups '(100 . 100))
    (should (eq 'stopped (rsr/agent-sessions-test--row-status term)))))

(ert-deftest rsr/agent-sessions-progress-bar-speaks-for-no-turn ()
  "OSC 9;4 progress shows while it lasts; once it goes, the hooks speak again."
  (rsr/agent-sessions-test--with-ghostel-alerts
    (setq groups '(200 . 100))
    (dolist (event '("Stop" "PermissionRequest"))
      (setq alerts nil)
      (rsr/agent-hook-test--notify-event "term" "UserPromptSubmit" "sid" directory)
      (with-current-buffer term (ghostel--osc-progress "set" 40))
      (should (eq 'running (rsr/agent-sessions-test--row-status term)))
      (with-current-buffer term (ghostel--osc-progress "remove" nil))
      (rsr/agent-hook-test--notify-event "term" event "sid" directory)
      (should (eq 'needs-attention (rsr/agent-sessions-test--row-status term)))
      (should (equal alerts '(("claude" . needs-attention)))))))

(ert-deftest rsr/agent-sessions-terminal-end-alerts-nothing ()
  "A keel terminal ending mid-turn, after an answered permission, alerts nothing."
  (skip-unless (and (require 'ghostel nil t) (fboundp 'ghostel-make-terminal)))
  (rsr/agent-sessions-test--with-ghostel-alerts
    (setq groups '(200 . 100))
    (cl-letf (((symbol-function 'rsr/agent-keel--mark-ended) #'ignore)
              ((symbol-function 'rsr/agent-keel--end-if-killed) #'ignore))
      (rsr/agent-hook-test--notify-event "term" "UserPromptSubmit" "sid" directory)
      (with-current-buffer term
        (ghostel-make-terminal term :size '(80 . 20) :send #'ignore)
        (setq-local rsr/agent-session-id "term")
        (setq-local ghostel-notification-functions nil)
        (rsr/agent-keel--handle term ?o "\e]7501;state=working\e\\")
        (sleep-for 0.05)
        (rsr/agent-hook-test--notify-event "term" "PermissionRequest" "sid" directory)
        (rsr/agent-keel--handle term ?o "\e]7501;state=blocked:kind=permission\e\\")
        (sleep-for 0.05)
        (rsr/agent-keel--handle term ?o "\e]7501;state=working\e\\")
        (sleep-for 0.05)
        (should (= 1 (length alerts)))
        ;; The pid goes with the terminal, so who is in front is unknown.
        (setq groups nil)
        (rsr/agent-keel--handle term ?x "137")
        (sleep-for 0.05)
        (should (= 1 (length alerts)))
        (should (eq 'stopped (rsr/agent-sessions-test--row-status term)))))))

(ert-deftest rsr/agent-sessions-teammate-idle-between-turns-alerts ()
  "A teammate gone idle after a turn typed past is news, not a late hook."
  (rsr/agent-sessions-test--with-ghostel-alerts
    (rsr/agent-hook-test--notify-event "term" "UserPromptSubmit" "sid" directory)
    (report 'working)
    (report 'done)
    (rsr/agent-session--clear-attention term)
    (type)
    (rsr/agent-hook-test--notify-event "term" "Stop" "sid" directory)
    (should (eq 'stopped (rsr/agent-sessions-test--row-status term)))
    (rsr/agent-hook-test--notify-event "term" "TeammateIdle" "sid" directory)
    (should (eq 'needs-attention (rsr/agent-sessions-test--row-status term)))
    (should (= 2 (length alerts)))))

(ert-deftest rsr/agent-sessions-teammate-idle-mid-turn-keeps-the-turn ()
  "A teammate gone idle while the program reports leaves its turn its own:
killed afterwards, the row settles to stopped, not the hooks' attention."
  (rsr/agent-sessions-test--with-ghostel-alerts
    (setq groups '(200 . 100))
    (rsr/agent-hook-test--notify-event "term" "UserPromptSubmit" "sid" directory)
    (report 'working)
    (rsr/agent-hook-test--notify-event "term" "TeammateIdle" "sid" directory)
    (should (eq 'running (rsr/agent-sessions-test--row-status term)))
    (setq groups '(100 . 100))
    (should (eq 'stopped (rsr/agent-sessions-test--row-status term)))
    (should (null alerts))))

(ert-deftest rsr/agent-sessions-hook-error-stays-until-a-new-turn ()
  "Without a report an error stays red when looked at, and a new turn clears it."
  (rsr/agent-sessions-test--with-alerts
    (rsr/agent-hook-test--notify-event "term" "UserPromptSubmit" "sid" directory)
    (rsr/agent-hook-test--notify-event "term" "StopFailure" "sid" directory)
    (rsr/agent-session--clear-attention term)
    (should (eq 'error (rsr/agent-sessions-test--row-status term)))
    (rsr/agent-hook-test--notify-event "term" "UserPromptSubmit" "sid" directory)
    (should (eq 'running (rsr/agent-sessions-test--row-status term)))))

(defun rsr/agent-sessions-test--row-status (term)
  "The status TERM's row shows now."
  (plist-get (rsr/agent-sessions--row-session
              (or (gethash "term" rsr/agent-sessions) (list :buffer term))
              term)
             :status))

(ert-deftest rsr/agent-sessions-record-holds-while-its-job-runs ()
  "A report describes the job that sent it: under the shell or the next job it lapses."
  (rsr/agent-sessions-test--with-records '(("" :state working) ("a" :state blocked))
    (let ((groups '(200 . 100)))
      (cl-letf (((symbol-function 'rsr/agent-sessions--foreground-groups)
                 (lambda (_) groups)))
        (with-current-buffer buf (setq-local rsr/agent-sessions--records-job 200))
        (let ((row (lambda () (rsr/agent-sessions--row-session (list :status 'stopped) buf))))
          (should (eq 'running (plist-get (funcall row) :status)))
          (should (= 1 (plist-get (funcall row) :subagents)))
          ;; The shell, then a job that reports nothing: the dead job's
          ;; report says nothing about either.
          (dolist (front '((100 . 100) (300 . 100)))
            (setq groups front)
            (should (eq 'stopped (plist-get (funcall row) :status)))
            (should-not (plist-get (funcall row) :program-status))
            (should (= 0 (plist-get (funcall row) :subagents))))
          ;; An `idle' left by the dead job does not mask the next job's hooks.
          (with-current-buffer buf (setq-local ghostel-program-status '(("" :state idle))))
          (should (eq 'running (plist-get (rsr/agent-sessions--row-session
                                           (list :status 'running) buf)
                                          :status)))
          ;; `done' waits to be seen, whoever is in front.
          (with-current-buffer buf (setq-local ghostel-program-status '(("" :state done))))
          (should (eq 'needs-attention (plist-get (funcall row) :status))))))))

(ert-deftest rsr/agent-sessions-unnoted-sender-lapses-under-the-shell ()
  "A report whose job was never noted, as after a reload, lapses under the shell."
  (rsr/agent-sessions-test--with-records '(("" :state working) ("a" :state working))
    (let ((groups '(200 . 100)))
      (cl-letf (((symbol-function 'rsr/agent-sessions--foreground-groups)
                 (lambda (_) groups)))
        (let ((row (lambda () (rsr/agent-sessions--row-session (list :status 'running) buf))))
          (should (plist-get (funcall row) :program-status))
          (setq groups nil)
          (should (plist-get (funcall row) :program-status))
          (setq groups '(100 . 100))
          (should-not (plist-get (funcall row) :program-status))
          (should (= 0 (plist-get (funcall row) :subagents)))
          (should (eq 'stopped (plist-get (funcall row) :status))))))))

(ert-deftest rsr/agent-sessions-acknowledgement-notes-no-job ()
  "Typing in the shell past a child's done leaves the suspended job's reports its own."
  (rsr/agent-sessions-test--with-ghostel-alerts
    (setq groups '(200 . 100))
    (rsr/agent-hook-test--notify-event "term" "UserPromptSubmit" "sid" directory)
    (report 'working)
    (with-current-buffer term
      (ghostel--osc-program-status "done" "a" nil nil nil nil nil))
    ;; Ctrl-Z: the shell in front, and the user types there.
    (setq groups '(100 . 100))
    (type)
    ;; fg: the job is back, and so is its report.
    (setq groups '(200 . 100))
    (should (eq 'running (rsr/agent-sessions-test--row-status term)))
    (should (plist-get (rsr/agent-sessions--row-session
                        (gethash "term" rsr/agent-sessions) term)
                       :program-status))))

(ert-deftest rsr/agent-sessions-alerts-follow-the-row ()
  "An alert fires exactly when the row moves into attention, by the same rule."
  (rsr/agent-sessions-test--with-alerts
    (setq groups '(200 . 100))
    (set-record '(:state blocked :kind permission))
    (should (= 1 (length alerts)))
    (should (eq 'needs-attention (rsr/agent-sessions-test--row-status term)))
    ;; The job is gone: its block lapses, and the row with it.
    (setq groups '(300 . 100))
    (should-not (rsr/agent-sessions--attention-p
                 (rsr/agent-sessions-test--row-status term)))
    ;; A done the row then shows is a new move into attention.
    (set-record '(:state done))
    (should (eq 'needs-attention (rsr/agent-sessions-test--row-status term)))
    (should (= 2 (length alerts)))
    (set-record nil)
    ;; A block read after its job exited, with the shell in front, shows
    ;; nowhere, so it alerts nothing.
    (setq groups '(100 . 100))
    (set-record '(:state blocked :kind question))
    (should-not (rsr/agent-sessions--attention-p
                 (rsr/agent-sessions-test--row-status term)))
    (should (= 2 (length alerts)))))

(ert-deftest rsr/agent-sessions-record-alerts-for-unhooked-terminal ()
  "A terminal no hook reports for alerts from its record alone."
  (rsr/agent-sessions-test--with-alerts
    (set-record '(:state working))
    (set-record '(:state blocked :kind question))
    (should (equal alerts '(("claude" . needs-attention))))))

(ert-deftest rsr/agent-sessions-one-alert-owner-in-a-tracked-terminal ()
  "In a tracked ghostel terminal only the dashboard alerts on a report; an
untracked one keeps ghostel's own alert."
  (skip-unless (require 'ghostel nil t))
  (let ((ghostel-spinner-type nil))
    (rsr/agent-sessions-test--with-alerts
      (let ((native 0)
            (other (generate-new-buffer " *untracked*")))
        (unwind-protect
            (progn
              (dolist (buf (list term other))
                (with-current-buffer buf
                  (setq-local ghostel-notification-functions
                              (list (lambda (&rest _) (cl-incf native))))))
              (rsr/agent-sessions--take-status-alerts term)
              (with-current-buffer term
                (ghostel--osc-program-status "done" "" nil nil "pi" nil nil))
              (sleep-for 0.1)
              (should (= 0 native))
              (should (= 1 (length alerts)))
              (with-current-buffer other
                (ghostel--osc-program-status "done" "" nil nil "pi" nil nil))
              (sleep-for 0.1)
              (should (= 1 native))
              (should (= 1 (length alerts))))
          (kill-buffer other))))))

(ert-deftest rsr/agent-sessions-registering-takes-status-alerts ()
  "Both ways a terminal becomes tracked, native and keel, take its alerts."
  (let ((rsr/agent-session-id->buffer (make-hash-table :test 'equal))
        (taken nil))
    (cl-letf (((symbol-function 'rsr/agent-sessions--take-status-alerts)
               (lambda (buf) (push buf taken)))
              ((symbol-function 'rsr/agent-sessions--log-open) #'ignore)
              ((symbol-function 'rsr/agent-workspace--register-terminal) #'ignore)
              ((symbol-function 'rsr/agent-sessions--refresh-if-visible) #'ignore)
              ((symbol-function 'rsr/agent-keel-group-of) #'ignore))
      (with-temp-buffer
        (rsr/agent-sessions--register-native-terminal (current-buffer) "n-1")
        (should (equal taken (list (current-buffer)))))
      (with-temp-buffer
        (rsr/agent-keel--register (current-buffer) "k-1")
        (should (eq (car taken) (current-buffer)))))))

(ert-deftest rsr/agent-sessions-replayed-record-does-not-alert ()
  "A report in replayed output is applied but alerts nothing, though ghostel
applies it from a timer after the replay's end; live output then alerts."
  (skip-unless (and (require 'ghostel nil t) (fboundp 'ghostel-make-terminal)))
  (let ((ghostel-spinner-type nil))
    (rsr/agent-sessions-test--with-alerts
      (with-current-buffer term
        (ghostel-make-terminal term :size '(80 . 20) :send #'ignore)
        (setq-local rsr/agent-session-id "term")
        (setq-local ghostel-notification-functions nil)
        (setq-local rsr/agent-keel--replaying t)
        ;; Frames are handled in their pane, as the connection's filter does.
        (rsr/agent-keel--handle term ?o "\e]7501;state=done\e\\")
        (rsr/agent-keel--handle term ?r "")
        (sleep-for 0.1)
        (should (eq 'done (plist-get (cdr (assoc "" ghostel-program-status)) :state)))
        (should (null alerts))
        (rsr/agent-keel--handle term ?o "\e]7501;state=working\e\\")
        (rsr/agent-keel--handle term ?o "\e]7501;state=error\e\\")
        (sleep-for 0.1)
        (should (equal alerts '(("claude" . error))))))))

(ert-deftest rsr/agent-sessions-row-part-agent-is-its-icon ()
  "An agent with its own icon is the icon alone; anything else keeps its name."
  (let ((part (lambda (agent)
                (substring-no-properties
                 (rsr/agent-sessions--row-part-agent
                  (list :session (list :agent-type agent)) nil)))))
    (cl-letf (((symbol-function 'rsr/agent-sessions--icon)
               (lambda (kind &rest _) (if (equal kind "claude") "C " "T "))))
      (should (equal "  C" (funcall part "claude")))
      (should (equal "  T python" (funcall part "python")))
      (should (equal "  T keel" (funcall part 'keel))))
    (cl-letf (((symbol-function 'rsr/agent-sessions--icon) (lambda (&rest _) "")))
      (should (equal "  claude" (funcall part "claude"))))))

(ert-deftest rsr/agent-sessions-reload-migrates-row-parts ()
  "An earlier default becomes today's; a list the user wrote is kept."
  (let ((today (eval (car (get 'rsr/agent-sessions-row-parts 'standard-value)) t)))
    (dolist (past rsr/agent-sessions--past-row-parts)
      (let ((rsr/agent-sessions-row-parts (copy-sequence past)))
        (rsr/agent-sessions--migrate-row-parts)
        (should (equal today rsr/agent-sessions-row-parts))))
    (let* ((mine '(rsr/agent-sessions--row-part-children rsr/agent-sessions--row-part-title))
           (rsr/agent-sessions-row-parts (copy-sequence mine)))
      (rsr/agent-sessions--migrate-row-parts)
      (should (equal mine rsr/agent-sessions-row-parts))
      (should (equal "  ↳2" (rsr/agent-sessions--row-part-children
                             (list :session (list :subagents 2)) nil))))))

(ert-deftest rsr/agent-sessions-row-parts-custom-part ()
  "A custom function added to `rsr/agent-sessions-row-parts' appears in the row."
  (with-temp-buffer
    (rsr/agent-sessions-mode)
    (let ((inhibit-read-only t)
          (rsr/agent-sessions--row-status nil)
          (rsr/agent-sessions--row-buffers nil)
          (rsr/agent-sessions-row-parts
           (append rsr/agent-sessions-row-parts
                   (list (lambda (entry _ctx)
                           (format " [%s]" (plist-get entry :id)))
                         (lambda (_entry ctx)
                           (when (plist-get ctx :suppress-parent-note) " [nested]")))))
          (entry (list :id "x1" :title "Shell"
                       :session (list :agent-type "claude" :status 'stopped))))
      (cl-letf (((symbol-function 'rsr/agent-sessions--icon) (lambda (_) ""))
                ((symbol-function 'rsr/agent-sessions--session-state) #'ignore)
                ((symbol-function 'rsr/agent-orchestration--row-badge) (lambda (_) ""))
                ((symbol-function 'rsr/agent-sessions--insert-note) #'ignore))
        (rsr/agent-sessions--insert-session entry 1 t)
        (should (string-match-p "\\[x1\\] \\[nested\\]" (buffer-string)))))))

(ert-deftest rsr/agent-sessions-row-part-path-plain-vs-agent ()
  "Plain rows show abbreviated cwd in detail face; agent rows do not."
  (let* ((home (expand-file-name "~/"))
         (short-dir (expand-file-name "work/app" home))
         (long-dir (expand-file-name "Stillness/Development/customize-agents/terminal-path" home))
         (plain-buf (generate-new-buffer " *plain-path-test*"))
         (agent-buf (generate-new-buffer " *agent-path-test*")))
    (unwind-protect
        (progn
          (with-current-buffer plain-buf (setq default-directory (file-name-as-directory short-dir)))
          (with-current-buffer agent-buf (setq default-directory (file-name-as-directory short-dir)))
          (cl-letf (((symbol-function 'rsr/agent-sessions--icon) (lambda (_) ""))
                    ((symbol-function 'rsr/agent-sessions--session-state) #'ignore)
                    ((symbol-function 'rsr/agent-orchestration--row-badge) (lambda (_) ""))
                    ((symbol-function 'rsr/agent-sessions--insert-note) #'ignore)
                    ((symbol-function 'rsr/agent-keel-pane-p) (lambda (_) nil)))
            ;; Short home-relative path on plain row.
            (let ((out (with-temp-buffer
                         (rsr/agent-sessions-mode)
                         (let ((inhibit-read-only t)
                               (rsr/agent-sessions--row-status nil)
                               (rsr/agent-sessions--row-buffers nil))
                           (rsr/agent-sessions--insert-session
                            (list :id "p1" :title "zsh"
                                  :session (list :buffer plain-buf
                                                 :agent-type 'keel
                                                 :synthetic-terminal t
                                                 :status 'idle))))
                         (buffer-string))))
              (should (string-match-p "  ~/work/app  keel" out))
              (let ((pos (string-match "~/work/app" out)))
                (should (equal (get-text-property pos 'font-lock-face out)
                               '(rsr/agent-session-detail default)))))
            ;; Long path is shortened sensibly with `~/…/'.
            (with-current-buffer plain-buf (setq default-directory (file-name-as-directory long-dir)))
            (let ((out (with-temp-buffer
                         (rsr/agent-sessions-mode)
                         (let ((inhibit-read-only t)
                               (rsr/agent-sessions--row-status nil)
                               (rsr/agent-sessions--row-buffers nil))
                           (rsr/agent-sessions--insert-session
                            (list :id "p1" :title "zsh"
                                  :session (list :buffer plain-buf
                                                 :agent-type 'keel
                                                 :synthetic-terminal t
                                                 :status 'idle))))
                         (buffer-string))))
              (should (string-match-p "  ~/…/customize-agents/terminal-path  keel" out)))
            ;; Agent row omits the path part.
            (let ((out (with-temp-buffer
                         (rsr/agent-sessions-mode)
                         (let ((inhibit-read-only t)
                               (rsr/agent-sessions--row-status nil)
                               (rsr/agent-sessions--row-buffers nil))
                           (rsr/agent-sessions--insert-session
                            (list :id "a1" :title "Work"
                                  :session (list :buffer agent-buf
                                                 :agent-type "claude"
                                                 :status 'running))))
                         (buffer-string))))
              (should-not (string-match-p "~/work/app" out)))))
      (kill-buffer plain-buf)
      (kill-buffer agent-buf))))

(ert-deftest rsr/agent-sessions-row-part-path-tracks-cd ()
  "A `cd' shows once `default-directory' changes, with no owner call."
  (let* ((home (expand-file-name "~/"))
         (kbuf (generate-new-buffer " *keel-cd*"))
         (instance "inst-1"))
    (unwind-protect
        (progn
          (with-current-buffer kbuf
            (setq-local rsr/agent-keel--id "k1")
            (setq default-directory (expand-file-name "keel-a/" home)))
          (cl-letf (((symbol-function 'rsr/agent-sessions--icon) (lambda (_) ""))
                    ((symbol-function 'rsr/agent-sessions--session-state) #'ignore)
                    ((symbol-function 'rsr/agent-orchestration--row-badge) (lambda (_) ""))
                    ((symbol-function 'rsr/agent-sessions--insert-note) #'ignore)
                    ((symbol-function 'rsr/agent-keel-pane-p) (lambda (b) (eq b kbuf)))
                    ((symbol-function 'rsr/agent-keel--call)
                     (lambda (&rest _) (error "render must not call keel")))
                    ((symbol-function 'rsr/agent-keel-list)
                     (lambda (&rest _) (error "render must not call keel"))))
            (let ((rsr/agent-keel--instance instance)
                  (render
                   (lambda ()
                     (rsr/agent-sessions--with-file-memo
                       (with-temp-buffer
                         (rsr/agent-sessions-mode)
                         (let ((inhibit-read-only t)
                               (rsr/agent-sessions--row-status nil)
                               (rsr/agent-sessions--row-buffers nil))
                           (rsr/agent-sessions--insert-session
                            (list :id "r1" :title "zsh"
                                  :session (list :buffer kbuf
                                                 :agent-type 'keel
                                                 :synthetic-terminal t
                                                 :status 'idle))))
                         (buffer-string))))))
              (should (string-match-p "~/keel-a" (funcall render)))
              ;; What `--sync' does after the owner reports a new cwd.
              (with-current-buffer kbuf
                (setq default-directory (expand-file-name "keel-b/" home)))
              (let ((out (funcall render)))
                (should (string-match-p "~/keel-b" out))
                (should-not (string-match-p "keel-a" out)))
              (should (equal rsr/agent-keel--instance instance)))))
      (let ((kill-buffer-query-functions nil))
        (kill-buffer kbuf)))))

(ert-deftest rsr/agent-sessions-row-part-error-leaves-row-drawn ()
  "A row part that signals adds nothing and does not fail the row."
  (with-temp-buffer
    (rsr/agent-sessions-mode)
    (let ((inhibit-read-only t)
          (rsr/agent-sessions--row-status nil)
          (rsr/agent-sessions--row-buffers nil)
          (rsr/agent-sessions--failed-row-parts nil)
          (rsr/agent-sessions-row-parts
           (append rsr/agent-sessions-row-parts
                   (list (lambda (_entry _ctx) (error "boom"))
                         (lambda (_entry _ctx) " [after]"))))
          (messages 0)
          (entry (list :id "x1" :title "Shell"
                       :session (list :agent-type "claude" :status 'stopped))))
      (cl-letf (((symbol-function 'rsr/agent-sessions--icon) (lambda (_) ""))
                ((symbol-function 'rsr/agent-sessions--session-state) #'ignore)
                ((symbol-function 'rsr/agent-orchestration--row-badge) (lambda (_) ""))
                ((symbol-function 'rsr/agent-sessions--insert-note) #'ignore)
                ((symbol-function 'message)
                 (lambda (&rest _) (cl-incf messages))))
        (rsr/agent-sessions--insert-session entry)
        (rsr/agent-sessions--insert-session entry)
        (should (string-match-p "Shell.*claude \\[after\\]" (buffer-string)))
        (should (= messages 1))))))

(ert-deftest rsr/agent-sessions-short-path-edge-cases ()
  "`--short-path' handles roots, one long component and TRAMP hosts."
  (let ((home (directory-file-name (expand-file-name "~/")))
        (long (make-string 60 ?x)))
    (should (equal (rsr/agent-sessions--short-path "/") "/"))
    (should (equal (rsr/agent-sessions--short-path (concat home "/")) "~"))
    (should (equal (rsr/agent-sessions--short-path "/usr/local/") "/usr/local"))
    ;; One long component keeps its end, within the limit.
    (let ((out (rsr/agent-sessions--short-path (concat home "/" long) 36)))
      (should (<= (length out) 36))
      (should (string-prefix-p "~/…" out))
      (should (string-suffix-p "xxxx" out)))
    (let ((out (rsr/agent-sessions--short-path (concat "/" long) 36)))
      (should (<= (length out) 36))
      (should (string-prefix-p "/…" out)))
    (should (equal (rsr/agent-sessions--short-path (concat "/opt/" long "/sub") 36)
                   "/…/sub"))
    ;; A long last component after elided ones is cut too.
    (should (<= (length (rsr/agent-sessions--short-path
                         (concat "/a/b/" long) 36))
                36))
    ;; The TRAMP host stays.
    (let ((out (rsr/agent-sessions--short-path
                "/ssh:host:/home/user/projects/something/really/deep/nested/dir/" 36)))
      (should (string-prefix-p "/ssh:host:/" out))
      (should (string-suffix-p "nested/dir" out)))
    (should (equal (rsr/agent-sessions--short-path "/ssh:host:/") "/ssh:host:/"))))

(ert-deftest rsr/agent-sessions-state-follows-the-row ()
  "A stage goes last, so a row without one has no gap before its title."
  (should (equal (substring-no-properties
                  (rsr/agent-sessions--row-text "P Title claude" nil "\n" 'default))
                 "P Title claude\n"))
  (should (equal (substring-no-properties
                  (rsr/agent-sessions--row-text "P Title claude" "PLANNING" "\n"
                                                'default))
                 "P Title claude  PLANNING\n")))

(ert-deftest rsr/agent-sessions-row-title-drops-activity-glyph ()
  (should (equal (rsr/agent-sessions--row-title "✳ Fix the view") "Fix the view"))
  (should (equal (rsr/agent-sessions--row-title "⠐ Fix the view") "Fix the view"))
  (should (equal (rsr/agent-sessions--row-title "Fix * this") "Fix * this"))
  (should (equal (rsr/agent-sessions--row-title nil) "")))

(ert-deftest rsr/agent-sessions-status-glyph-per-status ()
  (should (equal (rsr/agent-sessions--status-glyph 'running) "●"))
  (should (equal (rsr/agent-sessions--status-glyph 'idle) "◐"))
  (should (equal (rsr/agent-sessions--status-glyph 'stopped) "○"))
  (should (equal (rsr/agent-sessions--status-glyph 'needs-attention) "●"))
  (should (equal (rsr/agent-sessions--status-glyph 'error) "✖")))

(ert-deftest rsr/agent-sessions-status-glyph-per-record ()
  "A record's glyph names its state, its kind of block or its progress."
  (dolist (case '(((:state working) . "●")
                  ((:state working :progress 10) . "◔")
                  ((:state working :progress 50) . "◑")
                  ((:state working :progress 75) . "◕")
                  ((:state working :progress 95) . "●")
                  ((:state blocked :kind permission) . "!")
                  ((:state blocked :kind question) . "?")
                  ((:state blocked :kind auth) . "⚷")
                  ((:state blocked) . "!")
                  ((:state done) . "✓")
                  ((:state error) . "✖")
                  ((:state idle) . "○")))
    (let ((record (car case)))
      (should (equal (cdr case)
                     (rsr/agent-sessions--status-glyph
                      (rsr/agent-session--status-of-record record) record))))))

(ert-deftest rsr/agent-sessions-row-band-per-record ()
  "Done is green, any other attention amber, an error red."
  (should (eq 'rsr/agent-session-done
              (rsr/agent-sessions--face-for 'needs-attention '(:state done))))
  (should (eq 'rsr/agent-session-needs-attention
              (rsr/agent-sessions--face-for 'needs-attention '(:state blocked :kind question))))
  (should (eq 'rsr/agent-session-needs-attention
              (rsr/agent-sessions--face-for 'needs-attention)))
  (should (eq 'rsr/agent-session-error
              (rsr/agent-sessions--face-for 'error '(:state error))))
  (should (eq 'default (rsr/agent-sessions--face-for 'running '(:state working)))))

(ert-deftest rsr/agent-sessions-row-draws-its-record ()
  "A row shows the record's glyph, band and progress; its message is the tooltip."
  (cl-letf (((symbol-function 'rsr/agent-sessions--icon) (lambda (&rest _) ""))
            ((symbol-function 'rsr/agent-sessions--session-state) #'ignore)
            ((symbol-function 'rsr/agent-orchestration--row-badge) (lambda (_) ""))
            ((symbol-function 'rsr/agent-workspace--session-key) #'ignore)
            ((symbol-function 'rsr/agent-sessions--insert-note) #'ignore))
    (let ((render
           (lambda (record)
             (with-temp-buffer
               (rsr/agent-sessions-mode)
               (let ((inhibit-read-only t)
                     (rsr/agent-sessions--row-status nil)
                     (rsr/agent-sessions--row-buffers nil))
                 (rsr/agent-sessions--insert-session
                  (list :id "r" :title "Release"
                        :session (list :status (rsr/agent-session--status-of-record record)
                                       :program-status record)))
                 (goto-char (point-min))
                 (list (buffer-substring-no-properties (point-min) (line-end-position))
                       (get-text-property (point) 'font-lock-face)
                       (rsr/agent-sessions--eldoc)))))))
      (pcase-let ((`(,text ,face ,echo)
                   (funcall render '(:state done :msg "Turn finished"))))
        (should (string-prefix-p "    ✓ Release" text))
        (should (memq 'rsr/agent-session-done (ensure-list face)))
        (should (equal "done: Turn finished" echo)))
      (pcase-let ((`(,text ,_face ,echo)
                   (funcall render '(:state working :progress 60 :msg "Step 3 of 5"))))
        (should (equal "    ◑ Release  ▰▰▰▱▱ 60%" text))
        (should (equal "working 60%: Step 3 of 5" echo)))
      (pcase-let ((`(,text ,_face ,echo) (funcall render nil)))
        (should (equal "    ○ Release" text))
        (should-not echo)))))

(ert-deftest rsr/agent-sessions-kill-picker-draws-the-record ()
  "The kill picker shows a record's glyph, colored as the dashboard's band."
  (let* ((item '(:unread 0 :entry (:session (:status needs-attention
                                   :program-status (:state blocked :kind auth)))))
         (prefix (nth 1 (rsr/agent-sessions--kill-picker-affix "Title" item nil))))
    (should (equal "⚷ " (substring-no-properties prefix)))
    (should (eq 'warning (get-text-property 0 'face prefix)))
    (should-not (string-match-p "!" (nth 2 (rsr/agent-sessions--kill-picker-affix
                                            "Title" item nil)))))
  (let* ((item '(:unread 0 :entry (:session (:status needs-attention
                                   :program-status (:state done)))))
         (prefix (nth 1 (rsr/agent-sessions--kill-picker-affix "Title" item nil))))
    (should (equal "✓ " (substring-no-properties prefix)))
    (should (eq 'success (get-text-property 0 'face prefix)))))

(ert-deftest rsr/agent-sessions-every-listed-state-has-a-face ()
  (dolist (state rsr/agent-sessions-states)
    (should (rsr/agent-sessions--state-face state)))
  ;; The agent-held states are told apart by color now, not all shadow.
  (should-not (equal (face-attribute 'rsr/agent-session-state-planning :foreground)
                     (face-attribute 'rsr/agent-session-state-implementing
                                     :foreground))))

(ert-deftest rsr/agent-sessions-sort-entries-uses-creation-order ()
  "Rows keep creation order regardless of status, with buffer name as tie-break."
  (let* ((older (generate-new-buffer " *sort-a*"))
         (newer (generate-new-buffer " *sort-b*"))
         (tied  (generate-new-buffer " *sort-a0*"))
         (entries (list (list :id "b" :session (list :buffer newer
                                                     :status 'needs-attention))
                        (list :id "a" :session (list :buffer older :status 'stopped))
                        (list :id "t" :session (list :buffer tied :status 'error))))
         (ids (lambda (es) (mapcar (lambda (e) (plist-get e :id)) es))))
    (unwind-protect
        (progn
          (with-current-buffer older
            (setq-local rsr/agent-session--created-at '(0 1)))
          (with-current-buffer newer
            (setq-local rsr/agent-session--created-at '(0 2)))
          (with-current-buffer tied
            (setq-local rsr/agent-session--created-at '(0 1)))
          (should (equal (funcall ids (rsr/agent-sessions--sort-entries entries))
                         '("a" "t" "b"))))
      (kill-buffer older)
      (kill-buffer newer)
      (kill-buffer tied))))

(ert-deftest rsr/agent-sessions-non-git-child-takes-its-parents-repo ()
  "A keel child outside git is placed in its live parent's repo, so it can
nest under the parent and share the parent's folder.  Without a live parent
it groups by its keel group."
  (rsr/agent-sessions-test--with-temp-db
  (let* ((rsr/agent-sessions (make-hash-table :test 'equal))
         (plans (file-name-as-directory (make-temp-file "plans-" t)))
         (pane (lambda ()
                 (let ((buf (generate-new-buffer " *pane*")))
                   (with-current-buffer buf
                     (setq default-directory plans)
                     (setq-local rsr/agent-keel--group "Brain"))
                   buf)))
         (parent-buf (generate-new-buffer " *parent*"))
         (child (funcall pane))
         (alone (funcall pane))
         (none (list :repo nil :repo-root nil :worktree nil :worktree-name nil
                     :branch nil :worktree-path nil)))
    (puthash "p" (list :buffer parent-buf :agent-session-id "parent-sid"
                       :repo ".emacs.d" :repo-root "/code/emacs/"
                       :worktree-name ".emacs.d" :branch "lean-fast"
                       :worktree-path "/code/emacs/")
             rsr/agent-sessions)
    (with-current-buffer child
      (setq-local rsr/agent-session--branched-from '("parent-sid" . "Plan")))
    (unwind-protect
        ;; Panes in name only: a real pane id would reach keel's kill hooks.
        (cl-letf (((symbol-function 'rsr/agent-session--repo-info)
                   (lambda (_) none))
                  ((symbol-function 'rsr/agent-keel-pane-p)
                   (lambda (&optional buf) (memq buf (list child alone)))))
          (let ((info (rsr/agent-sessions--buffer-repo-info child)))
            (should (equal (plist-get info :repo-root) "/code/emacs/"))
            (should (equal (plist-get info :repo) ".emacs.d"))
            (should (equal (plist-get info :branch) "lean-fast"))
            ;; Resume still knows the group and the child's own folder.
            (should (equal (plist-get info :worktree) "Brain"))
            (should (equal (plist-get info :worktree-path)
                           (rsr/agent-sessions--canonical-path plans))))
          (let ((info (rsr/agent-sessions--buffer-repo-info alone)))
            (should (equal (plist-get info :repo-root)
                           (rsr/agent-sessions--canonical-path plans)))
            (should (equal (plist-get info :repo) "Brain")))
          ;; A parent whose terminal is gone no longer places the child.
          (kill-buffer parent-buf)
          (should (equal (plist-get (rsr/agent-sessions--buffer-repo-info child)
                                    :repo)
                         "Brain")))
      (dolist (b (list parent-buf child alone))
        (when (buffer-live-p b) (kill-buffer b)))
      (delete-directory plans t)))))

(ert-deftest rsr/agent-sessions-tree-workspace-heading-is-its-name ()
  "Two workspaces render in used order, current marked with a bullet."
  (rsr/agent-sessions-test--with-temp-db
    (let* ((a (rsr/agent-workspace--create "Alpha"))
           (b (rsr/agent-workspace--create "Beta"))
           (buf-a (generate-new-buffer " *tree-a*"))
           (buf-b (generate-new-buffer " *tree-b*"))
           (dashboard (generate-new-buffer " *tree-dashboard*"))
           (rsr/agent-sessions-icons nil)
           (rsr/agent-sessions--order nil))
      (unwind-protect
          (progn
            (rsr/agent-workspace--member-set "sid-a" a)
            (rsr/agent-workspace--member-set "sid-b" b)
            (rsr/agent-workspace--touch b)
            (rsr/agent-workspace--touch a)
            (rsr/agent-workspace--set-current b)
            (let ((entries (list (list :id "ta" :title "Task A"
                                       :session (list :buffer buf-a :agent-session-id "sid-a"
                                                      :agent-type "claude" :status 'stopped))
                                 (list :id "tb" :title "Task B"
                                       :session (list :buffer buf-b :agent-session-id "sid-b"
                                                      :agent-type "codex" :status 'stopped)))))
              (with-current-buffer dashboard
                (rsr/agent-sessions-mode)
                (let ((inhibit-read-only t))
                  (erase-buffer)
                  (magit-insert-section (rsr/agent-sessions-root)
                    (dolist (node (rsr/agent-sessions--build-tree entries))
                      (rsr/agent-sessions--insert-workspace node))))
                (let ((text (buffer-string))
                      (sections (oref magit-root-section children)))
                  (should (= 2 (length sections)))
                  (should (eq 'rsr/agent-session-workspace (oref (car sections) type)))
                  (should (equal (list :id a :name "Alpha") (oref (car sections) value)))
                  (should (equal (list :id b :name "Beta") (oref (cadr sections) value)))
                  (should (< (string-match "Alpha" text)
                             (string-match "● Beta" text)))
                  (should-not (string-match-p "● Alpha" text))))))
        (mapc #'kill-buffer (list buf-a buf-b dashboard))))))

(ert-deftest rsr/agent-sessions-tree-unread-inbox-shows-on-row-and-workspace ()
  "An agent with an unread inbox row shows ✉N on its row and workspace heading."
  (rsr/agent-sessions-test--with-temp-db
    (let* ((w (rsr/agent-workspace--create "InboxWS"))
           (buf (generate-new-buffer " *tree-inbox*"))
           (dashboard (generate-new-buffer " *tree-inbox-dash*"))
           (rsr/agent-sessions-icons nil)
           (file (make-temp-file "tree-inbox-")))
      (unwind-protect
          (progn
            (rsr/agent-workspace--member-set "sid-in" w)
            (rsr/agent-attachments--attach
             (rsr/agent-attachments--owner 'session "sid-in")
             'file (concat "file:" file) "Summary" 'inbox)
            (let ((entries (list (list :id "tin" :title "Reader"
                                       :session (list :buffer buf :agent-session-id "sid-in"
                                                      :agent-type "claude" :status 'stopped)))))
              (with-current-buffer dashboard
                (rsr/agent-sessions-mode)
                (cl-letf (((symbol-function 'rsr/agent-sessions--live-entries)
                           (lambda () entries)))
                  (rsr/agent-sessions--refresh))
                (let ((lines (split-string (buffer-string) "\n" t)))
                  (should (string-match-p "^InboxWS .*✉1" (nth 0 lines)))
                  (should (string-match-p "Reader ✉1" (nth 1 lines)))
                  (should-not (string-match-p (regexp-quote (file-name-nondirectory file))
                                              (buffer-string)))))))
        (mapc #'kill-buffer (list buf dashboard))
        (delete-file file)))))

(ert-deftest rsr/agent-sessions-tree-lost-row-is-under-workspace ()
  "A lost row renders under its workspace and empty folders show dimmed."
  (rsr/agent-sessions-test--with-temp-db
    (let* ((w (rsr/agent-workspace--create "LostWS"))
           (folder (rsr/agent-sessions--folder-create "EmptyFolder" w))
           (dashboard (generate-new-buffer " *tree-lost-dash*"))
           (rsr/agent-sessions-icons nil))
      (unwind-protect
          (progn
            (ignore folder)
            (rsr/agent-workspace--member-set "keel:o-lost" w)
            (let ((entries (list (list :id "o-lost" :lost t :title "Dormant"
                                       :session (list :buffer nil :status 'not-running
                                                      :lost t :owner-id "o-lost")))))
              (with-current-buffer dashboard
                (rsr/agent-sessions-mode)
                (cl-letf (((symbol-function 'rsr/agent-sessions--live-entries)
                           (lambda () entries)))
                  (rsr/agent-sessions--refresh))
                (let ((text (buffer-string)))
                  (should (string-match-p "^LostWS" text))
                  (should (string-match-p "◌ Dormant" text))
                  (should (string-match-p "EmptyFolder (0)" text))
                  (goto-char (point-min))
                  (search-forward "EmptyFolder (0)")
                  (should (eq 'shadow (get-text-property (match-beginning 0) 'font-lock-face)))))))
        (kill-buffer dashboard)))))

(ert-deftest rsr/agent-sessions-tree-folder-heading-counts-unread-items ()
  "A folder heading shows ✉N for its own unread items and its members'."
  (rsr/agent-sessions-test--with-temp-db
    (let* ((w (rsr/agent-workspace--create "FolderMarkWS"))
           (f (plist-get (rsr/agent-sessions--folder-create "Tasks" w) :id))
           (other (plist-get (rsr/agent-sessions--folder-create "Other" w) :id))
           (buf (generate-new-buffer " *folder-mark*"))
           (dashboard (generate-new-buffer " *folder-mark-dash*"))
           (rsr/agent-sessions-icons nil))
      (unwind-protect
          (progn
            (rsr/agent-workspace--member-set "sid-fm" w f)
            (rsr/agent-attachments--attach
             (rsr/agent-attachments--owner 'session "sid-fm") 'file "file:/tmp/fm-a" "A" 'inbox)
            (rsr/agent-attachments--attach
             (rsr/agent-attachments--owner 'folder f) 'file "file:/tmp/fm-b" "B" 'inbox)
            (rsr/agent-attachments--attach
             (rsr/agent-attachments--owner 'folder other) 'file "file:/tmp/fm-c" "C" 'inbox)
            (let ((entries (list (list :id "tfm" :title "Member"
                                       :session (list :buffer buf :agent-session-id "sid-fm"
                                                      :agent-type "claude" :status 'stopped)))))
              (with-current-buffer dashboard
                (rsr/agent-sessions-mode)
                (cl-letf (((symbol-function 'rsr/agent-sessions--live-entries)
                           (lambda () entries)))
                  (rsr/agent-sessions--refresh))
                (should (string-match-p "Tasks (1) +✉2" (buffer-string)))
                (should (string-match-p "Other (0) +✉1" (buffer-string))))))
        (mapc #'kill-buffer (list buf dashboard))))))

(ert-deftest rsr/agent-sessions-tree-reads-unread-counts-once-per-render ()
  "A render counts unread inbox rows in one query, however many rows it draws."
  (rsr/agent-sessions-test--with-temp-db
    (let* ((w (rsr/agent-workspace--create "CountWS"))
           (f (plist-get (rsr/agent-sessions--folder-create "Tasks" w) :id))
           (buf (generate-new-buffer " *count-once*"))
           (dashboard (generate-new-buffer " *count-once-dash*"))
           (rsr/agent-sessions-icons nil)
           (count-queries 0)
           (select (symbol-function 'sqlite-select))
           entries)
      (dolist (n '(1 2 3 4))
        (let ((sid (format "sid-co-%d" n)))
          (rsr/agent-workspace--member-set sid w (and (cl-evenp n) f))
          (rsr/agent-attachments--attach
           (rsr/agent-attachments--owner 'session sid) 'file (format "file:/tmp/co-%d" n)
           "x" 'inbox)
          (push (list :id sid :title sid
                      :session (list :buffer buf :agent-session-id sid
                                     :agent-type "claude" :status 'stopped))
                entries)))
      (unwind-protect
          (with-current-buffer dashboard
            (rsr/agent-sessions-mode)
            (cl-letf (((symbol-function 'rsr/agent-sessions--live-entries)
                       (lambda () entries))
                      ((symbol-function 'sqlite-select)
                       (lambda (db query &rest args)
                         (when (string-match-p "FROM attachments" query)
                           (cl-incf count-queries))
                         (apply select db query args))))
              (rsr/agent-sessions--refresh))
            (should (= 1 count-queries))
            (should (string-match-p "CountWS +✉4" (buffer-string)))
            (should (string-match-p "Tasks (2) +✉2" (buffer-string))))
        (mapc #'kill-buffer (list buf dashboard))))))

(ert-deftest rsr/agent-sessions-tree-cached-members-match-sql ()
  "Cached member summaries, folder unread counts, and renders match SQL."
  (rsr/agent-sessions-test--with-temp-db
    (let* ((w1 (rsr/agent-workspace--create "Alpha"))
           (w2 (rsr/agent-workspace--create "Beta"))
           (f1a (rsr/agent-sessions--folder-create "Frontend" w1))
           (f1b (rsr/agent-sessions--folder-create "Empty" w1))
           (f2a (rsr/agent-sessions--folder-create "Backend" w2))
           (buf1 (generate-new-buffer " *eq-1*"))
           (buf2 (generate-new-buffer " *eq-2*"))
           (buf3 (generate-new-buffer " *eq-3*"))
           (dash-full (generate-new-buffer " *eq-full*"))
           (dash-work (generate-new-buffer " *eq-work*"))
           (rsr/agent-sessions-icons nil))
      (unwind-protect
          (progn
            (rsr/agent-workspace--set-current w1)
            (rsr/agent-workspace--working-view-set w1 t)
            (rsr/agent-workspace--member-set "sid-1" w1 (plist-get f1a :id))
            (rsr/agent-workspace--member-set "sid-unfiled" w1)
            (rsr/agent-workspace--member-set "sid-extra" w1 (plist-get f1a :id))
            (rsr/agent-workspace--member-set "keel:o-lost" w2 (plist-get f2a :id))
            (rsr/agent-workspace--member-set "sid-3" w2)
            (rsr/agent-attachments--attach
             (rsr/agent-attachments--owner 'workspace w1) 'file "file:/tmp/eq-w1" "W1" 'inbox)
            (rsr/agent-attachments--attach
             (rsr/agent-attachments--owner 'folder (plist-get f1a :id))
             'file "file:/tmp/eq-f1a" "F1a" 'inbox)
            (rsr/agent-attachments--attach
             (rsr/agent-attachments--owner 'folder (plist-get f1b :id))
             'file "file:/tmp/eq-f1b" "F1b" 'inbox)
            (rsr/agent-attachments--attach
             (rsr/agent-attachments--owner 'session "sid-1")
             'file "file:/tmp/eq-s1" "S1" 'inbox)
            (rsr/agent-attachments--attach
             (rsr/agent-attachments--owner 'session "sid-extra")
             'file "file:/tmp/eq-se" "SE" 'inbox)
            (rsr/agent-attachments--attach
             (rsr/agent-attachments--owner 'session "keel:o-lost")
             'file "file:/tmp/eq-kl" "KL" 'inbox)
            (let* ((entries
                    (list (list :id "t1" :title "One"
                                :session (list :buffer buf1 :agent-session-id "sid-1"
                                               :agent-type "claude" :status 'needs-attention))
                          (list :id "t2" :title "Two"
                                :session (list :buffer buf2 :agent-session-id "sid-unfiled"
                                               :agent-type "codex" :status 'stopped))
                          (list :id "o-lost" :lost t :title "Lost"
                                :session (list :buffer nil :status 'not-running
                                               :lost t :owner-id "o-lost"))
                          (list :id "t3" :title "Three"
                                :session (list :buffer buf3 :agent-session-id "sid-3"
                                               :agent-type "claude" :status 'stopped))))
                   (by-ws (rsr/agent-sessions--entries-by-workspace entries))
                   (rsr/agent-sessions--unread-table (rsr/agent-attachments--unread-table))
                   (working-ids (rsr/agent-workspace--working-view))
                   (cached-summaries nil)
                   (sql-summaries nil)
                   (cached-folders nil)
                   (sql-folders nil)
                   (cached-full nil)
                   (sql-full nil)
                   (cached-work nil)
                   (sql-work nil))
              (setq cached-summaries
                    (mapcar (lambda (ws)
                              (let ((id (plist-get ws :id)))
                                (rsr/agent-sessions--workspace-summary
                                 id (rsr/agent-sessions--folders-for-workspace id)
                                 (gethash id by-ws) working-ids)))
                            (rsr/agent-workspace--live))
                    cached-folders
                    (list (rsr/agent-sessions--folder-unread-count f1a w1)
                          (rsr/agent-sessions--folder-unread-count f1b w1)
                          (rsr/agent-sessions--folder-unread-count f2a w2)))
              (cl-letf (((symbol-function 'rsr/agent-sessions--live-entries)
                         (lambda () entries)))
                (with-current-buffer dash-full
                  (rsr/agent-sessions-mode)
                  (rsr/agent-sessions--refresh)
                  (setq cached-full (buffer-string)))
                (with-current-buffer dash-work
                  (rsr/agent-sessions-mode)
                  (setq-local rsr/agent-sessions--view-filter 'working)
                  (rsr/agent-sessions--refresh)
                  (setq cached-work (buffer-string))))
              (cl-letf (((symbol-function 'rsr/agent-sessions--workspace-members-cached)
                         #'rsr/agent-workspace--members)
                        ((symbol-function 'rsr/agent-sessions--live-entries)
                         (lambda () entries)))
                (setq sql-summaries
                      (mapcar (lambda (ws)
                                (let ((id (plist-get ws :id)))
                                  (rsr/agent-sessions--workspace-summary
                                   id (rsr/agent-sessions--folders-for-workspace id)
                                   (gethash id by-ws) working-ids)))
                              (rsr/agent-workspace--live))
                      sql-folders
                      (list (rsr/agent-sessions--folder-unread-count f1a w1)
                            (rsr/agent-sessions--folder-unread-count f1b w1)
                            (rsr/agent-sessions--folder-unread-count f2a w2)))
                (with-current-buffer dash-full
                  (rsr/agent-sessions--refresh)
                  (setq sql-full (buffer-string)))
                (with-current-buffer dash-work
                  (rsr/agent-sessions--refresh)
                  (setq sql-work (buffer-string))))
              (should (equal cached-summaries sql-summaries))
              (should (equal cached-folders sql-folders))
              (should (equal cached-full sql-full))
              (should (equal cached-work sql-work))
              (should (equal '(3 1 1) cached-folders))
              ;; `--live' returns most recently created/used first: Beta (w2), Alpha (w1).
              (should (= 2 (plist-get (nth 0 cached-summaries) :member-count)))
              (should (= 1 (plist-get (nth 0 cached-summaries) :unread)))
              (should (= 3 (plist-get (nth 1 cached-summaries) :member-count)))
              (should (= 5 (plist-get (nth 1 cached-summaries) :unread)))))
        (mapc #'kill-buffer (list buf1 buf2 buf3 dash-full dash-work))))))

(ert-deftest rsr/agent-sessions-tree-refresh-makes-no-members-or-per-group-queries ()
  "A warm redraw makes zero `members' queries and only 4 fixed queries total."
  (rsr/agent-sessions-test--with-temp-db
    (let* ((w1 (rsr/agent-workspace--create "One"))
           (w2 (rsr/agent-workspace--create "Two"))
           (w3 (rsr/agent-workspace--create "Three"))
           (f1 (plist-get (rsr/agent-sessions--folder-create "F1" w1) :id))
           (f2 (plist-get (rsr/agent-sessions--folder-create "F2" w2) :id))
           (f3 (plist-get (rsr/agent-sessions--folder-create "F3" w3) :id))
           (buf (generate-new-buffer " *nq-term*"))
           (dash (generate-new-buffer " *nq-dash*"))
           (rsr/agent-sessions-icons nil)
           (select (symbol-function 'sqlite-select))
           entries)
      (rsr/agent-workspace--working-view-set w1 t)
      (rsr/agent-workspace--working-view-set w2 t)
      (dolist (spec `((,w1 ,f1 "s1") (,w2 ,f2 "s2") (,w3 ,f3 "s3")))
        (rsr/agent-workspace--member-set (nth 2 spec) (nth 0 spec) (nth 1 spec))
        (push (list :id (nth 2 spec) :title (nth 2 spec)
                    :session (list :buffer buf :agent-session-id (nth 2 spec)
                                   :agent-type "claude" :status 'stopped))
              entries))
      (unwind-protect
          (with-current-buffer dash
            (rsr/agent-sessions-mode)
            ;; Warm the load-once caches (`--load-folders', notes, order, states).
            (cl-letf (((symbol-function 'rsr/agent-sessions--live-entries)
                       (lambda () entries)))
              (rsr/agent-sessions--refresh))
            (dolist (filter '(nil working))
              (setq-local rsr/agent-sessions--view-filter filter)
              (let (queries)
                (cl-letf (((symbol-function 'rsr/agent-sessions--live-entries)
                           (lambda () entries))
                          ((symbol-function 'sqlite-select)
                           (lambda (db query &rest args)
                             (push query queries)
                             (apply select db query args))))
                  (rsr/agent-sessions--refresh))
                (should (= 4 (length queries)))
                (should (= 1 (cl-count-if (lambda (q) (string-match-p "PRAGMA data_version" q))
                                          queries)))
                (should (= 0 (cl-count-if (lambda (q) (string-match-p "\\bmembers\\b" q))
                                          queries)))
                (should (= 0 (cl-count-if (lambda (q) (string-match-p "\\bfolders\\b" q))
                                          queries)))
                (should (= 1 (cl-count-if (lambda (q) (string-match-p "\\bworkspaces\\b" q))
                                          queries)))
                (should (= 1 (cl-count-if (lambda (q) (string-match-p "\\bworking_view\\b" q))
                                          queries)))
                (should (= 1 (cl-count-if (lambda (q) (string-match-p "\\battachments\\b" q))
                                          queries)))))
            (let (summary-queries)
              (cl-letf (((symbol-function 'rsr/agent-sessions--live-entries)
                         (lambda () entries))
                        ((symbol-function 'sqlite-select)
                         (lambda (db query &rest args)
                           (push query summary-queries)
                           (apply select db query args))))
                (rsr/agent-sessions--workspace-summaries (rsr/agent-workspace--live)))
              (should (= 0 (cl-count-if (lambda (q) (string-match-p "\\bmembers\\b" q))
                                        summary-queries)))))
        (mapc #'kill-buffer (list buf dash))))))

(ert-deftest rsr/agent-sessions-tree-sees-other-connection-writes ()
  "A redraw notices commits from another SQLite connection via `data_version',
and reopening or reloading resets the per-handle version."
  (rsr/agent-sessions-test--with-temp-db
    (let* ((w1 (rsr/agent-workspace--create "Alpha"))
           (w2 (rsr/agent-workspace--create "Beta"))
           (f1 (plist-get (rsr/agent-sessions--folder-create "Tasks" w1) :id))
           (buf1 (generate-new-buffer " *dv-1*"))
           (buf2 (generate-new-buffer " *dv-2*"))
           (dash (generate-new-buffer " *dv-dash*"))
           (rsr/agent-sessions-icons nil)
           (rsr/agent-sessions--notes nil)
           (rsr/agent-sessions--states nil)
           (entries (list (list :id "t1" :title "One"
                                :session (list :buffer buf1 :agent-session-id "sid-1"
                                               :agent-type "claude" :status 'stopped))
                          (list :id "t2" :title "Two"
                                :session (list :buffer buf2 :agent-session-id "sid-2"
                                               :agent-type "claude" :status 'stopped)))))
      (rsr/agent-workspace--member-set "sid-1" w1 f1)
      (rsr/agent-attachments--attach
       (rsr/agent-attachments--owner 'session "sid-1") 'file "file:/tmp/dv-1" "D1" 'inbox)
      (let ((db2 (sqlite-open rsr/agent-sessions-db-file)))
        (unwind-protect
            (progn
              (sqlite-execute db2 "PRAGMA busy_timeout=3000")
              (with-current-buffer dash
                (rsr/agent-sessions-mode)
                (cl-letf (((symbol-function 'rsr/agent-sessions--live-entries)
                           (lambda () entries)))
                  ;; First redraw warms caches on handle 1.
                  (rsr/agent-sessions--refresh)
                  (should (string-match-p "Alpha ✉1" (buffer-string)))
                  (should (string-match-p "Tasks (1) ✉1" (buffer-string)))
                  (should (string-match-p "no workspace: Two" (buffer-string)))
                  ;; Second connection commits a member write, inbox item, and note for sid-2.
                  (with-sqlite-transaction db2
                    (sqlite-execute db2 "INSERT INTO members VALUES (?, ?, ?, ?)"
                                    (list "sid-2" w1 f1 "100"))
                    (sqlite-execute db2
                                    "INSERT INTO attachments
                                       (owner_kind, owner_key, workspace_id, kind, target, label,
                                        category, attached_at, updated_at)
                                     VALUES ('session', 'sid-2', ?, 'file', 'file:/tmp/dv-2',
                                             'D2', 'inbox', '100', '100')"
                                    (list w1))
                    (sqlite-execute db2 "INSERT INTO notes VALUES ('session', 'sid-2', 'From B', 100)"))
                  ;; Next redraw of connection 1 detects the data_version change.
                  (rsr/agent-sessions--refresh)
                  (should (string-match-p "Alpha ✉2" (buffer-string)))
                  (should (string-match-p "Tasks (2) ✉2" (buffer-string)))
                  (should (string-match-p "From B" (buffer-string)))
                  (should-not (string-match-p "no workspace:" (buffer-string)))
                  ;; Reopening the handle starts fresh: close db1, write from db2, reopen.
                  (sqlite-close rsr/agent-sessions--db)
                  (setq rsr/agent-sessions--db nil)
                  (with-sqlite-transaction db2
                    (sqlite-execute db2 "UPDATE members SET workspace_id = ?, folder_id = NULL WHERE key = ?"
                                    (list w2 "sid-2")))
                  (rsr/agent-sessions--refresh)
                  (should (string-match-p "Alpha ✉1" (buffer-string)))
                  (should (string-match-p "Tasks (1) ✉1" (buffer-string)))
                  (should (string-match-p "Beta ✉1" (buffer-string)))
                  ;; Reloading drops caches and resets tracking for the open handle.
                  (let ((seen-before rsr/agent-sessions--db-data-version))
                    (rsr/agent-sessions--db-reload)
                    (should-not rsr/agent-sessions--folders-loaded-p)
                    (should-not rsr/agent-sessions--notes)
                    (should-not rsr/agent-sessions--order)
                    (should (eq (car seen-before) (car rsr/agent-sessions--db-data-version))))
                  (with-sqlite-transaction db2
                    (sqlite-execute db2 "UPDATE members SET workspace_id = ?, folder_id = ? WHERE key = ?"
                                    (list w1 f1 "sid-2")))
                  (rsr/agent-sessions--refresh)
                  (should (string-match-p "Alpha ✉2" (buffer-string)))
                  (should (string-match-p "Tasks (2) ✉2" (buffer-string))))))
          (sqlite-close db2)
          (mapc #'kill-buffer (list buf1 buf2 dash)))))))

(ert-deftest rsr/agent-sessions-tree-says-when-a-terminal-has-no-workspace ()
  "A live terminal with no member row is named in the buffer, and no row is written."
  (rsr/agent-sessions-test--with-temp-db
    (let* ((w (rsr/agent-workspace--create "PlacedWS"))
           (buf (generate-new-buffer " *tree-unplaced*"))
           (dashboard (generate-new-buffer " *tree-unplaced-dash*"))
           (rsr/agent-sessions-icons nil))
      (unwind-protect
          (progn
            (rsr/agent-workspace--member-set "sid-placed" w)
            (let ((entries (list (list :id "tp" :title "Placed"
                                       :session (list :buffer buf :agent-session-id "sid-placed"
                                                      :agent-type "claude" :status 'stopped))
                                 (list :id "tu" :title "Stray"
                                       :session (list :buffer buf :agent-session-id "sid-stray"
                                                      :agent-type "claude" :status 'stopped)))))
              (with-current-buffer dashboard
                (rsr/agent-sessions-mode)
                (cl-letf (((symbol-function 'rsr/agent-sessions--live-entries)
                           (lambda () entries)))
                  (rsr/agent-sessions--refresh))
                (should (string-match-p "no workspace: Stray" (buffer-string)))
                (should-not (string-match-p "no workspace:.*Placed" (buffer-string))))
              (should-not (rsr/agent-workspace--member "sid-stray"))))
        (mapc #'kill-buffer (list buf dashboard))))))

(ert-deftest rsr/agent-sessions-k-on-a-no-workspace-line-ends-that-terminal ()
  "Each stray has its own line; `k' there ends a running one, forgets a lost one."
  (rsr/agent-sessions-test--with-temp-db
    (let* ((buf (generate-new-buffer " *stray-live*"))
           (dashboard (generate-new-buffer " *stray-dash*"))
           (rsr/agent-sessions-icons nil)
           (lost (list :owner-id "o-gone" :id "tg"))
           forgotten
           (entries (list (list :id "tl" :title "Live stray"
                                :session (list :buffer buf :agent-type "claude" :status 'stopped))
                          (list :id "tg" :title "Gone stray" :lost t
                                :session (list :buffer nil :status 'not-running)))))
      (rsr/agent-workspace--create "W")
      (unwind-protect
          (with-current-buffer dashboard
            (rsr/agent-sessions-mode)
            (cl-letf (((symbol-function 'rsr/agent-sessions--live-entries) (lambda () entries))
                      ((symbol-function 'rsr/agent-keel-lost-p)
                       (lambda (id) (and (equal id "tg") lost)))
                      ((symbol-function 'rsr/agent-keel-forget-lost)
                       (lambda (l) (push l forgotten)
                         (setq entries (seq-remove (lambda (e) (equal (plist-get e :id) "tg"))
                                                   entries)))))
              (rsr/agent-sessions--refresh)
              (should (string-match-p "no workspace: Live stray\nno workspace: Gone stray"
                                      (buffer-string)))
              (goto-char (point-min))
              (search-forward "Gone stray")
              (rsr/agent-sessions--kill-session)
              (should (equal forgotten (list lost)))
              (should-not (string-match-p "Gone stray" (buffer-string)))
              (goto-char (point-min))
              (search-forward "Live stray")
              (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
                (rsr/agent-sessions--kill-session))
              (should-not (buffer-live-p buf))))
        (mapc (lambda (b) (when (buffer-live-p b) (kill-buffer b))) (list buf dashboard))))))

(ert-deftest rsr/agent-sessions-tree-working-view-and-attention ()
  "A workspace in the working view shows [view] and attention shows !."
  (rsr/agent-sessions-test--with-temp-db
    (let* ((w (rsr/agent-workspace--create "ActiveWS"))
           (buf (generate-new-buffer " *tree-view*"))
           (dashboard (generate-new-buffer " *tree-view-dash*"))
           (rsr/agent-sessions-icons nil))
      (unwind-protect
          (progn
            (rsr/agent-workspace--member-set "sid-v" w)
            (rsr/agent-workspace--working-view-set w t)
            (let ((entries (list (list :id "tv" :title "Waiting"
                                       :session (list :buffer buf :agent-session-id "sid-v"
                                                      :agent-type "claude" :status 'needs-attention)))))
              (with-current-buffer dashboard
                (rsr/agent-sessions-mode)
                (cl-letf (((symbol-function 'rsr/agent-sessions--live-entries)
                           (lambda () entries)))
                  (rsr/agent-sessions--refresh))
                (let ((heading (car (split-string (buffer-string) "\n" t))))
                  (should (string-match-p "ActiveWS" heading))
                  (should (string-match-p "\\[view\\]" heading))
                  (should (string-match-p "!" heading))))))
        (mapc #'kill-buffer (list buf dashboard))))))

(ert-deftest rsr/agent-sessions-status-counts-by-kind ()
  "Rows count under the sign that says what they want, in a fixed order."
  (let ((entries
         (mapcar (lambda (session) (list :session session))
                 '((:status running :program-status (:state working :progress 40))
                   (:status running)
                   (:status needs-attention :program-status (:state done))
                   (:status error)
                   (:status needs-attention)
                   (:status needs-attention :program-status (:state blocked :kind question))
                   (:status needs-attention :program-status (:state blocked :kind auth))
                   (:status stopped :program-status (:state idle))
                   (:status not-running)))))
    (should (equal (rsr/agent-sessions--status-counts entries)
                   '(("!" . 1) ("?" . 1) ("⚷" . 1) ("✓" . 1) ("✖" . 1) ("●" . 2))))
    (should (equal (rsr/agent-sessions--status-counts entries t)
                   '(("!" . 1) ("?" . 1) ("⚷" . 1) ("✓" . 1) ("✖" . 1))))
    (should (equal " ✓1 ●2"
                   (rsr/agent-sessions--format-counts '(("✓" . 1) ("●" . 2)) 'face)))))

(ert-deftest rsr/agent-sessions-heading-and-mode-line-count-by-kind ()
  "A workspace heading counts its attention rows by kind; the mode line all."
  (rsr/agent-sessions-test--with-temp-db
    (let* ((w (rsr/agent-workspace--create "CountWS"))
           (dashboard (generate-new-buffer " *count-dash*"))
           (rsr/agent-sessions-icons nil)
           (entries
            (seq-map-indexed
             (lambda (session i)
               (let ((sid (format "sid-%d" i)))
                 (rsr/agent-workspace--member-set sid w)
                 (list :id sid :title sid
                       :session (append (list :agent-session-id sid) session))))
             '((:status needs-attention :program-status (:state blocked :kind question))
               (:status needs-attention :program-status (:state done))
               (:status running :program-status (:state working))
               (:status stopped)))))
      (unwind-protect
          (with-current-buffer dashboard
            (rsr/agent-sessions-mode)
            (cl-letf (((symbol-function 'rsr/agent-sessions--live-entries)
                       (lambda () entries)))
              (rsr/agent-sessions--refresh))
            (let ((heading (car (split-string (buffer-string) "\n" t))))
              ;; Only the rows that want the user; the `@' label follows.
              (should (string-prefix-p "CountWS ?1 ✓1  @" heading)))
            ;; Batch Emacs formats no mode line, so read what it would show.
            (should (memq 'rsr/agent-sessions--mode-line-counts mode-name))
            (should (equal " ?1 ✓1 ●1"
                           (substring-no-properties
                            rsr/agent-sessions--mode-line-counts))))
        (kill-buffer dashboard)))))

(ert-deftest rsr/agent-sessions-folder-heading-names-the-shared-worktree ()
  "A row repeats its `@' label only when it differs from its folder's."
  (let* ((rsr/agent-sessions-worktree-label 'folder)
         (session (lambda (wt folder)
                    (list :worktree-name wt :folder folder
                          :worktree-path (concat "/nonexistent/" wt "/"))))
         (entries (list (list :id "a" :session (funcall session "card" 1))
                        (list :id "b" :session (funcall session "card" 1))
                        (list :id "c" :session (funcall session "option-a" 1))
                        (list :id "d" :session (funcall session "card" nil)))))
    (cl-letf (((symbol-function 'rsr/agent-sessions--folder-for-session)
               (lambda (session) (plist-get session :folder))))
      (should (equal (rsr/agent-sessions--shared-at-label (seq-take entries 3))
                     "@card"))
      (should (equal (mapcar (lambda (e) (plist-get e :at-label))
                             (rsr/agent-sessions--label-entries entries))
                     ;; A row in no folder is compared with its repo heading.
                     '(nil nil "@option-a" nil))))))

(defmacro rsr/agent-sessions-test--with-git-repo (var &rest body)
  "Run BODY with VAR bound to a fresh git repo on branch `main'."
  (declare (indent 1))
  `(let ((,var (file-name-as-directory (make-temp-file "at-label-" t))))
     (unwind-protect
         (let ((default-directory ,var))
           (dolist (args '(("init" "-q" "-b" "main")
                           ("-c" "user.email=t@t" "-c" "user.name=t"
                            "commit" "-q" "--allow-empty" "-m" "init")))
             (apply #'call-process "git" nil nil nil args))
           ,@body)
       (delete-directory ,var t))))

(ert-deftest rsr/agent-sessions-head-branch-reads-every-head-kind ()
  (rsr/agent-sessions-test--with-git-repo repo
    (should (equal (rsr/agent-sessions--head-branch repo) "main"))
    ;; A linked worktree's .git is a file pointing at its gitdir.
    (let ((linked (concat (directory-file-name repo) "-linked/")))
      (unwind-protect
          (progn
            (call-process "git" nil nil nil "worktree" "add" "-q" "-b" "feature/x"
                          (directory-file-name linked))
            (should (equal (rsr/agent-sessions--head-branch linked) "feature/x")))
        (delete-directory linked t)))
    ;; A switched branch shows without re-registering anything.
    (call-process "git" nil nil nil "checkout" "-q" "-b" "other")
    (should (equal (rsr/agent-sessions--head-branch repo) "other"))
    (call-process "git" nil nil nil "checkout" "-q" "--detach")
    (should (eq (rsr/agent-sessions--head-branch repo) 'detached)))
  (should-not (rsr/agent-sessions--head-branch nil))
  (should-not (rsr/agent-sessions--head-branch "/nonexistent/path/")))

(ert-deftest rsr/agent-sessions-at-label-follows-setting-and-head ()
  (rsr/agent-sessions-test--with-git-repo repo
    (let ((rsr/agent-sessions-worktree-label 'branch))
      ;; Live HEAD beats a stale registered branch.
      (should (equal (rsr/agent-sessions--at-label repo "wt" "stale") "@main"))
      (call-process "git" nil nil nil "checkout" "-q" "--detach")
      ;; Detached: the folder name, not the stale branch.
      (should (equal (rsr/agent-sessions--at-label repo "wt" "stale") "@wt")))
    (let ((rsr/agent-sessions-worktree-label 'folder))
      (should (equal (rsr/agent-sessions--at-label repo "wt" "main") "@wt"))))
  ;; Unreadable HEAD: the registered branch stands in.
  (let ((rsr/agent-sessions-worktree-label 'branch))
    (should (equal (rsr/agent-sessions--at-label "/nonexistent/" "wt" "dev")
                   "@dev"))
    (should (equal (rsr/agent-sessions--at-label "/nonexistent/wt/" nil nil)
                   "@wt"))))

(ert-deftest rsr/agent-sessions-opening-from-side-window-does-not-split ()
  "Opening sessions from the side-window dashboard reuses the main window."
  (let ((rsr/agent-sessions-display-side 'left)
        (rsr/agent-sessions-buffer-name "*agent-sessions-split-test*")
        (one (get-buffer-create " *split-test-one*"))
        (two (get-buffer-create " *split-test-two*")))
    (unwind-protect
        (progn
          (delete-other-windows)
          (cl-letf (((symbol-function 'rsr/agent-sessions--refresh) #'ignore))
            (rsr/agent-sessions-list))
          (let ((count (length (window-list))))
            (rsr/agent-sessions--pop-to-other-window one)
            (select-window (get-buffer-window rsr/agent-sessions-buffer-name))
            (rsr/agent-sessions--pop-to-other-window two)
            (should (= (length (window-list)) count))
            (should (get-buffer-window rsr/agent-sessions-buffer-name))
            (should (eq (window-buffer (selected-window)) two))))
      (when-let ((win (get-buffer-window rsr/agent-sessions-buffer-name)))
        (delete-window win))
      (mapc #'kill-buffer (list one two))
      (kill-buffer rsr/agent-sessions-buffer-name))))

(ert-deftest rsr/agent-sessions-opening-from-a-lone-window-replaces-it ()
  "From the only ordinary window (a notification click): no split."
  (let ((buf (get-buffer-create " *lone-test*")))
    (unwind-protect
        (save-window-excursion
          (delete-other-windows)
          (pop-to-buffer buf rsr/agent-sessions-other-window-action)
          (should (= (length (window-list)) 1))
          (should (eq (window-buffer (selected-window)) buf)))
      (kill-buffer buf))))

(ert-deftest rsr/agent-sessions-opening-a-buffer-shown-here-makes-no-copy ()
  "From a window already showing the buffer, with another beside it: stay."
  (let ((buf (get-buffer-create " *shown-test*")))
    (unwind-protect
        (save-window-excursion
          (delete-other-windows)
          (switch-to-buffer buf)
          (set-window-buffer (split-window-right) (get-buffer-create "*scratch*"))
          (pop-to-buffer buf rsr/agent-sessions-other-window-action)
          (should (= (length (get-buffer-window-list buf)) 1))
          (should (eq (window-buffer (selected-window)) buf)))
      (kill-buffer buf))))

(ert-deftest rsr/agent-sessions-opening-from-a-window-with-another-uses-the-other ()
  "From an ordinary window with another beside it: the other, as before."
  (let ((buf (get-buffer-create " *other-test*")))
    (unwind-protect
        (save-window-excursion
          (delete-other-windows)
          (let ((here (selected-window))
                (other (split-window-right)))
            (pop-to-buffer buf rsr/agent-sessions-other-window-action)
            (should (= (length (window-list)) 2))
            (should (eq (window-buffer other) buf))
            (should-not (eq (window-buffer here) buf))))
      (kill-buffer buf))))

(defmacro rsr/agent-sessions-test--with-ace (pick &rest body)
  "Run BODY beside a side-window dashboard, with ace-window's picker faked.
PICK is called with the windows offered and returns the chosen one.  Batch
Emacs runs on the initial terminal, whose windows `aw-window-list' always
drops, so the list is rebuilt here from `aw-ignored-p' alone."
  (declare (indent 1))
  `(let ((rsr/agent-sessions-display-side 'left)
         (rsr/agent-sessions-buffer-name "*agent-sessions-ace-test*"))
     (require 'ace-window)
     (unwind-protect
         (progn
           (delete-other-windows)
           (cl-letf (((symbol-function 'rsr/agent-sessions--refresh) #'ignore))
             (rsr/agent-sessions-list))
           (cl-letf (((symbol-function 'aw-window-list)
                      (lambda () (seq-remove #'aw-ignored-p (window-list))))
                     ((symbol-function 'aw-select)
                      (lambda (_mode-line action)
                        (funcall action (funcall ,pick (aw-window-list))))))
             ,@body))
       (when-let ((win (get-buffer-window rsr/agent-sessions-buffer-name)))
         (delete-window win))
       (kill-buffer rsr/agent-sessions-buffer-name))))

(ert-deftest rsr/agent-sessions-o-is-bound-to-jump-other-window ()
  (should (eq (lookup-key rsr/agent-sessions-mode-map (kbd "o"))
              #'rsr/agent-sessions-jump-other-window)))

(ert-deftest rsr/agent-sessions-ace-display-uses-the-picked-window ()
  "The picked window shows the buffer; the dashboard is never offered."
  (let ((buf (get-buffer-create " *ace-test-buf*"))
        offered)
    (unwind-protect
        (rsr/agent-sessions-test--with-ace
            (lambda (windows) (setq offered windows) (cadr windows))
          (split-window (window-main-window) nil 'right)
          (let ((count (length (window-list))))
            (pop-to-buffer buf '(rsr/agent-sessions--display-buffer-in-ace-window))
            (should (= (length offered) 2))
            (should-not (memq (get-buffer-window rsr/agent-sessions-buffer-name)
                              offered))
            (should (eq (selected-window) (cadr offered)))
            (should (eq (window-buffer (selected-window)) buf))
            (should (= (length (window-list)) count))))
      (kill-buffer buf))))

(ert-deftest rsr/agent-sessions-ace-display-splits-a-lone-window ()
  "With one window beside the dashboard, it is split and the buffer goes in the new half."
  (let ((buf (get-buffer-create " *ace-test-buf*")))
    (unwind-protect
        (rsr/agent-sessions-test--with-ace
            (lambda (_) (error "Picker should not be shown"))
          (let ((count (length (window-list))))
            (pop-to-buffer buf '(rsr/agent-sessions--display-buffer-in-ace-window))
            (should (= (length (window-list)) (1+ count)))
            (should (eq (window-buffer (selected-window)) buf))
            (should (get-buffer-window rsr/agent-sessions-buffer-name))
            ;; A window made for the buffer is deleted again by `q'.
            (should (eq (car (window-parameter (selected-window) 'quit-restore))
                        'window))))
      (kill-buffer buf))))

(ert-deftest rsr/agent-sessions-o-on-a-shown-buffer-selects-it ()
  "`o' on a buffer already on screen selects it: no split, no second copy."
  (let ((buf (get-buffer-create " *ace-test-buf*")))
    (unwind-protect
        (rsr/agent-sessions-test--with-ace
            (lambda (_) (error "Picker should not be shown"))
          (set-window-buffer (window-main-window) buf)
          (let ((count (length (window-list)))
                (display-buffer-overriding-action
                 '(rsr/agent-sessions--display-buffer-in-ace-window)))
            (pop-to-buffer buf rsr/agent-sessions-other-window-action)
            (should (= (length (window-list)) count))
            (should (= (length (get-buffer-window-list buf)) 1))
            (should (eq (window-buffer (selected-window)) buf))))
      (kill-buffer buf))))

(ert-deftest rsr/agent-sessions-ace-display-quit-opens-nothing ()
  "Quitting the picker quits, rather than falling back to another window."
  (let ((buf (get-buffer-create " *ace-test-buf*")))
    (unwind-protect
        (rsr/agent-sessions-test--with-ace (lambda (_) nil)
          (split-window (window-main-window) nil 'right)
          ;; `should-error' only catches errors, and `quit' is not one.
          (should (eq (condition-case nil
                          (let ((display-buffer-overriding-action
                                 '(rsr/agent-sessions--display-buffer-in-ace-window)))
                            (pop-to-buffer buf rsr/agent-sessions-other-window-action)
                            'shown)
                        (quit 'quit))
                      'quit))
          (should-not (get-buffer-window buf)))
      (kill-buffer buf))))

(ert-deftest rsr/agent-sessions-ret-asks-only-with-several-windows ()
  "RET replaces a lone window silently, asks among several, and reuses a shown buffer."
  (let ((one (get-buffer-create " *ace-test-one*"))
        (two (get-buffer-create " *ace-test-two*"))
        asked)
    (unwind-protect
        (rsr/agent-sessions-test--with-ace
            (lambda (windows) (setq asked t) (cadr windows))
          (let ((display-buffer-overriding-action
                 '(rsr/agent-sessions--display-buffer-ace-if-several)))
            (let ((count (length (window-list))))
              (pop-to-buffer one rsr/agent-sessions-other-window-action)
              (should-not asked)
              (should (= (length (window-list)) count)))
            (split-window (window-main-window) nil 'right)
            (pop-to-buffer two rsr/agent-sessions-other-window-action)
            (should asked)
            (should (eq (window-buffer (selected-window)) two))
            (setq asked nil)
            (select-window (get-buffer-window rsr/agent-sessions-buffer-name))
            (pop-to-buffer two rsr/agent-sessions-other-window-action)
            (should-not asked)
            (should (eq (window-buffer (selected-window)) two))))
      (mapc #'kill-buffer (list one two)))))

(ert-deftest rsr/agent-sessions-list-opens-in-side-window ()
  (let ((rsr/agent-sessions-display-side 'left)
        (rsr/agent-sessions-window-width 45)
        (rsr/agent-sessions-buffer-name "*agent-sessions-side-test*"))
    (unwind-protect
        (cl-letf (((symbol-function 'rsr/agent-sessions--refresh) #'ignore))
          (rsr/agent-sessions-list)
          (let ((win (get-buffer-window rsr/agent-sessions-buffer-name)))
            (should win)
            (should (eq (window-parameter win 'window-side) 'left))
            (should (eq (selected-window) win))))
      (when-let ((win (get-buffer-window rsr/agent-sessions-buffer-name)))
        (delete-window win))
      (kill-buffer rsr/agent-sessions-buffer-name))))

(ert-deftest rsr/agent-sessions-open-last-view-reopens-the-view-last-shown ()
  "The view opened last, by `V' or a view command, is the one opened next."
  (let ((rsr/agent-sessions-display-side 'left)
        (rsr/agent-sessions-buffer-name "*agent-sessions-view-test*")
        (rsr/agent-sessions-working-view-buffer-name "*agent-sessions-view-test: working*"))
    (unwind-protect
        (cl-letf (((symbol-function 'rsr/agent-sessions--refresh) #'ignore))
          (rsr/agent-sessions-test--with-temp-db
            (rsr/agent-sessions-open-last-view)
            (should (eq (window-buffer) (get-buffer rsr/agent-sessions-buffer-name)))
            (rsr/agent-sessions-toggle-dashboard-view)
            (delete-window (get-buffer-window rsr/agent-sessions-working-view-buffer-name))
            (rsr/agent-sessions-open-last-view)
            (should (eq (window-buffer)
                        (get-buffer rsr/agent-sessions-working-view-buffer-name)))
            (should (eq rsr/agent-sessions--view-filter 'working))
            ;; It is in the store, so a new Emacs reads it too.
            (should (equal "working" (rsr/agent-sessions--meta-get
                                      (rsr/agent-sessions--db) "dashboard_view")))
            (rsr/agent-sessions-toggle-dashboard-view)
            (delete-window (get-buffer-window rsr/agent-sessions-buffer-name))
            (rsr/agent-sessions-open-last-view)
            (should (eq (window-buffer) (get-buffer rsr/agent-sessions-buffer-name)))))
      (dolist (name (list rsr/agent-sessions-buffer-name
                          rsr/agent-sessions-working-view-buffer-name))
        (when-let ((win (get-buffer-window name)))
          (delete-window win))
        (when (get-buffer name) (kill-buffer name))))))

(ert-deftest rsr/agent-sessions-list-reopens-at-the-last-width ()
  "A width set by hand outlives closing the dashboard, within one Emacs."
  (let ((rsr/agent-sessions-display-side 'left)
        (rsr/agent-sessions-window-width 30)
        (rsr/agent-sessions--window-width nil)
        (rsr/agent-sessions-buffer-name "*agent-sessions-width-test*"))
    (unwind-protect
        (cl-letf (((symbol-function 'rsr/agent-sessions--refresh) #'ignore))
          (rsr/agent-sessions-list)
          (let ((win (get-buffer-window rsr/agent-sessions-buffer-name)))
            (should (= (window-total-width win) 30))
            (window-resize win 8 t t)
            (rsr/agent-sessions--remember-window-width win)
            (delete-window win))
          (rsr/agent-sessions-list)
          (should (= (window-total-width
                      (get-buffer-window rsr/agent-sessions-buffer-name))
                     38)))
      (when-let ((win (get-buffer-window rsr/agent-sessions-buffer-name)))
        (delete-window win))
      (kill-buffer rsr/agent-sessions-buffer-name))))

(ert-deftest rsr/agent-orchestration-status-alone-does-not-steer-running-codex ()
  (let* ((id "terminal")
         (message (rsr/agent-orchestration-test--message "status" "progress"))
         (session (list :status 'running :agent-type "codex"
                        :agent-session-id "thread"))
         (rsr/agent-orchestration--mail (make-hash-table :test 'equal))
         queued consumed)
    (puthash id (list message) rsr/agent-orchestration--mail)
    (cl-letf (((symbol-function 'rsr/agent-sessions--session-for-id)
               (lambda (_) session))
              ((symbol-function 'rsr/agent-orchestration--codex-queue)
               (lambda (_ messages) (setq queued messages) t))
              ((symbol-function 'rsr/agent-orchestration--consume)
               (lambda (messages) (setq consumed messages))))
      (should-not (rsr/agent-orchestration-deliver id))
      (should-not queued)
      (should-not consumed)
      (should-not (plist-get message :read)))))

(ert-deftest rsr/agent-orchestration-actionable-mail-steers-with-earlier-status ()
  (let* ((id "terminal")
         (status (rsr/agent-orchestration-test--message "status" "progress"))
         (question (rsr/agent-orchestration-test--message "question" "decision"))
         (pending (list status question))
         (session (list :status 'running :agent-type 'codex
                        :agent-session-id "thread"))
         (rsr/agent-orchestration--mail (make-hash-table :test 'equal))
         queued consumed refreshed)
    (puthash id pending rsr/agent-orchestration--mail)
    (cl-letf (((symbol-function 'rsr/agent-sessions--session-for-id)
               (lambda (_) session))
              ((symbol-function 'rsr/agent-orchestration--codex-queue)
               (lambda (_ messages) (setq queued messages) t))
              ((symbol-function 'rsr/agent-orchestration--consume)
               (lambda (messages) (setq consumed messages)))
              ((symbol-function 'rsr/agent-sessions--refresh-if-visible)
               (lambda () (setq refreshed t))))
      (should (eq 'queued (rsr/agent-orchestration-deliver id)))
      (should (equal pending queued))
      (should (equal pending consumed))
      (should refreshed))))

(ert-deftest rsr/agent-orchestration-deliver-holds-mail-for-a-polling-wait ()
  (let* ((id "terminal")
         (question (rsr/agent-orchestration-test--message "question" "decision"))
         (session (list :status 'running :agent-type 'codex
                        :agent-session-id "thread"))
         (rsr/agent-orchestration--mail (make-hash-table :test 'equal))
         (rsr/agent-orchestration--waiting (make-hash-table :test 'equal))
         queued)
    (puthash id (list question) rsr/agent-orchestration--mail)
    (cl-letf (((symbol-function 'rsr/agent-sessions--session-for-id)
               (lambda (_) session))
              ((symbol-function 'rsr/agent-orchestration--codex-queue)
               (lambda (_ messages) (setq queued messages) t))
              ((symbol-function 'rsr/agent-orchestration--consume)
               (lambda (messages) (dolist (m messages) (plist-put m :read t))))
              ((symbol-function 'rsr/agent-sessions--refresh-if-visible) #'ignore))
      (puthash id (+ (float-time) 60) rsr/agent-orchestration--waiting)
      (should-not (rsr/agent-orchestration-deliver id))
      (should-not queued)
      (should-not (plist-get question :read))
      ;; A wait that stopped polling no longer holds the mail.
      (puthash id (- (float-time) 1) rsr/agent-orchestration--waiting)
      (should (eq 'queued (rsr/agent-orchestration-deliver id)))
      (should (equal (list question) queued)))))

(ert-deftest rsr/agent-orchestration-wait-check-holds-until-it-stops ()
  (let* ((id "terminal")
         (status (rsr/agent-orchestration-test--message "status" "progress"))
         (done (rsr/agent-orchestration-test--message "done" "finished"))
         (rsr/agent-orchestration--mail (make-hash-table :test 'equal))
         (rsr/agent-orchestration--waiting (make-hash-table :test 'equal)))
    (cl-letf (((symbol-function 'rsr/agent-sessions--session-for-id)
               (lambda (_) (list :status 'running)))
              ((symbol-function 'rsr/agent-orchestration--hydrate) #'ignore)
              ((symbol-function 'rsr/agent-orchestration--consume)
               (lambda (messages) (dolist (m messages) (plist-put m :read t))))
              ((symbol-function 'rsr/agent-orchestration--format-messages)
               (lambda (_) ""))
              ((symbol-function 'rsr/agent-sessions--refresh-if-visible) #'ignore))
      (puthash id (list status) rsr/agent-orchestration--mail)
      (should (string-prefix-p "wait: continue"
                               (rsr/agent-orchestration-wait-check id "done" 3)))
      (should (rsr/agent-orchestration--waiting-p id))
      (puthash id (list status done) rsr/agent-orchestration--mail)
      (should (string-prefix-p "wait: stop"
                               (rsr/agent-orchestration-wait-check id "done" 3)))
      (should-not (rsr/agent-orchestration--waiting-p id)))))

(ert-deftest rsr/agent-orchestration-failed-native-queue-leaves-mail-unread ()
  (let* ((id "terminal")
         (question (rsr/agent-orchestration-test--message "question" "decision"))
         (session (list :status 'running :agent-type "codex"
                        :agent-session-id "thread"))
         (rsr/agent-orchestration--mail (make-hash-table :test 'equal))
         consumed)
    (puthash id (list question) rsr/agent-orchestration--mail)
    (cl-letf (((symbol-function 'rsr/agent-sessions--session-for-id)
               (lambda (_) session))
              ((symbol-function 'rsr/agent-orchestration--codex-queue)
               (lambda (&rest _) nil))
              ((symbol-function 'rsr/agent-orchestration--consume)
               (lambda (messages) (setq consumed messages))))
      (should-not (rsr/agent-orchestration-deliver id))
      (should-not consumed)
      (should-not (plist-get question :read)))))

(ert-deftest rsr/agent-orchestration-generic-idle-delivery-still-pastes-all-mail ()
  (let* ((id "terminal")
         (buffer (generate-new-buffer " *agent-delivery-test*"))
         (message (rsr/agent-orchestration-test--message "status" "progress"))
         (session (list :status 'stopped :agent-type "other" :buffer buffer))
         (rsr/agent-orchestration--mail (make-hash-table :test 'equal))
         pasted consumed)
    (unwind-protect
        (progn
          (puthash id (list message) rsr/agent-orchestration--mail)
          (cl-letf (((symbol-function 'rsr/agent-sessions--session-for-id)
                     (lambda (_) session))
                    ((symbol-function 'rsr/agent-orchestration--receptive-p)
                     (lambda (_) t))
                    ((symbol-function 'rsr/agent-orchestration--paste)
                     (lambda (_ text) (setq pasted text)))
                    ((symbol-function 'rsr/agent-orchestration--consume)
                     (lambda (messages) (setq consumed messages)))
                    ((symbol-function 'rsr/agent-sessions--refresh-if-visible)
                     #'ignore))
            (should (eq 'delivered (rsr/agent-orchestration-deliver id)))
            (should (equal (list message) consumed))
            (should (string-match-p "while you were idle" pasted))))
      (kill-buffer buffer))))

(ert-deftest rsr/agent-orchestration-status-mail-queues-at-empty-running-claude ()
  (let* ((id "terminal")
         (buffer (generate-new-buffer " *claude-delivery-test*"))
         (message (rsr/agent-orchestration-test--message "status" "progress"))
         (session (list :status 'running :agent-type "claude" :buffer buffer))
         (rsr/agent-orchestration--mail (make-hash-table :test 'equal))
         queued consumed)
    (unwind-protect
        (progn
          (with-current-buffer buffer
            (insert "────────────────\n❯\u00a0\n────────────────\n  Opus"))
          (puthash id (list message) rsr/agent-orchestration--mail)
          (cl-letf (((symbol-function 'rsr/agent-sessions--session-for-id)
                     (lambda (_) session))
                    ((symbol-function 'rsr/agent-sessions--foreground-command)
                     (lambda (_) "claude"))
                    ((symbol-function 'rsr/agent-orchestration--claude-queue)
                     (lambda (_ messages) (setq queued messages) t))
                    ((symbol-function 'rsr/agent-orchestration--consume)
                     (lambda (messages) (setq consumed messages)))
                    ((symbol-function 'rsr/agent-sessions--refresh-if-visible)
                     #'ignore))
            (should (eq 'queued (rsr/agent-orchestration-deliver id)))
            (should (equal (list message) queued))
            (should (equal (list message) consumed))))
      (kill-buffer buffer))))

(ert-deftest rsr/agent-orchestration-actionable-mail-queues-after-retained-claude-prompt ()
  (let* ((id "terminal")
         (buffer (generate-new-buffer " *claude-delivery-test*"))
         (message (rsr/agent-orchestration-test--message "answer" "decision"))
         (session (list :status 'running :agent-type 'claude :buffer buffer
                        :submitted-prompt "previous request"))
         (rsr/agent-orchestration--mail (make-hash-table :test 'equal))
         queued consumed)
    (unwind-protect
        (progn
          (with-current-buffer buffer
            (insert "────────────────\n❯\u00a0previous request\n"
                    "────────────────\n  Opus"))
          (puthash id (list message) rsr/agent-orchestration--mail)
          (cl-letf (((symbol-function 'rsr/agent-sessions--session-for-id)
                     (lambda (_) session))
                    ((symbol-function 'rsr/agent-sessions--foreground-command)
                     (lambda (_) "claude"))
                    ((symbol-function 'rsr/agent-orchestration--claude-queue)
                     (lambda (_ messages) (setq queued messages) t))
                    ((symbol-function 'rsr/agent-orchestration--consume)
                     (lambda (messages) (setq consumed messages)))
                    ((symbol-function 'rsr/agent-sessions--refresh-if-visible)
                     #'ignore))
            (should (eq 'queued (rsr/agent-orchestration-deliver id)))
            (should (equal (list message) queued))
            (should (equal (list message) consumed))))
      (kill-buffer buffer))))

(ert-deftest rsr/agent-orchestration-claude-draft-withholds-actionable-mail ()
  (let* ((id "terminal")
         (buffer (generate-new-buffer " *claude-draft-delivery-test*"))
         (message (rsr/agent-orchestration-test--message "answer" "decision"))
         (session (list :status 'stopped :agent-type 'claude :buffer buffer))
         (rsr/agent-orchestration--mail (make-hash-table :test 'equal))
         queued consumed)
    (unwind-protect
        (progn
          (with-current-buffer buffer
            (insert "────────────────\n❯\u00a0my unfinished message\n"
                    "────────────────\n  Opus"))
          (puthash id (list message) rsr/agent-orchestration--mail)
          (cl-letf (((symbol-function 'rsr/agent-sessions--session-for-id)
                     (lambda (_) session))
                    ((symbol-function 'rsr/agent-sessions--foreground-command)
                     (lambda (_) "claude"))
                    ((symbol-function 'rsr/agent-orchestration--claude-queue)
                     (lambda (_ messages) (setq queued messages) t))
                    ((symbol-function 'rsr/agent-orchestration--consume)
                     (lambda (messages) (setq consumed messages))))
            (should-not (rsr/agent-orchestration-deliver id))
            (should-not queued)
            (should-not consumed)
            (should-not (plist-get message :read))))
      (kill-buffer buffer))))

(ert-deftest rsr/agent-orchestration-claude-submit-releases-withheld-mail ()
  (let* ((id "terminal")
         (buffer (generate-new-buffer " *claude-submit-delivery-test*"))
         (message (rsr/agent-orchestration-test--message "status" "progress"))
         (session (list :status 'running :agent-type 'claude :buffer buffer))
         (rsr/agent-orchestration--mail (make-hash-table :test 'equal))
         queued consumed)
    (unwind-protect
        (progn
          ;; Keep the old draft visible to prove the hook, rather than a
          ;; screen redraw race, is the authority that it was submitted.
          (with-current-buffer buffer
            (insert "────────────────\n❯\u00a0my submitted message\n"
                    "────────────────\n  Opus"))
          (puthash id (list message) rsr/agent-orchestration--mail)
          (cl-letf (((symbol-function 'rsr/agent-sessions--session-for-id)
                     (lambda (_) session))
                    ((symbol-function 'rsr/agent-sessions--foreground-command)
                     (lambda (_) "claude"))
                    ((symbol-function 'rsr/agent-orchestration--claude-queue)
                     (lambda (_ messages) (setq queued messages) t))
                    ((symbol-function 'rsr/agent-orchestration--consume)
                     (lambda (messages) (setq consumed messages)))
                    ((symbol-function 'rsr/agent-sessions--refresh-if-visible)
                     #'ignore))
            (should (eq 'queued (rsr/agent-orchestration-deliver id t)))
            (should (equal (list message) queued))
            (should (equal (list message) consumed))))
      (kill-buffer buffer))))

(ert-deftest rsr/agent-orchestration-claude-composer-detection-is-conservative ()
  (let* ((buffer (generate-new-buffer " *claude-composer-test*"))
         (session (list :agent-type "claude" :buffer buffer)))
    (unwind-protect
        (with-current-buffer buffer
          (insert "────────────────\n❯\u00a0\n────────────────\n  Opus")
          (should (rsr/agent-orchestration--claude-receptive-composer-p session))
          (erase-buffer)
          (insert "────────────────\n❯\u00a0first line\n  wrapped line\n"
                  "────────────────\n  Opus")
          (should-not
           (rsr/agent-orchestration--claude-receptive-composer-p session))
          ;; Claude can retain the submitted prompt in the composer after the
          ;; hook fires.  Visual hard wrapping must not turn that into a draft.
          (setq session
                (plist-put session :submitted-prompt "first line wrapped line"))
          (should (rsr/agent-orchestration--claude-receptive-composer-p session))
          (erase-buffer)
          (insert "────────────────\n❯\u00a0a genuinely new draft\n"
                  "────────────────\n  Opus")
          (should-not
           (rsr/agent-orchestration--claude-receptive-composer-p session))
          (erase-buffer)
          (insert "────────────────\n❯\u00a0")
          (let ((start (point)))
            (insert "suggested completion")
            (add-text-properties
             start (point)
             '(font-lock-face (:inherit (eat-term-faint eat-term-font-0)))))
          (insert "\n────────────────\n  Opus")
          (should (rsr/agent-orchestration--claude-receptive-composer-p session))
          (erase-buffer)
          (insert "────────────────\n❯\u00a0typed prefix ")
          (let ((start (point)))
            (insert "suggested remainder")
            (add-text-properties
             start (point)
             '(font-lock-face (:inherit (eat-term-faint eat-term-font-0)))))
          (insert "\n────────────────\n  Opus")
          (should-not
           (rsr/agent-orchestration--claude-receptive-composer-p session))
          (erase-buffer)
          (insert "Claude output without a recognizable composer")
          (should-not
           (rsr/agent-orchestration--claude-receptive-composer-p session)))
      (kill-buffer buffer))))

(ert-deftest rsr/agent-orchestration-claude-queue-only-pastes-and-submits ()
  (let* ((buffer (generate-new-buffer " *claude-queue-test*"))
         (session (list :agent-type "claude" :buffer buffer))
         (message (rsr/agent-orchestration-test--message "answer" "result"))
         events)
    (unwind-protect
        (cl-letf (((symbol-function 'rsr/agent-orchestration--terminal-input)
                   (lambda (_ input) (push (list 'input input) events)))
                  ((symbol-function 'rsr/agent-sessions--terminal-paste)
                   (lambda (_ text) (push (list 'paste text) events)))
                  ((symbol-function 'run-at-time)
                   (lambda (_ _ function &rest args) (apply function args))))
          (should (rsr/agent-orchestration--claude-queue session (list message)))
          (setq events (nreverse events))
          (should (equal (mapcar #'car events) '(paste input)))
          (should (equal (cadr (nth 1 events))
                         rsr/agent-orchestration-claude-queue-submit-key))
          (should (string-match-p "Subject: result" (cadr (nth 0 events)))))
      (kill-buffer buffer))))

(ert-deftest rsr/agent-orchestration-idle-codex-uses-native-queue-not-composer ()
  (let* ((id "terminal")
         (message (rsr/agent-orchestration-test--message "status" "progress"))
         (session (list :status 'stopped :agent-type "codex"
                        :agent-session-id "thread"))
         (rsr/agent-orchestration--mail (make-hash-table :test 'equal))
         queued consumed pasted)
    (puthash id (list message) rsr/agent-orchestration--mail)
    (cl-letf (((symbol-function 'rsr/agent-sessions--session-for-id)
               (lambda (_) session))
              ((symbol-function 'rsr/agent-orchestration--codex-queue)
               (lambda (_ messages) (setq queued messages) t))
              ((symbol-function 'rsr/agent-orchestration--consume)
               (lambda (messages) (setq consumed messages)))
              ((symbol-function 'rsr/agent-orchestration--paste)
               (lambda (&rest _) (setq pasted t)))
              ((symbol-function 'rsr/agent-sessions--refresh-if-visible)
               #'ignore))
      (should (eq 'queued (rsr/agent-orchestration-deliver id)))
      (should (equal (list message) queued))
      (should (equal (list message) consumed))
      (should-not pasted))))

(ert-deftest rsr/agent-orchestration-interrupted-codex-empty-prompt-delivers-directly ()
  (let* ((id "terminal")
         (buffer (generate-new-buffer " *codex-interrupted-delivery-test*"))
         (message (rsr/agent-orchestration-test--message "answer" "decision"))
         ;; Codex does not fire Stop for an interrupted turn, so this stale
         ;; status is the live failure mode this regression covers.
         (session (list :status 'running :agent-type "codex"
                        :agent-session-id "thread" :buffer buffer))
         (rsr/agent-orchestration--mail (make-hash-table :test 'equal))
         queued consumed pasted)
    (unwind-protect
        (progn
          (with-current-buffer buffer
            (insert "■ Conversation interrupted - tell the model what to do differently.\n"
                    "\n› Ask Codex to do anything\n\n"
                    "  gpt-5.6-sol medium · Context 31% used"))
          (puthash id (list message) rsr/agent-orchestration--mail)
          (cl-letf (((symbol-function 'rsr/agent-sessions--session-for-id)
                     (lambda (_) session))
                    ((symbol-function 'rsr/agent-orchestration--codex-queue)
                     (lambda (_ messages) (setq queued messages) t))
                    ((symbol-function 'rsr/agent-orchestration--paste)
                     (lambda (_ text) (setq pasted text)))
                    ((symbol-function 'rsr/agent-orchestration--consume)
                     (lambda (messages) (setq consumed messages)))
                    ((symbol-function 'rsr/agent-sessions--refresh-if-visible)
                     #'ignore))
            (should (eq 'delivered (rsr/agent-orchestration-deliver id)))
            (should (equal (list message) consumed))
            (should (string-match-p "Subject: decision" pasted))
            (should-not queued)))
      (kill-buffer buffer))))

(ert-deftest rsr/agent-orchestration-codex-draft-still-uses-native-queue ()
  (let* ((id "terminal")
         (buffer (generate-new-buffer " *codex-draft-delivery-test*"))
         (message (rsr/agent-orchestration-test--message "answer" "decision"))
         (session (list :status 'stopped :agent-type "codex"
                        :agent-session-id "thread" :buffer buffer))
         (rsr/agent-orchestration--mail (make-hash-table :test 'equal))
         queued consumed pasted)
    (unwind-protect
        (progn
          (with-current-buffer buffer
            (insert "› Keep this human draft intact\n\n"
                    "  gpt-5.6-sol medium · Context 31% used"))
          (puthash id (list message) rsr/agent-orchestration--mail)
          (cl-letf (((symbol-function 'rsr/agent-sessions--session-for-id)
                     (lambda (_) session))
                    ((symbol-function 'rsr/agent-orchestration--codex-queue)
                     (lambda (_ messages) (setq queued messages) t))
                    ((symbol-function 'rsr/agent-orchestration--paste)
                     (lambda (&rest _) (setq pasted t)))
                    ((symbol-function 'rsr/agent-orchestration--consume)
                     (lambda (messages) (setq consumed messages)))
                    ((symbol-function 'rsr/agent-sessions--refresh-if-visible)
                     #'ignore))
            (should (eq 'queued (rsr/agent-orchestration-deliver id)))
            (should (equal (list message) queued))
            (should (equal (list message) consumed))
            (should-not pasted)))
      (kill-buffer buffer))))

(ert-deftest rsr/agent-orchestration-native-codex-queue-uses-durable-thread-id ()
  (let ((session (list :agent-session-id "thread-uuid"))
        (message (rsr/agent-orchestration-test--message "answer" "result"))
        invocation)
    (cl-letf (((symbol-function 'executable-find) (lambda (_) "/bin/codex"))
              ((symbol-function 'rsr/agent-orchestration--call-with-timeout)
               (lambda (program args timeout)
                 (setq invocation (list program args timeout))
                 0)))
      (should (rsr/agent-orchestration--codex-queue session (list message)))
      (should (equal (car invocation) "/bin/codex"))
      (should (equal (seq-take (cadr invocation) 4)
                     '("queue" "--thread" "thread-uuid" "--message")))
      (should (string-match-p "Subject: result" (nth 4 (cadr invocation))))
      (should (= (nth 2 invocation)
                 rsr/agent-orchestration--native-queue-timeout)))))

(defun rsr/agent-sessions-test--write-file (path contents)
  "Replace PATH with CONTENTS for a shared-file test."
  (with-temp-file path
    (insert contents)))

(ert-deftest rsr/agent-sessions-share-file-keeps-latest-two-submissions ()
  (rsr/agent-sessions-test--with-temp-db
    ;; A sent file is stored under its one canonical spelling, its true name.
    (let* ((source (file-truename (make-temp-file "agent-shared-file-" nil ".md")))
           (session (list :agent-session-id "thread-1"))
           (key '("session" "thread-1")))
      (unwind-protect
          (progn
            (rsr/agent-sessions-test--write-file source "first\n")
            (let ((first (rsr/agent-sessions--share-file session source nil)))
              (should (equal source (plist-get first :path))))
            (let ((snapshot (rsr/agent-sessions--file-snapshot-row
                             (list key) source)))
              (should-not (plist-get snapshot :previous-path))
              (should (equal "first\n"
                             (with-temp-buffer
                               (insert-file-contents
                                (plist-get snapshot :current-path))
                               (buffer-string)))))
            (rsr/agent-sessions-test--write-file source "second\n")
            (rsr/agent-sessions--share-file session source nil)
            (rsr/agent-sessions-test--write-file source "third\n")
            (rsr/agent-sessions--share-file session source nil)
            (let ((snapshot (rsr/agent-sessions--file-snapshot-row
                             (list key) source)))
              (should (equal "second\n"
                             (with-temp-buffer
                               (insert-file-contents
                                (plist-get snapshot :previous-path))
                               (buffer-string))))
              (should (equal "third\n"
                             (with-temp-buffer
                               (insert-file-contents
                                (plist-get snapshot :current-path))
                               (buffer-string)))))
            (should
             (equal '((1))
                    (sqlite-select
                     (rsr/agent-sessions--db)
                     "SELECT COUNT(*) FROM shared_file_snapshots"))))
        (delete-file source)))))

(ert-deftest rsr/agent-sessions-share-file-saves-the-file-sent ()
  "A row converted from schema 3 names its versions by the path as spelled
then, here a link.  Sending the file again saves the file sent, wherever that
link points now or if it is gone."
  (rsr/agent-sessions-test--with-temp-db
    (let* ((dir (file-truename (make-temp-file "agent-share-alias-" t)))
           (a (expand-file-name "a.md" dir))
           (b (expand-file-name "b.md" dir))
           (alias (expand-file-name "alias.md" dir))
           (session (list :agent-session-id "thread-alias"))
           (db (rsr/agent-sessions--db))
           (current (lambda ()
                      (with-temp-buffer
                        (insert-file-contents
                         (plist-get (rsr/agent-sessions--file-snapshot-row
                                     '(("session" "thread-alias")) alias)
                                    :current-path))
                        (buffer-string)))))
      (unwind-protect
          (progn
            (rsr/agent-sessions-test--write-file a "submitted\n")
            (rsr/agent-sessions-test--write-file b "not submitted\n")
            (make-symbolic-link a alias)
            (rsr/agent-sessions--share-file session a nil)
            ;; As the changeover leaves it: versions under the old spelling.
            (sqlite-execute db "UPDATE shared_file_snapshots SET path = ?" (list alias))
            (sqlite-execute db "UPDATE attachments SET snapshot_path = ?" (list alias))
            (setq rsr/agent-sessions--shared-files nil)
            (delete-file alias)
            (make-symbolic-link b alias)
            (rsr/agent-sessions-test--write-file a "submitted again\n")
            (rsr/agent-sessions--share-file session a nil)
            (should (equal "submitted again\n" (funcall current)))
            (delete-file alias)
            (rsr/agent-sessions-test--write-file a "and again\n")
            (rsr/agent-sessions--share-file session a nil)
            (should (equal "and again\n" (funcall current))))
        (delete-directory dir t)))))

(ert-deftest rsr/agent-sessions-restarted-shell-keeps-its-note-and-state ()
  "A stopped shell's note and state are kept under its owner's key; `R'
restarts it under a new owner and dashboard id, and they come with it."
  (rsr/agent-sessions-test--with-temp-db
    (let ((buf (generate-new-buffer " *restarted-shell*"))
          (rsr/agent-sessions (make-hash-table :test 'equal))
          (rsr/agent-sessions--notes nil)
          (rsr/agent-sessions--states nil)
          (rsr/agent-keel-socket "/nonexistent-keel-dir/none.sock"))
      (unwind-protect
          (progn
            (rsr/agent-sessions--note-set '(("session" "keel:own-s")) "my note")
            (rsr/agent-sessions--state-set '(("session" "keel:own-s")) "PLANNING")
            (with-current-buffer buf
              (setq-local rsr/agent-keel--id "own-s2")
              (setq-local rsr/agent-session-id "e-9"))
            (cl-letf (((symbol-function 'rsr/agent-sessions--refresh-if-visible) #'ignore))
              (rsr/agent-sessions--take-lost-place
               buf (list :owner-id "own-s" :id "old-s" :title "shell")))
            (let ((session (list :buffer buf)))
              (should (equal "my note" (cdr (rsr/agent-sessions--note-find
                                             (rsr/agent-sessions--session-note-keys session)))))
              (should (equal "PLANNING" (rsr/agent-sessions--session-state session))))
            ;; Under the new owner's key alone, which the next restart reads.
            (should (equal '(("keel:own-s2"))
                           (sqlite-select (rsr/agent-sessions--db) "SELECT key FROM notes")))
            (should (equal '(("keel:own-s2"))
                           (sqlite-select (rsr/agent-sessions--db)
                                          "SELECT key FROM session_states"))))
        (let ((kill-buffer-query-functions nil))
          (kill-buffer buf))))))

(ert-deftest rsr/agent-sessions-file-snapshots-follow-durable-session-id ()
  "The versions saved before the agent id was known stay with the file.
The row moves to the durable id and keeps pointing at them."
  (rsr/agent-sessions-test--with-temp-db
    (let ((source (file-truename (make-temp-file "agent-shared-file-")))
          (buffer (generate-new-buffer "agent-snapshot-terminal")))
      (unwind-protect
          (let ((terminal-session (list :buffer buffer)))
            (rsr/agent-sessions-test--write-file source "before id\n")
            (rsr/agent-sessions--share-file terminal-session source nil)
            (rsr/agent-sessions-test--write-file source "after id\n")
            (let* ((durable-session
                    (list :buffer buffer :agent-session-id "thread-2"))
                   (file (progn (rsr/agent-sessions--share-file durable-session source nil)
                                (car (rsr/agent-sessions--session-files durable-session)))))
              (should (equal (list file)
                             (gethash '("session" "thread-2")
                                      (rsr/agent-sessions--shared-files-table))))
              (let ((snapshot (rsr/agent-sessions--file-snapshot-row
                               (list (plist-get file :snapshot-key))
                               (plist-get file :snapshot-path))))
                (should (equal "before id\n"
                               (with-temp-buffer
                                 (insert-file-contents
                                  (plist-get snapshot :previous-path))
                                 (buffer-string))))
                (should (equal "after id\n"
                               (with-temp-buffer
                                 (insert-file-contents
                                  (plist-get snapshot :current-path))
                                 (buffer-string)))))
              (should
               (equal '((1))
                      (sqlite-select
                       (rsr/agent-sessions--db)
                       "SELECT COUNT(*) FROM shared_file_snapshots")))))
        (kill-buffer buffer)
        (delete-file source)))))

;; Through the attachments store: a sent file is an inbox row of the session.

;; Briefs piled up under a reused buffer name

(ert-deftest rsr/agent-sessions-files-stay-with-their-terminal-not-its-name ()
  "A file shared before the agent id is known belongs to that terminal only.
Two terminals that reuse one buffer name, as every child of one skill does,
must not see each other's files."
  (rsr/agent-sessions-test--with-temp-db
    (let ((source (make-temp-file "agent-brief-"))
          (first (generate-new-buffer "implement-plan-keel")))
      (unwind-protect
          (progn
            (with-current-buffer first (setq-local rsr/agent-session-id "t-1"))
            (rsr/agent-sessions--share-file (list :buffer first) source "brief")
            (kill-buffer first)
            (let ((second (generate-new-buffer "implement-plan-keel")))
              (unwind-protect
                  (progn
                    (with-current-buffer second
                      (setq-local rsr/agent-session-id "t-2"))
                    (should-not (rsr/agent-sessions--session-files
                                 (list :buffer second))))
                (kill-buffer second))))
        (when (buffer-live-p first) (kill-buffer first))
        (delete-file source)))))

(ert-deftest rsr/agent-sessions-adopt-agent-id-moves-terminal-keyed-data ()
  "Learning the agent id moves files, links, note and state onto it at once."
  (rsr/agent-sessions-test--with-temp-db
    (let ((source (file-truename (make-temp-file "agent-brief-")))
          (buffer (generate-new-buffer "implement-plan-keel"))
          (rsr/agent-sessions--notes nil)
          (rsr/agent-sessions--states nil))
      (unwind-protect
          (let ((bare (list :buffer buffer))
                (durable '("session" "uuid-1")))
            (with-current-buffer buffer (setq-local rsr/agent-session-id "t-1"))
            (rsr/agent-sessions--share-file bare source "brief")
            (rsr/agent-sessions--attach-to bare 'pr "https://example.com/pull/1" "pr" nil)
            (rsr/agent-sessions--note-set
             (rsr/agent-sessions--session-note-keys bare) "a note")
            (rsr/agent-sessions--state-set
             (rsr/agent-sessions--session-note-keys bare) "IMPLEMENTING")
            (rsr/agent-sessions--adopt-agent-id
             (list :buffer buffer :agent-session-id "uuid-1"))
            (should (equal (list source)
                           (mapcar (lambda (f) (plist-get f :path))
                                   (gethash durable
                                            (rsr/agent-sessions--shared-files-table)))))
            (should (rsr/agent-attachments--rows
                    (list (rsr/agent-attachments--owner 'session "uuid-1")) nil 'attachment))
            (should (equal "a note"
                           (gethash durable (rsr/agent-sessions--notes-table))))
            (should (equal "IMPLEMENTING"
                           (gethash durable (rsr/agent-sessions--states-table))))
            (should
             (equal 0
              (caar (sqlite-select
                    (rsr/agent-sessions--db)
                    "SELECT (SELECT COUNT(*) FROM attachments WHERE owner_key = 't-1')
                          + (SELECT COUNT(*) FROM notes WHERE key = 't-1')
                          + (SELECT COUNT(*) FROM session_states WHERE key = 't-1')
                          + (SELECT COUNT(*) FROM members WHERE key = 't-1')")))))
        (kill-buffer buffer)
        (delete-file source)))))

(ert-deftest rsr/agent-sessions-shared-links-migrate-old-key ()
  "Schema 2 made links one row per URL, keeping each one's visit.
The step runs on a schema-1 database without the changeover to 4, which is
`rsr/agent-workspace-changeover-*'s to test."
  (rsr/agent-sessions-test--with-temp-db
    (let ((db (sqlite-open rsr/agent-sessions-db-file)))
      (unwind-protect
          (progn
            (dolist (statement
                     '("CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)"
                       "INSERT INTO meta VALUES ('schema_version', '1')"
                       "CREATE TABLE shared_links (
                          owner_kind TEXT NOT NULL, owner_key TEXT NOT NULL,
                          link_kind TEXT NOT NULL, url TEXT NOT NULL, label TEXT,
                          shared_at INTEGER NOT NULL, updated_at INTEGER NOT NULL,
                          visited_at INTEGER, PRIMARY KEY (owner_kind, owner_key, link_kind))"
                       "INSERT INTO shared_links VALUES
                          ('session', 'thread-1', 'linear', 'https://linear.app/issue/EX-1',
                           'EX-1', 100, 100, 101)"
                       "CREATE TABLE order_entries (
                          kind TEXT NOT NULL, scope_repo TEXT NOT NULL DEFAULT '',
                          scope_worktree TEXT NOT NULL DEFAULT '', member TEXT NOT NULL,
                          position INTEGER NOT NULL,
                          PRIMARY KEY (kind, scope_repo, scope_worktree, member))"
                       "INSERT INTO order_entries VALUES ('links', 'thread-1', '', 'linear', 0)"
                       "CREATE TABLE folders (id INTEGER PRIMARY KEY,
                          name TEXT NOT NULL UNIQUE COLLATE NOCASE)"
                       "CREATE TABLE session_folders (agent_sid TEXT PRIMARY KEY,
                          folder_id INTEGER NOT NULL)"
                       "CREATE TABLE sessions (id INTEGER PRIMARY KEY, agent_sid TEXT, repo TEXT)"))
              (sqlite-execute db statement))
            (rsr/agent-sessions--db-migrate db)
            (should (equal "3" (rsr/agent-sessions--meta-get db "schema_version")))
            (sqlite-execute db "INSERT INTO shared_links VALUES
              ('session', 'thread-1', 'linear', 'https://linear.app/issue/EX-2',
               'EX-2', 200, 200, NULL)")
            (should (equal '((2))
                           (sqlite-select db "SELECT COUNT(*) FROM shared_links")))
            (should (equal '((101))
                           (sqlite-select db "SELECT visited_at FROM shared_links
                             WHERE url = 'https://linear.app/issue/EX-1'")))
            ;; The manual order named the kind; it names the URL now.
            (should (equal '(("https://linear.app/issue/EX-1"))
                           (sqlite-select db "SELECT member FROM order_entries"))))
        (sqlite-close db)))))

(ert-deftest rsr/agent-sessions-reap-spares-live-emacs ()
  (rsr/agent-sessions-test--with-temp-db
    (let ((db (rsr/agent-sessions--db))
          (live (format "%d-1" (emacs-pid)))
          ;; Above any pid the kernel hands out, so never a running process.
          (dead "999999999-1"))
      (dolist (sid (list live dead))
        (sqlite-execute db "INSERT INTO sessions (emacs_sid, worktree, opened_at)
                            VALUES (?, '/tmp', 100)"
                        (list sid)))
      (rsr/agent-sessions--meta-set db "last_seen" 200)
      ;; What a second Emacs opening the file does: the live one's row must
      ;; stay open, and only the dead one's is closed as a crash.
      (rsr/agent-sessions--db-reap db)
      (should (equal '((nil nil))
                     (sqlite-select db "SELECT closed_at, close_reason
                                          FROM sessions WHERE emacs_sid = ?"
                                    (list live))))
      (should (equal '((200 "crash"))
                     (sqlite-select db "SELECT closed_at, close_reason
                                          FROM sessions WHERE emacs_sid = ?"
                                    (list dead)))))))

(ert-deftest rsr/agent-sessions-share-link-validates-kind-and-url ()
  (let ((session (list :agent-session-id "thread-1"))
        refreshed)
    (cl-letf (((symbol-function 'rsr/agent-sessions--session-for-id)
               (lambda (_) session))
              ((symbol-function 'rsr/agent-sessions--refresh-if-visible)
               (lambda () (setq refreshed t))))
      (should (string-prefix-p
               "Unknown link kind"
               (rsr/agent-sessions-share-link
                "terminal" "ticket" "https://example.com/1")))
      (should (string-prefix-p
               "Invalid link URL"
               (rsr/agent-sessions-share-link
                "terminal" "linear" "file:///tmp/issue")))
      (should-not refreshed))))

(ert-deftest rsr/agent-sessions-linear-issue-id-reads-url ()
  (should (equal "EX-5" (rsr/agent-sessions--linear-issue-id
                         "https://linear.app/example-team/issue/EX-5")))
  (should (equal "EX-5" (rsr/agent-sessions--linear-issue-id
                         "https://linear.app/issue/ex-5/some-title")))
  (should-not (rsr/agent-sessions--linear-issue-id
               "https://linear.app/example-team/project/foo")))

(defmacro rsr/agent-sessions-test--with-linear-org (&rest body)
  "Run BODY with `rsr/agent-sessions-linear-org-file' holding EX-5 and EX-7."
  (declare (indent 0))
  `(let* ((dir (make-temp-file "agent-linear" t))
          (rsr/agent-sessions-linear-org-file
           (expand-file-name "linear.org" dir)))
     (unwind-protect
         (progn
           (with-temp-file rsr/agent-sessions-linear-org-file
             (insert "#+title: Linear\n"
                     ;; linear-emacs's multi-line DESCRIPTION breaks the
                     ;; drawer for Org's property parser.
                     "* TODO First\n:PROPERTIES:\n:DESCRIPTION: |\n  line one\n"
                     "  line two\n:ID-LINEAR: EX-5\n:END:\n"
                     "* TODO Second\n:PROPERTIES:\n:ID-LINEAR: EX-7\n:END:\nbody\n"))
           ,@body)
       (let ((buf (find-buffer-visiting rsr/agent-sessions-linear-org-file)))
         (when buf (kill-buffer buf)))
       (delete-directory dir t))))

(ert-deftest rsr/agent-sessions-linear-heading-finds-issue-by-id ()
  (rsr/agent-sessions-test--with-linear-org
    (let ((marker (rsr/agent-sessions--linear-heading
                   "https://linear.app/example-team/issue/EX-7")))
      (should marker)
      (with-current-buffer (marker-buffer marker)
        (goto-char marker)
        (should (equal "Second" (org-get-heading t t t t)))))
    (let ((marker (rsr/agent-sessions--linear-heading
                   "https://linear.app/example-team/issue/EX-5")))
      (should marker)
      (with-current-buffer (marker-buffer marker)
        (goto-char marker)
        (should (equal "First" (org-get-heading t t t t)))))
    (should-not (rsr/agent-sessions--linear-heading
                 "https://linear.app/example-team/issue/EX-9")))
  (let ((rsr/agent-sessions-linear-org-file "/nonexistent/linear.org"))
    (should-not (rsr/agent-sessions--linear-heading
                 "https://linear.app/example-team/issue/EX-5"))))

(ert-deftest rsr/agent-sessions-share-state-sets-and-clears ()
  (let ((session (list :agent-session-id "thread-1"))
        writes refreshes)
    (cl-letf (((symbol-function 'rsr/agent-sessions--session-for-id)
               (lambda (_) session))
              ((symbol-function 'rsr/agent-sessions--state-set)
               (lambda (keys state) (push (list keys state) writes)))
              ((symbol-function 'rsr/agent-sessions--refresh-if-visible)
               (lambda () (setq refreshes (1+ (or refreshes 0))))))
      (should (equal "State: PLAN-REVIEW"
                     (rsr/agent-sessions-share-state "terminal" "PLAN-REVIEW")))
      (should (equal "State cleared"
                     (rsr/agent-sessions-share-state "terminal" "")))
      (should (equal (nreverse writes)
                     (list (list (rsr/agent-sessions--session-note-keys session)
                                 "PLAN-REVIEW")
                           (list (rsr/agent-sessions--session-note-keys session)
                                 nil))))
      (should (= refreshes 2)))))

(ert-deftest rsr/agent-sessions-share-state-refuses-unknown-state ()
  (let ((session (list :agent-session-id "thread-1"))
        written)
    (cl-letf (((symbol-function 'rsr/agent-sessions--session-for-id)
               (lambda (_) session))
              ((symbol-function 'rsr/agent-sessions--state-set)
               (lambda (&rest _) (setq written t)))
              ((symbol-function 'rsr/agent-sessions--refresh-if-visible)
               #'ignore))
      (let ((reply (rsr/agent-sessions-share-state "terminal" "MERGED")))
        (should (string-prefix-p "Unknown state `MERGED'" reply))
        (should (string-match-p "PLAN-REVIEW" reply)))
      (should-not written))))

(ert-deftest rsr/agent-sessions-share-state-without-session ()
  (cl-letf (((symbol-function 'rsr/agent-sessions--session-for-share)
             (lambda (&rest _) nil)))
    (should (string-prefix-p
             "No Emacs terminal registered"
             (rsr/agent-sessions-share-state "terminal" "DONE")))
    (should (string-prefix-p
             "No Emacs agent session registered for agent id thread-1"
             (rsr/agent-sessions-share-state "terminal" "DONE" "thread-1")))))

(ert-deftest rsr/agent-sessions-states-cycle-in-workflow-order ()
  (let ((seen nil) (state nil))
    (dotimes (_ (1+ (length rsr/agent-sessions-states)))
      (setq state (rsr/agent-sessions--next-state state))
      (push state seen))
    (should (equal (nreverse seen)
                   '("TODO" "PLANNING" "PLAN-REVIEW" "IMPLEMENTING"
                     "IMPL-REVIEW" "PR-OPEN" "AUTOFIX" "REVIEW" "DONE"
                     "BLOCKED" "LEARN" nil)))))

(ert-deftest rsr/agent-sessions--pi-session-start-is-not-running ()
  ;; Pi fires session_start when its TUI opens at an idle prompt, so a fresh
  ;; session must land on `stopped', not fall through to the `running' default
  ;; in `rsr/agent-hook-notify' — that is the frozen-running-at-nothing bug.
  (should (eq 'stopped (rsr/agent-session--status-for "pi" "SessionStart")))
  (should (eq 'stopped (rsr/agent-session--status-for "claude" "SessionStart")))
  ;; Codex fires its SessionStart lazily on the first prompt, the same instant
  ;; as UserPromptSubmit — an unordered SessionStart must be able to clobber
  ;; `running', so Codex gets no mapping at all.
  (should (null (rsr/agent-session--status-for "codex" "SessionStart"))))

(ert-deftest rsr/agent-sessions--reconcile-status-demotes-only-provably-idle ()
  (let* ((buffer (generate-new-buffer " *pi-reconcile-test*"))
         (session (list :status 'running :agent-type "pi" :buffer buffer))
         (groups nil))
    (unwind-protect
        (cl-letf (((symbol-function 'rsr/agent-sessions--foreground-groups)
                   (lambda (_) groups)))
          ;; The shell's own group in front: pi cannot be mid-turn — the
          ;; killed-mid-turn freeze must read as stopped.
          (setq groups '(100 . 100))
          (let ((row (rsr/agent-sessions--row-session session buffer)))
            (should (eq 'stopped (plist-get row :status)))
            ;; Display-time only: the registry plist must survive untouched.
            (should (eq 'running (plist-get session :status))))
          ;; pi idling at its own prompt still holds the foreground with its
          ;; TUI — no demotion; the SessionStart mapping covers that case.
          (setq groups '(200 . 100))
          (should (eq 'running
                      (plist-get (rsr/agent-sessions--row-session session buffer)
                                 :status))))
      (kill-buffer buffer))))

(ert-deftest rsr/agent-sessions--reconcile-status-needs-tpgid-to-demote ()
  ;; On a platform whose process-attributes omits tpgid, nothing says the
  ;; shell is in front — running must survive untouched.
  (let* ((buffer (generate-new-buffer " *pi-reconcile-tpgid-test*"))
         (session (list :status 'running :agent-type "pi" :buffer buffer)))
    (unwind-protect
        (dolist (groups '(nil (0 . 100) (-1 . 100) (100 . nil)))
          (cl-letf (((symbol-function 'rsr/agent-sessions--foreground-groups)
                     (lambda (_) groups)))
            (should (eq 'running
                        (plist-get (rsr/agent-sessions--row-session session buffer)
                                   :status)))))
      (kill-buffer buffer))))

(ert-deftest rsr/agent-sessions-foreground-job-ignores-the-name ()
  "A job whose command line cannot be read still holds the terminal."
  (with-temp-buffer
    (setq-local rsr/agent-keel--pid 8100001)
    (cl-letf (((symbol-function 'process-attributes)
               (lambda (pid)
                 (when (eql pid 8100001) '((pgrp . 8100001) (tpgid . 8100002))))))
      (should-not (rsr/agent-sessions--foreground-command (current-buffer)))
      (should (eql 8100002 (rsr/agent-sessions--foreground-job (current-buffer))))
      (should-not (rsr/agent-sessions--shell-in-front-p (current-buffer))))
    (cl-letf (((symbol-function 'process-attributes)
               (lambda (pid)
                 (when (eql pid 8100001) '((pgrp . 8100001) (tpgid . 8100001))))))
      (should (eq 'shell (rsr/agent-sessions--foreground-job (current-buffer))))
      (should (rsr/agent-sessions--shell-in-front-p (current-buffer))))))

(ert-deftest rsr/agent-sessions-row-session-unread-mark ()
  "The `u' mark makes a row needs-attention on a copy; an error outranks it."
  (let ((buffer (generate-new-buffer " *row-session-mark*")))
    (unwind-protect
        (cl-letf (((symbol-function 'rsr/agent-sessions--foreground-groups) #'ignore))
          (with-current-buffer buffer
            (setq-local rsr/agent-session--marked-unread t))
          (let ((stopped (list :status 'stopped :buffer buffer))
                (failed (list :status 'error :buffer buffer)))
            (should (eq 'needs-attention
                        (plist-get (rsr/agent-sessions--row-session stopped buffer)
                                   :status)))
            (should (eq 'stopped (plist-get stopped :status)))
            (should (eq 'error
                        (plist-get (rsr/agent-sessions--row-session failed buffer)
                                   :status)))))
      (kill-buffer buffer))))

(ert-deftest rsr/agent-sessions-never-saved-claude-session-is-detected ()
  "A Claude session with no transcript cannot be resumed; one with one can."
  (let* ((dir (make-temp-file "claude-config-" t))
         (process-environment (cons (format "CLAUDE_CONFIG_DIR=%s" dir)
                                    process-environment)))
    (unwind-protect
        (progn
          (make-directory (expand-file-name "projects/-some-repo" dir) t)
          (write-region "" nil (expand-file-name "projects/-some-repo/used.jsonl" dir))
          (should (rsr/agent-sessions--never-saved-p
                   '(:agent-type "claude" :agent-sid "unused")))
          (should-not (rsr/agent-sessions--never-saved-p
                       '(:agent-type "claude" :agent-sid "used")))
          ;; Codex reports its id only once its rollout exists, so it is
          ;; left alone.
          (should-not (rsr/agent-sessions--never-saved-p
                       '(:agent-type "codex" :agent-sid "unused"))))
      (delete-directory dir t))))

(ert-deftest rsr/agent-sessions-never-saved-pi-session-is-detected ()
  "A pi session with no session file is never-used, but only when pi's
sessions directory exists to say so."
  (let* ((dir (make-temp-file "pi-agent-" t))
         (process-environment (cons (format "PI_CODING_AGENT_DIR=%s" dir)
                                    process-environment)))
    (unwind-protect
        (progn
          (should-not (rsr/agent-sessions--never-saved-p
                       '(:agent-type "pi" :agent-sid "unused")))
          (make-directory (expand-file-name "sessions/--some-repo--" dir) t)
          (write-region "" nil (expand-file-name
                                "sessions/--some-repo--/2026-10-29T00-00-00-000Z_used.jsonl"
                                dir))
          (should (rsr/agent-sessions--never-saved-p
                   '(:agent-type "pi" :agent-sid "unused")))
          (should-not (rsr/agent-sessions--never-saved-p
                       '(:agent-type "pi" :agent-sid "used"))))
      (delete-directory dir t))))

(defmacro rsr/agent-sessions-test--with-restore-log (rows &rest body)
  "Run BODY against a temp database whose session log holds closed ROWS.
Each row is (AGENT-SID TYPE LABEL TITLE REPO CLOSED-AT)."
  (declare (indent 1) (debug t))
  `(rsr/agent-sessions-test--with-temp-db
     (let ((rsr/agent-sessions--states nil)
           (rsr/agent-sessions--notes nil)
           (rsr/agent-sessions--registered-folders nil))
       (pcase-dolist (`(,sid ,type ,label ,title ,repo ,closed) ,rows)
         (sqlite-execute
          (rsr/agent-sessions--db)
          "INSERT INTO sessions (emacs_sid, agent_type, agent_sid, worktree, repo,
                                 label, title, opened_at, closed_at, close_reason)
           VALUES ('1-1', ?, ?, '/tmp', ?, ?, ?, 0, ?, 'agent-exit')"
          (list type sid repo label title closed)))
       (cl-letf (((symbol-function 'rsr/agent-sessions--never-saved-p)
                  (lambda (row) (equal (plist-get row :agent-sid) "unused-0"))))
         ,@body))))

(ert-deftest rsr/agent-sessions-title-edit-reaches-the-log-at-once ()
  "`t' writes the new title to the log row without waiting for a hook."
  (rsr/agent-sessions-test--with-temp-db
    (let ((buf (generate-new-buffer " *title-log-test*")))
      (unwind-protect
          (cl-letf (((symbol-function 'rsr/agent-sessions--buffer-repo-info)
                     (lambda (_) (list :worktree "repo" :worktree-path "/tmp/")))
                    ((symbol-function 'rsr/agent-sessions--session-at-point)
                     (lambda () (list :buffer buf)))
                    ((symbol-function 'read-string) (lambda (&rest _) "My name"))
                    ((symbol-function 'rsr/agent-sessions--refresh) #'ignore))
            (with-current-buffer buf
              (setq-local rsr/agent-session-id "1-1")
              (setq-local rsr/agent-session-title "✳ Claude Code"))
            (rsr/agent-sessions--log-update buf "claude" "sid-1")
            (rsr/agent-sessions-edit-title)
            (should (equal (caar (sqlite-select (rsr/agent-sessions--db)
                                                "SELECT title FROM sessions"))
                           "My name")))
        (kill-buffer buf)))))

(ert-deftest rsr/agent-sessions-restore-lines-tell-sessions-apart ()
  "Same label and title still give two picker lines, each showing its state."
  (rsr/agent-sessions-test--with-restore-log
      '(("aaaaaaaa-1" "claude" "study" "plan-implementation" "/r/study/" 20)
        ("bbbbbbbb-2" "claude" "study" "plan-implementation" "/r/study/" 10))
    (rsr/agent-sessions--state-set '(("session" "bbbbbbbb-2")) "PLAN-REVIEW")
    (let* ((rows (rsr/agent-sessions--log-rows "closed_at IS NOT NULL"))
           (lines (mapcar #'rsr/agent-sessions--log-describe rows)))
      (should (equal (mapcar (lambda (r) (plist-get r :agent-sid)) rows)
                     '("aaaaaaaa-1" "bbbbbbbb-2")))
      (should (= 2 (length (seq-uniq lines))))
      (should (string-match-p "aaaaaaaa" (nth 0 lines)))
      (should (string-match-p "PLAN-REVIEW +plan-implementation +bbbbbbbb"
                              (nth 1 lines))))))

(ert-deftest rsr/agent-sessions-restore-details-show-folders-and-note ()
  "The annotation names the Plans and code folders in their faces, and the note."
  (rsr/agent-sessions-test--with-restore-log
      '(("s1" "claude" "repo" "title" "/r/repo/" 10))
    (let ((session (list :agent-session-id "s1")))
      (rsr/agent-sessions--attach-to session 'plan "file:/p/Plans/my-task/" nil 'attachment)
      (rsr/agent-sessions--attach-to session 'file "file:/c/repo-a/" nil 'attachment)
      (rsr/agent-sessions--attach-to session 'file "file:/c/repo-b/" nil 'attachment)
      (rsr/agent-sessions--note-set '(("session" "s1")) "first line\nsecond"))
    (let ((details (rsr/agent-sessions--log-details
                    (car (rsr/agent-sessions--log-rows "closed_at IS NOT NULL")))))
      (should (equal (substring-no-properties details)
                     "plans:my-task  code:repo-a,repo-b  first line"))
      (should (eq (get-text-property 0 'face details)
                  'rsr/agent-session-restore-plans))
      (should (eq (get-text-property (string-search "code:" details) 'face details)
                  'rsr/agent-session-restore-code)))
    (should (equal (rsr/agent-sessions--log-details
                    (list :agent-sid "nothing-attached"))
                   ""))))

(ert-deftest rsr/agent-sessions-restore-dims-never-used-and-filters-by-repo ()
  "Never-used rows are dimmed but listed; the filter key narrows to one repo
and pressing it again widens back to every repo."
  (rsr/agent-sessions-test--with-restore-log
      '(("used-1" "claude" "alpha" "a" "/r/alpha/" 30)
        ("unused-0" "claude" "alpha" nil "/r/alpha/" 20)
        ("used-2" "claude" "beta (wt)" "b" "/r/beta/" 10))
    (let ((rows (rsr/agent-sessions--log-rows "closed_at IS NOT NULL")))
      (should (eq 'shadow (get-text-property
                           0 'face (rsr/agent-sessions--restore-candidate
                                    (nth 1 rows)))))
      (should-not (eq 'shadow (get-text-property
                               0 'face (rsr/agent-sessions--restore-candidate
                                        (nth 0 rows))))))
    (let ((answers (list 'filter "beta" 'filter 'filter "alpha" "used-1"))
          seen restored)
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (prompt collection &rest _)
                   (let ((answer (pop answers)))
                     (if (eq answer 'filter)
                         (progn (setq rsr/agent-sessions--restore-filter-requested t) "")
                       (if (functionp collection)
                           (progn
                             (push (cons prompt (all-completions "" collection)) seen)
                             (seq-find (lambda (c) (string-match-p answer c))
                                       (all-completions "" collection)))
                         answer)))))
                ((symbol-function 'rsr/agent-sessions--restore-row)
                 (lambda (row) (setq restored row))))
        (rsr/agent-sessions-restore))
      (should (equal (plist-get restored :agent-sid) "used-1"))
      ;; The last picker shown was filtered to alpha: both alpha rows, no beta.
      (let ((last (car seen)))
        (should (string-match-p "in alpha" (car last)))
        (should (= 2 (length (cdr last))))))))

(ert-deftest rsr/agent-sessions-switch-project-prompt-works-on-this-emacs ()
  "RET on a heading builds the project menu prompt without a void function.
Emacs 29 names the prompt builder `project--keymap-prompt'; 30 renamed it
`project--menu-prompt'."
  (let (prompt)
    (cl-letf (((symbol-function 'read-key-sequence)
               (lambda (p &rest _) (setq prompt p) "\C-g")))
      (should (eq (rsr/agent-sessions--switch-project-read-command) #'ignore)))
    (should (string-prefix-p "Choose: " prompt))))

(ert-deftest rsr/agent-sessions-dress-keeps-part-faces ()
  "A part's own face wins over the line face; a highlight's color wins over it."
  (let ((line (concat "a" (propertize "b" 'font-lock-face 'part))))
    (let ((plain (rsr/agent-sessions--dress line 'default)))
      (should (eq (get-text-property 0 'font-lock-face plain) 'default))
      (should (equal (get-text-property 1 'font-lock-face plain) '(part default))))
    (let ((hot (rsr/agent-sessions--dress line 'rsr/agent-session-needs-attention)))
      (should (equal (get-text-property 1 'font-lock-face hot)
                     '(rsr/agent-session-needs-attention part))))
    (should-not (get-text-property 1 'font-lock-face "b"))))

(ert-deftest rsr/agent-sessions-icon-off-or-unknown ()
  (let ((rsr/agent-sessions-icons nil))
    (should (equal (rsr/agent-sessions--icon 'workspace) "")))
  (let ((rsr/agent-sessions-icons t))
    (when (require 'nerd-icons nil t)
      ;; An agent the table does not list falls back to the generic agent icon.
      (should (equal (rsr/agent-sessions--icon "someagent")
                     (rsr/agent-sessions--icon 'agent)))
      (should (plist-get (car (get-text-property 0 'font-lock-face
                                                 (rsr/agent-sessions--icon 'workspace)))
                         :family)))))

;;; The dashboard's order, from data

(defmacro rsr/agent-sessions-test--with-ordered-dashboard (&rest body)
  "Run BODY over two workspaces whose terminals have every ordering input.
Binds `dashboard' (a rendered full dashboard in its own buffer, not shown),
`ids' (the session ids in creation order, newest first in the buffer
creation) and `entries'.  Workspace 1 has an older and a newer terminal, a
folder holding one, and a terminal branched from the older; workspace 2 has
one."
  (declare (indent 0) (debug t))
  `(rsr/agent-sessions-test--with-temp-db
     (let* ((root1 (make-temp-file "order-repo1-" t))
            (root2 (make-temp-file "order-repo2-" t))
            (dashboard (generate-new-buffer " *order-dashboard*"))
            (rsr/agent-sessions-buffer-name (buffer-name dashboard))
            (rsr/agent-sessions-icons nil)
            (rsr/agent-sessions--states nil)
            (rsr/agent-sessions--notes nil)
            (bufs nil)
            (make (lambda (id root created &optional parent)
                    (let ((buf (generate-new-buffer (format " *order-%s*" id))))
                      (with-current-buffer buf
                        (setq-local rsr/agent-session--created-at created))
                      (push buf bufs)
                      (list :id id :title id
                            :session (list :buffer buf :agent-session-id id
                                           :agent-type "claude" :status 'stopped
                                           :repo "repo" :repo-root root
                                           :worktree "repo" :worktree-name "repo"
                                           :branch "main" :worktree-path root
                                           :branched-from (and parent (cons parent "p")))))))
            (entries nil))
       (unwind-protect
           (progn
             (setq entries
                   (list (funcall make "w1-new" root1 '(2 0 0 0))
                         (funcall make "w1-old" root1 '(1 0 0 0))
                         (funcall make "w1-fold" root1 '(3 0 0 0))
                         (funcall make "w1-child" root1 '(4 0 0 0) "w1-old")
                         (funcall make "w2-one" root2 '(5 0 0 0))))
             (let* ((ws1 (rsr/agent-workspace--for-home root1))
                    (ws2 (rsr/agent-workspace--for-home root2))
                    (folder (rsr/agent-sessions--folder-create "F" ws1)))
               (dolist (id '("w1-new" "w1-old" "w1-fold" "w1-child"))
                 (rsr/agent-workspace--member-set id ws1))
               (rsr/agent-workspace--member-set "w2-one" ws2)
               (rsr/agent-sessions--folder-set
                (plist-get (nth 2 entries) :session) (plist-get folder :id)))
             (with-current-buffer dashboard (rsr/agent-sessions-mode))
             (cl-letf (((symbol-function 'rsr/agent-sessions--live-entries)
                        (lambda () (copy-sequence entries))))
               ,@body))
         (mapc #'kill-buffer (cons dashboard bufs))
         (delete-directory root1 t)
         (delete-directory root2 t)))))

(defun rsr/agent-sessions-test--rendered-ids (dashboard)
  "The session ids of DASHBOARD's rows, drawn again, in buffer order."
  (with-current-buffer dashboard
    (rsr/agent-sessions--refresh)
    (mapcar #'cdr (rsr/agent-sessions--row-locations))))

(ert-deftest rsr/agent-sessions-display-order-equals-the-rendered-rows ()
  "The order read from data is the order the dashboard draws, in each rule."
  (rsr/agent-sessions-test--with-ordered-dashboard
    (let ((order (lambda () (mapcar (lambda (e) (plist-get e :id))
                                    (rsr/agent-sessions--display-order)))))
      ;; Creation time, a branch under its parent, the folder after the
      ;; folderless rows.
      (should (equal (funcall order) (rsr/agent-sessions-test--rendered-ids dashboard)))
      (should (equal (funcall order)
                     '("w2-one" "w1-old" "w1-child" "w1-new" "w1-fold")))
      ;; A manual order in the workspace's own rows.
      (let ((ws1 (rsr/agent-workspace--for-home root1)))
        (puthash (rsr/agent-sessions--sessions-scope (format "%s" ws1) "")
                 (list (buffer-name (plist-get (plist-get (nth 0 entries) :session) :buffer))
                       (buffer-name (plist-get (plist-get (nth 1 entries) :session) :buffer)))
                 (rsr/agent-sessions--order-table)))
      (should (equal (funcall order) '("w2-one" "w1-new" "w1-old" "w1-child" "w1-fold")))
      (should (equal (funcall order) (rsr/agent-sessions-test--rendered-ids dashboard)))
      ;; A manual order of the workspaces.
      (puthash rsr/agent-sessions--workspaces-scope
               (list (rsr/agent-sessions--workspace-key
                      (rsr/agent-workspace--get (rsr/agent-workspace--for-home root1))))
               (rsr/agent-sessions--order-table))
      (should (equal (funcall order) '("w1-new" "w1-old" "w1-child" "w1-fold" "w2-one")))
      (should (equal (funcall order) (rsr/agent-sessions-test--rendered-ids dashboard))))))

(ert-deftest rsr/agent-sessions-display-order-needs-no-dashboard-buffer ()
  "With no dashboard buffer at all the order still comes out."
  (rsr/agent-sessions-test--with-ordered-dashboard
    (kill-buffer dashboard)
    (should (equal (mapcar (lambda (e) (plist-get e :id))
                           (rsr/agent-sessions--display-order))
                   '("w2-one" "w1-old" "w1-child" "w1-new" "w1-fold")))))

;;; Hidden dashboards are not drawn

(defmacro rsr/agent-sessions-test--with-two-dashboards (&rest body)
  "Run BODY with the full dashboard `dashboard' shown and `working' hidden.
Both are drawn once.  `draws' collects the name of every buffer drawn after
that, newest first; `other' is a scratch buffer to switch windows to."
  (declare (indent 0) (debug t))
  `(rsr/agent-sessions-test--with-ordered-dashboard
     (let* ((working (generate-new-buffer " *order-working*"))
            (other (generate-new-buffer " *order-other*"))
            (rsr/agent-sessions-working-view-buffer-name (buffer-name working))
            (draws nil)
            (real (symbol-function 'rsr/agent-sessions--refresh)))
       (unwind-protect
           (save-window-excursion
             (delete-other-windows)
             (with-current-buffer working
               (rsr/agent-sessions-mode)
               (setq rsr/agent-sessions--view-filter 'working))
             (switch-to-buffer dashboard)
             (dolist (buf (list dashboard working))
               (with-current-buffer buf (funcall real)))
             (cl-letf (((symbol-function 'rsr/agent-sessions--refresh)
                        (lambda () (push (buffer-name) draws) (funcall real))))
               ,@body))
         (kill-buffer working)
         (kill-buffer other)))))

(ert-deftest rsr/agent-sessions-hidden-dashboard-is-marked-dirty-not-drawn ()
  "A redraw reaches the shown dashboard; the hidden one waits, marked dirty."
  (rsr/agent-sessions-test--with-two-dashboards
    (rsr/agent-sessions--refresh-if-visible)
    (should (equal draws (list (buffer-name dashboard))))
    (should-not (buffer-local-value 'rsr/agent-sessions--dirty dashboard))
    (should (buffer-local-value 'rsr/agent-sessions--dirty working))
    ;; Again: the visible one is drawn every time, the hidden one not at all.
    (setq draws nil)
    (rsr/agent-sessions--refresh-if-visible)
    (rsr/agent-sessions--refresh-if-visible)
    (should (equal draws (list (buffer-name dashboard) (buffer-name dashboard))))
    ;; With both shown, both are drawn and neither is dirty.
    (set-window-buffer (split-window-right) working)
    (setq draws nil)
    (rsr/agent-sessions--refresh-if-visible)
    (should (equal (sort draws #'string<)
                   (sort (list (buffer-name dashboard) (buffer-name working)) #'string<)))
    (should-not (buffer-local-value 'rsr/agent-sessions--dirty working))))

(ert-deftest rsr/agent-sessions-refresh-all-leaves-the-hidden-one-dirty ()
  "A command ending in `--refresh-all' draws its buffer and queues the hidden one."
  (rsr/agent-sessions-test--with-two-dashboards
    (with-current-buffer dashboard (rsr/agent-sessions--refresh-all))
    (should (equal draws (list (buffer-name dashboard))))
    (should (buffer-local-value 'rsr/agent-sessions--dirty working))
    ;; Showing it draws it first, once.
    (setq draws nil)
    (set-window-buffer (selected-window) working)
    (rsr/agent-sessions--redraw-dirty)
    (should (equal draws (list (buffer-name working))))
    (rsr/agent-sessions--redraw-dirty)
    (should (= 1 (length draws)))))

(ert-deftest rsr/agent-sessions-dirty-dashboard-is-drawn-once-when-shown ()
  "However a dirty dashboard comes into a window, it is drawn once, then left."
  (dolist (path '(set-window-buffer switch-to-buffer winner restore-configuration
                  open-buffer toggle-view))
    (rsr/agent-sessions-test--with-two-dashboards
      (let ((rsr/agent-sessions-display-side nil)
            (wc nil))
        (cl-letf (((symbol-function 'pop-to-buffer)
                   (lambda (buf &rest _) (set-window-buffer (selected-window) buf)))
                  ((symbol-function 'display-buffer-in-side-window) #'ignore))
          (rsr/agent-sessions--refresh-if-visible)
          (should (buffer-local-value 'rsr/agent-sessions--dirty working))
          (setq draws nil)
          (pcase path
            ('set-window-buffer (set-window-buffer (selected-window) working))
            ('switch-to-buffer (switch-to-buffer working))
            ('winner
             ;; The window held `working' before it was hidden; undo goes back.
             (set-window-buffer (selected-window) working)
             (setq wc (current-window-configuration))
             (set-window-buffer (selected-window) dashboard)
             (rsr/agent-sessions--refresh-if-visible)
             (setq draws nil)
             (set-window-configuration wc))
            ('restore-configuration
             (set-window-buffer (split-window-right) working)
             (setq wc (current-window-configuration))
             (delete-other-windows)
             (rsr/agent-sessions--refresh-if-visible)
             (setq draws nil)
             (set-window-configuration wc))
            ('open-buffer
             (rsr/agent-sessions--open-buffer (buffer-name working) 'working))
            ('toggle-view
             (with-current-buffer dashboard (rsr/agent-sessions-toggle-dashboard-view))))
          ;; What the hooks do at the next redisplay, run twice to show it is once.
          (rsr/agent-sessions--redraw-dirty)
          (rsr/agent-sessions--redraw-dirty)
          (should (equal (list path draws)
                         (list path (list (buffer-name working)))))
          (should-not (buffer-local-value 'rsr/agent-sessions--dirty working)))))))

(ert-deftest rsr/agent-sessions-dirty-redraw-is-hooked-to-window-changes ()
  "The redraw of a dirty dashboard is on both window hooks, and costs nothing clean."
  ;; Installed when agent-sessions.el loads, so a reload gets them too.
  (dolist (hook '(window-buffer-change-functions window-configuration-change-hook))
    (should (memq #'rsr/agent-sessions--redraw-dirty (symbol-value hook))))
  (rsr/agent-sessions-test--with-two-dashboards
    (setq draws nil)
    (rsr/agent-sessions--redraw-dirty)
    (set-window-buffer (selected-window) working)
    (rsr/agent-sessions--redraw-dirty)
    (should-not draws)))

(ert-deftest rsr/agent-sessions-redraw-dirty-reports-errors-under-debug ()
  "A failing redraw from the redisplay hook is reported even with `debug-on-error'."
  (rsr/agent-sessions-test--with-two-dashboards
    (rsr/agent-sessions--refresh-if-visible)
    (rsr/agent-sessions--refresh-if-visible)
    (with-current-buffer working (setq rsr/agent-sessions--dirty t))
    (set-window-buffer (selected-window) working)
    (let ((debug-on-error t) (messages nil))
      (cl-letf (((symbol-function 'rsr/agent-sessions--refresh)
                 (lambda (&rest _) (error "database is locked")))
                ((symbol-function 'message)
                 (lambda (&rest args) (push (apply #'format args) messages))))
        (rsr/agent-sessions--redraw-dirty))
      (should (seq-some (lambda (m) (string-match-p "database is locked" m)) messages)))))

(ert-deftest rsr/agent-sessions-row-readers-are-right-while-hidden ()
  "Readers of the rendered rows redraw a stale hidden buffer before reading."
  (rsr/agent-sessions-test--with-two-dashboards
    (rsr/agent-sessions--refresh-if-visible)
    ;; New data arrives while `working' is hidden and dirty.
    (let ((added (list :id "w2-late" :title "w2-late"
                       :session (list :buffer (car (last (buffer-list)))
                                      :agent-session-id "w2-late" :agent-type "claude"
                                      :status 'running :repo "repo"
                                      :repo-root root2 :worktree "repo"
                                      :worktree-name "repo" :branch "main"
                                      :worktree-path root2))))
      (push added entries)
      (rsr/agent-workspace--member-set "w2-late" (rsr/agent-workspace--for-home root2))
      (rsr/agent-workspace--working-view-set (rsr/agent-workspace--for-home root2) t)
      (rsr/agent-sessions--refresh-if-visible)
      (should (buffer-local-value 'rsr/agent-sessions--dirty working))
      ;; `goto-session-id' (keel and `emacs-agent' acceptance helpers use it).
      (with-current-buffer working
        (should (rsr/agent-sessions--goto-session-id "w2-late"))
        (should-not rsr/agent-sessions--dirty)
        (should (eq 'running (cdr (assq (line-beginning-position)
                                        (rsr/agent-sessions--rows))))))
      ;; `N' / `P': the rows are those of a fresh draw.
      (push added entries)
      (setq entries (delete-dups entries))
      (rsr/agent-sessions--refresh-if-visible)
      (should (buffer-local-value 'rsr/agent-sessions--dirty working))
      (with-current-buffer working
        (goto-char (point-min))
        (rsr/agent-sessions-next)
        (should-not rsr/agent-sessions--dirty)
        (should (assq (line-beginning-position) (rsr/agent-sessions--rows)))))))

(ert-deftest rsr/agent-sessions-goto-terminal-row-waits-for-a-hidden-dashboard ()
  "`+' leaves point on the new row of a shown dashboard now, of a hidden one on its draw."
  (rsr/agent-sessions-test--with-two-dashboards
    (let ((late (generate-new-buffer " *order-late*")))
      (unwind-protect
          (progn
            (with-current-buffer late (setq-local rsr/agent-session-id "w1-late"))
            (push (list :id "w1-late" :title "w1-late"
                        :session (list :buffer late :agent-session-id "w1-late"
                                       :agent-type "claude" :status 'stopped
                                       :repo "repo" :repo-root root1 :worktree "repo"
                                       :worktree-name "repo" :branch "main"
                                       :worktree-path root1))
                  entries)
            (rsr/agent-workspace--member-set "w1-late" (rsr/agent-workspace--for-home root1))
            (rsr/agent-workspace--working-view-set (rsr/agent-workspace--for-home root1) t)
            (rsr/agent-sessions--refresh-if-visible)
            (setq draws nil)
            (rsr/agent-sessions--goto-terminal-row late)
            (should-not draws)
            (with-current-buffer dashboard
              (should (equal "w1-late"
                             (cdr (seq-find (lambda (r) (= (car r) (point)))
                                            (rsr/agent-sessions--row-locations))))))
            (should (equal "w1-late" (buffer-local-value 'rsr/agent-sessions--pending-goto working)))
            (set-window-buffer (selected-window) working)
            (rsr/agent-sessions--redraw-dirty)
            (with-current-buffer working
              (should-not rsr/agent-sessions--pending-goto)
              (should (equal "w1-late"
                             (cdr (seq-find (lambda (r) (= (car r) (point)))
                                            (rsr/agent-sessions--row-locations)))))))
        (kill-buffer late)))))

(ert-deftest rsr/agent-sessions-on-screen-mark-skips-a-hidden-dashboard ()
  "The mark is put on shown dashboards only, and on a hidden one when it is shown."
  (rsr/agent-sessions-test--with-two-dashboards
    (let ((marked nil))
      (cl-letf (((symbol-function 'rsr/agent-sessions--mark-on-screen)
                 (lambda (buf) (push buf marked))))
        (rsr/agent-sessions--mark-on-screen-now)
        (should (equal marked (list dashboard)))
        (setq marked nil)
        (set-window-buffer (split-window-right) working)
        (rsr/agent-sessions--mark-on-screen-now)
        (should (equal (sort (mapcar #'buffer-name marked) #'string<)
                       (sort (list (buffer-name dashboard) (buffer-name working))
                             #'string<)))))))

;;; Which agent is on screen beside the dashboard

(defmacro rsr/agent-sessions-test--with-on-screen (&rest body)
  "Run BODY with `dashboard' and terminals `a' and `b', each a row of one repo.
The dashboard is in the selected window with one window beside it, which
shows nothing of the dashboard's; BODY points it at a terminal itself."
  (declare (indent 0) (debug t))
  `(rsr/agent-sessions-test--with-temp-db
     (let* ((root (make-temp-file "on-screen-repo-" t))
            (a (generate-new-buffer " *on-screen-a*"))
            (b (generate-new-buffer " *on-screen-b*"))
            (other (generate-new-buffer " *on-screen-other*"))
            (dashboard (generate-new-buffer " *on-screen-dashboard*"))
            (rsr/agent-sessions-buffer-name (buffer-name dashboard))
            (rsr/agent-sessions--folders-loaded-p nil)
            (rsr/agent-sessions--folders-cache-version nil)
            (rsr/agent-sessions--folders nil)
            (rsr/agent-sessions--folder-assignments nil)
            (rsr/agent-sessions--workspace-assignments nil)
            (rsr/agent-sessions--order nil)
            (rsr/agent-sessions-icons nil)
            (rsr/agent-sessions--states nil)
            (rsr/agent-sessions--notes nil)
            (rsr/agent-sessions--on-screen-timer nil)
            (status-a 'stopped)
            (entry (lambda (id buf status)
                     (list :id id :title id
                           :session (list :buffer buf :agent-session-id id
                                          :agent-type "claude" :status status
                                          :repo "repo" :repo-root root
                                          :worktree "repo" :worktree-name "repo"
                                          :branch "main" :worktree-path root)))))
       (unwind-protect
           (save-window-excursion
             (delete-other-windows)
             (switch-to-buffer dashboard)
             (set-window-buffer (split-window-right) other)
             (with-current-buffer dashboard (rsr/agent-sessions-mode))
             (let ((ws (rsr/agent-workspace--for-home root)))
               (rsr/agent-workspace--member-set "alpha" ws)
               (rsr/agent-workspace--member-set "beta" ws))
             (cl-letf (((symbol-function 'rsr/agent-sessions--live-entries)
                        (lambda () (list (funcall entry "alpha" a status-a)
                                         (funcall entry "beta" b 'stopped)))))
               ,@body))
         (dolist (buf (list a b other dashboard)) (kill-buffer buf))
         (delete-directory root t)))))

(defun rsr/agent-sessions-test--row-marks (dashboard title)
  "The on-screen overlays on the row titled TITLE in DASHBOARD."
  (with-current-buffer dashboard
    (goto-char (point-min))
    (re-search-forward (concat (regexp-quote title) "\\_>"))
    (seq-filter (lambda (o) (overlay-get o 'rsr/agent-sessions-on-screen))
                (overlays-in (line-beginning-position) (line-end-position)))))

(defun rsr/agent-sessions-test--marked-p (dashboard title)
  "Non-nil when the row titled TITLE carries the on-screen glyph."
  (seq-find (lambda (o) (equal (overlay-get o 'display)
                               rsr/agent-sessions-on-screen-glyph))
            (rsr/agent-sessions-test--row-marks dashboard title)))

(defun rsr/agent-sessions-test--shaded-p (dashboard title)
  "Non-nil when the row titled TITLE carries the on-screen background."
  (seq-find (lambda (o) (eq (overlay-get o 'face) 'rsr/agent-session-on-screen))
            (rsr/agent-sessions-test--row-marks dashboard title)))

(ert-deftest rsr/agent-sessions-on-screen-row-is-marked ()
  "The row whose terminal is in a window gets the glyph and the background."
  (rsr/agent-sessions-test--with-on-screen
    (set-window-buffer (next-window) a)
    (with-current-buffer dashboard (rsr/agent-sessions--refresh))
    (should (rsr/agent-sessions-test--marked-p dashboard "alpha"))
    (should (rsr/agent-sessions-test--shaded-p dashboard "alpha"))
    (should-not (rsr/agent-sessions-test--row-marks dashboard "beta"))))

(ert-deftest rsr/agent-sessions-on-screen-shades-the-sessions-attachments ()
  "The background covers what hangs under the row, not only its heading line.
The glyph stays on the heading alone."
  (rsr/agent-sessions-test--with-on-screen
    (setq rsr/agent-sessions--notes (make-hash-table :test 'equal))
    (puthash '("session" "alpha") "remember this" rsr/agent-sessions--notes)
    (puthash '("session" "beta") "and this" rsr/agent-sessions--notes)
    (set-window-buffer (next-window) a)
    (with-current-buffer dashboard (rsr/agent-sessions--refresh))
    (should (rsr/agent-sessions-test--shaded-p dashboard "remember this"))
    (should-not (rsr/agent-sessions-test--marked-p dashboard "remember this"))
    (should-not (rsr/agent-sessions-test--row-marks dashboard "and this"))))

(ert-deftest rsr/agent-sessions-on-screen-marks-every-split ()
  "Two terminals in splits beside the dashboard both mark their rows."
  (rsr/agent-sessions-test--with-on-screen
    (let ((beside (next-window)))
      (set-window-buffer beside a)
      (set-window-buffer (split-window beside nil 'below) b))
    (with-current-buffer dashboard (rsr/agent-sessions--refresh))
    (should (rsr/agent-sessions-test--marked-p dashboard "alpha"))
    (should (rsr/agent-sessions-test--marked-p dashboard "beta"))
    (should (rsr/agent-sessions-test--shaded-p dashboard "beta"))))

(ert-deftest rsr/agent-sessions-on-screen-mark-keeps-attention-background ()
  "A row that needs attention keeps its own background; only the glyph is added."
  (rsr/agent-sessions-test--with-on-screen
    (setq status-a 'needs-attention)
    (set-window-buffer (next-window) a)
    (with-current-buffer dashboard (rsr/agent-sessions--refresh))
    (should (rsr/agent-sessions-test--marked-p dashboard "alpha"))
    (should-not (rsr/agent-sessions-test--shaded-p dashboard "alpha"))))

(ert-deftest rsr/agent-sessions-on-screen-mark-moves-without-render ()
  "Showing another terminal moves the mark; the rows are not drawn again."
  (rsr/agent-sessions-test--with-on-screen
    (set-window-buffer (next-window) a)
    (with-current-buffer dashboard (rsr/agent-sessions--refresh))
    (set-window-buffer (next-window) b)
    (cl-letf (((symbol-function 'rsr/agent-sessions--refresh)
               (lambda () (error "Re-rendered"))))
      (rsr/agent-sessions--mark-on-screen dashboard))
    (should-not (rsr/agent-sessions-test--row-marks dashboard "alpha"))
    (should (rsr/agent-sessions-test--marked-p dashboard "beta"))
    ;; Nothing beside the dashboard: no row is marked.
    (set-window-buffer (next-window) other)
    (rsr/agent-sessions--mark-on-screen dashboard)
    (should-not (rsr/agent-sessions-test--row-marks dashboard "beta"))))

(ert-deftest rsr/agent-sessions-on-screen-mark-reaches-the-working-view ()
  "The working view gets the on-screen mark too, from the same scheduled update."
  (rsr/agent-sessions-test--with-on-screen
    (let* ((working (generate-new-buffer " *on-screen-working*"))
           (rsr/agent-sessions-working-view-buffer-name (buffer-name working)))
      (unwind-protect
          (progn
            (with-current-buffer working
              (rsr/agent-sessions-mode)
              (setq rsr/agent-sessions--view-filter 'working))
            (rsr/agent-workspace--working-view-set
             (rsr/agent-workspace--for-home root) t)
            (set-window-buffer (next-window) a)
            (with-current-buffer working (rsr/agent-sessions--refresh))
            (set-window-buffer (next-window) b)
            (set-window-buffer (split-window-below) working)
            (let (pending)
              (cl-letf (((symbol-function 'run-at-time)
                         (lambda (_time _repeat fn &rest args)
                           (setq pending (cons fn args))
                           (timer-create))))
                (rsr/agent-sessions--mark-on-screen-soon))
              (apply (car pending) (cdr pending)))
            (should (rsr/agent-sessions-test--marked-p working "beta"))
            (should-not (rsr/agent-sessions-test--row-marks working "alpha")))
        (kill-buffer working)))))

(ert-deftest rsr/agent-sessions-new-terminal-row-is-found-in-the-working-view ()
  "After `+', point is on the new row in the working view as well."
  (rsr/agent-sessions-test--with-on-screen
    (let* ((working (generate-new-buffer " *goto-working*"))
           (rsr/agent-sessions-working-view-buffer-name (buffer-name working)))
      (unwind-protect
          (progn
            (with-current-buffer working
              (rsr/agent-sessions-mode)
              (setq rsr/agent-sessions--view-filter 'working))
            (rsr/agent-workspace--working-view-set
             (rsr/agent-workspace--for-home root) t)
            (dolist (buf (list dashboard working))
              (with-current-buffer buf (rsr/agent-sessions--refresh) (goto-char (point-min))))
            (with-current-buffer a (setq-local rsr/agent-session-id "beta"))
            (rsr/agent-sessions--goto-terminal-row a)
            (dolist (buf (list dashboard working))
              (with-current-buffer buf
                (should (equal "beta" (cdr (seq-find (lambda (row) (= (car row) (point)))
                                                     (rsr/agent-sessions--row-locations))))))))
        (kill-buffer working)))))

(ert-deftest rsr/agent-sessions-on-screen-update-is-debounced ()
  "A burst of window changes schedules one update, and none without a dashboard."
  (rsr/agent-sessions-test--with-on-screen
    (let ((scheduled 0))
      (cl-letf (((symbol-function 'run-at-time)
                 (lambda (&rest _) (cl-incf scheduled) (timer-create))))
        (dotimes (_ 3) (rsr/agent-sessions--mark-on-screen-soon))
        (should (= scheduled 1))
        (setq rsr/agent-sessions--on-screen-timer nil)
        (set-window-buffer (selected-window) other)
        (rsr/agent-sessions--mark-on-screen-soon)
        (should (= scheduled 1))))))

(ert-deftest rsr/agent-sessions-on-screen-update-runs-from-the-timer ()
  "The scheduled update still knows its dashboard when the timer fires.
agent-sessions.el is dynamically bound, so a lambda closing over a `let'
variable loses it once the scheduling function returns."
  (rsr/agent-sessions-test--with-on-screen
    (set-window-buffer (next-window) a)
    (with-current-buffer dashboard (rsr/agent-sessions--refresh))
    (set-window-buffer (next-window) b)
    (let (pending)
      (cl-letf (((symbol-function 'run-at-time)
                 (lambda (_time _repeat fn &rest args)
                   (setq pending (cons fn args))
                   (timer-create))))
        (rsr/agent-sessions--mark-on-screen-soon))
      (apply (car pending) (cdr pending)))
    (should (rsr/agent-sessions-test--marked-p dashboard "beta"))
    (should-not rsr/agent-sessions--on-screen-timer)))

;; C-c i l: back to the last agent

(ert-deftest rsr/agent-sessions-display-here-reuses-a-showing-window ()
  "A BUFFER already in the other window: that window, nothing replaced here."
  (let ((buf (get-buffer-create " *here-shown-test*"))
        (mine (get-buffer-create " *here-mine-test*")))
    (unwind-protect
        (save-window-excursion
          (delete-other-windows)
          (switch-to-buffer mine)
          (let ((other (split-window-right)))
            (set-window-buffer other buf)
            (should (eq (rsr/agent-sessions--display-buffer-here buf nil) other))
            (should (eq (window-buffer (selected-window)) mine))))
      (mapc #'kill-buffer (list buf mine)))))

(ert-deftest rsr/agent-sessions-display-here-uses-the-selected-window ()
  "A BUFFER on no window replaces the selected window's buffer, like C-x <left>."
  (let ((buf (get-buffer-create " *here-new-test*"))
        (mine (get-buffer-create " *here-mine-test*")))
    (unwind-protect
        (save-window-excursion
          (delete-other-windows)
          (switch-to-buffer mine)
          (set-window-buffer (split-window-right) (get-buffer-create "*scratch*"))
          (should (eq (rsr/agent-sessions--display-buffer-here buf nil)
                      (selected-window)))
          (should (eq (window-buffer (selected-window)) buf)))
      (mapc #'kill-buffer (list buf mine)))))

(ert-deftest rsr/agent-sessions-display-here-declines-a-side-window ()
  "From a side window (the dashboard) it declines, so the usual action applies."
  (let ((buf (get-buffer-create " *here-new-test*"))
        (side (get-buffer-create " *here-side-test*")))
    (unwind-protect
        (save-window-excursion
          (delete-other-windows)
          (select-window (display-buffer-in-side-window side '((side . left))))
          (should-not (rsr/agent-sessions--display-buffer-here buf nil))
          (should (eq (window-buffer (selected-window)) side)))
      (mapc #'kill-buffer (list buf side)))))

(defmacro rsr/agent-sessions-test--with-last-agent (&rest body)
  "Run BODY with agents `x', `y', `z', a shell `s' and an untracked `term'.
`--show-terminal' is stubbed: it pushes (BUFFER . OVERRIDING-ACTION) onto
`shown', stamps BUFFER and records it as focused, as the real path does.
Set `rsr/agent-sessions--last-focused-buffer' to what is in front.  `stamp' sets a viewed time
N seconds after the epoch, so every stamp is older than a press."
  (declare (indent 0) (debug t))
  `(let* ((rsr/agent-sessions (make-hash-table :test 'equal))
          (rsr/agent-sessions--last-focused-buffer nil)
          (rsr/agent-session-id->buffer (make-hash-table :test 'equal))
          (x (get-buffer-create " *last-x*"))
          (y (get-buffer-create " *last-y*"))
          (z (get-buffer-create " *last-z*"))
          (s (get-buffer-create " *last-s*"))
          (term (get-buffer-create " *last-term*"))
          (shown nil)
          (stamp (lambda (buf n)
                   (with-current-buffer buf
                     (setq-local rsr/agent-session--viewed-at (seconds-to-time n))))))
     (ignore stamp)
     (unwind-protect
         (save-window-excursion
           (dolist (pair (list (cons "x" x) (cons "y" y) (cons "z" z) (cons "s" s)))
             (with-current-buffer (cdr pair)
               (setq-local rsr/agent-session-id (car pair)))
             (puthash (car pair) (cdr pair) rsr/agent-session-id->buffer)
             (unless (equal (car pair) "s")
               (puthash (car pair) (list :buffer (cdr pair)) rsr/agent-sessions)))
           (delete-other-windows)
           (switch-to-buffer term)
           (cl-letf (((symbol-function 'rsr/agent-sessions--show-terminal)
                      (lambda (buf &optional _display)
                        (push (cons buf display-buffer-overriding-action) shown)
                        (setq rsr/agent-sessions--last-focused-buffer buf)
                        (with-current-buffer buf
                          (setq-local rsr/agent-session--viewed-at (current-time))))))
             ,@body))
       (dolist (buf (list x y z s term))
         (when (buffer-live-p buf) (kill-buffer buf))))))

(ert-deftest rsr/agent-sessions-last-agent-goes-back-and-toggles ()
  "From Y, the last agent is X; pressing again returns to Y."
  (rsr/agent-sessions-test--with-last-agent
    (funcall stamp x 1)
    (funcall stamp y 2)
    (setq rsr/agent-sessions--last-focused-buffer y)
    (rsr/agent-sessions-visit-last-agent)
    (should (eq (car (car shown)) x))
    (rsr/agent-sessions-visit-last-agent)
    (should (eq (car (car shown)) y))))

(ert-deftest rsr/agent-sessions-last-agent-from-a-non-terminal ()
  "From an ordinary buffer, the last agent is the newest one."
  (rsr/agent-sessions-test--with-last-agent
    (funcall stamp x 1)
    (funcall stamp y 2)
    (switch-to-buffer (get-buffer-create "*scratch*"))
    (setq rsr/agent-sessions--last-focused-buffer (current-buffer))
    (rsr/agent-sessions-visit-last-agent)
    (should (eq (car (car shown)) y))))

(ert-deftest rsr/agent-sessions-last-agent-from-a-shell ()
  "A plain shell is not an agent in front: the newest agent is the last one."
  (rsr/agent-sessions-test--with-last-agent
    (funcall stamp x 1)
    (funcall stamp y 2)
    (funcall stamp s 3)
    (switch-to-buffer s)
    (setq rsr/agent-sessions--last-focused-buffer s)
    (rsr/agent-sessions-visit-last-agent)
    (should (eq (car (car shown)) y))))

(ert-deftest rsr/agent-sessions-last-agent-skips-closed ()
  "A closed agent drops out for the next most recent live one."
  (rsr/agent-sessions-test--with-last-agent
    (funcall stamp x 1)
    (funcall stamp z 2)
    (funcall stamp y 3)
    (setq rsr/agent-sessions--last-focused-buffer y)
    (kill-buffer z)
    (rsr/agent-sessions-visit-last-agent)
    (should (eq (car (car shown)) x))))

(ert-deftest rsr/agent-sessions-last-agent-none ()
  "With no other agent viewed, it says so and shows nothing."
  (rsr/agent-sessions-test--with-last-agent
    (funcall stamp y 1)
    (setq rsr/agent-sessions--last-focused-buffer y)
    (let ((said nil))
      (cl-letf (((symbol-function 'message)
                 (lambda (fmt &rest args) (setq said (apply #'format fmt args)))))
        (rsr/agent-sessions-visit-last-agent))
      (should-not shown)
      (should (equal said "No previous agent session")))))

(ert-deftest rsr/agent-sessions-last-agent-ignores-shells ()
  "A stamped plain shell is never chosen, even as the newest."
  (rsr/agent-sessions-test--with-last-agent
    (funcall stamp x 1)
    (funcall stamp y 2)
    (funcall stamp s 3)
    (setq rsr/agent-sessions--last-focused-buffer y)
    (rsr/agent-sessions-visit-last-agent)
    (should (eq (car (car shown)) x))))

(ert-deftest rsr/agent-sessions-last-agent-from-an-untracked-terminal ()
  "A terminal that is no agent in front: the newest agent is the last one."
  (rsr/agent-sessions-test--with-last-agent
    (funcall stamp x 1)
    (funcall stamp y 2)
    (setq rsr/agent-sessions--last-focused-buffer term)
    (rsr/agent-sessions-visit-last-agent)
    (should (eq (car (car shown)) y))))

(ert-deftest rsr/agent-sessions-last-agent-uses-display-here ()
  "It shows the agent through `rsr/agent-sessions--display-buffer-here'."
  (rsr/agent-sessions-test--with-last-agent
    (funcall stamp x 1)
    (funcall stamp y 2)
    (setq rsr/agent-sessions--last-focused-buffer y)
    (rsr/agent-sessions-visit-last-agent)
    (should (equal (cdr (car shown)) '(rsr/agent-sessions--display-buffer-here)))))

;;; agy

(defun rsr/agent-hook-test--agy-events (events)
  "Feed agy EVENTS through the real hook script; return the row after each.
Each payload is camelCase with no event name, as agy sends it."
  (rsr/agent-sessions-test--with-temp-db
    (let* ((directory (make-temp-file "agent-hook-agy-" t))
           (term (generate-new-buffer " *agent-hook-agy*"))
           (script (expand-file-name rsr/agent-sessions--agy-hook-script
                                     rsr/agent-sessions--dir))
           (bin (make-temp-file "agent-hook-agy-bin-" t))
           (rsr/agent-session-id->buffer (make-hash-table :test 'equal))
           (rsr/agent-sessions (make-hash-table :test 'equal))
           (rsr/agent-sessions--last-focused-buffer nil)
           (rsr/agent-session-notify-on-attention nil)
           rows)
      (unwind-protect
          (progn
            (with-current-buffer term
              (setq-local rsr/agent-session-id "term")
              (setq default-directory (file-name-as-directory directory)))
            (puthash "term" term rsr/agent-session-id->buffer)
            ;; A stand-in emacsclient that keeps the form it was given.
            (with-temp-file (expand-file-name "emacsclient" bin)
              (insert (format "#!/bin/sh\nprintf '%%s' \"$3\" > %s\n"
                              (expand-file-name "form" bin))))
            (set-file-modes (expand-file-name "emacsclient" bin) #o755)
            (cl-letf (((symbol-function 'rsr/agent-sessions--foreground-command)
                       (lambda (_) "agy"))
                      ((symbol-function 'rsr/agent-session--repo-info)
                       (lambda (_) (list :repo "repo" :repo-root directory
                                         :worktree-path directory)))
                      ((symbol-function 'rsr/agent-sessions--detect-parent) #'ignore)
                      ((symbol-function 'rsr/agent-sessions--log-update) #'ignore)
                      ((symbol-function 'rsr/agent-orchestration--hydrate) #'ignore)
                      ((symbol-function 'rsr/agent-orchestration-deliver) #'ignore)
                      ((symbol-function 'rsr/agent-sessions--refresh-if-visible)
                       #'ignore)
                      ((symbol-function 'rsr/agent-sessions--schedule-hook-refresh)
                       #'ignore))
              (dolist (event events)
                (let* ((process-environment
                        ;; A bare "EMACSCLIENT" unsets the one an agent's
                        ;; terminal sets, which would win over PATH.
                        (append (list "EMACS_AGENT_SESSION_ID=term"
                                      "EMACSCLIENT"
                                      (format "PATH=%s:%s" bin (getenv "PATH")))
                                process-environment))
                       (form (progn
                               (with-temp-buffer
                                 (insert (format "{\"conversationId\": \"agy-cid\", \"workspacePaths\": [%S]}"
                                                 directory))
                                 (call-process-region (point-min) (point-max)
                                                      "sh" t t nil script event))
                               (with-temp-buffer
                                 (insert-file-contents (expand-file-name "form" bin))
                                 (buffer-string)))))
                  (eval (car (read-from-string form)) t)
                  (push (gethash "term" rsr/agent-sessions) rows))))
            (nreverse rows))
        (kill-buffer term)
        (delete-directory directory t)
        (delete-directory bin t)))))

(ert-deftest rsr/agent-hook-agy-events-drive-the-row ()
  "agy's own event names move its row like Claude's, keyed by conversationId."
  (let ((rows (rsr/agent-hook-test--agy-events
               '("SessionStart" "PreInvocation" "PostToolUse" "PreInvocation" "Stop"))))
    (should (equal (mapcar (lambda (row) (plist-get row :status)) rows)
                   '(stopped running running running needs-attention)))
    (should (equal (plist-get (car (last rows)) :agent-type) "agy"))
    (should (equal (plist-get (car (last rows)) :agent-session-id) "agy-cid"))
    (should-not (plist-get (car (last rows)) :turn-open))))

(ert-deftest rsr/agent-sessions-config-reads-the-file-then-defaults ()
  "A set key wins, ~/ expands, the last line wins, an empty value defaults."
  (let* ((home (make-temp-file "ca-home-" t))
         (process-environment (cons (concat "HOME=" home) process-environment))
         (file (expand-file-name ".customize-agents/config" home)))
    (unwind-protect
        (progn
          (should (equal (rsr/agent-sessions-config "PLANS_DIR")
                         (expand-file-name "agent-plans" home)))
          (should-not (rsr/agent-sessions-config "KEEL_SRC"))
          (make-directory (file-name-directory file) t)
          (with-temp-file file
            (insert "# PLANS_DIR=~/no\nPLANS_DIR=~/a\n PLANS_DIR = ~/b/Plans/  \n"
                    "NOTES_DIR=\nKEEL_SRC=/src/keel\n"))
          (should (equal (rsr/agent-sessions-config "PLANS_DIR")
                         (expand-file-name "b/Plans" home)))
          (should (equal (rsr/agent-sessions-config "NOTES_DIR")
                         (expand-file-name "notes" home)))
          (should (equal (rsr/agent-sessions-config "KEEL_SRC") "/src/keel"))
          ;; Repeated and trailing slashes go, as in scripts/ca-config.
          (with-temp-file file (insert "PLANS_DIR=~/a b///\nNOTES_DIR=//n//o/\n"))
          (should (equal (rsr/agent-sessions-config "PLANS_DIR")
                         (expand-file-name "a b" home)))
          (should (equal (rsr/agent-sessions-config "NOTES_DIR") "/n/o"))
          ;; A relative value is refused, not read against some directory.
          (with-temp-file file (insert "PLANS_DIR=rel/x\n"))
          (should-error (rsr/agent-sessions-config "PLANS_DIR")))
      (delete-directory home t))))

(ert-deftest rsr/agent-sessions-claude-hook-command-goes-through-the-link ()
  "Through ~/.customize-agents/repo when it leads to the script."
  (let* ((home (make-temp-file "ca-home-" t))
         (checkout (expand-file-name "checkout" home))
         (script (expand-file-name "emacs/agent-sessions/hook.sh" checkout))
         (process-environment (cons (concat "HOME=" home) process-environment)))
    (unwind-protect
        (progn
          (make-directory (file-name-directory script) t)
          (with-temp-file script)
          (should (equal (rsr/agent-sessions--claude-hook-command script) script))
          (make-directory (expand-file-name ".customize-agents" home) t)
          (make-symbolic-link checkout
                              (expand-file-name ".customize-agents/repo" home))
          (should (equal (rsr/agent-sessions--claude-hook-command script)
                         "\"$HOME/.customize-agents/repo/emacs/agent-sessions/hook.sh\""))
          (should (equal (rsr/agent-sessions--claude-hook-command "/elsewhere/hook.sh")
                         "/elsewhere/hook.sh")))
      (delete-directory home t))))

(ert-deftest rsr/agent-sessions-claude-hook-command-runs-from-a-home-with-a-space ()
  "The written command runs in a shell when HOME and the checkout hold spaces."
  (let* ((home (make-temp-file "ca home " t))
         (checkout (expand-file-name "my checkout" home))
         (script (expand-file-name "emacs/agent-sessions/hook.sh" checkout))
         (mark (expand-file-name "ran" home))
         (default-directory (file-name-as-directory home))
         (process-environment (cons (concat "HOME=" home) process-environment)))
    (unwind-protect
        (progn
          (make-directory (file-name-directory script) t)
          (with-temp-file script
            (insert "#!/bin/sh\ntouch \"$HOME/ran\"\n"))
          (set-file-modes script #o755)
          ;; No link: the script's own path, quoted.
          (should (zerop (call-process "sh" nil nil nil "-c"
                                       (rsr/agent-sessions--claude-hook-command script))))
          (should (file-exists-p mark))
          (delete-file mark)
          ;; Through the link.
          (make-directory (expand-file-name ".customize-agents" home) t)
          (make-symbolic-link checkout
                              (expand-file-name ".customize-agents/repo" home))
          (should (zerop (call-process "sh" nil nil nil "-c"
                                       (rsr/agent-sessions--claude-hook-command script))))
          (should (file-exists-p mark)))
      (delete-directory home t))))

(ert-deftest rsr/agent-sessions-wire-agy-keeps-other-tools-hooks ()
  (let* ((file (make-temp-file "agy-hooks-" nil ".json"))
         (rsr/agent-sessions-agy-hooks-file file))
    (unwind-protect
        (progn
          (with-temp-file file
            (insert "{\"orca-status\": {\"Stop\": [{\"command\": \"orca\"}]}}"))
          (rsr/agent-sessions--wire-agy "/pkg/agent-sessions-agy-hook.sh")
          (rsr/agent-sessions--wire-agy "/pkg/agent-sessions-agy-hook.sh")
          (let* ((root (rsr/agent-sessions--read-json file))
                 (ours (gethash "agent-sessions" root)))
            (should (gethash "orca-status" root))
            (should (equal (gethash "command" (aref (gethash "Stop" ours) 0))
                           "/pkg/agent-sessions-agy-hook.sh Stop"))
            (should (equal (gethash "matcher" (aref (gethash "PostToolUse" ours) 0))
                           "*"))
            (should (= (length (gethash "PreInvocation" ours)) 1)))
          (should (rsr/agent-sessions--unwire-agy))
          (let ((root (rsr/agent-sessions--read-json file)))
            (should-not (gethash "agent-sessions" root))
            (should (gethash "orca-status" root)))
          (should-not (rsr/agent-sessions--unwire-agy)))
      (delete-file file)
      (dolist (backup (file-expand-wildcards (concat file "*")))
        (delete-file backup)))))

(ert-deftest rsr/agent-orchestration-agy-is-a-worker-type ()
  (should (equal (rsr/agent-orchestration--launch-command
                  (alist-get 'agy rsr/agent-orchestration-launch-commands)
                  "/b/brief.md"
                  (rsr/agent-orchestration--model-flag 'agy "gemini-x"))
                 "agy --model gemini-x -i \"$(cat /b/brief.md)\"")))

(ert-deftest rsr/agent-orchestration-effort-flag ()
  "Each agent spells effort its own way; a type with no spelling refuses."
  (should (equal (rsr/agent-orchestration--effort-flag 'pi "high") "--thinking high"))
  (should (equal (rsr/agent-orchestration--effort-flag 'claude "xhigh") "--effort xhigh"))
  (should-not (rsr/agent-orchestration--effort-flag 'claude " "))
  (let ((rsr/agent-orchestration-effort-flags nil))
    (should (eq (rsr/agent-orchestration--effort-flag 'pi "high") 'unsupported))))

(ert-deftest rsr/agent-sessions-org-store-link-from-a-terminal ()
  "A terminal buffer stores the live session it runs."
  (let* ((terminal (generate-new-buffer " *agent-terminal*"))
         (session (list :buffer terminal :agent-type "pi"
                        :agent-session-id "native-session"))
         (rsr/agent-sessions (make-hash-table :test 'equal))
         stored)
    (unwind-protect
        (progn
          (with-current-buffer terminal
            (setq-local rsr/agent-session-id "terminal-session"))
          (puthash "terminal-session" session rsr/agent-sessions)
          (cl-letf (((symbol-function 'rsr/agent-sessions--store-link-for)
                     (lambda (candidate)
                       (setq stored candidate)
                       t)))
            (with-current-buffer terminal
              (should (rsr/agent-sessions--org-store-link)))
            (should (eq stored session))))
      (kill-buffer terminal))))

(ert-deftest rsr/agent-sessions-load-of-the-entry-reloads-the-modules ()
  ;; `require' of a provided feature does nothing, so a `load-file' of the entry
  ;; into a running Emacs must load the modules itself or the schema re-run in
  ;; agent-sessions-db.el never reaches the open handle.
  (let ((rsr/agent-sessions--db (sqlite-open))
        (entry (locate-library "agent-sessions.el")))
    (should (sqlitep rsr/agent-sessions--db))
    (should-not (sqlite-select rsr/agent-sessions--db
                               "SELECT name FROM sqlite_master WHERE name = 'meta'"))
    (let ((inhibit-message t))
      (load-file entry))
    (should (sqlite-select rsr/agent-sessions--db
                           "SELECT name FROM sqlite_master WHERE name = 'meta'"))))

(ert-deftest rsr/agent-sessions-working-view-filters-and-refreshes-both ()
  "The working view shows only working-view workspaces while the full dashboard shows all."
  (rsr/agent-sessions-test--with-temp-db
    (let* ((w (rsr/agent-workspace--create "W"))
           (v (rsr/agent-workspace--create "V"))
           (bw (generate-new-buffer " *wv-bw*"))
           (bv (generate-new-buffer " *wv-bv*"))
           (sw (list :buffer bw :agent-session-id "sid-w" :status 'stopped))
           (sv (list :buffer bv :agent-session-id "sid-v" :status 'stopped))
           (ew (list :id "w1" :title "Outside" :session sw))
           (ev (list :id "v1" :title "Inside" :session sv))
           (rsr/agent-sessions-display-side nil)
           (rsr/agent-sessions-icons nil)
           (rsr/agent-sessions (make-hash-table :test 'equal))
           (entries (list ew ev)))
      (rsr/agent-workspace--working-view-set v t)
      (rsr/agent-workspace--member-set "sid-w" w)
      (rsr/agent-workspace--member-set "sid-v" v)
      (puthash "w1" sw rsr/agent-sessions)
      (puthash "v1" sv rsr/agent-sessions)
      (unwind-protect
          (cl-letf (((symbol-function 'pop-to-buffer) #'ignore)
                    ((symbol-function 'rsr/agent-sessions--live-entries)
                     (lambda () entries)))
            (rsr/agent-sessions-list)
            (rsr/agent-sessions-working-view)
            (let ((full (get-buffer rsr/agent-sessions-buffer-name))
                  (work (get-buffer "*agent-sessions: working*")))
              (should (buffer-live-p full))
              (should (buffer-live-p work))
              (rsr/agent-sessions-test--show full work)
              (with-current-buffer work
                (should (eq rsr/agent-sessions--view-filter 'working))
                (should (string-match-p "^V" (buffer-string)))
                (should (string-match-p "Inside" (buffer-string)))
                (should-not (string-match-p "Outside" (buffer-string)))
                (should-not (string-match-p "^W\\b" (buffer-string))))
              (with-current-buffer full
                (should-not rsr/agent-sessions--view-filter)
                (should (string-match-p "^W" (buffer-string)))
                (should (string-match-p "^V" (buffer-string)))
                (should (string-match-p "Outside" (buffer-string)))
                (should (string-match-p "Inside" (buffer-string))))
              (setq entries (list ew (list :id "v1" :title "RenamedInside" :session sv)))
              (rsr/agent-sessions--refresh-if-visible)
              (with-current-buffer work
                (should (string-match-p "RenamedInside" (buffer-string))))
              (with-current-buffer full
                (should (string-match-p "RenamedInside" (buffer-string))))))
        (dolist (b (list bw bv
                         (get-buffer rsr/agent-sessions-buffer-name)
                         (get-buffer "*agent-sessions: working*")))
          (when (buffer-live-p b) (kill-buffer b)))))))

(ert-deftest rsr/agent-sessions-working-view-W-removes-and-shows-empty-line ()
  "Removing the last workspace via `W' in working view shows the empty hint."
  (rsr/agent-sessions-test--with-temp-db
    (let* ((v (rsr/agent-workspace--create "Focus"))
           (bv (generate-new-buffer " *wv-empty-bv*"))
           (sv (list :buffer bv :agent-session-id "sid-focus" :status 'stopped))
           (ev (list :id "f1" :title "Active" :session sv))
           (rsr/agent-sessions-display-side nil)
           (rsr/agent-sessions-icons nil)
           (rsr/agent-sessions (make-hash-table :test 'equal)))
      (rsr/agent-workspace--working-view-set v t)
      (rsr/agent-workspace--member-set "sid-focus" v)
      (puthash "f1" sv rsr/agent-sessions)
      (unwind-protect
          (cl-letf (((symbol-function 'pop-to-buffer) #'ignore)
                    ((symbol-function 'rsr/agent-sessions--live-entries)
                     (lambda () (list ev))))
            (rsr/agent-sessions-list)
            (rsr/agent-sessions-working-view)
            (rsr/agent-sessions-test--show (get-buffer rsr/agent-sessions-buffer-name)
                                        (get-buffer "*agent-sessions: working*"))
            (with-current-buffer "*agent-sessions: working*"
              (goto-char (point-min))
              (rsr/agent-sessions-toggle-working-view)
              (should (string-match-p
                       "No workspace in the working view; W on a workspace adds it"
                       (buffer-string))))
            (with-current-buffer rsr/agent-sessions-buffer-name
              (should (string-match-p "^Focus" (buffer-string)))
              (should-not (string-match-p "\\[view\\]" (buffer-string)))))
        (dolist (b (list bv
                         (get-buffer rsr/agent-sessions-buffer-name)
                         (get-buffer "*agent-sessions: working*")))
          (when (buffer-live-p b) (kill-buffer b)))))))

(ert-deftest rsr/agent-sessions-working-view-M-n-moves-among-shown-workspaces ()
  "`M-n' in the working view swaps with the next workspace shown, not a hidden one."
  (rsr/agent-sessions-test--with-temp-db
    (let* ((a (rsr/agent-workspace--create "WsA"))
           (b (rsr/agent-workspace--create "WsB"))
           (c (rsr/agent-workspace--create "WsC"))
           (key #'rsr/agent-sessions--workspace-key)
           (rsr/agent-sessions-display-side nil)
           (rsr/agent-sessions-icons nil)
           (rsr/agent-sessions (make-hash-table :test 'equal)))
      (rsr/agent-workspace--working-view-set a t)
      (rsr/agent-workspace--working-view-set c t)
      (let ((order (mapcar (lambda (id) (funcall key (list :id id))) (list c b a))))
        (puthash rsr/agent-sessions--workspaces-scope order (rsr/agent-sessions--order-table))
        (rsr/agent-sessions--order-write-group rsr/agent-sessions--workspaces-scope nil order))
      (unwind-protect
          (cl-letf (((symbol-function 'pop-to-buffer) #'ignore)
                    ((symbol-function 'rsr/agent-sessions--live-entries) #'ignore))
            (rsr/agent-sessions-working-view)
            (with-current-buffer "*agent-sessions: working*"
              (let ((shown (lambda () (seq-filter (lambda (l) (string-match-p "^Ws" l))
                                                  (split-string (buffer-string) "\n")))))
                (should (equal '("WsC" "WsA") (mapcar (lambda (l) (car (split-string l)))
                                                      (funcall shown))))
                (goto-char (point-min))
                (search-forward "WsC")
                (beginning-of-line)
                (rsr/agent-sessions-move-down)
                ;; The move shows: A now comes before C.
                (should (equal '("WsA" "WsC") (mapcar (lambda (l) (car (split-string l)))
                                                      (funcall shown))))))
            ;; The hidden workspace keeps its slot between them.
            (should (equal (mapcar (lambda (id) (funcall key (list :id id))) (list a b c))
                           (gethash rsr/agent-sessions--workspaces-scope
                                    (rsr/agent-sessions--order-table)))))
        (dolist (buf (list (get-buffer rsr/agent-sessions-buffer-name)
                           (get-buffer "*agent-sessions: working*")))
          (when (buffer-live-p buf) (kill-buffer buf)))))))

(ert-deftest rsr/agent-sessions-commands-refresh-both-dashboard-buffers ()
  "A command run in one dashboard buffer re-renders the other one too."
  (rsr/agent-sessions-test--with-temp-db
    (let* ((buf (generate-new-buffer " *both-refresh-term*"))
           (session (list :buffer buf :agent-session-id "sid-both" :agent-type "claude"
                          :status 'stopped))
           (full (get-buffer-create rsr/agent-sessions-buffer-name))
           (working (get-buffer-create rsr/agent-sessions-working-view-buffer-name))
           (refreshed nil))
      (dolist (b (list full working))
        (with-current-buffer b (rsr/agent-sessions-mode)))
      (rsr/agent-sessions-test--show full working)
      (unwind-protect
          (cl-letf (((symbol-function 'rsr/agent-sessions--refresh)
                     (lambda () (push (buffer-name) refreshed)))
                    ((symbol-function 'rsr/agent-sessions--session-at-point)
                     (lambda () session))
                    ((symbol-function 'read-string) (lambda (&rest _) "New title"))
                    ((symbol-function 'rsr/agent-sessions--log-title) #'ignore)
                    ((symbol-function 'message) #'ignore))
            (dolist (command '(rsr/agent-sessions-edit-title
                               rsr/agent-sessions-cycle-state
                               rsr/agent-sessions-mark-unread
                               rsr/agent-sessions-clear-manual-order))
              (dolist (start (list full working))
                (setq refreshed nil)
                (with-current-buffer start
                  (let ((current-prefix-arg (eq command 'rsr/agent-sessions-clear-manual-order)))
                    (call-interactively command)))
                (should (equal (list command (sort (copy-sequence refreshed) #'string<))
                               (list command (sort (list rsr/agent-sessions-buffer-name
                                                         rsr/agent-sessions-working-view-buffer-name)
                                                   #'string<)))))))
        (mapc #'kill-buffer (list buf full working))))))

(ert-deftest rsr/agent-sessions-working-view-says-no-sessions-without-workspaces ()
  "With no live workspace the working view does not tell you to press W on one."
  (rsr/agent-sessions-test--with-temp-db
    (let ((rsr/agent-sessions-display-side nil)
          (rsr/agent-sessions (make-hash-table :test 'equal)))
      (unwind-protect
          (cl-letf (((symbol-function 'pop-to-buffer) #'ignore)
                    ((symbol-function 'rsr/agent-sessions--live-entries) #'ignore))
            (rsr/agent-sessions-working-view)
            (with-current-buffer rsr/agent-sessions-working-view-buffer-name
              (should (string-match-p "No active sessions" (buffer-string)))
              (should-not (string-match-p "W on a workspace" (buffer-string)))))
        (when-let ((buf (get-buffer rsr/agent-sessions-working-view-buffer-name)))
          (kill-buffer buf))))))

(ert-deftest rsr/agent-sessions-working-view-W-in-the-full-dashboard-updates-it ()
  "`W' pressed in the full dashboard adds the workspace to the working buffer."
  (rsr/agent-sessions-test--with-temp-db
    (let* ((v (rsr/agent-workspace--create "Focus"))
           (rsr/agent-sessions-display-side nil)
           (rsr/agent-sessions-icons nil)
           (rsr/agent-sessions (make-hash-table :test 'equal)))
      (unwind-protect
          (cl-letf (((symbol-function 'pop-to-buffer) #'ignore)
                    ((symbol-function 'rsr/agent-sessions--live-entries) #'ignore))
            (rsr/agent-sessions-list)
            (rsr/agent-sessions-working-view)
            (rsr/agent-sessions-test--show (get-buffer rsr/agent-sessions-buffer-name)
                                        (get-buffer "*agent-sessions: working*"))
            (with-current-buffer rsr/agent-sessions-working-view-buffer-name
              (should-not (string-match-p "^Focus" (buffer-string))))
            (with-current-buffer rsr/agent-sessions-buffer-name
              (goto-char (point-min))
              (search-forward "Focus")
              (rsr/agent-sessions-toggle-working-view))
            (should (memq v (rsr/agent-workspace--working-view)))
            (with-current-buffer rsr/agent-sessions-working-view-buffer-name
              (should (string-match-p "^Focus" (buffer-string)))))
        (dolist (name (list rsr/agent-sessions-buffer-name
                            rsr/agent-sessions-working-view-buffer-name))
          (when-let ((buf (get-buffer name))) (kill-buffer buf)))))))

(ert-deftest rsr/agent-sessions-tree-hides-an-ended-workspace-in-both-buffers ()
  "An ended workspace is drawn in neither dashboard buffer, nor its members as rows."
  (rsr/agent-sessions-test--with-temp-db
    (let* ((live (rsr/agent-workspace--create "LiveWS"))
           (gone (rsr/agent-workspace--create "GoneWS"))
           (buf (generate-new-buffer " *ended-ws*"))
           (rsr/agent-sessions-display-side nil)
           (rsr/agent-sessions-icons nil)
           (rsr/agent-sessions (make-hash-table :test 'equal))
           (entries (list (list :id "tl" :title "Alive row"
                                :session (list :buffer buf :agent-session-id "sid-live"
                                               :agent-type "claude" :status 'stopped))
                          (list :id "tg" :title "Ghost row"
                                :session (list :buffer buf :agent-session-id "sid-gone"
                                               :agent-type "claude" :status 'stopped)))))
      (rsr/agent-workspace--working-view-set live t)
      (rsr/agent-workspace--working-view-set gone t)
      (rsr/agent-workspace--member-set "sid-live" live)
      (rsr/agent-workspace--member-set "sid-gone" gone)
      (rsr/agent-workspace--end gone)
      (unwind-protect
          (cl-letf (((symbol-function 'pop-to-buffer) #'ignore)
                    ((symbol-function 'rsr/agent-sessions--live-entries) (lambda () entries)))
            (rsr/agent-sessions-list)
            (rsr/agent-sessions-working-view)
            (dolist (name (list rsr/agent-sessions-buffer-name
                                rsr/agent-sessions-working-view-buffer-name))
              (with-current-buffer name
                (should (string-match-p "LiveWS" (buffer-string)))
                (should (string-match-p "Alive row" (buffer-string)))
                (should-not (string-match-p "GoneWS" (buffer-string)))
                ;; Ending took its members: no row for the terminal.
                (should-not (string-match-p "^ *[^ ]* Ghost row" (buffer-string)))))
            (with-current-buffer rsr/agent-sessions-buffer-name
              (should (string-match-p "no workspace: Ghost row" (buffer-string)))))
        (mapc (lambda (b) (when (buffer-live-p b) (kill-buffer b)))
              (list buf (get-buffer rsr/agent-sessions-buffer-name)
                    (get-buffer rsr/agent-sessions-working-view-buffer-name)))))))

(ert-deftest rsr/agent-sessions-working-view-k-removes-in-both-buffers ()
  "Killing a row with `k' in the working view removes it from both dashboard buffers."
  (rsr/agent-sessions-test--with-temp-db
    (let* ((v (rsr/agent-workspace--create "Focus"))
           (b1 (generate-new-buffer " *wv-kill-1*"))
           (b2 (generate-new-buffer " *wv-kill-2*"))
           (s1 (list :buffer b1 :agent-session-id "sid-k1" :status 'stopped))
           (s2 (list :buffer b2 :agent-session-id "sid-k2" :status 'stopped))
           (rsr/agent-sessions-display-side nil)
           (rsr/agent-sessions (make-hash-table :test 'equal))
           (entries (list (list :id "k1" :title "KillMe" :session s1)
                          (list :id "k2" :title "KeepMe" :session s2))))
      (rsr/agent-workspace--working-view-set v t)
      (rsr/agent-workspace--member-set "sid-k1" v)
      (rsr/agent-workspace--member-set "sid-k2" v)
      (puthash "k1" s1 rsr/agent-sessions)
      (puthash "k2" s2 rsr/agent-sessions)
      (unwind-protect
          (cl-letf (((symbol-function 'pop-to-buffer) #'ignore)
                    ((symbol-function 'rsr/agent-sessions--live-entries)
                     (lambda ()
                       (seq-filter (lambda (e)
                                     (buffer-live-p (plist-get (plist-get e :session) :buffer)))
                                   entries))))
            (rsr/agent-sessions-list)
            (rsr/agent-sessions-working-view)
            (rsr/agent-sessions-test--show (get-buffer rsr/agent-sessions-buffer-name)
                                        (get-buffer "*agent-sessions: working*"))
            (with-current-buffer "*agent-sessions: working*"
              (goto-char (point-min))
              (search-forward "KillMe")
              (beginning-of-line)
              (rsr/agent-sessions-kill)
              (should-not (string-match-p "KillMe" (buffer-string)))
              (should (string-match-p "KeepMe" (buffer-string))))
            (with-current-buffer rsr/agent-sessions-buffer-name
              (should-not (string-match-p "KillMe" (buffer-string)))
              (should (string-match-p "KeepMe" (buffer-string)))))
        (dolist (b (list b1 b2
                         (get-buffer rsr/agent-sessions-buffer-name)
                         (get-buffer "*agent-sessions: working*")))
          (when (buffer-live-p b) (kill-buffer b)))))))

(ert-deftest rsr/agent-sessions-working-view-entries-reuse-dashboard-order ()
  "`--visible-nodes', `--ordered-folder-entries', and `--working-view-entries' share dashboard order."
  (rsr/agent-sessions-test--with-temp-db
    (let* ((w1 (rsr/agent-workspace--create "Focus"))
           (w2 (rsr/agent-workspace--create "Hidden"))
           (f1 (plist-get (rsr/agent-sessions--folder-create "ui" w1) :id))
           (b1 (generate-new-buffer " *wv-ord-1*"))
           (b2 (generate-new-buffer " *wv-ord-2*"))
           (b3 (generate-new-buffer " *wv-ord-3*"))
           (b4 (generate-new-buffer " *wv-ord-4*"))
           (s1 (list :buffer b1 :agent-session-id "sid-o1" :status 'running))
           (s2 (list :buffer b2 :agent-session-id "sid-o2" :status 'idle))
           (s3 (list :buffer b3 :agent-session-id "sid-o3" :status 'running))
           (s4 (list :buffer b4 :agent-session-id "sid-o4" :status 'running))
           (entries (list (list :id "o1" :title "Loose" :session s1)
                          (list :id "o2" :title "FolderFirst" :session s2)
                          (list :id "o3" :title "FolderSecond" :session s3)
                          (list :id "o4" :title "HiddenRow" :session s4))))
      (rsr/agent-workspace--working-view-set w1 t)
      (rsr/agent-workspace--working-view-set w2 nil)
      (rsr/agent-workspace--member-set "sid-o1" w1)
      (rsr/agent-workspace--member-set "sid-o2" w1 f1)
      (rsr/agent-workspace--member-set "sid-o3" w1 f1)
      (rsr/agent-workspace--member-set "sid-o4" w2)
      ;; Put o3 before o2 in manual order for folder f1.
      (puthash (rsr/agent-sessions--folder-sessions-scope w1 f1)
               (list (rsr/agent-sessions--session-order-key s3)
                     (rsr/agent-sessions--session-order-key s2))
               (rsr/agent-sessions--order-table))
      (unwind-protect
          (cl-letf (((symbol-function 'rsr/agent-sessions--live-entries) (lambda () entries)))
            (let* ((nodes (rsr/agent-sessions--build-tree entries))
                   (visible (rsr/agent-sessions--visible-nodes nodes t))
                   (ordered (rsr/agent-sessions--ordered-folder-entries
                             (list :id f1 :name "ui")
                             (plist-get (car visible) :entries)
                             w1))
                   (items (rsr/agent-sessions--working-view-entries)))
              (should (= 1 (length visible)))
              (should (equal '("o3" "o2") (mapcar (lambda (e) (plist-get e :id)) ordered)))
              (should (equal '("o1" "o3" "o2")
                             (mapcar (lambda (item) (plist-get (plist-get item :entry) :id))
                                     items)))))
        (mapc #'kill-buffer (list b1 b2 b3 b4))))))

(ert-deftest rsr/agent-sessions-V-toggles-dashboard-view-and-keeps-point ()
  "`V' toggles between full and working-view dashboards in the same side window, keeping point on the same row or workspace."
  (should (eq #'rsr/agent-sessions-toggle-dashboard-view
              (lookup-key rsr/agent-sessions-mode-map (kbd "V"))))
  (rsr/agent-sessions-test--with-temp-db
    (let* ((w1 (rsr/agent-workspace--create "Focus"))
           (w2 (rsr/agent-workspace--create "Other"))
           (b1 (generate-new-buffer " *vt-1*"))
           (b2 (generate-new-buffer " *vt-2*"))
           (s1 (list :buffer b1 :agent-session-id "sid-vt1" :status 'running))
           (s2 (list :buffer b2 :agent-session-id "sid-vt2" :status 'running))
           (rsr/agent-sessions-display-side 'left)
           (entries (list (list :id "vt1" :title "FocusRow" :session s1)
                          (list :id "vt2" :title "OtherRow" :session s2))))
      (rsr/agent-workspace--working-view-set w1 t)
      (rsr/agent-workspace--working-view-set w2 nil)
      (rsr/agent-workspace--member-set "sid-vt1" w1)
      (rsr/agent-workspace--member-set "sid-vt2" w2)
      (unwind-protect
          (save-window-excursion
            (delete-other-windows)
            (cl-letf (((symbol-function 'rsr/agent-sessions--live-entries) (lambda () entries)))
              (rsr/agent-sessions-list)
              (let ((side-win (selected-window)))
                (should (equal rsr/agent-sessions-buffer-name (buffer-name)))
                (should (eq 'left (window-parameter side-win 'window-side)))
                ;; Row in working view keeps point across both toggles.
                (goto-char (point-min))
                (search-forward "FocusRow")
                (beginning-of-line)
                (rsr/agent-sessions-toggle-dashboard-view)
                (should (eq side-win (selected-window)))
                (should (equal rsr/agent-sessions-working-view-buffer-name (buffer-name)))
                (should (eq 'working rsr/agent-sessions--view-filter))
                (should (equal "vt1" (oref (magit-current-section) value)))
                (rsr/agent-sessions-toggle-dashboard-view)
                (should (eq side-win (selected-window)))
                (should (equal rsr/agent-sessions-buffer-name (buffer-name)))
                (should-not rsr/agent-sessions--view-filter)
                (should (equal "vt1" (oref (magit-current-section) value)))
                ;; Workspace heading in working view keeps point.
                (goto-char (point-min))
                (search-forward "Focus")
                (beginning-of-line)
                (rsr/agent-sessions-toggle-dashboard-view)
                (should (eq 'rsr/agent-session-workspace (oref (magit-current-section) type)))
                (should (eql w1 (plist-get (oref (magit-current-section) value) :id)))
                ;; Row outside working view falls back to point-min.
                (rsr/agent-sessions-toggle-dashboard-view)
                (goto-char (point-min))
                (search-forward "OtherRow")
                (beginning-of-line)
                (rsr/agent-sessions-toggle-dashboard-view)
                (should (equal rsr/agent-sessions-working-view-buffer-name (buffer-name)))
                (should (= (point-min) (point))))))
        (dolist (b (list b1 b2
                         (get-buffer rsr/agent-sessions-buffer-name)
                         (get-buffer rsr/agent-sessions-working-view-buffer-name)))
          (when (buffer-live-p b) (kill-buffer b)))))))

;;;; emacs-share through the attachments core

(defmacro rsr/agent-sessions-test--with-share-sessions (sessions &rest body)
  "Run BODY with SESSIONS, an alist of terminal id to session plist, resolvable.
Both the terminal id and the plist's :agent-session-id find its session."
  (declare (indent 1) (debug t))
  `(cl-letf (((symbol-function 'rsr/agent-sessions--session-for-id)
              (lambda (id) (cdr (assoc id ,sessions))))
             ((symbol-function 'rsr/agent-sessions--session-for-agent-id)
              (lambda (id) (cdr (seq-find (lambda (s) (equal id (plist-get (cdr s) :agent-session-id)))
                                          ,sessions))))
             ((symbol-function 'rsr/agent-sessions--refresh-if-visible) #'ignore))
     ,@body))

(defun rsr/agent-sessions-test--attachments (key)
  "Rows (KIND TARGET LABEL CATEGORY READ-AT) of session KEY, by target."
  (sqlite-select (rsr/agent-sessions--db)
                 "SELECT kind, target, label, category, read_at FROM attachments
                   WHERE owner_kind = 'session' AND owner_key = ? ORDER BY target"
                 (list key)))

(ert-deftest rsr/agent-sessions-share-attach-folder-plans-is-a-plan-attachment ()
  "`emacs-share folder plans P' is a `plan' attachment, not unread."
  (rsr/agent-sessions-test--with-temp-db
    (let ((plans (file-name-as-directory (file-truename (make-temp-file "share-plans-" t))))
          (sessions (list (cons "t1" (list :agent-session-id "thread-1")))))
      (rsr/agent-sessions-test--with-share-sessions sessions
        (should (equal (format "Folder plans: %s" plans)
                       (rsr/agent-sessions-share-folder "t1" "plans" plans))))
      (should (equal (list (list "plan" (concat "file:" plans) nil "attachment" nil))
                     (rsr/agent-sessions-test--attachments "thread-1"))))))

(ert-deftest rsr/agent-sessions-share-attach-link-linear-is-an-issue ()
  (rsr/agent-sessions-test--with-temp-db
    (let ((sessions (list (cons "t1" (list :agent-session-id "thread-1")))))
      (rsr/agent-sessions-test--with-share-sessions sessions
        (should (equal "Linked linear: https://linear.app/x/issue/A-1"
                       (rsr/agent-sessions-share-link
                        "t1" "linear" "https://linear.app/x/issue/A-1" "A-1"))))
      (should (equal '(("issue" "https://linear.app/x/issue/A-1" "A-1" "attachment" nil))
                     (rsr/agent-sessions-test--attachments "thread-1"))))))

(ert-deftest rsr/agent-sessions-share-attach-link-to-is-unread-on-the-receiver ()
  "`link pr URL --to T' is an unread inbox row on T, with no snapshot."
  (rsr/agent-sessions-test--with-temp-db
    (let ((sessions (list (cons "sender" (list :agent-session-id "sender-thread"))
                          (cons "t2" (list :agent-session-id "receiver-thread")))))
      (rsr/agent-sessions-test--with-share-sessions sessions
        (should (string-prefix-p
                 "Linked pr:"
                 (rsr/agent-sessions-share-link "sender" "pr" "https://x/pull/1" "PR" "sender-thread" "t2"))))
      (should-not (rsr/agent-sessions-test--attachments "sender-thread"))
      (should (equal '(("pr" "https://x/pull/1" "PR" "inbox" nil))
                     (rsr/agent-sessions-test--attachments "receiver-thread")))
      (should-not (caar (sqlite-select (rsr/agent-sessions--db)
                                       "SELECT snapshot_key FROM attachments"))))))

(ert-deftest rsr/agent-sessions-share-attach-file-to-is-unread-with-a-snapshot ()
  "`attach file F --to T' is an unread inbox row on T whose versions are kept."
  (rsr/agent-sessions-test--with-temp-db
    (let ((source (file-truename (make-temp-file "share-attach-" nil ".md")))
          (sessions (list (cons "sender" (list :agent-session-id "sender-thread"))
                          (cons "t2" (list :agent-session-id "receiver-thread")))))
      (unwind-protect
          (rsr/agent-sessions-test--with-share-sessions sessions
            (rsr/agent-sessions-test--write-file source "v1\n")
            (should (equal (format "Attached file: file:%s" source)
                           (rsr/agent-sessions-share-attach
                            "sender" "file" source "notes" "sender-thread" "t2")))
            (should-not (rsr/agent-sessions-test--attachments "sender-thread"))
            (should (equal (list (list "file" (concat "file:" source) "notes" "inbox" nil))
                           (rsr/agent-sessions-test--attachments "receiver-thread")))
            (let ((snapshot (rsr/agent-sessions--file-snapshot-row
                             (list (list "session" "receiver-thread")) source)))
              (should (equal "v1\n" (with-temp-buffer
                                      (insert-file-contents (plist-get snapshot :current-path))
                                      (buffer-string))))))
        (delete-file source)))))

(ert-deftest rsr/agent-sessions-share-attach-file-without-to-is-an-attachment ()
  "`attach file F' without --to is a plain attachment of the caller, never
unread; `emacs-share file F' (the wrapper) stays an unread inbox row."
  (rsr/agent-sessions-test--with-temp-db
    (let ((source (file-truename (make-temp-file "share-attach-" nil ".md")))
          (other (file-truename (make-temp-file "share-inbox-" nil ".md")))
          (sessions (list (cons "t1" (list :agent-session-id "thread-1")))))
      (unwind-protect
          (rsr/agent-sessions-test--with-share-sessions sessions
            (should (string-prefix-p "Attached file:"
                                     (rsr/agent-sessions-share-attach "t1" "file" source "" "")))
            (should (string-prefix-p "Shared " (rsr/agent-sessions-share-file "t1" other "why")))
            (should (equal (sort (list (list "file" (concat "file:" source) nil "attachment" nil)
                                       (list "file" (concat "file:" other) "why" "inbox" nil))
                                 (lambda (a b) (string< (cadr a) (cadr b))))
                           (rsr/agent-sessions-test--attachments "thread-1")))
            ;; Only the inbox one has versions.
            (should (equal '((1))
                           (sqlite-select (rsr/agent-sessions--db)
                                          "SELECT COUNT(*) FROM shared_file_snapshots"))))
        (delete-file source) (delete-file other)))))

(ert-deftest rsr/agent-sessions-share-attach-two-spellings-are-one-row ()
  "The same plan folder as `~/…' and by its true name is one row."
  (rsr/agent-sessions-test--with-temp-db
    (let* ((home (file-name-as-directory (file-truename (make-temp-file "share-home-" t))))
           (process-environment (cons (concat "HOME=" home) process-environment))
           (plans (expand-file-name "Plans/task" home))
           (sessions (list (cons "t1" (list :agent-session-id "thread-1")))))
      (make-directory plans t)
      (rsr/agent-sessions-test--with-share-sessions sessions
        (rsr/agent-sessions-share-folder "t1" "plans" "~/Plans/task")
        (rsr/agent-sessions-share-folder "t1" "plans" plans)
        (rsr/agent-sessions-share-attach "t1" "plan" (concat "file:" plans "/") "" ""))
      (should (equal (list (list "plan" (concat "file:" plans "/") nil "attachment" nil))
                     (rsr/agent-sessions-test--attachments "thread-1"))))))

(ert-deftest rsr/agent-sessions-share-attach-code-follows-the-directory ()
  "`folder code D' is a `codebase' at a checkout's root and a `file' elsewhere."
  (rsr/agent-sessions-test--with-temp-db
    (rsr/agent-sessions-test--with-git-repo repo
      (let ((plain (file-name-as-directory (file-truename (make-temp-file "share-code-" t))))
            (repo (file-truename repo))
            (sessions (list (cons "t1" (list :agent-session-id "thread-1")))))
        (rsr/agent-sessions-test--with-share-sessions sessions
          (rsr/agent-sessions-share-folder "t1" "code" repo)
          (rsr/agent-sessions-share-folder "t1" "code" plain))
        (should (equal (sort (list (list "codebase" (concat "file:" repo))
                                   (list "file" (concat "file:" plain)))
                             (lambda (a b) (string< (cadr a) (cadr b))))
                       (mapcar (lambda (r) (list (nth 0 r) (nth 1 r)))
                               (rsr/agent-sessions-test--attachments "thread-1"))))))))

(ert-deftest rsr/agent-sessions-share-attach-refuses-bad-input ()
  (rsr/agent-sessions-test--with-temp-db
    (let ((sessions (list (cons "t1" (list :agent-session-id "thread-1")))))
      (rsr/agent-sessions-test--with-share-sessions sessions
        (should (string-prefix-p "Unknown kind `bogus'"
                                 (rsr/agent-sessions-share-attach "t1" "bogus" "/tmp" "" "")))
        (should (string-prefix-p "No such file: /no/such"
                                 (rsr/agent-sessions-share-attach "t1" "plan" "/no/such" "" "")))
        (should (string-prefix-p "Invalid link URL"
                                 (rsr/agent-sessions-share-attach "t1" "pr" "not a url" "" "")))
        (should (equal "No Emacs terminal registered for session id nobody"
                       (rsr/agent-sessions-share-attach "t1" "pr" "https://x/1" "" "" "nobody")))
        (should (equal "No Emacs agent session registered for agent id gone"
                       (rsr/agent-sessions-share-attach "t1" "pr" "https://x/1" "" "gone")))
        ;; A stale sender id never redirects to the terminal id's session.
        (should-not (rsr/agent-sessions-test--attachments "thread-1"))))))

;;;; `--to' accepts what `emacs-agent send --to' accepts

(defun rsr/agent-sessions-test--receiver-sessions ()
  "A sender and a receiver whose agent id is receiver-thread, terminal t2."
  (list (cons "sender" (list :agent-session-id "sender-thread"))
        (cons "t2" (list :agent-session-id "receiver-thread" :agent-type "claude"
                         :worktree-path "/tmp/r/"))))

(ert-deftest rsr/agent-sessions-share-attach-to-follows-a-stale-terminal-id ()
  "A child opened before an Emacs restart has the parent's old terminal id in
$EMACS_AGENT_PARENT; `--to' follows it to the session's current id as
`emacs-agent send --to' does, for `attach', `link' and `file'."
  (rsr/agent-sessions-test--with-temp-db
    (let ((sessions (rsr/agent-sessions-test--receiver-sessions))
          (source (file-truename (make-temp-file "share-stale-" nil ".md"))))
      (unwind-protect
          (rsr/agent-sessions-test--with-share-sessions sessions
            (cl-letf (((symbol-function 'rsr/agent-orchestration--resolve-recipient)
                       (lambda (address)
                         (and (equal address "old-1")
                              (list "t2" (cdr (assoc "t2" sessions)) nil)))))
              (should (string-prefix-p "Attached pr:"
                                       (rsr/agent-sessions-share-attach
                                        "sender" "pr" "https://x/pull/1" "" "" "old-1")))
              (should (string-prefix-p "Linked pr:"
                                       (rsr/agent-sessions-share-link
                                        "sender" "pr" "https://x/pull/2" "" "" "old-1")))
              (should (string-prefix-p "Shared "
                                       (rsr/agent-sessions-share-file
                                        "sender" source "" "" "old-1"))))
            (should-not (rsr/agent-sessions-test--attachments "sender-thread"))
            (should (equal '("inbox" "inbox" "inbox")
                           (mapcar (lambda (row) (nth 3 row)) (rsr/agent-sessions-test--attachments
                                            "receiver-thread")))))
        (delete-file source)))))

(ert-deftest rsr/agent-sessions-share-attach-to-takes-an-agent-session-link ()
  (rsr/agent-sessions-test--with-temp-db
    (let ((sessions (rsr/agent-sessions-test--receiver-sessions)))
      (rsr/agent-sessions-test--with-share-sessions sessions
        (should (string-prefix-p
                 "Attached pr:"
                 (rsr/agent-sessions-share-attach
                  "sender" "pr" "https://x/pull/1" "" ""
                  "agent-session:claude::receiver-thread::/tmp/r/")))
        (should (equal '(("pr" "https://x/pull/1" nil "inbox" nil))
                       (rsr/agent-sessions-test--attachments "receiver-thread")))))))

(ert-deftest rsr/agent-sessions-share-attach-to-takes-a-shells-durable-key ()
  "`keel:OWNER' names the shell the keel owner has under that id."
  (rsr/agent-sessions-test--with-temp-db
    (let ((sessions (rsr/agent-sessions-test--receiver-sessions)))
      (rsr/agent-sessions-test--with-share-sessions sessions
        (with-temp-buffer
          (setq-local rsr/agent-session-id "t2")
          (let ((pane (current-buffer)))
            (cl-letf (((symbol-function 'rsr/agent-keel--buffer-for-owner-id)
                       (lambda (owner) (and (equal owner "owner-7") pane))))
              (should (string-prefix-p
                       "Attached pr:"
                       (rsr/agent-sessions-share-attach
                        "sender" "pr" "https://x/pull/1" "" "" "keel:owner-7")))
              (should (equal "No Emacs terminal registered for session id keel:owner-8"
                             (rsr/agent-sessions-share-attach
                              "sender" "pr" "https://x/pull/1" "" "" "keel:owner-8"))))))
        (should (equal '(("pr" "https://x/pull/1" nil "inbox" nil))
                       (rsr/agent-sessions-test--attachments "receiver-thread")))))))

(ert-deftest rsr/agent-sessions-share-attach-to-refuses-a-session-that-would-revive ()
  "A receiver `emacs-agent send' would have to resume gets nothing from
`emacs-share': the thing would sit in a row nobody runs."
  (rsr/agent-sessions-test--with-temp-db
    (let ((sessions (rsr/agent-sessions-test--receiver-sessions)))
      (rsr/agent-sessions-test--with-share-sessions sessions
        (cl-letf (((symbol-function 'rsr/agent-orchestration--resolve-recipient)
                   (lambda (address) (list address (list :agent-session-id "gone") t))))
          (should (equal "Session gone-1 is not running"
                         (rsr/agent-sessions-share-attach
                          "sender" "pr" "https://x/pull/1" "" "" "gone-1"))))
        (should-not (rsr/agent-sessions-test--attachments "gone"))))))

(ert-deftest rsr/agent-sessions-share-file-to-ignores-the-senders-agent-id ()
  "A Codex child's own agent id never turns `file --to PARENT' back on the child,
whatever the shell passes: the summary is the parent's unread inbox row."
  (rsr/agent-sessions-test--with-temp-db
    (let ((sessions (rsr/agent-sessions-test--receiver-sessions))
          (source (file-truename (make-temp-file "share-sid-" nil ".md"))))
      (unwind-protect
          (rsr/agent-sessions-test--with-share-sessions sessions
            (should (string-prefix-p "Shared "
                                     (rsr/agent-sessions-share-file
                                      "sender" source "" "sender-thread" "t2")))
            (should-not (rsr/agent-sessions-test--attachments "sender-thread"))
            (should (equal '("inbox")
                           (mapcar (lambda (row) (nth 3 row))
                                   (rsr/agent-sessions-test--attachments "receiver-thread")))))
        (delete-file source)))))

;;;; `attach agent|terminal ID' stores what `C-c s A' stores

(defun rsr/agent-sessions-test--target-sessions ()
  "A caller t1, an agent at t2 and a keel shell (owner owner-9) at t3."
  (list (cons "t1" (list :agent-session-id "thread-1"))
        (cons "t2" (list :agent-session-id "thread-2" :agent-type "claude"
                         :worktree-path "/tmp/r"))
        (cons "t3" (list :owner-id "owner-9"))))

(ert-deftest rsr/agent-sessions-share-attach-agent-by-id-is-the-row-the-key-makes ()
  "`attach agent thread-2' and `C-c s A' on that agent are one row, which is
the `agent-session:' link `RET' opens, not the id as typed."
  (rsr/agent-sessions-test--with-temp-db
    (let ((sessions (rsr/agent-sessions-test--target-sessions)))
      (rsr/agent-sessions-test--with-share-sessions sessions
        (should (equal "Attached agent: agent-session:claude::thread-2::/tmp/r/"
                       (rsr/agent-sessions-share-attach "t1" "agent" "thread-2" "" "")))
        ;; By terminal id, and as the link itself: the same row again.
        (rsr/agent-sessions-share-attach "t1" "agent" "t2" "" "")
        (rsr/agent-sessions-share-attach
         "t1" "agent" "agent-session:claude::thread-2::/tmp/r/" "" "")
        ;; What the picker (`C-c s A') writes.
        (let ((thing (rsr/agent-attachments--session-thing (cdr (assoc "t2" sessions)))))
          (rsr/agent-attachments--attach (rsr/agent-attachments--owner 'session "thread-1")
                                         (plist-get thing :kind) (plist-get thing :target)))
        (should (equal '(("agent" "agent-session:claude::thread-2::/tmp/r/" nil "attachment" nil))
                       (rsr/agent-sessions-test--attachments "thread-1")))))))

(ert-deftest rsr/agent-sessions-share-attach-terminal-by-id-is-keyed-by-its-owner ()
  "A shell attached by its terminal id is `agent-terminal:keel:OWNER', the key
that outlives a restart, and one row with the same shell attached by key."
  (rsr/agent-sessions-test--with-temp-db
    (let ((sessions (rsr/agent-sessions-test--target-sessions)))
      (rsr/agent-sessions-test--with-share-sessions sessions
        (should (equal "Attached terminal: agent-terminal:keel:owner-9"
                       (rsr/agent-sessions-share-attach "t1" "terminal" "t3" "" "")))
        (rsr/agent-sessions-share-attach "t1" "terminal" "agent-terminal:keel:owner-9" "" "")
        (should (equal '(("terminal" "agent-terminal:keel:owner-9" nil "attachment" nil))
                       (rsr/agent-sessions-test--attachments "thread-1")))))))

(ert-deftest rsr/agent-sessions-share-attach-agent-unknown-is-refused ()
  (rsr/agent-sessions-test--with-temp-db
    (let ((sessions (rsr/agent-sessions-test--target-sessions)))
      (rsr/agent-sessions-test--with-share-sessions sessions
        (should (equal "No such agent: ghost"
                       (rsr/agent-sessions-share-attach "t1" "agent" "ghost" "" "")))
        (should (equal "No such terminal: ghost"
                       (rsr/agent-sessions-share-attach "t1" "terminal" "ghost" "" "")))
        (should-not (rsr/agent-sessions-test--attachments "thread-1"))))))

;;;; Short targets

(ert-deftest rsr/agent-sessions-share-attach-short-targets-do-not-crash ()
  "A target under five characters is attached or refused with a message, never
an `args-out-of-range' that emacsclient would report as an unreachable Emacs."
  (rsr/agent-sessions-test--with-temp-db
    (let ((sessions (rsr/agent-sessions-test--target-sessions)))
      (rsr/agent-sessions-test--with-share-sessions sessions
        (should (equal "Attached other: x"
                       (rsr/agent-sessions-share-attach "t1" "other" "x" "" "")))
        (should (equal "No such agent: "
                       (rsr/agent-sessions-share-attach "t1" "agent" "" "" "")))
        (should (equal "No such terminal: t9"
                       (rsr/agent-sessions-share-attach "t1" "terminal" "t9" "" "")))
        (should (equal '(("other" "x" nil "attachment" nil))
                       (rsr/agent-sessions-test--attachments "thread-1")))))))

;;;; Notes and agendas by `id:' link

(ert-deftest rsr/agent-sessions-share-attach-note-by-id-link ()
  "A heading the note picker found, `id:' link and all, is a note or an agenda
as it stands, not a missing file called `id:...'; `file:~/...' is expanded."
  (rsr/agent-sessions-test--with-temp-db
    (let* ((home (file-name-as-directory (file-truename (make-temp-file "share-home-" t))))
           (process-environment (cons (concat "HOME=" home) process-environment))
           (sessions (list (cons "t1" (list :agent-session-id "thread-1")))))
      (with-temp-file (expand-file-name "n.org" home) (insert "* A\n"))
      (rsr/agent-sessions-test--with-share-sessions sessions
        (should (equal "Attached note: id:1234-abcd"
                       (rsr/agent-sessions-share-attach "t1" "note" "id:1234-abcd" "" "")))
        (should (equal "Attached agenda: id:5678-ef"
                       (rsr/agent-sessions-share-attach "t1" "agenda" "id:5678-ef" "" "")))
        (should (equal (format "Attached note: file:%sn.org" home)
                       (rsr/agent-sessions-share-attach "t1" "note" "file:~/n.org" "" "")))
        (should (string-prefix-p "No such file:"
                                 (rsr/agent-sessions-share-attach "t1" "note" "file:~/no.org" "" "")))
        ;; Only a note or an agenda is an Org id; a plan is a path.
        (should (string-prefix-p "No such file:"
                                 (rsr/agent-sessions-share-attach "t1" "plan" "id:1234-abcd" "" "")))
        (should (equal '(("note" "id:1234-abcd") ("agenda" "id:5678-ef"))
                       (mapcar (lambda (row) (list (nth 0 row) (nth 1 row)))
                               (seq-filter (lambda (row) (string-prefix-p "id:" (nth 1 row)))
                                           (rsr/agent-sessions-test--attachments "thread-1")))))))))

;;;; Registering a folder already attached as something else

(ert-deftest rsr/agent-sessions-share-folder-plans-retypes-an-attached-folder ()
  "A folder attached as a `file' and then registered as a plan folder is a
plan: the child and review keys see it.  The last word on what it is wins."
  (rsr/agent-sessions-test--with-temp-db
    (let ((plans (file-name-as-directory (file-truename (make-temp-file "share-retype-" t))))
          (sessions (list (cons "t1" (list :agent-session-id "thread-1")))))
      (rsr/agent-sessions-test--with-share-sessions sessions
        (rsr/agent-sessions-share-attach "t1" "file" plans "" "")
        (should (equal "file" (car (car (rsr/agent-sessions-test--attachments "thread-1")))))
        (should (equal (format "Folder plans: %s" plans)
                       (rsr/agent-sessions-share-folder "t1" "plans" plans)))
        (should (equal (list (list "plan" (concat "file:" plans) nil "attachment" nil))
                       (rsr/agent-sessions-test--attachments "thread-1")))
        (should (equal (list (directory-file-name plans))
                       (mapcar #'directory-file-name
                               (rsr/agent-workflow--attached-plans
                                (cdr (assoc "t1" sessions))))))
        (rsr/agent-sessions-share-attach "t1" "file" plans "" "")
        (should (equal '("file") (mapcar #'car (rsr/agent-sessions-test--attachments "thread-1"))))))))

(ert-deftest rsr/agent-attachments-attach-again-as-another-kind-says-so ()
  "Attaching the same thing as another kind changes the kind of its row, keeps
its label, and reports `retyped', which is neither a new row nor a repeat."
  (rsr/agent-sessions-test--with-temp-db
    (let ((dir (file-name-as-directory (file-truename (make-temp-file "retype-" t))))
          (sessions (list (cons "t1" (list :agent-session-id "thread-1")))))
      (rsr/agent-sessions-test--with-share-sessions sessions
        (rsr/agent-sessions-share-attach "t1" "file" dir "mine" "")
        (let* ((owner (rsr/agent-attachments--owner 'session "thread-1"))
               (again (rsr/agent-attachments--attach owner 'plan (concat "file:" dir) nil))
               (same (rsr/agent-attachments--attach owner 'plan (concat "file:" dir) nil)))
          (should (eq 'retyped (plist-get again :result)))
          (should (eq 'kept (plist-get same :result)))
          (should (equal (list (list "plan" (concat "file:" dir) "mine" "attachment" nil))
                         (rsr/agent-sessions-test--attachments "thread-1"))))))))

(ert-deftest rsr/agent-sessions-w-copies-the-session-link ()
  (let ((kill-ring nil)
        (session nil))
    (cl-letf (((symbol-function 'rsr/agent-sessions--session-at-point)
               (lambda () session)))
      (rsr/agent-sessions-copy-attachment)
      (should-not kill-ring)
      (setq session (list :agent-type "claude" :agent-session-id "abc"
                          :worktree-path "/tmp/repo/"))
      (rsr/agent-sessions-copy-attachment)
      (should (equal "agent-session:claude::abc::/tmp/repo/" (car kill-ring))))
    (should (eq (lookup-key rsr/agent-sessions-mode-map (kbd "w"))
                #'rsr/agent-sessions-copy-attachment))))

(ert-deftest rsr/agent-sessions-shared-autoload-cookies-each-mark-one-definition ()
  "No cookie is doubled, and the share entry points each keep theirs."
  (with-temp-buffer
    (insert-file-contents (locate-library "agent-sessions-shared.el"))
    (goto-char (point-min))
    (while (re-search-forward "^;;;###autoload\n;;;###autoload$" nil t)
      (ert-fail (format "doubled autoload cookie at line %d" (line-number-at-pos))))
    (dolist (fn '("rsr/agent-sessions-share-folder" "rsr/agent-sessions-share-history"))
      (goto-char (point-min))
      (should (re-search-forward (format "^;;;###autoload\n(defun %s " (regexp-quote fn)) nil t)))))

(ert-deftest rsr/agent-sessions-tests-delete-only-directories-they-made ()
  "No test deletes a directory derived from a global such as the database file."
  (dolist (file (directory-files (file-name-directory (locate-library "agent-sessions-test.el"))
                                 t "-test\\.el\\'"))
    (with-temp-buffer
      (insert-file-contents file)
      (goto-char (point-min))
      (when (search-forward (concat "(delete-directory " "(file-name-directory rsr/") nil t)
        (ert-fail (format "%s:%d deletes a directory derived from a global"
                          (file-name-nondirectory file) (line-number-at-pos)))))))

(ert-deftest rsr/agent-sessions-kill-agent-from-terminal-confirms-and-ends-once ()
  "`rsr/agent-sessions-kill-agent' in a terminal confirms once and calls `rsr/agent-sessions-end-terminal' once."
  (let* ((buf (generate-new-buffer " *ka-term*"))
         (rsr/agent-sessions (make-hash-table :test 'equal))
         (rsr/agent-session-id->buffer (make-hash-table :test 'equal))
         prompts ended)
    (unwind-protect
        (progn
          (with-current-buffer buf
            (setq-local rsr/agent-session-id "ka-t1")
            (setq-local rsr/agent-session-title "My Agent"))
          (puthash "ka-t1" (list :buffer buf :agent-session-id "sid-1" :status 'running)
                   rsr/agent-sessions)
          (puthash "ka-t1" buf rsr/agent-session-id->buffer)
          (cl-letf (((symbol-function 'rsr/agent-sessions--pick)
                     (lambda (&rest _) (ert-fail "picker should not run inside a terminal")))
                    ((symbol-function 'y-or-n-p)
                     (lambda (prompt) (push prompt prompts) t))
                    ((symbol-function 'rsr/agent-sessions-end-terminal)
                     (lambda (b) (push b ended) nil)))
            (with-current-buffer buf
              (rsr/agent-sessions-kill-agent)))
          (should (equal '("Kill My Agent? ") prompts))
          (should (equal (list buf) ended)))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest rsr/agent-sessions-kill-agent-from-dashboard-row-confirms-and-ends-once ()
  "`rsr/agent-sessions-kill-agent' on a dashboard row confirms once and calls `rsr/agent-sessions-end-terminal' once."
  (rsr/agent-sessions-test--with-temp-db
    (let* ((w (rsr/agent-workspace--create "Focus"))
           (b1 (generate-new-buffer " *ka-row-1*"))
           (b2 (generate-new-buffer " *ka-row-2*"))
           (s1 (list :buffer b1 :agent-session-id "sid-kr1" :status 'running))
           (s2 (list :buffer b2 :agent-session-id "sid-kr2" :status 'running))
           (rsr/agent-sessions-display-side nil)
           (rsr/agent-sessions (make-hash-table :test 'equal))
           (entries (list (list :id "kr1" :title "Row One" :session s1)
                          (list :id "kr2" :title "Row Two" :session s2)))
           prompts ended)
      (rsr/agent-workspace--member-set "sid-kr1" w)
      (rsr/agent-workspace--member-set "sid-kr2" w)
      (puthash "kr1" s1 rsr/agent-sessions)
      (puthash "kr2" s2 rsr/agent-sessions)
      (with-current-buffer b1 (setq-local rsr/agent-session-title "Row One"))
      (with-current-buffer b2 (setq-local rsr/agent-session-title "Row Two"))
      (unwind-protect
          (cl-letf (((symbol-function 'pop-to-buffer) #'ignore)
                    ((symbol-function 'rsr/agent-sessions--live-entries) (lambda () entries))
                    ((symbol-function 'rsr/agent-sessions--pick)
                     (lambda (&rest _) (ert-fail "picker should not run on a dashboard row")))
                    ((symbol-function 'y-or-n-p)
                     (lambda (prompt) (push prompt prompts) t))
                    ((symbol-function 'rsr/agent-sessions-end-terminal)
                     (lambda (b) (push b ended) nil)))
            (rsr/agent-sessions-list)
            (with-current-buffer rsr/agent-sessions-buffer-name
              (goto-char (point-min))
              (search-forward "Row One")
              (beginning-of-line)
              (rsr/agent-sessions-kill-agent))
            (should (equal '("Kill Row One? ") prompts))
            (should (equal (list b1) ended)))
        (dolist (b (list b1 b2 (get-buffer rsr/agent-sessions-buffer-name)))
          (when (buffer-live-p b) (kill-buffer b)))))))

(ert-deftest rsr/agent-sessions-kill-agent-picker-fallback-lists-live-across-workspaces ()
  "`rsr/agent-sessions-kill-agent' outside terminals/rows picks from live agents across all workspaces."
  (rsr/agent-sessions-test--with-temp-db
    (let* ((w1 (rsr/agent-workspace--create "Focus"))
           (w2 (rsr/agent-workspace--create "Other"))
           (folder (rsr/agent-sessions--folder-create "Maintainers" w2))
           (b1 (generate-new-buffer " *ka-p1*"))
           (b2 (generate-new-buffer " *ka-p2*"))
           (s1 (list :buffer b1 :agent-session-id "sid-kp1" :agent-type "claude" :status 'running))
           (s2 (list :buffer b2 :agent-session-id "sid-kp2" :agent-type "pi" :status 'needs-attention))
           (entries (list (list :id "kp1" :title "Live Focus" :session s1)
                          (list :id "kp2" :title "Live Other" :session s2)
                          (list :id "lost1" :title "Lost Row" :lost t
                                :session (list :buffer nil :status 'not-running :lost t))))
           (rsr/agent-sessions-icons t)
           prompts ended seen-cands)
      (rsr/agent-workspace--working-view-set w1 t)
      (rsr/agent-workspace--working-view-set w2 nil)
      (rsr/agent-workspace--member-set "sid-kp1" w1)
      (rsr/agent-workspace--member-set "sid-kp2" w2 (plist-get folder :id))
      (rsr/agent-workspace--member-set "keel:lost1" w1)
      (with-current-buffer b1 (setq-local rsr/agent-session-title "Live Focus"))
      (with-current-buffer b2 (setq-local rsr/agent-session-title "Live Other"))
      (unwind-protect
          (with-temp-buffer
            (cl-letf (((symbol-function 'rsr/agent-sessions--live-entries) (lambda () entries))
                      ((symbol-function 'rsr/agent-sessions--icon)
                       (lambda (&rest _) (ert-fail "Kill picker requested an icon")))
                      ((symbol-function 'rsr/agent-sessions--picker-consult-p) #'ignore)
                      ((symbol-function 'completing-read)
                       (lambda (_prompt table pred &rest _)
                         (setq seen-cands (all-completions "" table pred))
                         (let* ((metadata (completion-metadata "" table pred))
                                (affix (completion-metadata-get metadata 'affixation-function))
                                (row (car (funcall affix '("Live Other")))))
                           (should (eq (completion-metadata-get metadata 'category)
                                       'agent-live-session))
                           (should (equal row '("Live Other" "● " "  Maintainers  pi !")))
                           (should-not (get-text-property 0 'face (car row)))
                           (should (eq 'warning (get-text-property 0 'face (nth 1 row)))))
                         "Live Other"))
                      ((symbol-function 'y-or-n-p)
                       (lambda (prompt) (push prompt prompts) t))
                      ((symbol-function 'rsr/agent-sessions-end-terminal)
                       (lambda (b) (push b ended) nil)))
              (rsr/agent-sessions-kill-agent))
            (should (member "Live Focus" seen-cands))
            (should (member "Live Other" seen-cands))
            (should-not (member "Lost Row" seen-cands))
            (should (equal '("Kill Live Other? ") prompts))
            (should (equal (list b2) ended)))
        (mapc #'kill-buffer (list b1 b2))))))

(ert-deftest rsr/agent-sessions-kill-agent-decline-does-nothing ()
  "Declining the confirmation in `rsr/agent-sessions-kill-agent' leaves the terminal untouched."
  (let* ((buf (generate-new-buffer " *ka-decline*"))
         (rsr/agent-sessions (make-hash-table :test 'equal))
         (rsr/agent-session-id->buffer (make-hash-table :test 'equal))
         ended)
    (unwind-protect
        (progn
          (with-current-buffer buf
            (setq-local rsr/agent-session-id "ka-dec")
            (setq-local rsr/agent-session-title "Keep Alive")
            (add-hook 'kill-buffer-query-functions
                      (lambda () (ert-fail "kill-buffer-query-functions should not run on decline"))
                      nil t))
          (puthash "ka-dec" (list :buffer buf :agent-session-id "sid-dec" :status 'running)
                   rsr/agent-sessions)
          (puthash "ka-dec" buf rsr/agent-session-id->buffer)
          (cl-letf (((symbol-function 'y-or-n-p) (lambda (_) nil))
                    ((symbol-function 'rsr/agent-sessions-end-terminal)
                     (lambda (b) (push b ended) nil)))
            (with-current-buffer buf
              (rsr/agent-sessions-kill-agent)))
          (should-not ended)
          (should (buffer-live-p buf)))
      (when (buffer-live-p buf)
        (with-current-buffer buf
          (setq-local kill-buffer-query-functions nil))
        (let ((kill-buffer-query-functions nil))
          (kill-buffer buf))))))

(ert-deftest rsr/agent-sessions-kill-agent-uses-single-end-terminal-teardown ()
  "`rsr/agent-sessions-kill-agent' kills through `rsr/agent-sessions-end-terminal' without prompting twice."
  (let* ((buf (generate-new-buffer " *ka-real*"))
         (rsr/agent-sessions (make-hash-table :test 'equal))
         (rsr/agent-session-id->buffer (make-hash-table :test 'equal))
         (ask-count 0))
    (unwind-protect
        (progn
          (with-current-buffer buf
            (setq-local rsr/agent-session-id "ka-real")
            (setq-local rsr/agent-session-title "Real Kill")
            (add-hook 'kill-buffer-query-functions
                      (lambda () (ert-fail "teardown should not run kill-buffer-query-functions"))
                      nil t))
          (puthash "ka-real" (list :buffer buf :agent-session-id "sid-real" :status 'running)
                   rsr/agent-sessions)
          (puthash "ka-real" buf rsr/agent-session-id->buffer)
          (cl-letf (((symbol-function 'y-or-n-p)
                     (lambda (_) (setq ask-count (1+ ask-count)) t)))
            (with-current-buffer buf
              (rsr/agent-sessions-kill-agent)))
          (should (= 1 ask-count))
          (should-not (buffer-live-p buf)))
      (when (buffer-live-p buf)
        (with-current-buffer buf
          (setq-local kill-buffer-query-functions nil))
        (let ((kill-buffer-query-functions nil))
          (kill-buffer buf))))))

(defun rsr/agent-sessions-test--count-repo-reads (repo fn)
  "Call FN while counting `file-truename' and HEAD/.git/config reads for REPO.
Returns (TRUENAME-COUNT HEAD-COUNT CONFIG-COUNT)."
  (let ((truename-calls 0)
        (head-reads 0)
        (config-reads 0)
        (in-truename nil)
        (prefix (directory-file-name repo))
        (orig-truename (symbol-function 'file-truename))
        (orig-insert (symbol-function 'insert-file-contents)))
    (cl-letf (((symbol-function 'file-truename)
               (lambda (filename &rest args)
                 (if in-truename
                     (apply orig-truename filename args)
                   (unwind-protect
                       (progn
                         (setq in-truename t)
                         (when (string-prefix-p prefix (directory-file-name filename))
                           (cl-incf truename-calls))
                         (apply orig-truename filename args))
                     (setq in-truename nil)))))
              ((symbol-function 'insert-file-contents)
               (lambda (filename &rest args)
                 (cond
                  ((string-suffix-p "/HEAD" filename)
                   (cl-incf head-reads))
                  ((string-suffix-p "/.git/config" filename)
                   (cl-incf config-reads)))
                 (apply orig-insert filename args))))
      (funcall fn))
    (list truename-calls head-reads config-reads)))

(ert-deftest rsr/agent-sessions-file-memo-contract ()
  "Per-redraw memo caches within a binder, isolates tags, nests, and cleans up."
  (should-not rsr/agent-sessions--file-memo)
  (rsr/agent-sessions-test--with-git-repo repo
    (let ((expected-canon (file-name-as-directory (file-truename repo))))
      ;; Unbound: behaves as before and re-runs underlying work each call.
      (let ((counts (rsr/agent-sessions-test--count-repo-reads
                     repo
                     (lambda ()
                       (dotimes (_ 2)
                         (should (equal (rsr/agent-sessions--canonical-path repo)
                                        expected-canon))
                         (should (equal (rsr/agent-sessions--head-branch repo) "main"))
                         (should-not (rsr/agent-sessions--recorded-repo-name repo)))))))
        (should (equal counts '(2 2 2))))
      ;; Bound: each tag+argument computes once (even when the cached value is nil),
      ;; tags do not collide on the same path, and nested binders reuse the outer table.
      (let ((counts (rsr/agent-sessions-test--count-repo-reads
                     repo
                     (lambda ()
                       (rsr/agent-sessions--with-file-memo
                         (let ((outer rsr/agent-sessions--file-memo))
                           (should (hash-table-p outer))
                           (should (equal (rsr/agent-sessions--canonical-path repo)
                                          expected-canon))
                           (should (equal (rsr/agent-sessions--canonical-path repo)
                                          expected-canon))
                           (should (equal (rsr/agent-sessions--head-branch repo) "main"))
                           (should (equal (rsr/agent-sessions--head-branch repo) "main"))
                           (should-not (rsr/agent-sessions--recorded-repo-name repo))
                           (should-not (rsr/agent-sessions--recorded-repo-name repo))
                           (rsr/agent-sessions--with-file-memo
                             (should (eq rsr/agent-sessions--file-memo outer))
                             (should (equal (rsr/agent-sessions--head-branch repo) "main")))
                           (should (eq rsr/agent-sessions--file-memo outer))))))))
        (should (equal counts '(1 1 1)))))
    (should-not rsr/agent-sessions--file-memo)
    ;; Error inside the binder restores nil.
    (should-error
     (rsr/agent-sessions--with-file-memo
       (should rsr/agent-sessions--file-memo)
       (error "memo boom")))
    (should-not rsr/agent-sessions--file-memo)))

(ert-deftest rsr/agent-sessions-refresh-and-picker-use-file-memo ()
  "Render and picker memoize file reads per call, reread on next render, and unwind."
  (should-not rsr/agent-sessions--file-memo)
  (rsr/agent-sessions-test--with-temp-db
    (rsr/agent-sessions-test--with-git-repo repo
      (let* ((other-home (file-name-as-directory (make-temp-file "memo-home-" t)))
             (ws (rsr/agent-workspace--create "MemoWS" other-home))
             (folder (plist-get (rsr/agent-sessions--folder-create "Work" ws) :id))
             (buf1 (generate-new-buffer " *memo-s1*"))
             (buf2 (generate-new-buffer " *memo-s2*"))
             (dashboard (generate-new-buffer " *memo-dash*"))
             (rsr/agent-session-id->buffer (make-hash-table :test 'equal))
             (rsr/agent-sessions (make-hash-table :test 'equal))
             (rsr/agent-sessions-icons nil)
             (rsr/agent-sessions-worktree-label 'branch))
        (unwind-protect
            (progn
              (with-temp-file (expand-file-name ".git/config" repo)
                (insert "[agent-sessions]\n\trepo-name = DemoRepo\n"))
              (dolist (pair (list (cons "t1" buf1) (cons "t2" buf2)))
                (let ((id (car pair))
                      (buf (cdr pair))
                      (sid (concat "sid-" (car pair))))
                  (with-current-buffer buf
                    (setq default-directory repo)
                    (setq-local rsr/agent-session-id id)
                    (setq-local rsr/agent-session-title (concat "Agent " id)))
                  (puthash id buf rsr/agent-session-id->buffer)
                  (puthash id (list :buffer buf :agent-type "claude"
                                    :agent-session-id sid :status 'stopped
                                    :worktree-path repo :repo-root repo
                                    :repo "DemoRepo" :worktree "wt" :branch "main")
                           rsr/agent-sessions)
                  (rsr/agent-workspace--member-set sid ws folder)))
              (cl-letf (((symbol-function 'rsr/agent-sessions--foreground-command) #'ignore)
                        ((symbol-function 'rsr/agent-session--repo-info)
                         (lambda (_)
                           (list :repo "DemoRepo" :repo-root repo
                                 :worktree "wt" :worktree-path repo :branch "main"))))
                ;; 1. Within one render, each repo file lookup runs once.
                (let ((counts
                       (rsr/agent-sessions-test--count-repo-reads
                        repo
                        (lambda ()
                          (with-current-buffer dashboard
                            (rsr/agent-sessions-mode)
                            (rsr/agent-sessions--refresh))))))
                  (should (equal counts '(1 1 1)))
                  (should-not rsr/agent-sessions--file-memo)
                  (with-current-buffer dashboard
                    (should (string-match-p "@DemoRepo:main" (buffer-string)))))
                ;; 2. Changing HEAD and git config between renders is visible immediately on the next render.
                (with-temp-file (expand-file-name ".git/HEAD" repo)
                  (insert "ref: refs/heads/next-branch\n"))
                (with-temp-file (expand-file-name ".git/config" repo)
                  (insert "[agent-sessions]\n\trepo-name = NextRepo\n"))
                (let ((counts
                       (rsr/agent-sessions-test--count-repo-reads
                        repo
                        (lambda ()
                          (with-current-buffer dashboard
                            (rsr/agent-sessions--refresh))))))
                  (should (equal counts '(1 1 1)))
                  (should-not rsr/agent-sessions--file-memo)
                  (with-current-buffer dashboard
                    (should (string-match-p "@NextRepo:next-branch" (buffer-string)))))
                ;; 3. Error inside `--refresh' still leaves the memo unbound.
                (cl-letf (((symbol-function 'rsr/agent-sessions--build-tree)
                           (lambda (&rest _) (error "render failure"))))
                  (with-current-buffer dashboard
                    (should-error (rsr/agent-sessions--refresh)))
                  (should-not rsr/agent-sessions--file-memo))
                ;; 4. `--picker-entries' binds and reuses the memo for its duration.
                (let (picker-memo
                      (orig-build-tree (symbol-function 'rsr/agent-sessions--build-tree)))
                  (cl-letf (((symbol-function 'rsr/agent-sessions--build-tree)
                             (lambda (entries)
                               (setq picker-memo rsr/agent-sessions--file-memo)
                               (funcall orig-build-tree entries))))
                    (let ((counts
                           (rsr/agent-sessions-test--count-repo-reads
                            repo
                            (lambda ()
                              (should (= 2 (length (rsr/agent-sessions--picker-entries))))))))
                      (should (hash-table-p picker-memo))
                      (should (equal counts '(1 1 1)))
                      (should-not rsr/agent-sessions--file-memo)))
                  (cl-letf (((symbol-function 'rsr/agent-sessions--build-tree)
                             (lambda (&rest _) (error "picker failure"))))
                    (should-error (rsr/agent-sessions--picker-entries))
                    (should-not rsr/agent-sessions--file-memo)))))
          (mapc #'kill-buffer (list buf1 buf2 dashboard))
          (delete-directory other-home t))))))

(defun rsr/agent-hook-test--notify-event (id event &optional sid dir)
  "Send hook EVENT for terminal ID with optional agent SID and CWD DIR."
  (let ((file (make-temp-file "agent-hook-debounce-")))
    (with-temp-file file
      (insert (json-serialize
               (let ((payload (make-hash-table :test 'equal)))
                 (puthash "hook_event_name" event payload)
                 (puthash "session_id" (or sid "sid-debounce") payload)
                 (when dir (puthash "cwd" dir payload))
                 payload))))
    (rsr/agent-hook-notify id "claude" file)))

(defun rsr/agent-hook-test--flush-timer ()
  "Wait until any pending hook refresh timer has fired."
  (let ((deadline (+ (float-time) 1.0)))
    (while (and rsr/agent-sessions--hook-refresh-timer
                (< (float-time) deadline))
      (sleep-for 0.005))))

(defmacro rsr/agent-hook-test--with-fake-clock (advance-sym scheduled-sym &rest body)
  "Run BODY with hook-redraw `run-at-time' driven by a millisecond clock.
ADVANCE-SYM is bound to a function (DELTA-MS) that advances the clock by
DELTA-MS milliseconds and fires due live timers in `timer-list'.
When SCHEDULED-SYM is non-nil, it is bound to the list of scheduled
timer plists (newest first).  Calls to `run-at-time' for functions other
than `rsr/agent-sessions--flush-hook-refresh' pass through to the real
`run-at-time'."
  (declare (indent 2) (debug t))
  (let ((now (cl-gensym "now-"))
        (queue (cl-gensym "queue-"))
        (orig (cl-gensym "orig-")))
    `(let ((,now 0)
           (,queue nil)
           (,orig (symbol-function 'run-at-time))
           (timer-list nil)
           ,@(when scheduled-sym `((,scheduled-sym nil))))
       (cl-letf (((symbol-function 'run-at-time)
                  (lambda (delay repeat fn &rest args)
                    (if (eq fn #'rsr/agent-sessions--flush-hook-refresh)
                        (let* ((tm (timer-create))
                               (fire-ms (+ ,now (round (* 1000 delay))))
                               (entry (list :delay delay :fire-ms fire-ms
                                            :fn fn :args args :timer tm)))
                          (timer-set-function tm fn args)
                          (push tm timer-list)
                          (push entry ,queue)
                          ,@(when scheduled-sym `((push entry ,scheduled-sym)))
                          tm)
                      (apply ,orig delay repeat fn args)))))
         (let ((,advance-sym
                (lambda (delta-ms)
                  (let ((target (+ ,now delta-ms)))
                    (while
                        (let ((due
                               (car
                                (sort
                                 (seq-filter
                                  (lambda (entry)
                                    (and (<= (plist-get entry :fire-ms) target)
                                         (memq (plist-get entry :timer) timer-list)))
                                  ,queue)
                                 (lambda (a b)
                                   (< (plist-get a :fire-ms)
                                      (plist-get b :fire-ms)))))))
                          (when due
                            (setq ,now (plist-get due :fire-ms))
                            (setq timer-list (delq (plist-get due :timer) timer-list))
                            (setq ,queue (delq due ,queue))
                            (apply (plist-get due :fn) (plist-get due :args))
                            t)))
                    (setq ,now target)))))
           ,@body)))))

(ert-deftest rsr/agent-hook-burst-coalesces-redraws ()
  "A burst of hook events shares one wall-clock timer redraw."
  (rsr/agent-sessions-test--with-temp-db
    (let* ((dir (make-temp-file "hook-burst-" t))
           (term (generate-new-buffer " *hook-burst-term*"))
           (full (generate-new-buffer " *hook-burst-full*"))
           (working (generate-new-buffer " *hook-burst-working*"))
           (rsr/agent-sessions-buffer-name (buffer-name full))
           (rsr/agent-sessions-working-view-buffer-name (buffer-name working))
           (rsr/agent-session-id->buffer (make-hash-table :test 'equal))
           (rsr/agent-sessions (make-hash-table :test 'equal))
           (rsr/agent-session-notify-on-attention nil)
           (rsr/agent-sessions-hook-refresh-delay
            (default-toplevel-value 'rsr/agent-sessions-hook-refresh-delay))
           (rsr/agent-sessions-icons nil)
           (redraws 0))
      (unwind-protect
          (progn
            (with-current-buffer term
              (setq-local rsr/agent-session-id "t-burst")
              (setq default-directory (file-name-as-directory dir)))
            (dolist (b (list full working))
              (with-current-buffer b (rsr/agent-sessions-mode)))
            (rsr/agent-sessions-test--show full working)
            (puthash "t-burst" term rsr/agent-session-id->buffer)
            (cl-letf (((symbol-function 'rsr/agent-sessions--foreground-command)
                       (lambda (_) "claude"))
                      ((symbol-function 'rsr/agent-session--repo-info)
                       (lambda (_) (list :repo "r" :repo-root dir :worktree-path dir)))
                      ((symbol-function 'rsr/agent-sessions--detect-parent) #'ignore)
                      ((symbol-function 'rsr/agent-orchestration--hydrate) #'ignore)
                      ((symbol-function 'rsr/agent-orchestration-deliver) #'ignore)
                      ((symbol-function 'rsr/agent-sessions--refresh)
                       (lambda () (cl-incf redraws))))
              (rsr/agent-hook-test--with-fake-clock advance scheduled
                (rsr/agent-hook-test--notify-event "t-burst" "PreToolUse" "sid-b" dir)
                (rsr/agent-hook-test--notify-event "t-burst" "PostToolUse" "sid-b" dir)
                (rsr/agent-hook-test--notify-event "t-burst" "Stop" "sid-b" dir)
                (should (= 0 redraws))
                (should (= 1 (length scheduled)))
                (let ((entry (car scheduled)))
                  (should (equal (plist-get entry :delay)
                                 rsr/agent-sessions-hook-refresh-delay))
                  ;; Wall-clock timer (not idle), calling a named symbol, not a lambda.
                  (should (symbolp (plist-get entry :fn)))
                  (should (eq (plist-get entry :fn)
                              #'rsr/agent-sessions--flush-hook-refresh))
                  (should (timerp rsr/agent-sessions--hook-refresh-timer))
                  (should (memq rsr/agent-sessions--hook-refresh-timer timer-list))
                  (should-not (memq rsr/agent-sessions--hook-refresh-timer timer-idle-list)))
                (funcall advance 49)
                (should (= 0 redraws))
                (funcall advance 1)
                (should-not rsr/agent-sessions--hook-refresh-timer)
                ;; 1 flush -> 2 buffers redrawn once each.
                (should (= 2 redraws))
                ;; After flush, a subsequent event arms a new timer.
                (rsr/agent-hook-test--notify-event "t-burst" "UserPromptSubmit" "sid-b" dir)
                (should (= 2 (length scheduled)))
                (funcall advance 50)
                (should (= 4 redraws)))))
        (mapc #'kill-buffer (list term full working))
        (delete-directory dir t)))))

(ert-deftest rsr/agent-hook-real-timer-smoke ()
  "Smoke test that a real `run-at-time' wall-clock hook timer fires and redraws."
  (rsr/agent-sessions-test--with-temp-db
    (let* ((full (generate-new-buffer " *hook-smoke-full*"))
           (working (generate-new-buffer " *hook-smoke-working*"))
           (rsr/agent-sessions-buffer-name (buffer-name full))
           (rsr/agent-sessions-working-view-buffer-name (buffer-name working))
           (rsr/agent-sessions-hook-refresh-delay 0)
           (redraws 0))
      (unwind-protect
          (progn
            (dolist (b (list full working))
              (with-current-buffer b (rsr/agent-sessions-mode)))
            (rsr/agent-sessions-test--show full working)
            (cl-letf (((symbol-function 'rsr/agent-sessions--refresh)
                       (lambda () (cl-incf redraws))))
              (rsr/agent-hook-test--notify-event "missing" "PreToolUse")
              (rsr/agent-hook-test--notify-event "missing" "PostToolUse")
              (should (timerp rsr/agent-sessions--hook-refresh-timer))
              (should (memq rsr/agent-sessions--hook-refresh-timer timer-list))
              (should-not (memq rsr/agent-sessions--hook-refresh-timer timer-idle-list))
              (rsr/agent-hook-test--flush-timer)
              (should-not rsr/agent-sessions--hook-refresh-timer)
              (should (= 2 redraws))))
        (mapc #'kill-buffer (list full working))))))

(ert-deftest rsr/agent-hook-separate-events-beyond-delay-redraw-twice ()
  "Events separated by more than the delay each trigger one redraw."
  (rsr/agent-sessions-test--with-temp-db
    (let ((refreshes 0)
          (rsr/agent-sessions-hook-refresh-delay 0.05))
      (cl-letf (((symbol-function 'rsr/agent-sessions--refresh-if-visible)
                 (lambda (&rest _) (cl-incf refreshes))))
        (rsr/agent-hook-test--with-fake-clock advance scheduled
          (rsr/agent-hook-test--notify-event "missing" "PreToolUse")
          (should (= 0 refreshes))
          (should (= 1 (length scheduled)))
          (funcall advance 49)
          (should (= 0 refreshes))
          (funcall advance 1)
          (should (= 1 refreshes))
          (funcall advance 30)
          (rsr/agent-hook-test--notify-event "missing" "PostToolUse")
          (should (= 1 refreshes))
          (should (= 2 (length scheduled)))
          (funcall advance 50)
          (should (= 2 refreshes)))))))

(ert-deftest rsr/agent-hook-steady-stream-is-capped ()
  "A continuous stream of events redraws once per delay, pinned to the delay."
  (rsr/agent-sessions-test--with-temp-db
    (let ((refreshes 0)
          (rsr/agent-sessions-hook-refresh-delay 0.05))
      (cl-letf (((symbol-function 'rsr/agent-sessions--refresh-if-visible)
                 (lambda (&rest _) (cl-incf refreshes))))
        (rsr/agent-hook-test--with-fake-clock advance scheduled
          ;; 10 events at 10ms intervals (0..90ms) with a 50ms throttle:
          ;; events 1-5 (0..40ms) share the t=50ms timer;
          ;; at t=50ms the first flush runs, then events 6-10 (50..90ms)
          ;; share the t=100ms timer.
          (dotimes (i 10)
            (when (> i 0) (funcall advance 10))
            (rsr/agent-hook-test--notify-event "missing" "PreToolUse")
            (cond
             ((< i 5)
              (should (= 0 refreshes))
              (should (= 1 (length scheduled))))
             (t
              (should (= 1 refreshes))
              (should (= 2 (length scheduled))))))
          (funcall advance 9)
          (should (= 1 refreshes))
          (funcall advance 1)
          (should (= 2 refreshes))
          (should-not rsr/agent-sessions--hook-refresh-timer))))))

(ert-deftest rsr/agent-hook-synchronous-refresh-cancels-pending-timer ()
  "Synchronous `--refresh-if-visible' and `--refresh-all' cancel pending hook timers."
  (rsr/agent-sessions-test--with-temp-db
    (let* ((full (generate-new-buffer " *sync-cancel-full*"))
           (working (generate-new-buffer " *sync-cancel-working*"))
           (rsr/agent-sessions-buffer-name (buffer-name full))
           (rsr/agent-sessions-working-view-buffer-name (buffer-name working))
           (rsr/agent-sessions-hook-refresh-delay 0.05)
           (redraws 0))
      (unwind-protect
          (progn
            (dolist (b (list full working))
              (with-current-buffer b (rsr/agent-sessions-mode)))
            (rsr/agent-sessions-test--show full working)
            (cl-letf (((symbol-function 'rsr/agent-sessions--refresh)
                       (lambda () (cl-incf redraws))))
              (rsr/agent-hook-test--with-fake-clock advance nil
                ;; 1. `--refresh-if-visible' cancels the pending timer.
                (rsr/agent-hook-test--notify-event "missing" "PreToolUse")
                (should (timerp rsr/agent-sessions--hook-refresh-timer))
                (should (= 0 redraws))
                (rsr/agent-sessions--refresh-if-visible)
                (should-not rsr/agent-sessions--hook-refresh-timer)
                (should (= 2 redraws))
                (funcall advance 100)
                (should (= 2 redraws))
                ;; 2. `--refresh-all' also cancels the pending timer.
                (setq redraws 0)
                (rsr/agent-hook-test--notify-event "missing" "PostToolUse")
                (should (timerp rsr/agent-sessions--hook-refresh-timer))
                (with-current-buffer full
                  (rsr/agent-sessions--refresh-all))
                (should-not rsr/agent-sessions--hook-refresh-timer)
                (should (= 2 redraws))
                (funcall advance 100)
                (should (= 2 redraws)))))
        (mapc #'kill-buffer (list full working))))))

(ert-deftest rsr/agent-hook-side-effects-remain-synchronous ()
  "Status, attention edge, log, unread, and mail delivery run before the redraw."
  (rsr/agent-sessions-test--with-temp-db
    (let* ((dir (make-temp-file "hook-sync-" t))
           (term (generate-new-buffer " *hook-sync-term*"))
           (rsr/agent-session-id->buffer (make-hash-table :test 'equal))
           (rsr/agent-sessions (make-hash-table :test 'equal))
           (rsr/agent-session-notify-on-attention t)
           (rsr/agent-sessions-hook-refresh-delay 1.0)
           (alerts 0)
           (deliveries 0)
           (redraws 0))
      (unwind-protect
          (progn
            (with-current-buffer term
              (setq-local rsr/agent-session-id "t-sync")
              (setq default-directory (file-name-as-directory dir)))
            (puthash "t-sync" term rsr/agent-session-id->buffer)
            (let ((ws (rsr/agent-workspace--create "SyncWS" dir)))
              (rsr/agent-workspace--working-view-set ws t)
              (rsr/agent-workspace--set-current ws)
              (rsr/agent-workspace--member-set "t-sync" ws)
              (rsr/agent-attachments--attach (rsr/agent-attachments--owner 'session "t-sync")
                                             'file (expand-file-name "note.md" dir)
                                             "note" 'inbox))
            (cl-letf (((symbol-function 'rsr/agent-sessions--foreground-command)
                       (lambda (_) "claude"))
                      ((symbol-function 'rsr/agent-session--repo-info)
                       (lambda (_) (list :repo "r" :repo-root dir :worktree-path dir)))
                      ((symbol-function 'rsr/agent-sessions--detect-parent) #'ignore)
                      ((symbol-function 'rsr/agent-session--notify-attention)
                       (lambda (&rest _) (cl-incf alerts)))
                      ((symbol-function 'rsr/agent-orchestration-deliver)
                       (lambda (&rest _) (cl-incf deliveries)))
                      ((symbol-function 'rsr/agent-sessions--refresh-if-visible)
                       (lambda (&rest _) (cl-incf redraws))))
              (rsr/agent-hook-test--notify-event "t-sync" "UserPromptSubmit" "sid-sync" dir)
              (should (eq 'running (plist-get (gethash "t-sync" rsr/agent-sessions) :status)))
              (should (= 1 (caar (sqlite-select (rsr/agent-sessions--db)
                                                "SELECT count(*) FROM sessions"))))
              (should (= 1 (gethash (rsr/agent-attachments--owner 'session "sid-sync")
                                    (rsr/agent-attachments--unread-table) 0)))
              (rsr/agent-hook-test--notify-event "t-sync" "Stop" "sid-sync" dir)
              (rsr/agent-hook-test--notify-event "t-sync" "Stop" "sid-sync" dir)
              ;; All side effects happened immediately before the 1.0 s redraw timer fired.
              (should (= 0 redraws))
              (should (timerp rsr/agent-sessions--hook-refresh-timer))
              (should (eq 'needs-attention
                          (plist-get (gethash "t-sync" rsr/agent-sessions) :status)))
              (should (= 1 alerts))
              (should (= 3 deliveries))
              (should (= 1 (gethash (rsr/agent-attachments--owner 'session "sid-sync")
                                    (rsr/agent-attachments--unread-table) 0)))))
        (kill-buffer term)
        (delete-directory dir t)))))

(ert-deftest rsr/agent-hook-reload-preserves-pending-redraw ()
  "Reloading replaces a live hook timer with a fresh one and clears dead ones."
  (rsr/agent-sessions-test--with-temp-db
    (let ((refreshes 0)
          (rsr/agent-sessions-hook-refresh-delay 0.05))
      (cl-letf (((symbol-function 'rsr/agent-sessions--refresh-if-visible)
                 (lambda (&rest _) (cl-incf refreshes))))
        (rsr/agent-hook-test--with-fake-clock advance nil
          ;; 1. Live timer: reload cancels the old timer and schedules a fresh one.
          (rsr/agent-hook-test--notify-event "missing" "PreToolUse")
          (let ((tm1 rsr/agent-sessions--hook-refresh-timer))
            (should (timerp tm1))
            (should (memq tm1 timer-list))
            (rsr/agent-sessions--reload-hook-refresh)
            (let ((tm2 rsr/agent-sessions--hook-refresh-timer))
              (should-not (memq tm1 timer-list))
              (should (timerp tm2))
              (should-not (eq tm1 tm2))
              (should (memq tm2 timer-list)))
            (funcall advance 50)
            (should (= 1 refreshes))
            (should-not rsr/agent-sessions--hook-refresh-timer))
          ;; 2. Externally cancelled timer: reload clears it without rescheduling.
          (rsr/agent-hook-test--notify-event "missing" "PostToolUse")
          (let ((tm3 rsr/agent-sessions--hook-refresh-timer))
            (cancel-timer tm3)
            (rsr/agent-sessions--reload-hook-refresh)
            (should-not rsr/agent-sessions--hook-refresh-timer)
            (funcall advance 100)
            (should (= 1 refreshes))))))))

(ert-deftest rsr/agent-hook-cancelled-timer-reschedules ()
  "A hook timer cancelled from outside does not freeze subsequent hook redraws."
  (rsr/agent-sessions-test--with-temp-db
    (let ((refreshes 0)
          first second)
      (cl-letf (((symbol-function 'rsr/agent-sessions--refresh-if-visible)
                 (lambda (&rest _) (cl-incf refreshes))))
        (rsr/agent-hook-test--with-fake-clock advance nil
          (let ((rsr/agent-sessions-hook-refresh-delay 10))
            (rsr/agent-hook-test--notify-event "missing" "PreToolUse")
            (setq first rsr/agent-sessions--hook-refresh-timer)
            (should (timerp first))
            (should (memq first timer-list))
            ;; Cancel from outside (e.g. `list-timers' or `cancel-function-timers'):
            ;; the cancelled object is still `timerp', only no longer in `timer-list'.
            (cancel-timer first)
            (should (timerp first))
            (should-not (memq first timer-list)))
          (let ((rsr/agent-sessions-hook-refresh-delay 0))
            (rsr/agent-hook-test--notify-event "missing" "PostToolUse")
            (setq second rsr/agent-sessions--hook-refresh-timer)
            (should (timerp second))
            (should-not (eq second first))
            (should (memq second timer-list))
            (funcall advance 0)
            (should (= 1 refreshes))
            (should-not rsr/agent-sessions--hook-refresh-timer)))))))

(ert-deftest rsr/agent-hook-flush-surfaces-error-and-redraws-other-buffer ()
  "An error redrawing one dashboard buffer is surfaced and does not skip the other."
  (rsr/agent-sessions-test--with-temp-db
    (let* ((full (generate-new-buffer " *hook-err-full*"))
           (working (generate-new-buffer " *hook-err-working*"))
           (rsr/agent-sessions-buffer-name (buffer-name full))
           (rsr/agent-sessions-working-view-buffer-name (buffer-name working))
           (rsr/agent-sessions-hook-refresh-delay 0.05)
           (working-redraws 0)
           messages)
      (unwind-protect
          (progn
            (dolist (b (list full working))
              (with-current-buffer b (rsr/agent-sessions-mode)))
            (rsr/agent-sessions-test--show full working)
            (cl-letf* ((orig-msg (symbol-function 'message))
                       ((symbol-function 'message)
                        (lambda (fmt &rest args)
                          (when fmt (push (apply #'format fmt args) messages))
                          (apply orig-msg fmt args)))
                       ((symbol-function 'rsr/agent-sessions--refresh)
                        (lambda ()
                          (if (eq (current-buffer) full)
                              (error "boom")
                            (cl-incf working-redraws)))))
              (rsr/agent-hook-test--with-fake-clock advance nil
                (let ((debug-on-error nil))
                  (rsr/agent-hook-test--notify-event "missing" "PreToolUse")
                  (funcall advance 50))
                (should-not rsr/agent-sessions--hook-refresh-timer)
                (should (= 1 working-redraws))
                (should (seq-find (lambda (m)
                                    (and (string-search (buffer-name full) m)
                                         (string-search "boom" m)))
                                  messages)))))
        (mapc #'kill-buffer (list full working))))))

(ert-deftest rsr/agent-hook-delay-guards-non-numbers ()
  "Non-number or negative hook refresh delays do not signal and clamp safely."
  (rsr/agent-sessions-test--with-temp-db
    (cl-letf (((symbol-function 'rsr/agent-sessions--refresh-if-visible) #'ignore))
      (rsr/agent-hook-test--with-fake-clock advance scheduled
        (dolist (spec '((nil . 0.05) ("fast" . 0.05) (-1 . 0)))
          (let ((rsr/agent-sessions-hook-refresh-delay (car spec)))
            (rsr/agent-hook-test--notify-event "missing" "PreToolUse")
            (should (equal (plist-get (car scheduled) :delay) (cdr spec)))
            (funcall advance 100)
            (should-not rsr/agent-sessions--hook-refresh-timer)))))))

(provide 'agent-sessions-test)
;;; agent-sessions-test.el ends here
