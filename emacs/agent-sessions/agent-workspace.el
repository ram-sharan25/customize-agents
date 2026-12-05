;;; agent-workspace.el --- Persistent workspaces and their members -*- lexical-binding: t; -*-

;;; Code:

(require 'cl-lib)
(require 'agent-sessions-db)
(require 'agent-sessions-store)
(require 'agent-sessions-keel-layout)

(defconst rsr/agent-workspace--folders-table "folders"
  "The table of folders, each in one workspace (schema 4).")

(defconst rsr/agent-workspace--columns "id, name, home, created_at, used_at, ended_at")

(defun rsr/agent-workspace--row (row)
  "Turn a SQL workspace ROW into a workspace plist, or nil."
  (when row
    (pcase-let ((`(,id ,name ,home ,created ,used ,ended) row))
      (list :id id :name name :home home :created-at created :used-at used
            :ended-at ended))))

(defun rsr/agent-workspace--create (name &optional home)
  "Create a live workspace NAME with optional repository HOME, returning its id."
  (let ((db (rsr/agent-sessions--db))
        (home (rsr/agent-sessions--canonical-path home))
        (now (rsr/agent-sessions--now)))
    (when (zerop (sqlite-execute
                  db "INSERT INTO workspaces (name, home, created_at, used_at, used_seq)
                      VALUES (?, ?, ?, ?, (SELECT COALESCE(MAX(used_seq), 0) + 1 FROM workspaces))
                      ON CONFLICT(name) WHERE ended_at IS NULL DO NOTHING"
                  (list name home now now)))
      (user-error "Workspace name in use: %s" name))
    (caar (sqlite-select db "SELECT last_insert_rowid()"))))

(defun rsr/agent-workspace--get (id)
  "Return the workspace with integer ID, live or ended, or nil."
  (rsr/agent-workspace--row
   (car (sqlite-select (rsr/agent-sessions--db)
                       (concat "SELECT " rsr/agent-workspace--columns " FROM workspaces WHERE id = ?")
                       (list id)))))

(defun rsr/agent-workspace--live ()
  "Return live workspaces, most recently used first."
  (mapcar #'rsr/agent-workspace--row
          (sqlite-select (rsr/agent-sessions--db)
                         (concat "SELECT " rsr/agent-workspace--columns " FROM workspaces
                                   WHERE ended_at IS NULL ORDER BY used_seq DESC, id DESC"))))

(defun rsr/agent-workspace--by-name (name)
  "Return the live workspace named NAME, or nil."
  (rsr/agent-workspace--row
   (car (sqlite-select (rsr/agent-sessions--db)
                       (concat "SELECT " rsr/agent-workspace--columns " FROM workspaces
                                 WHERE name = ? AND ended_at IS NULL")
                       (list name)))))

(defun rsr/agent-workspace--by-home (home)
  "Return the most recently used live workspace with repository HOME, or nil."
  (when home
    (rsr/agent-workspace--row
     (car (sqlite-select (rsr/agent-sessions--db)
                         (concat "SELECT " rsr/agent-workspace--columns " FROM workspaces
                                   WHERE home = ? AND ended_at IS NULL
                                   ORDER BY used_seq DESC, id DESC LIMIT 1")
                         (list (rsr/agent-sessions--canonical-path home)))))))

(defun rsr/agent-workspace--rename (id name)
  "Rename live workspace ID to NAME, refusing names already in use."
  (let ((db (rsr/agent-sessions--db)))
    (if (> (sqlite-execute db "UPDATE OR IGNORE workspaces SET name = ?
                                WHERE id = ? AND ended_at IS NULL"
                           (list name id)) 0)
        t
      (if (rsr/agent-workspace--by-name name)
          (user-error "Workspace name in use: %s" name)
        (user-error "No live workspace: %s" id)))))

(defun rsr/agent-workspace--touch (id)
  "Record workspace ID as the most recently used workspace."
  (sqlite-execute (rsr/agent-sessions--db)
                  "UPDATE workspaces SET used_at = ?,
                     used_seq = (SELECT COALESCE(MAX(used_seq), 0) + 1 FROM workspaces)
                   WHERE id = ? AND ended_at IS NULL"
                  (list (rsr/agent-sessions--now) id)))

(defun rsr/agent-workspace--end (id)
  "End workspace ID, retaining its folders and attachments as history."
  (let ((db (rsr/agent-sessions--db)))
    (with-sqlite-transaction db
      (sqlite-execute db "UPDATE workspaces SET ended_at = ? WHERE id = ? AND ended_at IS NULL"
                      (list (rsr/agent-sessions--now) id))
      (dolist (table '("working_view" "screens" "members"))
        (sqlite-execute db (format "DELETE FROM %s WHERE workspace_id = ?" table) (list id))))
    ;; Its folders and members leave the dashboard's cache with it.
    (rsr/agent-sessions--folders-invalidate)))

(defun rsr/agent-workspace--member-row (row)
  "Turn a SQL member ROW into a member plist, or nil."
  (when row
    (pcase-let ((`(,key ,workspace-id ,folder-id) row))
      (list :key key :workspace-id workspace-id :folder-id folder-id))))

(defun rsr/agent-workspace--member (key)
  "Return the membership of session KEY, or nil."
  (rsr/agent-workspace--member-row
   (car (sqlite-select (rsr/agent-sessions--db)
                       "SELECT key, workspace_id, folder_id FROM members WHERE key = ?"
                       (list key)))))

(defun rsr/agent-workspace--member-set (key workspace-id &optional folder-id)
  "Place session KEY in WORKSPACE-ID and optionally FOLDER-ID."
  (sqlite-execute (rsr/agent-sessions--db)
                  "INSERT INTO members (key, workspace_id, folder_id, added_at) VALUES (?, ?, ?, ?)
                   ON CONFLICT(key) DO UPDATE SET workspace_id = excluded.workspace_id,
                                                 folder_id = excluded.folder_id"
                  (list key workspace-id folder-id (rsr/agent-sessions--now)))
  ;; The dashboard reads who is in which folder from memory, written through.
  (when (hash-table-p rsr/agent-sessions--folder-assignments)
    (puthash key folder-id rsr/agent-sessions--folder-assignments)))

(defun rsr/agent-workspace--member-remove (key)
  "Remove the membership row for session KEY."
  (sqlite-execute (rsr/agent-sessions--db) "DELETE FROM members WHERE key = ?" (list key))
  (when (hash-table-p rsr/agent-sessions--folder-assignments)
    (remhash key rsr/agent-sessions--folder-assignments)))

(defun rsr/agent-workspace--member-rekey (old new)
  "Move the OLD member to NEW, keeping NEW's placement if already known."
  (unless (equal old new)
    (let ((db (rsr/agent-sessions--db)))
      (with-sqlite-transaction db
        (sqlite-execute db "UPDATE OR IGNORE members SET key = ? WHERE key = ?" (list new old))
        (sqlite-execute db "DELETE FROM members WHERE key = ?" (list old))))
    (rsr/agent-sessions--folders-invalidate)))

(defun rsr/agent-workspace--members (workspace-id)
  "Return the membership rows of WORKSPACE-ID."
  (mapcar #'rsr/agent-workspace--member-row
          (sqlite-select (rsr/agent-sessions--db)
                         "SELECT key, workspace_id, folder_id FROM members
                           WHERE workspace_id = ? ORDER BY rowid"
                         (list workspace-id))))

(defun rsr/agent-workspace--member-count (workspace-id)
  "Return the number of membership rows in WORKSPACE-ID."
  (caar (sqlite-select (rsr/agent-sessions--db)
                       "SELECT COUNT(*) FROM members WHERE workspace_id = ?"
                       (list workspace-id))))

(defun rsr/agent-workspace--working-view ()
  "Return the integer ids in the working view."
  (mapcar #'car (sqlite-select (rsr/agent-sessions--db)
                               "SELECT workspace_id FROM working_view ORDER BY workspace_id")))

(defun rsr/agent-workspace--working-view-set (id in-p)
  "Include workspace ID in the working view if IN-P, otherwise remove it."
  (sqlite-execute (rsr/agent-sessions--db)
                  (if in-p "INSERT OR IGNORE INTO working_view VALUES (?)"
                    "DELETE FROM working_view WHERE workspace_id = ?")
                  (list id)))

(defun rsr/agent-workspace--screen (id)
  "Read the saved screen of workspace ID, or nil."
  (when-let ((state (caar (sqlite-select (rsr/agent-sessions--db)
                                        "SELECT state FROM screens WHERE workspace_id = ?"
                                        (list id)))))
    (car (read-from-string state))))

(defun rsr/agent-workspace--screen-save (id state)
  "Save screen STATE for workspace ID."
  (let ((print-level nil) (print-length nil))
    (sqlite-execute (rsr/agent-sessions--db)
                    "INSERT INTO screens (workspace_id, state, saved_at) VALUES (?, ?, ?)
                     ON CONFLICT(workspace_id) DO UPDATE SET state = excluded.state,
                                                            saved_at = excluded.saved_at"
                    (list id (prin1-to-string state) (rsr/agent-sessions--now)))))

(defvar rsr/agent-workspace-current nil
  "The current workspace's integer id, or nil when none is current.")
(defvar rsr/agent-workspace--state-now nil)
(defvar rsr/agent-workspace--state-before nil)
(defvar rsr/agent-workspace--state-frame nil)
(defvar rsr/agent-workspace--state-workspace nil)
(defvar rsr/agent-workspace--screen-timer nil)
(defvar rsr/agent-workspace--restoring nil)

(defun rsr/agent-workspace--screen-capture (&optional frame)
  "Capture FRAME's writable screen, naming file buffers by path and panes by id."
  (rsr/agent-keel--state-rename
   (rsr/agent-keel--state-get (frame-root-window frame) t)
   (lambda (name)
     (if-let* (((not (string-prefix-p "keel:" name)))
               (file (buffer-file-name (get-buffer name))))
         (concat "file:" file)
       name))))

(defun rsr/agent-workspace--screen-restore (state &optional frame)
  "Restore STATE in FRAME, reopening existing files; skip missing buffers."
  (let ((rsr/agent-workspace--restoring t))
    (rsr/agent-keel--state-put
     (rsr/agent-keel--state-rename
      state
      (lambda (name)
        (if-let* (((string-prefix-p "file:" name))
                  (file (substring name 5))
                  ((file-exists-p file))
                  (buf (condition-case nil (find-file-noselect file) (file-error nil))))
            (buffer-name buf)
          name)))
     (frame-root-window frame))))

(defun rsr/agent-workspace--leave (id &optional frame)
  "Save the screen of FRAME for workspace ID before leaving it."
  (when id
    (rsr/agent-workspace--screen-save id (rsr/agent-workspace--screen-capture frame))))

(defun rsr/agent-workspace--arrive (id &optional frame)
  "Restore workspace ID's screen in FRAME, if saved, and seed tracking."
  (when-let ((state (and id (rsr/agent-workspace--screen id))))
    (rsr/agent-workspace--screen-restore state frame))
  (setq rsr/agent-workspace--state-before nil
        rsr/agent-workspace--state-workspace id
        rsr/agent-workspace--state-frame (or frame (selected-frame))
        rsr/agent-workspace--state-now (and id (rsr/agent-workspace--screen-capture frame))))

(defun rsr/agent-workspace--flush-screen ()
  "Persist the last tracked screen only if it still belongs to current."
  (when (and rsr/agent-workspace--state-now
             (not rsr/agent-workspace--restoring)
             (eql rsr/agent-workspace--state-workspace rsr/agent-workspace-current))
    (rsr/agent-workspace--screen-save rsr/agent-workspace-current rsr/agent-workspace--state-now)))

(defun rsr/agent-workspace--save-screen-soon ()
  "Clear the debounce timer and persist the most recent tracked screen."
  (setq rsr/agent-workspace--screen-timer nil)
  (rsr/agent-workspace--flush-screen))

(defun rsr/agent-workspace--track ()
  "Track the selected frame's last two screens for the current workspace."
  (when (and rsr/agent-workspace-current (not rsr/agent-workspace--restoring))
    (let ((frame (selected-frame)))
      (with-selected-frame frame
        (let ((state (rsr/agent-workspace--screen-capture frame)))
          (unless (and (equal state rsr/agent-workspace--state-now)
                       (eq frame rsr/agent-workspace--state-frame)
                       (eql rsr/agent-workspace-current rsr/agent-workspace--state-workspace))
            (setq rsr/agent-workspace--state-before rsr/agent-workspace--state-now
                  rsr/agent-workspace--state-now state
                  rsr/agent-workspace--state-frame frame
                  rsr/agent-workspace--state-workspace rsr/agent-workspace-current)
            (unless rsr/agent-workspace--screen-timer
              (setq rsr/agent-workspace--screen-timer
                    (run-at-time 1 nil #'rsr/agent-workspace--save-screen-soon)))))))))

(defun rsr/agent-workspace--before-jump ()
  "Save the current workspace's screen before a jump changes the windows."
  (unless rsr/agent-workspace--restoring
    (rsr/agent-workspace--track)
    (rsr/agent-workspace--flush-screen)))

(defun rsr/agent-workspace--current ()
  "Return the persisted current workspace id, or nil."
  (when-let ((id (rsr/agent-sessions--meta-get (rsr/agent-sessions--db) "current_workspace")))
    (string-to-number id)))

(defun rsr/agent-workspace--set-current (id-or-nil)
  "Persist ID-OR-NIL as the current workspace."
  (let ((db (rsr/agent-sessions--db)))
    (if id-or-nil
        (rsr/agent-sessions--meta-set db "current_workspace" id-or-nil)
      (sqlite-execute db "DELETE FROM meta WHERE key = 'current_workspace'"))))

(defun rsr/agent-workspace--history (name)
  "Return ended workspaces named NAME, most recently ended first."
  (mapcar #'rsr/agent-workspace--row
          (sqlite-select (rsr/agent-sessions--db)
                         (concat "SELECT " rsr/agent-workspace--columns " FROM workspaces
                                   WHERE name = ? AND ended_at IS NOT NULL
                                   ORDER BY CAST(ended_at AS INTEGER) DESC, id DESC")
                         (list name))))

(defun rsr/agent-workspace--history-clear (name)
  "Delete the history of NAME without affecting any live workspace."
  (let ((db (rsr/agent-sessions--db)))
    (with-sqlite-transaction db
      (dolist (table (list "attachments" rsr/agent-workspace--folders-table))
        (sqlite-execute db (format "DELETE FROM %s WHERE workspace_id IN
                                   (SELECT id FROM workspaces WHERE name = ? AND ended_at IS NOT NULL)"
                                  table)
                        (list name)))
      (sqlite-execute db "DELETE FROM workspaces WHERE name = ? AND ended_at IS NOT NULL" (list name)))))

(defun rsr/agent-workspace--session-key (session)
  "Return the most durable membership key for SESSION, or nil if unidentifiable.
The agent's session id (or the one it is resuming); else, for a keel
terminal, \"keel:\" and the owner's id, which outlives a restart; else the
terminal id or buffer name.  See `rsr/agent-sessions--member-keys'."
  (car (rsr/agent-sessions--member-keys session)))

;;;; Until sessions land by the workspace rules

;; The dashboard still groups by repository, and a session started now gets no
;; member row of its own.  So the first thing written for a session (a folder,
;; an attachment, a file sent to it) makes it a member of its repository's
;; workspace, made when there is none: the workspace the changeover would have
;; made for it.

(defun rsr/agent-workspace--for-home (home)
  "The id of the live workspace whose home is HOME, made when there is none.
A new one is named after the repository, as the changeover names one, and
is in the working view so its agents' alerts are not silenced."
  (let ((home (rsr/agent-sessions--canonical-path home)))
    (or (plist-get (rsr/agent-workspace--by-home home) :id)
        (let* ((base (rsr/agent-sessions--repo-name home))
               (name base)
               (n 1))
          (while (rsr/agent-workspace--by-name name)
            (setq name (if (= n 1)
                           (rsr/agent-sessions--workspace-name-variant base home)
                         (format "%s %d" (rsr/agent-sessions--workspace-name-variant base home) n)))
            (cl-incf n))
          (let ((id (rsr/agent-workspace--create name home)))
            (rsr/agent-workspace--working-view-set id t)
            id)))))

(defun rsr/agent-workspace--ensure-member (session)
  "SESSION's member row as a plist, made when it has none.
Rows under its older keys move to its durable key first.  A new member goes
to the workspace of its repository; a session with none, to the current
workspace, else to one at the home directory."
  (let ((keys (rsr/agent-sessions--member-keys session)))
    (unless keys (user-error "Session has no durable identity"))
    (dolist (old (cdr keys))
      (rsr/agent-sessions--rekey-session old (car keys)))
    (or (rsr/agent-workspace--member (car keys))
        (let* ((repo (rsr/agent-sessions--session-repo session))
               (current (rsr/agent-workspace--current))
               (workspace (cond (repo (rsr/agent-workspace--for-home repo))
                                ((and current
                                      (not (plist-get (rsr/agent-workspace--get current) :ended-at)))
                                 current)
                                (t (rsr/agent-workspace--for-home "~")))))
          (rsr/agent-workspace--member-set (car keys) workspace)
          (rsr/agent-workspace--member (car keys))))))

(provide 'agent-workspace)
;;; agent-workspace.el ends here
