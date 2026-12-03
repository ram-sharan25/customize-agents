;;; agent-sessions-keel-move.el --- Move an agent between tmux and keel -*- lexical-binding: t -*-

;;; Commentary:

;; A program cannot change terminals, so a move ends the agent where it runs
;; and resumes its conversation from the log in a terminal of the other
;; backend.  What makes it the same agent is its own session id: notes,
;; folders, states, shared files and mail are keyed by that id and follow
;; without copying.  The title override, the parent (`:branched-from') and the
;; coordinator live on the buffer, so they are read before it goes and put on
;; the new one.  The new terminal has a new dashboard id: the old one becomes
;; its alias and its workers are pointed at the new one.  One question per
;; move; `rsr/agent-keel-move-all-from-tmux' takes every agent at rest.

;;; Code:

(require 'agent-sessions-keel)
(require 'agent-sessions-tmux)

(defvar rsr/agent-sessions-terminal)
(defvar rsr/agent-session-resume-commands)
(defvar rsr/agent-session-title-override)
(defvar rsr/agent-session--branched-from)
(declare-function rsr/agent-sessions--session-at-point "agent-sessions")
(declare-function rsr/agent-sessions--show-terminal "agent-sessions")
(declare-function rsr/agent-sessions--refresh-if-visible "agent-sessions")
(declare-function rsr/agent-session-start "agent-sessions")
(defvar rsr/agent-sessions)
(defvar rsr/agent-session-id->buffer)
(defvar rsr/agent-orchestration-coordinator)

(defcustom rsr/agent-keel-move-gap 3
  "Seconds between two agents when `rsr/agent-keel-move-all-from-tmux' moves many.
Each move starts an agent; a gap keeps them from all starting at once."
  :type 'number
  :group 'rsr/agent-sessions)

(defun rsr/agent-keel--move-of-session (session)
  "What a move needs to know about SESSION, as a plist, or nil when it has no
resumable agent.  Keys: :id (its dashboard id), :buffer, :agent-type (a
symbol), :agent-session-id, :worktree-path, :title (the title override),
:branched-from and :coordinator."
  (let* ((buf (plist-get session :buffer))
         (sid (plist-get session :agent-session-id))
         (type (plist-get session :agent-type))
         (type (if (stringp type) (intern type) type)))
    (when (and (buffer-live-p buf) sid
               (alist-get type rsr/agent-session-resume-commands))
      (list :id (buffer-local-value 'rsr/agent-session-id buf)
            :buffer buf :agent-type type :agent-session-id sid
            :worktree-path (or (plist-get session :worktree-path)
                               (buffer-local-value 'default-directory buf))
            :title (buffer-local-value 'rsr/agent-session-title-override buf)
            :branched-from (or (plist-get session :branched-from)
                               (buffer-local-value 'rsr/agent-session--branched-from buf))
            :coordinator (buffer-local-value 'rsr/agent-orchestration-coordinator buf)))))

(defun rsr/agent-keel--session-at-point-for-move ()
  "The dashboard row's agent, as `rsr/agent-keel--move-of-session' gives it,
or a `user-error' when the row has none."
  (or (rsr/agent-keel--move-of-session (rsr/agent-sessions--session-at-point))
      (user-error "No resumable agent on this row")))

(defun rsr/agent-keel--move-end (buf)
  "End BUF's terminal for a move, without asking again.
A tmux proxy asks \"Close tmux window?\" from a buffer-local hook, which a
`let' of the global `kill-buffer-query-functions' does not reach; the move
has already asked.  From a timer that second question would be a dialog box."
  (with-current-buffer buf
    ;; A keel pane: not a detach, the terminal ends and the owner forgets it.
    (when (rsr/agent-keel-pane-p buf)
      (setq-local rsr/agent-keel--detach-only nil))
    (setq-local kill-buffer-query-functions nil))
  (let ((kill-buffer-query-functions nil))
    (kill-buffer buf)))

(defun rsr/agent-keel--move-resume (move backend &optional quiet)
  "Resume MOVE's conversation in a new BACKEND terminal and show it.
With QUIET, leave the windows as they are.  The new terminal has a new
dashboard id; MOVE's old one becomes its alias, so mail and hooks sent to the
id a worker's shell still carries arrive, and the workers MOVE's agent
spawned name the new id, so `emacs-agent list' still shows them."
  (let ((buf (let ((rsr/agent-sessions-terminal backend))
               (rsr/agent-session-start (plist-get move :worktree-path)
                                        (plist-get move :agent-type)
                                        (plist-get move :agent-session-id))))
        (old (plist-get move :id)))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (when (plist-get move :title)
          (setq-local rsr/agent-session-title-override (plist-get move :title)))
        (when (plist-get move :branched-from)
          (setq-local rsr/agent-session--branched-from (plist-get move :branched-from)))
        (when (plist-get move :coordinator)
          (setq-local rsr/agent-orchestration-coordinator (plist-get move :coordinator))))
      (let ((new (buffer-local-value 'rsr/agent-session-id buf)))
        (when (and old new (not (equal old new)))
          (puthash old buf rsr/agent-session-id->buffer)
          (dolist (b (buffer-list))
            (when (equal old (buffer-local-value 'rsr/agent-orchestration-coordinator b))
              (with-current-buffer b
                (setq-local rsr/agent-orchestration-coordinator new))))))
      (unless quiet (rsr/agent-sessions--show-terminal buf))
      (rsr/agent-sessions--refresh-if-visible))
    buf))

;;;###autoload
(defun rsr/agent-keel-move-from-tmux ()
  "Move the agent at point from its tmux window to a keel terminal."
  (interactive)
  (let* ((move (rsr/agent-keel--session-at-point-for-move))
         (buf (plist-get move :buffer)))
    (unless (rsr/agent-tmux-proxy-p buf)
      (user-error "Not a tmux session"))
    (when (y-or-n-p (format "Move %s from tmux to keel? Its program restarts, resumed from the log. "
                            (buffer-name buf)))
      ;; Its kill hook closes the tmux window and logs `killed'.
      (rsr/agent-keel--move-end buf)
      (rsr/agent-keel--move-resume move 'keel))))

;;;###autoload
(defun rsr/agent-keel-move-to-tmux ()
  "Move the agent at point from its keel terminal to a tmux window."
  (interactive)
  (let* ((move (rsr/agent-keel--session-at-point-for-move))
         (buf (plist-get move :buffer)))
    (unless (rsr/agent-keel-pane-p buf)
      (user-error "Not a keel pane"))
    (when (y-or-n-p (format "Move %s from keel to tmux? Its program restarts, resumed from the log. "
                            (buffer-name buf)))
      (rsr/agent-keel--move-end buf)
      (rsr/agent-keel--move-resume move 'tmux))))

(defun rsr/agent-keel--tmux-agents-at-rest ()
  "(MOVES . BUSY): a move plist for each tmux agent at rest, and how many
tmux agents are mid-turn.  At rest means not running and with no turn open;
a restart would cut a working agent off."
  (let (moves (busy 0))
    (maphash
     (lambda (_id session)
       (let ((buf (plist-get session :buffer)))
         (when (and (buffer-live-p buf) (rsr/agent-tmux-proxy-p buf))
           (if (or (eq (plist-get session :status) 'running)
                   (plist-get session :turn-open))
               (setq busy (1+ busy))
             (when-let* ((move (rsr/agent-keel--move-of-session session)))
               (push move moves))))))
     rsr/agent-sessions)
    (cons (sort moves (lambda (a b) (string< (buffer-name (plist-get a :buffer))
                                             (buffer-name (plist-get b :buffer)))))
          busy)))

(defun rsr/agent-keel--move-step (moves moved)
  "Move the first of MOVES to keel, then the rest `rsr/agent-keel-move-gap'
seconds apart.  MOVED counts the ones done.  An agent that started working
since the question was asked is left where it is."
  (let* ((move (car moves))
         (buf (plist-get move :buffer))
         (session (and (buffer-live-p buf)
                       (gethash (plist-get move :id) rsr/agent-sessions))))
    (when (and session
               (not (eq (plist-get session :status) 'running))
               (not (plist-get session :turn-open)))
      (condition-case err
          (progn
            (rsr/agent-keel--move-end buf)
            (save-window-excursion (rsr/agent-keel--move-resume move 'keel t))
            (setq moved (1+ moved)))
        (error (message "keel: moving %s failed: %s"
                        (plist-get move :title) (error-message-string err)))))
    (cond ((null (cdr moves))
           (rsr/agent-sessions--refresh-if-visible)
           (message "Moved %d agent%s from tmux to keel" moved (if (= moved 1) "" "s")))
          ((> rsr/agent-keel-move-gap 0)
           (run-at-time rsr/agent-keel-move-gap nil
                        #'rsr/agent-keel--move-step (cdr moves) moved))
          (t (rsr/agent-keel--move-step (cdr moves) moved)))))

;;;###autoload
(defun rsr/agent-keel-move-all-from-tmux ()
  "Move every tmux agent at rest to a keel terminal, after one question.
Agents mid-turn are left in tmux; run this again when they have stopped."
  (interactive)
  (pcase-let ((`(,moves . ,busy) (rsr/agent-keel--tmux-agents-at-rest)))
    (unless moves
      (user-error (if (> busy 0)
                      "No tmux agent is at rest (%d still working)"
                    "No agent in tmux")
                  busy))
    (when (y-or-n-p
           (format "Move %d agent%s from tmux to keel? Each restarts, resumed from the log.%s "
                   (length moves) (if (cdr moves) "s" "")
                   (if (> busy 0) (format " %d still working stay in tmux." busy) "")))
      (rsr/agent-keel--move-step moves 0))))

(provide 'agent-sessions-keel-move)
;;; agent-sessions-keel-move.el ends here
