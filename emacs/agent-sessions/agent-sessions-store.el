;;; agent-sessions-store.el --- Notes, manual order, folders and workflow states for agent-sessions

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'agent-sessions-base)
(require 'agent-sessions-wiring)
(require 'agent-sessions-db)
(require 'agent-sessions-terminals)

(defun rsr/agent-sessions--sessions-scope (repo-key worktree-key)
  (list "sessions" repo-key worktree-key))

(defun rsr/agent-sessions--folders-scope (repo-key)
  (list "folders" repo-key))

(defun rsr/agent-sessions--folder-sessions-scope (repo-key folder-id)
  (list "folder-sessions" repo-key (format "%s" (or folder-id "none"))))

(defun rsr/agent-sessions--folder-key (folder)
  (format "%s" (or (plist-get folder :id) "none")))

(defun rsr/agent-sessions--order-scope-row (scope)
  "Return (KIND SCOPE-REPO SCOPE-WORKTREE) for SCOPE, for use as query values.
Absent scope components become the empty string, never NULL — see the
`order_entries' schema for why."
  (list (car scope) (or (nth 1 scope) "") (or (nth 2 scope) "")))

(defun rsr/agent-sessions--order-table ()
  "Return the manual-order table, loading it from the database once.
An empty table just means the user hasn't reordered anything."
  (or rsr/agent-sessions--order
      (setq rsr/agent-sessions--order
            (let ((table (make-hash-table :test 'equal)))
              (pcase-dolist (`(,kind ,repo ,wt ,member)
                             (sqlite-select
                              (rsr/agent-sessions--db)
                              "SELECT kind, scope_repo, scope_worktree, member
                                 FROM order_entries ORDER BY position"))
                (let ((scope (cond ((string-empty-p repo) (list kind))
                                   ((string-empty-p wt) (list kind repo))
                                   (t (list kind repo wt)))))
                  (puthash scope
                           (append (gethash scope table) (list member))
                           table)))
              table))))

(defun rsr/agent-sessions--order-write-group (scope old new)
  "Persist NEW as SCOPE's member order, writing only the rows that moved.
`M-n' / `M-p' transpose one item with its neighbour, and
`rsr/agent-sessions--merge-order' turns that into a NEW list differing from OLD
in exactly two slots — so this normally issues exactly two UPDATEs no matter
how large the group is, and touches no other group at all.

A member NEW has but OLD doesn't is one being placed for the first time (it
had been keeping the automatic order), and is inserted at its new slot; one
OLD has but NEW doesn't is gone and is deleted."
  (let ((row (rsr/agent-sessions--order-scope-row scope))
        (db (rsr/agent-sessions--db))
        (i 0))
    (with-sqlite-transaction db
      (dolist (member new)
        (unless (eql (seq-position old member) i)
          (sqlite-execute
           db "INSERT INTO order_entries
                 (kind, scope_repo, scope_worktree, member, position)
               VALUES (?, ?, ?, ?, ?)
               ON CONFLICT(kind, scope_repo, scope_worktree, member)
               DO UPDATE SET position = excluded.position"
           (append row (list member i))))
        (setq i (1+ i)))
      (dolist (member old)
        (unless (member member new)
          (sqlite-execute
           db "DELETE FROM order_entries
                WHERE kind = ? AND scope_repo = ? AND scope_worktree = ?
                  AND member = ?"
           (append row (list member))))))))

(defun rsr/agent-sessions--order-delete-group (scope)
  "Forget SCOPE's manual order entirely."
  (sqlite-execute (rsr/agent-sessions--db)
                  "DELETE FROM order_entries
                    WHERE kind = ? AND scope_repo = ? AND scope_worktree = ?"
                  (rsr/agent-sessions--order-scope-row scope)))

(defun rsr/agent-sessions--order-delete-all ()
  "Forget every group's manual order."
  (sqlite-execute (rsr/agent-sessions--db) "DELETE FROM order_entries"))

(defun rsr/agent-sessions--apply-manual-order (scope key-fn items)
  "Return ITEMS reordered to match the manual order recorded for SCOPE.
KEY-FN maps an item to its manual-order key.  Items with no recorded key keep
their incoming (automatic) order and follow the ones that have, so a session
or worktree that appears after a reorder lands at the end of its group rather
than displacing anything the user placed deliberately."
  (let ((order (gethash scope (rsr/agent-sessions--order-table))))
    (if (null order)
        items
      (let (ranked rest)
        (dolist (item items)
          (let ((pos (seq-position order (funcall key-fn item))))
            (if pos (push (cons pos item) ranked) (push item rest))))
        (append (mapcar #'cdr (sort (nreverse ranked)
                                    (lambda (a b) (< (car a) (car b)))))
                (nreverse rest))))))

(defun rsr/agent-sessions--notes-table ()
  "Return the notes table, loading it from the database once."
  (or rsr/agent-sessions--notes
      (setq rsr/agent-sessions--notes
            (let ((table (make-hash-table :test 'equal)))
              (pcase-dolist (`(,kind ,key ,note)
                             (sqlite-select (rsr/agent-sessions--db)
                                            "SELECT kind, key, note FROM notes"))
                (puthash (list kind key) note table))
              table))))

(defun rsr/agent-sessions--repo-note-key (repo)
  "Note key for REPO, a plist with :root/:name (a repo section's value)."
  (list "repo" (rsr/agent-sessions--repo-key repo)))

(defun rsr/agent-sessions--session-note-keys (session)
  "Note keys to try for SESSION, most durable identity first.
An agent session is keyed by the agent's own session id, so renaming its
terminal buffer keeps the note; a plain terminal has no such id and falls back
to its terminal id, or its buffer name when it has neither.  Not the buffer
name first: every child of one skill reuses a name like `implement-plan-keel',
so a name key collects every such child's brief under each later one.  Both
keys are consulted when reading, so a note written on a bare terminal is still
found once `claude'/`codex' starts in it and the session gains an id — at which
point `rsr/agent-sessions--adopt-agent-id' moves it to the id key."
  (let* ((sid (plist-get session :agent-session-id))
         (buf (plist-get session :buffer))
         (tid (and (buffer-live-p buf)
                   (buffer-local-value 'rsr/agent-session-id buf)))
         (name (rsr/agent-sessions--session-buffer-name session)))
    (delq nil (list (and sid (list "session" sid))
                    (cond (tid (list "session" tid))
                          ((not (string-empty-p name)) (list "session" name)))))))

(defun rsr/agent-sessions--load-folders ()
  "Load folder choices once; subsequent dashboard renders use memory only."
  ;; Reloading this module does not reset `defvar' values in a running Emacs.
  ;; A pre-migration cache has folders without :repo and ids that no longer
  ;; match SQLite after the global-to-repo migration.
  (when (and rsr/agent-sessions--folders-loaded-p
             (or (not (eql rsr/agent-sessions--folders-cache-version
                           rsr/agent-sessions--schema-version))
                 (seq-some (lambda (folder) (not (plist-member folder :repo)))
                           rsr/agent-sessions--folders)))
    (setq rsr/agent-sessions--folders-loaded-p nil))
  (unless rsr/agent-sessions--folders-loaded-p
    (let ((db (rsr/agent-sessions--db))
          (assignments (make-hash-table :test 'equal)))
      (setq rsr/agent-sessions--folders
            (mapcar (lambda (row) (list :id (car row) :repo (cadr row)
                                        :name (nth 2 row)))
                    (sqlite-select db "SELECT id, repo, name FROM folders ORDER BY name COLLATE NOCASE")))
      (pcase-dolist (`(,sid ,folder-id)
                     (sqlite-select db "SELECT agent_sid, folder_id FROM session_folders"))
        (puthash sid folder-id assignments))
      (setq rsr/agent-sessions--folder-assignments assignments
            rsr/agent-sessions--folders-loaded-p t
            rsr/agent-sessions--folders-cache-version
            rsr/agent-sessions--schema-version))))

(defun rsr/agent-sessions--folder (id)
  "Return the saved folder with ID, or nil."
  (rsr/agent-sessions--load-folders)
  (seq-find (lambda (folder) (equal id (plist-get folder :id)))
            rsr/agent-sessions--folders))

(defun rsr/agent-sessions--session-repo (session)
  "Return the canonical repo root for SESSION, or nil outside a repo."
  (rsr/agent-sessions--canonical-path
   (or (plist-get session :repo-root)
       (plist-get session :worktree-path)
       (let ((buf (plist-get session :buffer)))
         (and (buffer-live-p buf)
              (buffer-local-value 'default-directory buf))))))

(defun rsr/agent-sessions--folders-for-repo (repo)
  "Return folders belonging to canonical REPO."
  (rsr/agent-sessions--load-folders)
  (seq-filter (lambda (folder) (equal repo (plist-get folder :repo)))
              rsr/agent-sessions--folders))

(defun rsr/agent-sessions--folder-session-id (session)
  "Return SESSION's durable id, including an in-progress resume."
  (or (plist-get session :agent-session-id)
      (let ((buf (plist-get session :buffer)))
        (and (buffer-live-p buf)
             (buffer-local-value 'rsr/agent-session--resuming-session-id buf)))))

(defun rsr/agent-sessions--folder-for-session (session)
  "Return the folder id assigned to SESSION, if any."
  (rsr/agent-sessions--load-folders)
  (let* ((buf (plist-get session :buffer))
         (sid (rsr/agent-sessions--folder-session-id session))
         (saved (and sid (gethash sid rsr/agent-sessions--folder-assignments))))
    (or (and (equal (plist-get (rsr/agent-sessions--folder saved) :repo)
                    (rsr/agent-sessions--session-repo session))
             saved)
        (and (buffer-live-p buf)
             (equal (plist-get (rsr/agent-sessions--folder
                                (buffer-local-value 'rsr/agent-session--folder-id buf))
                               :repo)
                    (rsr/agent-sessions--session-repo session))
             (buffer-local-value 'rsr/agent-session--folder-id buf)))))

(defun rsr/agent-sessions--folder-set (session folder-id)
  "Assign SESSION to FOLDER-ID, or clear its assignment when nil."
  (rsr/agent-sessions--load-folders)
  (when (and folder-id
             (not (equal (plist-get (rsr/agent-sessions--folder folder-id) :repo)
                         (rsr/agent-sessions--session-repo session))))
    (user-error "Folder does not belong to this repo"))
  (let ((sid (rsr/agent-sessions--folder-session-id session))
        (buf (plist-get session :buffer)))
    (when sid
      (if folder-id
          (progn
            (sqlite-execute
             (rsr/agent-sessions--db)
             "INSERT INTO session_folders (agent_sid, folder_id) VALUES (?, ?)
                ON CONFLICT(agent_sid) DO UPDATE SET folder_id = excluded.folder_id"
             (list sid folder-id))
            (puthash sid folder-id rsr/agent-sessions--folder-assignments))
        (sqlite-execute (rsr/agent-sessions--db)
                        "DELETE FROM session_folders WHERE agent_sid = ?" (list sid))
        (remhash sid rsr/agent-sessions--folder-assignments)))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (setq-local rsr/agent-session--folder-id folder-id)))))

(defun rsr/agent-sessions--folder-hydrate (buf agent-sid)
  "Carry BUF's folder choice to AGENT-SID, or restore its saved folder."
  (when (and agent-sid (buffer-live-p buf))
    (rsr/agent-sessions--load-folders)
    (let* ((session (gethash (buffer-local-value 'rsr/agent-session-id buf)
                             rsr/agent-sessions))
           (repo (and session (rsr/agent-sessions--session-repo session)))
           (saved (gethash agent-sid rsr/agent-sessions--folder-assignments))
           (local (buffer-local-value 'rsr/agent-session--folder-id buf))
           (folder (rsr/agent-sessions--folder saved)))
      (cond
       ((and saved (equal (plist-get folder :repo) repo))
        (with-current-buffer buf
          (setq-local rsr/agent-session--folder-id saved)))
       ;; A legacy global assignment without a matching log row has no repo
       ;; until its agent appears.  Claim it for this repo at that point.
       ((and folder repo (equal (plist-get folder :repo) ""))
        (let ((target
               (or (seq-find (lambda (item)
                               (string-equal-ignore-case
                                (plist-get item :name) (plist-get folder :name)))
                             (rsr/agent-sessions--folders-for-repo repo))
                   (rsr/agent-sessions--folder-create
                    (plist-get folder :name) repo))))
          (rsr/agent-sessions--folder-set
           (append (list :buffer buf :agent-session-id agent-sid)
                   (list :repo-root repo))
           (plist-get target :id))))
       ((and local session
             (equal (plist-get (rsr/agent-sessions--folder local) :repo) repo))
        (rsr/agent-sessions--folder-set
         (append (list :buffer buf :agent-session-id agent-sid)
                 (list :repo-root repo))
         local))))))

(defun rsr/agent-sessions--folder-inherit (buf branched-from repo)
  "Put BUF in the folder of the session BRANCHED-FROM names, within REPO.
BRANCHED-FROM is the (PARENT-SID . LABEL) a fork records.  Only the
terminal's own choice is set, and only when it has none, so
`rsr/agent-sessions--folder-hydrate' persists it under the child's id.  Called
once, on a terminal's first hook, so a child the user later moves out of the
folder is not put back."
  (when (and (buffer-live-p buf) (car branched-from)
             (not (buffer-local-value 'rsr/agent-session--folder-id buf)))
    (rsr/agent-sessions--load-folders)
    (let ((parent-folder (gethash (car branched-from)
                                  rsr/agent-sessions--folder-assignments)))
      (when (and parent-folder
                 (equal (plist-get (rsr/agent-sessions--folder parent-folder)
                                   :repo)
                        repo))
        (with-current-buffer buf
          (setq-local rsr/agent-session--folder-id parent-folder))))))

(defun rsr/agent-sessions--folder-create (name repo)
  "Create or find a folder named NAME in canonical REPO."
  (rsr/agent-sessions--load-folders)
  (setq name (string-trim name))
  (when (or (string-empty-p name)
            (string-equal-ignore-case name "No folder"))
    (user-error "Choose a different folder name"))
  (unless repo (user-error "Select a repo to create a folder"))
  (let ((db (rsr/agent-sessions--db)))
    ;; SQLite is authoritative if another Emacs has created this folder since
    ;; we loaded our cache.  Return its existing id in that case.
    (sqlite-execute db "INSERT INTO folders (repo, name) VALUES (?, ?)
                        ON CONFLICT(repo, name) DO NOTHING"
                    (list repo name))
    (pcase-let* ((`(,id ,saved-name)
                  (car (sqlite-select db
                       "SELECT id, name FROM folders
                         WHERE repo = ? AND name = ? COLLATE NOCASE"
                       (list repo name))))
                 (folder (or (rsr/agent-sessions--folder id)
                             (list :id id :repo repo :name saved-name))))
      (plist-put folder :name saved-name)
      (unless (member folder rsr/agent-sessions--folders)
        (push folder rsr/agent-sessions--folders))
      folder)))

(defun rsr/agent-sessions--folder-rename (folder name)
  "Rename FOLDER to NAME."
  (setq name (string-trim name))
  (when (or (string-empty-p name)
            (string-equal-ignore-case name "No folder"))
    (user-error "Choose a different folder name"))
  (when (seq-find (lambda (other)
                    (and (not (equal (plist-get other :id) (plist-get folder :id)))
                         (equal (plist-get other :repo) (plist-get folder :repo))
                         (string-equal-ignore-case name (plist-get other :name))))
                  rsr/agent-sessions--folders)
    (user-error "Folder already exists: %s" name))
  (sqlite-execute (rsr/agent-sessions--db)
                  "UPDATE folders SET name = ? WHERE id = ?"
                  (list name (plist-get folder :id)))
  (plist-put folder :name name))

(defun rsr/agent-sessions--folder-delete (folder)
  "Delete FOLDER and move its sessions to No folder."
  (let ((id (plist-get folder :id))
        (db (rsr/agent-sessions--db)))
    (with-sqlite-transaction db
      (sqlite-execute db "DELETE FROM session_folders WHERE folder_id = ?" (list id))
      (sqlite-execute db "DELETE FROM folders WHERE id = ?" (list id))
      ;; The id can be reused, so a new folder must not inherit these.
      (sqlite-execute db "DELETE FROM shared_links WHERE owner_kind = 'folder' AND owner_key = ?"
                      (list (number-to-string id))))
    (let (removed)
      (maphash (lambda (sid folder-id)
                 (when (equal folder-id id) (push sid removed)))
               rsr/agent-sessions--folder-assignments)
      (dolist (sid removed)
        (remhash sid rsr/agent-sessions--folder-assignments)))
    (setq rsr/agent-sessions--folders (delq folder rsr/agent-sessions--folders))
    (dolist (buf (buffer-list))
      (when (equal (buffer-local-value 'rsr/agent-session--folder-id buf) id)
        (with-current-buffer buf
          (setq-local rsr/agent-session--folder-id nil))))))

(defun rsr/agent-sessions--note-find (keys)
  "Return (KEY . NOTE) for the first of KEYS carrying a note, or nil."
  (let ((table (rsr/agent-sessions--notes-table)))
    (seq-some (lambda (key)
                (let ((note (gethash key table)))
                  (and (stringp note) (not (string-empty-p note))
                       (cons key note))))
              keys)))

(defun rsr/agent-sessions--note-set (keys note)
  "Store NOTE under the first of KEYS and save; an empty NOTE removes it.
Notes under the remaining (less durable) KEYS are dropped, so a session that
gains an agent session id ends up with its note under that id alone rather than
one note per identity it has had."
  (let ((table (rsr/agent-sessions--notes-table))
        (db (rsr/agent-sessions--db)))
    (with-sqlite-transaction db
      (dolist (key (cdr keys))
        (remhash key table)
        (sqlite-execute db "DELETE FROM notes WHERE kind = ? AND key = ?" key))
      (if (and note (not (string-empty-p note)))
          (progn
            (puthash (car keys) note table)
            (sqlite-execute db "INSERT INTO notes VALUES (?, ?, ?, ?)
                                ON CONFLICT(kind, key) DO UPDATE
                                  SET note = excluded.note,
                                      updated_at = excluded.updated_at"
                            (append (car keys)
                                    (list note (rsr/agent-sessions--now)))))
        (remhash (car keys) table)
        (sqlite-execute db "DELETE FROM notes WHERE kind = ? AND key = ?"
                        (car keys))))))

(defface rsr/agent-session-state-todo '((t :inherit org-todo))
  "Face for the TODO state, borrowed from Org so it matches the agenda.")

(defface rsr/agent-session-state-done '((t :inherit org-done))
  "Face for the DONE state, borrowed from Org so it matches the agenda.")

(defface rsr/agent-session-state-review '((t :inherit bold :foreground "#7aa2f7"))
  "Face for the REVIEW state: waiting on someone else to look.")

(defface rsr/agent-session-state-plan-review
  '((t :inherit rsr/agent-session-state-review))
  "Face for the PLAN-REVIEW state: the plan is waiting on the user.")

(defface rsr/agent-session-state-impl-review
  '((t :inherit rsr/agent-session-state-review))
  "Face for the IMPL-REVIEW state: the implementation is waiting on the user.")

(defface rsr/agent-session-state-pr-open '((t :inherit bold :foreground "#73daca"))
  "Face for the PR-OPEN state: the PR is up and waiting on the user.")

;; The states in which the agent holds the work are plain; bold is kept for the
;; ones where the next move is the user's, so it reads as a call to act.
(defface rsr/agent-session-state-planning '((t :foreground "#7dcfff"))
  "Face for the PLANNING state.")

(defface rsr/agent-session-state-implementing '((t :foreground "#9ece6a"))
  "Face for the IMPLEMENTING state.")

(defface rsr/agent-session-state-autofix '((t :foreground "#ff9e64"))
  "Face for the AUTOFIX state.")

(defface rsr/agent-session-state-blocked '((t :inherit bold :foreground "#f7768e"))
  "Face for the BLOCKED state: nothing moves until the user unblocks it.")

(defface rsr/agent-session-state-learn '((t :inherit bold :foreground "#bb9af7"))
  "Face for the LEARN state: finished, but there is something here to take away.")

(defun rsr/agent-sessions--state-face (state)
  "Face for STATE, or nil for one this package has no opinion about.
Looked up by name rather than by position in `rsr/agent-sessions-states' so a
reordered or extended list keeps its colours; a state added by the user simply
renders unstyled until they define `rsr/agent-session-state-<name>'."
  (let ((face (intern (format "rsr/agent-session-state-%s" (downcase state)))))
    (and (facep face) face)))

(defun rsr/agent-sessions--states-table ()
  "Return the workflow-state table, loading it from the database once."
  (or rsr/agent-sessions--states
      (setq rsr/agent-sessions--states
            (let ((table (make-hash-table :test 'equal)))
              (pcase-dolist (`(,kind ,key ,state)
                             (sqlite-select (rsr/agent-sessions--db)
                                            "SELECT kind, key, state FROM session_states"))
                (puthash (list kind key) state table))
              table))))

(defun rsr/agent-sessions--session-state (session)
  "The workflow state recorded for SESSION, or nil.
Every identity the session has held is consulted, like a note, so a state set
on a bare terminal is still shown once `claude'/`codex' starts in it."
  (let ((table (rsr/agent-sessions--states-table)))
    (seq-some (lambda (key) (gethash key table))
              (rsr/agent-sessions--session-note-keys session))))

(defun rsr/agent-sessions--state-set (keys state)
  "Record STATE under the first of KEYS; a nil or empty STATE clears it.
Collapses the less durable KEYS onto the first exactly as `rsr/agent-sessions--
note-set' does, so a session that gains an agent session id carries one state
under that id rather than one per identity it has had."
  (let ((table (rsr/agent-sessions--states-table))
        (db (rsr/agent-sessions--db)))
    (with-sqlite-transaction db
      (dolist (key (cdr keys))
        (remhash key table)
        (sqlite-execute db "DELETE FROM session_states WHERE kind = ? AND key = ?" key))
      (if (and state (not (string-empty-p state)))
          (progn
            (puthash (car keys) state table)
            (sqlite-execute db "INSERT INTO session_states VALUES (?, ?, ?, ?)
                                ON CONFLICT(kind, key) DO UPDATE
                                  SET state      = excluded.state,
                                      updated_at = excluded.updated_at"
                            (append (car keys)
                                    (list state (rsr/agent-sessions--now)))))
        (remhash (car keys) table)
        (sqlite-execute db "DELETE FROM session_states WHERE kind = ? AND key = ?"
                        (car keys))))))

(defun rsr/agent-sessions--next-state (state)
  "The state after STATE in `rsr/agent-sessions-states', wrapping through nil."
  (let ((states rsr/agent-sessions-states))
    (cond ((null state) (car states))
          ((member state states)
           ;; Off the end is nil rather than the first state: the cycle has to
           ;; pass through "no state" or there would be no way back to it.
           (nth (1+ (seq-position states state)) states))
          (t (car states)))))

;;;###autoload
(defun rsr/agent-sessions-share-state (session-id state &optional
                                                 agent-session-id)
  "Set the workflow state of the session in terminal SESSION-ID to STATE.
The `emacs-share state' entry point: an agent reports where it is, writing the
same per-session state `t' sets, so whichever of the two wrote last wins.
STATE must be one of `rsr/agent-sessions-states'; an empty STATE clears it.
SESSION-ID and AGENT-SESSION-ID resolve as in `rsr/agent-sessions-share-link'.
Returns a printable status string, since emacsclient's value is the agent's
only channel back."
  (let ((session (rsr/agent-sessions--session-for-share
                  session-id agent-session-id))
        (state (and state (not (string-empty-p state)) state)))
    (cond
     ((null session)
      (if (and agent-session-id (not (string-empty-p agent-session-id)))
          (format "No Emacs agent session registered for agent id %s"
                  agent-session-id)
        (format "No Emacs terminal registered for session id %s" session-id)))
     ((and state (not (member state rsr/agent-sessions-states)))
      (format "Unknown state `%s'; expected one of %s"
              state (string-join rsr/agent-sessions-states ", ")))
     (t
      (rsr/agent-sessions--state-set
       (rsr/agent-sessions--session-note-keys session) state)
      (rsr/agent-sessions--refresh-if-visible)
      (if state (format "State: %s" state) "State cleared")))))

(provide 'agent-sessions-store)

;;; agent-sessions-store.el ends here
