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
(require 'agent-workspace)
(require 'agent-attachments)

;; Since schema 4 the files an agent sent are inbox attachments of its
;; session (agent-attachments.el), and its links and registered folders plain
;; attachments.  The functions below keep their old signatures and return
;; shapes over that store until their last callers move to it: the dashboard's
;; file and link rows, the workflow and `emacs-share'.  What they read is
;; cached, since the render path must not query the database; every write to
;; the store drops the caches (`rsr/agent-attachments--changed').

(defun rsr/agent-sessions--attachment-time (value)
  "VALUE, a time kept in a TEXT column, as an integer; nil stays nil."
  (cond ((null value) nil)
        ((numberp value) value)
        (t (string-to-number value))))

(defun rsr/agent-sessions--shared-files-table ()
  "Return the files sent to sessions, by session key, loading them once.
A hash (\"session\" KEY) -> plists (:id :path :label :shared-at :updated-at
:visited-at :snapshot-key :snapshot-path), first sent first: the sessions'
inbox files, :visited-at being when one was read and the snapshot pair
naming its saved versions."
  (or rsr/agent-sessions--shared-files
      (setq rsr/agent-sessions--shared-files
            (let ((table (make-hash-table :test 'equal)))
              (pcase-dolist (`(,id ,key ,target ,label ,shared ,updated ,read
                                   ,snapshot-kind ,snapshot-key ,snapshot-path)
                             (sqlite-select
                              (rsr/agent-sessions--db)
                              "SELECT id, owner_key, target, label, attached_at, updated_at,
                                      read_at, snapshot_kind, snapshot_key, snapshot_path
                                 FROM attachments
                                WHERE owner_kind = 'session' AND category = 'inbox'
                                  AND target LIKE 'file:%'
                                ORDER BY CAST(attached_at AS INTEGER), target"))
                (let ((k (list "session" key)))
                  (puthash k
                           (append (gethash k table)
                                   (list (list :id id
                                               :path (substring target 5)
                                               :label label
                                               :shared-at (rsr/agent-sessions--attachment-time shared)
                                               :updated-at (rsr/agent-sessions--attachment-time updated)
                                               :visited-at (rsr/agent-sessions--attachment-time read)
                                               :snapshot-key (and snapshot-key
                                                                  (list snapshot-kind snapshot-key))
                                               :snapshot-path snapshot-path)))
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
    (dolist (key (rsr/agent-sessions--member-keys session))
      ;; `append' shares the tail of its last argument, and `sort' is
      ;; destructive — without the copy this would reorder the stored list.
      (setq files (append files (copy-sequence (gethash (list "session" key) table)))))
    (rsr/agent-sessions--apply-manual-order
     (rsr/agent-sessions--files-scope session)
     (lambda (f) (plist-get f :path))
     (sort files (lambda (a b) (< (plist-get a :shared-at)
                                  (plist-get b :shared-at)))))))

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

(defun rsr/agent-sessions--file-snapshot-cache-directory (key path)
  "Return the private cache directory for the shared PATH owned by KEY."
  (expand-file-name
   (secure-hash 'sha256 (prin1-to-string (append key (list path))))
   rsr/agent-sessions-file-snapshot-directory))

(defun rsr/agent-sessions--snapshot-file (key path &optional source)
  "Save SOURCE (PATH by default) as the current submitted version owned by KEY.
KEY and PATH name the versions (their `shared_file_snapshots' row); SOURCE is
the file whose bytes are saved, which differs when PATH is the spelling an
older row was saved under.  The formerly current copy becomes the previous
copy.  Return the new snapshot row plist.  A missing cache file is treated
like a first share, since a cache may be cleared independently of the
database."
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
          (copy-file (or source path) incoming t)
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

(defun rsr/agent-sessions--share-file (session path label)
  "Send PATH to SESSION with LABEL, unread.  Return the file plist.
It is an inbox attachment of SESSION, which becomes a member first when it
is not one.  Sending a path already there marks it unread again and saves
its new version, keeping its place and its label.  Its versions are saved
under the row's snapshot pair, so a row that has moved keeps them."
  (let* ((key (plist-get (rsr/agent-workspace--ensure-member session) :key))
         (owner (rsr/agent-attachments--owner 'session key))
         (target (rsr/agent-sessions--canonical-target
                  (concat "file:" (expand-file-name path))))
         (existing (seq-find (lambda (row) (equal (plist-get row :target) target))
                             (rsr/agent-attachments--rows (list owner) nil 'inbox)))
         (snapshot-key (if (plist-get existing :snapshot-key)
                           (list (plist-get existing :snapshot-kind)
                                 (plist-get existing :snapshot-key))
                         (list "session" key)))
         (snapshot-path (or (plist-get existing :snapshot-path) (substring target 5))))
    ;; A row converted from schema 3 names its versions by the path as it was
    ;; spelled then; that is only their name.  What is saved is the file sent,
    ;; never what the old spelling points at now.
    (rsr/agent-sessions--snapshot-file snapshot-key snapshot-path (substring target 5))
    (let ((id (plist-get (rsr/agent-attachments--attach
                          owner 'file target
                          (and label (not (string-empty-p label)) label)
                          'inbox)
                         :id)))
      (rsr/agent-attachments--set-snapshot id (car snapshot-key) (cadr snapshot-key)
                                           snapshot-path)
      (rsr/agent-sessions--shared-paths-invalidate)
      (seq-find (lambda (f) (eql id (plist-get f :id)))
                (gethash (list "session" key) (rsr/agent-sessions--shared-files-table))))))

(defun rsr/agent-sessions--detach-file (session path)
  "Remove PATH from SESSION's shared files; return non-nil if it was attached.
The file on disk is never touched — this drops the pointer to it, nothing more."
  (let ((target (rsr/agent-sessions--canonical-target (concat "file:" path)))
        removed)
    (dolist (key (rsr/agent-sessions--member-keys session))
      (dolist (row (rsr/agent-attachments--rows
                    (list (rsr/agent-attachments--owner 'session key)) nil 'inbox))
        (when (equal (plist-get row :target) target)
          (rsr/agent-attachments--detach (plist-get row :id))
          (setq removed t))))
    removed))

(defun rsr/agent-sessions--set-visited (match-fn visitedp)
  "Set the read state of every shared file MATCH-FN accepts.
Returns non-nil when something actually changed, so callers can skip a render.
Matching is by predicate rather than by (session, path) because the two callers
want different tests — a dashboard command knows the exact stored path, while
the focus hook only knows the true name of a buffer's file — and because a file
shared with two sessions should stop nagging from both once it has been read.
Reading marks the inbox row read; it stays in the inbox until it is brought in
or dismissed."
  (let ((stamp (and visitedp (number-to-string (rsr/agent-sessions--now))))
        changed)
    (maphash
     (lambda (_key files)
       (dolist (f files)
         (when (and (funcall match-fn f)
                    (not (eq (null (plist-get f :visited-at)) (null stamp))))
           (push (plist-get f :id) changed))))
     (rsr/agent-sessions--shared-files-table))
    (dolist (id changed)
      (rsr/agent-attachments--set id 'read_at stamp)
      (when stamp (rsr/agent-attachments--set id 'visited_at stamp)))
    changed))

(defun rsr/agent-sessions--revert-shared-file-buffer (path)
  "Refresh an unmodified buffer already visiting PATH from disk.
Do not create a buffer for PATH, and never replace unsaved buffer changes."
  (when-let ((buffer (find-buffer-visiting path)))
    (with-current-buffer buffer
      (unless (buffer-modified-p)
        (revert-buffer t t)))))

;;;; `emacs-share attach': the one entry point of the CLI

(defconst rsr/agent-sessions--share-path-kinds
  '(plan codebase worktree file agenda note)
  "The kinds whose target is a file or a directory on disk.")

(defun rsr/agent-sessions--share-resolve (kind target)
  "Resolve `emacs-share's KIND name and TARGET to (KIND-SYMBOL . TARGET).
KIND is a registry kind (`rsr/agent-attachments-kinds') or one of the old
words: `plans' is a `plan', `linear' an `issue', and `code' a `codebase' or
a `worktree' at a checkout's root, else a `file'.  A path kind's TARGET must
exist and is returned as its canonical `file:' link; a URL kind's must be
HTTP(S).  Signal `user-error' with the message the caller prints."
  (let ((name kind)
        (kind (cond ((equal kind "plans") 'plan)
                    ((equal kind "linear") 'issue)
                    ((equal kind "code") 'code)
                    (t (let ((symbol (and (stringp kind) (intern-soft kind))))
                         (and symbol (rsr/agent-attachments--kind symbol) symbol))))))
    (unless kind
      ;; `format', not `user-error''s own: the printed text keeps its quotes.
      (user-error "%s" (format "Unknown kind `%s'; expected %s" name
                               (mapconcat (lambda (k) (symbol-name (plist-get k :kind)))
                                          rsr/agent-attachments-kinds ", "))))
    (cond
     ((or (eq kind 'code) (memq kind rsr/agent-sessions--share-path-kinds))
      (let* ((link (if (string-prefix-p "file:" target) target (concat "file:" target)))
             (parts (rsr/agent-attachments--file-parts link))
             (path (expand-file-name (car parts))))
        (unless (file-exists-p path) (user-error "No such file: %s" path))
        (cons (if (eq kind 'code) (or (rsr/agent-sessions--checkout-kind path) 'file) kind)
              (rsr/agent-sessions--canonical-target (concat "file:" path (cdr parts))))))
     ((memq kind '(issue pr))
      (unless (string-match-p "\\`https?://[^[:space:]]+\\'" target)
        (user-error "Invalid link URL: %s" target))
      (cons kind target))
     (t (cons kind target)))))

(defun rsr/agent-sessions--attach-to (session kind target label category)
  "Attach canonical TARGET of KIND (a symbol) to SESSION; return the row's id.
SESSION becomes a member first when it is not one.  CATEGORY is `attachment'
or `inbox'.  Attaching a plan or a code folder again makes it the one
attached last, which a session's plan list puts first."
  (let* ((key (plist-get (rsr/agent-workspace--ensure-member session) :key))
         (id (plist-get (rsr/agent-attachments--attach
                         (rsr/agent-attachments--owner 'session key)
                         kind target label category)
                        :id)))
    (when (and (eq category 'attachment)
               (memq kind '(plan codebase worktree file)))
      (rsr/agent-attachments--touch id))
    id))

(defun rsr/agent-sessions--share-attach (terminal-id kind target label agent-sid to category)
  "Attach TARGET of KIND, as `emacs-share' names them, to a session; return (KIND TARGET).
The session is the one in terminal TO (or with agent id TO) when given, else
the caller's: TERMINAL-ID and AGENT-SID resolve as in
`rsr/agent-sessions--session-for-share', which prefers the agent id.  CATEGORY
is `attachment' or `inbox'; by default an `inbox' row (unread) when TO names
another session, else a plain attachment of the caller.  A file sent as inbox
has its versions saved (`rsr/agent-sessions--share-file'); an unmodified
buffer visiting it is refreshed from disk.  Signal `user-error' with the
message the caller prints."
  (let* ((to (and to (not (string-empty-p to)) to))
         (agent-sid (and agent-sid (not (string-empty-p agent-sid)) agent-sid))
         (session (if to
                      (or (rsr/agent-sessions--session-for-id to)
                          (rsr/agent-sessions--session-for-agent-id to))
                    (rsr/agent-sessions--session-for-share terminal-id agent-sid))))
    (unless session
      (user-error (if (and agent-sid (not to))
                      "No Emacs agent session registered for agent id %s"
                    "No Emacs terminal registered for session id %s")
                  (if to to (or agent-sid terminal-id))))
    (pcase-let* ((`(,kind . ,target) (rsr/agent-sessions--share-resolve kind target))
                 (category (or category (if to 'inbox 'attachment)))
                 (label (and label (not (string-empty-p label)) label))
                 (path (substring target 5)))
      (if (and (eq kind 'file) (eq category 'inbox)
               (not (string-search "::" target)) (file-regular-p path))
          (progn
            (rsr/agent-sessions--revert-shared-file-buffer path)
            (rsr/agent-sessions--share-file session path label))
        (rsr/agent-sessions--attach-to session kind target label category))
      (list kind target))))

;;;###autoload
(defun rsr/agent-sessions-share-attach (terminal-id kind target &optional label
                                                    agent-session-id to category)
  "Attach TARGET of KIND to the session in terminal TERMINAL-ID.
The `emacs-share attach' entry point, over emacsclient.  KIND is a name of
`rsr/agent-attachments-kinds', or `plans', `code' or `linear' as the
older verbs spell them; TARGET is a path (a file, a directory, or a
`::*Heading' link into one) or a URL; LABEL is optional.  AGENT-SESSION-ID,
when supplied, is the agent's durable thread identity and takes precedence
over TERMINAL-ID.  TO names another session, by terminal id or agent id: the
thing is then an unread inbox item of that session, and a file has its
versions saved; with none it is a plain attachment of the caller.  CATEGORY
\(`attachment' or `inbox') overrides that default.
Returns a string for the caller to print: \"Attached KIND: TARGET\", or the
refusal; emacsclient is the agent's only channel back, so a failure has to be
reported in the value, not signalled."
  (condition-case err
      (pcase-let ((`(,kind ,target)
                   (rsr/agent-sessions--share-attach
                    terminal-id kind target label agent-session-id to category)))
        (rsr/agent-sessions--refresh-if-visible)
        (format "Attached %s: %s" kind target))
    (user-error (error-message-string err))))

;;;###autoload
(defun rsr/agent-sessions-share-file (session-id path &optional label
                                                agent-session-id)
  "Send PATH to the agent session running in terminal SESSION-ID, unread.
The `emacs-share file' entry point calls over emacsclient, so SESSION-ID is
the terminal's EMACS_AGENT_SESSION_ID — the id the shell has (with `--to',
the receiver's).  When AGENT-SESSION-ID is supplied, it is the agent's
durable thread identity and takes precedence because a shared daemon can
retain another terminal's id.  It is `rsr/agent-sessions-share-attach' of
kind `file', as an inbox item: the hand-over verb stays inbox with or
without a receiver.
If an unmodified buffer already visits PATH, refresh it from disk; modified
buffers are left alone so sharing can never discard unsaved work.
Returns a string for the caller to print: emacsclient is the agent's only
channel back, so a failure has to be reported in the value, not signalled."
  (condition-case err
      (progn
        (rsr/agent-sessions--share-attach session-id "file" path label
                                          agent-session-id nil 'inbox)
        (rsr/agent-sessions--refresh-if-visible)
        (format "Shared %s" (abbreviate-file-name (expand-file-name path))))
    (user-error (error-message-string err))))

(defun rsr/agent-sessions--shared-links-table ()
  "Return the links attached to each owner, loading them once.
A hash (OWNER-KIND OWNER-KEY) -> plists (:id :kind :url :label :shared-at
:updated-at :visited-at), first attached first, of the plain attachments;
an `issue' is the dashboard's \"linear\" kind."
  (or rsr/agent-sessions--shared-links
      (setq rsr/agent-sessions--shared-links
            (let ((table (make-hash-table :test 'equal)))
              (pcase-dolist
                  (`(,id ,owner-kind ,owner-key ,kind ,url ,label ,shared ,updated ,visited)
                   (sqlite-select
                    (rsr/agent-sessions--db)
                    "SELECT id, owner_kind, owner_key, kind, target, label, attached_at,
                            updated_at, visited_at
                       FROM attachments WHERE category = 'attachment'
                      ORDER BY CAST(attached_at AS INTEGER), id"))
                (let ((key (list owner-kind owner-key)))
                  (puthash key
                           (append (gethash key table)
                                   (list (list :id id
                                               :kind (if (equal kind "issue") "linear" kind)
                                               :url url :label label
                                               :shared-at (rsr/agent-sessions--attachment-time shared)
                                               :updated-at (rsr/agent-sessions--attachment-time updated)
                                               :visited-at (rsr/agent-sessions--attachment-time visited))))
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
    (dolist (key (rsr/agent-sessions--member-keys session))
      (setq links (append links (copy-sequence (gethash (list "session" key) table)))))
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

(defun rsr/agent-sessions--detach-link (session url)
  "Remove the link at URL from SESSION; return non-nil if attached."
  (let (removed)
    (dolist (key (rsr/agent-sessions--member-keys session))
      (dolist (row (rsr/agent-attachments--rows
                    (list (rsr/agent-attachments--owner 'session key)) nil 'attachment))
        (when (equal (plist-get row :target) url)
          (rsr/agent-attachments--detach (plist-get row :id))
          (setq removed t))))
    removed))

(defun rsr/agent-sessions--set-link-visited (match-fn visitedp)
  "Set visited state of every shared link accepted by MATCH-FN."
  (let ((stamp (and visitedp (number-to-string (rsr/agent-sessions--now))))
        changed)
    (maphash
     (lambda (_key links)
       (dolist (link links)
         (when (and (funcall match-fn link)
                    (not (eq (null (plist-get link :visited-at)) (null stamp))))
           (push (plist-get link :id) changed))))
     (rsr/agent-sessions--shared-links-table))
    (dolist (id changed)
      (rsr/agent-attachments--set id 'visited_at stamp))
    changed))

;;;###autoload
(defun rsr/agent-sessions-share-link (session-id kind url &optional label
                                                agent-session-id to)
  "Attach a typed external link to the session in terminal SESSION-ID.
KIND is `linear' or `pr'; URL must be HTTP(S).  Re-registering the same value
is idempotent.  AGENT-SESSION-ID, when supplied, is the durable agent thread
identity and takes precedence over SESSION-ID.  With TO, a terminal id or
agent id, the link is an unread inbox item of that session instead of a plain
attachment of the caller.  Returns a printable status string for
`emacs-share link'; it is `rsr/agent-sessions-share-attach' of kind `issue'
or `pr'."
  (cond
   ((not (assoc kind rsr/agent-sessions--link-kind-labels))
    (format "Unknown link kind `%s'; expected linear or pr" kind))
   (t
    (let ((reply (rsr/agent-sessions-share-attach
                  session-id kind url label agent-session-id to)))
      (if (string-prefix-p "Attached" reply)
          (format "Linked %s: %s" kind url)
        reply)))))

(defun rsr/agent-sessions--registered-folders-table ()
  "Return each session's registered folders, loading them once.
A hash ((\"session\" KEY) . KIND) -> paths: KIND \"plans\" for a plan
attachment that is a folder, the one attached or registered last first;
\"code\" for a codebase, worktree or file attachment that is, oldest first."
  (or rsr/agent-sessions--registered-folders
      (setq rsr/agent-sessions--registered-folders
            (let ((table (make-hash-table :test 'equal)))
              (pcase-dolist (`(,key ,kind ,target)
                             (sqlite-select
                              (rsr/agent-sessions--db)
                              "SELECT owner_key, kind, target FROM attachments
                                WHERE owner_kind = 'session' AND category = 'attachment'
                                  AND kind IN ('plan', 'codebase', 'worktree', 'file')
                                  AND target LIKE 'file:%/'
                                ORDER BY CASE kind WHEN 'plan' THEN -CAST(updated_at AS INTEGER)
                                                   ELSE CAST(attached_at AS INTEGER) END,
                                         CASE kind WHEN 'plan' THEN -id ELSE id END"))
                (let ((slot (cons (list "session" key)
                                  (if (equal kind "plan") "plans" "code"))))
                  (puthash slot (append (gethash slot table) (list (substring target 5)))
                           table)))
              table))))

(defun rsr/agent-sessions--session-folder-paths (session kind)
  "Folders of KIND (\"plans\" or \"code\") registered for SESSION.
Its Plans folder first, the one registered last, then the others attached;
code folders oldest first.
Every identity the session has held is read, like notes and links, so a
folder registered on a bare terminal is still found once the agent has an id."
  (let ((table (rsr/agent-sessions--registered-folders-table))
        paths)
    (dolist (key (rsr/agent-sessions--member-keys session))
      (dolist (path (gethash (cons (list "session" key) kind) table))
        (unless (member path paths)
          (setq paths (append paths (list path))))))
    paths))

(defun rsr/agent-sessions--register-folder (session kind path)
  "Register PATH as SESSION's folder of KIND; return SESSION's folders of KIND.
A plain attachment of SESSION: \"plans\" a plan, \"code\" a codebase or a
worktree at a checkout's root, else a file.  Registering only adds: a
folder already attached keeps its label, and no other is removed.  A session
works on one task, so the Plans folder registered last is its plan, listed
first; a task may span several repositories, so code folders accumulate."
  (let* ((key (plist-get (rsr/agent-workspace--ensure-member session) :key))
         (owner (rsr/agent-attachments--owner 'session key))
         (dir (file-name-as-directory (expand-file-name path)))
         (target (rsr/agent-sessions--canonical-target (concat "file:" dir))))
    (rsr/agent-attachments--touch
     (plist-get (rsr/agent-attachments--attach
                 owner
                 (if (equal kind "plans") 'plan (or (rsr/agent-sessions--checkout-kind dir) 'file))
                 target)
                :id))
    (rsr/agent-sessions--session-folder-paths session kind)))

;;;###autoload
;;;###autoload
(defun rsr/agent-sessions-share-history (terminal-id &optional agent-session-id)
  "The history of the workspace the calling session is in, as text.
The `emacs-share history' entry point: an agent in a workspace can read what
earlier workspaces of its name held.  TERMINAL-ID and AGENT-SESSION-ID resolve
as in `rsr/agent-sessions-share-link'.  One line per thing, oldest workspace
first: \"ENDED<TAB>OWNER<TAB>KIND<TAB>LABEL<TAB>TARGET\", and a line
\"ENDED<TAB>folder NAME\" for each folder.  \"No history\" when there is none."
  (let ((session (rsr/agent-sessions--session-for-share terminal-id agent-session-id)))
    (if (null session)
        (if (and agent-session-id (not (string-empty-p agent-session-id)))
            (format "No Emacs agent session registered for agent id %s" agent-session-id)
          (format "No Emacs terminal registered for session id %s" terminal-id))
      (let* ((key (rsr/agent-workspace--session-key session))
             (member (and key (rsr/agent-workspace--member key)))
             (workspace (and member (rsr/agent-workspace--get (plist-get member :workspace-id)))))
        (if workspace
            (rsr/agent-attachments--history-lines (plist-get workspace :name))
          "No history")))))

(defun rsr/agent-sessions-share-folder (session-id kind path &optional
                                                  agent-session-id)
  "Register PATH as the KIND folder of the session in terminal SESSION-ID.
The `emacs-share folder' entry point: a workflow stage tells the dashboard
where its task's Plans folder and code live.  KIND is \"plans\" (a `plan'
attachment) or \"code\" (a `codebase' or `worktree' at a checkout's root,
else a `file').  SESSION-ID and AGENT-SESSION-ID resolve as in
`rsr/agent-sessions-share-attach', which does the work.  Returns a
printable status."
  (let ((path (and path (not (string-empty-p path))
                   (file-name-as-directory (expand-file-name path)))))
    (cond
     ((not (member kind rsr/agent-sessions--folder-kinds))
      (format "Unknown folder kind `%s'; expected plans or code" kind))
     ((or (null path) (not (file-directory-p path)))
      (format "No such directory: %s" (or path "")))
     (t
      (let ((reply (rsr/agent-sessions-share-attach
                    session-id kind path nil agent-session-id)))
        (if (string-prefix-p "Attached" reply)
            (format "Folder %s: %s" kind path)
          reply))))))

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

(defun rsr/agent-sessions--open-url (url kind &optional linear-fn)
  "Open URL, a link of KIND: the one way a link opens, from the dashboard and
from an attachment.
A Linear issue (KIND `linear' or `issue') goes to LINEAR-FN, called with URL,
when given; else, for a URL with an issue id, to its Org heading in
`rsr/agent-sessions-linear-org-file' shown in the selected window, else to
`rsr/agent-sessions-linear-app' (see `rsr/agent-sessions--show-linear-heading').
Every other link opens with `browse-url'."
  (let ((linear (member (format "%s" kind) '("linear" "issue"))))
    (cond ((and linear linear-fn) (funcall linear-fn url))
          ((and linear (rsr/agent-sessions--linear-issue-id url))
           (rsr/agent-sessions--show-linear-heading url #'pop-to-buffer-same-window))
          (t (browse-url url)))))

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
       (rsr/agent-sessions--open-url url (plist-get link :kind) linear-fn)))))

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

(defun rsr/agent-sessions--file-other-histories (file key path)
  "The saved-version histories of FILE besides its own (KEY at PATH).
Rows merged into FILE's inbox row left them (`rsr/agent-attachments--snapshots');
each is a `rsr/agent-sessions--file-snapshot-row' plist."
  (when-let ((id (plist-get file :id)))
    (delq nil (mapcar (pcase-lambda (`(,kind ,other-key ,other-path))
                        (unless (equal (list kind other-key other-path)
                                       (append key (list path)))
                          (rsr/agent-sessions--file-snapshot-row
                           (list (list kind other-key)) other-path)))
                      (rsr/agent-attachments--snapshots id)))))

(defun rsr/agent-sessions--submitted-versions (histories)
  "The saved copies of HISTORIES, oldest first: each history's previous copy
then its current one, the histories in the order they were last saved."
  (cl-mapcan (lambda (history)
               (delq nil (list (plist-get history :previous-path)
                               (plist-get history :current-path))))
             (sort (copy-sequence histories)
                   (lambda (a b) (< (or (plist-get a :updated-at) 0)
                                    (or (plist-get b :updated-at) 0))))))

(defun rsr/agent-sessions--diff-versions (versions buffer)
  "Fill BUFFER with the diff of each of VERSIONS against the one after it,
newest first; return BUFFER."
  (let ((parts (cl-loop for (new old) on (reverse versions) while old
                        collect (with-temp-buffer
                                  (diff-no-select old new "-u" t (current-buffer))
                                  (buffer-string)))))
    (with-current-buffer buffer
      (let ((inhibit-read-only t))
        (erase-buffer)
        (apply #'insert parts))
      (diff-mode)
      (setq buffer-read-only t)
      (goto-char (point-min)))
    buffer))

(defun rsr/agent-sessions-show-file-submission-diff ()
  "Show the diff between the latest two submissions of the file at point.
A file sent by several sessions that merged into one inbox item keeps each
one's versions: then every version is diffed against the next, newest first.
Unlike `rsr/agent-sessions-show-file-diff', this compares cached copies made at
share time and therefore works without Git and across uncommitted edits.  If
the file predates snapshot support, save its current contents as the first
snapshot instead.  Mark the file read only after a diff is successfully
produced."
  (interactive)
  (pcase (rsr/agent-sessions--file-at-point)
    (`(,session ,path ,file)
     ;; The row names its versions; one sent before it did is looked up by
     ;; the session's keys.
     (let* ((keys (if (plist-get file :snapshot-key)
                      (list (plist-get file :snapshot-key))
                    (mapcar (lambda (key) (list "session" key))
                            (rsr/agent-sessions--member-keys session))))
            (snapshot-path (or (plist-get file :snapshot-path) path))
            (snapshot (rsr/agent-sessions--file-snapshot-row keys snapshot-path)))
       (if (not snapshot)
           (progn
             (unless (file-exists-p path)
               (user-error "File no longer exists: %s"
                           (abbreviate-file-name path)))
             (rsr/agent-sessions--snapshot-file (car keys) snapshot-path path)
             (when (plist-get file :id)
               (rsr/agent-attachments--set-snapshot (plist-get file :id) (car (car keys))
                                                    (cadr (car keys)) snapshot-path))
             (message "Saved current file as its first submitted snapshot"))
         (let* ((histories (cons snapshot
                                 (rsr/agent-sessions--file-other-histories
                                  file (plist-get snapshot :key) snapshot-path)))
                (versions (rsr/agent-sessions--submitted-versions histories)))
           (unless (cdr versions)
             (user-error "File has only one submitted version"))
           (unless (seq-every-p #'file-exists-p versions)
             (user-error "Submitted-version cache is incomplete"))
           (let* ((name (file-name-nondirectory path))
                  (buffer-name (format "*Agent submission diff: %s*" name))
                  (buffer (if (cdr histories)
                              (rsr/agent-sessions--diff-versions
                               versions (get-buffer-create buffer-name))
                            (diff-no-select (car versions) (cadr versions) "-u" t
                                            (get-buffer-create buffer-name)))))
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
