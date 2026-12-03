;;; agent-sessions-keel-move.el --- Move an agent between tmux and keel -*- lexical-binding: t -*-

;;; Commentary:

;; A program cannot change terminals, so a move ends the agent where it runs
;; and resumes its conversation from the log in a terminal of the other
;; backend.  What makes it the same agent is its own session id: notes,
;; folders, states, shared files and mail are keyed by that id and follow
;; without copying.  The title override and the parent (`:branched-from') live
;; on the buffer, so they are read before it goes and put on the new one.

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

(defun rsr/agent-keel--session-at-point-for-move ()
  "The dashboard row's agent, as a plist, or a `user-error' when it has none.
Keys: :session, :buffer, :agent-type (a symbol), :agent-session-id,
:worktree-path, :title (the title override) and :branched-from."
  (let* ((session (rsr/agent-sessions--session-at-point))
         (buf (plist-get session :buffer))
         (sid (plist-get session :agent-session-id))
         (type (plist-get session :agent-type))
         (type (if (stringp type) (intern type) type)))
    (unless (and (buffer-live-p buf) sid
                 (alist-get type rsr/agent-session-resume-commands))
      (user-error "No resumable agent on this row"))
    (list :session session :buffer buf :agent-type type :agent-session-id sid
          :worktree-path (or (plist-get session :worktree-path)
                             (buffer-local-value 'default-directory buf))
          :title (buffer-local-value 'rsr/agent-session-title-override buf)
          :branched-from (or (plist-get session :branched-from)
                             (buffer-local-value 'rsr/agent-session--branched-from buf)))))

(defun rsr/agent-keel--move-resume (move backend)
  "Resume MOVE's conversation in a new BACKEND terminal and show it."
  (let ((buf (let ((rsr/agent-sessions-terminal backend))
               (rsr/agent-session-start (plist-get move :worktree-path)
                                        (plist-get move :agent-type)
                                        (plist-get move :agent-session-id)))))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (when (plist-get move :title)
          (setq-local rsr/agent-session-title-override (plist-get move :title)))
        (when (plist-get move :branched-from)
          (setq-local rsr/agent-session--branched-from (plist-get move :branched-from))))
      (rsr/agent-sessions--show-terminal buf)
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
      (let ((kill-buffer-query-functions nil))
        (kill-buffer buf))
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
      ;; Not a detach: the terminal ends and the owner forgets it.
      (with-current-buffer buf
        (setq-local rsr/agent-keel--detach-only nil))
      (let ((kill-buffer-query-functions nil))
        (kill-buffer buf))
      (rsr/agent-keel--move-resume move 'tmux))))

(provide 'agent-sessions-keel-move)
;;; agent-sessions-keel-move.el ends here
