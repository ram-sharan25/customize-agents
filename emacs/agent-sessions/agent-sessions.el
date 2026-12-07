;; Dashboard for Claude/Codex/Pi sessions running in vterm buffers.
;;
;; Every vterm buffer gets a unique id injected into its shell environment
;; (EMACS_AGENT_SESSION_ID) at creation time, with no special launcher command
;; needed. Hook scripts for Claude Code / Codex, and a Pi extension, forward
;; their event payloads to `rsr/agent-hook-notify' via emacsclient, keyed by
;; that id, so sessions sharing a worktree still resolve to the right buffer.

(require 'cl-lib)
(require 'seq)
(require 'json)
(require 'server)
(require 'diff)
;; Not autoloaded: `with-sqlite-transaction' is a macro in sqlite.el, so
;; without this the persistent store's writes fail at *call* time, long after
;; the file has loaded cleanly.
(require 'sqlite)
(require 'magit)
(require 'magit-section)
(require 'project)
(require 'org)
;; Not autoloaded: `format-spec' renders the launch templates in
;; `rsr/agent-orchestration-launch-commands', and a spawn is the first thing
;; that would notice it missing — long after this file loaded cleanly.
(require 'format-spec)
(defconst rsr/agent-sessions--modules
  '(agent-sessions-base agent-sessions-wiring agent-sessions-db
    agent-sessions-terminals agent-sessions-store
    agent-sessions-picker agent-workspace agent-attachments
    agent-sessions-shared agent-sessions-render agent-sessions-display
    agent-sessions-commands agent-sessions-restore
    agent-sessions-orchestration agent-sessions-worktrees agent-sessions-hooks)
  "The module features of this package, in load order.
The workspace and attachments stores sit between the keyed stores and the
shared things, which call them.")

(defconst rsr/agent-sessions--backend-modules
  '(agent-sessions-spool agent-sessions-keel agent-sessions-keel-layout)
  "The keel backend's features, in load order: the base requires them first.")

(defconst rsr/agent-sessions--extension-modules '(agent-workflow agent-search agent-jump)
  "The features that use the dashboard and are not required by it, in load order.
They are loaded again only when they were loaded before.")

;; A `require' of a feature already provided does nothing, so loading this file
;; into a running Emacs (the way to try a change) would leave the modules
;; stale, and the schema re-run in agent-sessions-db.el would never reach the
;; open database handle.  Load the ones already provided again, in order, the
;; keel backend's first, as the base requires them; the `require's below then
;; load whichever were not, as on a first load.
(when load-file-name
  (let* ((directory (file-name-directory load-file-name))
         (load-path (cons directory load-path)))
    (dolist (module (append rsr/agent-sessions--backend-modules rsr/agent-sessions--modules))
      (when (featurep module)
        (load (expand-file-name (format "%s.el" module) directory) nil t)))))

(require 'agent-sessions-base)
(require 'agent-sessions-wiring)
(require 'agent-sessions-db)
(require 'agent-sessions-terminals)
(require 'agent-sessions-store)
(require 'agent-sessions-picker)
(require 'agent-workspace)
(require 'agent-attachments)
(require 'agent-sessions-shared)
(require 'agent-sessions-render)
(require 'agent-sessions-display)
(require 'agent-sessions-commands)
(require 'agent-sessions-restore)
(require 'agent-sessions-orchestration)
(require 'agent-sessions-worktrees)
(require 'agent-sessions-hooks)
(require 'agent-sessions-spool)
(require 'agent-sessions-keel)
(require 'agent-sessions-keel-layout)

;; Loading this file over an older one keeps the old bindings; the `O' menu
;; left in the workspaces release, so a reload must clear it.
(define-key rsr/agent-sessions-mode-map (kbd "O") nil)
;; `d' (the file diff) went with the file and link rows.
(define-key rsr/agent-sessions-mode-map (kbd "d") nil)
;; `s' and `S' (the sort toggles) went with the sort modes.
(define-key rsr/agent-sessions-mode-map (kbd "s") nil)
(define-key rsr/agent-sessions-mode-map (kbd "S") nil)
(define-key rsr/agent-sessions-mode-map (kbd "V") #'rsr/agent-sessions-toggle-dashboard-view)
(define-key rsr/agent-sessions-mode-map (kbd "RET") #'rsr/agent-sessions-jump)
(define-key rsr/agent-sessions-mode-map (kbd "?") #'rsr/agent-sessions-describe-mode)
(define-key rsr/agent-sessions-mode-map (kbd "h") #'rsr/agent-sessions-describe-mode)
;; `o' is "other window", as in dired, ibuffer and occur.
(define-key rsr/agent-sessions-mode-map (kbd "o") #'rsr/agent-sessions-jump-other-window)
(define-key rsr/agent-sessions-mode-map (kbd "v") #'rsr/agent-sessions-display)
(define-key rsr/agent-sessions-mode-map (kbd "w") #'rsr/agent-sessions-copy-attachment)
(define-key rsr/agent-sessions-mode-map (kbd "k") #'rsr/agent-sessions-kill)
(define-key rsr/agent-sessions-mode-map (kbd "b") #'rsr/agent-sessions-branch)
(define-key rsr/agent-sessions-mode-map (kbd "B") #'rsr/agent-sessions-mark-parent)
(define-key rsr/agent-sessions-mode-map (kbd "D") #'rsr/agent-sessions-detach-parent)
(define-key rsr/agent-sessions-mode-map (kbd "t") #'rsr/agent-sessions-cycle-state)
(define-key rsr/agent-sessions-mode-map (kbd "SPC") #'rsr/agent-sessions-edit-title)
(define-key rsr/agent-sessions-mode-map (kbd "u") #'rsr/agent-sessions-mark-unread)
(define-key rsr/agent-sessions-mode-map (kbd "m") #'rsr/agent-sessions-mark-unread)
(define-key rsr/agent-sessions-mode-map (kbd "e") #'rsr/agent-sessions-edit-note)
(define-key rsr/agent-sessions-mode-map (kbd "R") #'rsr/agent-sessions-restore)
(define-key rsr/agent-sessions-mode-map (kbd "g") #'rsr/agent-sessions-refresh)
(define-key rsr/agent-sessions-mode-map (kbd "<backtab>")
  #'rsr/agent-sessions-toggle-overview)
(define-key rsr/agent-sessions-mode-map (kbd "<S-tab>")
  #'rsr/agent-sessions-toggle-overview)
(define-key rsr/agent-sessions-mode-map (kbd "F") #'rsr/agent-sessions-folder-action)
(define-key rsr/agent-sessions-mode-map (kbd "W") #'rsr/agent-sessions-toggle-working-view)
(define-key rsr/agent-sessions-mode-map (kbd "y") #'rsr/agent-sessions-bring-in)
(define-key rsr/agent-sessions-mode-map (kbd "+") #'rsr/agent-sessions-new-vterm)
(define-key rsr/agent-sessions-mode-map (kbd "Z") #'rsr/agent-sessions-new-worktree)
(define-key rsr/agent-sessions-mode-map (kbd "n") #'rsr/agent-sessions-next)
(define-key rsr/agent-sessions-mode-map (kbd "p") #'rsr/agent-sessions-prev)
(define-key rsr/agent-sessions-mode-map (kbd "N") #'rsr/agent-sessions-next-attention)
(define-key rsr/agent-sessions-mode-map (kbd "P") #'rsr/agent-sessions-prev-attention)
(define-key rsr/agent-sessions-mode-map (kbd "M-n") #'rsr/agent-sessions-move-down)
(define-key rsr/agent-sessions-mode-map (kbd "M-p") #'rsr/agent-sessions-move-up)
(define-key rsr/agent-sessions-mode-map (kbd "C-c C-o") #'rsr/agent-sessions-clear-manual-order)

;; A dashboard whose redraw was skipped while hidden is drawn when shown; the
;; second hook catches a window configuration restored (`winner-undo').
;; Installed at load, not in `rsr/agent-session-setup', so a reload into a
;; running Emacs gets it too; `add-hook' does not add a function twice.
(add-hook 'window-buffer-change-functions #'rsr/agent-sessions--redraw-dirty)
(add-hook 'window-configuration-change-hook #'rsr/agent-sessions--redraw-dirty)

;;;###autoload
(defun rsr/agent-session-setup ()
  "Install all side effects this package makes on systems outside itself.
Namely: the vterm/eat/ghostel advice (session-id injection
and terminal-title capture), the focus hook that clears the needs-attention
highlight, the `agent-session' Org link type, the `C-x p a' project binding,
the keel adoption at startup, and starting the Emacs server
\(hook scripts reach us via emacsclient).  Idempotent; call from init/config."
  ;; vterm: inject EMACS_AGENT_SESSION_ID and capture the terminal title.
  (with-eval-after-load 'vterm
    (unless (advice-member-p #'rsr/agent-sessions--vterm-advice 'vterm--internal)
      (advice-add 'vterm--internal :around #'rsr/agent-sessions--vterm-advice))
    (unless (advice-member-p #'rsr/agent-sessions--capture-title 'vterm--set-title)
      (advice-add 'vterm--set-title :before #'rsr/agent-sessions--capture-title)))
  ;; eat: the same id injection and title capture.
  (with-eval-after-load 'eat
    (unless (advice-member-p #'rsr/agent-sessions--eat-advice 'eat--1)
      (advice-add 'eat--1 :around #'rsr/agent-sessions--eat-advice))
    (unless (advice-member-p #'rsr/agent-sessions--eat-capture-title 'eat--t-set-title)
      (advice-add 'eat--t-set-title :after #'rsr/agent-sessions--eat-capture-title)))
  ;; ghostel: the same again.  `ghostel--set-title' receives the raw OSC 0/2
  ;; title with the terminal's buffer current, like `vterm--set-title'.
  (with-eval-after-load 'ghostel
    (unless (advice-member-p #'rsr/agent-sessions--ghostel-advice 'ghostel-create)
      (advice-add 'ghostel-create :around #'rsr/agent-sessions--ghostel-advice))
    (unless (advice-member-p #'rsr/agent-sessions--capture-title 'ghostel--set-title)
      (advice-add 'ghostel--set-title :before #'rsr/agent-sessions--capture-title)))
  ;; Clear a session's needs-attention highlight once the user focuses it.
  (add-hook 'buffer-list-update-hook #'rsr/agent-session--clear-attention-on-focus)
  ;; Mark the dashboard row whose terminal is on screen beside it.  Closing a
  ;; window runs only the second hook.
  (add-hook 'window-buffer-change-functions #'rsr/agent-sessions--mark-on-screen-soon)
  (add-hook 'window-configuration-change-hook #'rsr/agent-sessions--mark-on-screen-soon)
  ;; Establish current before tracking.  Wait for terminal adoption before
  ;; touching the saved screen; for other backends just wait for startup.
  (when (rsr/agent-workspace--startup-begin)
    (let ((start (if (eq rsr/agent-sessions-terminal 'keel)
                     #'rsr/agent-keel-startup
                   #'rsr/agent-workspace--startup-restore)))
      (if after-init-time
          (run-at-time 0 nil start)
        (add-hook 'emacs-startup-hook start))))
  (add-to-list 'global-mode-string '(:eval (rsr/agent-workspace-mode-line)) t)
  (add-hook 'window-configuration-change-hook #'rsr/agent-workspace--track)
  (add-hook 'window-selection-change-functions #'rsr/agent-workspace--on-window-change)
  (add-hook 'window-buffer-change-functions #'rsr/agent-workspace--on-window-change)
  (add-hook 'kill-emacs-hook #'rsr/agent-workspace--save-on-exit)
  ;; Record that sessions still running at exit were *not* closed by the user.
  ;; This is the half of the close-detection scheme that runs when Emacs goes
  ;; away in an orderly fashion; `kill-buffer-hook' covers the other half, and
  ;; the fact that Emacs runs one but not the other is what distinguishes them.
  (add-hook 'kill-emacs-hook #'rsr/agent-sessions--log-close-all)
  ;; A periodic heartbeat so a session lost to a *crash* can still be dated:
  ;; nothing runs at that point, so the last time we know Emacs was alive is
  ;; the best available answer.
  (unless rsr/agent-sessions--heartbeat-timer
    (setq rsr/agent-sessions--heartbeat-timer
          (run-with-timer 60 60 #'rsr/agent-sessions--db-heartbeat)))
  ;; `agent-session:' and `agent-terminal:' Org links that resume/jump to a session or shell.
  (with-eval-after-load 'ol
    (rsr/agent-sessions--register-org-links))
  ;; C-x p a: switch between / create agent sessions for the current project.
  (with-eval-after-load 'project
    (define-key project-prefix-map (kbd "a") #'rsr/agent-session-switch-or-new))
  ;; Hook scripts forward events via emacsclient, so the server must be up.
  (unless (server-running-p)
    (server-start)))

;;;###autoload
(defun rsr/agent-sessions-list ()
  "Open the full dashboard of workspaces and agent terminals."
  (interactive)
  (rsr/agent-sessions--open-buffer rsr/agent-sessions-buffer-name nil))

;;;###autoload (autoload 'rsr/agent-sessions-working-view "agent-sessions-display" "Open the working-view dashboard, listing only workspaces in the working view." t)
;;;###autoload (autoload 'rsr/agent-sessions-toggle-dashboard-view "agent-sessions-display" "Toggle between the full dashboard and the working-view dashboard." t)
;;;###autoload (autoload 'rsr/agent-sessions-working-view-pick "agent-sessions-commands" "Pick an agent or terminal from workspaces in the working view and jump to it." t)
;;;###autoload (autoload 'rsr/agent-sessions-kill-agent "agent-sessions-commands" "Kill the current agent, the dashboard row at point, or a picked live agent." t)

;; A load-file from a worktree must find that checkout's search command too.
(autoload 'rsr/agent-search (expand-file-name "agent-search" rsr/agent-sessions--dir)
  "Search attachments at the current workspace level." t)

;; The extensions sit on the dashboard and require it, so they are replaced
;; last, once the entry and its modules are new: the workflow and search
;; modules first, then the jump, which requires them.
(when load-file-name
  (dolist (extension rsr/agent-sessions--extension-modules)
    (when (featurep extension)
      (load (expand-file-name (format "%s.el" extension)
                              (file-name-directory load-file-name))
            nil t))))

;; A running Emacs that called `rsr/agent-session-setup' before this load (the
;; heartbeat timer is the setup's own mark) has the old release's side effects
;; only: the workspace hooks, mode line, startup and Org link would stay
;; uninstalled, and a release with no reload command, main's, has no other way
;; to get them.  The setup is idempotent, so the load runs it again.  A first
;; load, as in a fresh Emacs, leaves the call to the user's init.
(when (and load-file-name rsr/agent-sessions--heartbeat-timer)
  (rsr/agent-session-setup))

(defun rsr/agent-sessions-reload ()
  "Load this file again, which loads every module again, in order.
Loading this file does that itself; this is the command to run for it."
  (interactive)
  (load-file (expand-file-name "agent-sessions.el" rsr/agent-sessions--dir))
  (message "Reloaded %d agent-sessions files (%d modules, %d of keel, the entry and any loaded extension)"
           (+ 1 (length rsr/agent-sessions--modules) (length rsr/agent-sessions--backend-modules)
              (length (seq-filter #'featurep rsr/agent-sessions--extension-modules)))
           (length rsr/agent-sessions--modules)
           (length rsr/agent-sessions--backend-modules)))

(provide 'agent-sessions)
