;;; agent-attachments.el --- Persistent workspace attachments -*- lexical-binding: t; -*-

;;; Code:

(require 'cl-lib)
(require 'agent-workspace)
(require 'agent-sessions-terminals)

(declare-function rsr/agent-sessions--prompt-agent-p "agent-sessions" (entry))

(defun rsr/agent-attachments--file-parts (target)
  "Return (PATH . SEARCH-SUFFIX) for a file TARGET, or nil for other links."
  (when (string-prefix-p "file:" target)
    (let ((split (string-search "::" target 5)))
      (cons (substring target 5 split) (and split (substring target split))))))

(defun rsr/agent-attachments--canonical (_kind target)
  "Canonicalize file TARGET without changing its Org search suffix.
The rule is `rsr/agent-sessions--canonical-target', which the changeover
uses too, before this file is loaded."
  (rsr/agent-sessions--canonical-target target))

(defun rsr/agent-attachments--changed ()
  "Drop the dashboard's cached views so the next render reads the store again.
Every write here calls it.  The render path never queries the database, so
the views of shared files, links and registered folders it draws are cached."
  (setq rsr/agent-sessions--shared-files nil
        rsr/agent-sessions--shared-links nil
        rsr/agent-sessions--registered-folders nil
        rsr/agent-sessions--shared-paths nil))

(defun rsr/agent-attachments--owner (kind id-or-key)
  "Return the owner cons of KIND and ID-OR-KEY, with a string key."
  (cons kind (cl-etypecase id-or-key
               (integer (number-to-string id-or-key))
               (string id-or-key))))

(defun rsr/agent-attachments--owner-id (owner)
  "Return the integer key of workspace or folder OWNER, or nil."
  (let ((key (cdr owner)))
    (when (and (memq (car owner) '(workspace folder))
               (stringp key) (string-match-p "\\`[0-9]+\\'" key))
      (string-to-number key))))

(defun rsr/agent-attachments--owner-workspace (owner)
  "Return the workspace id of OWNER, or nil when unknown."
  (pcase (car owner)
    ('workspace (plist-get (rsr/agent-workspace--get (rsr/agent-attachments--owner-id owner)) :id))
    ('folder (caar (sqlite-select (rsr/agent-sessions--db)
                                  (format "SELECT workspace_id FROM %s WHERE id = ?"
                                          rsr/agent-workspace--folders-table)
                                  (list (rsr/agent-attachments--owner-id owner)))))
    ('session (plist-get (rsr/agent-workspace--member (cdr owner)) :workspace-id))))

(defun rsr/agent-attachments--require-workspace (owner)
  "Return the live workspace id of OWNER, or signal a user error."
  (let ((id (rsr/agent-attachments--owner-workspace owner)))
    (or (and id (not (plist-get (rsr/agent-workspace--get id) :ended-at)) id)
        (user-error "No workspace for this owner"))))

(defconst rsr/agent-attachments--columns
  "a.id, a.owner_kind, a.owner_key, a.workspace_id, a.kind, a.target,
   a.label, a.category, a.from_key, a.read_at, a.attached_at, a.updated_at,
   a.visited_at, a.snapshot_kind, a.snapshot_key, a.snapshot_path, a.label_generated")

(defconst rsr/agent-attachments--order
  "CAST(a.visited_at AS INTEGER) DESC, CAST(a.attached_at AS INTEGER) DESC, a.id DESC")

(defun rsr/agent-attachments--decode (row)
  "Turn a SQL attachment ROW into a plist, or nil."
  (when row
    (pcase-let ((`(,id ,owner-kind ,owner-key ,workspace-id ,kind ,target
                       ,label ,category ,from-key ,read-at ,attached-at ,updated-at
                       ,visited-at ,snapshot-kind ,snapshot-key ,snapshot-path ,generated) row))
      (list :id id :owner-kind (intern owner-kind) :owner-key owner-key
            :workspace-id workspace-id :kind (intern kind) :target target
            :label label :category (intern category) :from-key from-key
            :read-at read-at :attached-at attached-at :updated-at updated-at
            :visited-at visited-at :snapshot-kind snapshot-kind :snapshot-key snapshot-key
            :snapshot-path snapshot-path :label-generated (= generated 1)))))

(defun rsr/agent-attachments--select (db tail args)
  "Select decoded rows from DB with SQL TAIL and bound ARGS."
  (mapcar #'rsr/agent-attachments--decode
          (sqlite-select db (concat "SELECT " rsr/agent-attachments--columns
                                    " FROM attachments a " tail)
                         args)))

(defun rsr/agent-attachments--row-on-db (db id)
  (car (rsr/agent-attachments--select db "WHERE a.id = ?" (list id))))

(defun rsr/agent-attachments--row (id)
  "Return attachment ID as a plist, or nil."
  (rsr/agent-attachments--row-on-db (rsr/agent-sessions--db) id))

(defun rsr/agent-attachments--find (db owner target category)
  (car (rsr/agent-attachments--select db "WHERE a.owner_kind = ? AND a.owner_key = ?
                                          AND a.target = ? AND a.category = ?"
                                     (list (symbol-name (car owner)) (cdr owner)
                                           target (symbol-name category)))))

(defun rsr/agent-attachments--attach (owner kind target &optional label category from-key)
  "Attach canonical TARGET of KIND to OWNER; return (:id ID :result RESULT).
CATEGORY defaults to `attachment'.  Re-sending an inbox row makes it unread."
  (cl-check-type category (member nil attachment inbox))
  (prog1 (rsr/agent-attachments--attach-1 owner kind target label category from-key)
    (rsr/agent-attachments--changed)))

(defun rsr/agent-attachments--attach-1 (owner kind target label category from-key)
  (let ((db (rsr/agent-sessions--db))
        (target (rsr/agent-attachments--canonical kind target))
        (category (or category 'attachment))
        (now (rsr/agent-sessions--now)))
    (with-sqlite-transaction db
      (let* ((workspace (rsr/agent-attachments--require-workspace owner))
             (row (rsr/agent-attachments--find db owner target category)))
        (if row
            (let ((id (plist-get row :id))
                  (relabel (and label (or (not (plist-get row :label))
                                          (plist-get row :label-generated)))))
              (when relabel
                (sqlite-execute db "UPDATE attachments SET label = ?, label_generated = 0 WHERE id = ?"
                                (list label id)))
              (when (eq category 'inbox)
                (sqlite-execute db "UPDATE attachments SET read_at = NULL, updated_at = ? WHERE id = ?"
                                (list now id)))
              (list :id id :result (if relabel 'relabelled 'kept)))
          (sqlite-execute db "INSERT INTO attachments
                             (owner_kind, owner_key, workspace_id, kind, target, label,
                              category, from_key, attached_at, updated_at)
                             VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)"
                          (list (symbol-name (car owner)) (cdr owner) workspace
                                (symbol-name kind) target label (symbol-name category) from-key now now))
          (list :id (caar (sqlite-select db "SELECT last_insert_rowid()")) :result 'added))))))

(defun rsr/agent-attachments--detach (id &optional db)
  "Delete attachment ID without touching its target or snapshot files.
When DB is supplied, the surrounding transaction will invalidate caches."
  (let ((count (sqlite-execute (or db (rsr/agent-sessions--db))
                               "DELETE FROM attachments WHERE id = ?" (list id))))
    (unless db (rsr/agent-attachments--changed))
    count))

(defun rsr/agent-attachments--dismiss (id)
  "Delete inbox item ID, leaving the item on disk."
  (prog1 (sqlite-execute (rsr/agent-sessions--db)
                         "DELETE FROM attachments WHERE id = ? AND category = 'inbox'"
                         (list id))
    (rsr/agent-attachments--changed)))

(defun rsr/agent-attachments--set (id column value)
  "Set COLUMN on attachment ID to VALUE; only editable columns are allowed."
  (unless (memq column '(kind label read_at visited_at))
    (error "Not an editable attachment column: %s" column))
  (prog1 (sqlite-execute (rsr/agent-sessions--db)
                         (format "UPDATE attachments SET %s = ?%s WHERE id = ?"
                                 column (if (eq column 'label) ", label_generated = 0" ""))
                         (list (if (eq column 'kind) (symbol-name value) value) id))
    (rsr/agent-attachments--changed)))

(defun rsr/agent-attachments--touch (id)
  "Mark attachment ID as attached again just now (its `updated_at')."
  (prog1 (sqlite-execute (rsr/agent-sessions--db)
                         "UPDATE attachments SET updated_at = ? WHERE id = ?"
                         (list (rsr/agent-sessions--now) id))
    (rsr/agent-attachments--changed)))

(defun rsr/agent-attachments--set-snapshot (id kind key path)
  "Point attachment ID at its saved versions: the `shared_file_snapshots' row
\(KIND KEY PATH).  A moved or passed-up row keeps them through it."
  (prog1 (sqlite-execute (rsr/agent-sessions--db)
                         "UPDATE attachments SET snapshot_kind = ?, snapshot_key = ?,
                                                 snapshot_path = ?
                           WHERE id = ?"
                         (list kind key path id))
    (rsr/agent-attachments--changed)))

(defun rsr/agent-attachments--snapshots (id)
  "The other saved-version histories of attachment ID, as (KIND KEY PATH) lists.
Its own `snapshot_*' columns name the newest; these are what rows merged into
it brought."
  (sqlite-select (rsr/agent-sessions--db)
                 "SELECT kind, key, path FROM attachment_snapshots
                   WHERE attachment_id = ? ORDER BY rowid"
                 (list id)))

(defun rsr/agent-attachments--keep-snapshots (db from to)
  "Give attachment TO in DB every saved-version history of FROM, which is going.
Call it after TO's own pointer is written and before FROM is deleted: FROM's
pointer, unless it is TO's, and FROM's other histories become TO's others."
  (sqlite-execute db "INSERT OR IGNORE INTO attachment_snapshots
                        SELECT ?2, f.snapshot_kind, f.snapshot_key, f.snapshot_path
                          FROM attachments f, attachments t
                         WHERE f.id = ?1 AND t.id = ?2 AND f.snapshot_key IS NOT NULL
                           AND NOT (f.snapshot_kind IS t.snapshot_kind
                                    AND f.snapshot_key IS t.snapshot_key
                                    AND f.snapshot_path IS t.snapshot_path)"
                  (list from to))
  (sqlite-execute db "INSERT OR IGNORE INTO attachment_snapshots
                        SELECT ?2, kind, key, path FROM attachment_snapshots
                         WHERE attachment_id = ?1"
                  (list from to))
  (sqlite-execute db "DELETE FROM attachment_snapshots
                       WHERE attachment_id = ?1 AND EXISTS (
                         SELECT 1 FROM attachments t WHERE t.id = ?1
                            AND t.snapshot_kind = attachment_snapshots.kind
                            AND t.snapshot_key = attachment_snapshots.key
                            AND t.snapshot_path = attachment_snapshots.path)"
                  (list to)))

(defun rsr/agent-attachments--rows (owners &optional kinds category)
  "Return attachment plists of OWNERS, optionally filtered by KINDS and CATEGORY."
  (when owners
    (rsr/agent-attachments--select
     (rsr/agent-sessions--db)
     (concat "WHERE (a.owner_kind, a.owner_key) IN (VALUES "
             (mapconcat (lambda (_) "(?, ?)") owners ", ") ")"
             (when kinds (concat " AND a.kind IN (" (mapconcat (lambda (_) "?") kinds ", ") ")"))
             (when category " AND a.category = ?")
             " ORDER BY " rsr/agent-attachments--order)
     (append (cl-mapcan (lambda (owner) (list (symbol-name (car owner)) (cdr owner))) owners)
             (mapcar #'symbol-name kinds)
             (and category (list (symbol-name category)))))))

(defun rsr/agent-attachments--unread-count (owner)
  "Return the number of unread inbox rows of OWNER."
  (caar (sqlite-select (rsr/agent-sessions--db)
                       "SELECT COUNT(*) FROM attachments
                         WHERE owner_kind = ? AND owner_key = ? AND category = 'inbox' AND read_at IS NULL"
                       (list (symbol-name (car owner)) (cdr owner)))))

(defun rsr/agent-attachments--latest (a b)
  "Return the later of nullable SQLite integer timestamps A and B."
  (cond ((null a) b)
        ((null b) a)
        ((> (string-to-number b) (string-to-number a)) b)
        (t a)))

(defun rsr/agent-attachments--merge (staying incoming)
  "Merge INCOMING's metadata into the collision row STAYING."
  (when (and (plist-get incoming :label)
             (or (not (plist-get staying :label))
                 (and (plist-get staying :label-generated)
                      (not (plist-get incoming :label-generated)))))
    (plist-put staying :label (plist-get incoming :label))
    (plist-put staying :label-generated (plist-get incoming :label-generated)))
  (unless (plist-get staying :from-key)
    (plist-put staying :from-key (plist-get incoming :from-key)))
  (unless (plist-get staying :snapshot-key)
    (dolist (key '(:snapshot-kind :snapshot-key :snapshot-path))
      (plist-put staying key (plist-get incoming key))))
  (let ((a (plist-get staying :read-at)) (b (plist-get incoming :read-at)))
    (plist-put staying :read-at (unless (and (eq (plist-get staying :category) 'inbox)
                                             (not (and a b)))
                                  (rsr/agent-attachments--latest a b))))
  (dolist (key '(:updated-at :visited-at))
    (plist-put staying key (rsr/agent-attachments--latest (plist-get staying key)
                                                         (plist-get incoming key))))
  staying)

(defun rsr/agent-attachments--relocate (db row owner workspace)
  "Move ROW to OWNER in WORKSPACE and return the surviving id.
Merge any collision in DB.  The caller owns the transaction, and ROW already
has its destination category."
  (let* ((category (plist-get row :category))
         (id (plist-get row :id))
         (other (rsr/agent-attachments--find db owner (plist-get row :target) category))
         (merged (and other (/= id (plist-get other :id))))
         (result (if merged (rsr/agent-attachments--merge other row) row))
         (result-id (plist-get result :id)))
    (sqlite-execute db "UPDATE attachments SET owner_kind = ?, owner_key = ?, workspace_id = ?,
                         category = ?, label = ?, label_generated = ?, from_key = ?, read_at = ?,
                         updated_at = ?, visited_at = ?, snapshot_kind = ?, snapshot_key = ?, snapshot_path = ?
                         WHERE id = ?"
                    (append (list (symbol-name (car owner)) (cdr owner) workspace
                                  (symbol-name category) (plist-get result :label)
                                  (if (plist-get result :label-generated) 1 0))
                            (mapcar (lambda (key) (plist-get result key))
                                    '(:from-key :read-at :updated-at :visited-at
                                      :snapshot-kind :snapshot-key :snapshot-path))
                            (list result-id)))
    (when merged
      (rsr/agent-attachments--keep-snapshots db id result-id)
      (sqlite-execute db "DELETE FROM attachments WHERE id = ?" (list id)))
    result-id))

(defun rsr/agent-attachments--move (id owner)
  "Move attachment ID to OWNER, merging with an existing match if present."
  (let ((db (rsr/agent-sessions--db)))
    (with-sqlite-transaction db
      (when-let ((row (rsr/agent-attachments--row-on-db db id)))
        (rsr/agent-attachments--relocate db row owner (rsr/agent-attachments--require-workspace owner))))
    (rsr/agent-attachments--changed)))

(defun rsr/agent-attachments--pass-up (session-key owner title &optional db)
  "Pass SESSION-KEY's rows up to OWNER, identified as coming from TITLE.
Use the caller's transaction if DB is supplied; otherwise open our own."
  (if db
      (let ((workspace (rsr/agent-attachments--require-workspace owner)))
        (dolist (row (rsr/agent-attachments--rows
                      (list (rsr/agent-attachments--owner 'session session-key))))
          (let ((label (plist-get row :label)))
            (plist-put row :from-key session-key)
            (plist-put row :label (if label (format "from %s: %s" title label) (format "from %s" title)))
            (unless label (plist-put row :label-generated t)))
          (rsr/agent-attachments--relocate db row owner workspace)))
    (let ((db (rsr/agent-sessions--db)))
      (with-sqlite-transaction db
        (rsr/agent-attachments--pass-up session-key owner title db)))
    (rsr/agent-attachments--changed)))

(defun rsr/agent-attachments--move-with-session (db session-key workspace)
  "Move SESSION-KEY's own attachments to WORKSPACE in DB's transaction.
Their owner and identity do not change."
  (sqlite-execute db "UPDATE attachments SET workspace_id = ?
                      WHERE owner_kind = 'session' AND owner_key = ?"
                  (list workspace session-key)))

(defun rsr/agent-attachments--history (name)
  "Return rows of ended workspaces named NAME, newest workspace first."
  (rsr/agent-attachments--select
   (rsr/agent-sessions--db)
   (concat "JOIN workspaces w ON w.id = a.workspace_id WHERE w.name = ? AND w.ended_at IS NOT NULL
            ORDER BY CAST(w.ended_at AS INTEGER) DESC, w.id DESC, " rsr/agent-attachments--order)
   (list name)))

(defun rsr/agent-attachments--rekey (old new)
  "Move OLD's session attachments and source references to session key NEW.
NEW must already have a membership when OLD owns attachments."
  (unless (equal old new)
    (let ((db (rsr/agent-sessions--db)))
      (with-sqlite-transaction db
        (when-let ((rows (rsr/agent-attachments--rows (list (rsr/agent-attachments--owner 'session old)))))
          (let* ((owner (rsr/agent-attachments--owner 'session new))
                 (workspace (rsr/agent-attachments--require-workspace owner)))
            (dolist (row rows)
              (rsr/agent-attachments--relocate db row owner workspace))))
        ;; Snapshot keys name the original versions, not the current owner.
        (sqlite-execute db "UPDATE attachments SET from_key = ? WHERE from_key = ?" (list new old)))
      (rsr/agent-attachments--changed))))

(defun rsr/agent-attachments--entry-key (entry)
  (rsr/agent-workspace--session-key (plist-get entry :session)))

(defun rsr/agent-attachments--bring-in-recipient (row agent-key)
  "Return the live recipient entry for inbox ROW, optionally named by AGENT-KEY."
  (let* ((workspace (plist-get row :workspace-id))
         (entries (rsr/agent-sessions--live-entries))
         (key (if (eq (plist-get row :owner-kind) 'session) (plist-get row :owner-key) agent-key)))
    (if key
        (let ((entry (cl-find key entries :key #'rsr/agent-attachments--entry-key :test #'equal)))
          (unless (and entry (rsr/agent-sessions--prompt-agent-p entry))
            (user-error "%s is not running; start it, or dismiss"
                        (or (plist-get entry :title)
                            (caar (sqlite-select (rsr/agent-sessions--db)
                                                 "SELECT title FROM sessions WHERE agent_sid = ? ORDER BY id DESC LIMIT 1"
                                                 (list key)))
                            key)))
          (unless (eql workspace (plist-get (rsr/agent-workspace--member key) :workspace-id))
            (user-error "Recipient is not a member of this workspace"))
          entry)
      (let (choices)
        (dolist (entry entries)
          (let ((key (rsr/agent-attachments--entry-key entry)))
            (when (and key (eql workspace (plist-get (rsr/agent-workspace--member key) :workspace-id))
                       (rsr/agent-sessions--prompt-agent-p entry))
              (push (cons (format "%s [%s]" (or (plist-get entry :title) "Agent") key) entry)
                    choices))))
        (unless choices (user-error "No running agents in this workspace"))
        (cdr (assoc (completing-read "Send read instruction to: " choices nil t) choices))))))

(defun rsr/agent-attachments-bring-in (id &optional agent-key)
  "Send inbox item ID's read instruction, then attach it to its recipient.
Use the item's own session, AGENT-KEY, or a running agent chosen in the item's
workspace, in that order.  A failed send leaves the item in the inbox."
  (let* ((db (rsr/agent-sessions--db))
         (row (rsr/agent-attachments--row-on-db db id)))
    (unless (eq (plist-get row :category) 'inbox) (user-error "No inbox item: %s" id))
    (let* ((entry (rsr/agent-attachments--bring-in-recipient row agent-key))
           (owner (rsr/agent-attachments--owner 'session (rsr/agent-attachments--entry-key entry)))
           (workspace (plist-get row :workspace-id))
           (target (plist-get row :target))
           (path (car (rsr/agent-attachments--file-parts target)))
           (label (plist-get row :label))
           (prompt (concat (if path (concat "Read " path) (concat "Open and read " target))
                           (when label (format " (%s)" label)))))
      ;; While choosing a recipient, the item may have changed or the agent
      ;; may have exited or moved to another workspace.
      (unless (and (equal row (rsr/agent-attachments--row-on-db db id))
                   (eql workspace (rsr/agent-attachments--owner-workspace owner)))
        (user-error "The inbox item or recipient changed; try again"))
      (unless (rsr/agent-sessions--prompt-agent-p entry)
        (user-error "%s is not running; start it, or dismiss" (or (plist-get entry :title) (cdr owner))))
      (rsr/agent-sessions--terminal-send (plist-get (plist-get entry :session) :buffer)
                                        (replace-regexp-in-string "[[:cntrl:]]+" " " prompt))
      (with-sqlite-transaction db
        ;; Sending may wait for keel; do not overwrite an edit or attach to
        ;; a recipient that moved while the prompt was being delivered.
        (unless (and (equal row (rsr/agent-attachments--row-on-db db id))
                     (eql workspace (rsr/agent-attachments--owner-workspace owner)))
          (user-error "Read instruction sent, but the inbox item or recipient changed"))
        (plist-put row :category 'attachment)
        (plist-put row :read-at (number-to-string (rsr/agent-sessions--now)))
        (rsr/agent-attachments--relocate db row owner workspace))
      (rsr/agent-attachments--changed))))

(provide 'agent-attachments)
;;; agent-attachments.el ends here
