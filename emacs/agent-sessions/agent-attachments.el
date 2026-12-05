;;; agent-attachments.el --- Persistent workspace attachments -*- lexical-binding: t; -*-

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'org)
(require 'ol)
(require 'agent-workspace)
(require 'agent-sessions-terminals)

(declare-function rsr/agent-sessions--prompt-agent-p "agent-sessions" (entry))
(declare-function rsr/agent-sessions--open-url "agent-sessions-shared" (url kind &optional linear-fn))
(declare-function rsr/agent-sessions--org-follow-link "agent-sessions-commands" (link &optional arg))
(declare-function rsr/agent-sessions--show-terminal "agent-sessions-display" (buf &optional display single))
(declare-function rsr/agent-sessions--session-title "agent-sessions-terminals" (session))
(declare-function rsr/agent-sessions--refresh-if-visible "agent-sessions-base" (&optional skip))
(declare-function rsr/agent-sessions--session-for-agent-id "agent-sessions-base" (id))
(declare-function rsr/agent-sessions--parse-session-link "agent-sessions-commands" (link))
(declare-function rsr/agent-sessions--buffer-for-agent-session "agent-sessions-commands" (session-id))
(declare-function rsr/agent-sessions--folder "agent-sessions-store" (id))
(declare-function rsr/agent-sessions--live-entries "agent-sessions-terminals" ())
(declare-function rsr/agent-keel--workspace-member-key "agent-sessions-keel" (owner-id &optional agent-sid))
(declare-function rsr/agent-workflow--open-dir "agent-workflow" (kind dir))
(declare-function rsr/agent-workflow--select-main-window "agent-workflow" ())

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
the views of shared files and registered folders it draws are cached."
  (setq rsr/agent-sessions--shared-files nil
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

(defun rsr/agent-attachments--agent-prefix (target)
  "The part of an `agent-session:' TARGET that names the agent, or nil.
That is the link up to its directory: the same agent seen from another
directory is the same thing."
  (when-let* (((string-prefix-p "agent-session:" target))
              (parts (rsr/agent-sessions--parse-session-link target)))
    (format "agent-session:%s::%s::" (nth 0 parts) (nth 1 parts))))

(defun rsr/agent-attachments--find (db owner target category)
  "The row of OWNER and CATEGORY that is the thing TARGET names, or nil.
The target itself, else for an agent the same agent from another directory."
  (let ((prefix (rsr/agent-attachments--agent-prefix target)))
    (car (rsr/agent-attachments--select
          db (if prefix
                 "WHERE a.owner_kind = ? AND a.owner_key = ? AND a.category = ?
                    AND substr(a.target, 1, ?) = ? ORDER BY (a.target = ?) DESC, a.id"
               "WHERE a.owner_kind = ? AND a.owner_key = ? AND a.target = ? AND a.category = ?")
          (if prefix
              (list (symbol-name (car owner)) (cdr owner) (symbol-name category)
                    (length prefix) prefix target)
            (list (symbol-name (car owner)) (cdr owner) target (symbol-name category)))))))

(defun rsr/agent-attachments--attach (owner kind target &optional label category from-key)
  "Attach canonical TARGET of KIND to OWNER; return (:id ID :result RESULT).
CATEGORY defaults to `attachment'.  Re-sending an inbox row makes it unread.
RESULT is `added', `kept' (the thing was there), `relabelled', or `retyped':
the thing was there as another kind, which is now KIND, the last word on what
it is (a folder attached as a file, then registered as a plan folder)."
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
            (let* ((id (plist-get row :id))
                   (relabel (and label (or (not (plist-get row :label))
                                           (plist-get row :label-generated))))
                   (retype (not (eq kind (plist-get row :kind)))))
              (when retype
                (sqlite-execute db "UPDATE attachments SET kind = ? WHERE id = ?"
                                (list (symbol-name kind) id)))
              ;; The same agent from another directory: the row keeps the newest.
              (unless (equal (plist-get row :target) target)
                (sqlite-execute db "UPDATE attachments SET target = ? WHERE id = ?"
                                (list target id)))
              (when relabel
                (sqlite-execute db "UPDATE attachments SET label = ?, label_generated = 0 WHERE id = ?"
                                (list label id)))
              (when (eq category 'inbox)
                (sqlite-execute db "UPDATE attachments SET read_at = NULL, updated_at = ? WHERE id = ?"
                                (list now id)))
              (list :id id :result (cond (retype 'retyped) (relabel 'relabelled) (t 'kept))))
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

(defun rsr/agent-attachments--unread-table ()
  "Return a hash of owner cons to its unread inbox count, for every owner, in one query."
  (let ((table (make-hash-table :test 'equal)))
    (pcase-dolist (`(,kind ,key ,count)
                   (sqlite-select (rsr/agent-sessions--db)
                                  "SELECT owner_kind, owner_key, COUNT(*) FROM attachments
                                    WHERE category = 'inbox' AND read_at IS NULL
                                    GROUP BY owner_kind, owner_key"))
      (puthash (cons (intern kind) key) count table))
    table))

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

;;;; Kinds: recognising, canonical targets, opening, missing

;; One descriptor per kind of thing that can be attached.  The letters are the
;; keys of `rsr/agent-jump-map': lowercase finds a kind, uppercase attaches one.
;; The classifier, the pickers and the opener are the only code that knows
;; what a kind is; everything else asks the registry.

(defun rsr/agent-attachments--plans-dir ()
  "The Plans folder, as a directory name (PLANS_DIR in the config file)."
  (file-name-as-directory (rsr/agent-sessions--config-default "PLANS_DIR")))

(defun rsr/agent-attachments--notes-dir ()
  "The Notes folder, as a directory name (NOTES_DIR in the config file)."
  (file-name-as-directory (rsr/agent-sessions--config-default "NOTES_DIR")))

(defun rsr/agent-attachments--split-stored (string)
  "(LINK . DESCRIPTION) of STRING, an Org link with or without brackets."
  (if (string-match (concat "\\`" org-link-bracket-re "\\'") string)
      (cons (match-string 1 string) (match-string 2 string))
    (list string)))

(defun rsr/agent-attachments--link-file (link)
  "(PATH . SEARCH) of a `file:' LINK, PATH expanded; nil for other links."
  (when (string-match "\\`file:\\(.*?\\)\\(?:::\\(.*\\)\\)?\\'" link)
    (cons (expand-file-name (match-string 1 link)) (match-string 2 link))))

(defun rsr/agent-attachments--normalise (link)
  "LINK as it is stored: a `file:' link expanded, a directory ending in a
slash, and its search kept only when it names an Org heading."
  (pcase (rsr/agent-attachments--link-file link)
    (`(,path . ,search)
     (concat "file:"
             (if (or (string-suffix-p "/" path)
                     (and (not (file-remote-p path)) (file-directory-p path)))
                 (file-name-as-directory path)
               path)
             (and search (string-match-p "\\`[*#]" search) (concat "::" search))))
    (_ link)))

(defun rsr/agent-attachments--link-path (link)
  "The local file a LINK names, or nil: a `file:' path, or an `orgit' repository."
  (cond ((string-prefix-p "file:" link) (car (rsr/agent-attachments--link-file link)))
        ((string-match "\\`orgit\\(?:-[a-z]+\\)?:\\(.*?\\)\\(?:::.*\\)?\\'" link)
         (expand-file-name (match-string 1 link)))))

(defun rsr/agent-attachments--under-p (path dir)
  "Non-nil when the local PATH is DIR or inside it."
  (and path dir (not (file-remote-p path))
       (string-prefix-p (file-name-as-directory (file-truename (expand-file-name dir)))
                        (file-name-as-directory (file-truename (expand-file-name path)))
                        )))

(defun rsr/agent-attachments--heading-p (link)
  "Non-nil when LINK names an Org heading."
  (or (string-prefix-p "id:" link)
      (string-match-p "\\`[*#]" (or (cdr (rsr/agent-attachments--link-file link)) ""))))

(defun rsr/agent-attachments--todo-here-p ()
  "Non-nil when point is in an Org heading with a TODO keyword."
  (and (derived-mode-p 'org-mode)
       (not (org-before-first-heading-p))
       (save-excursion (org-back-to-heading t) (org-get-todo-state))
       t))

(defun rsr/agent-attachments--todo-heading-p (link)
  "Non-nil when the Org heading LINK names has a TODO keyword.
An `id:' link is looked up in the Org id files, else read where point is,
the heading it was just stored from; a file link's heading is searched in
the buffer visiting the file, else in the file."
  (cond
   ((string-prefix-p "id:" link)
    (or (when-let ((m (ignore-errors (org-id-find (substring link 3) 'marker))))
          (prog1 (with-current-buffer (marker-buffer m)
                   (save-excursion (goto-char m) (rsr/agent-attachments--todo-here-p)))
            (set-marker m nil)))
        (rsr/agent-attachments--todo-here-p)))
   (t
    (pcase (rsr/agent-attachments--link-file link)
      (`(,path . ,(and search (guard (string-prefix-p "*" search))))
       (when (and (not (file-remote-p path)) (file-readable-p path))
         (let ((find (lambda ()
                       (save-excursion
                         (goto-char (point-min))
                         (when (re-search-forward
                                (format org-complex-heading-regexp-format
                                        (regexp-quote (substring search 1)))
                                nil t)
                           (rsr/agent-attachments--todo-here-p))))))
           (if-let ((buf (find-buffer-visiting path)))
               (with-current-buffer buf (org-with-wide-buffer (funcall find)))
             (with-temp-buffer
               (insert-file-contents path)
               (delay-mode-hooks (org-mode))
               (funcall find))))))))))

(defun rsr/agent-attachments--area-file-p (path)
  "Non-nil when PATH is a project file of an Area: `Areas/<Area>/<file>' under
the Notes folder, but not the Area's hub `<Area>/<Area>.org'."
  (let* ((areas (expand-file-name "Areas/" (rsr/agent-attachments--notes-dir)))
         (full (and path (not (file-remote-p path)) (file-truename (expand-file-name path))))
         (areas (file-truename areas))
         (area-file (and full (string-prefix-p (file-name-as-directory areas) full)
                         (substring full (length (file-name-as-directory areas))))))
    (and area-file
         (string-match-p "\\`[^/]+/." area-file)
         (not (string-match-p "\\`\\([^/]+\\)/\\1\\.[^/]*\\'" area-file)))))

(defun rsr/agent-attachments--at-point-plan (link)
  (rsr/agent-attachments--under-p (rsr/agent-attachments--link-path link)
                                  (rsr/agent-attachments--plans-dir)))

(defun rsr/agent-attachments--checkout-kind-of (link)
  "`codebase' or `worktree' when LINK is `file:' of, or `orgit:' at, a checkout root."
  (when (or (string-prefix-p "file:" link) (string-prefix-p "orgit:" link))
    (when-let ((path (rsr/agent-attachments--link-path link)))
      (unless (or (file-remote-p path) (string-search "::" link 5))
        (rsr/agent-sessions--checkout-kind path)))))

(defun rsr/agent-attachments--at-point-codebase (link)
  (eq 'codebase (rsr/agent-attachments--checkout-kind-of link)))

(defun rsr/agent-attachments--at-point-worktree (link)
  (eq 'worktree (rsr/agent-attachments--checkout-kind-of link)))

(defun rsr/agent-attachments--at-point-agent (link)
  (string-prefix-p "agent-session:" link))

(defun rsr/agent-attachments--at-point-terminal (link)
  (string-prefix-p "agent-terminal:" link))

(defun rsr/agent-attachments--at-point-agenda (link)
  (or (and (rsr/agent-attachments--heading-p link)
           (rsr/agent-attachments--todo-heading-p link))
      (and (string-prefix-p "file:" link)
           (rsr/agent-attachments--area-file-p (rsr/agent-attachments--link-path link)))))

(defun rsr/agent-attachments--at-point-note (link)
  (or (rsr/agent-attachments--heading-p link)
      (rsr/agent-attachments--under-p (rsr/agent-attachments--link-path link)
                                      (rsr/agent-attachments--notes-dir))))

(defun rsr/agent-attachments--at-point-issue (link)
  (string-match-p "\\`https?://linear\\.app/[^/]+/issue/" link))

(defun rsr/agent-attachments--at-point-pr (link)
  (string-match-p "\\`https?://\\(?:www\\.\\)?github\\.com/[^/]+/[^/]+/pull/" link))

(defun rsr/agent-attachments--at-point-file (link)
  (or (string-prefix-p "file:" link) (string-match-p "\\`orgit" link)))

(defun rsr/agent-attachments--at-point-other (_link) t)

;; Pickers are Task 18's: each is `rsr/agent-attachments--pick-KIND'.

(defconst rsr/agent-attachments-kinds
  (mapcar
   (pcase-lambda (`(,kind ,key ,label))
     (let ((name (symbol-name kind)))
       (list :kind kind :key key :label label
             :at-point (intern (format "rsr/agent-attachments--at-point-%s" name))
             :pick (intern (format "rsr/agent-attachments--pick-%s" name))
             :open (intern (format "rsr/agent-attachments--open-%s" name))
             :missing-p (intern (format "rsr/agent-attachments--missing-%s-p" name)))))
   '((plan "p" "plan") (codebase "c" "codebase") (worktree "w" "worktree")
     (agent "a" "agent") (terminal "t" "terminal") (agenda "g" "agenda")
     (note "n" "note") (issue "i" "issue") (pr "r" "pull request")
     (file "f" "file") (other "o" "other")))
  "The kinds of thing that can be attached, in the order of the keys, each a
plist (:kind SYMBOL :key STRING :label STRING :at-point FN :pick FN :open FN
:missing-p FN).  :at-point takes an Org link and says whether it is of the
kind, :pick takes (OWNER) and reads one, :open takes a row and opens it,
:missing-p takes a row and says whether its target is gone.")

(defun rsr/agent-attachments--kind (kind)
  "The registry's plist of KIND, a symbol, or nil."
  (seq-find (lambda (k) (eq (plist-get k :kind) kind)) rsr/agent-attachments-kinds))

(defun rsr/agent-attachments--classify (link &optional label)
  "Classify LINK, an Org link with or without brackets, as (:kind :target :label).
The kind is that of the first entry of `rsr/agent-attachments-kinds' whose
:at-point accepts it; the target is the canonical spelling, so two spellings
of one thing give one attachment.  LABEL, else the link's description, else nil.
An `orgit:' link to a checkout's root is that root's `file:' link."
  (let* ((split (rsr/agent-attachments--split-stored link))
         (link (rsr/agent-attachments--normalise (car split)))
         (label (or label (cdr split)))
         (kind (plist-get (seq-find (lambda (k) (funcall (plist-get k :at-point) link))
                                    rsr/agent-attachments-kinds)
                          :kind))
         (target (if (and (memq kind '(codebase worktree)) (string-prefix-p "orgit:" link))
                     (concat "file:" (rsr/agent-sessions--canonical-path
                                      (rsr/agent-attachments--link-path link)))
                   link)))
    (list :kind kind :target (rsr/agent-attachments--canonical kind target)
          :label (if (and (memq kind '(codebase worktree)) label
                          (string-suffix-p " (magit-status)" label))
                     (rsr/agent-attachments--checkout-label kind target)
                   label))))

(defun rsr/agent-attachments--checkout-label (kind target)
  "The label of the checkout the `file:' TARGET names: its repository's name for
a KIND `codebase', its folder and branch for a `worktree'."
  (let ((dir (car (rsr/agent-attachments--file-parts target))))
    (if (eq kind 'codebase)
        (rsr/agent-sessions--repo-name dir)
      (rsr/agent-attachments--worktree-label
       dir (let ((b (rsr/agent-sessions--head-branch dir))) (and (stringp b) b))))))

;;;; What is at point

(defun rsr/agent-attachments--terminal-buffer (key)
  "The live terminal buffer a shell's durable KEY names, or nil.
\"keel:ID\" is the keel owner's terminal ID, which outlives a restart; any
other key is a terminal id."
  (let ((buf (if (string-prefix-p "keel:" key)
                 (rsr/agent-keel--buffer-for-owner-id (substring key 5))
               (gethash key rsr/agent-session-id->buffer))))
    (and (buffer-live-p buf) buf)))

(defun rsr/agent-attachments--session-target (session)
  "The Org link naming SESSION: `agent-session:' for an agent, `agent-terminal:'
for a shell, or nil without enough to build one."
  (let* ((sid (plist-get session :agent-session-id))
         (buf (plist-get session :buffer))
         (path (or (plist-get session :worktree-path)
                   (and (buffer-live-p buf) (buffer-local-value 'default-directory buf)))))
    (if sid
        (and path (format "agent-session:%s::%s::%s" (plist-get session :agent-type) sid
                          (file-name-as-directory path)))
      (when-let ((key (rsr/agent-workspace--session-key session)))
        (concat "agent-terminal:" key)))))

(defun rsr/agent-attachments--session-thing (session &optional title)
  "(:kind :target :label) of SESSION, an agent or a shell, or nil."
  (when-let ((target (rsr/agent-attachments--session-target session)))
    (list :kind (if (plist-get session :agent-session-id) 'agent 'terminal)
          :target target
          :label (or title (rsr/agent-sessions--session-title session)
                     (let ((buf (plist-get session :buffer)))
                       (and (buffer-live-p buf) (buffer-name buf)))))))

(defun rsr/agent-attachments--row-session (id)
  "(SESSION . TITLE) of dashboard row ID: a live session, else the stand-in of
a not-running row; nil when it is neither."
  (if-let ((session (rsr/agent-sessions--session-for-id id)))
      (cons session nil)
    (when-let ((lost (seq-find (lambda (e) (equal (plist-get e :id) id))
                               (rsr/agent-keel-lost-entries))))
      (cons (plist-get lost :session) (plist-get lost :title)))))

(defun rsr/agent-attachments--dashboard-thing ()
  "What the dashboard or working-view line at point is: the agent or shell of a
row, the home codebase of a workspace heading; nil on a folder heading."
  (let ((section (magit-current-section)) thing done)
    (while (and section (not done))
      (let ((value (oref section value)))
        (pcase (oref section type)
          ('rsr/agent-session-row
           (setq done t
                 thing (pcase (rsr/agent-attachments--row-session value)
                         (`(,session . ,title)
                          (rsr/agent-attachments--session-thing session title)))))
          ('rsr/agent-session-folder (setq done t))
          ('rsr/agent-session-workspace
           (setq done t)
           (let ((workspace (rsr/agent-workspace--get (if (consp value) (plist-get value :id) value))))
             (when-let ((home (plist-get workspace :home)))
               (setq thing (list :kind 'codebase :target (concat "file:" home)
                                 :label (plist-get workspace :name))))))))
      (setq section (oref section parent)))
    thing))

(defun rsr/agent-attachments--stored-thing ()
  "What `org-store-link' makes of the cursor, classified, or nil.
`org-stored-links' is left alone."
  (when-let ((stored (condition-case nil (org-store-link nil) (user-error nil))))
    (rsr/agent-attachments--classify stored)))

(defun rsr/agent-attachments--thing-at-point ()
  "The thing the cursor is on, as (:kind K :target T :label L), or nil.
On a dashboard or working-view line, the agent or shell of a row and the home
codebase of a workspace heading (a folder heading is nothing); in a terminal,
its agent or shell; anywhere else what `org-store-link' stores, classified."
  (cond
   ((derived-mode-p 'rsr/agent-sessions-mode) (rsr/agent-attachments--dashboard-thing))
   ((and rsr/agent-session-id
         (let ((session (rsr/agent-sessions--session-for-id rsr/agent-session-id)))
           (and session (rsr/agent-attachments--session-thing session)))))
   (t (rsr/agent-attachments--stored-thing))))

;;;; Missing

(defun rsr/agent-attachments--target-gone-p (row)
  "Non-nil when ROW's target is a local file that does not exist."
  (pcase (rsr/agent-attachments--file-parts (plist-get row :target))
    (`(,path . ,_) (and (not (file-remote-p path)) (not (file-exists-p path))))))

(dolist (kind '(plan codebase worktree agenda note file))
  (defalias (intern (format "rsr/agent-attachments--missing-%s-p" kind))
    #'rsr/agent-attachments--target-gone-p
    "Non-nil when the row's local file or folder is gone."))

(dolist (kind '(issue pr other))
  (defalias (intern (format "rsr/agent-attachments--missing-%s-p" kind)) #'ignore
    "Nothing is missing: the target is a link, which is not checked."))

(defun rsr/agent-attachments--missing-terminal-p (row)
  "Non-nil when ROW's `agent-terminal:' id has no live buffer."
  (not (rsr/agent-attachments--terminal-buffer
        (string-remove-prefix "agent-terminal:" (plist-get row :target)))))

(defun rsr/agent-attachments--missing-agent-p (row)
  "Non-nil when ROW's `agent-session:' agent is neither live nor in the log."
  (let ((sid (nth 1 (rsr/agent-sessions--parse-session-link (plist-get row :target)))))
    (not (and sid
              (or (rsr/agent-sessions--session-for-agent-id sid)
                  (rsr/agent-keel-lost-for-agent sid)
                  (sqlite-select (rsr/agent-sessions--db)
                                 "SELECT 1 FROM sessions WHERE agent_sid = ? LIMIT 1"
                                 (list sid)))))))

(defun rsr/agent-attachments--missing-p (row)
  "Non-nil when the target of attachment ROW is gone.
A local file that does not exist, a terminal with no live buffer, an agent
neither live nor in the session log.  A link (issue, pull request, other) is
never checked, and a remote file is not connected to."
  (when-let ((kind (rsr/agent-attachments--kind (plist-get row :kind))))
    (and (funcall (plist-get kind :missing-p) row) t)))

;;;; Opening

(defun rsr/agent-attachments--open-org (target)
  "Follow Org link TARGET in the selected window, files with `find-file'.
Not Org's other-window default, so C-x 4 4 and C-x 5 5 decide."
  (require 'agent-workflow)
  (rsr/agent-workflow--select-main-window)
  (let ((org-link-frame-setup (cons '(file . find-file) org-link-frame-setup)))
    (org-link-open-from-string target)))

(defun rsr/agent-attachments--open-folder (kind target)
  "Open the directory TARGET names as KIND: Magit for a checkout, else Dired.
Return nil when TARGET is not a directory."
  (let ((path (car (rsr/agent-attachments--file-parts target))))
    (when (and path (string-suffix-p "/" path))
      (require 'agent-workflow)
      (rsr/agent-workflow--open-dir (if (memq kind '(codebase worktree)) "code" "plans") path)
      t)))

(defun rsr/agent-attachments--open-plan (row)
  (or (rsr/agent-attachments--open-folder 'plan (plist-get row :target))
      (rsr/agent-attachments--open-org (plist-get row :target))))

(defun rsr/agent-attachments--open-codebase (row)
  (or (rsr/agent-attachments--open-folder 'codebase (plist-get row :target))
      (rsr/agent-attachments--open-org (plist-get row :target))))

(defalias 'rsr/agent-attachments--open-worktree #'rsr/agent-attachments--open-codebase)

(defun rsr/agent-attachments--open-agent (row)
  "Show the one live terminal of ROW's agent, never its keel split set (R5);
resume the agent when it has no live terminal."
  (let* ((target (plist-get row :target))
         (sid (nth 1 (rsr/agent-sessions--parse-session-link target)))
         (buf (and sid (rsr/agent-sessions--buffer-for-agent-session sid))))
    (if (buffer-live-p buf)
        (rsr/agent-sessions--show-terminal buf nil t)
      (rsr/agent-sessions--org-follow-link target))))

(defun rsr/agent-attachments--open-terminal (row)
  (let ((buf (rsr/agent-attachments--terminal-buffer
              (string-remove-prefix "agent-terminal:" (plist-get row :target)))))
    (unless buf (user-error "That terminal is gone"))
    (rsr/agent-sessions--show-terminal buf nil t)))

(defun rsr/agent-attachments--open-issue (row)
  (rsr/agent-sessions--open-url (plist-get row :target) 'issue))

(defun rsr/agent-attachments--open-pr (row)
  (rsr/agent-sessions--open-url (plist-get row :target) 'pr))

(defun rsr/agent-attachments--open-agenda (row)
  (rsr/agent-attachments--open-org (plist-get row :target)))

(defalias 'rsr/agent-attachments--open-note #'rsr/agent-attachments--open-agenda)
(defalias 'rsr/agent-attachments--open-file #'rsr/agent-attachments--open-agenda)

(defun rsr/agent-attachments--open-other (row)
  (let ((target (plist-get row :target)))
    (if (string-match-p "\\`https?://" target)
        (browse-url target)
      (rsr/agent-attachments--open-org target))))

(defun rsr/agent-attachments--open (row)
  "Open attachment ROW by its kind; non-nil when something opened.
The workspace screen is saved first, a missing target opens nothing and says
so, and the visit is stamped after a successful open (`visited_at', and
`read_at' for an unread inbox row): a refused or quit open stamps none.  A
derived row, with no id, stamps nothing.  Opening a session lands in its
workspace by the usual landing rule and restores no screen."
  (let ((kind (rsr/agent-attachments--kind (plist-get row :kind))))
    (cond
     ((null kind) (user-error "Unknown kind: %s" (plist-get row :kind)))
     ((rsr/agent-attachments--missing-p row)
      (message "Missing: %s" (plist-get row :target))
      nil)
     (t
      (rsr/agent-workspace--before-jump)
      (funcall (plist-get kind :open) row)
      (when-let ((id (plist-get row :id)))
        (let ((now (rsr/agent-sessions--now)))
          (rsr/agent-attachments--set id 'visited_at now)
          (when (and (eq (plist-get row :category) 'inbox) (null (plist-get row :read-at)))
            (rsr/agent-attachments--set id 'read_at now))))
      t))))

;;;; Pickers

;; One per kind, each reading one thing with `completing-read' or a file
;; prompt, grouped as `rsr/agent-attachments--read' groups.  Each ends in the
;; classifier, so a picked thing has the shape and identity of one captured at
;; point; the picker's own kind stays, as the user asked for it.

(declare-function rsr/agent-workflow--tasks "agent-workflow" ())
(declare-function magit-list-repos "magit-repos")
(declare-function org-roam-node-read "org-roam")
(declare-function org-roam-node-id "org-roam")
(declare-function org-roam-node-title "org-roam")
(defvar projectile-known-projects)
(defvar magit-repository-directories)
(defvar rsr/agent-workflow-plans-directory)

(defun rsr/agent-attachments--read (prompt groups &optional annotate default)
  "The VALUE chosen among GROUPS, each (NAME . ((LINE . VALUE) ...)).
A line repeated in a later group gets \" (N)\"; ANNOTATE maps a VALUE to its
annotation.  The line of DEFAULT, a VALUE, is listed first and is what RET
on empty input takes."
  (let ((count (make-hash-table :test #'equal))
        lines)
    (pcase-dolist (`(,name . ,alist) groups)
      (pcase-dolist (`(,line . ,value) alist)
        (let ((n (puthash line (1+ (gethash line count 0)) count)))
          (push (list (if (= n 1) line (format "%s (%d)" line n)) name value) lines))))
    (setq lines (nreverse lines))
    (let* ((first (and default (seq-find (lambda (l) (equal (nth 2 l) default)) lines)))
           (lines (if first (cons first (remq first lines)) lines))
           (metadata
             `(metadata (category . agent-attachments)
                        (group-function
                         . ,(lambda (line transform)
                              (if transform line (nth 1 (assoc line lines)))))
                        (annotation-function
                         . ,(lambda (line)
                              (if annotate (funcall annotate (nth 2 (assoc line lines))) "")))
                        (display-sort-function . identity)
                        (cycle-sort-function . identity))))
      (nth 2 (assoc (completing-read
                     prompt
                     (lambda (string pred action)
                       (if (eq action 'metadata) metadata
                         (complete-with-action action lines string pred)))
                     nil t nil nil (car first))
                    lines)))))

(defun rsr/agent-attachments--thing (kind link &optional label)
  "LINK classified, but of KIND, as asked for; nil for an empty LINK."
  (unless (string-empty-p (string-trim (or link "")))
    (plist-put (rsr/agent-attachments--classify link label) :kind kind)))

(defun rsr/agent-attachments--owner-home (owner)
  "The home repository of OWNER's workspace, or nil."
  (when-let ((id (rsr/agent-attachments--owner-workspace owner)))
    (plist-get (rsr/agent-workspace--get id) :home)))

(defun rsr/agent-attachments--owner-session-buffer (owner)
  "The live terminal buffer of session OWNER, or nil."
  (when (eq (car owner) 'session)
    (seq-some (lambda (e)
                (let ((session (plist-get e :session)))
                  (and (member (cdr owner) (rsr/agent-sessions--member-keys session))
                       (buffer-live-p (plist-get session :buffer))
                       (plist-get session :buffer))))
              (rsr/agent-sessions--live-entries))))

(defun rsr/agent-attachments--owner-directory (owner)
  "Where a file picker for OWNER starts: the session's directory, the home of
the folder's or workspace's repository, else `~/'."
  (file-name-as-directory
   (or (when-let ((buf (rsr/agent-attachments--owner-session-buffer owner)))
         (buffer-local-value 'default-directory buf))
       (rsr/agent-attachments--owner-home owner)
       "~/")))

(defun rsr/agent-attachments--worktrees (main)
  "The linked worktrees of main checkout MAIN, as (DIR . BRANCH) conses.
Read from MAIN/.git/worktrees/*/gitdir; no process runs, and a remote MAIN has none."
  (let ((admin (and main (not (file-remote-p main))
                    (expand-file-name ".git/worktrees/" main))))
    (when (and admin (file-directory-p admin))
      (delq nil
            (mapcar (lambda (entry)
                      (let ((file (expand-file-name "gitdir" entry)))
                        (when (file-readable-p file)
                          (let ((dir (file-name-directory
                                      (string-trim (with-temp-buffer
                                                     (insert-file-contents file)
                                                     (buffer-string))))))
                            (when (file-directory-p dir)
                              (cons (rsr/agent-sessions--canonical-path dir)
                                    (let ((branch (rsr/agent-sessions--head-branch dir)))
                                      (and (stringp branch) branch))))))))
                    (directory-files admin t "\\`[^.]"))))))

(defun rsr/agent-attachments--pick-plan (_owner)
  "Read a task folder of the Plans folder, or any file."
  (require 'agent-workflow)
  (let* ((plans (file-name-as-directory rsr/agent-workflow-plans-directory))
         (choice (rsr/agent-attachments--read
                  "Plan: "
                  (list (cons "task" (mapcar (lambda (task) (cons task task))
                                             (rsr/agent-workflow--tasks)))
                        (cons "other" '(("[a file…]" . :file)))))))
    (if (eq choice :file)
        (rsr/agent-attachments--thing
         'plan (concat "file:" (expand-file-name (read-file-name "Plan file: " plans nil t))))
      (rsr/agent-attachments--thing
       'plan (concat "file:" (file-name-as-directory (expand-file-name choice plans))) choice))))

(defun rsr/agent-attachments--code-candidates ()
  "Repositories to offer as a codebase, each once, as main checkouts.
Projectile's known projects, magit's `magit-repository-directories' scan, the
repositories of sessions on the dashboard, every codebase or worktree
attached anywhere, and the home of every live workspace; a linked worktree is
offered as its main checkout and a directory outside git not at all."
  (let (dirs)
    (dolist (dir (bound-and-true-p projectile-known-projects))
      (push dir dirs))
    (when (and (bound-and-true-p magit-repository-directories)
               (require 'magit-repos nil t))
      (dolist (dir (magit-list-repos)) (push dir dirs)))
    (maphash (lambda (_id session)
               (when-let* ((root (plist-get session :repo-root)))
                 (push root dirs)))
             rsr/agent-sessions)
    (dolist (row (sqlite-select (rsr/agent-sessions--db)
                                "SELECT DISTINCT target FROM attachments
                                  WHERE kind IN ('codebase', 'worktree') AND target LIKE 'file:%'"))
      (when-let ((path (car (rsr/agent-attachments--file-parts (car row)))))
        (push path dirs)))
    (dolist (workspace (rsr/agent-workspace--live))
      (when-let ((home (plist-get workspace :home))) (push home dirs)))
    (let (mains)
      (dolist (dir (nreverse dirs))
        (when-let* ((dir (file-name-as-directory (expand-file-name dir)))
                    ((not (file-remote-p dir)))
                    ((file-directory-p dir))
                    (main (nth 3 (rsr/agent-sessions--checkout dir))))
          (cl-pushnew (rsr/agent-sessions--canonical-path main) mains :test #'equal)))
      (nreverse mains))))

(defun rsr/agent-attachments--pick-codebase (_owner)
  "Read a repository, as its main checkout, or any path."
  (let ((choice (rsr/agent-attachments--read
                 "Codebase: "
                 (list (cons "repository"
                             (mapcar (lambda (main)
                                       (cons (format "%s  %s" (rsr/agent-sessions--repo-name main)
                                                     (abbreviate-file-name main))
                                             main))
                                     (rsr/agent-attachments--code-candidates)))
                       (cons "other" '(("[a path…]" . :path)))))))
    (let ((dir (if (eq choice :path)
                   (read-directory-name "Codebase: " nil nil t)
                 choice)))
      (rsr/agent-attachments--thing
       'codebase (concat "file:" (file-name-as-directory (expand-file-name dir)))
       (rsr/agent-sessions--repo-name (file-name-as-directory (expand-file-name dir)))))))

(defun rsr/agent-attachments--pick-worktree (owner)
  "Read a linked worktree of OWNER's workspace's repository.
With no repository, the codebase is asked first."
  (when-let ((main (or (rsr/agent-attachments--owner-home owner)
                       (when-let ((thing (rsr/agent-attachments--pick-codebase owner)))
                         (car (rsr/agent-attachments--file-parts (plist-get thing :target)))))))
    (let ((worktrees (rsr/agent-attachments--worktrees main)))
      (unless worktrees (user-error "No linked worktree in %s" (abbreviate-file-name main)))
      (let ((dir (rsr/agent-attachments--read
                  "Worktree: "
                  (list (cons (rsr/agent-sessions--repo-name main)
                              (mapcar (lambda (wt)
                                        (let ((folder (file-name-nondirectory
                                                       (directory-file-name (car wt)))))
                                          (cons (if (cdr wt) (format "%s (%s)" folder (cdr wt)) folder)
                                                (car wt))))
                                      worktrees))))))
        (rsr/agent-attachments--thing
         'worktree (concat "file:" dir)
         (file-name-nondirectory (directory-file-name dir)))))))

(defun rsr/agent-attachments--pick-session (owner which)
  "Read a live agent, shell or either (WHICH `agent', `terminal' or `both').
OWNER itself, and a terminal that is not running, are never offered."
  (let (groups)
    (dolist (entry (rsr/agent-sessions--live-entries))
      (let* ((session (plist-get entry :session))
             (keys (rsr/agent-sessions--member-keys session))
             (agent (and (plist-get session :agent-session-id) t)))
        (unless (or (plist-get entry :lost)
                    (and (eq (car owner) 'session) (member (cdr owner) keys))
                    (not (or (eq which 'both) (eq agent (eq which 'agent)))))
          (when-let ((target (rsr/agent-attachments--session-target session)))
            (let* ((member (and keys (rsr/agent-workspace--member (car keys))))
                   (workspace (plist-get (and member (rsr/agent-workspace--get
                                                      (plist-get member :workspace-id)))
                                         :name))
                   (title (or (plist-get entry :title) (rsr/agent-sessions--session-title session)
                              (buffer-name (plist-get session :buffer))))
                   (cell (cons (format "%s%s" title (if agent "" "  (shell)"))
                               (list target title)))
                   (group (or workspace "(no workspace)")))
              (if-let ((existing (assoc group groups)))
                  (setcdr (last existing) (list cell))
                (push (list group cell) groups)))))))
    (unless groups (user-error "No live %s to attach" (if (eq which 'both) "agent or shell" (symbol-name which))))
    (pcase (rsr/agent-attachments--read "Attach: " (nreverse groups))
      (`(,target ,title) (rsr/agent-attachments--classify target title)))))

(defun rsr/agent-attachments--pick-agent (owner)
  (rsr/agent-attachments--pick-session owner 'agent))

(defun rsr/agent-attachments--pick-terminal (owner)
  (rsr/agent-attachments--pick-session owner 'terminal))

(defun rsr/agent-attachments--pick-agenda (_owner)
  "Read a TODO heading of `org-agenda-files'; its link is stored at the heading."
  (let (candidates)
    (dolist (file (org-agenda-files))
      (when (file-readable-p file)
        (let ((buf (find-file-noselect file t)))
          (with-current-buffer buf
            (org-with-wide-buffer
             (org-map-entries
              (lambda ()
                (push (cons (format "%s / %s" (file-name-nondirectory file)
                                    (mapconcat #'identity (org-get-outline-path t) " / "))
                            (point-marker))
                      candidates))
              "/!" 'file))))))
    (unless candidates (user-error "No TODO heading in the agenda files"))
    (let* ((marker (rsr/agent-attachments--read
                    "Agenda: " (list (cons "TODO" (nreverse candidates)))))
           (stored (with-current-buffer (marker-buffer marker)
                     (org-with-wide-buffer
                      (goto-char marker)
                      (org-store-link nil)))))
      (rsr/agent-attachments--thing 'agenda (car (rsr/agent-attachments--split-stored stored))
                                    (cdr (rsr/agent-attachments--split-stored stored))))))

(defun rsr/agent-attachments--pick-note (_owner)
  "Read a note: an `org-roam' node when it is loaded, else a file under the Notes folder."
  (if (featurep 'org-roam)
      (let ((node (org-roam-node-read)))
        (rsr/agent-attachments--thing 'note (concat "id:" (org-roam-node-id node))
                                      (org-roam-node-title node)))
    (rsr/agent-attachments--thing
     'note (concat "file:" (expand-file-name
                            (read-file-name "Note: " (rsr/agent-attachments--notes-dir) nil t))))))

(defun rsr/agent-attachments--pick-url (kind prompt what)
  "Read a URL for KIND, which the registry's recogniser must accept as WHAT."
  (let ((url (string-trim (read-string prompt))))
    (unless (string-empty-p url)
      (unless (funcall (plist-get (rsr/agent-attachments--kind kind) :at-point) url)
        (user-error "Not %s: %s" what url))
      (rsr/agent-attachments--thing kind url))))

(defun rsr/agent-attachments--pick-issue (_owner)
  (rsr/agent-attachments--pick-url 'issue "URL: " "a Linear issue URL"))

(defun rsr/agent-attachments--pick-pr (_owner)
  (rsr/agent-attachments--pick-url 'pr "URL: " "a GitHub pull request URL"))

(defun rsr/agent-attachments--pick-file (owner)
  "Read any file or directory, starting at OWNER's directory."
  (let ((path (read-file-name "File: " (rsr/agent-attachments--owner-directory owner))))
    (unless (string-empty-p path)
      (rsr/agent-attachments--thing 'file (concat "file:" (expand-file-name path))))))

(defun rsr/agent-attachments--pick-other (_owner)
  "Read any Org link: a stored one, or one typed."
  (rsr/agent-attachments--thing
   'other (string-trim (completing-read "Link: " (mapcar #'car org-stored-links)))))

(defun rsr/agent-attachments--pick (kind owner)
  "Read one thing of KIND for OWNER through the kind's picker.
Return (:kind :target :label), or nil on \\[keyboard-quit] or an empty answer.
KIND is a registry kind, or `both' for an agent or a shell."
  (condition-case nil
      (funcall (if (eq kind 'both)
                   (lambda (owner) (rsr/agent-attachments--pick-session owner 'both))
                 (or (plist-get (rsr/agent-attachments--kind kind) :pick)
                     (error "Unknown kind: %s" kind)))
               owner)
    (quit nil)))

;;;; The level at point

(defvar-local rsr/agent-attachments--owner nil
  "The owner whose things the list buffer shows, with what is below it.")
(defvar-local rsr/agent-attachments--kind nil
  "The kind the list is narrowed to, or nil for every kind.")
(defvar-local rsr/agent-attachments--category nil
  "The category the list is narrowed to (`attachment' or `inbox'), or nil for both.")

(defvar-local rsr/agent-attachments--history nil
  "The workspace name whose history this buffer lists, or nil in a list of a level.")

(defvar rsr/agent-attachments--entries nil
  "The live entries read for the list being drawn, or nil between draws.")

(defun rsr/agent-attachments--row-key (id)
  "The member key of dashboard row ID, live or not running, or nil."
  (if-let ((session (rsr/agent-sessions--session-for-id id)))
      (rsr/agent-workspace--session-key session)
    (when-let ((lost (rsr/agent-keel-lost-p id)))
      (rsr/agent-keel--workspace-member-key (plist-get lost :owner-id)
                                            (plist-get lost :agent-sid)))))

(defun rsr/agent-attachments--dashboard-level ()
  "The owner of the dashboard or working-view line at point, or nil.
A row is its session, a folder heading its folder, a workspace heading its
workspace; a line outside any of them (the unfiled rows' headingless group
excepted, which is its workspace's) is nil.  The current workspace does not change."
  (let ((section (magit-current-section)) owner)
    (while (and section (not owner))
      (let ((value (oref section value)))
        (setq owner
              (pcase (oref section type)
                ('rsr/agent-session-row
                 (when-let ((key (rsr/agent-attachments--row-key value)))
                   (rsr/agent-attachments--owner 'session key)))
                ('rsr/agent-session-folder
                 (when (integerp value) (rsr/agent-attachments--owner 'folder value)))
                ('rsr/agent-session-workspace
                 (rsr/agent-attachments--owner
                  'workspace (if (consp value) (plist-get value :id) value))))))
      (setq section (oref section parent)))
    owner))

(defun rsr/agent-attachments--current-owner ()
  "The current workspace as an owner, or nil when none is alive."
  (when-let* ((id rsr/agent-workspace-current)
              (row (rsr/agent-workspace--get id))
              ((not (plist-get row :ended-at))))
    (rsr/agent-attachments--owner 'workspace id)))

(defun rsr/agent-attachments--level ()
  "The owner the cursor is at: what a key attaches to and lists.
Inside an agent's or shell's terminal, that session (when it is a member); on
a dashboard or working-view line, that line's row, folder or workspace,
without changing the current workspace; in the attachments list, its owner;
anywhere else the current workspace.  Nil with no workspace alive."
  (or (cond
       ((derived-mode-p 'rsr/agent-sessions-mode) (rsr/agent-attachments--dashboard-level))
       ((derived-mode-p 'rsr/agent-attachments-mode) rsr/agent-attachments--owner)
       (t (when-let ((member (rsr/agent-workspace--buffer-member (current-buffer))))
            (rsr/agent-attachments--owner 'session (plist-get member :key)))))
      (rsr/agent-attachments--current-owner)))

(defun rsr/agent-attachments--folder-ids (workspace-id)
  "The ids of WORKSPACE-ID's folders."
  (mapcar #'car (sqlite-select (rsr/agent-sessions--db)
                               (format "SELECT id FROM %s WHERE workspace_id = ? ORDER BY id"
                                       rsr/agent-workspace--folders-table)
                               (list workspace-id))))

(defun rsr/agent-attachments--folder-member-keys (folder-id)
  "The keys of the members in FOLDER-ID."
  (mapcar #'car (sqlite-select (rsr/agent-sessions--db)
                               "SELECT key FROM members WHERE folder_id = ? ORDER BY rowid"
                               (list folder-id))))

(defun rsr/agent-attachments--below (owner)
  "OWNER, then what is in it: a workspace's folders and members, a folder's members."
  (cons owner
        (pcase (car owner)
          ('workspace
           (let ((id (rsr/agent-attachments--owner-id owner)))
             (append (mapcar (lambda (f) (rsr/agent-attachments--owner 'folder f))
                             (rsr/agent-attachments--folder-ids id))
                     (mapcar (lambda (m) (rsr/agent-attachments--owner 'session (plist-get m :key)))
                             (rsr/agent-workspace--members id)))))
          ('folder
           (mapcar (lambda (key) (rsr/agent-attachments--owner 'session key))
                   (rsr/agent-attachments--folder-member-keys
                    (rsr/agent-attachments--owner-id owner)))))))

(defun rsr/agent-attachments--up (owner)
  "The owner above OWNER: a session's folder, else its workspace; a folder's
workspace; nil for a workspace or a session that is no member."
  (pcase (car owner)
    ('session
     (when-let ((member (rsr/agent-workspace--member (cdr owner))))
       (if-let ((folder (plist-get member :folder-id)))
           (rsr/agent-attachments--owner 'folder folder)
         (rsr/agent-attachments--owner 'workspace (plist-get member :workspace-id)))))
    ('folder
     (when-let ((workspace (rsr/agent-attachments--owner-workspace owner)))
       (rsr/agent-attachments--owner 'workspace workspace)))))

;;;; Naming owners

(defun rsr/agent-attachments--session-entry (key)
  "The dashboard entry of the session whose member key is KEY, or nil."
  (seq-find (lambda (e) (member key (rsr/agent-sessions--member-keys (plist-get e :session))))
            (or rsr/agent-attachments--entries (rsr/agent-sessions--live-entries))))

(defun rsr/agent-attachments--session-name (key)
  "\"agent TITLE\" or \"shell TITLE\" for the session with member key KEY."
  (let* ((entry (rsr/agent-attachments--session-entry key))
         (session (plist-get entry :session))
         (shell (if session
                    (not (plist-get session :agent-session-id))
                  (string-prefix-p "keel:" key)))
         (title (or (plist-get entry :title)
                    (and session (rsr/agent-sessions--session-title session))
                    (caar (sqlite-select (rsr/agent-sessions--db)
                                         "SELECT title FROM sessions WHERE agent_sid = ?
                                           AND title IS NOT NULL AND title != '' ORDER BY id DESC LIMIT 1"
                                         (list key)))
                    key)))
    (format "%s %s" (if shell "shell" "agent") title)))

(defun rsr/agent-attachments--folder-name (id)
  "The name of folder ID, in a live or an ended workspace, or nil."
  (caar (sqlite-select (rsr/agent-sessions--db)
                       (format "SELECT name FROM %s WHERE id = ?" rsr/agent-workspace--folders-table)
                       (list id))))

(defun rsr/agent-attachments--owner-name (owner)
  "OWNER named alone: \"workspace W\", \"folder F\", \"agent TITLE\"."
  (pcase (car owner)
    ('workspace (format "workspace %s"
                        (or (plist-get (rsr/agent-workspace--get (rsr/agent-attachments--owner-id owner))
                                       :name)
                            (cdr owner))))
    ('folder (format "folder %s" (or (rsr/agent-attachments--folder-name
                                     (rsr/agent-attachments--owner-id owner))
                                    (cdr owner))))
    (_ (rsr/agent-attachments--session-name (cdr owner)))))

(defun rsr/agent-attachments--owner-description (owner)
  "OWNER with what it is in: \"agent A1 in folder F in workspace W\"."
  (let (names)
    (while owner
      (push (rsr/agent-attachments--owner-name owner) names)
      (setq owner (rsr/agent-attachments--up owner)))
    (mapconcat #'identity (nreverse names) " in ")))

(defun rsr/agent-attachments--read-owner (&optional default)
  "Read an owner: a workspace, then a folder or the workspace, then an agent or
the folder.  DEFAULT, an owner, has its workspace and folder preselected."
  (let* ((live (rsr/agent-workspace--live))
         (_ (unless live (user-error "No workspace")))
         (default-ws (and default (rsr/agent-attachments--owner-workspace default)))
         (default-folder (pcase (car default)
                           ('folder default)
                           ('session (when-let ((f (plist-get (rsr/agent-workspace--member (cdr default))
                                                              :folder-id)))
                                       (rsr/agent-attachments--owner 'folder f)))))
         (ws (rsr/agent-attachments--read
              "Workspace: "
              (list (cons "workspace" (mapcar (lambda (w) (cons (plist-get w :name) (plist-get w :id)))
                                              live)))
              nil default-ws))
         (ws-owner (rsr/agent-attachments--owner 'workspace ws))
         (folders (rsr/agent-attachments--folder-ids ws))
         (loose (seq-filter (lambda (m) (null (plist-get m :folder-id)))
                            (rsr/agent-workspace--members ws))))
    (if (not (or folders loose))
        ws-owner
      (let ((choice
             (rsr/agent-attachments--read
              "Attach to: "
              (delq nil
                    (list (cons "workspace" (list (cons "[the workspace]" ws-owner)))
                          (and folders
                               (cons "folder"
                                     (mapcar (lambda (id)
                                               (let ((o (rsr/agent-attachments--owner 'folder id)))
                                                 (cons (string-remove-prefix
                                                        "folder " (rsr/agent-attachments--owner-name o))
                                                       o)))
                                             folders)))
                          (and loose
                               (cons "agent"
                                     (mapcar (lambda (m)
                                               (let ((o (rsr/agent-attachments--owner 'session (plist-get m :key))))
                                                 (cons (rsr/agent-attachments--owner-name o) o)))
                                             loose)))))
              nil (or (and (equal default-ws ws) default-folder) ws-owner))))
        (if (not (eq (car choice) 'folder))
            choice
          (let ((keys (rsr/agent-attachments--folder-member-keys (rsr/agent-attachments--owner-id choice))))
            (if (not keys)
                choice
              (rsr/agent-attachments--read
               "Attach to: "
               (list (cons "folder" (list (cons "[the folder]" choice)))
                     (cons "agent"
                           (mapcar (lambda (key)
                                     (let ((o (rsr/agent-attachments--owner 'session key)))
                                       (cons (rsr/agent-attachments--owner-name o) o)))
                                   keys)))
               nil (and (eq (car default) 'session) default)))))))))

;;;; Derived rows and collecting

;; A workspace with a home repository has its codebase and each linked
;; worktree without anyone attaching them; they are computed, never stored.

(defun rsr/agent-attachments--derived-row (owner kind target label)
  "A derived row of OWNER: stored-row shaped, with no id."
  (list :id nil :derived t :owner-kind (car owner) :owner-key (cdr owner)
        :workspace-id (rsr/agent-attachments--owner-workspace owner)
        :kind kind :target target :label label :category 'attachment))

(defun rsr/agent-attachments--worktree-label (dir branch)
  (let ((folder (file-name-nondirectory (directory-file-name dir))))
    (if branch (format "%s (%s)" folder branch) folder)))

(defun rsr/agent-attachments--derived-members (owner keys)
  "The agent and shell rows of OWNER for the members KEYS: an `agent' row per
agent the dashboard knows, a `terminal' row per shell.  A member nothing can
open (no terminal, no directory to resume in) gets none."
  (delq nil
        (mapcar (lambda (key)
                  (when-let* ((entry (rsr/agent-attachments--session-entry key))
                              (thing (rsr/agent-attachments--session-thing
                                      (plist-get entry :session) (plist-get entry :title))))
                    (plist-put (rsr/agent-attachments--derived-row
                                owner (plist-get thing :kind) (plist-get thing :target)
                                (plist-get thing :label))
                               :member t)))
                keys)))

(defun rsr/agent-attachments--derived (owner)
  "The rows OWNER has without being attached.  For a workspace with a home, its
codebase and each linked worktree, and its own agents and shells (those in no
folder); for a folder, its agents and shells; for a session in a linked
worktree, that worktree.  Rows have `:id' nil and `:derived' t."
  (pcase (car owner)
    ('workspace
     (let ((id (rsr/agent-attachments--owner-id owner)))
       (append
        (when-let* ((home (plist-get (rsr/agent-workspace--get id) :home)))
          (cons (rsr/agent-attachments--derived-row
                 owner 'codebase (concat "file:" home) (rsr/agent-sessions--repo-name home))
                (mapcar (lambda (wt)
                          (rsr/agent-attachments--derived-row
                           owner 'worktree (concat "file:" (car wt))
                           (rsr/agent-attachments--worktree-label (car wt) (cdr wt))))
                        (seq-sort-by #'car #'string< (rsr/agent-attachments--worktrees home)))))
        (rsr/agent-attachments--derived-members
         owner (mapcar (lambda (m) (plist-get m :key))
                       (seq-filter (lambda (m) (null (plist-get m :folder-id)))
                                   (rsr/agent-workspace--members id)))))))
    ('folder
     (rsr/agent-attachments--derived-members
      owner (rsr/agent-attachments--folder-member-keys (rsr/agent-attachments--owner-id owner))))
    ('session
     (when-let* ((session (plist-get (rsr/agent-attachments--session-entry (cdr owner)) :session))
                 (buf (plist-get session :buffer))
                 (dir (or (plist-get session :worktree-path)
                          (and (buffer-live-p buf) (buffer-local-value 'default-directory buf))))
                 ((not (file-remote-p dir)))
                 ((eq 'worktree (rsr/agent-sessions--checkout-kind
                                 (nth 2 (rsr/agent-sessions--checkout dir))))))
       (let ((root (rsr/agent-sessions--canonical-path (nth 2 (rsr/agent-sessions--checkout dir)))))
         (list (rsr/agent-attachments--derived-row
                owner 'worktree (concat "file:" root)
                (rsr/agent-attachments--worktree-label
                 root (let ((b (rsr/agent-sessions--head-branch root))) (and (stringp b) b))))))))))

(defun rsr/agent-attachments--identity (target)
  "What TARGET names, for telling two spellings of one thing apart from two things."
  (or (rsr/agent-attachments--agent-prefix target) target))

(defun rsr/agent-attachments--collect (owners &optional kinds category)
  "The rows of OWNERS, optionally of KINDS and CATEGORY: the stored ones and
the derived ones, a derived row dropped when a stored one is the same thing:
the same kind and target.  Derived rows are attachments, so none come with the
`inbox' category."
  (let* ((stored (rsr/agent-attachments--rows owners kinds category))
         ;; A thing is its kind and its target: the home attached as a file is
         ;; not the codebase, so it does not hide the derived codebase row.
         (have (mapcar (lambda (r) (cons (plist-get r :kind)
                                         (rsr/agent-attachments--identity (plist-get r :target))))
                       (seq-filter (lambda (r) (eq (plist-get r :category) 'attachment)) stored)))
         ;; The members' rows are read from one list of entries, not one per member.
         (rsr/agent-attachments--entries
          (or rsr/agent-attachments--entries
              (and (seq-some (lambda (o) (memq (car o) '(workspace folder))) owners)
                   (rsr/agent-sessions--live-entries))))
         (derived (unless (eq category 'inbox)
                    (seq-filter (lambda (r)
                                  (and (or (null kinds) (memq (plist-get r :kind) kinds))
                                       (not (member (cons (plist-get r :kind)
                                                          (rsr/agent-attachments--identity
                                                           (plist-get r :target)))
                                                    have))))
                                (mapcan #'rsr/agent-attachments--derived owners)))))
    (append stored derived)))

;;;; The list buffer

(defconst rsr/agent-attachments--buffer-name "*attachments*")

(defconst rsr/agent-attachments--derived-message
  "Comes from the workspace's repository; nothing to edit")

(defconst rsr/agent-attachments--member-message
  "A member of this level, not attached; nothing to edit")

(defface rsr/agent-attachments-missing '((t :inherit shadow))
  "Face of an attachment whose target is gone."
  :group 'rsr/agent-sessions)

(defface rsr/agent-attachments-unread '((t :inherit warning))
  "Face of the word \"unread\" on an inbox item."
  :group 'rsr/agent-sessions)

(define-derived-mode rsr/agent-attachments-mode magit-section-mode "Attachments"
  "Major mode listing what is attached at a level: a workspace, a folder or a
session, and what is below it, grouped by owner and kind, with the inbox.
\\<rsr/agent-attachments-mode-map>\\[rsr/agent-attachments-up] goes up a level, \\[rsr/agent-attachments-down] \
or \\[rsr/agent-attachments-visit] on a level heading down into it, a kind
letter narrows to that kind (again for all), \\[rsr/agent-attachments-inbox] to the inbox, \\[rsr/agent-attachments-visit] on a row opens it,
\\[rsr/agent-attachments-remove] removes (an inbox item: dismisses) it, \\[rsr/agent-attachments-list-bring-in] brings an inbox item in,
\\[rsr/agent-attachments-relabel] relabels, \\[rsr/agent-attachments-rekind] changes the kind, \\[rsr/agent-attachments-move-row] moves to another owner, \\[rsr/agent-attachments-attach-here] attaches,
\\[rsr/agent-attachments-redraw] redraws and \\[quit-window] quits."
  (setq-local truncate-lines t))

(set-keymap-parent rsr/agent-attachments-mode-map magit-section-mode-map)

(defun rsr/agent-attachments--row-owner (row)
  "The owner ROW is on."
  (rsr/agent-attachments--owner (plist-get row :owner-kind) (plist-get row :owner-key)))

(defun rsr/agent-attachments--row-text (row)
  "ROW as one line: its label or target, then what to know about it."
  (let* ((target (plist-get row :target))
         (path (car (rsr/agent-attachments--file-parts target)))
         (shown (cond (path (abbreviate-file-name path))
                      ((string-prefix-p "agent-session:" target)
                       (let ((parsed (rsr/agent-sessions--parse-session-link target)))
                         (format "%s %s" (nth 0 parsed) (string-limit (nth 1 parsed) 8))))
                      (t target)))
         (label (plist-get row :label))
         (from (plist-get row :from-key))
         (missing (rsr/agent-attachments--missing-p row))
         (line (concat (or label shown)
                       (when label (concat "  " shown))
                       (when (and from (not (and label (string-prefix-p "from " label))))
                         (concat "  from " (string-remove-prefix
                                            "agent " (string-remove-prefix
                                                      "shell " (rsr/agent-attachments--session-name from)))))
                       (when missing " (missing)")
                       (when (plist-get row :derived)
                         (if (plist-get row :member) "  (member)" "  (repository)")))))
    (concat (if missing (propertize line 'face 'rsr/agent-attachments-missing) line)
            (when (and (eq (plist-get row :category) 'inbox) (null (plist-get row :read-at)))
              (propertize "  unread" 'face 'rsr/agent-attachments-unread)))))

(defun rsr/agent-attachments--insert-rows (rows)
  "Insert ROWS, a section each."
  (dolist (row rows)
    (magit-insert-section (rsr/agent-attachments-row row)
      (insert (rsr/agent-attachments--row-text row) "\n"))))

(defun rsr/agent-attachments--insert-owner (owner rows kind-filter show-attachments show-inbox
                                                  &optional always)
  "Insert OWNER's section: a section per kind in registry order, then its inbox.
With ALWAYS, an owner with nothing still gets its heading."
  (let ((mine (seq-filter (lambda (r) (equal owner (rsr/agent-attachments--row-owner r))) rows)))
    (let ((plain (and show-attachments
                      (seq-filter (lambda (r) (eq (plist-get r :category) 'attachment)) mine)))
          (inbox (and show-inbox
                      (seq-filter (lambda (r) (eq (plist-get r :category) 'inbox)) mine))))
      (when (or plain inbox always)
        (magit-insert-section (rsr/agent-attachments-owner owner)
          (magit-insert-heading (propertize (rsr/agent-attachments--owner-name owner)
                                            'face 'magit-section-heading))
          (dolist (kind rsr/agent-attachments-kinds)
            (when (or (null kind-filter) (eq kind-filter (plist-get kind :kind)))
              (when-let ((of-kind (seq-filter (lambda (r) (eq (plist-get r :kind) (plist-get kind :kind)))
                                              plain)))
                (magit-insert-section (rsr/agent-attachments-kind (cons owner (plist-get kind :kind)))
                  (magit-insert-heading
                    (propertize (format "  %s (%d)" (plist-get kind :label) (length of-kind))
                                'face 'magit-section-secondary-heading))
                  (rsr/agent-attachments--insert-rows of-kind)))))
          (unless (or plain inbox) (insert "  (nothing attached)\n"))
          (when inbox
            (magit-insert-section (rsr/agent-attachments-kind (cons owner 'inbox))
              (magit-insert-heading
                (propertize (format "  inbox (%d)" (length inbox))
                            'face 'magit-section-secondary-heading))
              (rsr/agent-attachments--insert-rows inbox)))
          (insert "\n"))))))

(defun rsr/agent-attachments--heading ()
  "The list's heading: the level, and what it is narrowed to."
  (concat (rsr/agent-attachments--owner-description rsr/agent-attachments--owner)
          (when rsr/agent-attachments--kind
            (format "  [%s]" (plist-get (rsr/agent-attachments--kind rsr/agent-attachments--kind) :label)))
          (when (eq rsr/agent-attachments--category 'inbox) "  [inbox]")))

(defun rsr/agent-attachments--redraw ()
  "Draw the list buffer from its owner, kind and category.
Return the rows drawn.  A history buffer draws its history."
  (if rsr/agent-attachments--history
      (rsr/agent-attachments--history-redraw)
    (rsr/agent-attachments--redraw-level)))

(defun rsr/agent-attachments--redraw-and-refresh ()
  "Draw the list again after the inbox changed, and refresh the dashboard.
The dashboard's inbox badge counts what this list opened, removed or read."
  (rsr/agent-attachments--redraw)
  (rsr/agent-sessions--refresh-if-visible))

(defun rsr/agent-attachments--redraw-level ()
  "Draw the list of a level."
  (let* ((inhibit-read-only t)
         (rsr/agent-attachments--entries (rsr/agent-sessions--live-entries))
         (kind rsr/agent-attachments--kind)
         (category rsr/agent-attachments--category)
         (owners (rsr/agent-attachments--below rsr/agent-attachments--owner))
         ;; Narrowed to a kind, the inbox stays out unless it was asked for, so
         ;; "nothing of this kind" is decided on the attachments alone.
         (rows (rsr/agent-attachments--collect owners (and kind (list kind))
                                               (or category (and kind 'attachment))))
         (line (line-number-at-pos))
         (show-attachments (not (eq category 'inbox)))
         (show-inbox (or (eq category 'inbox) (and (null category) (null kind)))))
    (erase-buffer)
    (magit-insert-section (rsr/agent-attachments-root)
      (magit-insert-heading (propertize (rsr/agent-attachments--heading) 'face 'magit-section-heading))
      (dolist (owner owners)
        (rsr/agent-attachments--insert-owner owner rows kind show-attachments show-inbox))
      (unless rows
        (insert (if kind "Nothing of this kind here.\n" "Nothing attached here.\n"))))
    (goto-char (point-min))
    (forward-line (1- line))
    rows))

(defun rsr/agent-attachments--show (owner kind category)
  "Show the list buffer for OWNER, KIND and CATEGORY; return the rows drawn."
  (let ((buf (get-buffer-create rsr/agent-attachments--buffer-name)))
    (with-current-buffer buf
      (unless (derived-mode-p 'rsr/agent-attachments-mode) (rsr/agent-attachments-mode))
      (unless (equal owner rsr/agent-attachments--owner) (goto-char (point-min)))
      (setq rsr/agent-attachments--owner owner
            rsr/agent-attachments--kind kind
            rsr/agent-attachments--category category)
      (prog1 (rsr/agent-attachments--redraw)
        (pop-to-buffer-same-window buf)))))

(defun rsr/agent-attachments-list (owner &optional kind category)
  "Show what is attached at OWNER and below it in the \"*attachments*\" buffer.
OWNER is (KIND . KEY): a workspace, a folder or a session.  The buffer groups
rows by owner (OWNER first, then its folders and members) and by kind, with an
inbox section; KIND narrows to one kind and CATEGORY to `attachment' or `inbox'.
With nothing of KIND at any level, offer to attach one to OWNER."
  (let ((rows (rsr/agent-attachments--show owner kind category)))
    (when (and kind (null rows) (not (eq category 'inbox))
               (y-or-n-p (format "Nothing of kind %s here.  Attach one? "
                                 (plist-get (rsr/agent-attachments--kind kind) :label))))
      (when-let ((thing (rsr/agent-attachments--pick kind owner)))
        (rsr/agent-attachments--attach owner (plist-get thing :kind) (plist-get thing :target)
                                       (plist-get thing :label))
        (with-current-buffer rsr/agent-attachments--buffer-name
          (rsr/agent-attachments--redraw))))))

;;;; Keys of the list

(defun rsr/agent-attachments--section-value (type)
  "The value of the section of TYPE at point or above it, or nil."
  (when-let ((section (magit-current-section)))
    (while (and section (not (eq (oref section type) type)))
      (setq section (oref section parent)))
    (and section (oref section value))))

(defun rsr/agent-attachments--row-at-point ()
  "The row at point, or a user error."
  (or (rsr/agent-attachments--section-value 'rsr/agent-attachments-row)
      (user-error "No attachment here")))

(defun rsr/agent-attachments--editable-row-at-point ()
  "The stored row at point; a derived row has nothing to edit."
  (let ((row (rsr/agent-attachments--row-at-point)))
    (when (plist-get row :derived)
      (user-error "%s" (if (plist-get row :member)
                           rsr/agent-attachments--member-message
                         rsr/agent-attachments--derived-message)))
    row))

(defun rsr/agent-attachments--row-title (row)
  (or (plist-get row :label) (plist-get row :target)))

(defun rsr/agent-attachments--not-in-history ()
  "Signal that a key does not apply in a history buffer."
  (when rsr/agent-attachments--history (user-error "Not in history")))

(defun rsr/agent-attachments-redraw ()
  "Draw the attachments list again."
  (interactive)
  (rsr/agent-attachments--redraw))

(defun rsr/agent-attachments-up ()
  "Go up a level: from an agent to its folder or workspace, from a folder to its workspace."
  (interactive)
  (rsr/agent-attachments--not-in-history)
  (if-let ((up (rsr/agent-attachments--up rsr/agent-attachments--owner)))
      (rsr/agent-attachments-list up rsr/agent-attachments--kind rsr/agent-attachments--category)
    (user-error "Already at the top of the workspace")))

(defun rsr/agent-attachments-down ()
  "Go down into the level heading at point, or the owner of the row at point."
  (interactive)
  (rsr/agent-attachments--not-in-history)
  (let ((owner (or (rsr/agent-attachments--section-value 'rsr/agent-attachments-owner)
                   (when-let ((row (rsr/agent-attachments--section-value 'rsr/agent-attachments-row)))
                     (rsr/agent-attachments--row-owner row)))))
    (unless owner (user-error "Not on a level"))
    (rsr/agent-attachments-list owner rsr/agent-attachments--kind rsr/agent-attachments--category)))

(defun rsr/agent-attachments-visit ()
  "Open the row at point, go down into the level heading at point, or fold the
kind heading at point."
  (interactive)
  (if-let ((row (rsr/agent-attachments--section-value 'rsr/agent-attachments-row)))
      (let ((buf (current-buffer)))
        (when (rsr/agent-attachments--open row)
          (when (buffer-live-p buf)
            (with-current-buffer buf (rsr/agent-attachments--redraw-and-refresh)))))
    (if (and (not rsr/agent-attachments--history)
             (not (eq (oref (magit-current-section) type) 'rsr/agent-attachments-kind))
             (rsr/agent-attachments--section-value 'rsr/agent-attachments-owner))
        (rsr/agent-attachments-down)
      (magit-section-toggle (magit-current-section)))))

(defun rsr/agent-attachments--narrow (kind)
  "Narrow the list to KIND, or back to every kind when it already is."
  (if rsr/agent-attachments--history
      (progn (setq rsr/agent-attachments--kind (unless (eq kind rsr/agent-attachments--kind) kind))
             (rsr/agent-attachments--redraw))
    (rsr/agent-attachments-list rsr/agent-attachments--owner
                                (unless (eq kind rsr/agent-attachments--kind) kind)
                                (and (eq rsr/agent-attachments--category 'inbox) 'inbox))))

(dolist (kind rsr/agent-attachments-kinds)
  (let ((name (plist-get kind :kind)))
    (defalias (intern (format "rsr/agent-attachments-narrow-%s" name))
      (lambda () (interactive) (rsr/agent-attachments--narrow name))
      (format "Narrow the attachments list to %ss, or to everything when it already is."
              (plist-get kind :label)))))

(defun rsr/agent-attachments-inbox ()
  "Narrow the attachments list to the inbox, or back to everything."
  (interactive)
  (if rsr/agent-attachments--history
      (progn (setq rsr/agent-attachments--kind nil
                   rsr/agent-attachments--category
                   (unless (eq rsr/agent-attachments--category 'inbox) 'inbox))
             (rsr/agent-attachments--redraw))
    (rsr/agent-attachments-list rsr/agent-attachments--owner nil
                                (unless (eq rsr/agent-attachments--category 'inbox) 'inbox))))

(defun rsr/agent-attachments-remove ()
  "Remove the attachment at point, after asking; an inbox item is dismissed.
The thing it points at is untouched."
  (interactive)
  (rsr/agent-attachments--not-in-history)
  (let* ((row (rsr/agent-attachments--editable-row-at-point))
         (inbox (eq (plist-get row :category) 'inbox)))
    (when (y-or-n-p (format "%s %s from %s? " (if inbox "Dismiss" "Remove")
                            (rsr/agent-attachments--row-title row)
                            (rsr/agent-attachments--owner-description
                             (rsr/agent-attachments--row-owner row))))
      (if inbox
          (rsr/agent-attachments--dismiss (plist-get row :id))
        (rsr/agent-attachments--detach (plist-get row :id)))
      (rsr/agent-attachments--redraw-and-refresh))))

(defun rsr/agent-attachments-list-bring-in ()
  "Bring an inbox item in: the one at point, else one chosen among the inbox
of this level, unread first.  It asks which agent should read it unless the
item is its own session's."
  (interactive)
  (rsr/agent-attachments--not-in-history)
  (let* ((at (ignore-errors (rsr/agent-attachments--row-at-point)))
         (row (if (and at (eq (plist-get at :category) 'inbox))
                  at
                (let* ((rows (rsr/agent-attachments--rows
                              (rsr/agent-attachments--below rsr/agent-attachments--owner)
                              nil 'inbox))
                       (ordered (append (seq-filter (lambda (r) (null (plist-get r :read-at))) rows)
                                        (seq-filter (lambda (r) (plist-get r :read-at)) rows))))
                  (cond ((null ordered) (user-error "Nothing in the inbox here"))
                        ((null (cdr ordered)) (car ordered))
                        (t (let ((choices (mapcar (lambda (r)
                                                    (cons (format "%s  (%s)"
                                                                  (rsr/agent-attachments--row-title r)
                                                                  (plist-get r :target))
                                                          r))
                                                  ordered))
                                 (completion-extra-properties
                                  '(:display-sort-function identity :cycle-sort-function identity)))
                             (cdr (assoc (completing-read "Bring in: " choices nil t) choices)))))))))
    (rsr/agent-attachments-bring-in (plist-get row :id))
    (rsr/agent-attachments--redraw-and-refresh)))

(defun rsr/agent-attachments-relabel ()
  "Change the label of the attachment at point."
  (interactive)
  (rsr/agent-attachments--not-in-history)
  (let* ((row (rsr/agent-attachments--editable-row-at-point))
         (label (string-trim (read-string "Label: " (plist-get row :label)))))
    (rsr/agent-attachments--set (plist-get row :id) 'label (unless (string-empty-p label) label))
    (rsr/agent-attachments--redraw)))

(defun rsr/agent-attachments-rekind ()
  "Change the kind of the attachment at point."
  (interactive)
  (rsr/agent-attachments--not-in-history)
  (let* ((row (rsr/agent-attachments--editable-row-at-point))
         (labels (mapcar (lambda (k) (cons (plist-get k :label) (plist-get k :kind)))
                         rsr/agent-attachments-kinds))
         (choice (completing-read "Kind: " (mapcar #'car labels) nil t nil nil
                                  (plist-get (rsr/agent-attachments--kind (plist-get row :kind)) :label))))
    (rsr/agent-attachments--set (plist-get row :id) 'kind (cdr (assoc choice labels)))
    (rsr/agent-attachments--redraw)))

(defun rsr/agent-attachments-move-row ()
  "Move the attachment at point to another workspace, folder or agent."
  (interactive)
  (rsr/agent-attachments--not-in-history)
  (let* ((row (rsr/agent-attachments--editable-row-at-point))
         (owner (rsr/agent-attachments--read-owner (rsr/agent-attachments--row-owner row))))
    (rsr/agent-attachments--move (plist-get row :id) owner)
    (rsr/agent-attachments--redraw-and-refresh)))

(defun rsr/agent-attachments-attach-here ()
  "Attach something to this level: ask for its kind by letter, then pick it."
  (interactive)
  (rsr/agent-attachments--not-in-history)
  (let* ((keys (mapconcat (lambda (k) (plist-get k :key)) rsr/agent-attachments-kinds ""))
         (key (char-to-string (read-char-choice (format "Attach kind [%s]: " keys)
                                                (string-to-list keys))))
         (kind (plist-get (seq-find (lambda (k) (equal key (plist-get k :key)))
                                    rsr/agent-attachments-kinds)
                          :kind))
         (owner rsr/agent-attachments--owner))
    (when-let ((thing (rsr/agent-attachments--pick kind owner)))
      (rsr/agent-attachments--attach owner (plist-get thing :kind) (plist-get thing :target)
                                     (plist-get thing :label))
      (rsr/agent-attachments--redraw))))

(let ((map rsr/agent-attachments-mode-map))
  (dolist (kind rsr/agent-attachments-kinds)
    (keymap-set map (plist-get kind :key)
                (intern (format "rsr/agent-attachments-narrow-%s" (plist-get kind :kind)))))
  (keymap-set map "^" #'rsr/agent-attachments-up)
  (keymap-set map ">" #'rsr/agent-attachments-down)
  (keymap-set map "RET" #'rsr/agent-attachments-visit)
  (keymap-set map "b" #'rsr/agent-attachments-inbox)
  (keymap-set map "k" #'rsr/agent-attachments-remove)
  (keymap-set map "y" #'rsr/agent-attachments-list-bring-in)
  (keymap-set map "l" #'rsr/agent-attachments-relabel)
  (keymap-set map "K" #'rsr/agent-attachments-rekind)
  (keymap-set map "=" #'rsr/agent-attachments-submission-diff)
  (keymap-set map "m" #'rsr/agent-attachments-move-row)
  (keymap-set map "+" #'rsr/agent-attachments-attach-here)
  (keymap-set map "G" #'rsr/agent-attachments-redraw)
  (keymap-set map "q" #'quit-window))

;;;; The submission diff

;; "What changed between the last two times an agent sent me this file."  A
;; sent file's versions are saved when it is sent (`rsr/agent-sessions--share-file'),
;; so the diff works without git and across uncommitted edits.  A merged item
;; keeps the versions of every history that merged into it
;; (`rsr/agent-attachments--snapshots'), and the diff reaches all of them.

(declare-function rsr/agent-sessions--file-snapshot-row "agent-sessions-shared" (keys path))
(declare-function rsr/agent-sessions--snapshot-file "agent-sessions-shared" (key path &optional source))
(declare-function rsr/agent-sessions--file-other-histories "agent-sessions-shared" (file key path))
(declare-function rsr/agent-sessions--submitted-versions "agent-sessions-shared" (histories))
(declare-function rsr/agent-sessions--diff-versions "agent-sessions-shared" (versions buffer))

(defun rsr/agent-attachments--version-choices (versions)
  "VERSIONS, oldest first, as (LABEL . PATH) for all but the newest, then the chain.
The chain is (LABEL . nil): every version against the next."
  (let ((total (length versions)) (n 0))
    (cons (cons "every version, each against the next" nil)
          (mapcar (lambda (version)
                    (setq n (1+ n))
                    (cons (format "%d of %d, saved %s" n total
                                  (format-time-string
                                   "%Y-%m-%d %H:%M"
                                   (file-attribute-modification-time (file-attributes version))))
                          version))
                  (butlast versions)))))

(defun rsr/agent-attachments-submission-diff (&optional all)
  "Diff the latest two versions of the sent file at point, then mark it read.
The versions are the copies saved when the file was sent, so this needs no git
and shows uncommitted edits.  With a prefix argument ALL, choose among every
version of every history the item holds: one is diffed against the newest, or
each against the next.  A file sent before versions were kept is saved as its
first version instead.  The item is marked read only once a diff is shown."
  (interactive "P")
  (let* ((row (rsr/agent-attachments--row-at-point))
         (parts (rsr/agent-attachments--file-parts (plist-get row :target)))
         (path (car parts))
         (id (plist-get row :id)))
    (unless (and id path (null (cdr parts)) (eq (plist-get row :kind) 'file)
                 (eq (plist-get row :category) 'inbox))
      (user-error "Only a file sent to a session has versions"))
    (let* ((owner-kind (symbol-name (plist-get row :owner-kind)))
           (key (if (plist-get row :snapshot-key)
                    (list (plist-get row :snapshot-kind) (plist-get row :snapshot-key))
                  (list owner-kind (plist-get row :owner-key))))
           (snapshot-path (or (plist-get row :snapshot-path) path))
           (snapshot (rsr/agent-sessions--file-snapshot-row (list key) snapshot-path)))
      (if (not snapshot)
          (progn
            (unless (file-exists-p path)
              (user-error "File no longer exists: %s" (abbreviate-file-name path)))
            (unless (file-regular-p path)
              (user-error "Not a regular file, so it has no versions: %s"
                          (abbreviate-file-name path)))
            (rsr/agent-sessions--snapshot-file key snapshot-path path)
            (rsr/agent-attachments--set-snapshot id (car key) (cadr key) snapshot-path)
            (rsr/agent-attachments--redraw)
            (message "Saved current file as its first submitted snapshot"))
        (let* ((histories (cons snapshot
                                (rsr/agent-sessions--file-other-histories
                                 row key snapshot-path)))
               (versions (rsr/agent-sessions--submitted-versions histories)))
          (unless (cdr versions)
            (user-error "File has only one submitted version"))
          (unless (seq-every-p #'file-exists-p versions)
            (user-error "Submitted-version cache is incomplete"))
          (let* ((choices (and all (cddr versions) (rsr/agent-attachments--version-choices versions)))
                 (choice (and choices
                              (assoc (completing-read "Diff from: " choices nil t nil nil
                                                      (car (cadr choices)))
                                     choices)))
                 (every (and choice (null (cdr choice))))
                 (old (if choice (cdr choice) (car (last versions 2))))
                 (new (car (last versions)))
                 (buffer-name (format "*Agent submission diff: %s*" (file-name-nondirectory path)))
                 (buffer (if every
                             (rsr/agent-sessions--diff-versions versions (get-buffer-create buffer-name))
                           (diff-no-select old new "-u" t (get-buffer-create buffer-name)))))
            (with-current-buffer buffer
              (setq-local header-line-format
                          (format "Submitted versions of %s" (abbreviate-file-name path))))
            (when (null (plist-get row :read-at))
              (rsr/agent-attachments--set id 'read_at (rsr/agent-sessions--now)))
            (rsr/agent-attachments--redraw-and-refresh)
            (pop-to-buffer buffer rsr/agent-sessions-other-window-action)))))))

;;;; History

;; A workspace that ended keeps its folders and things as the history of its
;; name; a new workspace of that name starts empty.  This lists what the ended
;; ones held, newest first, and lets one thing be attached again.

(defun rsr/agent-attachments--history-folders (name)
  "The folders of the ended workspaces named NAME, as (WORKSPACE-ID FOLDER-ID NAME)."
  (sqlite-select (rsr/agent-sessions--db)
                 (format "SELECT f.workspace_id, f.id, f.name FROM %s f
                           JOIN workspaces w ON w.id = f.workspace_id
                          WHERE w.name = ? AND w.ended_at IS NOT NULL ORDER BY f.id"
                         rsr/agent-workspace--folders-table)
                 (list name)))

(defun rsr/agent-attachments--ended-date (workspace)
  "When WORKSPACE ended, as \"YYYY-MM-DD HH:MM\"."
  (format-time-string "%Y-%m-%d %H:%M"
                      (string-to-number (format "%s" (plist-get workspace :ended-at)))))

(defun rsr/agent-attachments--history-owners (workspace rows folders)
  "The owners of ended WORKSPACE, in order: itself, its FOLDERS, then the
sessions ROWS name, each once.  FOLDERS are (WORKSPACE-ID FOLDER-ID NAME)."
  (let ((id (plist-get workspace :id)) owners)
    (push (rsr/agent-attachments--owner 'workspace id) owners)
    (dolist (folder folders)
      (when (eql id (nth 0 folder))
        (push (rsr/agent-attachments--owner 'folder (nth 1 folder)) owners)))
    (dolist (row rows)
      (when (eql id (plist-get row :workspace-id))
        (cl-pushnew (rsr/agent-attachments--row-owner row) owners :test #'equal)))
    (nreverse owners)))

(defun rsr/agent-attachments--history-redraw ()
  "Draw the history buffer: the ended workspaces of its name, newest first."
  (let* ((inhibit-read-only t)
         (name rsr/agent-attachments--history)
         (kind rsr/agent-attachments--kind)
         (category rsr/agent-attachments--category)
         (workspaces (rsr/agent-workspace--history name))
         (rows (seq-filter (lambda (r) (or (null kind) (eq kind (plist-get r :kind))))
                           (rsr/agent-attachments--history name)))
         (folders (rsr/agent-attachments--history-folders name))
         (rsr/agent-attachments--entries (rsr/agent-sessions--live-entries))
         (line (line-number-at-pos)))
    (erase-buffer)
    (magit-insert-section (rsr/agent-attachments-root)
      (magit-insert-heading
        (propertize (format "History of %s%s%s" name
                            (if kind (format "  [%s]" (plist-get (rsr/agent-attachments--kind kind) :label)) "")
                            (if (eq category 'inbox) "  [inbox]" ""))
                    'face 'magit-section-heading))
      (if (null workspaces)
          (insert "No history\n")
        (dolist (workspace workspaces)
          (magit-insert-section (rsr/agent-attachments-workspace (plist-get workspace :id))
            (magit-insert-heading
              (propertize (format "ended %s" (rsr/agent-attachments--ended-date workspace))
                          'face 'magit-section-secondary-heading))
            (dolist (owner (rsr/agent-attachments--history-owners workspace rows folders))
              (rsr/agent-attachments--insert-owner
               owner rows kind (not (eq category 'inbox))
               (or (eq category 'inbox) (and (null category) (null kind)))
               (and (eq (car owner) 'folder) (null kind))))
            (insert "\n")))))
    (goto-char (point-min))
    (forward-line (1- line))
    rows))

(define-derived-mode rsr/agent-attachments-history-mode rsr/agent-attachments-mode "Attachments-History"
  "Major mode listing what ended workspaces of one name held.
It is the attachments list over the past: \\<rsr/agent-attachments-history-mode-map>\\[rsr/agent-attachments-visit] opens a row, \\[rsr/agent-attachments-history-add] attaches it again to
the current workspace, \\[rsr/agent-attachments-history-clear] clears the history of the name, and the keys that edit or move
say \"Not in history\".")

(defun rsr/agent-attachments-history-add ()
  "Attach the row at point to the current workspace again; the history keeps it."
  (interactive)
  (let ((row (rsr/agent-attachments--row-at-point))
        (owner (or (rsr/agent-attachments--current-owner) (user-error "No workspace"))))
    (rsr/agent-attachments--attach owner (plist-get row :kind) (plist-get row :target)
                                   (plist-get row :label))
    (message "%s attached again to %s" (rsr/agent-attachments--row-title row)
             (rsr/agent-attachments--owner-description owner))))

(defun rsr/agent-attachments-history-clear ()
  "Clear the history of this buffer's name, after asking.  Live workspaces are untouched."
  (interactive)
  (let ((name rsr/agent-attachments--history))
    (when (y-or-n-p (format "Clear the history of %s? " name))
      (rsr/agent-workspace--history-clear name)
      (rsr/agent-attachments--redraw)
      (message "History of %s cleared" name))))

(keymap-set rsr/agent-attachments-history-mode-map "a" #'rsr/agent-attachments-history-add)
(keymap-set rsr/agent-attachments-history-mode-map "D" #'rsr/agent-attachments-history-clear)

(defun rsr/agent-attachments-history (name)
  "List what ended workspaces named NAME held, newest first, in \"*attachments: history*\".
By ended workspace, owner and kind, with its folders even when empty.  RET
opens a row, a attaches it to the current workspace again, D clears the
history of NAME."
  (interactive (list (plist-get (rsr/agent-workspace--get (rsr/agent-workspace--require-current)) :name)))
  (let ((buf (get-buffer-create "*attachments: history*")))
    (with-current-buffer buf
      (unless (derived-mode-p 'rsr/agent-attachments-history-mode)
        (rsr/agent-attachments-history-mode))
      (unless (equal name rsr/agent-attachments--history) (goto-char (point-min)))
      (setq rsr/agent-attachments--history name
            rsr/agent-attachments--owner nil
            rsr/agent-attachments--kind nil
            rsr/agent-attachments--category nil)
      (rsr/agent-attachments--redraw))
    (pop-to-buffer-same-window buf)))

(defun rsr/agent-attachments--history-lines (name)
  "The history of NAME as tab-separated lines, oldest workspace first, in a string.
Each ended workspace gives a line \"ENDED<TAB>folder NAME\" per folder, then a
line \"ENDED<TAB>OWNER<TAB>KIND<TAB>LABEL<TAB>TARGET\" per row; \"No history\"
when there is none."
  (let* ((workspaces (reverse (rsr/agent-workspace--history name)))
         (rows (rsr/agent-attachments--history name))
         (folders (rsr/agent-attachments--history-folders name))
         (rsr/agent-attachments--entries (rsr/agent-sessions--live-entries))
         (clean (lambda (text) (replace-regexp-in-string "[\t\n\r]+" " " (or text ""))))
         lines)
    (dolist (workspace workspaces)
      (let ((ended (rsr/agent-attachments--ended-date workspace))
            (id (plist-get workspace :id)))
        (dolist (folder folders)
          (when (eql id (nth 0 folder))
            (push (format "%s\tfolder %s" ended (funcall clean (nth 2 folder))) lines)))
        (dolist (row (seq-filter (lambda (r) (eql id (plist-get r :workspace-id))) rows))
          (push (mapconcat #'identity
                           (list ended
                                 (funcall clean (rsr/agent-attachments--owner-name
                                                 (rsr/agent-attachments--row-owner row)))
                                 (symbol-name (plist-get row :kind))
                                 (funcall clean (plist-get row :label))
                                 (funcall clean (plist-get row :target)))
                           "\t")
                lines))))
    (if lines (mapconcat #'identity (nreverse lines) "\n") "No history")))

(provide 'agent-attachments)
;;; agent-attachments.el ends here
