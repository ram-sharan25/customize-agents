;;; agent-sessions-keel-layout.el --- keel panes shown in the place -*- lexical-binding: t -*-

;;; Commentary:

;; A terminal is a buffer: opening one shows it in the place it was opened
;; from (the selected window, or from the dashboard the window beside it),
;; and changes no other window.  A split set (from Task 3 on) is the only
;; unit kept; a group (the repository, as `rsr/agent-keel-group-of' names
;; it) is a label the headings and `C-b n'/`C-b p' read, not
;; a place on screen.  States name panes as "keel:<owner-id>", which
;; survives an Emacs restart.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'sqlite)
(require 'agent-sessions-keel)

(declare-function rsr/agent-sessions--create-terminal "agent-sessions")
(declare-function rsr/agent-sessions--checkout "agent-sessions")
(declare-function rsr/agent-sessions--terminal-send "agent-sessions")
(declare-function rsr/agent-sessions--new-terminal-at-point "agent-sessions")
(declare-function rsr/agent-sessions-select-agent "agent-sessions")
(declare-function rsr/agent-sessions--restore-row "agent-sessions")
(declare-function rsr/agent-sessions--buffer-for-agent-session "agent-sessions")
(declare-function rsr/agent-sessions--display-buffer-here "agent-sessions")
(declare-function rsr/agent-sessions--display-order "agent-sessions-render")
(declare-function rsr/agent-sessions--previewing-p "agent-sessions-picker")
(declare-function rsr/agent-sessions-end-terminal "agent-sessions-commands" (buf))
(declare-function rsr/agent-workspace--before-jump "agent-workspace")
(declare-function rsr/agent-workspace--get "agent-workspace" (id))
(declare-function rsr/agent-workspace--by-home "agent-workspace" (home))
(declare-function rsr/agent-workspace--buffer-member "agent-workspace" (buf))
(declare-function rsr/agent-workspace--landing-interactive "agent-workspace")
(declare-function rsr/agent-workspace-switch "agent-workspace" (&optional name))
(declare-function rsr/agent-workspace-from-repo "agent-workspace" (dir))
(declare-function rsr/agent-workspace--switch-to "agent-workspace" (id))
(declare-function rsr/agent-workspace--live "agent-workspace" ())
(declare-function rsr/agent-workspace--pick "agent-workspace"
                  (prompt category live &key projects prefix require-match))
(defvar rsr/agent-workspace--landing-override)
(defvar rsr/agent-workspace-current nil)
(defvar rsr/agent-workspace--replace-key nil)
(declare-function ghostel "ghostel")
(declare-function ghostel-send-key "ghostel")
(declare-function magit-list-repos "magit-repos")
(defvar projectile-known-projects)
(defvar rsr/agent-sessions-terminal)
(defvar rsr/agent-sessions--open-options)
(defvar rsr/agent-sessions-buffer-name)
(defvar rsr/agent-session-id->buffer)
(defvar rsr/agent-sessions-other-window-action)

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
  "STATE with each window's buffer name replaced by (FN NAME), history dropped."
  (cond
   ((not (consp state)) state)
   ((and (eq (car state) 'buffer) (stringp (cadr state)))
    (cons 'buffer (cons (funcall fn (cadr state)) (cddr state))))
   (t (let ((out nil) (rest state))
        (while (consp rest)
          (unless (memq (car-safe (car rest)) '(prev-buffers next-buffers))
            (push (rsr/agent-keel--state-rename (car rest) fn) out))
          (setq rest (cdr rest)))
        (nconc (nreverse out) rest)))))

(defun rsr/agent-keel--state-get (root &optional keep-duplicates)
  "The writable state of window ROOT, panes named \"keel:<owner-id>\".
A pane shown twice is kept in its first window only unless KEEP-DUPLICATES."
  (let ((seen nil))
    (rsr/agent-keel--state-rename
     (window-state-get root t)
     (lambda (name)
       (let ((buf (get-buffer name)))
         (if (not (rsr/agent-keel-pane-p buf))
             name
           (setq name (rsr/agent-keel--owner-key (buffer-local-value 'rsr/agent-keel--id buf)))
           (if (and (not keep-duplicates) (member name seen))
               "keel: shown twice"
             (push name seen)
             name)))))))

(defun rsr/agent-keel--state-put (state root)
  "Put STATE into window ROOT, mapping \"keel:<id>\" names to live panes.
A terminal with no pane keeps its \"keel:<id>\" name, which no buffer has,
so `window-state-put' drops its window.  A split STATE is put as a
combination of its own, never joined to ROOT's parent's."
  (let ((state (rsr/agent-keel--state-rename
                state
                (lambda (name)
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
  (seq-keep (lambda (x) (and (stringp x) (string-prefix-p "keel:" x) (substring x 5)))
            (flatten-tree state)))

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
  (unless (and (fboundp 'rsr/agent-sessions--previewing-p)
               (rsr/agent-sessions--previewing-p))
    (let ((buf (window-buffer (frame-selected-window frame))))
      (when (rsr/agent-keel-pane-p buf)
        (rsr/agent-keel--note-used buf)))))

(add-hook 'window-selection-change-functions #'rsr/agent-keel--note-selected)

(defun rsr/agent-keel-show (buf &optional display single)
  "Show pane BUF and select it, unless DISPLAY; return its window.
A pane already on screen keeps its window.  Otherwise it takes the selected
window, or from a side window (the dashboard) the window beside it; a
caller's `display-buffer-overriding-action' wins, and DISPLAY shows it in
another window without selecting it.  A window inside a set's place stands
for the whole place, and a member of a set brings the set as it was left,
around a member already on screen when the set has its place there.
With SINGLE, do not bring other members of BUF's split set."
  (rsr/agent-keel-save-layout)
  (if-let* ((win (get-buffer-window buf)))
      (progn
        (unless display (select-window win))
        (rsr/agent-keel--note-used buf)
        win)
    (let* ((set (and (not single) (rsr/agent-keel-set-of buf)))
           ;; A member on screen: the set comes back together in its place,
           ;; around that member, and no other window changes.  Members
           ;; scattered by plain Emacs have no place, and BUF goes in alone.
           (place (and set (rsr/agent-keel--set-place set)))
           (set (and set (or place (null (rsr/agent-keel--member-windows set))) set))
           (selected (selected-window))
           (w (if place
                  (rsr/agent-keel--put-set set buf place)
                (rsr/agent-keel--show-in-window buf set display single))))
      (if display
          (when (window-live-p selected) (select-window selected))
        (select-window w)
        (rsr/agent-keel--note-used buf))
      w)))

(defun rsr/agent-keel--show-in-window (buf set display &optional single)
  "Show pane BUF by `display-buffer', bringing SET; return BUF's window.
DISPLAY and SINGLE as for `rsr/agent-keel-show'."
  (let* ((before (unless single (window-list nil 'nomini)))
         (places (unless single (rsr/agent-keel--places)))
         (w (let ((display-buffer-overriding-action
                   (if (or display (car display-buffer-overriding-action))
                       display-buffer-overriding-action
                     rsr/agent-keel--here-action)))
              (if display
                  (display-buffer buf rsr/agent-sessions-other-window-action)
                (pop-to-buffer buf rsr/agent-sessions-other-window-action))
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

(defun rsr/agent-keel--show-here (buf &optional bring-set)
  "Show pane BUF in the selected window, or where it already is.
Only bring the other panes of its split set when BRING-SET is non-nil."
  (when (fboundp 'rsr/agent-workspace--before-jump)
    (rsr/agent-workspace--before-jump))
  (let ((display-buffer-overriding-action rsr/agent-keel--here-action))
    (rsr/agent-keel-show buf nil (not bring-set))))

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
That order is computed from data (`rsr/agent-sessions--display-order'), so
it is right with no dashboard buffer or a hidden one; a pane with no row
follows, oldest first."
  (let* ((panes (sort (rsr/agent-keel--group-panes group)
                      (lambda (x y)
                        (time-less-p
                         (or (buffer-local-value 'rsr/agent-session--created-at x) 0)
                         (or (buffer-local-value 'rsr/agent-session--created-at y) 0)))))
         (listed (delete-dups
                  (seq-filter (lambda (b) (memq b panes))
                              (mapcar (lambda (e) (plist-get (plist-get e :session) :buffer))
                                      (rsr/agent-sessions--display-order))))))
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
        (nth 3 (rsr/agent-sessions--checkout (buffer-local-value 'default-directory pane))))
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
  (if (and (fboundp 'rsr/agent-sessions--previewing-p)
           (rsr/agent-sessions--previewing-p))
      ;; Keep a preexisting save pending, but never capture a transient preview.
      (setq rsr/agent-keel--layout-timer (run-at-time 1 nil #'rsr/agent-keel--layout-save-now))
    (condition-case err
        (progn (rsr/agent-keel--record-cwds)
               (rsr/agent-keel-save-layout))
      (error (message "keel: saving the layout failed: %s" (error-message-string err))))))

(defun rsr/agent-keel--layout-changed (&rest _)
  "Save the layout a second from now, once, when a set's member is on screen."
  (unless (or rsr/agent-keel--layout-timer
              (and (fboundp 'rsr/agent-sessions--previewing-p)
                   (rsr/agent-sessions--previewing-p)))
    (when (rsr/agent-keel--sets-on-screen)
      (setq rsr/agent-keel--layout-timer
            (run-at-time 1 nil #'rsr/agent-keel--layout-save-now)))))

;; Installed here: `agent-sessions-keel.el' adds it only behind the
;; restore of the old layouts, which is gone.
(add-hook 'window-configuration-change-hook #'rsr/agent-keel--layout-changed)

;;; Restoring one terminal

(defun rsr/agent-keel--restore-job (job)
  "Open the terminal JOB describes; return its new owner id, or nil.
JOB is (agent ROW OLD) or (shell (:owner-id :cwd :group))."
  (let* ((rsr/agent-sessions--open-options '(:silent t))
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
                   (rsr/agent-workspace--replace-key
                    (rsr/agent-keel--workspace-member-key
                     old (plist-get (rsr/agent-keel--log-row-for old) :agent-sid)))
                   (rsr/agent-keel--group-override (plist-get shell :group)))
               (when-let* ((buf (rsr/agent-sessions--create-terminal (plist-get shell :cwd))))
                 (buffer-local-value 'rsr/agent-keel--id buf)))))))
    ;; The new terminal takes the old one's place in its set.
    (when (and old new)
      (ignore-errors (rsr/agent-keel-set-remap old new)))
    new))

;;; Split sets

;; A set is the panes made by C-b % and C-b " from one another, kept as
;; `set_id' on each terminal's record so it outlives an Emacs or owner
;; restart.  A set of one is no set: its last member leaves when the others do.

(defvar rsr/agent-keel--set-counter 0
  "The count of sets made in this Emacs, for unique set ids.")

(defun rsr/agent-keel--set-new ()
  "A new set id."
  (format "%d-%d-%d" (emacs-pid) (truncate (float-time))
          (cl-incf rsr/agent-keel--set-counter)))

(defun rsr/agent-keel--set-members (set-id)
  "The owner ids of SET-ID, oldest record first."
  (mapcar #'car (sqlite-select (rsr/agent-keel--db-ensure)
                               "SELECT owner_id FROM keel_terminals
                                  WHERE set_id = ? ORDER BY rowid"
                               (list set-id))))

(defun rsr/agent-keel-set-of (buf)
  "The set id of pane BUF when its set has two or more members, else nil."
  (when-let* ((id (buffer-local-value 'rsr/agent-keel--id buf))
              (set (plist-get (rsr/agent-keel--recorded id) :set-id)))
    (and (cdr (rsr/agent-keel--set-members set)) set)))

(defun rsr/agent-keel--set-join (owner-id set-id)
  "Make terminal OWNER-ID a member of SET-ID, or of no set when it is nil."
  (sqlite-execute (rsr/agent-keel--db-ensure)
                  "UPDATE keel_terminals SET set_id = ? WHERE owner_id = ?"
                  (list set-id owner-id)))

(defun rsr/agent-keel--set-forget (owner-id)
  "Take terminal OWNER-ID out of its set; a set left with one member goes."
  (when-let* ((set (plist-get (rsr/agent-keel--recorded owner-id) :set-id)))
    (let ((db (rsr/agent-keel--db-ensure)))
      (rsr/agent-keel--set-join owner-id nil)
      (unless (cdr (rsr/agent-keel--set-members set))
        (sqlite-execute db "UPDATE keel_terminals SET set_id = NULL WHERE set_id = ?"
                        (list set))
        (sqlite-execute db "DELETE FROM keel_sets WHERE set_id = ?" (list set))))))

(defun rsr/agent-keel--set-forget-on-end ()
  "Take an ending pane's terminal out of its set, from `kill-buffer-hook'.
A detach keeps the terminal running, so it keeps its set; so does a pane
whose terminal went with the owner, which `rsr/agent-keel--on-kill' detaches."
  (when (and (rsr/agent-keel-pane-p) rsr/agent-keel--id
             (not (or rsr/agent-keel--detach-only (eq rsr/agent-keel--exit 'gone))))
    (ignore-errors (rsr/agent-keel--set-forget rsr/agent-keel--id))))

;; Global on purpose: `rsr/agent-keel--query-kill' has set `detach-only'
;; before any `kill-buffer-hook' runs.
(add-hook 'kill-buffer-hook #'rsr/agent-keel--set-forget-on-end)
;; A terminal marked ended elsewhere (k on its row, a startup mark) too.
(add-hook 'rsr/agent-keel-ended-functions #'rsr/agent-keel--set-forget)

(defun rsr/agent-keel-set-remap (old new)
  "Make terminal NEW take OLD's place in its set and in the set's state."
  (when-let* ((set (plist-get (rsr/agent-keel--recorded old) :set-id)))
    (rsr/agent-keel--set-join old nil)
    (rsr/agent-keel--set-join new set)
    (when-let* ((state (rsr/agent-keel--set-state set)))
      (let ((state (rsr/agent-keel--state-rename
                    state
                    (lambda (name)
                      (if (equal name (rsr/agent-keel--owner-key old))
                          (rsr/agent-keel--owner-key new)
                        name))))
            (print-length nil) (print-level nil))
        (sqlite-execute (rsr/agent-keel--db-ensure) "UPDATE keel_sets SET state = ? WHERE set_id = ?"
                        (list (prin1-to-string state) set))))))

;;; The set's place

;; A set's place is the window the set was last split in, captured from or
;; put in, while that window stands and holds every member on screen.  Else
;; a member alone on screen is the place, and the set comes back around it.
;; With no member on screen the set comes to the window the user is in, as
;; any terminal does; members plain Emacs scattered have no place.

(defvar rsr/agent-keel--set-places (make-hash-table :test 'equal)
  "Set id -> the window the set was last split in, captured from or put in.")

(defun rsr/agent-keel--member-windows (set-id &optional frame)
  "The live windows of FRAME showing a pane of SET-ID, in `window-list' order."
  (let ((ids (rsr/agent-keel--set-members set-id)))
    (seq-filter (lambda (w)
                  (let ((buf (window-buffer w)))
                    (and (rsr/agent-keel-pane-p buf)
                         (member (buffer-local-value 'rsr/agent-keel--id buf) ids))))
                (window-list frame 'nomini))))

(defun rsr/agent-keel--set-state (set-id)
  "SET-ID's saved state, or nil."
  (when-let* ((text (caar (sqlite-select (rsr/agent-keel--db-ensure)
                                         "SELECT state FROM keel_sets WHERE set_id = ?"
                                         (list set-id)))))
    (car (read-from-string text))))

(defun rsr/agent-keel--set-place (set-id)
  "SET-ID's place on the selected frame, or nil."
  (let ((place (gethash set-id rsr/agent-keel--set-places))
        (wins (rsr/agent-keel--member-windows set-id)))
    (if (and (window-valid-p place)
             (eq (window-frame place) (selected-frame))
             (null (seq-difference wins (rsr/agent-keel--subtree-windows place))))
        place
      (and (null (cdr wins)) (car wins)))))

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
Nil when the set has no place or a member's pane is hidden: the layout is
kept as it was the last time the set was whole."
  (when-let* ((place (rsr/agent-keel--set-place set-id))
              ((seq-every-p (lambda (id)
                              (let ((pane (rsr/agent-keel--buffer-for-owner-id id)))
                                (or (null pane) (get-buffer-window pane))))
                            (rsr/agent-keel--set-members set-id))))
    (puthash set-id place rsr/agent-keel--set-places)
    (let ((state (rsr/agent-keel--state-get place))
          (print-length nil) (print-level nil))
      ;; Most window changes leave the set as it was: no write then.
      (unless (equal state (rsr/agent-keel--set-state set-id))
        (sqlite-execute (rsr/agent-keel--db-ensure)
                        "INSERT OR REPLACE INTO keel_sets (set_id, state, updated_at)
                           VALUES (?, ?, ?)"
                        (list set-id (prin1-to-string state) (truncate (float-time)))))
      state)))

(defun rsr/agent-keel--put-set (set-id buf window)
  "Put SET-ID as it was left into WINDOW, for its member BUF; return BUF's window.
WINDOW may be internal, the set's place: its windows are replaced.  A member
the saved state has never held is split off below the place."
  (let ((state (rsr/agent-keel--set-state set-id))
        (parent (window-parent window))
        (live (seq-filter #'rsr/agent-keel--buffer-for-owner-id
                          (rsr/agent-keel--set-members set-id))))
    (if (and state (seq-intersection (rsr/agent-keel--state-ids state) live))
        (rsr/agent-keel--state-put state window)
      (unless (window-live-p window)
        (let ((first (car (rsr/agent-keel--subtree-windows window))))
          (delete-other-windows-internal first window)
          (setq window first)))
      (set-window-buffer window buf))
    ;; The place is what now stands where WINDOW stood.
    (let ((place (get-buffer-window buf)))
      (while (and (window-parent place) (not (eq (window-parent place) parent)))
        (setq place (window-parent place)))
      (dolist (id live)
        (let ((pane (rsr/agent-keel--buffer-for-owner-id id)))
          (unless (get-buffer-window pane)
            (let ((window-combination-limit t))
              (set-window-buffer (split-window place nil 'below) pane))
            (setq place (window-parent place)))))
      (puthash set-id place rsr/agent-keel--set-places))
    (get-buffer-window buf)))

;;; Keys and the sessionizer

(defvar rsr/agent-keel-prefix-map
  (let ((m (make-sparse-keymap)))
    (define-key m (kbd "%") #'rsr/agent-keel-split-right)
    (define-key m (kbd "\"") #'rsr/agent-keel-split-below)
    (define-key m (kbd "c") #'rsr/agent-keel-new-terminal)
    (define-key m (kbd "n") #'rsr/agent-keel-next-terminal)
    (define-key m (kbd "p") #'rsr/agent-keel-previous-terminal)
    (define-key m (kbd "s") #'rsr/agent-workspace-switch)
    (define-key m (kbd "f") #'rsr/agent-keel-sessionizer)
    (define-key m (kbd "x") #'rsr/agent-keel-kill-pane)
    (define-key m (kbd "C-b") #'rsr/agent-keel-send-prefix)
    m)
  "The C-b prefix inside keel panes.  Add bindings with `define-key' in your config.")

;; `defvar' keeps the map of an older load: `C-b s' was the chooser there.
(define-key rsr/agent-keel-prefix-map (kbd "s") #'rsr/agent-workspace-switch)

(define-key rsr/agent-keel-pane-mode-map (kbd "C-b") rsr/agent-keel-prefix-map)

(defun rsr/agent-keel-kill-pane ()
  "End this pane's program and close its window.
Asks once.  Unlike \\[kill-buffer], which offers to leave the terminal running
with no pane, this always ends it.  The window is closed when another pane is
on screen to take its place; a pane alone keeps its window."
  (interactive)
  (unless (rsr/agent-keel-pane-p)
    (user-error "Not a keel pane"))
  (let ((buf (current-buffer))
        (win (selected-window))
        (workspace rsr/agent-workspace-current))
    (when (y-or-n-p (format "End %s and its program? " (buffer-name buf)))
      (if-let* ((lost (rsr/agent-keel--lost-for-owner rsr/agent-keel--id)))
          (rsr/agent-keel-forget-lost lost)
        (with-current-buffer buf (setq-local rsr/agent-keel--detach-only nil))
        ;; This command asked; the one teardown does not ask again, and it
        ;; refuses an owner that cannot be reached, where killing the buffer
        ;; would only detach and leave the program running with no pane.
        (when-let* ((reason (rsr/agent-sessions-end-terminal buf)))
          (message "keel: %s was not ended: %s" (buffer-name buf) reason)))
      (when (and (not (buffer-live-p buf))
                 (eql workspace rsr/agent-workspace-current)
                 (window-live-p win)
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
  "Open a silent shell in DIR from the user's current level and return its pane.
GROUP is the legacy keel group, used only without the workspace model."
  (let ((rsr/agent-keel--group-override group)
        (rsr/agent-workspace--landing-override
         (or rsr/agent-workspace--landing-override
             (rsr/agent-workspace--landing-interactive)))
        (rsr/agent-sessions--open-options '(:silent t)))
    (rsr/agent-sessions--create-terminal dir)))

(defun rsr/agent-keel--split (split)
  "Open a new shell of this pane's group and cwd, then call SPLIT to show it.
The shell comes first: if it cannot be opened, no window is split."
  (let* ((group rsr/agent-keel--group)
         (cwd (rsr/agent-keel--pane-cwd))
         (buf (or (rsr/agent-keel--open-shell cwd group)
                  (user-error "keel: no shell opened in %s" cwd)))
         (set (or (plist-get (rsr/agent-keel--recorded rsr/agent-keel--id) :set-id)
                  (let ((new (rsr/agent-keel--set-new)))
                    (rsr/agent-keel--set-join rsr/agent-keel--id new)
                    new)))
         (_ (rsr/agent-keel--set-join (buffer-local-value 'rsr/agent-keel--id buf) set))
         ;; A combination of its own, so the split stays beside this pane.
         (window (let ((window-combination-limit t)) (funcall split)))
         (place (gethash set rsr/agent-keel--set-places)))
    ;; A split inside the set's place keeps it; else the split is the place.
    (unless (and (window-valid-p place)
                 (memq (selected-window) (rsr/agent-keel--subtree-windows place)))
      (puthash set (window-parent window) rsr/agent-keel--set-places))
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
                               rsr/agent-keel--group)
   t))

(defun rsr/agent-keel--stop-of (buf)
  "The stop of pane BUF for C-b n and C-b p: its set's id, else BUF."
  (or (rsr/agent-keel-set-of buf) buf))

(defun rsr/agent-keel--stops (group &optional terminals)
  "GROUP's stops for C-b n and C-b p, in the dashboard's order.
A stop is a pane in no set, or a set's id once, at its first member's place.
TERMINALS is `rsr/agent-keel--repo-terminals' of GROUP when the caller has it."
  (delete-dups (mapcar #'rsr/agent-keel--stop-of
                       (or terminals (rsr/agent-keel--repo-terminals group)))))

(defun rsr/agent-keel--stop-buffer (stop &optional terminals)
  "The pane to show for STOP: STOP itself, or the set's first member pane.
TERMINALS is the workspace's `rsr/agent-keel--repo-terminals' when the caller
has it; the set's first member is the earliest of them."
  (if (bufferp stop)
      stop
    (let ((panes (delq nil (mapcar #'rsr/agent-keel--buffer-for-owner-id
                                   (rsr/agent-keel--set-members stop)))))
      (or (seq-find (lambda (b) (memq b panes))
                    (or terminals
                        (rsr/agent-keel--repo-terminals
                         (buffer-local-value 'rsr/agent-keel--group (car panes)))))
          (car panes)))))

(defun rsr/agent-keel--step (n)
  "Show the stop of this pane's workspace N steps away, in this window.
A set is one stop, and from inside a set the next takes its whole place.
Steps follow the dashboard's order and wrap around.  Nil when this pane's
stop is the workspace's only one."
  (let* ((group rsr/agent-keel--group)
         (terminals (rsr/agent-keel--repo-terminals group))
         (stops (rsr/agent-keel--stops group terminals))
         (here (seq-position stops (rsr/agent-keel--stop-of (current-buffer)))))
    (if (or (null here) (< (length stops) 2))
        (progn (message "No other terminal in %s" group) nil)
      (rsr/agent-keel--show-here
       (rsr/agent-keel--stop-buffer (nth (mod (+ here n) (length stops)) stops) terminals) t))))

(defun rsr/agent-keel-next-terminal ()
  "Show the next terminal of this pane's workspace in this window."
  (interactive)
  (unless (rsr/agent-keel-pane-p)
    (user-error "Not a keel pane"))
  (rsr/agent-keel--step 1))

(defun rsr/agent-keel-previous-terminal ()
  "Show the previous terminal of this pane's workspace in this window."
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

(defun rsr/agent-keel--known-projects ()
  "Magit's repositories, then the projects Projectile already knows, abbreviated.
Projectile is never loaded."
  (delete-dups (mapcar (lambda (d) (directory-file-name (abbreviate-file-name d)))
                       (append (and (require 'magit-repos nil t) (magit-list-repos))
                               (bound-and-true-p projectile-known-projects)))))

(defun rsr/agent-keel-sessionizer ()
  "Switch to a workspace, or start one from a project checkout.
The choices are the live workspaces by name and the known projects.  A
workspace is switched to, its saved screen restored; a project is that
repository's workspace (a linked worktree resolves to its main checkout), made
when there is none, with a shell in it."
  (interactive)
  (let ((pick (rsr/agent-workspace--pick "Workspace or project › " 'agent-sessionizer
                                         (rsr/agent-workspace--live)
                                         :projects (rsr/agent-keel--known-projects)
                                         :prefix "workspace " :require-match t)))
    (cond ((consp pick) (rsr/agent-workspace--switch-to (plist-get pick :id)))
          ((stringp pick) (rsr/agent-workspace-from-repo (expand-file-name pick)))
          (t (user-error "Nothing chosen")))))

;;; Agent commands

(defun rsr/agent-keel--workspace-group (dir)
  "The name of the live workspace a terminal in DIR belongs to, or nil.
The workspace of this buffer's own terminal, else the one whose home is DIR's
checkout.  A pane's group is its workspace's name, which differs from the
repository's when two homes share a name (\"NAME (PARENT)\")."
  (let ((id (or (plist-get (rsr/agent-workspace--buffer-member (current-buffer)) :workspace-id)
                (when-let* ((home (nth 3 (rsr/agent-sessions--checkout dir))))
                  (plist-get (rsr/agent-workspace--by-home home) :id)))))
    (when-let* ((row (and id (rsr/agent-workspace--get id)))
                ((not (plist-get row :ended-at))))
      (plist-get row :name))))

;;;###autoload
(defun rsr/agent-keel-terminal (&optional plain)
  "Show this checkout's terminal used last in this window, or open a shell.
With PLAIN, open a plain ghostel shell instead."
  (interactive "P")
  (if plain
      (let ((rsr/agent-workspace--landing-override (rsr/agent-workspace--landing-interactive)))
        (rsr/agent-workspace--before-jump)
        (ghostel))
    (let ((group (or (rsr/agent-keel--workspace-group default-directory)
                     (if (rsr/agent-sessions--checkout default-directory)
                         (rsr/agent-keel-group-of default-directory)
                       (completing-read "Repository: " (rsr/agent-keel--groups))))))
      (rsr/agent-keel--show-here (or (rsr/agent-keel--last-used-in group)
                                     (rsr/agent-keel--open-shell default-directory group))))))

(defun rsr/agent-keel-agent (program)
  "Open a tracked terminal under keel and run PROGRAM in it."
  (require 'agent-sessions)
  (let* ((rsr/agent-sessions-terminal 'keel)
         (rsr/agent-workspace--landing-override (rsr/agent-workspace--landing-interactive))
         (dashboard (derived-mode-p 'rsr/agent-sessions-mode))
         (buf (if dashboard
                  (or (rsr/agent-sessions--new-terminal-at-point)
                      (user-error "No worktree at point"))
                (rsr/agent-sessions--create-terminal default-directory))))
    (rsr/agent-sessions--terminal-send buf program)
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
