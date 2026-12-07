;;; agent-sessions-commands.el --- Dashboard commands, folder picker, terminals and notes of agent-sessions

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'magit-section)
(require 'org)
(require 'agent-sessions-base)
(require 'agent-sessions-wiring)
(require 'agent-sessions-db)
(require 'agent-sessions-terminals)
(require 'agent-sessions-store)
(require 'agent-sessions-shared)
(require 'agent-sessions-picker)
(require 'agent-sessions-render)
(require 'agent-sessions-display)
(require 'agent-workspace)
(require 'agent-attachments)

(defun rsr/agent-sessions--note-target-at-point ()
  "Return (KEYS . LABEL) for the note-bearing thing at point, or nil.
Point may be on a workspace heading or a session row — or inside
a note already rendered under one of those, which resolves to its parent so `e'
re-edits the note point is sitting in."
  (let ((section (magit-current-section)))
    (when (and section (eq (oref section type) 'rsr/agent-session-note))
      (setq section (oref section parent)))
    (pcase (and section (oref section type))
      ('rsr/agent-session-workspace
       (let ((value (oref section value)))
         (cons (list (rsr/agent-sessions--workspace-note-key value))
               (or (plist-get value :name) "workspace"))))
      ('rsr/agent-session-row
       (when-let* ((session (rsr/agent-sessions--session-for-id
                             (oref section value)))
                   ;; No id and no buffer name means nothing durable to hang a
                   ;; note on (a registry entry whose buffer is already gone).
                   (keys (rsr/agent-sessions--session-note-keys session)))
         (cons keys (rsr/agent-sessions--session-short-label session)))))))

(defun rsr/agent-sessions-note-newline ()
  "Insert a line break into the note being read in the minibuffer."
  (interactive)
  (insert "\n"))

(defun rsr/agent-sessions-edit-note (&optional remove)
  "Attach or edit a note on the repo, worktree, or session at point.
The note is free-form text shown under that thing's heading, foldable with TAB,
and persisted in `rsr/agent-sessions-db-file'.  Insert a line break with
\\<rsr/agent-sessions-note-minibuffer-map>\\[rsr/agent-sessions-note-newline] and
accept with \\[exit-minibuffer]; an empty note removes it.  With a prefix
argument (REMOVE), delete the note without prompting — emptying a many-line
note by hand is tedious, since \\[kill-line] only kills the line point is on."
  (interactive "P")
  (pcase (rsr/agent-sessions--note-target-at-point)
    (`(,keys . ,label)
     (let* ((existing (cdr (rsr/agent-sessions--note-find keys)))
            (note (if remove
                      ""
                    (string-trim
                     (read-from-minibuffer
                      (format "Note for %s (C-j for newline): " label)
                      existing rsr/agent-sessions-note-minibuffer-map)))))
       (rsr/agent-sessions--note-set keys note)
       (rsr/agent-sessions--refresh-all)
       (message (if (string-empty-p note)
                    "Note cleared for %s."
                  "Note saved for %s.")
                label)))
    (_ (message "Point is not on a workspace or a session."))))

(defun rsr/agent-sessions-copy-attachment ()
  "Copy the `agent-session:' link of the session at point.
It is the link `org-store-link' would store, so it can be pasted into another
terminal."
  (interactive)
  (let ((value (let ((org-store-link-plist nil))
                 (and (rsr/agent-sessions--store-link-for
                       (rsr/agent-sessions--session-at-point))
                      (plist-get org-store-link-plist :link)))))
    (if value
        (progn
          (kill-new value)
          (message "Copied %s" value))
      (message "No session at point."))))

(declare-function rsr/agent-keel-pane-p "agent-sessions-keel" (&optional buffer))
(declare-function rsr/agent-keel-reachable-p "agent-sessions-keel" ())
(declare-function rsr/agent-keel--recorded "agent-sessions-keel" (owner-id))

(defun rsr/agent-sessions--end-buffer (buf &optional ask)
  "Kill terminal buffer BUF, which ends its terminal and its row.
What ends them is BUF's own `kill-buffer-hook' (a keel pane ends its terminal
and its member, any other terminal its member).  The kill asks whether to
end the terminal too only when ASK is non-nil: `k' asks, an agent's kill does
not.  Return non-nil when the buffer went.  A buffer that lives on, because
the question was declined or quit with `C-g', is as it was: its next end is
its own."
  (when (buffer-live-p buf)
    ;; Bound in BUF, where a query function may be a buffer-local member.
    (with-current-buffer buf
      (let ((kill-buffer-query-functions (and ask kill-buffer-query-functions))
            (killed nil))
        (setq rsr/agent-sessions--ending t)
        (unwind-protect (setq killed (kill-buffer buf))
          (when (buffer-live-p buf)
            (with-current-buffer buf (setq rsr/agent-sessions--ending nil))))
        killed))))

(defun rsr/agent-sessions-end-terminal (buf)
  "End the terminal in BUF as `k' does, without asking.
Its process ends, its buffer and dashboard row go, and its workspace member
ends (`rsr/agent-workspace--member-ended': its attachments pass up, and the
workspace ends with its last row).  Return nil on success, else a one-line
reason nothing was ended.  A keel pane whose owner cannot be reached is not
ended: killing it would only detach, and the terminal would go on running."
  (cond
   ((not (buffer-live-p buf)) "it has no terminal buffer")
   ((and (rsr/agent-keel-pane-p buf) (not (rsr/agent-keel-reachable-p)))
    "the keel owner cannot be reached to end its terminal")
   (t
    (let ((owner (and (rsr/agent-keel-pane-p buf)
                      (buffer-local-value 'rsr/agent-keel--id buf))))
      (cond
       ((not (rsr/agent-sessions--end-buffer buf)) "the buffer would not die")
       ((and owner (not (eql 1 (plist-get (rsr/agent-keel--recorded owner) :ended))))
        "the keel owner did not end its terminal (only the pane went)"))))))

(defun rsr/agent-sessions-kill ()
  "Kill the session at point; a not-running row is forgotten."
  (interactive)
  (rsr/agent-sessions--kill-session))

(defun rsr/agent-sessions--kill-session ()
  "Kill the session at point and move to a neighboring session row.
A not-running row is forgotten: its record ends and its row goes."
  (let* ((dashboard (current-buffer))
         (section (magit-current-section))
         (lost (and section (eq (oref section type) 'rsr/agent-session-row)
                    (rsr/agent-keel-lost-p (oref section value))))
         (session (rsr/agent-sessions--session-at-point))
         (buf (and session (plist-get session :buffer)))
         (nearby-id (and (or lost (buffer-live-p buf))
                         (rsr/agent-sessions--nearby-session-id))))
    (cond
     (lost
      (rsr/agent-keel-forget-lost lost)
      (when (buffer-live-p dashboard)
        (with-current-buffer dashboard
          (rsr/agent-sessions--refresh-all)
          (when nearby-id
            (rsr/agent-sessions--goto-session-id nearby-id)))))
     ((not (buffer-live-p buf))
      (message "No session at point."))
     (t
      (when (rsr/agent-sessions--end-buffer buf t)
        ;; The terminal's kill-buffer hook refreshes the dashboard once, but
        ;; the deleted section cannot be restored and that refresh lands at
        ;; point-min.  Re-render defensively (for terminals without the hook),
        ;; then select the adjacent surviving row by its stable session id.
        ;; Removing the workspace's last row ended it and restored the next
        ;; screen, which may have made another buffer current: go back to the
        ;; dashboard, or the render would erase that one.
        (when (buffer-live-p dashboard)
          (with-current-buffer dashboard
            (rsr/agent-sessions--refresh-all)
            (when nearby-id
              (rsr/agent-sessions--goto-session-id nearby-id)))))))))

(defun rsr/agent-sessions-mark-unread (&optional unmark)
  "Mark the session at point as unread — i.e. needing attention.
Gives the row the same highlight, `●' marker and `N'/`P'
reachability a hook-reported needs-attention has, for sessions you want to
come back to yourself.  With a prefix argument (UNMARK), clear the mark.
The mark also clears on its own once you focus the session's buffer."
  (interactive "P")
  (rsr/agent-sessions--mark-session-unread unmark))

(defun rsr/agent-sessions--mark-session-unread (unmark)
  "Set or clear the unread mark on the session row at point."
  (let* ((session (rsr/agent-sessions--session-at-point))
         (buf (and session (plist-get session :buffer))))
    (if (not (buffer-live-p buf))
        (message "No session at point.")
      (with-current-buffer buf
        (setq-local rsr/agent-session--marked-unread (not unmark)))
      (rsr/agent-sessions--refresh-all)
      (message (if unmark "Unread mark cleared." "Marked as needing attention.")))))

(defun rsr/agent-sessions-branch ()
  "Branch (fork) the agent session at point into a new session.
Opens a new terminal in the same worktree and forks the conversation, so the
new session shares its parent's history but gets its own session id
\(`claude --fork-session' / `codex fork').  The new session is tagged as
branched from the one at point, shown as `↳ from …' in the dashboard."
  (interactive)
  (let* ((session (rsr/agent-sessions--session-at-point))
         (agent (and session (plist-get session :agent-type)))
         (sid (and session (plist-get session :agent-session-id)))
         (path (and session
                    (or (plist-get session :worktree-path)
                        (let ((buf (plist-get session :buffer)))
                          (and (buffer-live-p buf)
                               (buffer-local-value 'default-directory buf)))))))
    (cond
     ((null session) (message "No session at point."))
     ((null sid) (message "Session at point has no resumable session id yet."))
     ((null path) (message "Session at point has no worktree to branch in."))
     (t (let ((rsr/agent-workspace--landing-override
               (rsr/agent-workspace--landing-for
                (rsr/agent-workspace--session-key session) nil)))
          (rsr/agent-session--spawn
           path agent sid rsr/agent-session-branch-commands
           (cons sid (rsr/agent-sessions--session-short-label session))))))))

(defun rsr/agent-sessions-mark-parent ()
  "Record that the session at point was branched from another session.
Prompts for the parent among the live sessions.  Use this to track a fork you
made outside the `b' command (e.g. running `claude --resume … --fork-session'
or `codex fork' by hand)."
  (interactive)
  (let* ((section (magit-current-section))
         (id (and section (eq (oref section type) 'rsr/agent-session-row)
                  (oref section value)))
         (session (and id (rsr/agent-sessions--session-for-id id))))
    (if (null session)
        (message "Point is not on a session row.")
      (let* ((self-sid (plist-get session :agent-session-id))
             (cands
              (delq nil
                    (mapcar (lambda (e)
                              (let ((es (plist-get e :session)))
                                ;; Exclude the target itself and any terminal
                                ;; running the *same* session (same conversation
                                ;; can't be its own parent — that would cycle).
                                (unless (or (equal (plist-get e :id) id)
                                            (and self-sid
                                                 (equal (plist-get es :agent-session-id)
                                                        self-sid)))
                                  (cons (rsr/agent-sessions--session-label es) es))))
                            (rsr/agent-sessions--live-entries))))
             (choice (and cands
                          (completing-read "Branched from: "
                                           (mapcar #'car cands) nil t)))
             (parent (and choice (cdr (assoc choice cands)))))
        (cond
         ((null cands) (message "No other sessions to branch from."))
         ((null parent) (message "No parent selected."))
         (t
          (let ((bf (cons (plist-get parent :agent-session-id)
                          (rsr/agent-sessions--session-short-label parent)))
                (buf (plist-get session :buffer))
                (real (gethash id rsr/agent-sessions)))
            ;; Set on the buffer so it survives future hook rebuilds, and on the
            ;; live registry entry (if any) so it shows immediately.
            (when (buffer-live-p buf)
              (with-current-buffer buf
                (setq-local rsr/agent-session--branched-from bf)))
            (when real
              (puthash id (plist-put real :branched-from bf) rsr/agent-sessions))
            (rsr/agent-sessions--refresh-all)
            (message "Marked as branched from %s" (cdr bf)))))))))

(defun rsr/agent-sessions-detach-parent ()
  "Detach the child session at point from its recorded fork parent."
  (interactive)
  (let* ((session (rsr/agent-sessions--session-at-point))
         (parent (and session (plist-get session :branched-from)))
         (buf (and session (plist-get session :buffer)))
         (id (and (buffer-live-p buf)
                  (buffer-local-value 'rsr/agent-session-id buf)))
         (real (and id (gethash id rsr/agent-sessions))))
    (cond
     ((null session) (message "Point is not on a session row."))
     ((null parent) (message "Session is not attached to a parent."))
     ((not (buffer-live-p buf)) (message "Session has no live buffer."))
     (t
      (with-current-buffer buf
        (setq-local rsr/agent-session--branched-from nil)
        (setq-local rsr/agent-session--parent-detached-p t))
      (when real
        (puthash id (plist-put (copy-sequence real) :branched-from nil)
                 rsr/agent-sessions))
      (rsr/agent-sessions--refresh-all)
      (message "Detached from %s." (cdr parent))))))

(defun rsr/agent-sessions-edit-title ()
  "Edit the title of the session at point.
The chosen title is stored as a user override on the session's buffer, so it
takes precedence over — and survives — the agent's own OSC title updates.
Clearing it (entering an empty string) restores the agent's live title."
  (interactive)
  (let* ((session (rsr/agent-sessions--session-at-point))
         (buf (and session (plist-get session :buffer))))
    (if (not (buffer-live-p buf))
        (message "No session at point.")
      (let* ((initial (with-current-buffer buf
                        (or rsr/agent-session-title-override
                            rsr/agent-session-title)))
             (new (string-trim (read-string "Session title: " initial))))
        (with-current-buffer buf
          (setq-local rsr/agent-session-title-override
                      (unless (string-empty-p new) new)))
        (rsr/agent-sessions--log-title buf)
        (rsr/agent-sessions--refresh-all)
        (message (if (string-empty-p new)
                     "Title override cleared."
                   (format "Title set to %s" new)))))))

(defun rsr/agent-sessions-cycle-state ()
  "Move the session at point to the next workflow state.
Cycles through `rsr/agent-sessions-states' and off the end back to no state.
With a prefix argument, pick a state directly instead — with this many of
them, a cycle is a poor way to reach a particular one."
  (interactive)
  (let* ((session (rsr/agent-sessions--session-at-point))
         (keys (and session (rsr/agent-sessions--session-note-keys session))))
    (if (not keys)
        (message "No session at point.")
      (let* ((current (rsr/agent-sessions--session-state session))
             (new (if current-prefix-arg
                      (let ((choice (completing-read
                                     "State (empty to clear): "
                                     rsr/agent-sessions-states nil t)))
                        (and (not (string-empty-p choice)) choice))
                    (rsr/agent-sessions--next-state current))))
        (rsr/agent-sessions--state-set keys new)
        (rsr/agent-sessions--refresh-all)
        (message (if new
                     (format "State: %s" new)
                   "State cleared."))))))

;; Shared by `F' and `+', so moving a session and placing a new one offer the
;; same choices.
(defun rsr/agent-sessions--folder-occupancy (folders)
  "Return an alist of FOLDERS' names to their live session counts.
A not-running row is not a live session, so it is not counted."
  (let ((entries (seq-remove (lambda (e) (plist-get e :lost))
                             (rsr/agent-sessions--live-entries))))
    (mapcar (lambda (folder)
              (cons (plist-get folder :name)
                    (length (rsr/agent-sessions--folder-entries folder entries))))
            folders)))

(defun rsr/agent-sessions--folder-annotation (occupancy)
  "Return a completion annotation function reading counts from OCCUPANCY.
`apply-partially', not a `lambda': this file is dynamically bound, so a lambda
would not keep OCCUPANCY once this returns, and the minibuffer calls it later."
  (apply-partially #'rsr/agent-sessions--folder-annotate occupancy))

(defun rsr/agent-sessions--folder-annotate (occupancy name)
  "The annotation for folder NAME: its live session count from OCCUPANCY."
  (when-let ((cell (assoc name occupancy)))
    (propertize (pcase (cdr cell)
                  (0 "  empty")
                  (1 "  1 session")
                  (n (format "  %d sessions" n)))
                'face 'completions-annotations)))

(defun rsr/agent-sessions--folder-confirm-delete (folder)
  "Ask, then delete FOLDER; return non-nil when it was deleted."
  (let ((members (seq-count (lambda (cell) (> (cdr cell) 0))
                            (rsr/agent-sessions--folder-occupancy (list folder)))))
    (when (y-or-n-p
           (format (if (zerop members)
                       "Delete folder %s? "
                     "Delete folder %s and unassign its sessions? ")
                   (plist-get folder :name)))
      (rsr/agent-sessions--folder-delete folder)
      t)))

(defun rsr/agent-sessions--move-candidates (own-ws-id)
  "Return (CHOICES . OCCUPANCY) for moving a row across live workspaces.
OWN-WS-ID comes first, then the remaining live workspaces.  Each workspace
offers its unfiled level, its folders, and a new-folder choice."
  (let* ((live (rsr/agent-workspace--live))
         (ordered (append (seq-filter (lambda (w) (eql (plist-get w :id) own-ws-id)) live)
                          (seq-remove (lambda (w) (eql (plist-get w :id) own-ws-id)) live)))
         choices occupancy)
    (dolist (ws ordered)
      (let* ((w-id (plist-get ws :id))
             (w-name (plist-get ws :name))
             (folders (rsr/agent-sessions--folders-for-workspace w-id))
             (counts (rsr/agent-sessions--folder-occupancy folders)))
        (push (cons w-name (list w-id nil)) choices)
        (cl-mapc (lambda (folder cell)
                   (let ((label (format "%s / %s" w-name (plist-get folder :name))))
                     (push (cons label (list w-id (plist-get folder :id))) choices)
                     (push (cons label (cdr cell)) occupancy)))
                 folders counts)
        (push (cons (format "%s / new folder…" w-name) (list w-id 'new)) choices)))
    (cons (nreverse choices) (nreverse occupancy))))

(defun rsr/agent-sessions--read-move-destination (own-ws-id)
  "Ask where to move a row: (WORKSPACE-ID FOLDER-ID) over every live workspace.
OWN-WS-ID's choices come first.  FOLDER-ID is nil for a workspace's unfiled
level; the \"new folder…\" choice makes the folder and returns it."
  (let* ((table (rsr/agent-sessions--move-candidates own-ws-id))
         (choices (car table))
         (occupancy (cdr table))
         (completion-extra-properties
          (list :annotation-function (rsr/agent-sessions--folder-annotation occupancy)
                :display-sort-function #'identity
                :cycle-sort-function #'identity))
         (picked (completing-read "Move to: " choices nil t))
         (target (or (cdr (assoc picked choices))
                     (user-error "Unknown destination: %s" picked)))
         (workspace (nth 0 target))
         (folder (nth 1 target)))
    (list workspace
          (if (eq folder 'new)
              (plist-get (rsr/agent-sessions--folder-create (read-string "New folder name: ") workspace)
                         :id)
            folder))))

(defun rsr/agent-sessions-folder-action ()
  "Move the row at point, manage a folder heading, or rename a workspace.
On a session or stopped row, moves it (and its attachments) to any folder or
workspace root across live workspaces.  On a folder heading, renames or deletes
it.  On a workspace heading, renames the workspace."
  (interactive)
  (rsr/agent-sessions--load-folders)
  (let* ((row (rsr/agent-sessions--enclosing-section 'rsr/agent-session-row))
         (row-id (and row (oref row value)))
         (session (and row-id (rsr/agent-sessions--session-for-id row-id)))
         (lost (and row-id (not session) (rsr/agent-keel-lost-p row-id)))
         (section (magit-current-section)))
    (when (and section (eq (oref section type) 'rsr/agent-session-note))
      (setq section (oref section parent)))
    (let ((ws-section (and section (eq (oref section type) 'rsr/agent-session-workspace)
                           section))
          (folder (and section
                       (eq (oref section type) 'rsr/agent-session-folder)
                       (oref section value)
                       (rsr/agent-sessions--folder (oref section value)))))
      (cond
       ((or session lost)
        (let* ((keys (and session (rsr/agent-sessions--member-keys session)))
               (member-key (or (car keys)
                               (and lost (rsr/agent-keel--workspace-member-key
                                          (plist-get lost :owner-id)
                                          (plist-get lost :agent-sid))))))
          (unless member-key
            (user-error "Select a row that can belong to a workspace"))
          (when (and session (not (rsr/agent-workspace--member member-key)))
            (dolist (old (cdr keys))
              (when (rsr/agent-workspace--member old)
                (rsr/agent-sessions--rekey-session old member-key))))
          (let* ((member (rsr/agent-workspace--member member-key))
                 (ws-parent (rsr/agent-sessions--enclosing-section 'rsr/agent-session-workspace))
                 (own-ws-id (or (plist-get member :workspace-id)
                                (and ws-parent (plist-get (oref ws-parent value) :id))))
                 (nearby (save-excursion
                           (goto-char (oref row start))
                           (rsr/agent-sessions--nearby-session-id)))
                 (destination (rsr/agent-sessions--read-move-destination own-ws-id))
                 (dest-ws (nth 0 destination))
                 (dest-folder (nth 1 destination)))
            (if member
                (rsr/agent-workspace-move member-key dest-ws dest-folder)
              (rsr/agent-workspace--member-set member-key dest-ws dest-folder)
              (when-let ((buf (and session (plist-get session :buffer)))
                         ((buffer-live-p buf)))
                (with-current-buffer buf
                  (setq-local rsr/agent-session--folder-id dest-folder))))
            (rsr/agent-sessions--refresh-all)
            (or (and nearby (rsr/agent-sessions--goto-session-id nearby))
                (rsr/agent-sessions--goto-session-id row-id)))))
       (folder
        (pcase (completing-read
                (format "%s: " (plist-get folder :name))
                '("Rename folder" "Delete folder") nil t)
          ("Rename folder"
           (rsr/agent-sessions--folder-rename
            folder (read-string "Folder name: " (plist-get folder :name)))
           (rsr/agent-sessions--refresh-all))
          ("Delete folder"
           (when (rsr/agent-sessions--folder-confirm-delete folder)
             (rsr/agent-sessions--refresh-all)))))
       (ws-section
        (let* ((id (plist-get (oref ws-section value) :id))
               (ws (rsr/agent-workspace--get id))
               (cur (or (plist-get ws :name)
                        (plist-get (oref ws-section value) :name))))
          (rsr/agent-workspace-rename id (read-string "Workspace name: " cur))
          (rsr/agent-sessions--refresh-all)))
       (t
        (user-error "Select a row, folder, or workspace"))))))

(defun rsr/agent-sessions-toggle-working-view ()
  "Toggle the workspace at point in or out of the working view."
  (interactive)
  (let* ((ws (rsr/agent-sessions--enclosing-section 'rsr/agent-session-workspace))
         (id (and ws (plist-get (oref ws value) :id))))
    (unless id (user-error "Select a workspace"))
    (let ((in-view (memq id (rsr/agent-workspace--working-view))))
      (rsr/agent-workspace--working-view-set id (not in-view))
      (rsr/agent-sessions--refresh-all)
      (message "%s %s the working view"
               (or (plist-get (oref ws value) :name) "Workspace")
               (if in-view "removed from" "added to")))))

(defun rsr/agent-sessions--folder-by-id (id)
  "Return the folder plist with ID, or nil."
  (rsr/agent-sessions--load-folders)
  (seq-find (lambda (f) (eql id (plist-get f :id))) rsr/agent-sessions--folders))

(defun rsr/agent-sessions--workspace-inbox-owners (workspace-id &optional folder-id)
  "Return the owners holding the inbox of WORKSPACE-ID, or of FOLDER-ID in it.
For a folder: the folder and every member in it.  For a workspace: the
workspace, each of its folders, and every member.  This is the set the
heading's unread mark counts."
  (let ((members (rsr/agent-workspace--members workspace-id)))
    (if folder-id
        (cons (rsr/agent-attachments--owner 'folder folder-id)
              (cl-loop for m in members
                       when (eql folder-id (plist-get m :folder-id))
                       collect (rsr/agent-attachments--owner 'session (plist-get m :key))))
      (append (list (rsr/agent-attachments--owner 'workspace workspace-id))
              (mapcar (lambda (f) (rsr/agent-attachments--owner 'folder (plist-get f :id)))
                      (rsr/agent-sessions--folders-for-workspace workspace-id))
              (mapcar (lambda (m) (rsr/agent-attachments--owner 'session (plist-get m :key)))
                      members)))))

(defun rsr/agent-sessions--inbox-owners-at-point ()
  "Return the attachment owner conses of the level at point.
A row is its session; a folder is the folder and its members; a workspace is
everything in it."
  (if (derived-mode-p 'rsr/agent-sessions-mode)
      (let ((section (magit-current-section)))
        (when (and section (eq (oref section type) 'rsr/agent-session-note))
          (setq section (oref section parent)))
        (pcase (and section (oref section type))
          ('rsr/agent-session-row
           (let* ((id (oref section value))
                  (session (rsr/agent-sessions--session-for-id id))
                  (lost (and (not session) (rsr/agent-keel-lost-p id)))
                  (key (cond (session (rsr/agent-workspace--session-key session))
                             (lost (rsr/agent-keel--workspace-member-key
                                    (plist-get lost :owner-id)
                                    (plist-get lost :agent-sid))))))
             (and key (list (rsr/agent-attachments--owner 'session key)))))
          ('rsr/agent-session-folder
           (when-let* (((integerp (oref section value)))
                       (folder (rsr/agent-sessions--folder-by-id (oref section value))))
             (rsr/agent-sessions--workspace-inbox-owners
              (plist-get folder :workspace-id) (plist-get folder :id))))
          ('rsr/agent-session-workspace
           (rsr/agent-sessions--workspace-inbox-owners
            (plist-get (oref section value) :id)))))
    ;; A terminal the dashboard has no entry for yet (a shell before its
    ;; first hook) is still a member.
    (when-let ((member (rsr/agent-workspace--buffer-member (current-buffer))))
      (list (rsr/agent-attachments--owner 'session (plist-get member :key))))))

(defun rsr/agent-sessions--inbox-owner-label (owner)
  "Return a short name for attachment OWNER: an agent's title, a folder or workspace name."
  (let ((key (cdr owner)))
    (pcase (car owner)
      ('session (or (car (seq-keep (lambda (e)
                                     (and (equal key (rsr/agent-attachments--entry-key e))
                                          (plist-get e :title)))
                                   (rsr/agent-sessions--live-entries)))
                    (caar (sqlite-select (rsr/agent-sessions--db)
                                         "SELECT title FROM sessions WHERE agent_sid = ? ORDER BY id DESC LIMIT 1"
                                         (list key)))
                    key))
      ('folder (or (plist-get (rsr/agent-sessions--folder-by-id (string-to-number key)) :name)
                   "folder"))
      ('workspace (or (plist-get (rsr/agent-workspace--get (string-to-number key)) :name)
                      "workspace"))
      (_ key))))

(defun rsr/agent-sessions-bring-in ()
  "Bring an inbox item of the level at point into an agent's session.
On a row, that session's items; on a folder, the folder's and its members';
on a workspace, everything in it.  An item of a member goes to that agent; an
item of a folder or workspace asks which live agent in the workspace should
read it.  Marks the item read, moves it to attachments, and refreshes."
  (interactive)
  (let* ((owners (rsr/agent-sessions--inbox-owners-at-point))
         (rows (and owners (rsr/agent-attachments--rows owners nil 'inbox))))
    (unless rows
      (user-error "Nothing in inbox at point"))
    (let* ((ordered (append (seq-filter (lambda (r) (null (plist-get r :read-at))) rows)
                            (seq-filter (lambda (r) (plist-get r :read-at)) rows)))
           (several-owners (cdr owners))
           (chosen (if (cdr ordered)
                       (let ((choices (mapcar (lambda (r)
                                                (cons (format "%s%s  (%s)"
                                                              (if several-owners
                                                                  (format "%s: "
                                                                          (rsr/agent-sessions--inbox-owner-label
                                                                           (cons (plist-get r :owner-kind)
                                                                                 (plist-get r :owner-key))))
                                                                "")
                                                              (or (plist-get r :label)
                                                                  (plist-get r :target))
                                                              (plist-get r :target))
                                                      r))
                                              ordered))
                             (completion-extra-properties
                              '(:display-sort-function identity
                                :cycle-sort-function identity)))
                         (cdr (assoc (completing-read "Bring in: " choices nil t) choices)))
                     (car ordered))))
      (rsr/agent-attachments-bring-in (plist-get chosen :id))
      (rsr/agent-sessions--refresh-if-visible))))

(defun rsr/agent-session-insert-org-link ()
  "Prompt for an Org link and paste it into the current terminal input."
  (interactive)
  (let ((terminal (current-buffer))
        (link (with-temp-buffer
                (org-mode)
                (call-interactively #'org-insert-link)
                (buffer-substring-no-properties (point-min) (point-max)))))
    (rsr/agent-sessions--terminal-paste terminal link)))

(defun rsr/agent-sessions--create-terminal (dir &optional name)
  "Open a new terminal in DIR named <NAME>-<backend>.
NAME defaults to DIR's basename (typically the worktree name).  The backend
is `rsr/agent-sessions-terminal'.  File the terminal using the bound workspace
placement, or the background rule; this constructor never uses point."
  (let* ((base (or name (file-name-nondirectory (directory-file-name dir))))
         (bufname (format "%s-%s" base rsr/agent-sessions-terminal))
         (silent (plist-get rsr/agent-sessions--open-options :silent))
         (rsr/agent-workspace--restoring (or rsr/agent-workspace--restoring silent))
         (buf (if (and silent (not (eq rsr/agent-sessions-terminal 'keel)))
                  (save-window-excursion (rsr/agent-sessions--terminal-open dir bufname))
                (unless (or silent (eq rsr/agent-sessions-terminal 'keel))
                  (rsr/agent-workspace--before-jump))
                (rsr/agent-sessions--terminal-open dir bufname))))
    ;; Keel registers before showing or persisting the pane.  Other backends
    ;; return the newly opened buffer here.
    (when (and (buffer-live-p buf) (not (rsr/agent-keel-pane-p buf)))
      (let ((default-directory (file-name-as-directory (expand-file-name dir))))
        (rsr/agent-workspace--register-terminal buf t)))
    buf))

(defun rsr/agent-sessions--goto-terminal-row (buf)
  "Move each dashboard's point to the row for terminal BUF, if it has one.
Creating a terminal re-renders the dashboards that are shown (a hidden one
is marked dirty and given the id to move to when it is drawn), and that render restores point
to the section it was on — the worktree or repo heading `+' was pressed on —
so a row that did not exist before it has to be sought out afterwards.  Both
the full dashboard and the working view are tried: the one `+' was pressed in
may be either, and a workspace the working view does not show leaves its
point alone.  The window points are set explicitly because the dashboard is
no longer the selected buffer by then (the new terminal is), and an
unselected window displays its own point, not the buffer's."
  (when-let ((id (and (buffer-live-p buf)
                      (buffer-local-value 'rsr/agent-session-id buf))))
    (dolist (dashboard (rsr/agent-sessions--dashboard-buffers))
      (with-current-buffer dashboard
        (if rsr/agent-sessions--dirty
            ;; Hidden and not drawn: the redraw that shows it goes there.
            (setq rsr/agent-sessions--pending-goto id)
          (when (rsr/agent-sessions--goto-session-id id)
            (dolist (win (get-buffer-window-list dashboard nil t))
              (set-window-point win (point)))))))))

(defun rsr/agent-sessions--section-sessions (section)
  "The sessions of every row under SECTION, at any depth."
  (let (sessions)
    (cl-labels ((walk (s)
                  (if (eq (oref s type) 'rsr/agent-session-row)
                      (when-let ((session (rsr/agent-sessions--session-for-id
                                           (oref s value))))
                        (push session sessions))
                    (mapc #'walk (oref s children)))))
      (walk section))
    (nreverse sessions)))

(defun rsr/agent-sessions--section-worktrees (section worktrees)
  "Those of WORKTREES that a row under SECTION runs in, in WORKTREES' order.
A row outside every listed worktree (an agent outside git) counts for none."
  (let ((paths (delete-dups
                (mapcar (lambda (session)
                          (rsr/agent-sessions--canonical-path
                           (plist-get session :worktree-path)))
                        (rsr/agent-sessions--section-sessions section)))))
    (seq-filter (lambda (wt)
                  (member (rsr/agent-sessions--canonical-path
                           (plist-get wt :path))
                          paths))
                worktrees)))

(defun rsr/agent-sessions-new-vterm (&optional ask)
  "Create a new vterm in the worktree at point.
Leaves the dashboard's point on the new terminal's row, so the thing just
created is what `k', `t', `e' and `n'/`p' act from.  On a workspace heading,
choose among that workspace's worktrees (with no folder prompt); on a folder
heading, the worktree its sessions share, or a choice when they span several.
With a prefix argument ASK, always choose.  Where it lands comes from point;
see `rsr/agent-sessions--new-terminal-at-point'."
  (interactive "P")
  (when-let ((buf (rsr/agent-sessions--new-terminal-at-point ask)))
    (rsr/agent-sessions--goto-terminal-row buf)))

(defun rsr/agent-sessions--new-terminal-at-point (&optional ask)
  "Open a terminal for the dashboard section at point; return it, or nil.
The terminal lands at point's level: the workspace's unfiled level on a
workspace heading, or the folder of the row or folder heading at point.  The
worktree is the row's; on a folder heading, the one its sessions share, asked
for only when they span several or ASK is non-nil; on a workspace heading,
asked for when its repository has several."
  (let* ((placement (rsr/agent-workspace--landing-interactive))
         (row (rsr/agent-sessions--enclosing-section 'rsr/agent-session-row))
         (ctx (rsr/agent-sessions--context-at-point))
         (folder-section (rsr/agent-sessions--enclosing-section
                          'rsr/agent-session-folder))
         (workspace (and placement (rsr/agent-workspace--get (plist-get placement :workspace-id))))
         (repo-root (plist-get workspace :home))
         (worktrees (and (not row) repo-root
                         (rsr/agent-sessions--all-worktrees repo-root)))
         (folder-worktrees (and folder-section worktrees (not ask)
                                (rsr/agent-sessions--section-worktrees
                                 folder-section worktrees)))
         (selected (cond ((null worktrees) nil)
                         ((= (length worktrees) 1) (car worktrees))
                         ((= (length folder-worktrees) 1)
                          (car folder-worktrees))
                         (t (let* ((labels (mapcar (lambda (wt)
                                                     (plist-get wt :label))
                                                   worktrees))
                                   (choice (completing-read "Worktree: " labels
                                                            nil t)))
                              (seq-find (lambda (wt)
                                          (equal choice (plist-get wt :label)))
                                        worktrees)))))
         (dir (or (plist-get selected :path) (plist-get ctx :path)
                  (and workspace (or (plist-get workspace :home) "~/"))))
         (name (or (plist-get selected :label) (plist-get ctx :name))))
    (if (or (null dir) (not (file-directory-p dir)))
        (progn (message "No worktree at point.") nil)
      (let* ((rsr/agent-workspace--landing-override placement)
             (target (plist-get rsr/agent-workspace--landing-override :workspace-id))
             ;; Opening from another workspace's row must not select its shell.
             (rsr/agent-sessions--open-options
              (if (and target rsr/agent-workspace-current
                       (not (eql target rsr/agent-workspace-current)))
                  (plist-put (copy-sequence rsr/agent-sessions--open-options) :silent t)
                rsr/agent-sessions--open-options)))
        (rsr/agent-sessions--create-terminal dir name)))))

;;;###autoload
(defun rsr/agent-session-switch-or-new ()
  "Switch to an agent session of the current project, or start a new one.
Prompts to pick among the sessions running in the current project's
worktree; choosing nothing (empty input) opens a new vterm in the project
root, like `+' in the dashboard.  With no sessions at all, goes straight to
creating one."
  (interactive)
  (let* ((rsr/agent-workspace--landing-override (rsr/agent-workspace--landing-interactive))
         (root (or (ignore-errors (project-root (project-current)))
                   default-directory))
         (sessions
          (seq-filter
           (lambda (entry)
             (let* ((s (plist-get entry :session))
                    (wp (or (plist-get s :worktree-path)
                            (let ((b (plist-get s :buffer)))
                              (and (buffer-live-p b)
                                   (buffer-local-value 'default-directory b))))))
               (and wp (file-equal-p wp root))))
           ;; A not-running row has no terminal to switch to.
           (seq-remove (lambda (e) (plist-get e :lost))
                       (rsr/agent-sessions--live-entries))))
         (cands
          (mapcar (lambda (entry)
                    (let* ((s (plist-get entry :session))
                           (buf (plist-get s :buffer)))
                      (cons (format "%s [%s %s]"
                                    (buffer-name buf)
                                    (plist-get s :agent-type)
                                    (plist-get s :status))
                            buf)))
                  sessions))
         (choice (and cands
                      (completing-read
                       (format "Agent session in %s (empty for new): "
                               (file-name-nondirectory (directory-file-name root)))
                       (mapcar #'car cands) nil nil)))
         (buf (and choice (cdr (assoc choice cands)))))
    (if (buffer-live-p buf)
        (rsr/agent-sessions--show-terminal buf)
      (rsr/agent-sessions--create-terminal
       root (plist-get (rsr/agent-session--repo-info root) :worktree)))))

;;;###autoload
(defun rsr/agent-session-rename-to-title ()
  "Rename the current vterm buffer to its agent session title.
The title captured from the terminal (`rsr/agent-session-title') is offered
as the editable default so it can be tweaked before confirming."
  (interactive)
  (let* ((initial (or rsr/agent-session-title (buffer-name)))
         (new (string-trim (read-string "Rename buffer to: " initial))))
    (unless (string-empty-p new)
      (rename-buffer new t)
      (message "Renamed to %s" new))))

(defun rsr/agent-session--spawn (worktree-path agent-type session-id commands
                                              &optional branched-from initial-prompt)
  "Open a terminal in WORKTREE-PATH and run COMMANDS's template for AGENT-TYPE.
COMMANDS is an alist like `rsr/agent-session-resume-commands'; its template's
%s is filled with SESSION-ID.  When BRANCHED-FROM is non-nil (a cons
\(PARENT-SID . LABEL)), tag the new terminal so the session it starts records
that it was branched from that parent.  When INITIAL-PROMPT is non-nil, append
it as a shell-quoted argument to the launch command.  Returns the new terminal
buffer."
  (let* ((agent (if (symbolp agent-type) agent-type (intern agent-type)))
         (template (alist-get agent commands))
         (default-directory (file-name-as-directory worktree-path)))
    (unless template
      (error "No command configured for agent type `%s'" agent))
    (unless (file-directory-p default-directory)
      (error "Worktree no longer exists: %s" worktree-path))
    (let ((buf (rsr/agent-sessions--create-terminal
                default-directory
                (plist-get (rsr/agent-session--repo-info default-directory) :worktree))))
      (when (and branched-from (buffer-live-p buf))
        (with-current-buffer buf
          (setq-local rsr/agent-session--branched-from branched-from)))
      (rsr/agent-sessions--terminal-send
       buf (concat (format template session-id)
                   (if initial-prompt
                       (concat " " (shell-quote-argument initial-prompt))
                     "")))
      buf)))

(defun rsr/agent-sessions--main-checkout-for (&optional session-id repo)
  "Return (:main DIR :title TITLE) for SESSION-ID or REPO.
Resolves REPO (or the recorded repo / workspace home for SESSION-ID)
through `rsr/agent-sessions--checkout' so a linked worktree resolves to its
main checkout, and returns :main only if that directory still exists."
  (let* ((row (and session-id
                   (ignore-errors
                     (car (sqlite-select
                           (rsr/agent-sessions--db)
                           "SELECT repo, title FROM sessions
                             WHERE agent_sid = ? ORDER BY id DESC LIMIT 1"
                           (list session-id))))))
         (ws-home (and session-id
                       (fboundp 'rsr/agent-workspace--member)
                       (when-let* ((member (rsr/agent-workspace--member session-id))
                                   (ws (rsr/agent-workspace--get
                                        (plist-get member :workspace-id))))
                         (plist-get ws :home))))
         (main (seq-some
                (lambda (dir)
                  (when (and dir (file-directory-p dir))
                    (when-let* ((m (nth 3 (rsr/agent-sessions--checkout dir)))
                                ((file-directory-p m)))
                      m)))
                (list repo (car row) ws-home))))
    (list :main main :title (cadr row))))

(defun rsr/agent-sessions--resolve-resume-dir (worktree-path &optional session-id repo title return-reason)
  "Resolve the directory for resuming a session in WORKTREE-PATH.
When WORKTREE-PATH exists, return it.  Otherwise look up the main checkout
for SESSION-ID / REPO and ask once with `y-or-n-p' to resume there, naming
TITLE when non-nil: return the main checkout on yes, or nil on no or when
no main checkout exists (emitting a message in the latter case).

When RETURN-REASON is non-nil, emit no message and return (DIR . nil) on
success or (nil . REASON) on failure."
  (let* ((exists (and worktree-path (file-directory-p worktree-path)))
         (found (unless exists
                  (rsr/agent-sessions--main-checkout-for session-id repo)))
         (main (plist-get found :main))
         (label (and found
                     (or (and title (not (string-empty-p title)) title)
                         (and (plist-get found :title)
                              (not (string-empty-p (plist-get found :title)))
                              (plist-get found :title))
                         session-id
                         "session")))
         (outcome
          (cond
           (exists (cons worktree-path nil))
           ((not main)
            (let ((msg (format "Worktree is gone and no main checkout found: %s"
                               worktree-path)))
              (unless return-reason (message "%s" msg))
              (cons nil msg)))
           ((y-or-n-p (format "%s is gone. Resume %s in %s?"
                              worktree-path label main))
            (cons main nil))
           (t
            (cons nil (format "worktree is gone: %s" worktree-path))))))
    (if return-reason outcome (car outcome))))

;;;###autoload
(defun rsr/agent-session-start (worktree-path agent-type session-id
                                             &optional initial-prompt)
  "Open a vterm in WORKTREE-PATH and resume AGENT-TYPE's SESSION-ID.
AGENT-TYPE is a symbol such as `claude' or `codex'.  This is the target of
the `elisp:' links produced by `org-store-link' on a session row.  When
INITIAL-PROMPT is non-nil, submit it as the resumed session's first prompt.
When WORKTREE-PATH no longer exists, offer to resume in the recorded
repository's main checkout instead."
  (when-let* ((dir (rsr/agent-sessions--resolve-resume-dir worktree-path session-id)))
    (let* ((rsr/agent-workspace--resume-key session-id)
           (buf (rsr/agent-session--spawn
                 dir agent-type session-id
                 rsr/agent-session-resume-commands nil initial-prompt)))
      (when (buffer-live-p buf)
        (with-current-buffer buf
          (setq-local rsr/agent-session--resuming-session-id session-id)))
      buf)))

(defun rsr/agent-sessions--buffer-for-agent-session (session-id)
  "Return the live buffer running the agent session SESSION-ID, or nil.
Prefer an identity confirmed by an agent hook in `rsr/agent-sessions'.  During
startup, before Codex's first hook, also recognize the resume identity recorded
on its terminal buffer in `rsr/agent-session--resuming-session-id'.  A keel
pane whose terminal went with the owner never counts."
  (catch 'found
    (maphash
     (lambda (_id session)
       (when (equal (plist-get session :agent-session-id) session-id)
         (let ((buf (plist-get session :buffer)))
           (when (and (buffer-live-p buf) (not (rsr/agent-keel-gone-pane-p buf)))
             (throw 'found buf)))))
     rsr/agent-sessions)
    (maphash
     (lambda (_id buf)
       (when (and (buffer-live-p buf)
                  (not (rsr/agent-keel-gone-pane-p buf))
                  (equal (buffer-local-value
                          'rsr/agent-session--resuming-session-id buf)
                         session-id))
         (throw 'found buf)))
     rsr/agent-session-id->buffer)
    nil))

;;;###autoload
(defun rsr/agent-session-open (worktree-path agent-type session-id)
  "Jump to the running AGENT-TYPE session SESSION-ID, or resume it if not open.
If a live terminal is already running SESSION-ID (matched by the agent's own
session id), switch to it; otherwise open a new terminal in WORKTREE-PATH and
resume it via `rsr/agent-session-start'.  This is the target of the
`agent-session' `elisp:' links produced by `org-store-link'."
  (let ((buf (rsr/agent-sessions--buffer-for-agent-session session-id)))
    (if (buffer-live-p buf)
        (rsr/agent-sessions--show-terminal buf)
      (rsr/agent-session-start worktree-path agent-type session-id))))

(defun rsr/agent-sessions--store-link-for (session)
  "Store an Org link for SESSION via `org-link-store-props'.
An agent gets an `agent-session:' resume link; a shell, which has no agent
session id, an `agent-terminal:' link to its durable key (a keel terminal's
owner id, which survives a restart).  Return non-nil on success, nil when
SESSION lacks the info to build a link."
  (when session
    (let* ((path (or (plist-get session :worktree-path)
                     (let ((buf (plist-get session :buffer)))
                       (and (buffer-live-p buf)
                            (buffer-local-value 'default-directory buf)))))
           (agent (plist-get session :agent-type))
           (sid (plist-get session :agent-session-id))
           (link (rsr/agent-attachments--session-target session))
           (branch (and path sid
                        (ignore-errors
                          (let ((default-directory path))
                            (magit-get-current-branch)))))
           (title (rsr/agent-sessions--session-title session)))
      (when link
        (org-link-store-props
         :type (if sid "agent-session" "agent-terminal")
         :link link
         :description (cond ((not sid) (format "shell %s" (or title (buffer-name (plist-get session :buffer)))))
                            (branch (format "%s %s %s" branch agent (or title sid)))
                            (t (format "%s %s" agent (or title sid)))))
        t))))

(defun rsr/agent-sessions--parse-session-link (link)
  "Return (AGENT SESSION-ID WORKTREE) parsed from LINK, or nil.
LINK may include the `agent-session:' prefix or only its Org handler payload."
  (let ((payload (if (string-prefix-p "agent-session:" link)
                     (substring link (length "agent-session:"))
                   link)))
    (when (string-match "\\`\\([^:]+\\)::\\([^:]+\\)::\\(.*\\)\\'" payload)
      (list (match-string 1 payload)
            (match-string 2 payload)
            (match-string 3 payload)))))

(defun rsr/agent-sessions--org-follow-link (link &optional _arg)
  "Follow an `agent-session:' LINK, jumping to or resuming the session.
LINK is AGENT::SESSION-ID::WORKTREE-PATH, as produced by the `:store'
handler.  Using a dedicated link type (rather than an `elisp:' link) avoids
the confirmation prompt Org shows before running arbitrary elisp."
  (pcase (rsr/agent-sessions--parse-session-link link)
    (`(,agent ,session-id ,worktree)
     (rsr/agent-session-open worktree agent session-id))
    (_ (error "Malformed agent-session link: %s" link))))

(defun rsr/agent-sessions--org-follow-terminal-link (key &optional _arg)
  "Follow an `agent-terminal:' link: show the shell whose durable KEY it names.
KEY is a terminal id, or \"keel:ID\" for a keel terminal (its owner's id).
Signal a user error when no live terminal has it."
  (let ((buf (rsr/agent-attachments--terminal-buffer key)))
    (unless buf (user-error "That terminal is gone"))
    (rsr/agent-sessions--show-terminal buf nil t)))

(defun rsr/agent-sessions--register-org-links ()
  "Register the `agent-session' and `agent-terminal' Org link types.
Storing a link in a terminal or on a dashboard row is the `agent-session'
type's; both types follow to the session or the shell."
  (org-link-set-parameters "agent-session"
                           :follow #'rsr/agent-sessions--org-follow-link
                           :store #'rsr/agent-sessions--org-store-link)
  (org-link-set-parameters "agent-terminal"
                           :follow #'rsr/agent-sessions--org-follow-terminal-link))

(defun rsr/agent-sessions--org-store-link (&optional _interactive)
  "Store a link for the dashboard row at point, or for the session around point.
A session row (or a terminal buffer) stores an `agent-session:' resume link for an agent and an
`agent-terminal:' link for a shell."
  (cond
   (t
    (let ((terminal (current-buffer)))
      (rsr/agent-sessions--store-link-for
       (cond ((derived-mode-p 'rsr/agent-sessions-mode)
              (rsr/agent-sessions--session-at-point))
             ((buffer-local-value 'rsr/agent-session-id terminal)
              (rsr/agent-sessions--session-for-id
               (buffer-local-value 'rsr/agent-session-id terminal)))))))))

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

(defun rsr/agent-sessions--working-view-group (item &optional icon)
  "Return ITEM's workspace/folder heading, with a folder ICON when supplied."
  (let ((workspace (plist-get (plist-get item :workspace) :name)))
    (if-let ((folder (plist-get item :folder)))
        (concat workspace " › " icon folder)
      workspace)))

(defun rsr/agent-sessions--working-view-agent-kind (session)
  "Return SESSION's provider, `agent' if unknown, or nil for a shell."
  (or (unless (plist-get session :synthetic-terminal) (plist-get session :agent-type))
      (and (plist-get session :agent-session-id) 'agent)))

(defun rsr/agent-sessions--working-view-choice (item)
  "Give ITEM a visible title plus searchable workspace, folder and type text."
  (let ((agent (rsr/agent-sessions--working-view-agent-kind
                (plist-get (plist-get item :entry) :session))))
    (cons (concat (rsr/agent-sessions--working-view-title item)
                  (propertize (format "  %s  %s" (rsr/agent-sessions--working-view-group item)
                                      (or agent "terminal"))
                              'invisible t))
          item)))

(defun rsr/agent-sessions--working-view-narrow-p (key item)
  "Whether ITEM remains when narrowing to KEY."
  (let ((folder (plist-get item :folder))
        (agent (rsr/agent-sessions--working-view-agent-kind
                (plist-get (plist-get item :entry) :session))))
    (pcase key
      (?w (not folder))
      (?f folder)
      (?s agent)
      (?t (not agent)))))

(defun rsr/agent-sessions--working-view-affix (candidate item on-screen &optional legacy)
  "Affix CANDIDATE for ITEM, marking its buffer if in ON-SCREEN.
With LEGACY, keep the kill picker's status and folder annotations."
  (let* ((entry (plist-get item :entry))
         (session (plist-get entry :session))
         (status (plist-get session :status))
         (buf (plist-get session :buffer))
         (current-p (and (buffer-live-p buf) (memq buf on-screen)))
         (folder (plist-get item :folder))
         (agent-type (if legacy (plist-get session :agent-type)
                       (rsr/agent-sessions--working-view-agent-kind session)))
         (unread (plist-get item :unread))
         (status-face (cond ((and legacy (eq status 'needs-attention)) 'warning)
                            ((and legacy (eq status 'error)) 'error)
                            (t (rsr/agent-sessions--status-face status))))
         (markers (rsr/agent-sessions--workspace-markers
                   (list :current current-p
                         :attention (rsr/agent-sessions--attention-p status)
                         :unread unread)
                   'face))
         (row-face (unless legacy
                     (let ((face (rsr/agent-sessions--face-for status)))
                       (if (eq face 'default)
                           (and current-p 'rsr/agent-session-on-screen)
                         face))))
         (prefix (propertize (concat (rsr/agent-sessions--status-glyph status) " ")
                             'face status-face))
         (suffix (concat
                  (when (and legacy folder)
                    (propertize (concat "  " folder) 'face 'shadow))
                  (when agent-type
                    (propertize (concat "  " (format "%s" agent-type))
                                'face 'rsr/agent-session-agent))
                  (when (eq status 'not-running)
                    (propertize "  stopped" 'face 'shadow))
                  (when (car markers)
                    (propertize (concat "  " (car markers))
                                'face 'rsr/agent-session-on-screen-glyph))
                  (cdr markers))))
    (unless legacy
      (let ((icon (rsr/agent-sessions--icon (or agent-type 'terminal) nil 'face)))
        (setq prefix (concat prefix
                             (if (string-empty-p icon)
                                 (concat (upcase (truncate-string-to-width
                                                  (format "%s" (or agent-type "T")) 1)) " ")
                               (string-pad icon 2))))))
    (when row-face
      (setq candidate (rsr/agent-sessions--dress candidate row-face 'face)
            prefix (rsr/agent-sessions--dress prefix row-face 'face)
            suffix (rsr/agent-sessions--dress suffix row-face 'face)))
    ;; Leave a gutter for Vertico's selection face even on highlighted rows.
    (list candidate (if legacy prefix (concat " " prefix)) suffix)))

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
         (choices (mapcar #'rsr/agent-sessions--working-view-choice items))
         (folder-icon (rsr/agent-sessions--icon 'folder nil 'face))
         ;; With basic completion, match inside every label even if one of
         ;; them starts with the query. Keep configured styles like Orderless.
         (completion-styles (if (eq (car completion-styles) 'basic)
                                (cons 'substring completion-styles)
                              (append completion-styles '(substring))))
         (picked
          (rsr/agent-sessions--pick
           "Working view › " choices 'agent-working-view
           :ignore-case t
           :group (lambda (item) (rsr/agent-sessions--working-view-group item folder-icon))
           :affix (lambda (candidate item)
                    (rsr/agent-sessions--working-view-affix candidate item on-screen))
           :narrow (list :keys '((?w . "Workspaces") (?f . "Folders")
                                (?s . "Agents") (?t . "Terminals"))
                         :predicate #'rsr/agent-sessions--working-view-narrow-p)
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

(defun rsr/agent-sessions--kill-target-title (session buf)
  "Return a human-readable title for SESSION and its terminal BUF."
  (let ((raw (rsr/agent-sessions--row-title
              (or (rsr/agent-sessions--session-title session)
                  (plist-get session :worktree)
                  (and (buffer-live-p buf) (buffer-name buf))
                  (plist-get session :agent-session-id)
                  "session"))))
    (if (string-empty-p raw) "session" raw)))

(defun rsr/agent-sessions--pick-live-session (prompt)
  "Pick a live agent or terminal session across all workspaces with PROMPT."
  (let* ((items (rsr/agent-sessions--picker-entries nil t))
         (on-screen (rsr/agent-sessions--on-screen-buffers))
         (choices (mapcar (lambda (item)
                            (cons (rsr/agent-sessions--working-view-title item) item))
                          items)))
    (if (not choices)
        (progn (message "No live agents.") nil)
      (when-let* ((picked (rsr/agent-sessions--pick
                           prompt choices 'agent-live-session
                           :ignore-case t
                           :group (lambda (item)
                                    (plist-get (plist-get item :workspace) :name))
                           :affix (lambda (candidate item)
                                    (rsr/agent-sessions--working-view-affix
                                     candidate item on-screen t))
                           :preview (cons 'on-demand
                                          #'rsr/agent-sessions--working-view-preview))))
        (plist-get (plist-get picked :entry) :session)))))

;;;###autoload
(defun rsr/agent-sessions-kill-agent ()
  "Kill the current agent, the dashboard row at point, or a picked live agent.
Confirms once, then ends the terminal through `rsr/agent-sessions-end-terminal'."
  (interactive)
  (let* ((cur (current-buffer))
         (session
          (cond
           ((when-let* ((id (buffer-local-value 'rsr/agent-session-id cur))
                        (found (rsr/agent-sessions--session-for-id id))
                        ((buffer-live-p (plist-get found :buffer))))
              found))
           ((derived-mode-p 'rsr/agent-sessions-mode)
            (or (rsr/agent-sessions--session-at-point)
                (rsr/agent-sessions--pick-live-session "Kill agent › ")))
           (t
            (rsr/agent-sessions--pick-live-session "Kill agent › "))))
         (buf (and session (plist-get session :buffer))))
    (when (buffer-live-p buf)
      (let ((title (rsr/agent-sessions--kill-target-title session buf)))
        (when (y-or-n-p (format "Kill %s? " title))
          (when-let* ((reason (rsr/agent-sessions-end-terminal buf)))
            (message "Cannot kill %s: %s" title reason)))))))

(provide 'agent-sessions-commands)

;;; agent-sessions-commands.el ends here
