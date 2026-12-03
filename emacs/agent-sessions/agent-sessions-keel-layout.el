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
another window without selecting it.  A window inside a set's place stands
for the whole place, and a member of a set brings the set as it was left,
around a member already on screen when the set has its place there."
  (rsr/agent-keel-save-layout)
  (if-let* ((win (get-buffer-window buf)))
      (progn
        (unless display (select-window win))
        (rsr/agent-keel--note-used buf)
        win)
    (let* ((set (rsr/agent-keel-set-of buf))
           ;; A member on screen: the set comes back together in its place,
           ;; around that member, and no other window changes.  Members
           ;; scattered by plain Emacs have no place, and BUF goes in alone.
           (place (and set (rsr/agent-keel--set-place set)))
           (set (and set (or place (null (rsr/agent-keel--member-windows set))) set))
           (selected (selected-window))
           (w (if place
                  (rsr/agent-keel--put-set set buf place)
                (rsr/agent-keel--show-in-window buf set display))))
      (if display
          (when (window-live-p selected) (select-window selected))
        (select-window w)
        (rsr/agent-keel--note-used buf))
      w)))

(defun rsr/agent-keel--show-in-window (buf set display)
  "Show pane BUF by `display-buffer', bringing SET; return BUF's window.
DISPLAY as for `rsr/agent-keel-show'."
  (let* ((before (window-list nil 'nomini))
         (places (rsr/agent-keel--places))
         (w (let ((display-buffer-overriding-action
                   (if (or display (car display-buffer-overriding-action))
                       display-buffer-overriding-action
                     rsr/agent-keel--here-action)))
              (if display
                  (display-buffer buf rsr/agent-tmux-other-window-action)
                (pop-to-buffer buf rsr/agent-tmux-other-window-action))
              (get-buffer-window buf))))
    (unless w
      (user-error "keel: no window to show %s in" (buffer-name buf)))
    ;; A window of another set's place was replaced: the place goes with it.
    ;; That set was captured before W changed.
    (when-let* (((memq w before))
                 (place (cdr (assq w places)))
                 ((not (equal (car place) set)))
                 (root (cdr place))
                 ((not (eq root w)))
                 ((not (window-live-p root))))
      (delete-other-windows-internal w root))
    (if set (rsr/agent-keel--put-set set buf w) w)))

(defun rsr/agent-keel--show-here (buf)
  "Show pane BUF in the selected window, or where it already is."
  (let ((display-buffer-overriding-action rsr/agent-keel--here-action))
    (rsr/agent-keel-show buf)))

(defun rsr/agent-keel--live-panes ()
  "The panes whose terminal is running: a pane a restarted owner lost is not."
  (seq-remove (lambda (b) (eq (buffer-local-value 'rsr/agent-keel--exit b) 'gone))
              (rsr/agent-keel--panes)))

(defun rsr/agent-keel--group-panes (group)
  "The live panes of GROUP."
  (seq-filter (lambda (b) (equal (buffer-local-value 'rsr/agent-keel--group b) group))
              (rsr/agent-keel--live-panes)))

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
    (if (memq buf (rsr/agent-keel--group-panes group))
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
  "Save the layout of every split set whose members are all on screen.
Return the set ids saved; a set with a member hidden, or whose members
plain Emacs scattered, is not saved."
  (interactive)
  (seq-filter #'rsr/agent-keel--set-capture (rsr/agent-keel--sets-on-screen)))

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
  "Save the layout a second from now, once, when a set's member is on screen."
  (when (and (not rsr/agent-keel--layout-timer)
             (rsr/agent-keel--sets-on-screen))
    (setq rsr/agent-keel--layout-timer
          (run-at-time 1 nil #'rsr/agent-keel--layout-save-now))))

;; Installed here: `agent-sessions-keel.el' adds it only behind the
;; restore of the old layouts, which is gone.
(add-hook 'window-configuration-change-hook #'rsr/agent-keel--layout-changed)

;;; Restoring one terminal

(defun rsr/agent-keel--restore-job (job)
  "Open the terminal JOB describes; return its new owner id, or nil.
JOB is (agent ROW OLD) or (shell (:owner-id :cwd :group))."
  (let* ((rsr/agent-sessions--tmux-window-options '(:silent t))
         (old nil)
         (new
          (pcase job
            (`(agent ,row ,id)
             (setq old id)
             (let ((rsr/agent-keel--seed id)
                   (rsr/agent-keel--group-override (plist-get (rsr/agent-keel--recorded id) :group)))
               (rsr/agent-sessions--restore-row row))
             (when-let* ((buf (rsr/agent-sessions--buffer-for-agent-session
                               (plist-get row :agent-sid))))
               (buffer-local-value 'rsr/agent-keel--id buf)))
            (`(shell ,shell)
             (setq old (plist-get shell :owner-id))
             (let ((rsr/agent-keel--seed old)
                   (rsr/agent-keel--group-override (plist-get shell :group)))
               (when-let* ((buf (rsr/agent-sessions--create-terminal (plist-get shell :cwd))))
                 (buffer-local-value 'rsr/agent-keel--id buf)))))))
    ;; The new terminal takes the old one's place in its set.
    (when (and old new)
      (ignore-errors (rsr/agent-keel-set-remap old new)))
    new))

;;; Split sets

;; A set is the panes made by C-b % and C-b " from one another, kept by
;; owner id so it outlives an Emacs or owner restart.  A set of one is no
;; set: its last member row goes when its other members do.

(defvar rsr/agent-keel--sets-db-ensured nil
  "The database handle the set tables were last made sure of in.")

(defvar rsr/agent-keel--set-counter 0
  "The count of sets made in this Emacs, for unique set ids.")

(defun rsr/agent-keel--sets-db ()
  "Make sure tables `keel_set_members' and `keel_sets' exist; return the db."
  (let ((db (rsr/agent-keel--db-ensure)))
    (unless (eq db rsr/agent-keel--sets-db-ensured)
      (sqlite-execute db "CREATE TABLE IF NOT EXISTS keel_set_members (
  owner_id TEXT PRIMARY KEY, set_id TEXT NOT NULL)")
      (sqlite-execute db "CREATE TABLE IF NOT EXISTS keel_sets (
  set_id TEXT PRIMARY KEY, state TEXT NOT NULL, updated_at INTEGER NOT NULL)")
      (setq rsr/agent-keel--sets-db-ensured db))
    db))

(defun rsr/agent-keel--set-new ()
  "A new set id."
  (format "%d-%d-%d" (emacs-pid) (truncate (float-time))
          (cl-incf rsr/agent-keel--set-counter)))

(defun rsr/agent-keel--set-id-of (owner-id)
  "The set id of terminal OWNER-ID, or nil."
  (caar (sqlite-select (rsr/agent-keel--sets-db)
                       "SELECT set_id FROM keel_set_members WHERE owner_id = ?"
                       (list owner-id))))

(defun rsr/agent-keel--set-members (set-id)
  "The owner ids of SET-ID, in the order they joined."
  (mapcar #'car (sqlite-select (rsr/agent-keel--sets-db)
                               "SELECT owner_id FROM keel_set_members
                                  WHERE set_id = ? ORDER BY rowid"
                               (list set-id))))

(defun rsr/agent-keel-set-of (buf)
  "The set id of pane BUF when its set has two or more members, else nil."
  (when-let* ((id (buffer-local-value 'rsr/agent-keel--id buf))
              (set (rsr/agent-keel--set-id-of id)))
    (and (cdr (rsr/agent-keel--set-members set)) set)))

(defun rsr/agent-keel--set-join (owner-id set-id)
  "Make terminal OWNER-ID a member of SET-ID."
  (sqlite-execute (rsr/agent-keel--sets-db)
                  "INSERT OR REPLACE INTO keel_set_members (owner_id, set_id) VALUES (?, ?)"
                  (list owner-id set-id)))

(defun rsr/agent-keel--set-forget (owner-id)
  "Take terminal OWNER-ID out of its set; a set left with one member goes."
  (when-let* ((set (rsr/agent-keel--set-id-of owner-id)))
    (let ((db (rsr/agent-keel--sets-db)))
      (sqlite-execute db "DELETE FROM keel_set_members WHERE owner_id = ?" (list owner-id))
      (unless (cdr (rsr/agent-keel--set-members set))
        (sqlite-execute db "DELETE FROM keel_set_members WHERE set_id = ?" (list set))
        (sqlite-execute db "DELETE FROM keel_sets WHERE set_id = ?" (list set))))))

(defun rsr/agent-keel--set-forget-on-end ()
  "Take an ending pane's terminal out of its set, from `kill-buffer-hook'.
A detach keeps the terminal running, so it keeps its set."
  (when (and (rsr/agent-keel-pane-p) (not rsr/agent-keel--detach-only) rsr/agent-keel--id)
    (ignore-errors (rsr/agent-keel--set-forget rsr/agent-keel--id))))

;; Global on purpose: `rsr/agent-keel--query-kill' has set `detach-only'
;; before any `kill-buffer-hook' runs.
(add-hook 'kill-buffer-hook #'rsr/agent-keel--set-forget-on-end)
;; A terminal marked ended elsewhere (k on its row, a startup mark) too.
(add-hook 'rsr/agent-keel-ended-functions #'rsr/agent-keel--set-forget)

(defun rsr/agent-keel-set-remap (old new)
  "Make terminal NEW take OLD's place in its set and in the set's state."
  (let ((db (rsr/agent-keel--sets-db)))
    (when-let* ((set (rsr/agent-keel--set-id-of old)))
      (sqlite-execute db "UPDATE keel_set_members SET owner_id = ? WHERE owner_id = ?"
                      (list new old))
      (when-let* ((text (caar (sqlite-select db "SELECT state FROM keel_sets WHERE set_id = ?"
                                             (list set)))))
        (let ((state (rsr/agent-keel--state-rename
                      (read text)
                      (lambda (name _kind)
                        (if (equal name (concat "keel:" old)) (concat "keel:" new) name))))
              (print-length nil) (print-level nil))
          (sqlite-execute db "UPDATE keel_sets SET state = ? WHERE set_id = ?"
                          (list (prin1-to-string state) set)))))))

;;; The set's place

;; A set's place is the window subtree that holds its members: the lowest
;; common ancestor of their windows.  It is the place only when every window
;; under it is a member or was in the set's last saved state, or when it is
;; the very window the set was last captured from or put in (a window the
;; user split off inside the place is kept that way).  Otherwise plain Emacs
;; has scattered the members, and the set has no place.

(defvar rsr/agent-keel--set-roots (make-hash-table :test 'equal)
  "Set id -> the window the set was last captured from or put in.")

(defvar rsr/agent-keel--set-windows (make-hash-table :test 'equal)
  "Set id -> the live windows of that window when it was recorded.")

(defun rsr/agent-keel--remember-place (set-id place)
  "Record PLACE, and the windows in it, as SET-ID's place."
  (puthash set-id place rsr/agent-keel--set-roots)
  (puthash set-id (rsr/agent-keel--subtree-windows place) rsr/agent-keel--set-windows))

(defun rsr/agent-keel--was-in-place-p (set-id window)
  "Non-nil unless a window of SET-ID's last place is live and none is in WINDOW.
A window that never held the set is not its place while the old one stands."
  (let ((last (seq-filter #'window-live-p (gethash set-id rsr/agent-keel--set-windows))))
    (or (null last)
        (seq-intersection last (rsr/agent-keel--subtree-windows window)))))

(defun rsr/agent-keel--member-windows (set-id &optional frame)
  "The live windows of FRAME showing a pane of SET-ID, in `window-list' order."
  (let ((ids (rsr/agent-keel--set-members set-id)))
    (seq-filter (lambda (w)
                  (let ((buf (window-buffer w)))
                    (and (rsr/agent-keel-pane-p buf)
                         (member (buffer-local-value 'rsr/agent-keel--id buf) ids))))
                (window-list frame 'nomini))))

(defun rsr/agent-keel--window-lca (windows)
  "The lowest window that is an ancestor-or-self of every one of WINDOWS."
  (let ((paths (mapcar (lambda (w)
                         (let ((path nil))
                           (while w (push w path) (setq w (window-parent w)))
                           path))
                       windows))
        (lca nil))
    (while (and paths (car paths)
                (seq-every-p (lambda (p) (and p (eq (car p) (caar paths)))) paths))
      (setq lca (caar paths)
            paths (mapcar #'cdr paths)))
    lca))

(defun rsr/agent-keel--state-buffers (state)
  "The buffer names STATE's windows show."
  (let ((names nil))
    (rsr/agent-keel--state-rename
     state (lambda (name kind)
             (when (eq kind 'buffer) (push name names))
             name))
    names))

(defun rsr/agent-keel--window-name (window)
  "The name WINDOW's buffer has in a state: \"keel:<id>\" for a pane."
  (let ((buf (window-buffer window)))
    (if (rsr/agent-keel-pane-p buf)
        (concat "keel:" (buffer-local-value 'rsr/agent-keel--id buf))
      (buffer-name buf))))

(defun rsr/agent-keel--set-state (set-id)
  "SET-ID's saved state, or nil."
  (when-let* ((text (caar (sqlite-select (rsr/agent-keel--sets-db)
                                         "SELECT state FROM keel_sets WHERE set_id = ?"
                                         (list set-id)))))
    (car (read-from-string text))))

(defun rsr/agent-keel--set-place (set-id)
  "The window holding SET-ID's members on the selected frame, or nil."
  (when-let* ((wins (rsr/agent-keel--member-windows set-id))
              (lca (rsr/agent-keel--window-lca wins)))
    (and (or (eq lca (gethash set-id rsr/agent-keel--set-roots))
             (and (rsr/agent-keel--was-in-place-p set-id lca)
                  (let ((known (rsr/agent-keel--state-buffers (rsr/agent-keel--set-state set-id))))
                    (seq-every-p (lambda (w) (or (memq w wins)
                                                 (member (rsr/agent-keel--window-name w) known)))
                                 (rsr/agent-keel--subtree-windows lca)))))
         lca)))

(defun rsr/agent-keel--sets-on-screen ()
  "The ids of the sets with a member on the selected frame."
  (delete-dups (delq nil (mapcar (lambda (w) (rsr/agent-keel-set-of (window-buffer w)))
                                 (rsr/agent-keel--pane-windows)))))

(defun rsr/agent-keel--places ()
  "An alist (WINDOW . (SET-ID . PLACE)) for each window inside a set's place."
  (let ((out nil))
    (dolist (set (rsr/agent-keel--sets-on-screen))
      (when-let* ((place (rsr/agent-keel--set-place set)))
        (dolist (w (rsr/agent-keel--subtree-windows place))
          (push (cons w (cons set place)) out))))
    out))

(defun rsr/agent-keel--set-capture (set-id)
  "Save SET-ID's place as its state; return the state, or nil.
Nil when the set has no place or a member's pane is not shown in it: the
layout is kept as it was the last time the set was whole.  History is left
out, and a pane shown twice is kept in its first window."
  (when-let* ((place (rsr/agent-keel--set-place set-id))
              (shown (mapcar #'window-buffer (rsr/agent-keel--subtree-windows place)))
              ((seq-every-p (lambda (id)
                              (let ((pane (rsr/agent-keel--buffer-for-owner-id id)))
                                (or (null pane) (memq pane shown))))
                            (rsr/agent-keel--set-members set-id))))
    (rsr/agent-keel--remember-place set-id place)
    (let* ((seen nil)
           (state (rsr/agent-keel--state-rename
                   (rsr/agent-keel--state-get place)
                   (lambda (name kind)
                     (cond ((not (eq kind 'buffer)) nil)
                           ((not (string-prefix-p "keel:" name)) name)
                           ((member name seen) "keel: shown twice")
                           (t (push name seen) name)))))
           (print-length nil) (print-level nil))
      (sqlite-execute (rsr/agent-keel--sets-db)
                      "INSERT OR REPLACE INTO keel_sets (set_id, state, updated_at)
                         VALUES (?, ?, ?)"
                      (list set-id (prin1-to-string state) (truncate (float-time))))
      state)))

(defun rsr/agent-keel--put-set (set-id buf window)
  "Put SET-ID as it was left into WINDOW, for its member BUF; return BUF's window.
WINDOW may be internal, the set's place: its windows are replaced.  A member
the saved state does not hold is split off below the last member."
  (let ((state (rsr/agent-keel--set-state set-id))
        (live (seq-filter #'rsr/agent-keel--buffer-for-owner-id
                          (rsr/agent-keel--set-members set-id))))
    (if (and state (seq-intersection (rsr/agent-keel--state-ids state) live))
        (rsr/agent-keel--state-put state window)
      (unless (window-live-p window)
        (let ((first (car (rsr/agent-keel--subtree-windows window))))
          (delete-other-windows-internal first window)
          (setq window first)))
      (set-window-buffer window buf))
    (dolist (id live)
      (let ((pane (rsr/agent-keel--buffer-for-owner-id id)))
        (unless (get-buffer-window pane)
          (let* ((place (rsr/agent-keel--set-place set-id))
                 (last (or (car (last (seq-filter
                                       (lambda (w) (memq w (rsr/agent-keel--member-windows set-id)))
                                       (rsr/agent-keel--subtree-windows place))))
                           (get-buffer-window buf)))
                 ;; A place of one window splits into a combination of its own.
                 (window-combination-limit (or (eq last place) window-combination-limit)))
            (set-window-buffer (split-window last nil 'below) pane)))))
    (when-let* ((place (rsr/agent-keel--set-place set-id)))
      (rsr/agent-keel--remember-place set-id place))
    (get-buffer-window buf)))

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
         (buf (or (rsr/agent-keel--open-shell cwd group)
                  (user-error "keel: no shell opened in %s" cwd)))
         (set (or (rsr/agent-keel--set-id-of rsr/agent-keel--id)
                  (let ((new (rsr/agent-keel--set-new)))
                    (rsr/agent-keel--set-join rsr/agent-keel--id new)
                    new)))
         (_ (rsr/agent-keel--set-join (buffer-local-value 'rsr/agent-keel--id buf) set))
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

(defun rsr/agent-keel--stop-of (buf)
  "The stop of pane BUF for C-b n and C-b p: its set's id, else BUF."
  (or (rsr/agent-keel-set-of buf) buf))

(defun rsr/agent-keel--stops (group)
  "GROUP's stops for C-b n and C-b p, in the dashboard's order.
A stop is a pane in no set, or a set's id once, at its first member's place."
  (delete-dups (mapcar #'rsr/agent-keel--stop-of (rsr/agent-keel--repo-terminals group))))

(defun rsr/agent-keel--stop-buffer (stop)
  "The pane to show for STOP: STOP itself, or the set's first member pane."
  (if (bufferp stop)
      stop
    (let ((panes (delq nil (mapcar #'rsr/agent-keel--buffer-for-owner-id
                                   (rsr/agent-keel--set-members stop)))))
      (or (seq-find (lambda (b) (memq b panes))
                    (rsr/agent-keel--repo-terminals
                     (buffer-local-value 'rsr/agent-keel--group (car panes))))
          (car panes)))))

(defun rsr/agent-keel--step (n)
  "Show the stop of this pane's repository N steps away, in this window.
A set is one stop, and from inside a set the next takes its whole place.
Steps follow the dashboard's order and wrap around.  Nil when this pane's
stop is the repository's only one."
  (let* ((group rsr/agent-keel--group)
         (stops (rsr/agent-keel--stops group))
         (here (seq-position stops (rsr/agent-keel--stop-of (current-buffer)))))
    (if (or (null here) (< (length stops) 2))
        (progn (message "No other terminal in %s" group) nil)
      (rsr/agent-keel--show-here
       (rsr/agent-keel--stop-buffer (nth (mod (+ here n) (length stops)) stops))))))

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
                                       (rsr/agent-keel--live-panes))))
        #'string<))

(defun rsr/agent-keel-choose ()
  "Pick a repository or a terminal and show it in this window.
A repository shows the terminal of it used last."
  (interactive)
  (let* ((panes (rsr/agent-keel--live-panes))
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
