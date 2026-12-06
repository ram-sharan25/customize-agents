;;; agent-workspace.el --- Persistent workspaces and their members -*- lexical-binding: t; -*-

;;; Code:

(require 'cl-lib)
(require 'magit-section)
(require 'agent-sessions-db)
(require 'agent-sessions-store)
(require 'agent-sessions-picker)
(require 'agent-sessions-keel-layout)

(declare-function rsr/agent-sessions--create-terminal "agent-sessions-commands")
(declare-function rsr/agent-sessions--session-for-id "agent-sessions-terminals")
(declare-function rsr/agent-sessions--workspace-picker-summaries "agent-sessions-render" (workspaces))
(declare-function rsr/agent-sessions--icon "agent-sessions-render" (kind &optional file))
(declare-function rsr/agent-keel--record "agent-sessions-keel")
(declare-function rsr/agent-attachments--owner "agent-attachments")
(declare-function rsr/agent-attachments--pass-up "agent-attachments")
(declare-function rsr/agent-attachments--move-with-session "agent-attachments")
(declare-function rsr/agent-attachments--changed "agent-attachments")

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
    (with-sqlite-transaction db (rsr/agent-workspace--end-in-db db id))
    (rsr/agent-sessions--folders-invalidate)))

(defun rsr/agent-workspace--end-in-db (db id)
  "End workspace ID within DB's transaction, preserving history."
  (sqlite-execute db "UPDATE workspaces SET ended_at = ? WHERE id = ? AND ended_at IS NULL"
                  (list (rsr/agent-sessions--now) id))
  (dolist (table '("working_view" "screens" "members"))
    (sqlite-execute db (format "DELETE FROM %s WHERE workspace_id = ?" table) (list id))))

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
    (puthash key folder-id rsr/agent-sessions--folder-assignments))
  (when (hash-table-p rsr/agent-sessions--workspace-assignments)
    (puthash key workspace-id rsr/agent-sessions--workspace-assignments)))

(defun rsr/agent-workspace--member-remove (key)
  "Remove the membership row for session KEY."
  (sqlite-execute (rsr/agent-sessions--db) "DELETE FROM members WHERE key = ?" (list key))
  (when (hash-table-p rsr/agent-sessions--folder-assignments)
    (remhash key rsr/agent-sessions--folder-assignments))
  (when (hash-table-p rsr/agent-sessions--workspace-assignments)
    (remhash key rsr/agent-sessions--workspace-assignments)))

(defun rsr/agent-workspace--member-rekey (old new)
  "Move the OLD member to NEW, keeping NEW's placement if already known.
When NEW already had a row, OLD's is dropped; a workspace that leaves
without a row ends then, as when its last row is removed."
  (unless (equal old new)
    (let* ((db (rsr/agent-sessions--db))
           (source (plist-get (rsr/agent-workspace--member old) :workspace-id))
           ended)
      (with-sqlite-transaction db
        (sqlite-execute db "UPDATE OR IGNORE members SET key = ? WHERE key = ?" (list new old))
        (sqlite-execute db "DELETE FROM members WHERE key = ?" (list old))
        (when (and source (zerop (rsr/agent-workspace--member-count source)))
          (rsr/agent-workspace--end-in-db db source)
          (setq ended t)))
      (rsr/agent-sessions--folders-invalidate)
      (when ended (rsr/agent-workspace--after-end source)))))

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

(defun rsr/agent-workspace--alerts-p (key)
  "Whether member KEY may alert the user; unknown terminals are not gated."
  (let ((id (plist-get (and key (rsr/agent-workspace--member key)) :workspace-id)))
    (or (null id) (and (memq id (rsr/agent-workspace--working-view)) t))))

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
(defvar rsr/agent-workspace--current-name nil
  "Cached name of the current workspace, so redisplay need not read SQLite.")
(defvar rsr/agent-workspace--landing-override nil
  "Dynamic placement of a new terminal, as a workspace/folder plist.")
(defvar rsr/agent-workspace--state-now nil)
(defvar rsr/agent-workspace--state-before nil)
(defvar rsr/agent-workspace--state-frame nil)
(defvar rsr/agent-workspace--state-workspace nil)
(defvar rsr/agent-workspace--screen-timer nil)
(defvar rsr/agent-workspace--restoring nil)
(defvar rsr/agent-workspace--startup-state nil
  "Nil before startup, `waiting' for restoration, or `done'.")
(defvar rsr/agent-workspace--arrival-selection nil
  "The selected window and buffer after an explicit switch or restore.
Deferred window hooks must not treat that selection as a direct landing.")
(defvar rsr/agent-workspace--resume-key nil
  "The agent identity that the terminal being opened will resume.")
(defvar rsr/agent-workspace--replacing nil
  "Non-nil when temporarily closing a terminal for relocation, not removal.")
(defvar rsr/agent-workspace--replace-key nil
  "Durable identity of a terminal this new buffer replaces.")

(defun rsr/agent-workspace--screen-capture (&optional frame)
  "Capture FRAME's writable screen, naming file buffers by path and panes by id."
  (rsr/agent-keel--state-rename
   (rsr/agent-keel--state-get (frame-root-window frame) t)
   (lambda (name)
     (if-let* (((not (string-prefix-p "keel:" name)))
               (file (buffer-file-name (get-buffer name))))
         (concat "file:" file)
       name))))

(defun rsr/agent-workspace--screen-restore (state &optional frame preview-file)
  "Restore STATE in FRAME, reopening existing files; skip missing buffers.
PREVIEW-FILE, when supplied, resolves file names to temporary preview buffers."
  (let ((rsr/agent-workspace--restoring t))
    (rsr/agent-keel--state-put
     (rsr/agent-keel--state-rename
      state
      (lambda (name)
        (if-let* (((string-prefix-p "file:" name))
                  (file (substring name 5))
                  (buf (if preview-file (funcall preview-file file)
                         (and (file-exists-p file)
                              (condition-case nil (find-file-noselect file) (file-error nil))))))
            (buffer-name buf)
          name)))
     (frame-root-window frame))))

(defun rsr/agent-workspace--leave (id &optional frame)
  "Save the screen of FRAME for workspace ID before leaving it."
  (when id
    (rsr/agent-workspace--screen-save id (rsr/agent-workspace--screen-capture frame))))

(defvar rsr/agent-workspace--unrestored nil
  "The capture of a frame left half-restored by a failed restore.
It is not the workspace's screen, so it is never saved as that.")

(defun rsr/agent-workspace--arrive (id &optional frame)
  "Restore workspace ID's screen in FRAME, if saved, and seed tracking.
A restore that fails is reported and leaves the stored screen as it was; the
frame as it stands is then ID's, but is saved only once it changes."
  (setq rsr/agent-workspace--unrestored nil)
  (let ((failed nil))
    (when-let ((state (and id (rsr/agent-workspace--screen id))))
      (condition-case err
          (rsr/agent-workspace--screen-restore state frame)
        (error (setq failed t)
               (display-warning 'agent-workspace
                                (format "Could not restore the workspace screen: %s"
                                        (error-message-string err))))))
    (rsr/agent-workspace--arrive-seed id frame)
    (when failed
      (setq rsr/agent-workspace--unrestored rsr/agent-workspace--state-now))))

(defun rsr/agent-workspace--arrive-seed (id frame)
  "Seed tracking for workspace ID shown in FRAME."
  (setq rsr/agent-workspace--state-before nil
        rsr/agent-workspace--state-workspace id
        rsr/agent-workspace--state-frame (or frame (selected-frame))
        rsr/agent-workspace--arrival-selection
        (let ((win (frame-selected-window frame))) (cons win (window-buffer win)))
        rsr/agent-workspace--state-now (and id (rsr/agent-workspace--screen-capture frame))))

(defun rsr/agent-workspace--inhibit-record-p ()
  "Non-nil when window changes are transient (restore, preview, or minibuffer)."
  (or rsr/agent-workspace--restoring
      (active-minibuffer-window)
      (bound-and-true-p rsr/agent-sessions--previewing)))

(defun rsr/agent-workspace--flush-screen ()
  "Persist the last tracked screen only if it still belongs to current."
  (when (and rsr/agent-workspace--state-now
             (not (equal rsr/agent-workspace--state-now rsr/agent-workspace--unrestored))
             (not (rsr/agent-workspace--inhibit-record-p))
             (not (eq rsr/agent-workspace--startup-state 'waiting))
             (eql rsr/agent-workspace--state-workspace rsr/agent-workspace-current))
    (rsr/agent-workspace--screen-save rsr/agent-workspace-current rsr/agent-workspace--state-now)))

(defun rsr/agent-workspace--save-screen-soon ()
  "Clear the debounce timer and persist the most recent tracked screen."
  (setq rsr/agent-workspace--screen-timer nil)
  (if (and (rsr/agent-workspace--inhibit-record-p) rsr/agent-workspace--state-now)
      ;; Nothing may change a stored screen mid-restore or mid-preview, but nothing
      ;; else will ask again: an equal capture afterwards re-arms no timer.
      (setq rsr/agent-workspace--screen-timer
            (run-at-time 1 nil #'rsr/agent-workspace--save-screen-soon))
    (rsr/agent-workspace--flush-screen)))

(defmacro rsr/agent-workspace--demoting (&rest body)
  "Run BODY, reporting an error instead of signalling it.
Not `with-demoted-errors': that lets a `debug-on-error' session through, and
a hook that escapes is removed from redisplay."
  (declare (indent 0) (debug t))
  `(condition-case err (progn ,@body)
     (error (message "agent-workspace: %S" err) nil)))

(defun rsr/agent-workspace--track ()
  "Track the selected frame's last two screens for the current workspace.
Run from redisplay hooks, which Emacs removes when they signal: an error is
reported and the hook stays."
  (when (and rsr/agent-workspace-current
             (not (rsr/agent-workspace--inhibit-record-p))
             (not (eq rsr/agent-workspace--startup-state 'waiting)))
    (rsr/agent-workspace--demoting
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
                      (run-at-time 1 nil #'rsr/agent-workspace--save-screen-soon))))))))))

(defun rsr/agent-workspace--save-on-exit ()
  "Save the last visible screen; leave an unrestored startup screen alone."
  (rsr/agent-workspace--track)
  (rsr/agent-workspace--flush-screen))

(defun rsr/agent-workspace--before-jump ()
  "Save the current workspace's screen before a jump changes the windows."
  (unless (rsr/agent-workspace--inhibit-record-p)
    (setq rsr/agent-workspace--arrival-selection nil)
    (rsr/agent-workspace--track)
    (rsr/agent-workspace--flush-screen)))

(defun rsr/agent-workspace--land (id)
  "Make ID current after a direct window change, without restoring its screen."
  (unless (eql id rsr/agent-workspace-current)
    (when (and rsr/agent-workspace-current rsr/agent-workspace--state-before
               (eql rsr/agent-workspace-current rsr/agent-workspace--state-workspace))
      (rsr/agent-workspace--screen-save rsr/agent-workspace-current
                                         rsr/agent-workspace--state-before))
    (rsr/agent-workspace--set-current id)
    (rsr/agent-workspace--touch id)
    ;; The tracking snapshot already shows the new selection.  It now belongs
    ;; to ID, so a pending flush must never write it to the workspace we left.
    (setq rsr/agent-workspace--state-workspace id
          rsr/agent-workspace--state-before nil)
    (rsr/agent-workspace--track)
    (rsr/agent-sessions--refresh-if-visible)))

(defun rsr/agent-workspace--on-window-change (frame)
  "Land on the workspace of FRAME's selected terminal, not of its files.
Run from redisplay hooks: an error is reported, never signalled."
  (when (and (eq frame (selected-frame))
             (not (rsr/agent-workspace--inhibit-record-p))
             (not (eq rsr/agent-workspace--startup-state 'waiting))
             (not (window-minibuffer-p (frame-selected-window frame))))
    (rsr/agent-workspace--demoting
      (let* ((win (frame-selected-window frame))
             (buf (window-buffer win)))
        (unless (equal (cons win buf) rsr/agent-workspace--arrival-selection)
          (setq rsr/agent-workspace--arrival-selection nil)
          (when-let* ((member (rsr/agent-workspace--buffer-member buf))
                      (id (plist-get member :workspace-id))
                      ((not (eql id rsr/agent-workspace-current))))
            ;; Window buffer/selection hooks can run before the configuration
            ;; hook.  Capture now if needed; a second capture is a no-op.
            (rsr/agent-workspace--track)
            (rsr/agent-workspace--land id)))))))

(defun rsr/agent-workspace--current ()
  "Return the persisted current workspace id, or nil."
  (when-let ((id (rsr/agent-sessions--meta-get (rsr/agent-sessions--db) "current_workspace")))
    (string-to-number id)))

(defun rsr/agent-workspace--set-current (id-or-nil)
  "Persist ID-OR-NIL as current and update the in-memory mode line."
  (let ((db (rsr/agent-sessions--db)))
    (if id-or-nil
        (rsr/agent-sessions--meta-set db "current_workspace" id-or-nil)
      (sqlite-execute db "DELETE FROM meta WHERE key = 'current_workspace'")))
  (setq rsr/agent-workspace-current id-or-nil
        rsr/agent-workspace--current-name
        (and id-or-nil (plist-get (rsr/agent-workspace--get id-or-nil) :name)))
  (force-mode-line-update t)
  id-or-nil)

(defun rsr/agent-workspace--load-current ()
  "Load the current live workspace from SQLite, without restoring its screen."
  (let* ((id (rsr/agent-workspace--current))
         (row (and id (rsr/agent-workspace--get id))))
    (if (and row (not (plist-get row :ended-at)))
        (setq rsr/agent-workspace-current id
              rsr/agent-workspace--current-name (plist-get row :name))
      (rsr/agent-workspace--set-current (plist-get (car (rsr/agent-workspace--live)) :id))))
  rsr/agent-workspace-current)

(defcustom rsr/agent-workspace-startup-timeout 30
  "Seconds startup may keep the workspace screen waiting for keel's terminals.
After that, tracking and landing resume without restoring the saved screen."
  :type 'number
  :group 'rsr/agent-sessions)

(defvar rsr/agent-workspace--startup-timer nil
  "The timer that ends a startup that never finishes.")

(defvar rsr/agent-workspace--startup-live nil
  "Non-nil when startup began in an Emacs that had already started.
Its windows are the user's, so startup seeds tracking and restores no screen.")

(defun rsr/agent-workspace--startup-give-up ()
  "End a startup still waiting: track again, leaving the saved screen alone."
  (setq rsr/agent-workspace--startup-timer nil)
  (when (eq rsr/agent-workspace--startup-state 'waiting)
    (setq rsr/agent-workspace--startup-state 'done)
    (display-warning 'agent-workspace
                     "Startup did not finish; the workspace screen was not restored")))

(defun rsr/agent-workspace--startup-begin ()
  "Load current and stop tracking until the saved screen is restored.
Return non-nil only the first time startup begins in this Emacs.  Waiting
never lasts past `rsr/agent-workspace-startup-timeout'."
  (unless rsr/agent-workspace--startup-state
    (rsr/agent-workspace--load-current)
    (setq rsr/agent-workspace--startup-state 'waiting
          rsr/agent-workspace--startup-live (and after-init-time t)
          rsr/agent-workspace--startup-timer
          (run-at-time rsr/agent-workspace-startup-timeout nil
                       #'rsr/agent-workspace--startup-give-up))))

(defun rsr/agent-workspace--live-keys ()
  "Every member key a live terminal buffer of this Emacs may be filed under."
  (let (keys)
    (dolist (buf (buffer-list))
      (when-let* ((id (buffer-local-value 'rsr/agent-session-id buf)))
        (dolist (key (rsr/agent-sessions--member-keys
                      (or (rsr/agent-sessions--session-for-id id) (list :buffer buf))))
          (push key keys))))
    keys))

(defun rsr/agent-workspace--orphan-p (key live-keys)
  "Whether member KEY belongs to nothing that can still show it as a row.
LIVE-KEYS are the keys of the live terminal buffers.  A keel terminal's
record, kept or lost, is reconciled by keel; a terminal id of an Emacs still
running, or an agent session logged open there, is that Emacs's."
  (let ((db (rsr/agent-sessions--db)))
    (cond ((member key live-keys) nil)
          ((string-match-p "\\`[0-9]+-[0-9]+\\'" key)
           (not (rsr/agent-sessions--emacs-alive-p key)))
          ((not (rsr/agent-sessions--db-table-p db "keel_terminals"))
           (not (rsr/agent-workspace--logged-elsewhere-p key)))
          ((string-prefix-p "keel:" key)
           (not (sqlite-select db "SELECT 1 FROM keel_terminals WHERE owner_id = ?"
                               (list (substring key 5)))))
          (t (not (or (sqlite-select
                       db "SELECT 1 FROM sessions s JOIN keel_terminals k
                                   ON s.emacs_sid IN (k.id, k.owner_id)
                            WHERE s.agent_sid = ?"
                       (list key))
                      (rsr/agent-workspace--logged-elsewhere-p key)))))))

(defun rsr/agent-workspace--logged-elsewhere-p (agent-sid)
  "Whether AGENT-SID is open in the session log of another running Emacs."
  (seq-some (lambda (row)
              (and (/= (string-to-number (car row)) (emacs-pid))
                   (rsr/agent-sessions--emacs-alive-p (car row))))
            (sqlite-select (rsr/agent-sessions--db)
                           "SELECT emacs_sid FROM sessions
                             WHERE agent_sid = ? AND closed_at IS NULL"
                           (list agent-sid))))

(defun rsr/agent-workspace--prune-orphans ()
  "End the member rows of terminals that died with Emacs, passing things up.
Native terminals die with Emacs without running their kill hook, so their rows
would stay with nothing to show or remove them, and keep their workspaces from
ever ending.  A row stays when a live terminal, a keel record or another
running Emacs holds it."
  (let ((live-keys (rsr/agent-workspace--live-keys)))
    (pcase-dolist (`(,key)
                   (sqlite-select (rsr/agent-sessions--db)
                                  "SELECT key FROM members ORDER BY rowid"))
      (when (rsr/agent-workspace--orphan-p key live-keys)
        (rsr/agent-workspace--member-ended
         key (or (caar (sqlite-select (rsr/agent-sessions--db)
                                      "SELECT title FROM sessions WHERE agent_sid = ?
                                        AND title IS NOT NULL ORDER BY id DESC LIMIT 1"
                                      (list key)))
                 key))))))

(defun rsr/agent-workspace--startup-restore ()
  "Restore the current workspace once, after terminal adoption and replay."
  (when (timerp rsr/agent-workspace--startup-timer)
    (cancel-timer rsr/agent-workspace--startup-timer)
    (setq rsr/agent-workspace--startup-timer nil))
  (when (eq rsr/agent-workspace--startup-state 'waiting)
    (setq rsr/agent-workspace--startup-state 'done)
    (condition-case err
        (rsr/agent-workspace--prune-orphans)
      (error (display-warning 'agent-workspace
                              (format "Could not prune the workspace rows: %s"
                                      (error-message-string err)))))
    (condition-case err
        (if rsr/agent-workspace--startup-live
            (rsr/agent-workspace--arrive-seed rsr/agent-workspace-current nil)
          (rsr/agent-workspace--arrive rsr/agent-workspace-current))
      (error (display-warning 'agent-workspace
                              (format "Could not restore the workspace screen: %s"
                                      (error-message-string err)))))))

(defun rsr/agent-workspace-mode-line ()
  "Name of the current workspace for the mode line."
  (format " [%s]" (or rsr/agent-workspace--current-name "no workspace")))

(defun rsr/agent-workspace--switch-to (id)
  "Switch to live workspace ID, restoring its screen, and return ID."
  (unless (eql id rsr/agent-workspace-current)
    (let ((row (and id (rsr/agent-workspace--get id))))
      (unless (and row (not (plist-get row :ended-at)))
        (user-error "No live workspace: %s" id)))
    (if (eq rsr/agent-workspace--startup-state 'waiting)
        ;; A user switch wins over delayed startup.  The unshown screen of
        ;; the old current workspace must not be overwritten by this frame.
        (setq rsr/agent-workspace--startup-state 'done)
      (rsr/agent-workspace--leave rsr/agent-workspace-current))
    (rsr/agent-workspace--set-current id)
    (rsr/agent-workspace--touch id)
    (rsr/agent-workspace--arrive id)
    (rsr/agent-sessions--refresh-if-visible))
  id)

(defun rsr/agent-workspace--picker-icon (kind fallback)
  (let ((icon (rsr/agent-sessions--icon kind)))
    (if (string-empty-p icon) fallback
      (propertize icon 'face (get-text-property 0 'font-lock-face icon)))))

(defun rsr/agent-workspace--picker-affix (candidate workspace summary)
  "Affix CANDIDATE from WORKSPACE and its dashboard SUMMARY."
  (let ((home (plist-get workspace :home))
        (count (plist-get summary :member-count))
        (unread (plist-get summary :unread)))
    (list candidate (rsr/agent-workspace--picker-icon 'workspace "W ")
          (concat (when home (propertize (concat "  " (abbreviate-file-name home)) 'face 'shadow))
                  (propertize (format "  %d member%s" count (if (= 1 count) "" "s")) 'face 'shadow)
                  (when (plist-get summary :current) " ●")
                  (when (plist-get summary :in-view) (propertize " [view]" 'face 'shadow))
                  (when (plist-get summary :attention) (propertize " !" 'face 'warning))
                  (when (> unread 0) (propertize (format " ✉%d" unread) 'face 'warning))))))

(defun rsr/agent-workspace--preview (workspace screens)
  "Preview WORKSPACE's saved screen on the selected frame, caching in SCREENS."
  (when-let* ((id (plist-get workspace :id))
              ((not (eql id rsr/agent-workspace-current)))
              (state (let ((cached (gethash id screens 'unread)))
                       (if (eq cached 'unread)
                           (puthash id (rsr/agent-workspace--screen id) screens)
                         cached))))
    (rsr/agent-workspace--screen-restore
     state (selected-frame) #'rsr/agent-sessions--preview-file)))

(cl-defun rsr/agent-workspace--pick (prompt category live
                                    &key projects prefix require-match empty-first)
  "Pick from LIVE workspaces and optional PROJECTS, using completion CATEGORY.
PREFIX, if non-nil, is added to workspace names."
  (let* ((summaries (rsr/agent-sessions--workspace-picker-summaries live))
         (lookup (make-hash-table :test 'equal))
         (names (mapcar (lambda (row)
                          (let ((name (concat prefix (plist-get row :name))))
                            (puthash name row lookup)
                            name))
                        live))
         (project-icon (when projects (rsr/agent-workspace--picker-icon 'folder "P "))))
    (rsr/agent-sessions--pick
     prompt (append names (mapcar (lambda (path) (concat "project " path)) projects)) category
     :require-match require-match :empty-first empty-first
     ;; LIVE is already in used_seq order.  Put unread workspaces first, the
     ;; current workspace last among workspaces, and keep projects in order.
     :order (lambda (left right)
              (let* ((l (gethash left lookup)) (r (gethash right lookup))
                     (lid (plist-get l :id)) (rid (plist-get r :id)))
                (and l (or (not r)
                           (and (not (eql lid rsr/agent-workspace-current))
                                (or (eql rid rsr/agent-workspace-current)
                                    (and (> (plist-get (gethash lid summaries) :unread) 0)
                                         (zerop (plist-get (gethash rid summaries) :unread)))))))))
     :preview (and names
                   (let ((screens (make-hash-table :test #'eql)))
                     (cons 'on-demand
                           (lambda (candidate)
                             (rsr/agent-workspace--preview
                              (gethash candidate lookup) screens)))))
     :group (lambda (candidate transform)
              (cond (transform candidate)
                    ((gethash candidate lookup) "Live workspaces")
                    (projects "Projects")))
     :affix (lambda (candidate)
              (if-let ((row (gethash candidate lookup)))
                  (rsr/agent-workspace--picker-affix
                   candidate row (gethash (plist-get row :id) summaries))
                (list candidate project-icon ""))))))

(defun rsr/agent-workspace--read-name ()
  "Read a live workspace's name or a new one."
  (rsr/agent-workspace--pick
   (format "workspace (current: %s) › "
           (or (and rsr/agent-workspace-current rsr/agent-workspace--current-name) "none"))
   'agent-workspace (rsr/agent-workspace--live) :empty-first t))

;;;###autoload
(defun rsr/agent-workspace-switch (name)
  "Switch to workspace NAME, creating a workspace and shell if new.
Interactively, offer live names with unread workspaces first, then by use,
with the current workspace last.  An empty NAME leaves things unchanged."
  (interactive (list (rsr/agent-workspace--read-name)))
  (let ((name (string-trim name)))
    (unless (string-empty-p name)
      (if-let* ((row (rsr/agent-workspace--by-name name)))
          (rsr/agent-workspace--switch-to (plist-get row :id))
        (rsr/agent-workspace-new name)))))

;;;###autoload
(defun rsr/agent-workspace-new (name &optional home)
  "Create and switch to workspace NAME and open a shell there.
Start the shell at repository HOME, or `~/' when creating by name."
  (interactive (list (read-string "New workspace: ")))
  (let ((name (string-trim name)))
    (when (string-empty-p name) (user-error "Workspace name cannot be empty"))
    (let* ((id (rsr/agent-workspace--create name home))
           (previous rsr/agent-workspace-current)
           (rsr/agent-workspace--landing-override (list :workspace-id id))
           (display-buffer-overriding-action rsr/agent-keel--here-action)
           (completed nil))
      (unwind-protect
          (progn
            (rsr/agent-workspace--switch-to id)
            (unless (buffer-live-p (rsr/agent-sessions--create-terminal (or home "~/")))
              (user-error "No terminal opened for %s" name))
            (rsr/agent-workspace--working-view-set id t)
            (setq completed t)
            id)
        (unless completed
          ;; An unsuccessful launch is not a workspace in history.
          (rsr/agent-workspace--end id)
          (sqlite-execute (rsr/agent-sessions--db) "DELETE FROM workspaces WHERE id = ?" (list id))
          (rsr/agent-workspace--set-current previous)
          (rsr/agent-workspace--arrive previous))))))

;;;###autoload
(defun rsr/agent-workspace-from-repo (dir)
  "Switch to the live workspace of DIR's main checkout, or create one."
  (interactive "DRepository or worktree: ")
  (let* ((home (nth 3 (rsr/agent-sessions--checkout dir)))
         (name (and home (rsr/agent-sessions--repo-name home))))
    (unless home (user-error "Not in a git checkout: %s" dir))
    (if-let* ((row (rsr/agent-workspace--by-home home)))
        (rsr/agent-workspace--switch-to (plist-get row :id))
      (while (rsr/agent-workspace--by-name name)
        (setq name (string-trim (read-string "Name in use; another name: ")))
        (when (string-empty-p name) (user-error "Workspace name cannot be empty")))
      (rsr/agent-workspace-new name home))))

;;;###autoload
(defun rsr/agent-workspace-rename (id name)
  "Rename live workspace ID to NAME, which must not already be in use.
Interactively, rename the workspace heading at point, else current."
  (interactive
   (let* ((section (and (derived-mode-p 'rsr/agent-sessions-mode) (magit-current-section)))
          (val (and section (eq (oref section type) 'rsr/agent-session-workspace)
                    (oref section value)))
          (id (or (if (consp val) (plist-get val :id) val)
                  (rsr/agent-workspace--require-current))))
     (list id (read-string "Workspace name: " (plist-get (rsr/agent-workspace--get id) :name)))))
  (let ((name (string-trim name)))
    (when (string-empty-p name) (user-error "Workspace name cannot be empty"))
    (rsr/agent-workspace--rename id name)
    ;; A keel pane's group is its workspace's name; the live panes follow it.
    (dolist (buf (buffer-list))
      (when (and (rsr/agent-keel-pane-p buf)
                 (eql id (plist-get (rsr/agent-workspace--buffer-member buf) :workspace-id)))
        (with-current-buffer buf (setq rsr/agent-keel--group name))
        (ignore-errors (rsr/agent-keel--record buf))))
    (when (eql id rsr/agent-workspace-current)
      (setq rsr/agent-workspace--current-name name)
      (force-mode-line-update t))
    (rsr/agent-sessions--refresh-if-visible)))

(defun rsr/agent-workspace--require-current ()
  "Return current workspace id, offering to create one when there is none."
  (or rsr/agent-workspace-current
      (call-interactively #'rsr/agent-workspace-switch)
      (user-error "No workspace; create one")))

(defun rsr/agent-workspace--buffer-member (buf)
  "Return BUF's membership, if BUF is a tracked terminal."
  (when-let* ((id (buffer-local-value 'rsr/agent-session-id buf))
              (session (or (rsr/agent-sessions--session-for-id id)
                           (list :buffer buf)))
              (key (rsr/agent-workspace--session-key session)))
    (rsr/agent-workspace--member key)))

(defun rsr/agent-workspace--landing-interactive ()
  "Return placement at point, then current; only call from a user command.
Return nil when neither gives a workspace; terminal creation will fall back."
  (or (when (derived-mode-p 'rsr/agent-sessions-mode)
        (let ((section (magit-current-section)) placement)
          (while (and section (not placement))
            (let ((value (oref section value)))
              (setq placement
                    (pcase (oref section type)
                      ('rsr/agent-session-row
                       (when-let* ((session (rsr/agent-sessions--session-for-id value))
                                   (key (rsr/agent-workspace--session-key session)))
                         (rsr/agent-workspace--member key)))
                      ('rsr/agent-session-folder
                       (when-let* ((folder (rsr/agent-sessions--folder value)))
                         (list :workspace-id (plist-get folder :workspace-id) :folder-id value)))
                      ('rsr/agent-session-workspace
                       (list :workspace-id (if (consp value) (plist-get value :id) value))))))
            (setq section (oref section parent)))
          placement))
      (rsr/agent-workspace--buffer-member (current-buffer))
      (and rsr/agent-workspace-current (list :workspace-id rsr/agent-workspace-current))))

(defun rsr/agent-workspace--landing-for (parent-key opener-key)
  "Choose placement beside PARENT-KEY, else OPENER-KEY, else by background rule."
  (or (and parent-key (rsr/agent-workspace--member parent-key))
      (and opener-key (rsr/agent-workspace--member opener-key))
      (rsr/agent-workspace--landing-background)))

(defun rsr/agent-workspace--landing-background ()
  "Return current placement, or make a workspace from `default-directory'."
  (list :workspace-id
        (or (and rsr/agent-workspace-current
                 (let ((row (rsr/agent-workspace--get rsr/agent-workspace-current)))
                   (and row (not (plist-get row :ended-at))))
                 rsr/agent-workspace-current)
            (rsr/agent-workspace--load-current)
            (let* ((home (nth 3 (rsr/agent-sessions--checkout default-directory)))
                   (id (if home (rsr/agent-workspace--for-home home)
                         (rsr/agent-workspace--create
                          (rsr/agent-sessions--repo-name default-directory)))))
              (rsr/agent-workspace--working-view-set id t)
              (rsr/agent-workspace--set-current id)))))

(defun rsr/agent-workspace--register-terminal (buf &optional opening)
  "File terminal BUF by its durable key and apply its placement to the pane.
Keep existing membership during adoption, restart and later hook events.
OPENING is non-nil only where BUF has just been opened for the caller whose
dynamic placement (`--landing-override', `--resume-key', `--replace-key')
is bound.  That placement is for BUF alone: opening waits for the owner, and
the hook and sync events of other terminals that run meanwhile must not
read it."
  (with-current-buffer buf
    (when (and opening rsr/agent-workspace--resume-key)
      (setq-local rsr/agent-session--resuming-session-id rsr/agent-workspace--resume-key))
    (let* ((session (or (and rsr/agent-session-id
                             (rsr/agent-sessions--session-for-id rsr/agent-session-id))
                        (list :buffer buf)))
           (keys (rsr/agent-sessions--member-keys session))
           (key (car keys))
           (member nil))
      (dolist (old (delete-dups (delq nil (cons (and opening rsr/agent-workspace--replace-key) (cdr keys)))))
        (when (rsr/agent-workspace--member old)
          (rsr/agent-sessions--rekey-session old key)))
      (setq member (rsr/agent-workspace--member key))
      (unless member
        (setq member (or (and opening rsr/agent-workspace--landing-override)
                         (rsr/agent-workspace--landing-background)))
        (rsr/agent-workspace--member-set key (plist-get member :workspace-id)
                                        (plist-get member :folder-id)))
      (setq-local rsr/agent-session--folder-id (plist-get member :folder-id))
      (when (rsr/agent-keel-pane-p buf)
        (setq rsr/agent-keel--group
              (plist-get (rsr/agent-workspace--get (plist-get member :workspace-id)) :name)))
      member)))

(defun rsr/agent-workspace--after-end (id)
  "Handle focus and refresh after ending workspace ID in the store."
  (rsr/agent-sessions--folders-invalidate)
  (when (eql id rsr/agent-workspace-current)
    (let ((next (plist-get (car (rsr/agent-workspace--live)) :id)))
      (rsr/agent-workspace--set-current next)
      (if next
          (progn
            (rsr/agent-workspace--touch next)
            (rsr/agent-workspace--arrive next))
        (setq rsr/agent-workspace--state-workspace nil
              rsr/agent-workspace--state-now nil
              rsr/agent-workspace--state-before nil
              rsr/agent-workspace--arrival-selection nil))))
  (rsr/agent-sessions--refresh-if-visible)
  (message "Workspace %s ended" (plist-get (rsr/agent-workspace--get id) :name)))

(defun rsr/agent-workspace--member-ended (key title)
  "Remove terminal KEY after it ends, passing its items up under TITLE.
End its workspace if no other members remain; otherwise leave it live."
  (require 'agent-attachments)
  (when-let* ((member (and key (rsr/agent-workspace--member key))))
    (let* ((db (rsr/agent-sessions--db))
           (id (plist-get member :workspace-id))
           (folder (plist-get member :folder-id))
           (owner (if folder (rsr/agent-attachments--owner 'folder folder)
                    (rsr/agent-attachments--owner 'workspace id)))
           (ended nil))
      (with-sqlite-transaction db
        (rsr/agent-attachments--pass-up key owner title db)
        (if (= 1 (rsr/agent-workspace--member-count id))
            (progn (rsr/agent-workspace--end-in-db db id) (setq ended t))
          (rsr/agent-workspace--member-remove key)))
      (rsr/agent-attachments--changed)
      (if ended (rsr/agent-workspace--after-end id)
        (rsr/agent-sessions--refresh-if-visible)))))

(defun rsr/agent-workspace-move (key workspace-id &optional folder-id)
  "Move session KEY and its attachments to WORKSPACE-ID and optional FOLDER-ID.
An empty source workspace ends.  No attachments pass up during a move."
  (require 'agent-attachments)
  (let* ((member (or (rsr/agent-workspace--member key) (user-error "No such member: %s" key)))
         (source (plist-get member :workspace-id))
         (dest (rsr/agent-workspace--get workspace-id))
         (folder (and folder-id (rsr/agent-sessions--folder folder-id)))
         (db (rsr/agent-sessions--db))
         ended)
    (unless (and dest (not (plist-get dest :ended-at)))
      (user-error "No live workspace: %s" workspace-id))
    (when (and folder-id (not (eql workspace-id (plist-get folder :workspace-id))))
      (user-error "Folder is not in workspace %s" (plist-get dest :name)))
    (unwind-protect
        (with-sqlite-transaction db
          (rsr/agent-workspace--member-set key workspace-id folder-id)
          (unless (eql source workspace-id)
            (rsr/agent-attachments--move-with-session db key workspace-id)
            (when (zerop (rsr/agent-workspace--member-count source))
              (rsr/agent-workspace--end-in-db db source)
              (setq ended t))))
      (rsr/agent-sessions--folders-invalidate))
    (rsr/agent-attachments--changed)
    (dolist (buf (buffer-list))
      (when (equal key (plist-get (rsr/agent-workspace--buffer-member buf) :key))
        (with-current-buffer buf
          (setq-local rsr/agent-session--folder-id folder-id)
          (when (rsr/agent-keel-pane-p buf)
            (setq rsr/agent-keel--group (plist-get dest :name))))))
    ;; Moving the terminal in view takes the user with it: the destination is
    ;; current, whether or not the source ended, and no screen is restored.
    (when (and (not (eql source workspace-id))
               (eql source rsr/agent-workspace-current)
               (equal key (plist-get (rsr/agent-workspace--buffer-member
                                      (window-buffer (selected-window)))
                                     :key)))
      (rsr/agent-workspace--land workspace-id))
    (if ended (rsr/agent-workspace--after-end source)
      (rsr/agent-sessions--refresh-if-visible))))

(defun rsr/agent-workspace--history (name)
  "Return ended workspaces named NAME, most recently ended first."
  (mapcar #'rsr/agent-workspace--row
          (sqlite-select (rsr/agent-sessions--db)
                         (concat "SELECT " rsr/agent-workspace--columns " FROM workspaces
                                   WHERE name = ? AND ended_at IS NOT NULL
                                   ORDER BY CAST(ended_at AS INTEGER) DESC, id DESC")
                         (list name))))

(defun rsr/agent-workspace--history-clear (name)
  "Delete the history of NAME without affecting any live workspace.
Its heading note and manual-order places go too: a workspace id is reused by
the next one made, which must not inherit them."
  (let* ((db (rsr/agent-sessions--db))
         (ids (mapcar (lambda (row) (number-to-string (car row)))
                      (sqlite-select db "SELECT id FROM workspaces
                                          WHERE name = ? AND ended_at IS NOT NULL"
                                     (list name)))))
    (with-sqlite-transaction db
      (dolist (table (list "attachments" rsr/agent-workspace--folders-table))
        (sqlite-execute db (format "DELETE FROM %s WHERE workspace_id IN
                                   (SELECT id FROM workspaces WHERE name = ? AND ended_at IS NOT NULL)"
                                  table)
                        (list name)))
      (dolist (id ids)
        (sqlite-execute db "DELETE FROM notes WHERE kind = 'workspace' AND key = ?" (list id))
        (sqlite-execute db "DELETE FROM order_entries
                             WHERE (kind = 'workspaces' AND member = ?)
                                OR (kind IN ('folders', 'folder-sessions', 'sessions')
                                    AND scope_repo = ?)"
                        (list id id)))
      (sqlite-execute db "DELETE FROM workspaces WHERE name = ? AND ended_at IS NOT NULL" (list name)))
    ;; Both are read once and kept in memory; read them again.
    (setq rsr/agent-sessions--notes nil
          rsr/agent-sessions--order nil)))

(defun rsr/agent-workspace--session-key (session)
  "Return the most durable membership key for SESSION, or nil if unidentifiable.
The agent's session id (or the one it is resuming); else, for a keel
terminal, \"keel:\" and the owner's id, which outlives a restart; else the
terminal id or buffer name.  See `rsr/agent-sessions--member-keys'."
  (car (rsr/agent-sessions--member-keys session)))

;;;; Repository adapters

;; Legacy repository headings and historical session records still use these
;; adapters.  Live terminals are filed by the placement rules at registration.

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
        (let ((buf (plist-get session :buffer)))
          (when (and (buffer-live-p buf) (buffer-local-value 'rsr/agent-session-id buf))
            (rsr/agent-workspace--register-terminal buf)
            (rsr/agent-workspace--member (car keys))))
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
