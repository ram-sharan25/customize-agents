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

(defun rsr/agent-sessions--share-resolve-session (kind target)
  "Resolve an `agent' or `terminal' TARGET of KIND to (KIND-SYMBOL . LINK).
TARGET is read as a receiver is (`rsr/agent-sessions--session-for-address'),
and the link is the one `C-c s A' stores for that session
\(`rsr/agent-attachments--session-thing'): `agent-session:' for an agent,
`agent-terminal:KEY' for a shell, so the same thing attached either way is one
entry.  The kind is the session's own.  A well-formed link of a session that
is not live stays as given (an agent that quit is still attachable, and
opens by resuming); any other TARGET that names no live session is refused."
  (let* ((session (condition-case nil
                      (rsr/agent-sessions--session-for-address target)
                    (user-error nil)))
         (thing (and session (rsr/agent-attachments--session-thing session))))
    (cond
     (thing (cons (plist-get thing :kind) (plist-get thing :target)))
     ((and (string-prefix-p "agent-session:" target)
           (rsr/agent-sessions--parse-session-link target))
      (pcase-let ((`(,agent ,sid ,dir) (rsr/agent-sessions--parse-session-link target)))
        (cons 'agent (format "agent-session:%s::%s::%s" agent sid
                             (file-name-as-directory dir)))))
     ((string-prefix-p "agent-terminal:" target) (cons 'terminal target))
     (t (user-error "No such %s: %s" kind target)))))

(defun rsr/agent-sessions--share-resolve (kind target)
  "Resolve `emacs-share's KIND name and TARGET to (KIND-SYMBOL . TARGET).
KIND is a registry kind (`rsr/agent-attachments-kinds') or one of the old
words: `plans' is a `plan', `linear' an `issue', and `code' a `codebase' or
a `worktree' at a checkout's root, else a `file'.  A path kind's TARGET must
exist and is returned as its canonical `file:' link (a `note' or `agenda' may
be an `id:' link instead, which is returned as given); a URL kind's must be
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
     ;; A heading by its Org id, as the note picker and the rule at point give it.
     ((and (memq kind '(note agenda)) (string-match-p "\\`id:[^[:space:]]+\\'" target))
      (cons kind target))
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
     ((memq kind '(agent terminal))
      (rsr/agent-sessions--share-resolve-session kind target))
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

(defun rsr/agent-sessions--attach-session (session kind target label category)
  "Attach TARGET of KIND, as `emacs-share' names them, to SESSION; return (KIND TARGET).
KIND and TARGET are resolved and checked as `rsr/agent-sessions--share-resolve'
does; CATEGORY is `attachment' or `inbox'.  A file sent as inbox has its
versions saved (`rsr/agent-sessions--share-file'), and an unmodified buffer
visiting it is refreshed from disk.  Signal `user-error' with the message the
caller prints.  This is what the CLI, the launcher and the workflow share."
  (pcase-let* ((`(,kind . ,target) (rsr/agent-sessions--share-resolve kind target))
               (label (and label (not (string-empty-p label)) label))
               (path (car (rsr/agent-attachments--file-parts target))))
    (if (and path (eq kind 'file) (eq category 'inbox)
             (not (string-search "::" target)) (file-regular-p path))
        (progn
          (rsr/agent-sessions--revert-shared-file-buffer path)
          (rsr/agent-sessions--share-file session path label))
      (rsr/agent-sessions--attach-to session kind target label category))
    (list kind target)))

(declare-function rsr/agent-orchestration--resolve-recipient "agent-sessions-orchestration" (address))
(declare-function rsr/agent-keel--buffer-for-owner-id "agent-sessions-keel" (owner-id))
(declare-function rsr/agent-sessions--parse-session-link "agent-sessions-commands" (link))

(defun rsr/agent-sessions--session-for-address (address)
  "The live session ADDRESS names, or nil; `user-error' when it must be revived.
ADDRESS is whatever `emacs-agent send --to' takes: a terminal id, a durable
agent id, an `agent-session:' link, or an id an Emacs restart replaced (it
resolves to the session's current terminal through the session log), and
besides a shell's durable key `keel:OWNER-ID' (also as an `agent-terminal:'
link).  A session only `emacs-agent send' could resume is not one: a thing
sent to it would sit in a row nobody runs."
  (or (rsr/agent-sessions--session-for-id address)
      (rsr/agent-sessions--session-for-agent-id address)
      (let ((key (if (string-prefix-p "agent-terminal:" address)
                     (substring address (length "agent-terminal:"))
                   address)))
        (when-let* (((string-prefix-p "keel:" key))
                    (pane (rsr/agent-keel--buffer-for-owner-id (substring key 5)))
                    ((buffer-live-p pane)))
          (rsr/agent-sessions--session-for-id
           (buffer-local-value 'rsr/agent-session-id pane))))
      (when-let ((link (and (string-prefix-p "agent-session:" address)
                            (rsr/agent-sessions--parse-session-link address))))
        (rsr/agent-sessions--session-for-agent-id (nth 1 link)))
      (pcase (rsr/agent-orchestration--resolve-recipient address)
        (`(,_ ,session nil) session)
        (`(,_ ,_ ,_) (user-error "Session %s is not running" address)))))

(defun rsr/agent-sessions--share-attach (terminal-id kind target label agent-sid to category)
  "Attach TARGET of KIND, as `emacs-share' names them, to a session; return (KIND TARGET).
The session is the one TO names when given, as `emacs-agent send --to' reads
it (`rsr/agent-sessions--session-for-address'), else the caller's: TERMINAL-ID
and AGENT-SID resolve as in `rsr/agent-sessions--session-for-share', which
prefers the agent id.  With TO, AGENT-SID is ignored: it is the sender's.
CATEGORY is `attachment' or `inbox'; by default an `inbox' row (unread) when
TO names another session, else a plain attachment of the caller.  A file sent
as inbox has its versions saved (`rsr/agent-sessions--share-file'); an
unmodified buffer visiting it is refreshed from disk.  Signal `user-error'
with the message the caller prints."
  (let* ((to (and to (not (string-empty-p to)) to))
         (agent-sid (and agent-sid (not (string-empty-p agent-sid)) agent-sid))
         (session (if to
                      (rsr/agent-sessions--session-for-address to)
                    (rsr/agent-sessions--session-for-share terminal-id agent-sid))))
    (unless session
      (user-error (if (and agent-sid (not to))
                      "No Emacs agent session registered for agent id %s"
                    "No Emacs terminal registered for session id %s")
                  (if to to (or agent-sid terminal-id))))
    (rsr/agent-sessions--attach-session
     session kind target label (or category (if to 'inbox 'attachment)))))

;;;###autoload
(defun rsr/agent-sessions-share-attach (terminal-id kind target &optional label
                                                    agent-session-id to category)
  "Attach TARGET of KIND to the session in terminal TERMINAL-ID.
The `emacs-share attach' entry point, over emacsclient.  KIND is a name of
`rsr/agent-attachments-kinds', or `plans', `code' or `linear' as the
older verbs spell them; TARGET is a path (a file, a directory, or a
`::*Heading' link into one) or a URL; LABEL is optional.  AGENT-SESSION-ID,
when supplied, is the agent's durable thread identity and takes precedence
over TERMINAL-ID.  TO names another session, as `emacs-agent send --to' does
\(`rsr/agent-sessions--session-for-address'): the thing is then an unread inbox item of that session, and a file has its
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
                                                agent-session-id to)
  "Send PATH to the agent session running in terminal SESSION-ID, unread.
The `emacs-share file' entry point calls over emacsclient, so SESSION-ID is
the terminal's EMACS_AGENT_SESSION_ID.  When AGENT-SESSION-ID is supplied,
it is the agent's durable thread identity and takes precedence because a
shared daemon can retain another terminal's id.  TO, when given, is the
receiver instead, read as `emacs-agent send --to' reads it, and the
sender's ids are not used.  It is `rsr/agent-sessions-share-attach' of kind
`file', as an inbox item: the hand-over verb stays inbox with or without a
receiver.
If an unmodified buffer already visits PATH, refresh it from disk; modified
buffers are left alone so sharing can never discard unsaved work.
Returns a string for the caller to print: emacsclient is the agent's only
channel back, so a failure has to be reported in the value, not signalled."
  (condition-case err
      (progn
        (rsr/agent-sessions--share-attach session-id "file" path label
                                          agent-session-id to 'inbox)
        (rsr/agent-sessions--refresh-if-visible)
        (format "Shared %s" (abbreviate-file-name (expand-file-name path))))
    (user-error (error-message-string err))))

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

;;;###autoload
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

(defun rsr/agent-sessions--file-other-histories (file key path)
  "The saved-version histories of FILE besides its own (KEY at PATH).
FILE is an attachment row.  Rows merged into it left them
(`rsr/agent-attachments--snapshots'); each is a
`rsr/agent-sessions--file-snapshot-row' plist."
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

(defface rsr/agent-session-file-unvisited
  '((t :inherit rsr/agent-session-needs-attention))
  "Face for a shared file not opened since the agent last shared it.
Inherits the needs-attention face deliberately: an unread file and a waiting
session are the same claim on the user's attention, and the dashboard should
not make them learn two highlights for it.")

(defface rsr/agent-session-link-unvisited
  '((t :inherit rsr/agent-session-needs-attention))
  "Face for an external link not opened since the agent registered it.")

(provide 'agent-sessions-shared)

;;; agent-sessions-shared.el ends here
