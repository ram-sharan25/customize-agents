;;; agent-sessions-keel-layout.el --- keel panes shown in the place -*- lexical-binding: t -*-

;;; Commentary:

;; A terminal is a buffer: opening one shows it in the place it was opened
;; from (the selected window, or from the dashboard the window beside it),
;; and changes no other window.  A split set (from Task 3 on) is the only
;; unit kept; a group (the repository, as `rsr/agent-keel-group-of' names
;; it) is a label the chooser, the sessionizer and `C-b n'/`C-b p' read, not
;; a place on screen.  States name panes as "keel:<owner-id>", which
;; survives an Emacs restart.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'sqlite)
(require 'agent-sessions-keel)

(declare-function rsr/agent-sessions--create-terminal "agent-sessions")
(declare-function rsr/agent-tmux-checkout "agent-sessions-tmux")
(declare-function rsr/agent-sessions--terminal-send "agent-sessions")
(declare-function rsr/agent-sessions--new-terminal-at-point "agent-sessions")
(declare-function rsr/agent-sessions--ask-folder-for "agent-sessions")
(declare-function rsr/agent-sessions-select-agent "agent-sessions")
(declare-function rsr/agent-sessions--restore-row "agent-sessions")
(declare-function rsr/agent-sessions--buffer-for-agent-session "agent-sessions")
(declare-function rsr/agent-sessions--display-buffer-here "agent-sessions")
(declare-function rsr/agent-sessions--row-locations "agent-sessions")
(declare-function ghostel "ghostel")
(declare-function ghostel-send-key "ghostel")
(declare-function magit-list-repos "magit-repos")
(defvar projectile-known-projects)
(defvar rsr/agent-sessions-terminal)
(defvar rsr/agent-sessions--tmux-window-options)
(defvar rsr/agent-sessions-buffer-name)
(defvar rsr/agent-session-id->buffer)
(defvar rsr/agent-tmux-other-window-action)

;;; Windows

(defun rsr/agent-keel--pane-windows (&optional frame)
  "The live windows of FRAME showing panes, most recently used first."
  (sort (seq-filter (lambda (w) (rsr/agent-keel-pane-p (window-buffer w)))
                    (window-list frame 'nomini))
        (lambda (a b) (> (window-use-time a) (window-use-time b)))))

(defun rsr/agent-keel--subtree-windows (window)
  "The live windows of the subtree rooted at WINDOW."
  (if (window-live-p window)
      (list window)
    (let ((child (window-child window)) (out nil))
      (while child
        (setq out (nconc out (rsr/agent-keel--subtree-windows child))
              child (window-next-sibling child)))
      out)))

;;; States
(defun rsr/agent-keel--state-rename (state fn)
  "STATE with each buffer name in it replaced by (FN NAME KIND).
KIND is `buffer' for a window's buffer, `prev' for its history.  A history
entry FN maps to nil is dropped."
  (cond
   ((not (consp state)) state)
   ((and (eq (car state) 'buffer) (stringp (cadr state)))
    (cons 'buffer (cons (funcall fn (cadr state) 'buffer) (cddr state))))
   ((memq (car state) '(prev-buffers next-buffers))
    (cons (car state)
          (delq nil (mapcar (lambda (entry)
                              (let* ((name (if (consp entry) (car entry) entry))
                                     (new (and (stringp name) (funcall fn name 'prev))))
                                (cond ((null new) nil)
                                      ((consp entry) (cons new (cdr entry)))
                                      (t new))))
                            (cdr state)))))
   (t (let ((out nil) (rest state))
        (while (consp rest)
          (push (rsr/agent-keel--state-rename (car rest) fn) out)
          (setq rest (cdr rest)))
        (nconc (nreverse out) rest)))))

(defun rsr/agent-keel--state-get (root)
  "The writable state of window ROOT, panes named \"keel:<owner-id>\"."
  (rsr/agent-keel--state-rename
   (window-state-get root t)
   (lambda (name _kind)
     (let ((buf (get-buffer name)))
       (if (rsr/agent-keel-pane-p buf)
           (concat "keel:" (buffer-local-value 'rsr/agent-keel--id buf))
         name)))))

(defun rsr/agent-keel--state-put (state root)
  "Put STATE into window ROOT, mapping \"keel:<id>\" names to live panes.
A terminal with no pane keeps its \"keel:<id>\" name, which no buffer has,
so `window-state-put' drops its window.  A split STATE is put as a
combination of its own, never joined to ROOT's parent's."
  (let ((state (rsr/agent-keel--state-rename
                state
                (lambda (name _kind)
                  (if-let* (((string-prefix-p "keel:" name))
                            (buf (rsr/agent-keel--buffer-for-owner-id (substring name 5))))
                      (buffer-name buf)
                    name)))))
    ;; The renamed state is a fresh copy, so this changes no caller's.
    (when (memq (cadr state) '(vc hc))
      (setf (alist-get 'combination-limit (cddr state)) t))
    (window-state-put state root 'safe)))

(defun rsr/agent-keel--state-ids (state)
  "The owner ids STATE's windows show."
  (let ((ids nil))
    (rsr/agent-keel--state-rename
     state (lambda (name kind)
             (when (and (eq kind 'buffer) (string-prefix-p "keel:" name))
               (push (substring name 5) ids))
             name))
    ids))

;;; Showing a terminal

(defconst rsr/agent-keel--here-action '(rsr/agent-sessions--display-buffer-here)
  "The `display-buffer' action that shows a pane in the selected window.")

(defvar rsr/agent-keel--last-used (make-hash-table :test 'equal)
  "Group -> the pane of it last selected in a window.")

(defun rsr/agent-keel--note-used (buf)
  "Record pane BUF as the last used of its group."
  (when-let* ((group (buffer-local-value 'rsr/agent-keel--group buf)))
    (puthash group buf rsr/agent-keel--last-used)))

(defun rsr/agent-keel--note-selected (frame)
  "Record the pane FRAME's selected window shows as its group's last used."
  (let ((buf (window-buffer (frame-selected-window frame))))
    (when (rsr/agent-keel-pane-p buf)
      (rsr/agent-keel--note-used buf))))

(add-hook 'window-selection-change-functions #'rsr/agent-keel--note-selected)

(defun rsr/agent-keel-show (buf &optional display)
  "Show pane BUF and select it, unless DISPLAY; return its window.
A pane already on screen keeps its window.  Otherwise it takes the selected
window, or from a side window (the dashboard) the window beside it; a
caller's `display-buffer-overriding-action' wins, and DISPLAY shows it in
another window without selecting it."
  (if-let* ((win (get-buffer-window buf)))
      (progn
        (unless display (select-window win))
        (rsr/agent-keel--note-used buf)
        win)
    (let ((display-buffer-overriding-action
           (if (or display (car display-buffer-overriding-action))
               display-buffer-overriding-action
             rsr/agent-keel--here-action)))
      (if display
          (display-buffer buf rsr/agent-tmux-other-window-action)
        (pop-to-buffer buf rsr/agent-tmux-other-window-action)))
    (unless display (rsr/agent-keel--note-used buf))
    (or (get-buffer-window buf)
        (user-error "keel: no window to show %s in" (buffer-name buf)))))

(defun rsr/agent-keel--show-here (buf)
  "Show pane BUF in the selected window, or where it already is."
  (let ((display-buffer-overriding-action rsr/agent-keel--here-action))
    (rsr/agent-keel-show buf)))

(defun rsr/agent-keel--group-panes (group)
  "The live panes of GROUP."
  (seq-filter (lambda (b) (equal (buffer-local-value 'rsr/agent-keel--group b) group))
              (rsr/agent-keel--panes)))

(defun rsr/agent-keel--repo-terminals (group)
  "The live panes of GROUP, in the dashboard's order.
That is the order of their rows in the dashboard when it exists; a pane
with no row there follows, oldest first."
  (let* ((panes (sort (rsr/agent-keel--group-panes group)
                      (lambda (x y)
                        (time-less-p
                         (or (buffer-local-value 'rsr/agent-session--created-at x) 0)
                         (or (buffer-local-value 'rsr/agent-session--created-at y) 0)))))
         (dash (and (boundp 'rsr/agent-sessions-buffer-name)
                    (get-buffer rsr/agent-sessions-buffer-name)))
         (listed (and dash
                      (with-current-buffer dash
                        (delete-dups
                         (seq-filter (lambda (b) (memq b panes))
                                     (mapcar (lambda (row)
                                               (gethash (cdr row) rsr/agent-session-id->buffer))
                                             (rsr/agent-sessions--row-locations))))))))
    (append listed (seq-difference panes listed))))

(defun rsr/agent-keel--last-used-in (group)
  "The pane of GROUP used last, else its first; nil when it has none."
  (let ((buf (gethash group rsr/agent-keel--last-used)))
    (if (and (buffer-live-p buf) (rsr/agent-keel-pane-p buf)
             (equal (buffer-local-value 'rsr/agent-keel--group buf) group))
        buf
      (car (rsr/agent-keel--repo-terminals group)))))

(defun rsr/agent-keel--group-dir (group)
  "The directory a new shell of GROUP starts in."
  (or (when-let* ((pane (seq-find (lambda (b) (equal (buffer-local-value 'rsr/agent-keel--group b)
                                                     group))
                                  (rsr/agent-keel--panes))))
        (nth 3 (rsr/agent-tmux-checkout (buffer-local-value 'default-directory pane))))
      (caar (sqlite-select (rsr/agent-keel--db-ensure)
                           "SELECT cwd FROM keel_terminals WHERE group_name = ?
                              ORDER BY updated_at DESC LIMIT 1"
                           (list group)))
      default-directory))

;;; Saving

(defun rsr/agent-keel-save-layout ()
  "Save what is kept of the windows.  Nothing yet: Task 4 keeps split sets."
  (interactive)
  ;; Task 4 fills this in.
  nil)

(defvar rsr/agent-keel--layout-timer nil
  "The pending timer saving the layout, or nil.")

(defun rsr/agent-keel--layout-save-now ()
  "Save the layout; the end of the debounce."
  (setq rsr/agent-keel--layout-timer nil)
  (condition-case err
      (progn (rsr/agent-keel--record-cwds)
             (rsr/agent-keel-save-layout))
    (error (message "keel: saving the layout failed: %s" (error-message-string err)))))

(defun rsr/agent-keel--layout-changed (&rest _)
  "Save the layout a second from now, once, when a pane is on screen."
  (when (and (rsr/agent-keel--pane-windows (selected-frame))
             (not rsr/agent-keel--layout-timer))
    (setq rsr/agent-keel--layout-timer
          (run-at-time 1 nil #'rsr/agent-keel--layout-save-now))))

;;; Restoring one terminal

(defun rsr/agent-keel--restore-job (job)
  "Open the terminal JOB describes; return its new owner id, or nil.
JOB is (agent ROW OLD) or (shell (:owner-id :cwd :group))."
  (let ((rsr/agent-sessions--tmux-window-options '(:silent t)))
    (pcase job
      (`(agent ,row ,old)
       (let ((rsr/agent-keel--seed old)
             (rsr/agent-keel--group-override (plist-get (rsr/agent-keel--recorded old) :group)))
         (rsr/agent-sessions--restore-row row))
       (when-let* ((buf (rsr/agent-sessions--buffer-for-agent-session
                         (plist-get row :agent-sid))))
         (buffer-local-value 'rsr/agent-keel--id buf)))
      (`(shell ,shell)
       (let ((rsr/agent-keel--seed (plist-get shell :owner-id))
             (rsr/agent-keel--group-override (plist-get shell :group)))
         (when-let* ((buf (rsr/agent-sessions--create-terminal (plist-get shell :cwd))))
           (buffer-local-value 'rsr/agent-keel--id buf)))))))

;;; Keys, chooser and sessionizer

(defvar rsr/agent-keel-prefix-map
  (let ((m (make-sparse-keymap)))
    (define-key m (kbd "%") #'rsr/agent-keel-split-right)
    (define-key m (kbd "\"") #'rsr/agent-keel-split-below)
    (define-key m (kbd "c") #'rsr/agent-keel-new-terminal)
    (define-key m (kbd "n") #'rsr/agent-keel-next-terminal)
    (define-key m (kbd "p") #'rsr/agent-keel-previous-terminal)
    (define-key m (kbd "s") #'rsr/agent-keel-choose)
    (define-key m (kbd "f") #'rsr/agent-keel-sessionizer)
    (define-key m (kbd "x") #'rsr/agent-keel-kill-pane)
    (define-key m (kbd "C-b") #'rsr/agent-keel-send-prefix)
    m)
  "The C-b prefix inside keel panes.  Add bindings with `define-key' in your config.")

(define-key rsr/agent-keel-pane-mode-map (kbd "C-b") rsr/agent-keel-prefix-map)

(defun rsr/agent-keel-kill-pane ()
  "End this pane's program and close its window, as tmux's prefix x does.
Asks once.  Unlike \\[kill-buffer], which offers to leave the terminal running
with no pane, this always ends it.  The window is closed when another pane is
on screen to take its place; a pane alone keeps its window."
  (interactive)
  (unless (rsr/agent-keel-pane-p)
    (user-error "Not a keel pane"))
  (let ((buf (current-buffer))
        (win (selected-window)))
    (when (y-or-n-p (format "End %s and its program? " (buffer-name buf)))
      (with-current-buffer buf
        (setq-local rsr/agent-keel--detach-only nil)
        ;; This command asked; the pane's own question must not follow.
        (setq-local kill-buffer-query-functions nil))
      (let ((kill-buffer-query-functions nil))
        (kill-buffer buf))
      (when (and (window-live-p win)
                 (seq-some (lambda (w)
                             (and (not (eq w win))
                                  (rsr/agent-keel-pane-p (window-buffer w))))
                           (window-list nil 'nomini)))
        (ignore-errors (delete-window win))))))

(defun rsr/agent-keel--pane-cwd ()
  "The cwd of this pane's terminal, from one `list' call, else `default-directory'."
  (or (and rsr/agent-keel--id
           (when-let* ((term (seq-find (lambda (tm) (equal (alist-get 'id tm) rsr/agent-keel--id))
                                       (rsr/agent-keel-list))))
             (alist-get 'cwd term)))
      default-directory))

(defun rsr/agent-keel--open-shell (dir group)
  "Open a silent shell in DIR for GROUP and return its pane."
  (let ((rsr/agent-keel--group-override group)
        (rsr/agent-sessions--tmux-window-options '(:silent t)))
    (rsr/agent-sessions--create-terminal dir)))

(defun rsr/agent-keel--split (split)
  "Open a new shell of this pane's group and cwd, then call SPLIT to show it.
The shell comes first: if it cannot be opened, no window is split."
  (let* ((group rsr/agent-keel--group)
         (cwd (rsr/agent-keel--pane-cwd))
         (buf (rsr/agent-keel--open-shell cwd group))
         ;; A combination of its own, so the split stays beside this pane.
         (window (let ((window-combination-limit t)) (funcall split))))
    (set-window-buffer window buf)
    (select-window window)
    buf))

(defun rsr/agent-keel-split-right ()
  "Split the window to the right with a new shell in this pane's directory."
  (interactive)
  (rsr/agent-keel--split #'split-window-right))

(defun rsr/agent-keel-split-below ()
  "Split the window below with a new shell in this pane's directory."
  (interactive)
  (rsr/agent-keel--split #'split-window-below))

(defun rsr/agent-keel-new-terminal ()
  "Open a new shell of this pane's repository in this window."
  (interactive)
  (unless (rsr/agent-keel-pane-p)
    (user-error "Not a keel pane"))
  (rsr/agent-keel--show-here
   (rsr/agent-keel--open-shell (rsr/agent-keel--group-dir rsr/agent-keel--group)
                               rsr/agent-keel--group)))

(defun rsr/agent-keel--step (n)
  "Show the terminal of this pane's repository N steps away, in this window.
Steps follow the dashboard's order and wrap around.  Nil when this pane is
the repository's only terminal."
  (let* ((group rsr/agent-keel--group)
         (panes (rsr/agent-keel--repo-terminals group))
         (here (seq-position panes (current-buffer))))
    (if (or (null here) (< (length panes) 2))
        (progn (message "No other terminal in %s" group) nil)
      (rsr/agent-keel--show-here (nth (mod (+ here n) (length panes)) panes)))))

(defun rsr/agent-keel-next-terminal ()
  "Show the next terminal of this pane's repository in this window."
  (interactive)
  (unless (rsr/agent-keel-pane-p)
    (user-error "Not a keel pane"))
  (rsr/agent-keel--step 1))

(defun rsr/agent-keel-previous-terminal ()
  "Show the previous terminal of this pane's repository in this window."
  (interactive)
  (unless (rsr/agent-keel-pane-p)
    (user-error "Not a keel pane"))
  (rsr/agent-keel--step -1))

(defun rsr/agent-keel-send-prefix ()
  "Send a literal C-b to the terminal."
  (interactive)
  (ghostel-send-key "b" "ctrl"))

(defun rsr/agent-keel--groups ()
  "The repositories that have a live pane, sorted."
  (sort (delete-dups (delq nil (mapcar (lambda (pane)
                                         (buffer-local-value 'rsr/agent-keel--group pane))
                                       (rsr/agent-keel--panes))))
        #'string<))

(defun rsr/agent-keel-choose ()
  "Pick a repository or a terminal and show it in this window.
A repository shows the terminal of it used last."
  (interactive)
  (let* ((panes (rsr/agent-keel--panes))
         (terminals (mapcar (lambda (b)
                              (cons (format "terminal %s [%s]"
                                            (or (buffer-local-value 'rsr/agent-session-title b)
                                                (buffer-name b))
                                            (buffer-local-value 'rsr/agent-keel--group b))
                                    b))
                            panes))
         (cands (append (mapcar (lambda (g) (concat "repository " g)) (rsr/agent-keel--groups))
                        (mapcar #'car terminals)))
         (pick (completing-read "Repository or terminal: " cands nil t)))
    (cond ((string-prefix-p "repository " pick)
           (when-let* ((buf (rsr/agent-keel--last-used-in
                             (substring pick (length "repository ")))))
             (rsr/agent-keel--show-here buf)))
          ((cdr (assoc pick terminals))
           (rsr/agent-keel--show-here (cdr (assoc pick terminals)))))))

(defun rsr/agent-keel--abbreviate-projects (dirs)
  "DIRS as abbreviated names without a trailing slash."
  (mapcar (lambda (d) (directory-file-name (abbreviate-file-name d))) dirs))

(defun rsr/agent-keel--magit-projects ()
  "Repositories Magit lists, abbreviated; nil when Magit is absent."
  (when (require 'magit-repos nil t)
    (rsr/agent-keel--abbreviate-projects (magit-list-repos))))

(defun rsr/agent-keel--projectile-projects ()
  "Projects Projectile already knows, abbreviated; never loads Projectile."
  (and (boundp 'projectile-known-projects)
       (rsr/agent-keel--abbreviate-projects projectile-known-projects)))

(defun rsr/agent-keel--known-projects ()
  "Magit's projects, then Projectile's, without duplicates."
  (delete-dups (append (rsr/agent-keel--magit-projects)
                       (rsr/agent-keel--projectile-projects))))

(defun rsr/agent-keel--sessionizer-candidates ()
  "The sessionizer's choices: each repository with a pane, then each project."
  (append (mapcar (lambda (g) (concat "repository " g)) (rsr/agent-keel--groups))
          (mapcar (lambda (p) (concat "project " p)) (rsr/agent-keel--known-projects))))

(defun rsr/agent-keel-sessionizer ()
  "Pick a repository or a project checkout and show it in this window.
A project shows its repository's terminal used last, or a new shell there."
  (interactive)
  (let* ((cands (rsr/agent-keel--sessionizer-candidates))
         (pick (completing-read "Repository or project: " cands nil t)))
    (cond ((string-prefix-p "repository " pick)
           (when-let* ((buf (rsr/agent-keel--last-used-in
                             (substring pick (length "repository ")))))
             (rsr/agent-keel--show-here buf)))
          ((string-prefix-p "project " pick)
           (let* ((dir (expand-file-name (substring pick (length "project "))))
                  (group (rsr/agent-keel-group-of dir)))
             (rsr/agent-keel--show-here (or (rsr/agent-keel--last-used-in group)
                                            (rsr/agent-keel--open-shell dir group))))))))

;;; Agent commands

;;;###autoload
(defun rsr/agent-keel-terminal (&optional plain)
  "Show this checkout's terminal used last in this window, or open a shell.
With PLAIN, open a plain ghostel shell instead."
  (interactive "P")
  (if plain
      (ghostel)
    (let ((group (if (rsr/agent-tmux-checkout default-directory)
                     (rsr/agent-keel-group-of default-directory)
                   (completing-read "Repository: " (rsr/agent-keel--groups)))))
      (rsr/agent-keel--show-here (or (rsr/agent-keel--last-used-in group)
                                     (rsr/agent-keel--open-shell default-directory group))))))

(defun rsr/agent-keel-agent (program)
  "Open a tracked terminal under keel and run PROGRAM in it."
  (require 'agent-sessions)
  (let* ((rsr/agent-sessions-terminal 'keel)
         (dashboard (derived-mode-p 'rsr/agent-sessions-mode))
         (buf (if dashboard
                  (or (rsr/agent-sessions--new-terminal-at-point)
                      (user-error "No worktree at point"))
                (rsr/agent-sessions--create-terminal default-directory))))
    (rsr/agent-sessions--terminal-send buf program)
    (unless dashboard
      (rsr/agent-sessions--ask-folder-for buf))
    buf))

;;;###autoload
(defun rsr/agent-keel-default (&optional prefix)
  "Open the configured default agent, or its alternate with PREFIX."
  (interactive "P")
  (require 'agent-sessions)
  (rsr/agent-keel-agent (rsr/agent-sessions-select-agent prefix)))

;;;###autoload
(defun rsr/agent-keel-claude ()
  "Open Claude Code in a new keel terminal."
  (interactive)
  (rsr/agent-keel-agent "claude"))

;;;###autoload
(defun rsr/agent-keel-pi ()
  "Open pi in a new keel terminal."
  (interactive)
  (rsr/agent-keel-agent "pi"))

;;;###autoload
(defun rsr/agent-keel-antigravity ()
  "Open Antigravity CLI in a new keel terminal."
  (interactive)
  (rsr/agent-keel-agent "agy"))

(provide 'agent-sessions-keel-layout)
;;; agent-sessions-keel-layout.el ends here
