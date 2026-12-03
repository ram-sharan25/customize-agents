;;; init.el --- the test Emacs: reads the user's packages, never their init  -*- lexical-binding: t -*-
;; Projectile's list and Magit's repositories are the user's: point them into the
;; test directory (before anything loads) so a test never reads or writes theirs.
(setq projectile-known-projects-file
      (expand-file-name "projectile-bookmarks.eld" (getenv "KEEL_TEST_DIR"))
      magit-repository-directories nil)
(setq package-user-dir (expand-file-name "~/.emacs.d/elpa"))
(package-initialize)
(add-to-list 'load-path
             (expand-file-name "emacs/agent-sessions" (getenv "AGENT_SESSIONS_WORKTREE")))
(require 'agent-sessions)
(require 'agent-workflow)
(setq rsr/agent-sessions-terminal 'keel
      rsr/agent-sessions-db-file (getenv "AGENT_SESSIONS_TEST_DB")
      rsr/agent-sessions-default-agent 'claude
      ;; Both named per run by test-emacs.sh.
      server-name (getenv "KEEL_EMACS_SERVER"))
;; Even a stray tmux call from this Emacs goes to the private server.
(setq rsr/agent-tmux-socket (getenv "KEEL_TMUX_SOCKET"))
(server-start)
(rsr/agent-session-setup)
(rsr/agent-sessions-list)
(setq confirm-kill-emacs nil)
;; The graphical pass opens this Emacs on the user's screen: say what it is.
(when (getenv "KEEL_TEST_GUI")
  (setq frame-title-format "keel test Emacs (safe to ignore)")
  (dolist (f (frame-list)) (set-frame-parameter f 'title frame-title-format)))
;;; init.el ends here
