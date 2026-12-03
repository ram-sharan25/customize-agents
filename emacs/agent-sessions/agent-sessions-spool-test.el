;;; agent-sessions-spool-test.el --- Tests for the hook spool  -*- lexical-binding: t; -*-

(require 'ert)
(require 'cl-lib)
(require 'agent-sessions)
(require 'agent-sessions-spool)

(defun rsr/agent-sessions-spool-test--put (dir sub name content &optional age)
  "Write CONTENT to DIR/SUB/NAME, AGE seconds in the past; return its path."
  (let ((file (expand-file-name name (expand-file-name sub dir))))
    (make-directory (file-name-directory file) t)
    (with-temp-file file (insert content))
    (set-file-times file (time-subtract (current-time) (or age 0)))
    file))

(ert-deftest rsr/agent-sessions-spool-replays-in-order ()
  (let* ((dir (make-temp-file "spool-test-" t))
         (rsr/agent-sessions-spool-directory dir)
         (calls nil)
         ;; Written newest-name-first so only the times give the order.
         (c (rsr/agent-sessions-spool-test--put dir "hooks" "3-1.codex.aaaa" "{}" 0.1))
         (b (rsr/agent-sessions-spool-test--put dir "hooks" "2-1.pi.bbbb" "{}" 0.2))
         (a (rsr/agent-sessions-spool-test--put dir "hooks" "1-1.claude.cccc" "{}" 0.3)))
    (unwind-protect
        (cl-letf (((symbol-function 'rsr/agent-hook-notify)
                   (lambda (id agent file)
                     (push (list id agent file) calls)
                     (delete-file file))))
          (should (equal '(3 . 0) (rsr/agent-sessions-spool-replay)))
          (should (equal (nreverse calls)
                         (list (list "1-1" "claude" a)
                               (list "2-1" "pi" b)
                               (list "3-1" "codex" c))))
          (should-not (file-exists-p a))
          (should-not (file-exists-p b))
          (should-not (file-exists-p c)))
      (delete-directory dir t))))

(ert-deftest rsr/agent-sessions-spool-failing-event-goes-to-failed ()
  (let* ((dir (make-temp-file "spool-test-" t))
         (rsr/agent-sessions-spool-directory dir)
         (f (rsr/agent-sessions-spool-test--put dir "hooks" "1-1.claude.x" "{}")))
    (unwind-protect
        (cl-letf (((symbol-function 'rsr/agent-hook-notify)
                   (lambda (&rest _) (error "boom"))))
          (rsr/agent-sessions-spool-replay)
          (should-not (file-exists-p f))
          (should (file-exists-p (expand-file-name "failed/1-1.claude.x" dir))))
      (delete-directory dir t))))

(ert-deftest rsr/agent-sessions-spool-missing-dir-is-fine ()
  (let ((rsr/agent-sessions-spool-directory
         (expand-file-name "no-such-spool" temporary-file-directory)))
    (should (equal '(0 . 0) (rsr/agent-sessions-spool-replay)))))

(ert-deftest rsr/agent-sessions-spool-replay-resolves-alias ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (cl-letf (((symbol-function 'process-attributes) #'ignore))
        (let* ((wt (rsr/agent-keel-test--repo dir))
               (buf (rsr/agent-keel-test--first-reattach wt))
               (id (buffer-local-value 'rsr/agent-session-id buf)))
          (should-not (equal id "99999-7"))
          (puthash id (plist-put (copy-sequence (gethash id rsr/agent-sessions))
                                 :status 'stopped)
                   rsr/agent-sessions)
          (rsr/agent-sessions-spool-test--put
           rsr/agent-sessions-spool-directory "hooks" "99999-7.claude.x"
           (format "{\"hook_event_name\":\"Stop\",\"session_id\":\"sid-a\",\"cwd\":%S}" wt))
          (should (equal '(1 . 0) (rsr/agent-sessions-spool-replay)))
          (let ((entry (gethash id rsr/agent-sessions)))
            (should (eq (plist-get entry :status)
                        (rsr/agent-session--status-for "claude" "Stop")))
            (should (equal (plist-get entry :last-event) "Stop"))))))))

(provide 'agent-sessions-spool-test)
;;; agent-sessions-spool-test.el ends here

(ert-deftest rsr/agent-sessions-spool-delivers-mail ()
  (let* ((dir (make-temp-file "spool-test-" t))
         (rsr/agent-sessions-spool-directory dir)
         (enc (lambda (s) (base64-encode-string s t)))
         (content (concat (mapconcat enc '("1-2" "1-1" "status" "S" "B" "" "") "\n") "\n"))
         (f (rsr/agent-sessions-spool-test--put dir "mail" "m1" content))
         (calls nil)
         (result "Sent status to 1-1"))
    (unwind-protect
        (cl-letf (((symbol-function 'rsr/agent-orchestration-send)
                   (lambda (&rest args) (push args calls) result)))
          (should (equal '(0 . 1) (rsr/agent-sessions-spool-replay)))
          (should (equal calls '(("1-2" "1-1" "status" "S" "B" "" ""))))
          (should-not (file-exists-p f))
          (setq result "No live or resumable agent session for recipient 1-1")
          (setq f (rsr/agent-sessions-spool-test--put dir "mail" "m2" content))
          (rsr/agent-sessions-spool-replay)
          (should-not (file-exists-p f))
          (should (file-exists-p (expand-file-name "failed/m2" dir))))
      (delete-directory dir t))))

(ert-deftest rsr/agent-sessions-spool-leaves-files-being-written ()
  "A name reserved but not yet filled is not read as a short, failed file."
  (let* ((dir (make-temp-file "spool-test-" t))
         (rsr/agent-sessions-spool-directory dir)
         (h (rsr/agent-sessions-spool-test--put dir "hooks" "1-1.claude.x" ""))
         (m (rsr/agent-sessions-spool-test--put dir "mail" "m.x" ""))
         ;; Reserved long ago by a writer that died: dropped.
         (old (rsr/agent-sessions-spool-test--put dir "mail" "m.old" "" 120))
         (said nil))
    (unwind-protect
        (cl-letf (((symbol-function 'rsr/agent-hook-notify)
                   (lambda (&rest _) (error "replayed an empty event")))
                  ((symbol-function 'rsr/agent-orchestration-send)
                   (lambda (&rest _) (error "delivered an empty mail")))
                  ((symbol-function 'message)
                   (lambda (fmt &rest args) (push (apply #'format fmt args) said))))
          (should (equal '(0 . 0) (rsr/agent-sessions-spool-replay)))
          (should (file-exists-p h))
          (should (file-exists-p m))
          (should-not (file-exists-p old))
          (should-not (file-directory-p (expand-file-name "failed" dir)))
          ;; What is in failed/ is said at the replay, not left unseen.
          (rsr/agent-sessions-spool-test--put dir "failed" "m.bad" "x")
          (rsr/agent-sessions-spool-replay)
          (should (seq-find (lambda (s) (string-search "1 file(s) in" s)) said)))
      (delete-directory dir t))))
