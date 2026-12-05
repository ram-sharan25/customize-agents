;;; agent-sessions-shared.el --- Shared files, links, registered folders and Linear for agent-sessions

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'diff)
(require 'agent-sessions-base)
(require 'agent-sessions-wiring)
(require 'agent-sessions-db)
(require 'agent-sessions-terminals)
(require 'agent-sessions-store)

(defun rsr/agent-sessions--shared-files-table ()
  "Return the shared-files table, loading it from the database once."
  (or rsr/agent-sessions--shared-files
      (setq rsr/agent-sessions--shared-files
            (let ((table (make-hash-table :test 'equal)))
              (pcase-dolist (`(,kind ,key ,path ,label ,shared ,updated ,visited)
                             (sqlite-select
                              (rsr/agent-sessions--db)
                              "SELECT kind, key, path, label, shared_at,
                                      updated_at, visited_at
                                 FROM shared_files ORDER BY shared_at, path"))
                (let ((k (list kind key)))
                  (puthash k
                           (append (gethash k table)
                                   (list (list :path path :label label
                                               :shared-at shared
                                               :updated-at updated
                                               :visited-at visited)))
                           table)))
              table))))

(defun rsr/agent-sessions--shared-paths-invalidate ()
  "Drop the cached truename set; it is rebuilt on the next lookup."
  (setq rsr/agent-sessions--shared-paths nil))

(defun rsr/agent-sessions--shared-path-p (truename)
  "Non-nil when TRUENAME is the true name of some shared file."
  (and truename
       (gethash truename
                (or rsr/agent-sessions--shared-paths
                    (setq rsr/agent-sessions--shared-paths
                          (let ((set (make-hash-table :test 'equal)))
                            (maphash
                             (lambda (_key files)
                               (dolist (f files)
                                 (puthash (file-truename (plist-get f :path))
                                          t set)))
                             (rsr/agent-sessions--shared-files-table))
                            set))))))

(defun rsr/agent-sessions--file-note-key (path)
  "Note key for the shared file at PATH.
Keyed on the path alone, not on path-plus-session: the note is about the file,
and the same file handed to two sessions is still one thing to say something
about."
  (list "file" path))

(defun rsr/agent-sessions--files-scope (session)
  "Manual-order scope for SESSION's shared files.
Packed into the existing two scope columns as (\"files\" SESSION-KEY) rather
than needing a third: `kind' already separates it from every other scope, and
adding a column would mean a real migration, which `CREATE TABLE IF NOT
EXISTS' cannot do.  SESSION-KEY is the same durable identity the files
themselves are stored under, so an arrangement survives a terminal rename."
  (list "files" (or (cadr (car (rsr/agent-sessions--session-note-keys session)))
                    "?")))

(defun rsr/agent-sessions--session-files (session)
  "Files shared with SESSION, in display order.
First-shared first, with any manual order (`M-n' / `M-p') applied on top.
Every identity the session has had is read, not just the current one, so a
file attached before `claude' started in the terminal is not invisible in the
window between that and the next write (which collapses them)."
  (let ((table (rsr/agent-sessions--shared-files-table))
        files)
    (dolist (key (rsr/agent-sessions--session-note-keys session))
      ;; `append' shares the tail of its last argument, and `sort' is
      ;; destructive — without the copy this would reorder the stored list.
      (setq files (append files (copy-sequence (gethash key table)))))
    (rsr/agent-sessions--apply-manual-order
     (rsr/agent-sessions--files-scope session)
     (lambda (f) (plist-get f :path))
     (sort files (lambda (a b) (< (plist-get a :shared-at)
                                  (plist-get b :shared-at)))))))

(defun rsr/agent-sessions--shared-file-write (key file)
  "Upsert FILE under KEY in the database."
  (sqlite-execute
   (rsr/agent-sessions--db)
   "INSERT INTO shared_files
      (kind, key, path, label, shared_at, updated_at, visited_at)
    VALUES (?, ?, ?, ?, ?, ?, ?)
    ON CONFLICT(kind, key, path) DO UPDATE
      SET label      = excluded.label,
          updated_at = excluded.updated_at,
          visited_at = excluded.visited_at"
   (append key (list (plist-get file :path)
                     (plist-get file :label)
                     (plist-get file :shared-at)
                     (plist-get file :updated-at)
                     (plist-get file :visited-at)))))

(defun rsr/agent-sessions--file-snapshot-row (keys path)
  "Return the first snapshot row for PATH owned by one of KEYS.
KEYS are ordered from most to least durable.  The result is a plist containing
`:key', `:previous-path', `:current-path', and `:updated-at'."
  (let ((db (rsr/agent-sessions--db)))
    (seq-some
     (lambda (key)
       (when-let ((row
                   (car (sqlite-select
                         db
                         "SELECT previous_path, current_path, updated_at
                            FROM shared_file_snapshots
                           WHERE kind = ? AND key = ? AND path = ?"
                         (append key (list path))))))
         (list :key key
               :previous-path (nth 0 row)
               :current-path (nth 1 row)
               :updated-at (nth 2 row))))
     keys)))

(defun rsr/agent-sessions--file-snapshots-collapse (keys)
  "Move snapshot rows stored under the less durable KEYS onto (car KEYS).
An existing row under the primary key wins, matching the shared-file collapse
rule.  Snapshot files themselves need not move because their paths are stored
in the database."
  (when-let ((primary (car keys)))
    (let ((db (rsr/agent-sessions--db)))
      (dolist (key (cdr keys))
        (sqlite-execute
         db
         "INSERT OR IGNORE INTO shared_file_snapshots
            (kind, key, path, previous_path, current_path, updated_at)
          SELECT ?, ?, path, previous_path, current_path, updated_at
            FROM shared_file_snapshots WHERE kind = ? AND key = ?"
         (append primary key))
        (sqlite-execute
         db "DELETE FROM shared_file_snapshots WHERE kind = ? AND key = ?"
         key)))))

(defun rsr/agent-sessions--file-snapshot-cache-directory (key path)
  "Return the private cache directory for the shared PATH owned by KEY."
  (expand-file-name
   (secure-hash 'sha256 (prin1-to-string (append key (list path))))
   rsr/agent-sessions-file-snapshot-directory))

(defun rsr/agent-sessions--snapshot-file (key path)
  "Save PATH as the current submitted version owned by KEY.
The formerly current copy becomes the previous copy.  Return the new snapshot
row plist.  A missing cache file is treated like a first share, since a cache
may be cleared independently of the database."
  (let* ((existing (rsr/agent-sessions--file-snapshot-row (list key) path))
         (old-current (plist-get existing :current-path))
         (directory (rsr/agent-sessions--file-snapshot-cache-directory key path))
         (basename (file-name-nondirectory path))
         (previous (expand-file-name (concat "previous--" basename) directory))
         (current (expand-file-name (concat "current--" basename) directory))
         incoming)
    (make-directory directory t)
    (set-file-modes directory #o700)
    (unwind-protect
        (progn
          ;; Copy the new contents before rotating the old pair.  If this
          ;; fails, the last successful submission remains intact.
          (setq incoming
                (make-temp-file (expand-file-name ".incoming-" directory)))
          (copy-file path incoming t)
          (set-file-modes incoming #o600)
          (if (and old-current (file-exists-p old-current))
              (progn
                (copy-file old-current previous t)
                (set-file-modes previous #o600))
            (setq previous nil))
          (rename-file incoming current t)
          (setq incoming nil)
          (let ((now (rsr/agent-sessions--now)))
            (sqlite-execute
             (rsr/agent-sessions--db)
             "INSERT INTO shared_file_snapshots
                (kind, key, path, previous_path, current_path, updated_at)
              VALUES (?, ?, ?, ?, ?, ?)
              ON CONFLICT(kind, key, path) DO UPDATE
                SET previous_path = excluded.previous_path,
                    current_path  = excluded.current_path,
                    updated_at    = excluded.updated_at"
             (append key (list path previous current now)))
            (list :key key :previous-path previous :current-path current
                  :updated-at now)))
      (when (and incoming (file-exists-p incoming))
        (delete-file incoming)))))

(defun rsr/agent-sessions--files-collapse (keys)
  "Move file rows stored under the less durable KEYS onto (car KEYS).
The same tidying `rsr/agent-sessions--note-set' does, and for the same reason: a
session that gains an agent session id should end up with one file list under
that id rather than one per identity it has held.  A path already present under
the primary key wins, so this can never undo a newer share."
  (let* ((table (rsr/agent-sessions--shared-files-table))
         (primary (car keys))
         (db (rsr/agent-sessions--db))
         (kept (gethash primary table))
         (moved nil))
    (rsr/agent-sessions--file-snapshots-collapse keys)
    (dolist (key (cdr keys))
      (when-let ((files (gethash key table)))
        (dolist (f files)
          (unless (seq-find (lambda (k) (equal (plist-get k :path)
                                               (plist-get f :path)))
                            kept)
            (push f moved)))
        (remhash key table)
        (sqlite-execute db "DELETE FROM shared_files WHERE kind = ? AND key = ?"
                        key)))
    (when moved
      (setq moved (nreverse moved))
      (puthash primary (append kept moved) table)
      (dolist (f moved)
        (rsr/agent-sessions--shared-file-write primary f)))))

(defun rsr/agent-sessions--share-file (session path label)
  "Attach PATH to SESSION with LABEL, unvisited.  Return the file plist.
Re-sharing a path already attached updates it in place rather than adding a
second row: the label is refreshed (an empty LABEL keeps the old one, since an
agent re-sharing may have nothing to add beyond \"changed\"), `:visited-at' is
cleared so the row highlights again, and `:shared-at' — the sort key — is left
at the original share so the row does not move."
  (let ((keys (rsr/agent-sessions--session-note-keys session))
        (path (expand-file-name path))
        (now (rsr/agent-sessions--now)))
    (unless keys
      (error "Session has no durable identity to attach a file to"))
    (rsr/agent-sessions--files-collapse keys)
    (rsr/agent-sessions--snapshot-file (car keys) path)
    (let* ((table (rsr/agent-sessions--shared-files-table))
           (primary (car keys))
           (files (gethash primary table))
           (existing (seq-find (lambda (f) (equal (plist-get f :path) path))
                               files))
           (file (list :path path
                       :label (or (and label (not (string-empty-p label)) label)
                                  (and existing (plist-get existing :label)))
                       :shared-at (or (and existing (plist-get existing :shared-at))
                                      now)
                       :updated-at now
                       :visited-at nil)))
      (puthash primary
               (if existing
                   (mapcar (lambda (f) (if (eq f existing) file f)) files)
                 (append files (list file)))
               table)
      (rsr/agent-sessions--shared-file-write primary file)
      (rsr/agent-sessions--shared-paths-invalidate)
      file)))

(defun rsr/agent-sessions--detach-file (session path)
  "Remove PATH from SESSION's shared files; return non-nil if it was attached.
The file on disk is never touched — this drops the pointer to it, nothing more."
  (let ((table (rsr/agent-sessions--shared-files-table))
        (db (rsr/agent-sessions--db))
        (removed nil))
    (dolist (key (rsr/agent-sessions--session-note-keys session))
      (let ((files (gethash key table)))
        (when (seq-find (lambda (f) (equal (plist-get f :path) path)) files)
          (puthash key
                   (seq-remove (lambda (f) (equal (plist-get f :path) path))
                               files)
                   table)
          (sqlite-execute db "DELETE FROM shared_files
                               WHERE kind = ? AND key = ? AND path = ?"
                          (append key (list path)))
          (setq removed t))))
    (when removed (rsr/agent-sessions--shared-paths-invalidate))
    removed))

(defun rsr/agent-sessions--set-visited (match-fn visitedp)
  "Set the visited state of every shared file MATCH-FN accepts.
Returns non-nil when something actually changed, so callers can skip a render.
Matching is by predicate rather than by (session, path) because the two callers
want different tests — a dashboard command knows the exact stored path, while
the focus hook only knows the true name of a buffer's file — and because a file
shared with two sessions should stop nagging from both once it has been read."
  (let ((db (rsr/agent-sessions--db))
        (stamp (and visitedp (rsr/agent-sessions--now)))
        (changed nil))
    (maphash
     (lambda (key files)
       (dolist (f files)
         (when (and (funcall match-fn f)
                    (not (eq (null (plist-get f :visited-at)) (null stamp))))
           (plist-put f :visited-at stamp)
           (sqlite-execute db "UPDATE shared_files SET visited_at = ?
                                WHERE kind = ? AND key = ? AND path = ?"
                           (list stamp (car key) (cadr key)
                                 (plist-get f :path)))
           (setq changed t))))
     (rsr/agent-sessions--shared-files-table))
    changed))

(defun rsr/agent-sessions--revert-shared-file-buffer (path)
  "Refresh an unmodified buffer already visiting PATH from disk.
Do not create a buffer for PATH, and never replace unsaved buffer changes."
  (when-let ((buffer (find-buffer-visiting path)))
    (with-current-buffer buffer
      (unless (buffer-modified-p)
        (revert-buffer t t)))))

;;;###autoload
(defun rsr/agent-sessions-share-file (session-id path &optional label
                                                agent-session-id)
  "Attach PATH to the agent session running in terminal SESSION-ID.
The `emacs-share file' entry point calls over emacsclient, so SESSION-ID is
the terminal's EMACS_AGENT_SESSION_ID — the id the shell has.  When
AGENT-SESSION-ID is supplied, it is the agent's durable thread identity and
takes precedence because a shared daemon can retain another terminal's id.
If an unmodified buffer already visits PATH, refresh it from disk; modified
buffers are left alone so sharing can never discard unsaved work.
Returns a string for the caller to print: emacsclient is the agent's only
channel back, so a failure has to be reported in the value, not signalled."
  (let ((session (rsr/agent-sessions--session-for-share
                  session-id agent-session-id)))
    (cond
     ((null session)
      (if (and agent-session-id (not (string-empty-p agent-session-id)))
          (format "No Emacs agent session registered for agent id %s"
                  agent-session-id)
        (format "No Emacs terminal registered for session id %s" session-id)))
     ((not (file-exists-p path))
      (format "No such file: %s" path))
     (t
      (rsr/agent-sessions--revert-shared-file-buffer path)
      (rsr/agent-sessions--share-file session path label)
      (rsr/agent-sessions--refresh-if-visible)
      (format "Shared %s" (abbreviate-file-name (expand-file-name path)))))))

(defun rsr/agent-sessions--shared-links-table ()
  "Return the shared-links table, loading it from the database once."
  (or rsr/agent-sessions--shared-links
      (setq rsr/agent-sessions--shared-links
            (let ((table (make-hash-table :test 'equal)))
              (pcase-dolist
                  (`(,owner-kind ,owner-key ,link-kind ,url ,label
                                  ,shared ,updated ,visited)
                   (sqlite-select
                    (rsr/agent-sessions--db)
                    "SELECT owner_kind, owner_key, link_kind, url, label,
                            shared_at, updated_at, visited_at
                       FROM shared_links ORDER BY shared_at, link_kind"))
                (let ((key (list owner-kind owner-key)))
                  (puthash key
                           (append (gethash key table)
                                   (list (list :kind link-kind :url url
                                               :label label :shared-at shared
                                               :updated-at updated
                                               :visited-at visited)))
                           table)))
              table))))

(defun rsr/agent-sessions--link-note-key (url)
  "Note key for the shared external link at URL."
  (list "link" url))

(defun rsr/agent-sessions--links-scope (session)
  "Manual-order scope for SESSION's shared external links."
  (list "links" (or (cadr (car (rsr/agent-sessions--session-note-keys session)))
                    "?")))

(defun rsr/agent-sessions--session-links (session)
  "External links shared with SESSION, in display order."
  (let ((table (rsr/agent-sessions--shared-links-table))
        links)
    (dolist (key (rsr/agent-sessions--session-note-keys session))
      (setq links (append links (copy-sequence (gethash key table)))))
    ;; The jump keeps its own kinds in the same table; the dashboard draws
    ;; only the kinds it labels.
    (setq links (seq-filter (lambda (link) (assoc (plist-get link :kind)
                                                  rsr/agent-sessions--link-kind-labels))
                            links))
    (rsr/agent-sessions--apply-manual-order
     (rsr/agent-sessions--links-scope session)
     (lambda (link) (plist-get link :url))
     (sort links (lambda (a b) (< (plist-get a :shared-at)
                                  (plist-get b :shared-at)))))))

(defun rsr/agent-sessions--shared-link-write (key link)
  "Upsert LINK under durable session identity KEY in the database."
  (sqlite-execute
   (rsr/agent-sessions--db)
   "INSERT INTO shared_links
      (owner_kind, owner_key, link_kind, url, label,
       shared_at, updated_at, visited_at)
    VALUES (?, ?, ?, ?, ?, ?, ?, ?)
    ON CONFLICT(owner_kind, owner_key, url) DO UPDATE
      SET link_kind  = excluded.link_kind,
          label      = excluded.label,
          updated_at = excluded.updated_at,
          visited_at = excluded.visited_at"
   (append key (list (plist-get link :kind)
                     (plist-get link :url)
                     (plist-get link :label)
                     (plist-get link :shared-at)
                     (plist-get link :updated-at)
                     (plist-get link :visited-at)))))

(defun rsr/agent-sessions--links-collapse (keys)
  "Move links stored under the less durable KEYS onto (car KEYS)."
  (let* ((table (rsr/agent-sessions--shared-links-table))
         (primary (car keys))
         (db (rsr/agent-sessions--db))
         (kept (gethash primary table))
         moved)
    (dolist (key (cdr keys))
      (when-let ((links (gethash key table)))
        (dolist (link links)
          (unless (seq-find
                   (lambda (candidate)
                     (equal (plist-get candidate :url)
                            (plist-get link :url)))
                   (append kept moved))
            (push link moved)))
        (remhash key table)
        (sqlite-execute
         db "DELETE FROM shared_links WHERE owner_kind = ? AND owner_key = ?"
         key)))
    (when moved
      (setq moved (nreverse moved))
      (puthash primary (append kept moved) table)
      (dolist (link moved)
        (rsr/agent-sessions--shared-link-write primary link)))))

(defun rsr/agent-sessions--share-link (session kind url label)
  "Attach KIND link URL with LABEL to SESSION.
An identical registration is a no-op, including preserving its visited state.
Changing the label updates that URL and marks it unvisited, while preserving
its original display position."
  (let ((keys (rsr/agent-sessions--session-note-keys session))
        (now (rsr/agent-sessions--now)))
    (unless keys
      (error "Session has no durable identity to attach a link to"))
    (rsr/agent-sessions--links-collapse keys)
    (let* ((table (rsr/agent-sessions--shared-links-table))
           (primary (car keys))
           (links (gethash primary table))
           (existing (seq-find
                      (lambda (link) (equal (plist-get link :url) url))
                      links))
           (label (or (and label (not (string-empty-p label)) label)
                      (and existing (plist-get existing :label)))))
      (if (and existing
               (equal kind (plist-get existing :kind))
               (equal label (plist-get existing :label)))
          existing
        (let ((link (list :kind kind :url url :label label
                          :shared-at (or (and existing
                                               (plist-get existing :shared-at))
                                         now)
                          :updated-at now
                          :visited-at nil)))
          (puthash primary
                   (if existing
                       (mapcar (lambda (candidate)
                                 (if (eq candidate existing) link candidate))
                               links)
                     (append links (list link)))
                   table)
          (rsr/agent-sessions--shared-link-write primary link)
          link)))))

(defun rsr/agent-sessions--detach-link (session url)
  "Remove the link at URL from SESSION; return non-nil if attached."
  (let ((table (rsr/agent-sessions--shared-links-table))
        (db (rsr/agent-sessions--db))
        removed)
    (dolist (key (rsr/agent-sessions--session-note-keys session))
      (let ((links (gethash key table)))
        (when (seq-find (lambda (link) (equal (plist-get link :url) url))
                        links)
          (puthash key
                   (seq-remove
                    (lambda (link) (equal (plist-get link :url) url))
                    links)
                   table)
          (sqlite-execute
           db
           "DELETE FROM shared_links
             WHERE owner_kind = ? AND owner_key = ? AND url = ?"
           (append key (list url)))
          (setq removed t))))
    removed))

(defun rsr/agent-sessions--set-link-visited (match-fn visitedp)
  "Set visited state of every shared link accepted by MATCH-FN."
  (let ((db (rsr/agent-sessions--db))
        (stamp (and visitedp (rsr/agent-sessions--now)))
        changed)
    (maphash
     (lambda (key links)
       (dolist (link links)
         (when (and (funcall match-fn link)
                    (not (eq (null (plist-get link :visited-at))
                             (null stamp))))
           (plist-put link :visited-at stamp)
           (sqlite-execute
            db
            "UPDATE shared_links SET visited_at = ?
              WHERE owner_kind = ? AND owner_key = ? AND url = ?"
            (list stamp (car key) (cadr key) (plist-get link :url)))
           (setq changed t))))
     (rsr/agent-sessions--shared-links-table))
    changed))

;;;###autoload
(defun rsr/agent-sessions-share-link (session-id kind url &optional label
                                                agent-session-id)
  "Attach a typed external link to the session in terminal SESSION-ID.
KIND is `linear' or `pr'; URL must be HTTP(S).  Re-registering the same value
is idempotent.  AGENT-SESSION-ID, when supplied, is the durable agent thread
identity and takes precedence over SESSION-ID.  Returns a printable status
string for `emacs-share link'."
  (let ((session (rsr/agent-sessions--session-for-share
                  session-id agent-session-id)))
    (cond
     ((null session)
      (if (and agent-session-id (not (string-empty-p agent-session-id)))
          (format "No Emacs agent session registered for agent id %s"
                  agent-session-id)
        (format "No Emacs terminal registered for session id %s" session-id)))
     ((not (assoc kind rsr/agent-sessions--link-kind-labels))
      (format "Unknown link kind `%s'; expected linear or pr" kind))
     ((not (string-match-p "\\`https?://[^[:space:]]+\\'" url))
      (format "Invalid link URL: %s" url))
     (t
      (rsr/agent-sessions--share-link session kind url label)
      (rsr/agent-sessions--refresh-if-visible)
      (format "Linked %s: %s" kind url)))))

(defun rsr/agent-sessions--registered-folders-table ()
  "Return the registered-folders table, loading it from the database once."
  (or rsr/agent-sessions--registered-folders
      (setq rsr/agent-sessions--registered-folders
            (let ((table (make-hash-table :test 'equal)))
              (pcase-dolist (`(,owner-kind ,owner-key ,kind ,path)
                             (sqlite-select
                              (rsr/agent-sessions--db)
                              "SELECT owner_kind, owner_key, folder_kind, path
                                 FROM registered_folders ORDER BY shared_at, rowid"))
                (let ((key (cons (list owner-kind owner-key) kind)))
                  (puthash key (append (gethash key table) (list path)) table)))
              table))))

(defun rsr/agent-sessions--session-folder-paths (session kind)
  "Folders of KIND (\"plans\" or \"code\") registered for SESSION, oldest first.
Every identity the session has held is read, like notes and links, so a
folder registered on a bare terminal is still found once the agent has an id."
  (let ((table (rsr/agent-sessions--registered-folders-table))
        paths)
    (dolist (key (rsr/agent-sessions--session-note-keys session))
      (dolist (path (gethash (cons key kind) table))
        (unless (member path paths)
          (setq paths (append paths (list path))))))
    paths))

(defun rsr/agent-sessions--register-folder (session kind path)
  "Register PATH as SESSION's folder of KIND.
A session works on one task, so a new Plans folder replaces the old one; a
task may span several repositories, so code folders accumulate, each once."
  (let ((keys (rsr/agent-sessions--session-note-keys session))
        (table (rsr/agent-sessions--registered-folders-table))
        (db (rsr/agent-sessions--db)))
    (unless keys
      (error "Session has no durable identity to register a folder on"))
    (let* ((primary (car keys))
           (slot (cons primary kind))
           (paths (gethash slot table)))
      (with-sqlite-transaction db
        (when (equal kind "plans")
          (sqlite-execute db "DELETE FROM registered_folders
                               WHERE owner_kind = ? AND owner_key = ?
                                 AND folder_kind = ?"
                          (append primary (list kind)))
          (setq paths nil))
        (unless (member path paths)
          (sqlite-execute db "INSERT OR IGNORE INTO registered_folders
                              VALUES (?, ?, ?, ?, ?)"
                          (append primary
                                  (list kind path (rsr/agent-sessions--now))))
          (setq paths (append paths (list path)))))
      (puthash slot paths table)
      paths)))

;;;###autoload
(defun rsr/agent-sessions-share-folder (session-id kind path &optional
                                                  agent-session-id)
  "Register PATH as the KIND folder of the session in terminal SESSION-ID.
The `emacs-share folder' entry point: a workflow stage tells the dashboard
where its task's Plans folder and code live, so `O' can open them without
guessing.  KIND is \"plans\" or \"code\".  SESSION-ID and AGENT-SESSION-ID
resolve as in `rsr/agent-sessions-share-link'.  Returns a printable status."
  (let ((session (rsr/agent-sessions--session-for-share
                  session-id agent-session-id))
        (path (and path (not (string-empty-p path))
                   (file-name-as-directory (expand-file-name path)))))
    (cond
     ((null session)
      (if (and agent-session-id (not (string-empty-p agent-session-id)))
          (format "No Emacs agent session registered for agent id %s"
                  agent-session-id)
        (format "No Emacs terminal registered for session id %s" session-id)))
     ((not (member kind rsr/agent-sessions--folder-kinds))
      (format "Unknown folder kind `%s'; expected plans or code" kind))
     ((or (null path) (not (file-directory-p path)))
      (format "No such directory: %s" (or path "")))
     (t
      (rsr/agent-sessions--register-folder session kind path)
      (rsr/agent-sessions--refresh-if-visible)
      (format "Folder %s: %s" kind path)))))

(defun rsr/agent-sessions--file-at-point ()
  "Return (SESSION PATH FILE) for the shared-file row at point, or nil.
Point may be on the row itself or inside a note rendered under it, which
resolves to the file the note is about — the same courtesy
`rsr/agent-sessions--note-target-at-point' extends."
  (let ((section (magit-current-section)))
    (when (and section (eq (oref section type) 'rsr/agent-session-note))
      (setq section (oref section parent)))
    (when (and section (eq (oref section type) 'rsr/agent-session-file))
      (let* ((path (oref section value))
             (row (rsr/agent-sessions--enclosing-section 'rsr/agent-session-row))
             (session (and row (rsr/agent-sessions--session-for-id
                                (oref row value)))))
        (when session
          (list session path
                (seq-find (lambda (f) (equal (plist-get f :path) path))
                          (rsr/agent-sessions--session-files session))))))))

(defun rsr/agent-sessions--link-at-point ()
  "Return (SESSION KIND LINK) for the shared-link row at point, or nil.
Point may be on the link row or inside its note."
  (let ((section (magit-current-section)))
    (when (and section (eq (oref section type) 'rsr/agent-session-note))
      (setq section (oref section parent)))
    (when (and section (eq (oref section type) 'rsr/agent-session-link))
      (let* ((url (oref section value))
             (row (rsr/agent-sessions--enclosing-section 'rsr/agent-session-row))
             (session (and row (rsr/agent-sessions--session-for-id
                                (oref row value)))))
        (when session
          (list session url
                (seq-find (lambda (link)
                            (equal (plist-get link :url) url))
                          (rsr/agent-sessions--session-links session))))))))

(defun rsr/agent-sessions--linear-issue-id (url)
  "Return the issue identifier, such as \"EX-5\", in Linear URL, or nil."
  (when (string-match "/issue/\\([A-Za-z][A-Za-z0-9]*-[0-9]+\\)" url)
    (upcase (match-string 1 url))))

(defun rsr/agent-sessions--linear-heading (url)
  "Return a marker at the heading for Linear URL's issue, or nil.
The heading is the one in `rsr/agent-sessions-linear-org-file' whose
ID-LINEAR property is the issue identifier in URL.  This is a line search,
not `org-find-property': linear-emacs writes multi-line DESCRIPTION values
into the drawer, which Org then no longer parses as a property drawer."
  (let ((id (rsr/agent-sessions--linear-issue-id url))
        (file rsr/agent-sessions-linear-org-file))
    (when (and id file (file-readable-p file))
      (with-current-buffer (find-file-noselect file)
        (org-with-wide-buffer
         (goto-char (point-min))
         (let ((case-fold-search t))
           (when (re-search-forward
                  (concat "^[ \t]*:ID-LINEAR:[ \t]+" (regexp-quote id) "[ \t]*$")
                  nil t)
             (org-back-to-heading t)
             (point-marker))))))))

(defun rsr/agent-sessions--open-linear-app (url)
  "Open URL in `rsr/agent-sessions-linear-app', or the browser without it."
  (let ((app rsr/agent-sessions-linear-app))
    (if (and app (eq system-type 'darwin) (file-directory-p app))
        (call-process "open" nil 0 nil "-a" app url)
      (browse-url url))))

(defun rsr/agent-sessions--show-linear-heading (url display-fn)
  "Show Linear URL's Org heading with DISPLAY-FN, else open URL in the app."
  (let ((marker (rsr/agent-sessions--linear-heading url)))
    (if (not marker)
        (rsr/agent-sessions--open-linear-app url)
      (let* ((buf (marker-buffer marker))
             (shown (funcall display-fn buf))
             (window (if (windowp shown) shown (get-buffer-window buf))))
        (with-selected-window (or window (selected-window))
          (with-current-buffer buf
            (when (or (< marker (point-min)) (> marker (point-max)))
              (widen))
            (goto-char marker)
            (org-fold-show-context)
            (org-fold-show-entry)
            (when window (recenter 0)))))
      (set-marker marker nil))))

(defun rsr/agent-sessions--open-link-at-point (&optional linear-fn)
  "Open the shared external link at point and clear its highlight.
A Linear link goes to LINEAR-FN, called with its URL, when given; every
other link opens with `browse-url'."
  (pcase (rsr/agent-sessions--link-at-point)
    (`(,_session ,_kind ,link)
     (let ((url (plist-get link :url)))
       (when (rsr/agent-sessions--set-link-visited
              (lambda (candidate)
                (equal (plist-get candidate :url) url))
              t)
         (rsr/agent-sessions--refresh-if-visible))
       (if (and linear-fn (equal (plist-get link :kind) "linear"))
           (funcall linear-fn url)
         (browse-url url))))))

(defun rsr/agent-sessions--open-file-at-point (display-fn)
  "Open the shared file at point with DISPLAY-FN, clearing its highlight.
The refresh happens before DISPLAY-FN runs so the dashboard's point
restoration is not competing with whatever DISPLAY-FN does to the windows."
  (pcase (rsr/agent-sessions--file-at-point)
    (`(,_session ,path ,_file)
     (if (not (file-exists-p path))
         (message "File no longer exists: %s" (abbreviate-file-name path))
       (when (rsr/agent-sessions--set-visited
              (lambda (f) (equal (plist-get f :path) path)) t)
         (rsr/agent-sessions--refresh-if-visible))
       (funcall display-fn (find-file-noselect path))))))

(defun rsr/agent-sessions-show-file-diff ()
  "Show the latest committed diff for the shared file at point, then mark it read.
The Magit revision buffer is limited to that file.  If the file is outside a
Git repository or has no committed history, leave its unread state unchanged."
  (interactive)
  (pcase (rsr/agent-sessions--file-at-point)
    (`(,_session ,path ,_file)
     (let* ((root (magit-toplevel (file-name-directory path)))
            (relative (and root (file-relative-name path root)))
            (default-directory (or root default-directory))
            (commit (and root
                         (magit-git-string "log" "-1" "--format=%H"
                                           "--follow" "--" relative))))
       (unless root
         (user-error "File is not in a Git repository"))
       (unless commit
         (user-error "File has no committed diff"))
       ;; Magit shows a diff with `display-buffer''s default, which splits
       ;; the window beside the side-window dashboard; replace it instead.
       (let ((display-buffer-overriding-action rsr/agent-sessions-other-window-action))
         (magit-show-commit commit (car (magit-show-commit--arguments))
                            (list relative)))
       (when (rsr/agent-sessions--set-visited
              (lambda (file) (equal (plist-get file :path) path)) t)
         (rsr/agent-sessions--refresh-if-visible))))
    (_ (message "No shared file at point."))))

(defun rsr/agent-sessions-show-file-submission-diff ()
  "Show the diff between the latest two submissions of the file at point.
Unlike `rsr/agent-sessions-show-file-diff', this compares cached copies made at
share time and therefore works without Git and across uncommitted edits.  If
the file predates snapshot support, save its current contents as the first
snapshot instead.  Mark the file read only after a diff is successfully
produced."
  (interactive)
  (pcase (rsr/agent-sessions--file-at-point)
    (`(,session ,path ,_file)
     (let* ((keys (rsr/agent-sessions--session-note-keys session))
            (snapshot (rsr/agent-sessions--file-snapshot-row keys path)))
       (if (not snapshot)
           (progn
             (unless (file-exists-p path)
               (user-error "File no longer exists: %s"
                           (abbreviate-file-name path)))
             (rsr/agent-sessions--snapshot-file (car keys) path)
             (message "Saved current file as its first submitted snapshot"))
         (let ((previous (plist-get snapshot :previous-path))
               (current (plist-get snapshot :current-path)))
           (unless previous
             (user-error "File has only one submitted version"))
           (unless (and (file-exists-p previous) (file-exists-p current))
             (user-error "Submitted-version cache is incomplete"))
           (let* ((name (file-name-nondirectory path))
                  (buffer-name (format "*Agent submission diff: %s*" name))
                  (buffer (diff-no-select previous current "-u" t
                                          (get-buffer-create buffer-name))))
             (with-current-buffer buffer
               (setq-local header-line-format
                           (format "Submitted versions of %s"
                                   (abbreviate-file-name path))))
             (when (rsr/agent-sessions--set-visited
                    (lambda (file) (equal (plist-get file :path) path)) t)
               (rsr/agent-sessions--refresh-if-visible))
             (pop-to-buffer buffer rsr/agent-sessions-other-window-action))))))
    (_ (message "No shared file at point."))))

(defface rsr/agent-session-file-unvisited
  '((t :inherit rsr/agent-session-needs-attention))
  "Face for a shared file not opened since the agent last shared it.
Inherits the needs-attention face deliberately: an unread file and a waiting
session are the same claim on the user's attention, and the dashboard should
not make them learn two highlights for it.")

(defface rsr/agent-session-file
  '((t :inherit default))
  "Face for a shared file the user has already opened.")

(defface rsr/agent-session-link-unvisited
  '((t :inherit rsr/agent-session-needs-attention))
  "Face for an external link not opened since the agent registered it.")

(defface rsr/agent-session-link
  '((t :inherit link :underline nil))
  "Face for the URL of an external link the user has already opened.
Only the URL carries it, and without `link''s underline: spread over the whole
row, the underline ran from the left edge and read as a rule between rows.")

(provide 'agent-sessions-shared)

;;; agent-sessions-shared.el ends here
