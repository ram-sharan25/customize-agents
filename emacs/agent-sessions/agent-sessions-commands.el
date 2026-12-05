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
(require 'agent-sessions-render)
(require 'agent-sessions-display)

(defun rsr/agent-sessions--note-target-at-point ()
  "Return (KEYS . LABEL) for the note-bearing thing at point, or nil.
Point may be on a repo heading, a worktree heading or a session row — or inside
a note already rendered under one of those, which resolves to its parent so `e'
re-edits the note point is sitting in."
  (let ((section (magit-current-section)))
    (when (and section (eq (oref section type) 'rsr/agent-session-note))
      (setq section (oref section parent)))
    (pcase (and section (oref section type))
      ('rsr/agent-session-repo
       (let ((value (oref section value)))
         (cons (list (rsr/agent-sessions--repo-note-key value))
               (or (plist-get value :name) "repo"))))
      ('rsr/agent-session-file
       (let ((path (oref section value)))
         (cons (list (rsr/agent-sessions--file-note-key path))
               (file-name-nondirectory (directory-file-name path)))))
      ('rsr/agent-session-link
       (when-let* ((row (rsr/agent-sessions--enclosing-section
                         'rsr/agent-session-row))
                   (session (rsr/agent-sessions--session-for-id
                             (oref row value)))
                   (link (seq-find
                          (lambda (candidate)
                            (equal (plist-get candidate :url)
                                   (oref section value)))
                          (rsr/agent-sessions--session-links session))))
         (cons (list (rsr/agent-sessions--link-note-key
                      (plist-get link :url)))
               (or (plist-get link :label) (plist-get link :url)))))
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
       (rsr/agent-sessions--refresh)
       (message (if (string-empty-p note)
                    "Note cleared for %s."
                  "Note saved for %s.")
                label)))
    (_ (message "Point is not on a repo, worktree, session, file, or link."))))

(defun rsr/agent-sessions-copy-attachment ()
  "Copy the shared file path, external URL or session link at point.
On a session row the value is its `agent-session:' link, the one
`org-store-link' would store, so it can be pasted into another terminal."
  (interactive)
  (let ((value (or (when-let ((link (rsr/agent-sessions--link-at-point)))
                     (plist-get (nth 2 link) :url))
                   (nth 1 (rsr/agent-sessions--file-at-point))
                   (let ((org-store-link-plist nil))
                     (and (rsr/agent-sessions--store-link-for
                           (rsr/agent-sessions--session-at-point))
                          (plist-get org-store-link-plist :link))))))
    (if value
        (progn
          (kill-new value)
          (message "Copied %s" value))
      (message "No shared file, link or session at point."))))

(defun rsr/agent-sessions-kill ()
  "Kill the session at point, or detach its shared file or link.
Detaching drops only the dashboard pointer; files on disk and external targets
are untouched."
  (interactive)
  (pcase (rsr/agent-sessions--link-at-point)
    (`(,session ,url ,link)
     (let ((ident (rsr/agent-sessions--neighbour-ident
                   (rsr/agent-sessions--enclosing-section
                    'rsr/agent-session-link))))
       (if (rsr/agent-sessions--detach-link session url)
           (progn
             (rsr/agent-sessions--refresh)
             (rsr/agent-sessions--goto-ident ident)
             (message "Detached %s link."
                      (or (plist-get link :label) (plist-get link :url))))
         (message "Not attached to this session."))))
    (_
     (pcase (rsr/agent-sessions--file-at-point)
       (`(,session ,path ,_file)
        ;; Resolve the neighbour *before* detaching, while the row is still on
        ;; screen to have neighbours at all.
        (let ((ident (rsr/agent-sessions--neighbour-ident
                      (rsr/agent-sessions--enclosing-section
                       'rsr/agent-session-file))))
          (if (rsr/agent-sessions--detach-file session path)
              (progn
                (rsr/agent-sessions--refresh)
                (rsr/agent-sessions--goto-ident ident)
                (message "Detached %s (the file on disk is untouched)."
                         (file-name-nondirectory (directory-file-name path))))
            (message "Not attached to this session."))))
       (_ (rsr/agent-sessions--kill-session))))))

(defun rsr/agent-sessions--kill-session ()
  "Kill the session at point and move to a neighboring session row.
A not-running row is forgotten: its record ends and its row goes."
  (let* ((section (magit-current-section))
         (lost (and section (eq (oref section type) 'rsr/agent-session-row)
                    (rsr/agent-keel-lost-p (oref section value))))
         (session (rsr/agent-sessions--session-at-point))
         (buf (and session (plist-get session :buffer)))
         (nearby-id (and (or lost (buffer-live-p buf))
                         (rsr/agent-sessions--nearby-session-id))))
    (cond
     (lost
      (rsr/agent-keel-forget-lost lost)
      (rsr/agent-sessions--refresh)
      (when nearby-id
        (rsr/agent-sessions--goto-session-id nearby-id)))
     ((not (buffer-live-p buf))
      (message "No session at point."))
     (t
      (when (kill-buffer buf)
        ;; The terminal's kill-buffer hook refreshes the dashboard once, but
        ;; the deleted section cannot be restored and that refresh lands at
        ;; point-min.  Re-render defensively (for terminals without the hook),
        ;; then select the adjacent surviving row by its stable session id.
        (rsr/agent-sessions--refresh)
        (when nearby-id
          (rsr/agent-sessions--goto-session-id nearby-id)))))))

(defun rsr/agent-sessions-mark-unread (&optional unmark)
  "Mark the session at point as unread — i.e. needing attention.
Gives the row the same highlight, `●' marker, sort priority and `N'/`P'
reachability a hook-reported needs-attention has, for sessions you want to
come back to yourself.  With a prefix argument (UNMARK), clear the mark.
The mark also clears on its own once you focus the session's buffer.

On a shared-file or external-link row this toggles the unopened highlight
instead.  After marking an unread file read, move to the next file in the
same session if there is one.  UNMARK always clears."
  (interactive "P")
  (pcase (rsr/agent-sessions--link-at-point)
    (`(,_session ,_kind ,link)
     (let ((visited (or (and unmark t) (null (plist-get link :visited-at))))
           (url (plist-get link :url)))
       (rsr/agent-sessions--set-link-visited
        (lambda (candidate) (equal (plist-get candidate :url) url)) visited)
       (rsr/agent-sessions--refresh)
       (message (if visited "Marked as read." "Marked as unread."))))
    (_
     (pcase (rsr/agent-sessions--file-at-point)
       (`(,_session ,path ,file)
        (let ((visited (or (and unmark t)
                           (null (plist-get file :visited-at))))
              (next-ident (rsr/agent-sessions--next-file-ident-at-point)))
          (let ((changed (rsr/agent-sessions--set-visited
                          (lambda (f) (equal (plist-get f :path) path))
                          visited)))
            (rsr/agent-sessions--refresh)
            (when (and changed visited next-ident)
              (rsr/agent-sessions--goto-ident next-ident)))
          (message (if visited "Marked as read." "Marked as unread."))))
       (_ (rsr/agent-sessions--mark-session-unread unmark))))))

(defun rsr/agent-sessions--mark-session-unread (unmark)
  "Set or clear the unread mark on the session row at point."
  (let* ((session (rsr/agent-sessions--session-at-point))
         (buf (and session (plist-get session :buffer))))
    (if (not (buffer-live-p buf))
        (message "No session at point.")
      (with-current-buffer buf
        (setq-local rsr/agent-session--marked-unread (not unmark)))
      (rsr/agent-sessions--refresh)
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
     (t (rsr/agent-session--spawn
         path agent sid rsr/agent-session-branch-commands
         (cons sid (rsr/agent-sessions--session-short-label session)))))))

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
            (rsr/agent-sessions--refresh)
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
      (rsr/agent-sessions--refresh)
      (message "Detached from %s." (cdr parent))))))

(defun rsr/agent-sessions-submission-diff-or-detach-parent ()
  "Diff submitted file versions at point, or detach a session's fork parent.
This keeps `D' contextual: file rows use the submitted-version history, while
the existing session-row action remains available on every other row."
  (interactive)
  (if (rsr/agent-sessions--file-at-point)
      (rsr/agent-sessions-show-file-submission-diff)
    (rsr/agent-sessions-detach-parent)))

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
        (rsr/agent-sessions--refresh)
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
        (rsr/agent-sessions--refresh)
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

(defun rsr/agent-sessions--read-folder (repo prompt)
  "Read one of REPO's folders with PROMPT; return it, or nil for \"No folder\".
A name matching no folder creates one in REPO.  Each folder is annotated with
its live session count, `empty' for none, as the dashboard hides those."
  (let* ((folders (rsr/agent-sessions--folders-for-repo repo))
         (completion-extra-properties
          (list :annotation-function
                (rsr/agent-sessions--folder-annotation
                 (rsr/agent-sessions--folder-occupancy folders))))
         (choice (completing-read
                  prompt
                  (append (mapcar (lambda (item) (plist-get item :name)) folders)
                          '("No folder")))))
    (cond ((string-equal-ignore-case choice "No folder") nil)
          ((string-empty-p (string-trim choice))
           (user-error "Enter a folder name"))
          (t (or (seq-find (lambda (item)
                             (string-equal-ignore-case choice (plist-get item :name)))
                           folders)
                 (rsr/agent-sessions--folder-create
                  choice (rsr/agent-workspace--for-home repo)))))))

(defun rsr/agent-sessions-folder-list-delete ()
  "Leave the folder list to delete the folder highlighted in it."
  (interactive)
  (throw 'rsr/agent-sessions--folder-list
         (cons 'delete (if (fboundp 'vertico--candidate)
                           (vertico--candidate)
                         (minibuffer-contents)))))

(defun rsr/agent-sessions--folder-list-read (repo-name folders)
  "Show REPO-NAME's FOLDERS with a new-folder entry first; return the choice.
The value is (select . NAME) for RET and (delete . NAME) for \\<rsr/agent-sessions-folder-list-map>\\[rsr/agent-sessions-folder-list-delete].
Folders no live session is in are dimmed, since the dashboard hides them."
  (let* ((occupancy (rsr/agent-sessions--folder-occupancy folders))
         (candidates
          (cons rsr/agent-sessions--new-folder-candidate
                (mapcar (lambda (cell)
                          (if (zerop (cdr cell))
                              (propertize (car cell) 'face 'shadow)
                            (car cell)))
                        occupancy)))
         (completion-extra-properties
          (list :annotation-function
                (rsr/agent-sessions--folder-annotation occupancy)
                :display-sort-function #'identity
                :cycle-sort-function #'identity)))
    (catch 'rsr/agent-sessions--folder-list
      (minibuffer-with-setup-hook
          (lambda ()
            (use-local-map (make-composed-keymap rsr/agent-sessions-folder-list-map
                                                 (current-local-map))))
        (cons 'select
              (completing-read
               (format "Folders of %s (%s delete): " repo-name
                       (substitute-command-keys
                        "\\<rsr/agent-sessions-folder-list-map>\\[rsr/agent-sessions-folder-list-delete]"))
               candidates nil t))))))

(defun rsr/agent-sessions--folder-list (repo repo-name)
  "Manage REPO's folders from one list: create one, or rename and delete them.
The list shows every folder, the empty ones dimmed; deleting returns to it so
several can be cleaned up in a row.  Return non-nil when anything changed."
  (let (changed done)
    (while (not done)
      (let* ((folders (sort (copy-sequence (rsr/agent-sessions--folders-for-repo repo))
                            (lambda (a b)
                              (string-lessp (plist-get a :name)
                                            (plist-get b :name)))))
             (choice (rsr/agent-sessions--folder-list-read repo-name folders))
             (name (substring-no-properties (or (cdr choice) "")))
             (folder (seq-find (lambda (item)
                                 (string-equal-ignore-case name (plist-get item :name)))
                               folders)))
        (cond
         ((equal name rsr/agent-sessions--new-folder-candidate)
          (if (eq (car choice) 'delete)
              (message "Highlight a folder to delete")
            (rsr/agent-sessions--folder-create (read-string "New folder name: ")
                                               (rsr/agent-workspace--for-home repo))
            (setq changed t done t)))
         ((null folder)
          (when (eq (car choice) 'select) (setq done t)))
         ((eq (car choice) 'delete)
          (when (rsr/agent-sessions--folder-confirm-delete folder)
            (setq changed t)
            (unless (rsr/agent-sessions--folders-for-repo repo) (setq done t))))
         (t
          (pcase (completing-read (format "%s: " (plist-get folder :name))
                                  '("Rename folder" "Delete folder") nil t)
            ("Rename folder"
             (rsr/agent-sessions--folder-rename
              folder (read-string "Folder name: " (plist-get folder :name)))
             (setq changed t done t))
            ("Delete folder"
             (when (rsr/agent-sessions--folder-confirm-delete folder)
               (setq changed t)
               (unless (rsr/agent-sessions--folders-for-repo repo)
                 (setq done t)))))))))
    changed))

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

(defun rsr/agent-sessions-folder-action ()
  "Move the session at point, manage a folder heading, or list a repo's folders.
On a repo heading the list has every folder, the empty ones the dashboard
hides dimmed, with a new-folder entry first; see
`rsr/agent-sessions--folder-list'."
  (interactive)
  (rsr/agent-sessions--load-folders)
  (let* ((row (rsr/agent-sessions--enclosing-section 'rsr/agent-session-row))
         (session (and row (rsr/agent-sessions--session-for-id
                            (oref row value))))
         (section (magit-current-section))
         (repo-section (rsr/agent-sessions--enclosing-section
                        'rsr/agent-session-repo))
         (repo (and repo-section
                    (rsr/agent-sessions--repo-key (oref repo-section value))))
         (folder (and section
                      (eq (oref section type) 'rsr/agent-session-folder)
                      (rsr/agent-sessions--folder (oref section value)))))
    (cond
     (session
      (let* ((row-id (oref row value))
             (nearby (save-excursion
                       (goto-char (oref row start))
                       (rsr/agent-sessions--nearby-session-id)))
             (destination (rsr/agent-sessions--read-folder
                           (rsr/agent-sessions--session-repo session)
                           "Move session to folder: ")))
        (rsr/agent-sessions--folder-set session (plist-get destination :id))
        (rsr/agent-sessions--refresh)
        (or (and nearby (rsr/agent-sessions--goto-session-id nearby))
            (rsr/agent-sessions--goto-session-id row-id))))
     (folder
      (pcase (completing-read
              (format "%s: " (plist-get folder :name))
              '("Rename folder" "Delete folder") nil t)
        ("Rename folder"
         (rsr/agent-sessions--folder-rename
          folder (read-string "Folder name: " (plist-get folder :name)))
         (rsr/agent-sessions--refresh))
        ("Delete folder"
         (when (rsr/agent-sessions--folder-confirm-delete folder)
           (rsr/agent-sessions--refresh)))))
     (t
      (unless repo (user-error "Select a repo to manage its folders"))
      (when (rsr/agent-sessions--folder-list
             repo (plist-get (oref repo-section value) :name))
        (rsr/agent-sessions--refresh))))))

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
        (rsr/agent-workspace--register-terminal buf)))
    buf))

(defun rsr/agent-sessions--goto-terminal-row (buf)
  "Move the dashboard's point to the row for terminal BUF, if it has one.
Creating a terminal re-renders the dashboard, and that render restores point
to the section it was on — the worktree or repo heading `+' was pressed on —
so a row that did not exist before it has to be sought out afterwards.  The
window points are set explicitly because the dashboard is no longer the
selected buffer by then (the new terminal is), and an unselected window
displays its own point, not the buffer's."
  (when-let* ((id (and (buffer-live-p buf)
                       (buffer-local-value 'rsr/agent-session-id buf)))
              (dashboard (get-buffer rsr/agent-sessions-buffer-name)))
    (with-current-buffer dashboard
      (when (rsr/agent-sessions--goto-session-id id)
        (dolist (win (get-buffer-window-list dashboard nil t))
          (set-window-point win (point)))))))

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
created is what `k', `t', `e' and `n'/`p' act from.  On a repo heading,
choose among that repo's worktrees; on a folder heading, the worktree its
sessions share, or a choice when they span several.  With a prefix argument
ASK, always choose.  Where it lands comes from point; see
`rsr/agent-sessions--new-terminal-at-point'."
  (interactive "P")
  (when-let ((buf (rsr/agent-sessions--new-terminal-at-point ask)))
    (rsr/agent-sessions--goto-terminal-row buf)))

(defun rsr/agent-sessions--new-terminal-at-point (&optional ask)
  "Open a terminal for the dashboard section at point; return it, or nil.
The terminal joins the folder of the row or folder heading at point;
on a repo heading it asks which folder.  The worktree is the row's; on a
folder heading, the one its sessions share, asked for only when they span
several or ASK is non-nil; on a repo heading, asked for when it has several."
  (let* ((placement (rsr/agent-workspace--landing-interactive))
         (row (rsr/agent-sessions--enclosing-section 'rsr/agent-session-row))
         (ctx (rsr/agent-sessions--context-at-point))
         (folder-section (rsr/agent-sessions--enclosing-section
                          'rsr/agent-session-folder))
         (repo-section (rsr/agent-sessions--enclosing-section
                        'rsr/agent-session-repo))
         (repo (and repo-section (oref repo-section value)))
         (repo-root (plist-get repo :root))
         (workspace (and placement (rsr/agent-workspace--get (plist-get placement :workspace-id))))
         (worktrees (and (not row) (or repo-root (plist-get workspace :home))
                         (rsr/agent-sessions--all-worktrees
                          (or repo-root (plist-get workspace :home)))))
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
      (let* (;; The old repository heading still offers its folder picker.
             ;; Workspace headings use their own unfiled level directly.
             (folder (and repo-root (not row) (not folder-section)
                          (rsr/agent-sessions--read-folder repo-root "Folder for the new agent: ")))
             (rsr/agent-workspace--landing-override
              (if (plist-get folder :id)
                  (list :workspace-id (plist-get folder :workspace-id) :folder-id (plist-get folder :id))
                placement))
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

;;;###autoload
(defun rsr/agent-session-start (worktree-path agent-type session-id
                                             &optional initial-prompt)
  "Open a vterm in WORKTREE-PATH and resume AGENT-TYPE's SESSION-ID.
AGENT-TYPE is a symbol such as `claude' or `codex'.  This is the target of
the `elisp:' links produced by `org-store-link' on a session row.  When
INITIAL-PROMPT is non-nil, submit it as the resumed session's first prompt."
  (let* ((rsr/agent-workspace--resume-key session-id)
         (buf (rsr/agent-session--spawn
               worktree-path agent-type session-id
               rsr/agent-session-resume-commands nil initial-prompt)))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (setq-local rsr/agent-session--resuming-session-id session-id)))
    buf))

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
  "Store an `elisp:' resume link for SESSION via `org-link-store-props'.
Return non-nil on success, nil when SESSION lacks the info to build a link."
  (when session
    (let* ((path (or (plist-get session :worktree-path)
                     (let ((buf (plist-get session :buffer)))
                       (and (buffer-live-p buf)
                            (buffer-local-value 'default-directory buf)))))
           (agent (plist-get session :agent-type))
           (sid (plist-get session :agent-session-id))
           (branch (and path
                        (ignore-errors
                          (let ((default-directory path))
                            (magit-get-current-branch)))))
           (title (rsr/agent-sessions--session-title session)))
      (when (and path sid)
        (org-link-store-props
         :type "agent-session"
         :link (format "agent-session:%s::%s::%s"
                       agent sid (file-name-as-directory path))
         :description (if branch
                          (format "%s %s %s" branch agent (or title sid))
                        (format "%s %s" agent (or title sid))))
        t))))

(defun rsr/agent-sessions--store-file-link (path)
  "Store an Org `file:' link to PATH, described by its bare file name.
Return non-nil on success.  A shared-file row is a pointer to a file, so the
useful link is the ordinary one any other buffer would produce — not something
that goes through this package.  The description is the file name alone,
extension included: the row already sits under the session that shared it, and
the path it came from is rarely what the surrounding prose wants to read."
  (when (and path (not (string-empty-p path)))
    (org-link-store-props
     :type "file"
     :link (concat "file:" (abbreviate-file-name path))
     :description (file-name-nondirectory (directory-file-name path)))
    t))

(defun rsr/agent-sessions--store-external-link (link)
  "Store shared external LINK as an ordinary HTTP(S) Org link."
  (let ((url (plist-get link :url)))
    (when (and url (not (string-empty-p url)))
      (org-link-store-props
       :type (if (string-prefix-p "https://" url) "https" "http")
       :link url
       :description (or (plist-get link :label) url))
      t)))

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

(defun rsr/agent-sessions--org-store-link (&optional _interactive)
  "Store a link for the dashboard row at point, or for the session around point.
A shared file or external URL stores its ordinary link; a session row (or a
terminal buffer with a live session) stores an `agent-session:' resume link."
  (cond
   ((and (derived-mode-p 'rsr/agent-sessions-mode)
         (rsr/agent-sessions--link-at-point))
    (rsr/agent-sessions--store-external-link
     (nth 2 (rsr/agent-sessions--link-at-point))))
   ((and (derived-mode-p 'rsr/agent-sessions-mode)
         (rsr/agent-sessions--file-at-point))
    ;; Attachments are nested inside a session row, so resolve them first.
    (rsr/agent-sessions--store-file-link
     (nth 1 (rsr/agent-sessions--file-at-point))))
   (t
    (let ((terminal (current-buffer)))
      (rsr/agent-sessions--store-link-for
       (cond ((derived-mode-p 'rsr/agent-sessions-mode)
              (rsr/agent-sessions--session-at-point))
             ((buffer-local-value 'rsr/agent-session-id terminal)
              (gethash (buffer-local-value 'rsr/agent-session-id terminal)
                       rsr/agent-sessions))))))))

(provide 'agent-sessions-commands)

;;; agent-sessions-commands.el ends here
