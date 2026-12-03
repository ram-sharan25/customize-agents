;;; init.el --- the test Emacs: reads the user's packages, never their init  -*- lexical-binding: t -*-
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
;;; init.el ends here
