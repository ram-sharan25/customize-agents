;;; agent-sessions-keel-layout.el --- keel groups, the area and arrangements -*- lexical-binding: t -*-

;;; Commentary:

;; A group (the repository, as `rsr/agent-keel-group-of' names it) lives in
;; one area of the frame: the largest window subtree around a pane window
;; whose windows all show panes of that group.  A pane `o' shows beside the
;; area is "loose": it may sit inside that subtree, but it is never recorded
;; in an arrangement and a switch moves it beside the area, not over it.  Switching group saves the
;; area's state as the old group's current arrangement and puts the new
;; group's into the area root, so no window outside the area is touched.
;; States name panes as "keel:<owner-id>", which survives an Emacs restart.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'sqlite)
(require 'agent-sessions-keel)

(declare-function rsr/agent-sessions--create-terminal "agent-sessions")
(declare-function rsr/agent-sessions--meta-get "agent-sessions")
(declare-function rsr/agent-sessions--meta-set "agent-sessions")
(declare-function rsr/agent-tmux-checkout "agent-sessions-tmux")
(declare-function rsr/agent-sessions--terminal-send "agent-sessions")
(declare-function rsr/agent-sessions--new-terminal-at-point "agent-sessions")
(declare-function rsr/agent-sessions--ask-folder-for "agent-sessions")
(declare-function rsr/agent-sessions-select-agent "agent-sessions")
(declare-function rsr/agent-sessions--db "agent-sessions")
(declare-function rsr/agent-sessions--log-rows "agent-sessions")
(declare-function rsr/agent-sessions--log-describe "agent-sessions")
(declare-function rsr/agent-sessions--log-annotate "agent-sessions")
(declare-function rsr/agent-sessions--log-label-width "agent-sessions")
(declare-function rsr/agent-sessions--never-saved-p "agent-sessions")
(declare-function rsr/agent-sessions--restore-row "agent-sessions")
(declare-function rsr/agent-sessions--buffer-for-agent-session "agent-sessions")
(declare-function ghostel "ghostel")
(declare-function ghostel-send-key "ghostel")
(declare-function magit-list-repos "magit-repos")
(defvar projectile-known-projects)
(defvar rsr/agent-sessions-terminal)
(defvar rsr/agent-sessions--tmux-window-options)
(defvar rsr/agent-tmux-other-window-action)

(defvar rsr/agent-keel--last-group nil
  "The group switched to last; the current group when no pane is on screen.")
(defvar rsr/agent-keel--arrangements (make-hash-table :test 'equal)
  "Group -> its arrangements, writable `window-state-get' states.")
(defvar rsr/agent-keel--arrangement-index (make-hash-table :test 'equal)
  "Group -> the index of its arrangement on screen.")

;;; The area

(defvar rsr/agent-keel-other-window nil
  "Non-nil to show a pane beside the area rather than in it.
Bound by the dashboard's `o'; see `rsr/agent-keel-show'.")

(defun rsr/agent-keel--pane-window-p (window)
  "Non-nil when WINDOW is live and shows a pane."
  (and (window-live-p window) (rsr/agent-keel-pane-p (window-buffer window))))

(defun rsr/agent-keel--loose-p (window)
  "Non-nil when WINDOW shows the pane `o' put there, outside every area."
  (and (window-live-p window)
       (eq (window-parameter window 'rsr/agent-keel-loose) (window-buffer window))))

(defun rsr/agent-keel--area-pane-window-p (window)
  "Non-nil when WINDOW shows a pane and may be part of an area."
  (and (rsr/agent-keel--pane-window-p window)
       (not (rsr/agent-keel--loose-p window))
       (not (window-parameter window 'window-side))))

(defun rsr/agent-keel--pane-windows (&optional frame)
  "The live windows of FRAME showing panes, most recently used first."
  (sort (seq-filter #'rsr/agent-keel--pane-window-p (window-list frame 'nomini))
        (lambda (a b) (> (window-use-time a) (window-use-time b)))))

(defun rsr/agent-keel--area-pane-windows (&optional frame)
  "The pane windows of FRAME that may be part of an area, most recent first."
  (seq-filter #'rsr/agent-keel--area-pane-window-p (rsr/agent-keel--pane-windows frame)))

(defun rsr/agent-keel--group-of-window (window)
  "The group of the pane WINDOW shows."
  (buffer-local-value 'rsr/agent-keel--group (window-buffer window)))

(defun rsr/agent-keel-current-group (&optional frame)
  "The group on screen in FRAME, else the one switched to last."
  (let ((sel (frame-selected-window frame)))
    (cond ((rsr/agent-keel--area-pane-window-p sel) (rsr/agent-keel--group-of-window sel))
          ((car (rsr/agent-keel--area-pane-windows frame))
           (rsr/agent-keel--group-of-window (car (rsr/agent-keel--area-pane-windows frame))))
          (t rsr/agent-keel--last-group))))

(defun rsr/agent-keel--subtree-windows (window)
  "The live windows of the subtree rooted at WINDOW."
  (if (window-live-p window)
      (list window)
    (let ((child (window-child window)) (out nil))
      (while child
        (setq out (nconc out (rsr/agent-keel--subtree-windows child))
              child (window-next-sibling child)))
      out)))

(defun rsr/agent-keel--area-root (&optional window)
  "The root of the area around WINDOW, or nil when no pane is on screen.
WINDOW defaults to the selected window when it shows a pane, else the most
recently used pane window.  The area is the highest window whose live
windows all show panes of WINDOW's group, or are loose; side windows are
never in it, and no loose window starts it."
  (let ((w (or window
               (and (rsr/agent-keel--area-pane-window-p (selected-window)) (selected-window))
               (car (rsr/agent-keel--area-pane-windows)))))
    (when (rsr/agent-keel--area-pane-window-p w)
      (let ((group (rsr/agent-keel--group-of-window w))
            (top w)
            (parent (window-parent w)))
        (while (and parent
                    (seq-every-p (lambda (lw)
                                   (or (rsr/agent-keel--loose-p lw)
                                       (and (rsr/agent-keel--area-pane-window-p lw)
                                            (equal (rsr/agent-keel--group-of-window lw) group))))
                                 (rsr/agent-keel--subtree-windows parent)))
          (setq top parent parent (window-parent parent)))
        top))))

(defun rsr/agent-keel--area-windows (root)
  "The live windows of the area ROOT, without its loose ones."
  (seq-remove #'rsr/agent-keel--loose-p (rsr/agent-keel--subtree-windows root)))

(defun rsr/agent-keel--lift-loose ()
  "Move the loose windows inside the area beside it; return the area root.
Each is split off the area's right edge again, so nothing put into the
area afterwards covers it."
  (let ((root (rsr/agent-keel--area-root)))
    (when-let* ((root)
                (loose (seq-filter #'rsr/agent-keel--loose-p
                                   (rsr/agent-keel--subtree-windows root))))
      (let ((anchor (car (rsr/agent-keel--area-windows root)))
            (selected (and (memq (selected-window) loose) (window-buffer (selected-window))))
            (bufs (mapcar #'window-buffer loose)))
        (mapc #'delete-window loose)
        (setq root (rsr/agent-keel--area-root anchor))
        (dolist (buf bufs)
          (let ((win (split-window root nil 'right)))
            (set-window-buffer win buf)
            (set-window-parameter win 'rsr/agent-keel-loose buf)
            (when (eq buf selected) (select-window win))))))
    root))

(defun rsr/agent-keel--area-window ()
  "The area root, or with no pane on screen the window a pane would take."
  (or (rsr/agent-keel--area-root)
      (let ((w (selected-window))
            (mru (get-mru-window nil nil t)))
        (when (rsr/agent-keel--loose-p mru) (setq mru nil))
        (if (and (not (window-parameter w 'window-side)) (not (window-minibuffer-p w))
                 (not (rsr/agent-keel--loose-p w)))
            (or mru w)
          (or mru (window-main-window))))))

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

(defun rsr/agent-keel--placeholder (id)
  "A buffer standing in for terminal ID, which the owner no longer has."
  (let ((buf (get-buffer-create (format "*keel: gone %s*" id))))
    (with-current-buffer buf
      (unless (derived-mode-p 'special-mode) (special-mode))
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (format "terminal %s is gone (the owner no longer has it)\n" id))))
    buf))

(defun rsr/agent-keel--state-put (state root)
  "Put STATE into window ROOT, mapping \"keel:<id>\" names to live panes.
A terminal with no pane shows as a placeholder; in a window's history it
is dropped."
  (window-state-put
   (rsr/agent-keel--state-rename
    state
    (lambda (name kind)
      (if-let* (((string-prefix-p "keel:" name))
                (id (substring name 5)))
          (if-let* ((buf (rsr/agent-keel--buffer-for-owner-id id)))
              (buffer-name buf)
            (and (eq kind 'buffer) (buffer-name (rsr/agent-keel--placeholder id))))
        name)))
   root 'safe))

;;; Arrangements

(defun rsr/agent-keel--area-state (root)
  "The writable state of the area ROOT, as if its loose windows were gone."
  (let ((anchor (car (rsr/agent-keel--area-windows root)))
        (loose (seq-filter #'rsr/agent-keel--loose-p (rsr/agent-keel--subtree-windows root))))
    (if (null loose)
        (rsr/agent-keel--state-get root)
      (save-window-excursion
        (mapc #'delete-window loose)
        (rsr/agent-keel--state-get (rsr/agent-keel--area-root anchor))))))

(defun rsr/agent-keel--capture-current ()
  "Store the area's state as the current group's current arrangement."
  (when-let* ((group (rsr/agent-keel-current-group))
              (root (rsr/agent-keel--area-root))
              ((equal (rsr/agent-keel--group-of-window
                       (car (rsr/agent-keel--area-windows root)))
                      group)))
    (let ((states (gethash group rsr/agent-keel--arrangements))
          (index (gethash group rsr/agent-keel--arrangement-index 0))
          (state (rsr/agent-keel--area-state root)))
      ;; One kept for `R' is not overwritten: the screen becomes a new one.
      (if (and (< index (length states))
               (not (rsr/agent-keel--kept-for-restore-p (nth index states))))
          (setf (nth index states) state)
        (setq index (length states)
              states (append states (list state))))
      (puthash group states rsr/agent-keel--arrangements)
      (puthash group index rsr/agent-keel--arrangement-index))))

(defun rsr/agent-keel--current-state (group)
  "GROUP's arrangement on screen, or nil."
  (nth (gethash group rsr/agent-keel--arrangement-index 0)
       (gethash group rsr/agent-keel--arrangements)))

(defun rsr/agent-keel--state-live-p (state)
  "Non-nil when a terminal STATE shows has a pane here."
  (seq-some #'rsr/agent-keel--buffer-for-owner-id (rsr/agent-keel--state-ids state)))

;; After a reboot the saved arrangements name terminals the owner no longer
;; has.  Until `R' brings them back (or is declined), such an arrangement is
;; kept: nothing puts it, so no "gone" placeholder takes a new pane's place,
;; and no capture overwrites it, so `R' still finds its shells.  The mark
;; is kept in `meta', so it outlives an Emacs restart before `R'.

(defun rsr/agent-keel--restore-pending ()
  "Non-nil from a startup after a reboot until `R' has run or been declined."
  (equal (rsr/agent-sessions--meta-get (rsr/agent-keel--db-ensure) "keel_restore_pending")
         "1"))

(defun rsr/agent-keel--set-restore-pending (on)
  "Mark a restore as pending when ON, else as done."
  (rsr/agent-sessions--meta-set (rsr/agent-keel--db-ensure) "keel_restore_pending"
                                (if on 1 0)))

(defun rsr/agent-keel--kept-for-restore-p (state)
  "Non-nil when STATE is an arrangement from before a reboot, kept for `R'."
  (and (rsr/agent-keel--state-ids state)
       (not (rsr/agent-keel--state-live-p state))
       (rsr/agent-keel--restore-pending)))

(defun rsr/agent-keel-switch-group (group)
  "Make GROUP the one in the area.  Non-nil when a state was put.
A state none of whose terminals has a pane is not put."
  (unless (equal group (rsr/agent-keel-current-group))
    (rsr/agent-keel--capture-current)
    (setq rsr/agent-keel--last-group group)
    (when-let* ((state (rsr/agent-keel--current-state group))
                ((rsr/agent-keel--state-live-p state)))
      (rsr/agent-keel--state-put state (or (rsr/agent-keel--lift-loose)
                                           (rsr/agent-keel--area-window)))
      t)))

(defun rsr/agent-keel--fill (buf root)
  "Make the subtree ROOT one window showing BUF; return that window."
  (let ((win (if (window-live-p root)
                 root
               (car (rsr/agent-keel--subtree-windows root)))))
    (set-window-buffer win buf)
    (unless (eq win root)
      (window-state-put (window-state-get win t) root 'safe))
    (get-buffer-window buf)))

(defun rsr/agent-keel--show-beside (buf display)
  "Show pane BUF in another window, as `o' shows any buffer; return the window.
No group switches and no arrangement changes.  A pane of a group other than
the current one is marked loose: it stays outside every area, so a later
capture does not record it and a switch does not replace it."
  (let ((group (buffer-local-value 'rsr/agent-keel--group buf))
        (current (rsr/agent-keel-current-group))
        (shown (get-buffer-window buf)))
    (if display
        (display-buffer buf rsr/agent-tmux-other-window-action)
      (pop-to-buffer buf rsr/agent-tmux-other-window-action))
    (let ((win (get-buffer-window buf)))
      (when (and win (not shown) current (not (equal group current)))
        (set-window-parameter win 'rsr/agent-keel-loose buf))
      win)))

(defun rsr/agent-keel-show (buf &optional display)
  "Show pane BUF in its group's area and select it, unless DISPLAY.
With `rsr/agent-keel-other-window', show it beside the area instead
\=(`rsr/agent-keel--show-beside').  Returns the window."
  (if rsr/agent-keel-other-window
      (rsr/agent-keel--show-beside buf display)
    (rsr/agent-keel--show-in-area buf display)))

(defun rsr/agent-keel--show-in-area (buf display)
  "Show pane BUF in its group's area, as `rsr/agent-keel-show' does.
A loose window showing BUF closes: the pane moves into its group's area."
  (dolist (win (get-buffer-window-list buf 'nomini))
    (when (rsr/agent-keel--loose-p win)
      (ignore-errors (delete-window win))))
  (let* ((group (buffer-local-value 'rsr/agent-keel--group buf))
         (before (selected-window))
         (put (rsr/agent-keel-switch-group group))
         (root (rsr/agent-keel--area-root))
         (area (and root (rsr/agent-keel--area-windows root)))
         (win (seq-find (lambda (w) (eq (window-buffer w) buf)) area)))
    ;; A put state may select one of its windows.
    (when (and display (window-live-p before))
      (select-window before))
    (unless win
      (setq win
            (cond
             ;; The area is another group's and GROUP has no arrangement.
             ((and area (not put)
                   (not (equal (rsr/agent-keel--group-of-window (car area)) group)))
              (rsr/agent-keel--fill buf (rsr/agent-keel--lift-loose)))
             (t (let ((target (cond ((memq (selected-window) area) (selected-window))
                                    (area (car (sort (copy-sequence area)
                                                     (lambda (a b) (> (window-use-time a)
                                                                      (window-use-time b))))))
                                    (t (rsr/agent-keel--area-window)))))
                  (window--display-buffer buf target 'reuse nil)
                  target)))))
    (unless display (select-window win))
    (rsr/agent-keel--capture-current)
    win))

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

(defun rsr/agent-keel-new-arrangement ()
  "Add an arrangement to the current group: one window, a new shell."
  (interactive)
  (rsr/agent-keel--capture-current)
  (let* ((group (rsr/agent-keel-current-group))
         (buf (let ((rsr/agent-keel--group-override group)
                    (rsr/agent-sessions--tmux-window-options '(:silent t)))
                (rsr/agent-sessions--create-terminal (rsr/agent-keel--group-dir group))))
         (win (rsr/agent-keel--fill buf (or (rsr/agent-keel--lift-loose)
                                            (rsr/agent-keel--area-window))))
         (states (append (gethash group rsr/agent-keel--arrangements)
                         (list (rsr/agent-keel--state-get win)))))
    (select-window win)
    (setq rsr/agent-keel--last-group group)
    (puthash group states rsr/agent-keel--arrangements)
    (puthash group (1- (length states)) rsr/agent-keel--arrangement-index)
    win))

(defun rsr/agent-keel--cycle-arrangement (step)
  "Put the current group's arrangement STEP away from the one on screen."
  (rsr/agent-keel--capture-current)
  (when-let* ((group (rsr/agent-keel-current-group))
              (states (gethash group rsr/agent-keel--arrangements)))
    (let ((index (mod (+ step (gethash group rsr/agent-keel--arrangement-index 0))
                      (length states))))
      (puthash group index rsr/agent-keel--arrangement-index)
      (rsr/agent-keel--state-put (nth index states)
                                 (or (rsr/agent-keel--lift-loose)
                                     (rsr/agent-keel--area-window))))))

(defun rsr/agent-keel-next-arrangement ()
  "Show the current group's next arrangement."
  (interactive)
  (rsr/agent-keel--cycle-arrangement 1))

(defun rsr/agent-keel-previous-arrangement ()
  "Show the current group's previous arrangement."
  (interactive)
  (rsr/agent-keel--cycle-arrangement -1))

;;; Saved layouts

;; Each group's arrangements are rows of `keel_layouts' (made by
;; `rsr/agent-keel--db-ensure'), written a second after the windows change
;; and at exit, and read back at startup.

(defun rsr/agent-keel-save-layout ()
  "Write every group's arrangements and the current group to the database."
  (interactive)
  (rsr/agent-keel--capture-current)
  (let ((db (rsr/agent-keel--db-ensure))
        (now (truncate (float-time)))
        (print-length nil)
        (print-level nil))
    (with-sqlite-transaction db
      (maphash
       (lambda (group states)
         (let ((index (gethash group rsr/agent-keel--arrangement-index 0)))
           (sqlite-execute db "DELETE FROM keel_layouts WHERE group_name = ?" (list group))
           (seq-do-indexed
            (lambda (state i)
              (sqlite-execute
               db "INSERT INTO keel_layouts (group_name, arrangement, current, state, updated_at)
                   VALUES (?, ?, ?, ?, ?)"
               (list group i (if (= i index) 1 0) (prin1-to-string state) now)))
            states)))
       rsr/agent-keel--arrangements)
      (when-let* ((group (rsr/agent-keel-current-group)))
        (rsr/agent-sessions--meta-set db "keel_current_group" group)))))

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

(defun rsr/agent-keel-load-layouts ()
  "Fill the arrangement tables from the database; return the current group."
  (let ((db (rsr/agent-keel--db-ensure)))
    (clrhash rsr/agent-keel--arrangements)
    (clrhash rsr/agent-keel--arrangement-index)
    (pcase-dolist (`(,group ,i ,current ,state)
                   (sqlite-select db "SELECT group_name, arrangement, current, state
                                        FROM keel_layouts ORDER BY group_name, arrangement"))
      (puthash group (append (gethash group rsr/agent-keel--arrangements)
                             (list (car (read-from-string state))))
               rsr/agent-keel--arrangements)
      (when (eql current 1)
        (puthash group i rsr/agent-keel--arrangement-index)))
    (rsr/agent-sessions--meta-get db "keel_current_group")))

(defun rsr/agent-keel--state-ids (state)
  "The owner ids STATE's windows show."
  (let ((ids nil))
    (rsr/agent-keel--state-rename
     state (lambda (name kind)
             (when (and (eq kind 'buffer) (string-prefix-p "keel:" name))
               (push (substring name 5) ids))
             name))
    ids))

(defun rsr/agent-keel-restore-layout ()
  "Put the current group's saved arrangement back in the area.
Does nothing when none of its terminals has a pane.  When the owner answers
and no saved arrangement has a live terminal, that was a reboot: the
arrangements are kept for `R' (`rsr/agent-keel--kept-for-restore-p')."
  (interactive)
  (let* ((group (rsr/agent-keel-load-layouts))
         (state (and group (rsr/agent-keel--current-state group))))
    (if (and state (rsr/agent-keel--state-live-p state))
        (progn
          (rsr/agent-keel--state-put state (rsr/agent-keel--area-window))
          (setq rsr/agent-keel--last-group group))
      (let ((states (apply #'append (hash-table-values rsr/agent-keel--arrangements))))
        (when (and (seq-some #'rsr/agent-keel--state-ids states)
                   (not (seq-some #'rsr/agent-keel--state-live-p states))
                   (rsr/agent-keel--call '((op . "list"))))
          (rsr/agent-keel--set-restore-pending t))))))

;;; The reboot

;; After a reboot the owner is empty, but the database still knows each
;; group's arrangements and what ran in each terminal.  Agents are resumed
;; from the session log and shells are opened again, each new terminal
;; seeded with its old one's output file; then the arrangements are rewritten
;; to name the new terminals and put back.

(defun rsr/agent-keel--owner-id-for-agent (agent-sid)
  "The owner id of the terminal that last ran AGENT-SID, or nil.
A terminal opened before `keel_terminals' existed has its first dashboard
id as its owner id."
  (when-let* ((dashboard-id
               (caar (sqlite-select (rsr/agent-sessions--db)
                                    "SELECT emacs_sid FROM sessions WHERE agent_sid = ?
                                      ORDER BY id DESC LIMIT 1"
                                    (list agent-sid)))))
    (or (rsr/agent-keel--owner-id-for dashboard-id) dashboard-id)))

(defun rsr/agent-keel--shell-rows-to-restore (agent-owner-ids)
  "The shells to open again: (:owner-id :cwd :group), in arrangement order.
Every terminal in any arrangement of a group that has no pane, is not
one of AGENT-OWNER-IDS and never ran an agent.  A recorded cwd that is
gone gives way to the group's directory."
  (let ((out nil) (seen nil))
    (maphash
     (lambda (group states)
       (dolist (id (seq-mapcat (lambda (st) (reverse (rsr/agent-keel--state-ids st)))
                               states))
         (unless (or (member id seen) (member id agent-owner-ids)
                     (rsr/agent-keel--buffer-for-owner-id id)
                     (plist-get (rsr/agent-keel--log-row-for id) :agent-sid))
           (push id seen)
           (let ((cwd (plist-get (rsr/agent-keel--recorded id) :cwd)))
             (push (list :owner-id id
                         :cwd (if (and cwd (file-directory-p cwd))
                                  cwd
                                (rsr/agent-keel--group-dir group))
                         :group group)
                   out)))))
     rsr/agent-keel--arrangements)
    (nreverse out)))

(defun rsr/agent-keel--remap-arrangements (alist)
  "Rewrite every \"keel:OLD\" in every arrangement to \"keel:NEW\".
ALIST maps old owner ids to new ones."
  (let ((rename (lambda (name _kind)
                  (if-let* (((string-prefix-p "keel:" name))
                            (new (cdr (assoc (substring name 5) alist))))
                      (concat "keel:" new)
                    name))))
    (maphash (lambda (group states)
               (puthash group
                        (mapcar (lambda (st) (rsr/agent-keel--state-rename st rename))
                                states)
                        rsr/agent-keel--arrangements))
             rsr/agent-keel--arrangements)))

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

(defun rsr/agent-keel--restore-step (jobs done)
  "Open the first of JOBS, then the rest a second apart, then relay out.
DONE is the alist (OLD . NEW) of the owner ids opened so far."
  (let* ((job (car jobs))
         (old (if (eq (car job) 'agent) (nth 2 job) (plist-get (nth 1 job) :owner-id)))
         (new (condition-case err
                  (save-window-excursion (rsr/agent-keel--restore-job job))
                (error (message "keel: restoring %s failed: %s" old
                                (error-message-string err))
                       nil))))
    (when (and old new) (push (cons old new) done))
    (if (cdr jobs)
        (run-at-time 1.0 nil #'rsr/agent-keel--restore-step (cdr jobs) done)
      (rsr/agent-keel--remap-arrangements done)
      (rsr/agent-keel--set-restore-pending nil)
      (rsr/agent-keel-save-layout)
      (rsr/agent-keel-restore-layout)
      (message "keel: restored %d terminal(s)" (length done)))))

;;;###autoload
(defun rsr/agent-keel-restore-previous ()
  "After a reboot: resume the lost agents, reopen the shells, put the layout back.
Each new terminal shows its old one's output above a fresh prompt.  The
agents are those `rsr/agent-sessions-restore-previous' offers; the shells
are the other terminals of every group's arrangements."
  (interactive)
  (rsr/agent-keel-reattach)
  ;; The shells' rows are read below: their directories as of now.
  (rsr/agent-keel--record-cwds)
  (rsr/agent-keel-load-layouts)
  (let* ((rows (rsr/agent-sessions--log-rows
                "close_reason IN ('crash', 'emacs-exit')
                 AND closed_at = (SELECT MAX(closed_at) FROM sessions
                                   WHERE close_reason IN ('crash', 'emacs-exit'))"))
         (live (seq-filter (lambda (r)
                             (rsr/agent-sessions--buffer-for-agent-session
                              (plist-get r :agent-sid)))
                           rows))
         (gone (seq-filter (lambda (r)
                             (not (file-directory-p (plist-get r :worktree))))
                           rows))
         (unused (seq-filter #'rsr/agent-sessions--never-saved-p
                             (seq-difference rows (append live gone))))
         (todo (seq-difference rows (append live gone unused)))
         (olds (mapcar (lambda (r) (rsr/agent-keel--owner-id-for-agent
                                    (plist-get r :agent-sid)))
                       todo))
         (shells (rsr/agent-keel--shell-rows-to-restore (delq nil (copy-sequence olds)))))
    (if (and (null todo) (null shells))
        (progn
          (rsr/agent-keel--set-restore-pending nil)
          (message "Nothing to restore: %d already open, %d worktree(s) gone, %d never used."
                   (length live) (length gone) (length unused)))
      (with-output-to-temp-buffer "*Agent Sessions Restore*"
        (when todo
          (princ (format "Sessions from the last Emacs (%s):\n\n"
                         (rsr/agent-sessions--log-annotate (car todo))))
          (let ((width (rsr/agent-sessions--log-label-width todo)))
            (dolist (r todo)
              (princ (concat "  " (rsr/agent-sessions--log-describe r width) "\n")))))
        (when live
          (princ (format "\nAlready open, will be skipped: %d\n" (length live))))
        (dolist (r gone)
          (princ (format "\nWorktree gone, cannot restore: %s\n"
                         (plist-get r :worktree))))
        (when unused
          (princ (format "\nNever used, nothing to resume: %d\n" (length unused))))
        (princ (format "\nShells to bring back: %d (old output above a fresh shell)\n"
                       (length shells))))
      (if (not (y-or-n-p (format "Restore %d session(s) and %d shell(s)? "
                                 (length todo) (length shells))))
          (rsr/agent-keel--set-restore-pending nil)
        ;; Staggered, as `rsr/agent-sessions-restore-previous' does: shells
        ;; started all at once race their own startup.
        (run-at-time 0 nil #'rsr/agent-keel--restore-step
                     (append (cl-mapcar (lambda (row old) (list 'agent row old)) todo olds)
                             (mapcar (lambda (sh) (list 'shell sh)) shells))
                     nil)
        (message "Restoring %d session(s) and %d shell(s)…"
                 (length todo) (length shells))))))

;;; Keys, chooser and sessionizer

(defvar rsr/agent-keel-prefix-map
  (let ((m (make-sparse-keymap)))
    (define-key m (kbd "%") #'rsr/agent-keel-split-right)
    (define-key m (kbd "\"") #'rsr/agent-keel-split-below)
    (define-key m (kbd "c") #'rsr/agent-keel-new-arrangement)
    (define-key m (kbd "n") #'rsr/agent-keel-next-arrangement)
    (define-key m (kbd "p") #'rsr/agent-keel-previous-arrangement)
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
  (let* ((group (or rsr/agent-keel--group (rsr/agent-keel-current-group)))
         (cwd (rsr/agent-keel--pane-cwd))
         (buf (rsr/agent-keel--open-shell cwd group))
         (window (funcall split)))
    (set-window-buffer window buf)
    (select-window window)
    (rsr/agent-keel--capture-current)
    buf))

(defun rsr/agent-keel-split-right ()
  "Split the window to the right with a new shell in this pane's directory."
  (interactive)
  (rsr/agent-keel--split #'split-window-right))

(defun rsr/agent-keel-split-below ()
  "Split the window below with a new shell in this pane's directory."
  (interactive)
  (rsr/agent-keel--split #'split-window-below))

(defun rsr/agent-keel-send-prefix ()
  "Send a literal C-b to the terminal."
  (interactive)
  (ghostel-send-key "b" "ctrl"))

(defun rsr/agent-keel--groups ()
  "Every group known: arrangements, the database and live panes."
  (let ((groups nil))
    (maphash (lambda (g _) (push g groups)) rsr/agent-keel--arrangements)
    (maphash (lambda (g _) (push g groups)) rsr/agent-keel--arrangement-index)
    (dolist (row (sqlite-select (rsr/agent-keel--db-ensure)
                                "SELECT DISTINCT group_name FROM keel_terminals"))
      (push (car row) groups))
    (dolist (pane (rsr/agent-keel--panes))
      (push (buffer-local-value 'rsr/agent-keel--group pane) groups))
    (sort (delete-dups (delq nil groups)) #'string<)))

(defun rsr/agent-keel--enter-group (group)
  "Switch to GROUP and show its first pane when it had no arrangement."
  (unless (rsr/agent-keel-switch-group group)
    (when-let* ((pane (seq-find (lambda (b) (equal (buffer-local-value 'rsr/agent-keel--group b)
                                                   group))
                                (rsr/agent-keel--panes))))
      (rsr/agent-keel-show pane))))

(defun rsr/agent-keel-choose ()
  "Pick a group or a terminal and show it."
  (interactive)
  (let* ((panes (rsr/agent-keel--panes))
         (terminals (mapcar (lambda (b)
                              (cons (format "terminal %s [%s]"
                                            (or (buffer-local-value 'rsr/agent-session-title b)
                                                (buffer-name b))
                                            (buffer-local-value 'rsr/agent-keel--group b))
                                    b))
                            panes))
         (cands (append (mapcar (lambda (g) (concat "group " g)) (rsr/agent-keel--groups))
                        (mapcar #'car terminals)))
         (pick (completing-read "Group or terminal: " cands nil t)))
    (cond ((string-prefix-p "group " pick)
           (rsr/agent-keel--enter-group (substring pick (length "group "))))
          ((cdr (assoc pick terminals)) (rsr/agent-keel-show (cdr (assoc pick terminals)))))))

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
  "The sessionizer's choices: every group, then every known project."
  (append (mapcar (lambda (g) (concat "group " g)) (rsr/agent-keel--groups))
          (mapcar (lambda (p) (concat "project " p)) (rsr/agent-keel--known-projects))))

(defun rsr/agent-keel--group-has-panes-p (group)
  "Non-nil when GROUP has a pane or an arrangement."
  (or (gethash group rsr/agent-keel--arrangements)
      (seq-some (lambda (b) (equal (buffer-local-value 'rsr/agent-keel--group b) group))
                (rsr/agent-keel--panes))))

(defun rsr/agent-keel--open-in-group (dir)
  "Show DIR's group, opening a shell there when the group has nothing."
  (let ((group (rsr/agent-keel-group-of dir)))
    (if (rsr/agent-keel--group-has-panes-p group)
        (rsr/agent-keel--enter-group group)
      (rsr/agent-keel-show (rsr/agent-keel--open-shell dir group)))))

(defun rsr/agent-keel-sessionizer ()
  "Pick a group or a project checkout and show it, opening a shell if needed."
  (interactive)
  (let* ((cands (rsr/agent-keel--sessionizer-candidates))
         (pick (completing-read "Group or project: " cands nil t)))
    (cond ((string-prefix-p "group " pick)
           (rsr/agent-keel--enter-group (substring pick (length "group "))))
          ((string-prefix-p "project " pick)
           (rsr/agent-keel--open-in-group
            (expand-file-name (substring pick (length "project "))))))))

;;; Agent commands

;;;###autoload
(defun rsr/agent-keel-terminal (&optional plain)
  "Show this checkout's group, opening a shell there when it has no pane.
With PLAIN, open a plain ghostel shell instead."
  (interactive "P")
  (if plain
      (ghostel)
    (let* ((group (if (rsr/agent-tmux-checkout default-directory)
                      (rsr/agent-keel-group-of default-directory)
                    (completing-read "Group: " (rsr/agent-keel--groups))))
           (pane (seq-find (lambda (b) (equal (buffer-local-value 'rsr/agent-keel--group b)
                                              group))
                           (rsr/agent-keel--panes))))
      (if pane
          (rsr/agent-keel-show pane)
        (rsr/agent-keel-show (rsr/agent-keel--open-shell default-directory group))))))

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
