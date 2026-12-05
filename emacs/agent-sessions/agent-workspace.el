;;; agent-workspace.el --- Persistent workspaces and their members -*- lexical-binding: t; -*-

;;; Code:

(require 'cl-lib)
(require 'agent-sessions-db)
(require 'agent-sessions-store)

(defconst rsr/agent-workspace--folders-table "folders_v4"
  "Workspace-scoped folders, staged beside the old `folders' until migration.")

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
        (sqlite-execute db (format "DELETE FROM %s WHERE workspace_id = ?" table) (list id))))))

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
                  (list key workspace-id folder-id (rsr/agent-sessions--now))))

(defun rsr/agent-workspace--member-remove (key)
  "Remove the membership row for session KEY."
  (sqlite-execute (rsr/agent-sessions--db) "DELETE FROM members WHERE key = ?" (list key)))

(defun rsr/agent-workspace--member-rekey (old new)
  "Move the OLD member to NEW, keeping NEW's placement if already known."
  (unless (equal old new)
    (let ((db (rsr/agent-sessions--db)))
      (with-sqlite-transaction db
        (sqlite-execute db "UPDATE OR IGNORE members SET key = ? WHERE key = ?" (list new old))
        (sqlite-execute db "DELETE FROM members WHERE key = ?" (list old))))))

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
  "Return the most durable membership key for SESSION, or nil if unidentifiable."
  ;; Until the migration updates legacy note keys, a shell's owner id must
  ;; still take precedence over the transient terminal id for membership.
  (or (plist-get session :agent-session-id)
      (let ((buf (plist-get session :buffer)))
        (when-let ((owner (and (buffer-live-p buf)
                               (boundp 'rsr/agent-keel--id)
                               (buffer-local-value 'rsr/agent-keel--id buf))))
          (concat "keel:" owner)))
      (cadar (rsr/agent-sessions--session-note-keys session))))

(provide 'agent-workspace)
;;; agent-workspace.el ends here
