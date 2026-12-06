;;; agent-orchestration-kill-test.el --- Tests for `emacs-agent kill'  -*- lexical-binding: t; -*-

;; The workers here are real keel panes on the fake owner of
;; agent-sessions-keel-test.el, spawned the way `emacs-agent spawn' does, and
;; their reports go through `rsr/agent-orchestration-send', so what the kill
;; reads (the mail record, the worktree, the coordinator tag) is what a run
;; writes.

(require 'ert)
(require 'agent-sessions)
(require 'agent-sessions-keel-test)

(defun rsr/agent-kill-test--git-dir (parent name)
  "Make NAME in PARENT a git checkout with one commit; return its directory."
  (let ((dir (file-name-as-directory (expand-file-name name parent))))
    (make-directory dir t)
    (let ((default-directory dir))
      (dolist (args '(("init" "-q") ("config" "user.email" "t@example.org")
                      ("config" "user.name" "T")
                      ("commit" "-q" "--allow-empty" "-m" "start")))
        (should (zerop (apply #'process-file "git" nil nil nil args)))))
    dir))

(defun rsr/agent-kill-test--dirty (dir)
  "Leave an untracked file in the checkout DIR."
  (with-temp-file (expand-file-name "wip.txt" dir) (insert "half done\n")))

(defun rsr/agent-kill-test--worker (coordinator-id dir)
  "Spawn a worker of COORDINATOR-ID in DIR; return its terminal id."
  (let ((result (rsr/agent-orchestration-spawn
                 coordinator-id "claude" dir (format "work in %s" dir) "" "")))
    (should (string-prefix-p "Spawned" result))
    (string-match "\\`Spawned \\(\\S-+\\)" result)
    (match-string 1 result)))

(defun rsr/agent-kill-test--report (worker-id coordinator-id type)
  "Mail of TYPE from WORKER-ID to COORDINATOR-ID."
  (should (string-prefix-p
           "Sent"
           (rsr/agent-orchestration-send
            worker-id coordinator-id type (capitalize type) "ok" "" ""))))

(defun rsr/agent-kill-test--live-p (id)
  "Non-nil when terminal ID still has a live buffer."
  (buffer-live-p (gethash id rsr/agent-session-id->buffer)))

(defmacro rsr/agent-kill-test--with-run (&rest body)
  "Run BODY with a coordinator `coord' (its id) and checkouts under `dir'.
Binds `coord', `coord-buf' and `dir'; the owner and database are the fake's."
  (declare (indent 0) (debug t))
  `(rsr/agent-keel-test--with-ghostel
     (rsr/agent-keel-test--with-fake-owner
       (cl-letf (((symbol-function 'process-attributes) #'ignore)
                 ((symbol-function 'rsr/agent-orchestration--ensure-trusted) #'ignore)
                 ((symbol-function 'rsr/agent-orchestration--write-brief)
                  (lambda (&rest _) "/tmp/kill-test-brief.md")))
         (let* ((coord-buf (rsr/agent-keel-test--open
                            (rsr/agent-kill-test--git-dir dir "coordinator")))
                (coord (buffer-local-value 'rsr/agent-session-id coord-buf)))
           ,@body)))))

(ert-deftest rsr/agent-orchestration-kill-done-worker-leaves-nothing ()
  "A done worker's buffer, row and keel record go, through `member-ended'."
  (rsr/agent-kill-test--with-run
    (let* ((wt (rsr/agent-kill-test--git-dir dir "w1"))
           (worker (rsr/agent-kill-test--worker coord wt))
           (buf (gethash worker rsr/agent-session-id->buffer))
           (key (rsr/agent-keel--owner-key (buffer-local-value 'rsr/agent-keel--id buf)))
           (ended (symbol-function 'rsr/agent-workspace--member-ended))
           (refreshes 0) member-ended-keys)
      (should (rsr/agent-workspace--member key))
      (rsr/agent-kill-test--report worker coord "done")
      (cl-letf (((symbol-function 'rsr/agent-workspace--member-ended)
                 (lambda (k title) (push k member-ended-keys) (funcall ended k title)))
                ((symbol-function 'rsr/agent-sessions--refresh-if-visible)
                 (let ((orig (symbol-function 'rsr/agent-sessions--refresh-if-visible)))
                   (lambda (&rest args) (cl-incf refreshes) (apply orig args)))))
        (let ((out (rsr/agent-orchestration-kill coord worker nil)))
          (should (string-prefix-p "Killed" out))))
      (should-not (buffer-live-p buf))
      (should-not (rsr/agent-kill-test--live-p worker))
      (should (equal (list key) member-ended-keys))
      (should-not (rsr/agent-workspace--member key))
      (should-not (seq-find (lambda (e) (equal (plist-get e :id) worker))
                            (rsr/agent-sessions--live-entries)))
      (should (> refreshes 0))
      ;; The process is ended and the owner told to forget it.
      (let ((kills (rsr/agent-keel-test--kills)))
        (should (= 1 (length kills)))
        (should (eq t (alist-get 'forget (car kills)))))
      (should (eql 1 (plist-get (rsr/agent-keel--recorded
                                 (string-remove-prefix "keel:" key))
                                :ended)))
      ;; Its coordinator is untouched.
      (should (buffer-live-p coord-buf)))))

(ert-deftest rsr/agent-orchestration-kill-refuses-unfinished-dirty-worker ()
  (rsr/agent-kill-test--with-run
    (let* ((wt (rsr/agent-kill-test--git-dir dir "w1"))
           (worker (rsr/agent-kill-test--worker coord wt))
           (buf (gethash worker rsr/agent-session-id->buffer)))
      (rsr/agent-kill-test--dirty wt)
      (let ((out (rsr/agent-orchestration-kill coord worker nil)))
        (should (string-prefix-p "Refusing" out))
        (should (string-match-p "done" out))
        (should-not (string-search "\n" (string-trim out))))
      (should (buffer-live-p buf))
      (should-not (rsr/agent-keel-test--kills))
      ;; A status is not a done.
      (rsr/agent-kill-test--report worker coord "status")
      (should (string-prefix-p "Refusing" (rsr/agent-orchestration-kill coord worker nil)))
      (should (buffer-live-p buf)))))

(ert-deftest rsr/agent-orchestration-kill-force-ends-unfinished-dirty-worker ()
  (rsr/agent-kill-test--with-run
    (let* ((wt (rsr/agent-kill-test--git-dir dir "w1"))
           (worker (rsr/agent-kill-test--worker coord wt))
           (buf (gethash worker rsr/agent-session-id->buffer)))
      (rsr/agent-kill-test--dirty wt)
      (should (string-prefix-p "Killed" (rsr/agent-orchestration-kill coord worker t)))
      (should-not (buffer-live-p buf))
      (should (= 1 (length (rsr/agent-keel-test--kills)))))))

(ert-deftest rsr/agent-orchestration-kill-takes-a-clean-worker-with-no-done ()
  "The refusal is for a worker with neither a done nor a clean tree."
  (rsr/agent-kill-test--with-run
    (let* ((wt (rsr/agent-kill-test--git-dir dir "w1"))
           (worker (rsr/agent-kill-test--worker coord wt)))
      (should (string-prefix-p "Killed" (rsr/agent-orchestration-kill coord worker nil)))
      (should-not (rsr/agent-kill-test--live-p worker)))))

(ert-deftest rsr/agent-orchestration-kill-takes-a-done-worker-with-a-dirty-tree ()
  (rsr/agent-kill-test--with-run
    (let* ((wt (rsr/agent-kill-test--git-dir dir "w1"))
           (worker (rsr/agent-kill-test--worker coord wt)))
      (rsr/agent-kill-test--dirty wt)
      (rsr/agent-kill-test--report worker coord "done")
      (should (string-prefix-p "Killed" (rsr/agent-orchestration-kill coord worker nil))))))

(ert-deftest rsr/agent-orchestration-kill-never-the-caller ()
  (rsr/agent-kill-test--with-run
    (dolist (force '(nil t))
      (let ((out (rsr/agent-orchestration-kill coord coord force)))
        (should (string-prefix-p "Refusing" out))
        (should (string-match-p "your own" out)))
      (should (buffer-live-p coord-buf)))
    (should-not (rsr/agent-keel-test--kills))))

(ert-deftest rsr/agent-orchestration-kill-not-a-worker-of-this-coordinator ()
  "A shell of the user's, and another coordinator's worker, need --force."
  (rsr/agent-kill-test--with-run
    (let* ((shell-buf (rsr/agent-keel-test--open
                       (rsr/agent-kill-test--git-dir dir "shell")))
           (shell (buffer-local-value 'rsr/agent-session-id shell-buf))
           (other-buf (rsr/agent-keel-test--open
                       (rsr/agent-kill-test--git-dir dir "other")))
           (other (buffer-local-value 'rsr/agent-session-id other-buf))
           (theirs (rsr/agent-kill-test--worker
                    other (rsr/agent-kill-test--git-dir dir "theirs"))))
      (dolist (id (list shell theirs))
        (let ((out (rsr/agent-orchestration-kill coord id nil)))
          (should (string-prefix-p "Refusing" out))
          (should (string-match-p "worker" out)))
        (should (rsr/agent-kill-test--live-p id)))
      (should-not (rsr/agent-keel-test--kills))
      (should (string-prefix-p "Killed" (rsr/agent-orchestration-kill coord shell t)))
      (should-not (buffer-live-p shell-buf))
      (should (rsr/agent-kill-test--live-p theirs)))))

(ert-deftest rsr/agent-orchestration-kill-unknown-address ()
  (rsr/agent-kill-test--with-run
    (should (string-prefix-p "No live" (rsr/agent-orchestration-kill coord "nope-1" nil)))
    (should (string-prefix-p "No Emacs terminal"
                             (rsr/agent-orchestration-kill "nope-2" coord nil)))))

(ert-deftest rsr/agent-orchestration-kill-by-durable-id ()
  "The agent's own session id addresses the worker, as `send --to' reads it."
  (rsr/agent-kill-test--with-run
    (let* ((wt (rsr/agent-kill-test--git-dir dir "w1"))
           (worker (rsr/agent-kill-test--worker coord wt))
           (buf (gethash worker rsr/agent-session-id->buffer)))
      (rsr/agent-keel-test--hook worker "SessionStart" "durable-sid")
      (rsr/agent-kill-test--report worker coord "done")
      (should (string-prefix-p
               "Killed" (rsr/agent-orchestration-kill coord "durable-sid" nil)))
      (should-not (buffer-live-p buf)))))

(ert-deftest rsr/agent-orchestration-kill-says-so-when-the-owner-cannot-end-it ()
  "An unreachable owner would make the kill only a detach; nothing is killed."
  (rsr/agent-kill-test--with-run
    (let* ((wt (rsr/agent-kill-test--git-dir dir "w1"))
           (worker (rsr/agent-kill-test--worker coord wt))
           (buf (gethash worker rsr/agent-session-id->buffer)))
      (rsr/agent-kill-test--report worker coord "done")
      (cl-letf (((symbol-function 'rsr/agent-keel-reachable-p) (lambda () nil)))
        (let ((out (rsr/agent-orchestration-kill coord worker nil)))
          (should (string-prefix-p "Refusing" out))
          (should (string-match-p "owner" out))))
      (should (buffer-live-p buf)))))

(ert-deftest rsr/agent-orchestration-kill-done-picks-only-eligible-workers ()
  (rsr/agent-kill-test--with-run
    (let* ((clean (rsr/agent-kill-test--worker
                   coord (rsr/agent-kill-test--git-dir dir "clean")))
           (dirty-wt (rsr/agent-kill-test--git-dir dir "dirty"))
           (dirty (rsr/agent-kill-test--worker coord dirty-wt))
           (working (rsr/agent-kill-test--worker
                     coord (rsr/agent-kill-test--git-dir dir "working")))
           (resumed (rsr/agent-kill-test--worker
                     coord (rsr/agent-kill-test--git-dir dir "resumed")))
           (other-buf (rsr/agent-keel-test--open
                       (rsr/agent-kill-test--git-dir dir "other")))
           (other (buffer-local-value 'rsr/agent-session-id other-buf))
           (theirs (rsr/agent-kill-test--worker
                    other (rsr/agent-kill-test--git-dir dir "theirs"))))
      (rsr/agent-kill-test--dirty dirty-wt)
      (dolist (id (list clean dirty resumed theirs))
        (rsr/agent-kill-test--report id (if (equal id theirs) other coord) "done"))
      ;; Reported done, then went on: its last word is a status.
      (rsr/agent-kill-test--report resumed coord "status")
      (let ((out (rsr/agent-orchestration-kill-done coord)))
        (should (string-match-p (format "^killed %s" (regexp-quote clean)) out))
        (should (string-match-p (format "^skipped %s.*not clean" (regexp-quote dirty)) out))
        (should (string-match-p (format "^skipped %s.*not sent done" (regexp-quote working)) out))
        (should (string-match-p (format "^skipped %s.*not sent done" (regexp-quote resumed)) out))
        (should-not (string-match-p (regexp-quote theirs) out))
        (should (string-match-p "killed 1, skipped 3" out)))
      (should-not (rsr/agent-kill-test--live-p clean))
      (dolist (id (list dirty working resumed theirs other coord))
        (should (rsr/agent-kill-test--live-p id)))
      (should (= 1 (length (rsr/agent-keel-test--kills)))))))

(ert-deftest rsr/agent-orchestration-kill-done-with-no-workers ()
  (rsr/agent-kill-test--with-run
    (let ((out (rsr/agent-orchestration-kill-done coord)))
      (should (string-match-p "killed 0, skipped 0" out)))))

(provide 'agent-orchestration-kill-test)
;;; agent-orchestration-kill-test.el ends here
