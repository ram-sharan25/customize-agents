;;; agent-sessions-display.el --- Row navigation, jump, display and the major mode of agent-sessions

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'magit-section)
(require 'agent-sessions-base)
(require 'agent-sessions-wiring)
(require 'agent-sessions-db)
(require 'agent-sessions-terminals)
(require 'agent-sessions-store)
(require 'agent-sessions-shared)
(require 'agent-sessions-picker)
(require 'agent-workspace)
(require 'agent-attachments)
(require 'agent-sessions-render)

(defvar-local rsr/agent-sessions--view-filter nil
  "View filter for `rsr/agent-sessions--refresh': nil (all) or `working'.")

(defun rsr/agent-sessions--session-at-point ()
  (let ((section (magit-current-section)))
    (and section (eq (oref section type) 'rsr/agent-session-row)
         (rsr/agent-sessions--session-for-id (oref section value)))))

(defun rsr/agent-sessions--switch-project-read-command ()
  "Read one key from the `project-switch-commands' menu and return its command.
Returns `ignore' for anything unrecognised, so the menu closes instead of
re-prompting.  Built from project.el's own pieces (`project-prefix-map',
`project-switch-commands', `project--menu-prompt') so a user's customisation
of the dispatch menu still applies; the deprecated (KEY COMMAND LABEL) row
format is normalised the same way `project--switch-project-command' does.
Emacs 29 calls the prompt builder `project--keymap-prompt'; Emacs 30 renamed
it, so whichever this Emacs has is used."
  (let* ((menu (mapcar (lambda (row) (if (characterp (car row)) (reverse row) row))
                       project-switch-commands))
         (map (let ((temp (make-sparse-keymap)))
                (set-keymap-parent temp project-prefix-map)
                (dolist (row menu temp)
                  (when-let ((cmd (nth 0 row))
                             (keychar (nth 2 row)))
                    (define-key temp (vector keychar) cmd)))))
         (choice (let ((overriding-local-map map))
                   (read-key-sequence
                    (concat "Choose: "
                            (if (fboundp 'project--menu-prompt)
                                (project--menu-prompt)
                              (project--keymap-prompt))))))
         (command (lookup-key map choice)))
    (message nil)
    (if (and (commandp command)
             (or project-switch-use-entire-map (assq command menu)))
        command
      #'ignore)))

(defun rsr/agent-sessions--switch-project (dir)
  "`project-switch-project' in DIR, but dismissed by any unrecognised key.
`project--switch-project-command' loops until it reads a key it knows, so the
dispatch menu behaves like a mode you have to escape from.  Here RET on a
heading is a glance at what's available, so a stray key should just close the
menu rather than trap you in it.  The override is scoped to this call — the
looping behaviour everywhere else in Emacs is left alone."
  (cl-letf (((symbol-function 'project--switch-project-command)
             #'rsr/agent-sessions--switch-project-read-command))
    (project-switch-project dir)))

(defun rsr/agent-sessions-jump ()
  "Act on the thing at point.
On a session row, pop to its terminal.  Open a shared file or external link
and clear its highlight; a Linear link jumps to its issue's heading in
`rsr/agent-sessions-linear-org-file', or opens in the Linear app when the
issue is not there.  On a worktree or repo heading, open project.el's
dispatch menu in that directory (see `rsr/agent-sessions--switch-project').
With more than one window beside the dashboard, ace-window asks which one to
replace; see `rsr/agent-sessions--display-buffer-ace-if-several'."
  (interactive)
  (let ((display-buffer-overriding-action
         '(rsr/agent-sessions--display-buffer-ace-if-several)))
    (rsr/agent-sessions--jump)))

(defun rsr/agent-sessions--jump ()
  "The body of `rsr/agent-sessions-jump', in whatever window `display-buffer' picks."
  (let ((section (magit-current-section)))
    (pcase (and section (oref section type))
      ('rsr/agent-session-row
       (let* ((session (rsr/agent-sessions--session-for-id (oref section value)))
              (buf (and session (plist-get session :buffer))))
         (cond ((rsr/agent-keel-lost-p (oref section value))
                (message "Not running: R restarts it, k removes it"))
               ((buffer-live-p buf)
                (rsr/agent-sessions--show-terminal buf))
               (t (message "No session at point.")))))
      ('rsr/agent-session-workspace
       (rsr/agent-workspace--switch-to (plist-get (oref section value) :id)))
      (_ (message "Nothing to do here.")))))

(defun rsr/agent-sessions-display ()
  "Display the session at point in another window without selecting it."
  (interactive)
  (let* ((session (rsr/agent-sessions--session-at-point))
         (buf (and session (plist-get session :buffer))))
    (if (buffer-live-p buf)
        (rsr/agent-sessions--show-terminal buf t)
      (message "No session at point."))))

(defun rsr/agent-sessions--show-terminal (buf &optional display single)
  "Select session terminal BUF, or with DISPLAY only show it in another window.
A keel pane brings its split set unless SINGLE, and counts as looking at
its session.  The on-screen mark is moved here as well."
  (let ((pane (rsr/agent-keel-pane-p buf)))
    (unless (and pane single (not display))
      (rsr/agent-workspace--before-jump))
    (prog1
        (cond
         (pane
          (if (and single (not display))
              (rsr/agent-keel--show-here buf)
            (rsr/agent-keel-show buf display single))
          (rsr/agent-session--clear-attention buf))
         (display (display-buffer buf rsr/agent-sessions-other-window-action))
         (t (rsr/agent-sessions--pop-to-other-window buf)))
      (rsr/agent-sessions--mark-on-screen-soon))))

(defun rsr/agent-sessions--last-agent-buffer ()
  "The agent viewed before the one in front of the user, or nil.
Agents are the live buffers of `rsr/agent-sessions' entries, so plain shells
never count; recency is their `rsr/agent-session--viewed-at' stamp.  The newest is
skipped only when it is the agent in front, which the focus hook records in
`rsr/agent-sessions--last-focused-buffer'; a shell or other buffer in front
skips nothing."
  (let* ((agents (delete-dups
                  (seq-filter #'buffer-live-p
                              (mapcar (lambda (session) (plist-get session :buffer))
                                      (hash-table-values rsr/agent-sessions)))))
         (viewed (sort (seq-filter (lambda (buf)
                                     (buffer-local-value 'rsr/agent-session--viewed-at buf))
                                   agents)
                       (lambda (a b)
                         (time-less-p (buffer-local-value 'rsr/agent-session--viewed-at b)
                                      (buffer-local-value 'rsr/agent-session--viewed-at a))))))
    (if (eq (car viewed) rsr/agent-sessions--last-focused-buffer)
        (cadr viewed)
      (car viewed))))

(defun rsr/agent-sessions-visit-last-agent ()
  "Show the agent viewed before the current one; again to toggle back.
Unlike `previous-buffer' this goes by agent, not Emacs buffer, so buffers
that are not agents are skipped.  The agent replaces the selected window,
see `rsr/agent-sessions--display-buffer-here'."
  (interactive)
  (if-let ((buf (rsr/agent-sessions--last-agent-buffer)))
      (let ((display-buffer-overriding-action '(rsr/agent-sessions--display-buffer-here)))
        (rsr/agent-sessions--show-terminal buf))
    (message "No previous agent session")))

(defun rsr/agent-sessions--pop-to-other-window (buf)
  "Select BUF in another window, reusing one rather than splitting.
See `rsr/agent-sessions-other-window-action'."
  (pop-to-buffer buf rsr/agent-sessions-other-window-action))

(declare-function aw-select "ace-window")
(declare-function aw-window-list "ace-window")
(declare-function aw-split-window-fair "ace-window")
(defvar aw-ignored-buffers)
(defvar aw-ignore-on)

(defun rsr/agent-sessions--ace-pick (&optional split-lone)
  "A window picked with ace-window; the dashboard is never offered.
ace-window's dispatch keys still apply, so `b' then a letter splits that
window side by side (`v' one above the other) and returns the new half.
With one window to choose from there is no choice to make: split it when
SPLIT-LONE, else return nil, as also without ace-window installed.
Quitting the picker quits the command, rather than letting `display-buffer'
fall back to another window."
  (when (require 'ace-window nil t)
    (let* ((aw-ignore-on t)
           (aw-ignored-buffers (append (list rsr/agent-sessions-buffer-name
                                             rsr/agent-sessions-working-view-buffer-name)
                                       aw-ignored-buffers))
           (candidates (aw-window-list)))
      (cond
       ((cdr candidates)
        (let ((window (aw-select " Ace - Open" #'identity)))
          (if (window-live-p window) window (signal 'quit nil))))
       ((and candidates split-lone)
        (aw-split-window-fair (car candidates)))))))

(defun rsr/agent-sessions--display-buffer-ace-if-several (buffer alist)
  "`display-buffer' action for RET: ask with ace-window only given a choice.
A BUFFER already on screen, or a single window beside the dashboard, returns
nil, so the caller's action reuses that window without asking."
  (unless (get-buffer-window buffer)
    (let ((before (window-list)))
      (when-let ((window (rsr/agent-sessions--ace-pick)))
        (window--display-buffer buffer window
                                (if (memq window before) 'reuse 'window)
                                alist)))))

(defun rsr/agent-sessions--display-buffer-here (buffer alist)
  "`display-buffer' action for `C-c i l': BUFFER in the selected window.
It replaces that window's buffer, as `previous-buffer' would.  A BUFFER
already on screen keeps its window, since a second copy of the same terminal
is no use.  From a side, dedicated or minibuffer window (the dashboard)
return nil, so the caller's action picks a window instead."
  (let* ((selected (selected-window))
         (window (or (get-buffer-window buffer)
                     (and (not (window-parameter selected 'window-side))
                          (not (window-dedicated-p selected))
                          (not (window-minibuffer-p selected))
                          selected))))
    (when window
      (window--display-buffer buffer window 'reuse alist))))

(defun rsr/agent-sessions--display-buffer-in-ace-window (buffer alist)
  "`display-buffer' action for `o': show BUFFER in a window picked with ace-window.
Unlike RET it asks even between two windows, and a single window beside the
dashboard is split rather than replaced.  A window split for BUFFER is
deleted again by `q'.  A BUFFER already on screen returns nil, so the
caller's action selects it: a second copy of the same terminal is no use."
  (unless (get-buffer-window buffer)
    (let* ((before (window-list))
           (window (rsr/agent-sessions--ace-pick t)))
      (when window
        (window--display-buffer buffer window
                                (if (memq window before) 'reuse 'window)
                                alist)))))

(defun rsr/agent-sessions-jump-other-window ()
  "Like `rsr/agent-sessions-jump', but always in a window picked with ace-window.
RET replaces the only window beside the dashboard; this splits it instead, so
two sessions or a session and its file can sit side by side.  See
`rsr/agent-sessions--display-buffer-in-ace-window'.  A keel pane of a
split set brings the set into the picked space."
  (interactive)
  (let ((display-buffer-overriding-action
         '(rsr/agent-sessions--display-buffer-in-ace-window)))
    (rsr/agent-sessions--jump)))

(defun rsr/agent-sessions--row-locations ()
  "Return (POSITION . ID) for each session row, in buffer order."
  (let (rows last-start)
    (save-excursion
      (goto-char (point-min))
      (while (not (eobp))
        (let ((section (magit-current-section)))
          (when (and section
                     (eq (oref section type) 'rsr/agent-session-row)
                     (/= (oref section start) (or last-start -1)))
            (setq last-start (oref section start))
            (push (cons last-start (oref section value)) rows)))
        (forward-line 1)))
    (nreverse rows)))

(defun rsr/agent-sessions--nearby-session-id ()
  "Return the id of a session row next to the row at point.
Prefer the following row; when point is on the final row, return the previous
one.  Return nil when point is not on a session row or no other row exists."
  (let ((section (magit-current-section)))
    (when (and section (eq (oref section type) 'rsr/agent-session-row))
      (let* ((start (oref section start))
             (rows (rsr/agent-sessions--row-locations))
             (next (seq-find (lambda (row) (> (car row) start)) rows))
             (previous (seq-find (lambda (row) (< (car row) start))
                                 (reverse rows))))
        (cdr (or next previous))))))

(defun rsr/agent-sessions--goto-session-id (id)
  "Move point to the dashboard row for session ID and return non-nil.
Return nil without moving point when ID is no longer displayed."
  (let ((row (seq-find (lambda (candidate) (equal (cdr candidate) id))
                       (rsr/agent-sessions--row-locations))))
    (when row
      (goto-char (car row))
      t)))

(defun rsr/agent-sessions--context-at-point ()
  "Return (:path DIR :name NAME) for the session or repo at point."
  (let ((section (magit-current-section)))
    (catch 'found
      (while section
        (let ((value (oref section value)))
          (pcase (oref section type)
            ('rsr/agent-session-row
             (when-let* ((session (rsr/agent-sessions--session-for-id value))
                         (path (plist-get session :worktree-path)))
               (throw 'found (list :path path
                                   :name (plist-get session :worktree)))))
            ('rsr/agent-session-workspace
             (let* ((value (oref section value))
                    (ws (rsr/agent-workspace--get (plist-get value :id))))
               (throw 'found (list :path (plist-get ws :home)
                                   :name (plist-get value :name)))))))
        (setq section (oref section parent)))
      nil)))

(defun rsr/agent-sessions--rows ()
  "Return (LINE-POS . STATUS) for each session row, in order.
This is what the last render drew (`rsr/agent-sessions--row-status'), never a
fresh lookup: only the render path knows the displayed status."
  rsr/agent-sessions--row-status)

(defun rsr/agent-sessions--goto-row (direction predicate)
  "Move point to the next/previous row (DIRECTION is `next' or `prev').
When PREDICATE is non-nil, only rows whose status satisfies it are considered.
Hidden session rows remain candidates."
  (let* ((cur (line-beginning-position))
         (positions (mapcar #'car
                            (if predicate
                                (seq-filter (lambda (r) (funcall predicate (cdr r)))
                                            (rsr/agent-sessions--rows))
                              (rsr/agent-sessions--rows))))
         (target (pcase direction
                   ('next (seq-find (lambda (p) (> p cur)) positions))
                   ('prev (seq-find (lambda (p) (< p cur)) (reverse positions))))))
    (cond (target (goto-char target))
          ((null positions) (message "No matching row."))
          (t (message "No %s row." (if (eq direction 'next) "next" "previous"))))))

(defun rsr/agent-sessions-next ()
  "Move to the next session row."
  (interactive)
  (rsr/agent-sessions--goto-row 'next nil))

(defun rsr/agent-sessions-prev ()
  "Move to the previous session row."
  (interactive)
  (rsr/agent-sessions--goto-row 'prev nil))

(defun rsr/agent-sessions-toggle-sort ()
  "Toggle the dashboard between activity order and the stable order.
Activity order reorders on every hook event, so concurrently busy sessions
trade places constantly; the stable order is the default for that reason."
  (interactive)
  (setq rsr/agent-sessions-sort-by-activity
        (not rsr/agent-sessions-sort-by-activity))
  (rsr/agent-sessions--refresh-all)
  (message "Sorting by %s"
           (if rsr/agent-sessions-sort-by-activity
               "most recent activity"
             (if rsr/agent-sessions-sort-by-attention
                 "attention, then session age"
               "session age"))))

(defun rsr/agent-sessions-toggle-attention-sort ()
  "Toggle whether rows that need attention move to the top of their group.
Off, rows stay in creation order whatever their status."
  (interactive)
  (setq rsr/agent-sessions-sort-by-attention
        (not rsr/agent-sessions-sort-by-attention))
  (rsr/agent-sessions--refresh-all)
  (message (if rsr/agent-sessions-sort-by-attention
               "Rows needing attention move to the top"
             "Rows keep a fixed order")))

(defun rsr/agent-sessions-next-attention ()
  "Move to the next session that needs attention."
  (interactive)
  (rsr/agent-sessions--goto-row 'next #'rsr/agent-sessions--attention-p))

(defun rsr/agent-sessions-prev-attention ()
  "Move to the previous session that needs attention."
  (interactive)
  (rsr/agent-sessions--goto-row 'prev #'rsr/agent-sessions--attention-p))

(defun rsr/agent-sessions--group-at-point ()
  "Return (SCOPE KEYS KEY) for the reorderable thing at point, or nil.
SCOPE is its manual-order scope, KEYS the manual-order keys of every sibling
in its group in current display order, and KEY its own key.  The group is
re-derived from the live tree rather than scraped from the buffer, so the keys
are exactly what the next render will order."
  (let* ((section (magit-current-section))
         (nodes (rsr/agent-sessions--build-tree (rsr/agent-sessions--live-entries)))
         (ws-sec (rsr/agent-sessions--enclosing-section 'rsr/agent-session-workspace))
         (ws-id (and ws-sec (plist-get (oref ws-sec value) :id)))
         (wkey (and ws-sec (rsr/agent-sessions--workspace-key (oref ws-sec value))))
         (node (and ws-id (seq-find (lambda (n)
                                      (eql ws-id (plist-get (plist-get n :workspace) :id)))
                                    nodes))))
    (pcase (and section (oref section type))
      ('rsr/agent-session-workspace
       ;; The working view draws only its own workspaces: a swap with one it
       ;; hides would look like no move.  `--merge-order' keeps the hidden
       ;; ones' slots.
       (let* ((working (eq rsr/agent-sessions--view-filter 'working))
              (shown (and working (rsr/agent-workspace--working-view))))
         (list rsr/agent-sessions--workspaces-scope
               (cl-loop for n in nodes
                        for w = (plist-get n :workspace)
                        when (or (not working) (memq (plist-get w :id) shown))
                        collect (rsr/agent-sessions--workspace-key w))
               wkey)))
      ('rsr/agent-session-folder
       (when node
         (let ((folders (plist-get node :folders)))
           (list (rsr/agent-sessions--folders-scope ws-id)
                 (mapcar #'rsr/agent-sessions--folder-key folders)
                 (format "%s" (or (oref section value) "none"))))))
      ('rsr/agent-session-row
       (let* ((id (oref section value))
              ;; A not-running row is no live session; its entry has one.
              (session (or (rsr/agent-sessions--session-for-id id)
                           (plist-get (seq-find (lambda (e) (equal (plist-get e :id) id))
                                                (plist-get node :entries))
                                      :session))))
         (when (and node session)
           (let* ((folder-id (rsr/agent-sessions--folder-for-session session))
                  (folder (or (rsr/agent-sessions--folder folder-id)
                              (list :id nil :name "No folder")))
                  (members (rsr/agent-sessions--folder-entries
                            folder (plist-get node :entries))))
             (list (rsr/agent-sessions--folder-sessions-scope ws-id folder-id)
                   (mapcar #'rsr/agent-sessions--entry-order-key
                           (if rsr/agent-sessions-sort-by-activity
                               members
                             (rsr/agent-sessions--apply-manual-order
                              (rsr/agent-sessions--folder-sessions-scope
                               ws-id folder-id)
                              #'rsr/agent-sessions--entry-order-key
                              members)))
                   (rsr/agent-sessions--session-order-key session)))))))))

(defun rsr/agent-sessions--merge-order (saved visible)
  "Splice the VISIBLE key order into SAVED, keeping absent keys in place.
Each slot in SAVED held by a currently visible key is refilled from VISIBLE in
order, and visible keys SAVED doesn't know about are appended.  Rewriting a
group therefore never discards the remembered slot of a repo, worktree, or
session that simply isn't on screen right now (all its terminals closed, say)."
  (let ((queue visible)
        (vis (let ((h (make-hash-table :test 'equal)))
               (dolist (k visible) (puthash k t h))
               h))
        result)
    (dolist (k saved)
      (if (gethash k vis)
          (when queue (push (pop queue) result))
        (push k result)))
    (append (nreverse result) queue)))

(defun rsr/agent-sessions--persist-move (scope keys key delta)
  "Record KEY shifted by DELTA among KEYS within SCOPE, and save.
Returns non-nil when the order changed; messages and returns nil when KEY is
already at the end it is being moved towards."
  (let* ((pos (seq-position keys key))
         (dest (and pos (+ pos delta))))
    (cond
     ((null pos) (message "Nothing to reorder at point.") nil)
     ((or (< dest 0) (>= dest (length keys)))
      (message "Already %s in its group." (if (< delta 0) "first" "last"))
      nil)
     (t
      (let* ((swapped (copy-sequence keys))
             (table (rsr/agent-sessions--order-table))
             (old (gethash scope table))
             new)
        (setf (nth pos swapped) (nth dest keys)
              (nth dest swapped) key)
        (setq new (rsr/agent-sessions--merge-order old swapped))
        (puthash scope new table)
        ;; Hand both lists over so only the rows that actually moved are
        ;; written — for a transposition that is two of them.
        (rsr/agent-sessions--order-write-group scope old new)
        t)))))

(defun rsr/agent-sessions--move (delta)
  "Move the repo, folder, worktree, or session at point within its group."
  (if rsr/agent-sessions-sort-by-activity
      (message "Manual order is ignored while sorting by activity (press `s').")
      (pcase (rsr/agent-sessions--group-at-point)
        (`(,scope ,keys ,key)
         (when (rsr/agent-sessions--persist-move scope keys key delta)
           (rsr/agent-sessions--refresh-all)))
        (_ (message "Nothing to reorder at point.")))))

(defun rsr/agent-sessions-move-down ()
  "Move the repo, folder, worktree, or session down within its group.
Only the enclosing group is affected: a session moves among sessions of its
worktree or folder, and a folder or worktree moves within its repo.
The chosen order is written to `rsr/agent-sessions-db-file', so it survives
both the session and Emacs itself; a session is remembered by its buffer name,
so renaming one forgets its place.  Unavailable while sorting by activity
\(`s'), which reorders by recency on every event.  `C-c C-o' clears it again."
  (interactive)
  (rsr/agent-sessions--move 1))

(defun rsr/agent-sessions-move-up ()
  "Move the repo, worktree, or session at point one place up its group.
See `rsr/agent-sessions-move-down'."
  (interactive)
  (rsr/agent-sessions--move -1))

(defun rsr/agent-sessions-clear-manual-order ()
  "Forget the manual order (`M-n' / `M-p') and return to the automatic one.
With point inside a repo, folder, worktree, or on a session row, clears just that
item's group; with a prefix argument, clears every group."
  (interactive)
  (let ((table (rsr/agent-sessions--order-table)))
      (if current-prefix-arg
          (progn (clrhash table)
                 (rsr/agent-sessions--order-delete-all)
                 (rsr/agent-sessions--refresh-all)
                 (message "Manual order cleared everywhere."))
        (pcase (rsr/agent-sessions--group-at-point)
          (`(,scope ,_ ,_)
           (remhash scope table)
           (rsr/agent-sessions--order-delete-group scope)
           (rsr/agent-sessions--refresh-all)
           (message "Manual order cleared for this group."))
          (_ (message "Point is not in a reorderable group."))))))

(defun rsr/agent-sessions--sync-default-directory ()
  "Track the worktree/repo at point in `default-directory'.
This makes `C-x p' project commands (and anything else keyed off
`default-directory') operate on the worktree under the cursor."
  (let* ((ctx (rsr/agent-sessions--context-at-point))
         (dir (and ctx (plist-get ctx :path))))
    (when (and dir (file-directory-p dir))
      (setq default-directory (file-name-as-directory dir)))))

(define-derived-mode rsr/agent-sessions-mode magit-section-mode "Agent-Sessions"
  "Major mode listing agent sessions running in terminals, as a
workspace > folder > session tree.
Sections fold with TAB; Shift+TAB toggles overview; `F' manages moves,
folders and workspace names; `W' toggles working-view membership."
  ;; Cut long titles at the window edge rather than wrapping them: the
  ;; dashboard is meant to fit a narrow side window, one line per row.
  (setq-local truncate-lines t)
  (add-hook 'post-command-hook
            #'rsr/agent-sessions--sync-default-directory nil t)
  (add-hook 'window-size-change-functions
            #'rsr/agent-sessions--remember-window-width nil t))

(defun rsr/agent-sessions--remember-window-width (window)
  "Record WINDOW's width when it is the dashboard's left or right side window."
  (when (memq (window-parameter window 'window-side) '(left right))
    (setq rsr/agent-sessions--window-width (window-total-width window))))

;; `define-derived-mode' sets the parent keymap only when the map has none, and
;; the map itself is a `defvar' that survives reloading this file.  An Emacs
;; that loaded a version of this mode deriving from something else therefore
;; keeps that old parent forever — which cost us TAB: `tabulated-list-mode-map'
;; inherits `button-buffer-map', whose `forward-button' shadowed
;; `magit-section-toggle' ("No button").  Re-point it on every load.
(set-keymap-parent rsr/agent-sessions-mode-map magit-section-mode-map)

(defun rsr/agent-sessions--open-buffer (name &optional filter)
  "Open dashboard buffer NAME with view FILTER (nil or `working') and display it."
  (let ((buf (get-buffer-create name)))
    (with-current-buffer buf
      (unless (derived-mode-p 'rsr/agent-sessions-mode)
        (rsr/agent-sessions-mode))
      (setq-local rsr/agent-sessions--view-filter filter)
      (rsr/agent-sessions--refresh))
    (if rsr/agent-sessions-display-side
        (select-window
         (display-buffer-in-side-window
          buf `((side . ,rsr/agent-sessions-display-side)
                (slot . 0)
                (window-width . ,(or rsr/agent-sessions--window-width
                                     rsr/agent-sessions-window-width))
                (preserve-size . (t . nil)))))
      (pop-to-buffer buf))))

;;;###autoload
(defun rsr/agent-sessions-working-view ()
  "Open the working-view dashboard, listing only workspaces in the working view."
  (interactive)
  (rsr/agent-sessions--open-buffer
   rsr/agent-sessions-working-view-buffer-name 'working))

(defun rsr/agent-sessions--working-view-entries ()
  "Return working-view session items in dashboard order.
Each item is a plist (:entry ENTRY :workspace WS :folder FOLDER :unread N)."
  (let* ((rsr/agent-sessions--unread-table (rsr/agent-attachments--unread-table))
         (working-ids (rsr/agent-workspace--working-view))
         (nodes (seq-filter (lambda (node)
                              (memq (plist-get (plist-get node :workspace) :id)
                                    working-ids))
                            (rsr/agent-sessions--build-tree
                             (rsr/agent-sessions--live-entries))))
         items)
    (dolist (node nodes (nreverse items))
      (let* ((ws (plist-get node :workspace))
             (ws-id (plist-get ws :id))
             (entries (plist-get node :entries))
             (folders (cons (list :id nil) (plist-get node :folders))))
        (dolist (folder folders)
          (let* ((fid (plist-get folder :id))
                 (members (rsr/agent-sessions--folder-entries folder entries))
                 (ordered (if rsr/agent-sessions-sort-by-activity
                              members
                            (rsr/agent-sessions--apply-manual-order
                             (rsr/agent-sessions--folder-sessions-scope ws-id fid)
                             #'rsr/agent-sessions--entry-order-key members))))
            (dolist (entry ordered)
              (let* ((session (plist-get entry :session))
                     (key (rsr/agent-workspace--session-key session))
                     (unread (if key
                                 (rsr/agent-sessions--unread-of
                                  (rsr/agent-attachments--owner 'session key))
                               0)))
                (push (list :entry entry
                            :workspace ws
                            :folder (and fid (plist-get folder :name))
                            :unread unread)
                      items)))))))))

(defun rsr/agent-sessions--working-view-title (item)
  "Return display title for working-view picker ITEM."
  (let* ((entry (plist-get item :entry))
         (session (plist-get entry :session))
         (buf (plist-get session :buffer))
         (raw (rsr/agent-sessions--row-title
               (or (plist-get entry :title)
                   (and (buffer-live-p buf) (buffer-name buf))
                   (plist-get entry :id)
                   "session"))))
    (if (string-empty-p raw) "session" raw)))

(defun rsr/agent-sessions--working-view-affix (candidate item on-screen)
  "Affix CANDIDATE for working-view ITEM, marking buffers in ON-SCREEN."
  (let* ((entry (plist-get item :entry))
         (session (plist-get entry :session))
         (status (plist-get session :status))
         (buf (plist-get session :buffer))
         (current-p (and (buffer-live-p buf) (memq buf on-screen)))
         (folder (plist-get item :folder))
         (agent-type (plist-get session :agent-type))
         (unread (plist-get item :unread))
         (status-face (pcase status
                        ('needs-attention 'warning)
                        ('error 'error)
                        (_ (rsr/agent-sessions--status-face status))))
         (markers (rsr/agent-sessions--workspace-markers
                   (list :current current-p
                         :attention (rsr/agent-sessions--attention-p status)
                         :unread unread)
                   'face)))
    (list candidate
          (propertize (concat (rsr/agent-sessions--status-glyph status) " ")
                      'face status-face)
          (concat
           (when folder (propertize (concat "  " folder) 'face 'shadow))
           (when agent-type
             (propertize (concat "  " (format "%s" agent-type))
                         'face 'rsr/agent-session-agent))
           (when (eq status 'not-running)
             (propertize "  stopped" 'face 'shadow))
           (when (car markers)
             (propertize (concat "  " (car markers))
                         'face 'rsr/agent-session-on-screen-glyph))
           (cdr markers)))))

(defun rsr/agent-sessions--working-view-preview (item)
  "Preview ITEM's live terminal pane behind the popup, or nothing if not live."
  (when-let* ((entry (and (consp item) (plist-get item :entry)))
              (buf (plist-get (plist-get entry :session) :buffer))
              ((buffer-live-p buf)))
    (rsr/agent-attachments--preview-in-window (selected-window) buf)))

;;;###autoload
(defun rsr/agent-sessions-working-view-pick ()
  "Pick an agent or terminal from workspaces in the working view and jump to it."
  (interactive)
  (let* ((items (rsr/agent-sessions--working-view-entries))
         (on-screen (rsr/agent-sessions--on-screen-buffers))
         (choices (mapcar (lambda (item)
                            (cons (rsr/agent-sessions--working-view-title item) item))
                          items))
         (picked
          (rsr/agent-sessions--pick
           "Working view › " choices 'agent-working-view
           :ignore-case t
           :group (lambda (item) (plist-get (plist-get item :workspace) :name))
           :affix (lambda (candidate item)
                    (rsr/agent-sessions--working-view-affix candidate item on-screen))
           :preview (and choices
                         (cons 'on-demand #'rsr/agent-sessions--working-view-preview)))))
    (when picked
      (let* ((entry (plist-get picked :entry))
             (buf (plist-get (plist-get entry :session) :buffer)))
        (cond ((plist-get entry :lost)
               (message "Not running: R restarts it, k removes it"))
              ((buffer-live-p buf)
               (let ((display-buffer-overriding-action
                      '(rsr/agent-sessions--display-buffer-here)))
                 (rsr/agent-sessions--show-terminal buf nil t)))
              (t (message "No live terminal.")))))))

(provide 'agent-sessions-display)

;;; agent-sessions-display.el ends here
