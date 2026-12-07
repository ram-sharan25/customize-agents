;;; agent-sessions-db.el --- The SQLite store, schema, meta and session log of agent-sessions

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'sqlite)
(require 'agent-sessions-base)
(require 'agent-sessions-wiring)

(declare-function rsr/agent-sessions--folders-invalidate "agent-sessions-store" ())
(declare-function rsr/agent-attachments--changed "agent-attachments" ())

;;; Persisted user intent ---------------------------------------------------
;;
;; Everything else in this file is rebuilt from live buffers, but the manual
;; order (below) and the notes (further down) record decisions the *user* made,
;; not observed session state, so they are written to disk (see CLAUDE.md).
;; All three live in one SQLite file: the notes, the manual order, and the
;; session log that `R' and `rsr/agent-sessions-restore-previous' read.  The log
;; is what forced a database — it is append-heavy, queried by recency, and
;; grows without bound, so the old rewrite-the-whole-file-per-change approach
;; was never going to fit it.  Notes and order moved in alongside so there is
;; exactly one persistent thing to back up, inspect, or delete.
;;
;; Both of those are still cached in a hash table and read from it: the render
;; path must never touch the database.  The database is read once on first use
;; and written only when something actually changes.

(defcustom rsr/agent-sessions-db-file
  (expand-file-name "agent-sessions.db" user-emacs-directory)
  "SQLite file holding the notes, the manual order, and the session log."
  :type 'file)

(defconst rsr/agent-sessions--schema-version 4)

(defconst rsr/agent-sessions--db-schema
  '("CREATE TABLE IF NOT EXISTS meta (
       key   TEXT PRIMARY KEY,
       value TEXT NOT NULL)"

    ;; One row per agent session — not per terminal.  A terminal you run
    ;; `claude' in twice produces two rows, so either can be restored.
    "CREATE TABLE IF NOT EXISTS sessions (
       id           INTEGER PRIMARY KEY,
       emacs_sid    TEXT    NOT NULL,
       agent_type   TEXT,
       agent_sid    TEXT,
       worktree     TEXT    NOT NULL,
       repo         TEXT,
       label        TEXT,
       title        TEXT,
       opened_at    INTEGER NOT NULL,
       closed_at    INTEGER,
       close_reason TEXT)"
    "CREATE INDEX IF NOT EXISTS sessions_recent ON sessions (closed_at DESC)"
    "CREATE INDEX IF NOT EXISTS sessions_open
       ON sessions (emacs_sid) WHERE closed_at IS NULL"
    "CREATE INDEX IF NOT EXISTS sessions_agent ON sessions (agent_sid)"

    ;; A workspace is a named container of folders, agents and terminals
    ;; (agent-workspace.el); the user is in one at a time, and its name is
    ;; unique among the live ones.  An ended workspace keeps its folders and
    ;; attachments as the history of its name.
    "CREATE TABLE IF NOT EXISTS workspaces (
       id         INTEGER PRIMARY KEY,
       name       TEXT NOT NULL,
       home       TEXT,
       created_at TEXT NOT NULL,
       used_at    TEXT NOT NULL,
       used_seq   INTEGER NOT NULL DEFAULT 0,
       ended_at   TEXT)"
    "CREATE UNIQUE INDEX IF NOT EXISTS workspaces_live_name
       ON workspaces (name) WHERE ended_at IS NULL"

    ;; A folder belongs to one workspace.  Until schema 4 it belonged to a
    ;; repository (`repo'); the changeover keeps each folder's id.
    "CREATE TABLE IF NOT EXISTS folders (
       id           INTEGER PRIMARY KEY,
       workspace_id INTEGER NOT NULL,
       name         TEXT NOT NULL COLLATE NOCASE,
       UNIQUE (workspace_id, name))"
    ;; Which workspace, and which folder in it, an agent or terminal is in,
    ;; keyed by its durable key (`rsr/agent-workspace--session-key').
    "CREATE TABLE IF NOT EXISTS members (
       key          TEXT PRIMARY KEY NOT NULL,
       workspace_id INTEGER NOT NULL,
       folder_id    INTEGER,
       added_at     TEXT NOT NULL)"
    "CREATE TABLE IF NOT EXISTS working_view (workspace_id INTEGER PRIMARY KEY)"
    "CREATE TABLE IF NOT EXISTS screens (
       workspace_id INTEGER PRIMARY KEY,
       state        TEXT NOT NULL,
       saved_at     TEXT NOT NULL)"
    ;; Everything attached to a workspace, a folder or a session: one row per
    ;; (owner, canonical target, category).  Category `inbox' is what an agent
    ;; sent, unread until `read_at'; the snapshot columns name its saved
    ;; versions in `shared_file_snapshots'.  Schema 4 replaced
    ;; `shared_links', `registered_folders' and `shared_files' with it.
    "CREATE TABLE IF NOT EXISTS attachments (
       id            INTEGER PRIMARY KEY,
       owner_kind    TEXT NOT NULL,
       owner_key     TEXT NOT NULL,
       workspace_id  INTEGER NOT NULL,
       kind          TEXT NOT NULL,
       target        TEXT NOT NULL,
       label         TEXT,
       category      TEXT NOT NULL DEFAULT 'attachment',
       from_key      TEXT,
       read_at       TEXT,
       attached_at   TEXT NOT NULL,
       updated_at    TEXT NOT NULL,
       visited_at    TEXT,
       snapshot_kind   TEXT,
       snapshot_key    TEXT,
       snapshot_path   TEXT,
       label_generated INTEGER NOT NULL DEFAULT 0,
       UNIQUE (owner_kind, owner_key, target, category))"
    ;; The other saved-version histories of an inbox row that several sent
    ;; rows merged into (the changeover, a pass-up, a move): its own
    ;; `snapshot_*' names the newest, where new versions go; these keep the
    ;; older ones reachable.  They go with the row.
    "CREATE TABLE IF NOT EXISTS attachment_snapshots (
       attachment_id INTEGER NOT NULL,
       kind          TEXT NOT NULL,
       key           TEXT NOT NULL,
       path          TEXT NOT NULL,
       PRIMARY KEY (attachment_id, kind, key, path))"
    "CREATE TRIGGER IF NOT EXISTS attachments_forget_snapshots AFTER DELETE ON attachments
       BEGIN DELETE FROM attachment_snapshots WHERE attachment_id = old.id; END"

    "CREATE TABLE IF NOT EXISTS notes (
       kind       TEXT NOT NULL,
       key        TEXT NOT NULL,
       note       TEXT NOT NULL,
       updated_at INTEGER NOT NULL,
       PRIMARY KEY (kind, key))"

    ;; The scope columns default to '' rather than NULL on purpose: SQLite
    ;; treats NULLs as distinct from each other in a primary key, so a NULL
    ;; scope would make every write insert a duplicate instead of replacing.
    ;; The workflow state a session is in (`t' in the dashboard).  Keyed like a
    ;; note, because it is the same kind of thing: something the user chose
    ;; about a session, which would be useless if it evaporated on restart.
    "CREATE TABLE IF NOT EXISTS session_states (
       kind       TEXT NOT NULL,
       key        TEXT NOT NULL,
       state      TEXT NOT NULL,
       updated_at INTEGER NOT NULL,
       PRIMARY KEY (kind, key))"

    "CREATE TABLE IF NOT EXISTS order_entries (
       kind           TEXT    NOT NULL,
       scope_repo     TEXT    NOT NULL DEFAULT '',
       scope_worktree TEXT    NOT NULL DEFAULT '',
       member         TEXT    NOT NULL,
       position       INTEGER NOT NULL,
       PRIMARY KEY (kind, scope_repo, scope_worktree, member))"
    "CREATE INDEX IF NOT EXISTS order_group
       ON order_entries (kind, scope_repo, scope_worktree, position)"

    ;; Mail between agents.  Filed under the same durable identity a note or a
    ;; shared file uses, never under the terminal id it was addressed to at
    ;; runtime: terminal ids carry this Emacs's pid and die with it, while the
    ;; agent session id is what `R' resumes, so mail filed under it comes back
    ;; attached to the conversation it belongs to.  Read messages are kept
    ;; rather than deleted, the way `sessions' keeps closed rows: what the
    ;; workers reported is the record of the run.
    "CREATE TABLE IF NOT EXISTS mail (
       id         TEXT PRIMARY KEY,
       from_kind  TEXT NOT NULL,
       from_key   TEXT NOT NULL,
       from_label TEXT,
       to_kind    TEXT NOT NULL,
       to_key     TEXT NOT NULL,
       type       TEXT NOT NULL,
       subject    TEXT NOT NULL,
       body       TEXT,
       files      TEXT,
       report     TEXT,
       sent_at    INTEGER NOT NULL,
       read_at    INTEGER)"
    "CREATE INDEX IF NOT EXISTS mail_inbox ON mail (to_kind, to_key, read_at)"

    ;; The two most recent copies made when an agent shared a file.  The
    ;; contents live outside SQLite in `rsr/agent-sessions-file-snapshot-directory';
    ;; this table only follows the same durable owner identity as the file row.
    "CREATE TABLE IF NOT EXISTS shared_file_snapshots (
       kind          TEXT    NOT NULL,
       key           TEXT    NOT NULL,
       path          TEXT    NOT NULL,
       previous_path TEXT,
       current_path  TEXT    NOT NULL,
       updated_at    INTEGER NOT NULL,
       PRIMARY KEY (kind, key, path))")
  "Statements that bring an empty or existing database up to date.
Schema migrations are handled by `rsr/agent-sessions--db-migrate'.")

(defun rsr/agent-sessions--db-migrate (db &optional changeover)
  "Migrate existing tables in DB after the additive schema is installed.
The steps to schema 3 always run.  The changeover to schema 4
\(`rsr/agent-sessions--db-changeover') runs only with CHANGEOVER, which
`rsr/agent-sessions--db-install' passes once DB is backed up."
  (when (< (string-to-number (or (caar (sqlite-select db
                                                "SELECT value FROM meta WHERE key = 'schema_version'"))
                                 "0")) 2)
    (sqlite-execute db "CREATE TABLE shared_links_v2 (
       owner_kind TEXT NOT NULL, owner_key TEXT NOT NULL,
       link_kind TEXT NOT NULL, url TEXT NOT NULL, label TEXT,
       shared_at INTEGER NOT NULL, updated_at INTEGER NOT NULL,
       visited_at INTEGER, PRIMARY KEY (owner_kind, owner_key, url))")
    (sqlite-execute db "INSERT INTO shared_links_v2 SELECT * FROM shared_links")
    ;; Existing manual-order keys were link kinds.  Each kind had one URL.
    (sqlite-execute db "UPDATE order_entries SET member = (
       SELECT url FROM shared_links
        WHERE owner_key = order_entries.scope_repo
          AND link_kind = order_entries.member)
       WHERE kind = 'links' AND EXISTS (
       SELECT 1 FROM shared_links
        WHERE owner_key = order_entries.scope_repo
          AND link_kind = order_entries.member)")
    (sqlite-execute db "DROP TABLE shared_links")
    (sqlite-execute db "ALTER TABLE shared_links_v2 RENAME TO shared_links")
    (sqlite-execute db "UPDATE meta SET value = '2' WHERE key = 'schema_version'")
    (when (boundp 'rsr/agent-sessions--order)
      (setq rsr/agent-sessions--order nil)))
  (when (< (string-to-number (or (caar (sqlite-select db
                                                "SELECT value FROM meta WHERE key = 'schema_version'"))
                                 "0")) 3)
    (sqlite-execute db "CREATE TABLE folders_v3 (
       id INTEGER PRIMARY KEY, repo TEXT NOT NULL,
       name TEXT NOT NULL COLLATE NOCASE, UNIQUE (repo, name))")
    ;; A folder used in more than one repo becomes one folder in each repo.
    ;; The session log records the canonical repo root for durable sessions.
    (sqlite-execute db "INSERT OR IGNORE INTO folders_v3 (repo, name)
       SELECT repos.repo, f.name FROM folders f CROSS JOIN (
         SELECT DISTINCT s.repo FROM session_folders sf
         JOIN sessions s ON s.agent_sid = sf.agent_sid
         WHERE s.repo IS NOT NULL AND s.repo != '') repos")
    ;; Keep unmatched and empty legacy folders available for assignment when
    ;; a session next appears, rather than silently dropping their names.
    (sqlite-execute db "INSERT OR IGNORE INTO folders_v3 (repo, name)
       SELECT '', name FROM folders")
    (sqlite-execute db "UPDATE session_folders SET folder_id = (
       SELECT f3.id FROM folders_v3 f3
       JOIN folders old ON old.name = f3.name COLLATE NOCASE
       WHERE old.id = session_folders.folder_id
         AND f3.repo = COALESCE((SELECT repo FROM sessions
             WHERE agent_sid = session_folders.agent_sid
               AND repo IS NOT NULL AND repo != ''
             ORDER BY id DESC LIMIT 1), ''))")
    (sqlite-execute db "DROP TABLE folders")
    (sqlite-execute db "ALTER TABLE folders_v3 RENAME TO folders")
    (sqlite-execute db "UPDATE meta SET value = '3' WHERE key = 'schema_version'")
    (when (boundp 'rsr/agent-sessions--folders-loaded-p)
      (setq rsr/agent-sessions--folders-loaded-p nil)))
  ;; The first additive workspace schema could already have made this table.
  (let ((columns (sqlite-select db "PRAGMA table_info(attachments)")))
    (when (and columns (not (member "label_generated" (mapcar #'cadr columns))))
      (sqlite-execute db "ALTER TABLE attachments ADD COLUMN label_generated INTEGER NOT NULL DEFAULT 0")))
  (when (and changeover
             (= 3 (string-to-number
                   (or (caar (sqlite-select db "SELECT value FROM meta WHERE key = 'schema_version'"))
                       "0"))))
    (rsr/agent-sessions--db-changeover db)))

;;; The changeover to schema 4 ---------------------------------------------
;;
;; Schema 4 replaces the grouping by repository with workspaces
;; (agent-workspace.el) and the four attachment stores with one
;; (agent-attachments.el).  The change runs once, on the user's live
;; database, so it is careful in three ways:
;;
;;   - It runs only after a copy of the database, taken with `VACUUM INTO' on
;;     the same handle (which sees what is still in the WAL), opens again as
;;     the old version with a clean integrity check.  SQLite refuses `VACUUM'
;;     inside a transaction, so the copy is taken first, by
;;     `rsr/agent-sessions--db-install'.
;;   - It adds no transaction of its own: it is part of the one the open and
;;     reload paths already run the schema in, so an error anywhere leaves the
;;     file exactly as it was.  For the same reason it uses only the handle it
;;     is given, and no function that opens one or starts a transaction.
;;   - Before the old tables go, every row of them is counted against where it
;;     went (a row, a merged duplicate, a recorded pass-up); a row unaccounted
;;     for signals, and the transaction rolls back.
;;
;; What becomes what:
;;
;;   - Each terminal the dashboard shows (a keel terminal not ended, or an
;;     open session of an Emacs still running) is a member, keyed by its
;;     durable key: the agent's session id while its log row says the agent
;;     is there (`rsr/agent-keel--log-kind'), else "keel:<owner id>" (else,
;;     for a terminal of another backend, its terminal id).  An agent that
;;     quit is a closed agent: its things pass up.  It is in the workspace of its folder when
;;     `session_folders' gives it one, else of its repository.
;;   - A workspace with a member is live.  Every other repository of the log,
;;     of a folder or of an old row is an ended workspace, so what it left is
;;     the history of its name: a workspace lives while it has an agent or
;;     terminal, so one with only folders would be live with nothing to end it.
;;   - A folder keeps its id, in the workspace of its repository.
;;   - `shared_links', `registered_folders' and `shared_files' rows become
;;     attachments of the same owner.  Those of a session that is not a member
;;     pass up as a closed agent's would: to its folder, else to the workspace
;;     of its repository, else to an ended workspace "(unsorted)", labelled
;;     "from TITLE".  Sent files are inbox items that keep their read state
;;     and point at their saved versions.  Rows that are one thing on one
;;     owner merge, keeping the newest label.
;;   - Two homes with one name: the one used last keeps it, live or not
;;     (R2), as history goes by name; the other is "NAME (PARENT)".  A
;;     workspace without a home never takes a home's name: it is "NAME
;;     (FOLDER)", FOLDER the one its terminal ran in, or "NAME (no home)".
;;     A message lists every rename.

(defvar rsr/agent-sessions--db-failed nil
  "Why the database could not be brought up to date, or nil.
Set when its backup or its changeover failed.  The file is then as it was
and no handle is kept, so nothing reads or writes it as the new schema, and
`rsr/agent-sessions--db' signals with this instead of trying again (once per
hook would be a backup per hook) until the package is reloaded or Emacs
restarts.")

(defvar rsr/agent-sessions--changeover-report nil
  "What the last changeover did: (:live N :ended N :renames ((HOME . NAME) ...)).
Set inside the transaction, shown once it has committed.")

(defun rsr/agent-sessions--db-table-p (db table)
  "Non-nil when DB has a table named TABLE."
  (sqlite-select db "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?"
                 (list table)))

(defconst rsr/agent-sessions--v3-tables
  '(("sessions" "emacs_sid" "agent_sid" "worktree" "repo" "label" "title"
     "opened_at" "closed_at" "close_reason")
    ("folders" "id" "repo" "name")
    ("session_folders" "agent_sid" "folder_id")
    ("shared_links" "owner_kind" "owner_key" "link_kind" "url" "label"
     "shared_at" "updated_at" "visited_at")
    ("registered_folders" "owner_kind" "owner_key" "folder_kind" "path" "shared_at")
    ("shared_files" "kind" "key" "path" "label" "shared_at" "updated_at" "visited_at")
    ("shared_file_snapshots" "kind" "key" "path" "previous_path" "current_path"
     "updated_at")
    ("keel_terminals" "owner_id" "id" "group_name" "cwd" "updated_at" "ended"))
  "The tables and columns the changeover reads, as every schema-3 release left
them once `rsr/agent-sessions--cv-normalize' has filled in what early ones lacked.")

(defun rsr/agent-sessions--cv-normalize (db)
  "Bring the schema-3 shapes of every release to the latest one, in DB.
The first release had no `registered_folders' (none to convert), and keel's
record no `ended', `instance' or `set_id' before it gained them (keel's own
installer adds them; a record without `ended' is a terminal not ended).
Without keel there is no record at all.  Anything else missing is not a
database agent-sessions wrote: signal, and the change is undone."
  (unless (rsr/agent-sessions--db-table-p db "registered_folders")
    (sqlite-execute db "CREATE TABLE registered_folders (
       owner_kind TEXT NOT NULL, owner_key TEXT NOT NULL, folder_kind TEXT NOT NULL,
       path TEXT NOT NULL, shared_at INTEGER NOT NULL,
       PRIMARY KEY (owner_kind, owner_key, folder_kind, path))"))
  (when (rsr/agent-sessions--db-table-p db "keel_terminals")
    (rsr/agent-keel--db-columns db))
  (pcase-dolist (`(,table . ,columns) rsr/agent-sessions--v3-tables)
    (unless (and (equal table "keel_terminals")
                 (not (rsr/agent-sessions--db-table-p db table)))
      (let ((have (mapcar #'cadr (sqlite-select db (format "PRAGMA table_info(%s)" table)))))
        (unless have
          (error "Changeover: not a schema-3 database: no table %s" table))
        (when-let ((missing (seq-difference columns have)))
          (error "Changeover: not a schema-3 database: %s has no %s"
                 table (string-join missing ", ")))))))

(defun rsr/agent-sessions--cv-repo (path)
  "PATH as a repository key: canonical, or nil for nil or empty.
A remote PATH is kept as written: making it canonical would connect to its
host, inside the changeover's transaction."
  (and path (not (string-empty-p path))
       (if (file-remote-p path)
           (file-name-as-directory path)
         (rsr/agent-sessions--canonical-path path))))

(defun rsr/agent-sessions--cv-group (name)
  "The key of the workspace of keel group NAME, for terminals in no repository.
Such a workspace has no home; one per group, as the dashboard showed them."
  (cons 'group (if (and name (not (string-empty-p name))) name "(no repository)")))

(defun rsr/agent-sessions--cv-key-name (key)
  "KEY, a repository path or a group's key, as a name or path to show."
  (if (consp key) (cdr key) key))

(defun rsr/agent-sessions--cv-pane-dir-p (path)
  "Non-nil when PATH is a directory here that is no repository.
`--log-open' records a keel pane outside git with its own directory as its
`repo': a place, not a repository."
  (and path (not (file-remote-p path)) (file-directory-p path)
       (not (file-exists-p (expand-file-name ".git" path)))))

(defun rsr/agent-sessions--cv-home (cv path)
  "Where things of repository PATH go: the group of a live terminal whose own
directory PATH is (`rsr/agent-sessions--cv-pane-dir-p'), else PATH canonical;
nil for none."
  (when-let ((repo (rsr/agent-sessions--cv-repo path)))
    (or (gethash repo (gethash 'pane-dirs cv)) repo)))

(defun rsr/agent-sessions--cv-alive-p (cv emacs-sid)
  "Non-nil when the Emacs that minted EMACS-SID still runs; asked once per pid."
  (let* ((alive (gethash 'alive cv))
         (pid (car (split-string emacs-sid "-")))
         (known (gethash pid alive 'unknown)))
    (if (not (eq known 'unknown))
        known
      (puthash pid (and (rsr/agent-sessions--emacs-alive-p emacs-sid) t) alive))))

(defun rsr/agent-sessions--cv-add-member (cv key repo activity)
  "Record live terminal KEY in REPO, used at ACTIVITY."
  (let* ((members (gethash 'members cv))
         (known (gethash key members)))
    (puthash key (list :repo (or (plist-get known :repo) repo)
                       :activity (max (or activity 0) (or (plist-get known :activity) 0)))
             members)))

(defun rsr/agent-sessions--cv-live-terminals (cv)
  "Find the terminals the dashboard shows today: keel's not ended, and the
open log rows of a running Emacs that keel does not own."
  (let ((db (gethash 'db cv))
        (aliases (gethash 'aliases cv)))
    (when (rsr/agent-sessions--db-table-p db "keel_terminals")
      (pcase-dolist (`(,owner ,id ,cwd ,updated ,group)
                     (sqlite-select db "SELECT owner_id, id, cwd, updated_at, group_name
                                          FROM keel_terminals
                                         WHERE ended = 0 ORDER BY owner_id"))
        (pcase-let* ((`(,sid ,repo ,_worktree ,opened ,reason)
                      (car (sqlite-select db "SELECT agent_sid, repo, worktree, opened_at,
                                                     close_reason
                                                FROM sessions WHERE emacs_sid = ?
                                               ORDER BY id DESC LIMIT 1"
                                          (list id))))
                     ;; An agent that quit left a shell, known by its owner;
                     ;; the agent's things pass up as a closed agent's.
                     (key (if (eq 'agent (rsr/agent-keel--log-kind sid reason))
                              sid
                            (rsr/agent-keel--owner-key owner)))
                     (checkout (and cwd (not (file-remote-p cwd))
                                    (rsr/agent-sessions--checkout cwd)))
                     (repo (rsr/agent-sessions--cv-repo repo))
                     (dir (and cwd (not (string-empty-p cwd)) cwd)))
          ;; Its repository; else the one its directory is in; else, outside
          ;; git, its keel group, which is what the dashboard showed.  Never
          ;; the directory itself, or every such terminal would make a
          ;; workspace of wherever it happens to be.
          (when (rsr/agent-sessions--cv-pane-dir-p repo)
            (puthash repo (rsr/agent-sessions--cv-group group) (gethash 'pane-dirs cv))
            (setq dir repo repo nil))
          (let ((home (or repo
                          (rsr/agent-sessions--cv-repo (nth 3 checkout))
                          (rsr/agent-sessions--cv-group group))))
            ;; A group's workspace is told apart by the folder it ran in.
            (when (and (consp home) dir (not (gethash home (gethash 'group-dirs cv))))
              (puthash home dir (gethash 'group-dirs cv)))
            (rsr/agent-sessions--cv-add-member cv key home (max (or updated 0) (or opened 0))))
          (puthash id key aliases))))
    (pcase-dolist (`(,emacs-sid ,sid ,repo ,opened)
                   (sqlite-select db "SELECT emacs_sid, agent_sid, repo, opened_at
                                        FROM sessions WHERE closed_at IS NULL ORDER BY id"))
      (unless (gethash emacs-sid aliases)
        (when (rsr/agent-sessions--cv-alive-p cv emacs-sid)
          (let ((key (or sid emacs-sid)))
            (rsr/agent-sessions--cv-add-member
             cv key (or (rsr/agent-sessions--cv-repo repo) (rsr/agent-sessions--cv-group nil))
             opened)
            (puthash emacs-sid key aliases)))))))

(defun rsr/agent-sessions--cv-repo-activity (cv)
  "Note for every repository of the log when it was first and last used."
  (let ((repos (gethash 'repos cv)))
    (pcase-dolist (`(,path ,first ,last ,closed)
                   (sqlite-select (gethash 'db cv)
                                  "SELECT repo, MIN(opened_at), MAX(opened_at), MAX(closed_at)
                                     FROM sessions WHERE repo IS NOT NULL AND repo != ''
                                    GROUP BY repo"))
      (when-let ((repo (rsr/agent-sessions--cv-home cv path)))
        (let ((known (gethash repo repos)))
          (puthash repo (list :first (min first (or (plist-get known :first) first))
                              :opened (max last (or (plist-get known :opened) 0))
                              :closed (max (or closed 0) (or (plist-get known :closed) 0)))
                   repos))))))

(defun rsr/agent-sessions--cv-activity (cv repo)
  "When REPO was last used: its log, and its live terminals."
  (let ((activity (or (plist-get (gethash repo (gethash 'repos cv)) :opened) 0)))
    (maphash (lambda (_key member)
               (when (equal repo (plist-get member :repo))
                 (setq activity (max activity (plist-get member :activity)))))
             (gethash 'members cv))
    activity))

(defun rsr/agent-sessions--cv-later-repo-p (cv a b)
  "Non-nil when repository A was used after B.
Ties go to the later session start: keel stamps every terminal at each sync,
so its times are often equal."
  (let ((aa (rsr/agent-sessions--cv-activity cv a))
        (ab (rsr/agent-sessions--cv-activity cv b))
        (oa (or (plist-get (gethash a (gethash 'repos cv)) :opened) 0))
        (ob (or (plist-get (gethash b (gethash 'repos cv)) :opened) 0)))
    (cond ((/= aa ab) (> aa ab))
          ((/= oa ob) (> oa ob))
          (t (string< (format "%s" a) (format "%s" b))))))

(defun rsr/agent-sessions--cv-live-p (cv repo)
  (let (live)
    (maphash (lambda (_key member) (when (equal repo (plist-get member :repo)) (setq live t)))
             (gethash 'members cv))
    live))

(defun rsr/agent-sessions--cv-session-dest (cv key)
  "Where what was filed under session KEY goes.
A plist: :dest (member KEY), or a pass-up's (folder OLD-ID), (repo REPO) or
\(unsorted), with :from KEY and :title."
  (let* ((db (gethash 'db cv))
         (members (gethash 'members cv))
         (alias (gethash key (gethash 'aliases cv))))
    (cond
     ((gethash key members) (list :dest (list 'member key)))
     (alias (list :dest (list 'member alias)))
     (t
      (pcase-let ((`(,sid ,repo ,title ,label)
                   (car (sqlite-select db "SELECT agent_sid, repo, title, label
                                             FROM sessions WHERE agent_sid = ?1 OR emacs_sid = ?1
                                            ORDER BY (agent_sid = ?1) DESC, id DESC LIMIT 1"
                                       (list key)))))
        (if (and sid (gethash sid members))
            ;; An older terminal id of an agent that is running now.
            (list :dest (list 'member sid))
          (let ((folder (caar (sqlite-select db "SELECT folder_id FROM session_folders
                                                   WHERE agent_sid IN (?, ?)
                                                     AND folder_id IN (SELECT id FROM folders)
                                                  ORDER BY agent_sid = ? DESC LIMIT 1"
                                             (list key (or sid key) key))))
                ;; Its repository; never the directory it ran in, which
                ;; `--log-open' records as `worktree' outside git.
                (repo (rsr/agent-sessions--cv-home cv repo)))
            (list :dest (cond (folder (list 'folder folder))
                              (repo (list 'repo repo))
                              (t (list 'unsorted)))
                  :from key
                  :title (or (and title (not (string-empty-p title)) title)
                             (and label (not (string-empty-p label)) label)
                             key)))))))))

(defun rsr/agent-sessions--cv-owner-dest (cv owner-kind owner-key)
  "Where a row of the old OWNER-KIND and OWNER-KEY goes (see `--cv-session-dest')."
  (pcase owner-kind
    ("session" (rsr/agent-sessions--cv-session-dest cv owner-key))
    ("workspace" (list :dest (if-let ((repo (rsr/agent-sessions--cv-home cv owner-key)))
                                 (list 'repo repo)
                               (list 'unsorted))))
    ("folder" (list :dest (if (gethash (string-to-number owner-key) (gethash 'old-folders cv))
                              (list 'folder (string-to-number owner-key))
                            (list 'unsorted))))
    (_ (list :dest (list 'unsorted)))))

(defun rsr/agent-sessions--changeover-kind (kind target)
  "The schema-4 (KIND . TARGET) of an old row of KIND linking TARGET.
`linear' is an issue; a code folder is a codebase at a main checkout's root,
a worktree at a linked one's, else a file; an `orgit:' link to such a root
becomes that root's `file:' link.  Unknown kinds are `other'."
  (let ((target (rsr/agent-sessions--canonical-target target)))
    (pcase kind
      ("linear" (cons "issue" target))
      ("plans" (cons "plan" target))
      ("code"
       (let* ((orgit (and (string-prefix-p "orgit:" target)
                          (substring target 6 (string-search "::" target))))
              (path (cond (orgit (expand-file-name orgit))
                          ((string-prefix-p "file:" target)
                           (substring target 5 (string-search "::" target 5)))))
              ;; A remote one is not looked at: that would connect to its host.
              (root-kind (and path (not (file-remote-p path))
                              (rsr/agent-sessions--checkout-kind path))))
         (cond (root-kind (cons (symbol-name root-kind)
                                (concat "file:" (rsr/agent-sessions--canonical-path path))))
               ((string-prefix-p "file:" target) (cons "file" target))
               (t (cons "other" target)))))
      ((or "pr" "plan" "agent" "terminal" "agenda" "note" "other") (cons kind target))
      (_ (cons "other" target)))))

(defun rsr/agent-sessions--cv-candidate (cv table source owner-kind owner-key row)
  "The attachment ROW (a plist) of TABLE's SOURCE row, with its destination."
  (let ((dest (rsr/agent-sessions--cv-owner-dest cv owner-kind owner-key)))
    (when (plist-get dest :from)
      (let ((label (plist-get row :label)))
        (setq row (plist-put row :label (if label
                                            (format "from %s: %s" (plist-get dest :title) label)
                                          (format "from %s" (plist-get dest :title)))))
        (setq row (plist-put row :generated (if label 0 1)))
        (setq row (plist-put row :from (plist-get dest :from)))))
    (append (list :table table :source source :dest (plist-get dest :dest)) row)))

(defun rsr/agent-sessions--cv-candidates (cv)
  "Every old link, registration and shared file as an attachment candidate."
  (let ((db (gethash 'db cv)) candidates)
    (pcase-dolist (`(,rowid ,owner-kind ,owner-key ,kind ,url ,label ,shared ,updated ,visited)
                   (sqlite-select db "SELECT rowid, owner_kind, owner_key, link_kind, url, label,
                                             shared_at, updated_at, visited_at
                                        FROM shared_links ORDER BY rowid"))
      (let ((kt (rsr/agent-sessions--changeover-kind kind url)))
        (push (rsr/agent-sessions--cv-candidate
               cv "shared_links" rowid owner-kind owner-key
               (list :kind (car kt) :target (cdr kt) :label label :category "attachment"
                     :attached shared :updated updated :visited visited))
              candidates)))
    (pcase-dolist (`(,rowid ,owner-kind ,owner-key ,kind ,path ,shared)
                   (sqlite-select db "SELECT rowid, owner_kind, owner_key, folder_kind, path,
                                             shared_at
                                        FROM registered_folders ORDER BY rowid"))
      (let ((kt (rsr/agent-sessions--changeover-kind
                 kind (concat "file:" (file-name-as-directory path)))))
        (push (rsr/agent-sessions--cv-candidate
               cv "registered_folders" rowid owner-kind owner-key
               (list :kind (car kt) :target (cdr kt) :category "attachment"
                     :attached shared :updated shared))
              candidates)))
    (pcase-dolist (`(,rowid ,kind ,key ,path ,label ,shared ,updated ,visited)
                   (sqlite-select db "SELECT rowid, kind, key, path, label, shared_at,
                                             updated_at, visited_at
                                        FROM shared_files ORDER BY rowid"))
      (let ((snapshot (sqlite-select db "SELECT 1 FROM shared_file_snapshots
                                          WHERE kind = ? AND key = ? AND path = ?"
                                     (list kind key path))))
        (push (rsr/agent-sessions--cv-candidate
               cv "shared_files" rowid kind key
               (list :kind "file" :target (rsr/agent-sessions--canonical-target (concat "file:" path))
                     :label label :category "inbox" :read visited
                     :attached shared :updated updated :visited visited
                     :snapshot (and snapshot (list kind key path))))
              candidates)))
    (nreverse candidates)))

(defun rsr/agent-sessions--cv-dest-repos (cv candidates)
  "The repositories that need a workspace, and whether `(unsorted)' does:
every repository of the log, of a member, of a folder and of CANDIDATES."
  (let ((needed (gethash 'needed cv)))
    (dolist (row (sqlite-select (gethash 'db cv)
                                "SELECT DISTINCT repo FROM sessions
                                  WHERE repo IS NOT NULL AND repo != ''"))
      (puthash (rsr/agent-sessions--cv-home cv (car row)) t needed))
    (maphash (lambda (_key member) (puthash (plist-get member :repo) t needed))
             (gethash 'members cv))
    (maphash (lambda (_id dest) (puthash (or (cadr (memq 'repo dest)) 'unsorted) t needed))
             (gethash 'old-folders cv))
    (dolist (c candidates)
      (pcase (plist-get c :dest)
        (`(repo ,repo) (puthash repo t needed))
        (`(unsorted) (puthash 'unsorted t needed))))))

(defun rsr/agent-sessions--cv-create-workspaces (cv)
  "Make a workspace for every needed repository, naming each once."
  (let* ((db (gethash 'db cv))
         (now (gethash 'now cv))
         (ids (gethash 'ws cv))
         (taken (mapcar #'car (sqlite-select db "SELECT name FROM workspaces WHERE ended_at IS NULL")))
         (seq (or (caar (sqlite-select db "SELECT MAX(used_seq) FROM workspaces")) 0))
         repos groups names)
    (maphash (lambda (repo _) (unless (eq repo 'unsorted) (push repo repos)))
             (gethash 'needed cv))
    ;; Of two homes with one name, the one used last keeps it, live or not
    ;; (R2): history goes by name.  Homes are named first: a workspace without
    ;; one (a keel group outside git) never takes a home's name.
    (setq repos (sort repos (lambda (a b)
                              (if (eq (consp a) (consp b))
                                  (rsr/agent-sessions--cv-later-repo-p cv a b)
                                (stringp a)))))
    (dolist (repo repos)
      (let* ((base (cond ((consp repo) (cdr repo))
                         ((file-remote-p repo) (file-name-nondirectory (directory-file-name repo)))
                         (t (rsr/agent-sessions--repo-name repo))))
             (live (rsr/agent-sessions--cv-live-p cv repo))
             ;; A live workspace already at this home (made by the additive
             ;; schema) is this repository's, under the name it has.
             (existing (and live (stringp repo) (caar (sqlite-select
                                        db "SELECT name FROM workspaces
                                             WHERE home = ? AND ended_at IS NULL"
                                        (list repo)))))
             ;; "NAME (PARENT)" for a home; for a group, the folder its
             ;; terminal ran in, or "(no home)" when keel recorded none.
             (variant (if (consp repo)
                          (format "%s (%s)" base
                                  (if-let ((dir (gethash repo (gethash 'group-dirs cv))))
                                      (file-name-nondirectory (directory-file-name dir))
                                    "no home"))
                        (rsr/agent-sessions--workspace-name-variant base repo)))
             (name (cond (existing existing)
                         ((or (member base names) (and live (member base taken))) variant)
                         (t base)))
             (n 1))
        (unless existing
          (while (or (member name names) (and live (member name taken)))
            (setq name (format "%s %d" variant (cl-incf n))))
          (unless (equal name base)
            (push (cons (rsr/agent-sessions--cv-key-name repo) name) (gethash 'renames cv))))
        (push name names)
        (push (list repo name live) groups)))
    ;; Made least recently used first, so `used_seq' orders them by use.
    (dolist (group (sort (nreverse groups)
                         (lambda (a b)
                           (rsr/agent-sessions--cv-later-repo-p cv (car b) (car a)))))
      (pcase-let* ((`(,repo ,name ,live) group)
                   (info (gethash repo (gethash 'repos cv)))
                   (used (let ((a (rsr/agent-sessions--cv-activity cv repo)))
                           (if (> a 0) a now)))
                   (existing (and live (stringp repo)
                                  (caar (sqlite-select
                                         db "SELECT id FROM workspaces
                                              WHERE home = ? AND ended_at IS NULL"
                                         (list repo))))))
        (if existing
            (puthash repo existing ids)
          (sqlite-execute db "INSERT INTO workspaces
                                (name, home, created_at, used_at, used_seq, ended_at)
                              VALUES (?, ?, ?, ?, ?, ?)"
                          (list name (and (stringp repo) repo) (or (plist-get info :first) now)
                                used (cl-incf seq)
                                (unless live
                                  (let ((closed (or (plist-get info :closed) 0)))
                                    (if (> closed 0) closed now)))))
          (puthash repo (caar (sqlite-select db "SELECT last_insert_rowid()")) ids))))
    (when (gethash 'unsorted (gethash 'needed cv))
      (sqlite-execute db "INSERT INTO workspaces (name, home, created_at, used_at, used_seq, ended_at)
                          VALUES ('(unsorted)', NULL, ?, ?, 0, ?)"
                      (list now now now))
      (puthash 'unsorted (caar (sqlite-select db "SELECT last_insert_rowid()")) ids))))

(defun rsr/agent-sessions--cv-ws (cv dest)
  "The workspace id of DEST, a (repo REPO) or (unsorted)."
  (gethash (if (eq (car dest) 'repo) (cadr dest) 'unsorted) (gethash 'ws cv)))

(defun rsr/agent-sessions--cv-folders (cv)
  "Rebuild `folders' by workspace into `folders_v4', keeping each id."
  (let ((db (gethash 'db cv))
        (map (gethash 'folder-map cv))
        (folder-ws (gethash 'folder-ws cv)))
    (sqlite-execute db "CREATE TABLE IF NOT EXISTS folders_v4 (
                          id           INTEGER PRIMARY KEY,
                          workspace_id INTEGER NOT NULL,
                          name         TEXT NOT NULL COLLATE NOCASE,
                          UNIQUE (workspace_id, name))")
    (pcase-dolist (`(,id ,_repo ,name) (sqlite-select db "SELECT id, repo, name FROM folders ORDER BY id"))
      (let* ((ws (rsr/agent-sessions--cv-ws cv (gethash id (gethash 'old-folders cv))))
             (same (caar (sqlite-select db "SELECT id FROM folders_v4
                                             WHERE workspace_id = ? AND name = ?"
                                        (list ws name)))))
        (unless same
          (if (sqlite-select db "SELECT 1 FROM folders_v4 WHERE id = ?" (list id))
              (sqlite-execute db "INSERT INTO folders_v4 (workspace_id, name) VALUES (?, ?)"
                              (list ws name))
            (sqlite-execute db "INSERT INTO folders_v4 (id, workspace_id, name) VALUES (?, ?, ?)"
                            (list id ws name))))
        (let ((new (or same (caar (sqlite-select db "SELECT id FROM folders_v4
                                                      WHERE workspace_id = ? AND name = ?"
                                                 (list ws name))))))
          (puthash id new map)
          (puthash new ws folder-ws)
          (push (list id 'folder new) (gethash "folders" (gethash 'ledger cv))))))))

(defun rsr/agent-sessions--cv-members (cv)
  "A member row for every live terminal, with its folder when it has one there.
A member row the additive schema already holds takes the old placement: it is
what the dashboard showed."
  (let* ((db (gethash 'db cv))
         (now (gethash 'now cv))
         (map (gethash 'folder-map cv))
         (folder-ws (gethash 'folder-ws cv))
         (placed (gethash 'placed cv))
         (ledger (gethash 'ledger cv))
         (folders (make-hash-table :test 'equal)))
    (pcase-dolist (`(,sid ,folder) (sqlite-select db "SELECT agent_sid, folder_id FROM session_folders"))
      (puthash sid (gethash folder map) folders))
    (maphash
     (lambda (key member)
       (let* ((ws (gethash (plist-get member :repo) (gethash 'ws cv)))
              (folder (gethash key folders))
              (folder (and folder (eql ws (gethash folder folder-ws)) folder)))
         (sqlite-execute db "INSERT INTO members (key, workspace_id, folder_id, added_at)
                             VALUES (?, ?, ?, ?)
                             ON CONFLICT(key) DO UPDATE
                               SET workspace_id = excluded.workspace_id,
                                   folder_id = excluded.folder_id"
                         (list key ws folder now))
         (puthash key (list ws folder) placed)))
     (gethash 'members cv))
    ;; Every assignment is accounted for: a running agent's is its member's
    ;; folder (none for a folder that is gone, as the dashboard showed it);
    ;; one of an agent not running makes no member (R2).
    (pcase-dolist (`(,sid ,folder) (sqlite-select db "SELECT agent_sid, folder_id FROM session_folders"))
      (push (list sid
                  (cond ((not (gethash sid (gethash 'members cv))) 'not-running)
                        ((eql (gethash folder map) (cadr (gethash sid placed))) 'member)
                        (t 'unplaced)))
            (gethash "session_folders" ledger)))))

(defun rsr/agent-sessions--cv-owner (cv dest)
  "(OWNER-KIND OWNER-KEY WORKSPACE-ID) of the resolved DEST."
  (pcase dest
    (`(member ,key)
     (list "session" key (gethash (plist-get (gethash key (gethash 'members cv)) :repo)
                                  (gethash 'ws cv))))
    (`(folder ,old)
     (let ((new (gethash old (gethash 'folder-map cv))))
       (list "folder" (number-to-string new) (gethash new (gethash 'folder-ws cv)))))
    (_ (let ((ws (rsr/agent-sessions--cv-ws cv dest)))
         (list "workspace" (number-to-string ws) ws)))))

(defun rsr/agent-sessions--cv-later-p (a b)
  "Non-nil when candidate A is newer than B: updated, then attached, then source."
  (let ((ua (or (plist-get a :updated) 0)) (ub (or (plist-get b :updated) 0))
        (aa (or (plist-get a :attached) 0)) (ab (or (plist-get b :attached) 0)))
    (cond ((/= ua ub) (> ua ub))
          ((/= aa ab) (> aa ab))
          (t (> (plist-get a :source) (plist-get b :source))))))

(defun rsr/agent-sessions--cv-merge (group)
  "One attachment from the candidates of GROUP, newest first.
The newest label stays (a label beats none); an inbox item is unread when any
of them was; first attached, last updated and visited.  The newest saved
versions are its own (:snapshot), and every other history is kept with it
\(:snapshots), so no sent version becomes unreachable."
  (let* ((newest (car group))
         (labelled (seq-find (lambda (c) (plist-get c :label)) group))
         (snapshots (delete-dups (delq nil (mapcar (lambda (c) (plist-get c :snapshot)) group))))
         (inbox (equal (plist-get newest :category) "inbox"))
         (reads (mapcar (lambda (c) (plist-get c :read)) group)))
    (list :kind (plist-get newest :kind)
          :label (plist-get labelled :label)
          :generated (or (plist-get labelled :generated) 0)
          :from (seq-some (lambda (c) (plist-get c :from)) group)
          :read (and inbox (not (memq nil reads)) (apply #'max reads))
          :attached (apply #'min (mapcar (lambda (c) (or (plist-get c :attached) 0)) group))
          :updated (apply #'max (mapcar (lambda (c) (or (plist-get c :updated) 0)) group))
          :visited (let ((v (delq nil (mapcar (lambda (c) (plist-get c :visited)) group))))
                     (and v (apply #'max v)))
          :snapshot (car snapshots)
          :snapshots (cdr snapshots))))

(defun rsr/agent-sessions--cv-existing (db owner target category)
  "The attachment of OWNER at TARGET in CATEGORY the additive schema already
holds, as a candidate to merge with the old rows (losing a tie to them), or nil."
  (pcase-let ((`(,id ,kind ,label ,generated ,from ,read ,attached ,updated ,visited
                     ,snap-kind ,snap-key ,snap-path)
               (car (sqlite-select db "SELECT id, kind, label, label_generated, from_key, read_at,
                                              attached_at, updated_at, visited_at,
                                              snapshot_kind, snapshot_key, snapshot_path
                                         FROM attachments WHERE owner_kind = ? AND owner_key = ?
                                          AND target = ? AND category = ?"
                                   (list (car owner) (cadr owner) target category)))))
    (when id
      (list :existing id :source -1 :kind kind :category category
            :label label :generated generated :from from
            :read (rsr/agent-sessions--cv-number read)
            :attached (rsr/agent-sessions--cv-number attached)
            :updated (rsr/agent-sessions--cv-number updated)
            :visited (rsr/agent-sessions--cv-number visited)
            :snapshot (and snap-key (list snap-kind snap-key snap-path))))))

(defun rsr/agent-sessions--cv-number (value)
  "VALUE, a time kept in a TEXT column, as a number; nil stays nil."
  (and value (if (numberp value) value (string-to-number value))))

(defun rsr/agent-sessions--changeover-insert (db owner target category row)
  "Write attachment ROW of OWNER (KIND KEY WORKSPACE) at TARGET in CATEGORY; return its id.
ROW is the merge of the old rows and, when the additive schema already held
one there (:existing), of that row, which it replaces.  Every saved-version
history of ROW that is not its own becomes one of its others."
  (pcase-let ((`(,kind ,key ,ws) owner)
              (`(,snap-kind ,snap-key ,snap-path) (plist-get row :snapshot))
              (existing (plist-get row :existing)))
    (sqlite-execute db (if existing
                           "UPDATE attachments
                               SET workspace_id = ?3, kind = ?4, label = ?6, from_key = ?8,
                                   read_at = ?9, attached_at = ?10, updated_at = ?11,
                                   visited_at = ?12, snapshot_kind = ?13, snapshot_key = ?14,
                                   snapshot_path = ?15, label_generated = ?16
                             WHERE id = ?17"
                         "INSERT INTO attachments
                            (owner_kind, owner_key, workspace_id, kind, target, label, category,
                             from_key, read_at, attached_at, updated_at, visited_at,
                             snapshot_kind, snapshot_key, snapshot_path, label_generated)
                          VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14,
                                  ?15, ?16)")
                    (append (list kind key ws (plist-get row :kind) target (plist-get row :label)
                                  category (plist-get row :from) (plist-get row :read)
                                  (plist-get row :attached) (plist-get row :updated)
                                  (plist-get row :visited) snap-kind snap-key snap-path
                                  (plist-get row :generated))
                            (and existing (list existing))))
    (let ((id (or existing (caar (sqlite-select db "SELECT last_insert_rowid()")))))
      (dolist (snapshot (plist-get row :snapshots))
        (sqlite-execute db "INSERT OR IGNORE INTO attachment_snapshots VALUES (?, ?, ?, ?)"
                        (cons id snapshot)))
      (sqlite-execute db "DELETE FROM attachment_snapshots
                           WHERE attachment_id = ? AND kind IS ? AND key IS ? AND path IS ?"
                      (list id snap-kind snap-key snap-path))
      id)))

(defun rsr/agent-sessions--cv-attachments (cv candidates)
  "Write CANDIDATES as attachments, merging those that are one thing on one owner,
and with the row the additive schema already holds there."
  (let ((db (gethash 'db cv))
        (ledger (gethash 'ledger cv))
        (written (gethash 'written cv))
        (groups (make-hash-table :test 'equal))
        order)
    (dolist (c candidates)
      (let* ((owner (rsr/agent-sessions--cv-owner cv (plist-get c :dest)))
             (key (list (car owner) (cadr owner) (plist-get c :target) (plist-get c :category))))
        (unless (gethash key groups) (push (cons key owner) order))
        (puthash key (cons c (gethash key groups)) groups)))
    (pcase-dolist (`(,key . ,owner) (nreverse order))
      (let* ((existing (rsr/agent-sessions--cv-existing db owner (nth 2 key) (nth 3 key)))
             (group (sort (append (and existing (list existing)) (gethash key groups))
                          #'rsr/agent-sessions--cv-later-p))
             (row (plist-put (rsr/agent-sessions--cv-merge group)
                             :existing (plist-get existing :existing)))
             (id (rsr/agent-sessions--changeover-insert
                  db owner (nth 2 key) (nth 3 key) row)))
        (puthash id (list (nth 2 owner) (plist-get row :label) (plist-get row :read)
                          (plist-get row :snapshot))
                 written)
        (dolist (c group)
          (when (plist-get c :table)
            (push (list (plist-get c :source) 'attachment id (car owner) (cadr owner))
                  (gethash (plist-get c :table) ledger))))))))

(defun rsr/agent-sessions--cv-workspace (cv repo)
  "The workspace id schema 3's repository key REPO became, or nil."
  (when-let ((home (rsr/agent-sessions--cv-home cv repo)))
    (gethash home (gethash 'ws cv))))

(defun rsr/agent-sessions--cv-notes (cv)
  "Move the notes of repository headings to their workspaces' keys.
Two repository keys that became one workspace share one note: the older text
first, a blank line between, a repeated text once.  A repository with no
workspace keeps its row, which nothing reads."
  (let ((db (gethash 'db cv))
        (merged (make-hash-table :test 'eql))
        ids)
    (pcase-dolist (`(,key ,note ,at)
                   (sqlite-select db "SELECT key, note, updated_at FROM notes
                                       WHERE kind = 'repo' ORDER BY updated_at, key"))
      (when-let ((id (rsr/agent-sessions--cv-workspace cv key)))
        (unless (gethash id merged) (push id ids))
        (puthash id (cons (cons note at) (gethash id merged)) merged)
        (sqlite-execute db "DELETE FROM notes WHERE kind = 'repo' AND key = ?" (list key))))
    (dolist (id (nreverse ids))
      (let* ((key (number-to-string id))
             (have (car (sqlite-select db "SELECT note, updated_at FROM notes
                                            WHERE kind = 'workspace' AND key = ?" (list key))))
             (parts (append (and have (list (cons (car have) (cadr have))))
                            (reverse (gethash id merged)))))
        (sqlite-execute db "INSERT INTO notes (kind, key, note, updated_at)
                            VALUES ('workspace', ?, ?, ?)
                            ON CONFLICT(kind, key) DO UPDATE
                              SET note = excluded.note, updated_at = excluded.updated_at"
                        (list key
                              (mapconcat #'identity (delete-dups (mapcar #'car parts)) "\n\n")
                              (apply #'max (mapcar #'cdr parts))))))))

(defun rsr/agent-sessions--cv-order-row (cv kind repo worktree member)
  "The (KIND SCOPE-REPO SCOPE-WORKTREE MEMBER) schema 4 keeps for a schema-3 order row.
Nil when the row's repository or folder has no home in it."
  (let ((folders (gethash 'folder-map cv)))
    (cl-flet ((folder (old) (gethash (string-to-number old) folders)))
      (pcase kind
        ("repos"
         (when-let ((id (rsr/agent-sessions--cv-workspace cv member)))
           (list "workspaces" "" "" (number-to-string id))))
        ("folders"
         (when-let ((id (rsr/agent-sessions--cv-workspace cv repo)))
           (list "folders" (number-to-string id) ""
                 (if-let ((new (folder member))) (number-to-string new) member))))
        ("folder-sessions"
         (if (equal worktree "none")
             (when-let ((id (rsr/agent-sessions--cv-workspace cv repo)))
               (list kind (number-to-string id) "none" member))
           (when-let* ((new (folder worktree))
                       (id (gethash new (gethash 'folder-ws cv))))
             (list kind (number-to-string id) (number-to-string new) member))))
        ("sessions"
         (when-let ((id (and (string-empty-p worktree)
                             (rsr/agent-sessions--cv-workspace cv repo))))
           (list kind (number-to-string id) "" member)))))))

(defun rsr/agent-sessions--cv-order (cv)
  "Rewrite the manual order's scopes from repository keys to workspace ids.
Folder ids go through the folder map; where two old items became one, the
earlier place stays.  A row whose repository or folder has no home stays as
it was, read by nothing."
  (let ((db (gethash 'db cv)) moves)
    (pcase-dolist (`(,kind ,repo ,worktree ,member ,position)
                   (sqlite-select db "SELECT kind, scope_repo, scope_worktree, member, position
                                        FROM order_entries
                                       WHERE kind IN ('repos', 'folders', 'folder-sessions', 'sessions')
                                       ORDER BY position, member"))
      (when-let ((new (rsr/agent-sessions--cv-order-row cv kind repo worktree member)))
        (push (list (list kind repo worktree member) new position) moves)))
    (setq moves (nreverse moves))
    (pcase-dolist (`(,old ,_new ,_position) moves)
      (sqlite-execute db "DELETE FROM order_entries
                           WHERE kind = ? AND scope_repo = ? AND scope_worktree = ? AND member = ?"
                      old))
    (pcase-dolist (`(,_old ,new ,position) moves)
      (sqlite-execute db "INSERT OR IGNORE INTO order_entries
                            (kind, scope_repo, scope_worktree, member, position)
                          VALUES (?, ?, ?, ?, ?)"
                      (append new (list position))))))

(defun rsr/agent-sessions--cv-verify (cv)
  "Signal unless every row of the old tables went somewhere that exists and
holds what was written there."
  (let ((db (gethash 'db cv))
        (ledger (gethash 'ledger cv)))
    ;; Each old row by its own id, so two entries for one row hide nothing.
    (pcase-dolist (`(,table ,column) '(("folders" "id") ("session_folders" "agent_sid")
                                       ("shared_links" "rowid") ("registered_folders" "rowid")
                                       ("shared_files" "rowid")))
      (let* ((rows (mapcar #'car (sqlite-select db (format "SELECT %s FROM %s" column table))))
             (entries (gethash table ledger))
             (missing (seq-difference rows (mapcar #'car entries))))
        (when (or missing (/= (length rows) (length entries)))
          (error "Changeover: %d of %d rows of %s unaccounted for"
                 (max (length missing) (abs (- (length rows) (length entries))))
                 (length rows) table))))
    (pcase-dolist (`(,sid ,status) (gethash "session_folders" ledger))
      (when (eq status 'unplaced)
        (error "Changeover: running agent %s did not reach its folder" sid)))
    (maphash (lambda (key placed)
               (unless (equal placed (car (sqlite-select db "SELECT workspace_id, folder_id
                                                               FROM members WHERE key = ?"
                                                         (list key))))
                 (error "Changeover: terminal %s is not where it was" key)))
             (gethash 'placed cv))
    (dolist (table '("shared_links" "registered_folders" "shared_files"))
      (pcase-dolist (`(,source attachment ,id ,kind ,key) (gethash table ledger))
        (unless (equal (list kind key)
                       (car (sqlite-select db "SELECT owner_kind, owner_key FROM attachments
                                                WHERE id = ?" (list id))))
          (error "Changeover: row %s of %s did not reach %s %s" source table kind key))))
    (maphash (lambda (id written)
               (pcase-let ((`(,ws ,label ,read ,snapshot) written))
                 (unless (equal (append (list ws label read) (or snapshot (list nil nil nil)))
                                (car (sqlite-select db "SELECT workspace_id, label,
                                                               CAST(read_at AS INTEGER),
                                                               snapshot_kind, snapshot_key,
                                                               snapshot_path
                                                          FROM attachments WHERE id = ?"
                                                    (list id))))
                   (error "Changeover: attachment %s does not hold what was merged into it" id))))
             (gethash 'written cv))
    ;; Every saved-version history a sent file had is reachable from the
    ;; attachment it became: as its own, or as one of its others.
    (pcase-dolist (`(,kind ,key ,path)
                   (sqlite-select db "SELECT s.kind, s.key, s.path FROM shared_file_snapshots s
                                        JOIN shared_files f USING (kind, key, path)"))
      (unless (sqlite-select db "SELECT 1 FROM attachments
                                  WHERE snapshot_kind = ?1 AND snapshot_key = ?2
                                    AND snapshot_path = ?3
                                 UNION ALL
                                 SELECT 1 FROM attachment_snapshots x
                                   JOIN attachments a ON a.id = x.attachment_id
                                  WHERE x.kind = ?1 AND x.key = ?2 AND x.path = ?3"
                             (list kind key path))
        (error "Changeover: the saved versions of %s sent to %s %s would be unreachable"
               path kind key)))
    (pcase-dolist (`(,old folder ,new) (gethash "folders" ledger))
      (unless (sqlite-select db "SELECT 1 FROM folders_v4 WHERE id = ?" (list new))
        (error "Changeover: folder %s did not reach folder %s" old new)))))

(defun rsr/agent-sessions--db-changeover (db)
  "Change DB from schema 3 to 4: repository groups become workspaces.
Runs inside the caller's transaction, on DB only; see the commentary above."
  (let ((cv (make-hash-table :test 'eq)))
    (puthash 'db db cv)
    (puthash 'now (rsr/agent-sessions--now) cv)
    (dolist (table '(alive members aliases repos needed ws folder-map folder-ws old-folders
                     placed written pane-dirs group-dirs))
      (puthash table (make-hash-table :test 'equal) cv))
    (puthash 'ledger (make-hash-table :test 'equal) cv)
    (rsr/agent-sessions--cv-normalize db)
    (rsr/agent-sessions--cv-live-terminals cv)
    (rsr/agent-sessions--cv-repo-activity cv)
    ;; A folder of no repository (left by schema 3 for a session it could
    ;; not place) goes with the first running agent assigned to it.
    (pcase-dolist (`(,id ,repo) (sqlite-select db "SELECT id, repo FROM folders"))
      (puthash id
               (if-let ((repo (or (rsr/agent-sessions--cv-home cv repo)
                                  (seq-some (lambda (row)
                                              (plist-get (gethash (car row) (gethash 'members cv))
                                                         :repo))
                                            (sqlite-select db "SELECT agent_sid FROM session_folders
                                                                WHERE folder_id = ? ORDER BY agent_sid"
                                                           (list id))))))
                   (list 'repo repo)
                 (list 'unsorted))
               (gethash 'old-folders cv)))
    ;; A member is where its folder is, even when its terminal runs elsewhere
    ;; (a planning agent in its Plans folder, filed under the code's folder).
    (pcase-dolist (`(,sid ,folder) (sqlite-select db "SELECT agent_sid, folder_id FROM session_folders"))
      (let ((member (gethash sid (gethash 'members cv)))
            (dest (gethash folder (gethash 'old-folders cv))))
        (when (and member (eq (car dest) 'repo))
          (puthash sid (plist-put member :repo (cadr dest)) (gethash 'members cv)))))
    (let ((candidates (rsr/agent-sessions--cv-candidates cv)))
      (rsr/agent-sessions--cv-dest-repos cv candidates)
      (rsr/agent-sessions--cv-create-workspaces cv)
      (rsr/agent-sessions--cv-folders cv)
      (rsr/agent-sessions--cv-members cv)
      (rsr/agent-sessions--cv-attachments cv candidates))
    (rsr/agent-sessions--cv-notes cv)
    (rsr/agent-sessions--cv-order cv)
    (rsr/agent-sessions--cv-verify cv)
    ;; Every live workspace is in the working view, so no alert is lost until
    ;; the user takes one out; the one used last is current.
    (let ((live (sqlite-select db "SELECT id FROM workspaces WHERE ended_at IS NULL
                                    ORDER BY used_seq DESC, id DESC")))
      (dolist (row live)
        (sqlite-execute db "INSERT OR IGNORE INTO working_view VALUES (?)" row))
      (unless (sqlite-select db "SELECT 1 FROM meta m JOIN workspaces w
                                   ON w.id = CAST(m.value AS INTEGER)
                                  WHERE m.key = 'current_workspace' AND w.ended_at IS NULL")
        (if live
            (rsr/agent-sessions--meta-set db "current_workspace" (caar live))
          (sqlite-execute db "DELETE FROM meta WHERE key = 'current_workspace'")))
      (setq rsr/agent-sessions--changeover-report
            (list :live (length live)
                  :ended (caar (sqlite-select db "SELECT COUNT(*) FROM workspaces
                                                   WHERE ended_at IS NOT NULL"))
                  :renames (reverse (gethash 'renames cv)))))
    (dolist (table '("session_folders" "shared_links" "registered_folders" "shared_files" "folders"))
      (sqlite-execute db (format "DROP TABLE %s" table)))
    (sqlite-execute db "ALTER TABLE folders_v4 RENAME TO folders")
    (sqlite-execute db "UPDATE meta SET value = '4' WHERE key = 'schema_version'")
    ;; A running Emacs reloading this file holds the old stores' caches.
    (dolist (cache '(rsr/agent-sessions--folders-loaded-p rsr/agent-sessions--folders
                     rsr/agent-sessions--folder-assignments
                     rsr/agent-sessions--workspace-assignments
                     rsr/agent-sessions--shared-files
                     rsr/agent-sessions--shared-links rsr/agent-sessions--registered-folders
                     rsr/agent-sessions--shared-paths
                     rsr/agent-sessions--notes rsr/agent-sessions--order
                     rsr/agent-sessions--states
                     rsr/agent-sessions--db-data-version))
      (when (boundp cache) (set cache nil)))))

(defun rsr/agent-sessions--db-version (db)
  "The schema version DB records, or nil for a database with none yet."
  (and (rsr/agent-sessions--db-table-p db "meta")
       (when-let ((value (caar (sqlite-select db "SELECT value FROM meta
                                                    WHERE key = 'schema_version'"))))
         (string-to-number value))))

(defun rsr/agent-sessions--db-backup-verified-p (file version)
  "Non-nil when FILE opens, reads only, as an intact database at VERSION."
  (condition-case nil
      (let ((copy (sqlite-open file)))
        (unwind-protect
            (progn
              (sqlite-execute copy "PRAGMA query_only=ON")
              (and (equal '(("ok")) (sqlite-select copy "PRAGMA integrity_check"))
                   (eql version (rsr/agent-sessions--db-version copy))))
          (sqlite-close copy)))
    (error nil)))

(defun rsr/agent-sessions--db-backup (db version)
  "Copy DB, at schema VERSION, beside its file; return the copy's name, or nil.
`VACUUM INTO' on the open handle, so what is only in the WAL is copied too.
The name carries the version and the time, and an existing file is never
reused.  A copy that does not read back as the old database is deleted and
nil returned, with a warning.  An in-memory DB has no file to protect: t."
  (let ((file (nth 2 (car (sqlite-select db "PRAGMA database_list")))))
    (if (or (null file) (string-empty-p file))
        t
      (let* ((stem (format "%s.v%d-%s" file version (format-time-string "%Y%m%dT%H%M%S")))
             (backup (concat stem ".bak"))
             (n 0))
        (while (file-exists-p backup)
          (setq backup (format "%s-%d.bak" stem (cl-incf n))))
        (condition-case err
            (progn
              (sqlite-execute db "VACUUM INTO ?" (list backup))
              (if (rsr/agent-sessions--db-backup-verified-p backup version)
                  backup
                (when (file-exists-p backup) (delete-file backup))
                (display-warning
                 'agent-sessions
                 (format "The database could not be backed up (the copy did not read back \
as version %d), so the change to workspaces did not run.  Nothing was changed." version)
                 :error)
                nil))
          (error
           (display-warning
            'agent-sessions
            (format "The database could not be backed up (%s), so the change to workspaces \
did not run.  Nothing was changed." (error-message-string err))
            :error)
           nil))))))

(defun rsr/agent-sessions--db-install (db)
  "Bring DB up to date: the schema, its version and the migrations, in one transaction.
Return non-nil when DB is up to date.  The open and the reload paths both come
here, so there is one transaction boundary.  A database older than this
schema is backed up first (outside the transaction, as `VACUUM' must be);
without a backup nothing runs.  If the changeover fails, the transaction is
undone.  Either way a warning says why, `rsr/agent-sessions--db-failed' too,
and nil is returned: DB is as it was, and its caller must not use it."
  (let* ((version (rsr/agent-sessions--db-version db))
         (old (and version (< version rsr/agent-sessions--schema-version)))
         (backup (and old (rsr/agent-sessions--db-backup db version))))
    (if (and old (not backup))
        (progn
          (setq rsr/agent-sessions--db-failed
                "the database could not be backed up, so it was not changed over to \
workspaces (see *Warnings*)")
          nil)
      (setq rsr/agent-sessions--changeover-report nil)
      (prog1
          (condition-case err
              (progn
                (with-sqlite-transaction db
                  (dolist (stmt rsr/agent-sessions--db-schema)
                    (sqlite-execute db stmt))
                  ;; A new database is created at this version; an old one
                  ;; keeps its own until its migrations have run.
                  (sqlite-execute db "INSERT OR IGNORE INTO meta VALUES ('schema_version', ?)"
                                  (list (number-to-string rsr/agent-sessions--schema-version)))
                  (rsr/agent-sessions--db-migrate db old))
                t)
            (error
             (unless old (signal (car err) (cdr err)))
             (display-warning
              'agent-sessions
              (format "The change to workspaces failed and was undone; the database is as it \
was (a copy is at %s): %s" backup (error-message-string err))
              :error)
             (setq rsr/agent-sessions--changeover-report nil
                   rsr/agent-sessions--db-failed
                   (format "the change to workspaces failed and was undone (see *Warnings*): %s"
                           (error-message-string err)))
             nil))
        (when-let ((report rsr/agent-sessions--changeover-report))
          (message "agent-sessions: repository groups are now workspaces (%d live, %d ended)%s%s"
                   (plist-get report :live) (plist-get report :ended)
                   (if (stringp backup) (format "; the old database is at %s" backup) "")
                   (if-let ((renames (plist-get report :renames)))
                       (concat "; renamed, as the name was taken: "
                               (mapconcat (lambda (r) (format "%s is \"%s\"" (car r) (cdr r)))
                                          renames ", "))
                     "")))))))

(defun rsr/agent-sessions--now () (truncate (float-time)))

(defun rsr/agent-sessions--db-refuse ()
  "Signal that the database is not available, and why."
  (error "agent-sessions: %s; it is as it was.  Reload or restart Emacs to try again"
         rsr/agent-sessions--db-failed))

(defun rsr/agent-sessions--db ()
  "Return the open database handle, creating the file on first use.
Opening also reaps (see `rsr/agent-sessions--db-reap'), which is why every
caller goes through here rather than touching `rsr/agent-sessions--db'."
  (cond
   ((sqlitep rsr/agent-sessions--db) rsr/agent-sessions--db)
   (rsr/agent-sessions--db-failed (rsr/agent-sessions--db-refuse))
   (t
    (let ((db (sqlite-open rsr/agent-sessions-db-file)))
      ;; The timeout so that if a second Emacs does write, we wait rather
      ;; than signalling.
      (sqlite-execute db "PRAGMA busy_timeout=3000")
      ;; An old database that could not be changed over is closed unused:
      ;; this code would write it as the new schema, and the reap would
      ;; close its open sessions as crashed.
      (unless (rsr/agent-sessions--db-install db)
        (sqlite-close db)
        (rsr/agent-sessions--db-refuse))
      ;; WAL so a second Emacs reading the file can't block this one.  Only
      ;; now: switching the journal mode rewrites the header, and a file that
      ;; was refused must stay byte for byte as it was.
      (sqlite-execute db "PRAGMA journal_mode=WAL")
      (setq rsr/agent-sessions--db db)
      (rsr/agent-sessions--db-reap db)
      (when rsr/agent-sessions--db-data-version
        (rsr/agent-sessions--db-drop-caches))
      (setq rsr/agent-sessions--db-data-version
            (cons db (caar (sqlite-select db "PRAGMA data_version"))))
      db))))

(defun rsr/agent-sessions--meta-get (db key)
  (caar (sqlite-select db "SELECT value FROM meta WHERE key = ?" (list key))))

(defun rsr/agent-sessions--meta-set (db key value)
  (sqlite-execute db "INSERT INTO meta VALUES (?, ?)
                      ON CONFLICT(key) DO UPDATE SET value = excluded.value"
                  (list key (format "%s" value))))

(defun rsr/agent-sessions--emacs-alive-p (emacs-sid)
  "Non-nil when the Emacs that minted terminal id EMACS-SID is still running.
Terminal ids are \"PID-COUNTER\", so the pid is read off the front.  A live
process with that pid counts only if it is an Emacs, which keeps a reused pid
from shielding a dead Emacs's rows forever."
  (let ((pid (string-to-number emacs-sid)))
    (or (= pid (emacs-pid))
        (let ((comm (alist-get 'comm (and (> pid 0)
                                          (process-attributes pid)))))
          (and comm (string-match-p "emacs" (downcase comm)))))))

(defun rsr/agent-sessions--db-reap (db)
  "Close session rows that a previous Emacs left open by dying.
This is the whole crash-detection scheme: a row still marked open belongs to
an Emacs that never ran its `kill-emacs-hook' — unless that Emacs is still
running.  Rows whose Emacs is alive are left alone, because any second Emacs
that opens this file (a batch test run, most of all) would otherwise close a
live Emacs's sessions as crashed.  Its terminals never reopen a closed row,
so those sessions would drop out of the log for good: restore-previous would
miss them, and killing them later could not be recorded.  The heartbeat in
`meta' dates the death; without one we fall back to when the session opened."
  (let ((seen (rsr/agent-sessions--meta-get db "last_seen")))
    (dolist (row (sqlite-select db "SELECT DISTINCT emacs_sid FROM sessions
                                     WHERE closed_at IS NULL"))
      (unless (rsr/agent-sessions--emacs-alive-p (car row))
        (sqlite-execute db
                        "UPDATE sessions
                            SET closed_at = COALESCE(?, opened_at),
                                close_reason = 'crash'
                          WHERE closed_at IS NULL AND emacs_sid = ?"
                        (list (and seen (string-to-number seen))
                              (car row)))))))

(defun rsr/agent-sessions--db-heartbeat ()
  "Record that Emacs was alive just now, so a crash can be dated.
Deliberately a no-op until the database has been opened for some other
reason — an Emacs with no agent sessions has nothing to date."
  (when (sqlitep rsr/agent-sessions--db)
    (rsr/agent-sessions--meta-set rsr/agent-sessions--db
                                 "last_seen" (rsr/agent-sessions--now))))

;; Re-run the schema against an already-open handle, so *loading* this file
;; picks up a schema addition.  `--db' migrates only when it opens the file,
;; and the handle is cached for the life of the Emacs — so without this the
;; documented way to develop this package (reload into the running server)
;; leaves the new code querying a table the old connection never created,
;; which is a flood of "no such table" rather than a clean failure.  Every
;; statement is `IF NOT EXISTS', so re-running them costs nothing.  It is the
;; same install as opening, so a reload into an Emacs still on schema 3
;; backs up and changes over exactly as a restart would.  It comes after
;; everything the install calls, which a first load has not defined before.
(defun rsr/agent-sessions--db-drop-caches ()
  "Drop loaded caches that another connection's commits can make stale."
  (if (fboundp 'rsr/agent-sessions--folders-invalidate)
      (rsr/agent-sessions--folders-invalidate)
    (setq rsr/agent-sessions--folders-loaded-p nil))
  (setq rsr/agent-sessions--notes nil
        rsr/agent-sessions--order nil
        rsr/agent-sessions--states nil)
  (if (fboundp 'rsr/agent-attachments--changed)
      (rsr/agent-attachments--changed)
    (setq rsr/agent-sessions--shared-files nil
          rsr/agent-sessions--registered-folders nil
          rsr/agent-sessions--shared-paths nil)))

(defun rsr/agent-sessions--sync-db-caches ()
  "Drop loaded caches when another SQLite connection committed since last check."
  (let* ((db (rsr/agent-sessions--db))
         (version (caar (sqlite-select db "PRAGMA data_version")))
         (seen rsr/agent-sessions--db-data-version))
    (when (and seen
               (or (not (eq (car seen) db))
                   (not (eql (cdr seen) version))))
      (rsr/agent-sessions--db-drop-caches))
    (setq rsr/agent-sessions--db-data-version (cons db version))))

(defun rsr/agent-sessions--db-reload ()
  "Bring the open handle up to date, after this file is loaded again.
A failure closes it, as a failed open keeps none; and a reload is the user
asking to try again, so an earlier failure is forgotten."
  (setq rsr/agent-sessions--db-failed nil
        rsr/agent-sessions--db-data-version nil)
  (when (sqlitep rsr/agent-sessions--db)
    (rsr/agent-sessions--db-drop-caches)
    (if (rsr/agent-sessions--db-install rsr/agent-sessions--db)
        (setq rsr/agent-sessions--db-data-version
              (cons rsr/agent-sessions--db
                    (caar (sqlite-select rsr/agent-sessions--db "PRAGMA data_version"))))
      (sqlite-close rsr/agent-sessions--db)
      (setq rsr/agent-sessions--db nil))))

(rsr/agent-sessions--db-reload)

;;; Session log -------------------------------------------------------------
;;
;; A history of every agent session that has run, so one can be brought back
;; after it is gone: `R' for one you ended yourself, and
;; `rsr/agent-sessions-restore-previous' for the lot that went down with Emacs.
;;
;; This is the one thing here that records *observed session state* rather than
;; something the user chose, which the ephemerality rule in CLAUDE.md otherwise
;; forbids.  It earns the exception by never feeding the dashboard: rows still
;; come only from live buffers, so nothing here can make a dead session look
;; alive.  It is a record of what happened, including the dying.
;;
;; How a session's ending is classified, and why it can be:
;;
;;   killed      `kill-buffer-hook' fired — `k' in the dashboard, `C-x k' on
;;               the terminal, or the shell exiting under it.
;;   agent-exit  the agent reported `SessionEnd' but the terminal lives on.
;;   superseded  a different agent session id appeared in the same terminal,
;;               so the previous one had ended without us hearing.
;;   emacs-exit  `kill-emacs-hook' fired: Emacs quit with this still running.
;;   crash       no hook fired at all; found still-open at the next startup.
;;
;; The first three mean "you ended it" and are what `R' offers; the last two
;; mean "it was taken from you" and are what restore-previous offers.  Emacs
;; runs `kill-emacs-hook' but *not* `kill-buffer-hook' when it exits, and that
;; asymmetry is the only reason the two can be told apart at all.

(defvar-local rsr/agent-session--log-row nil
  "Row id in the `sessions' table for this terminal's current agent session.
On the buffer rather than looked up, because a terminal can run several agent
sessions in turn and each gets its own row.")

(defvar-local rsr/agent-session--log-state nil
  "Last (AGENT-SID AGENT-TYPE TITLE) written for `rsr/agent-session--log-row'.
Compared before every write so a busy session touches the database once per
agent session instead of once per hook event.  The dashboard re-renders on
every event; the database must stay off that path.")

(defvar-local rsr/agent-session--log-ended-sid nil
  "Agent session id this terminal has already logged the end of.
Hook events have no delivery-order guarantee, so an informational event can
land after `SessionEnd'.  Without this, such a straggler would open a fresh
row and resurrect a session that has already finished.")

(defun rsr/agent-sessions--log-open (buf)
  "Insert a session-log row for BUF and remember its id on the buffer."
  (with-current-buffer buf
    (let* ((info (rsr/agent-sessions--buffer-repo-info buf))
           (db (rsr/agent-sessions--db)))
      (sqlite-execute
       db "INSERT INTO sessions (emacs_sid, worktree, repo, label, opened_at)
           VALUES (?, ?, ?, ?, ?)"
       (list rsr/agent-session-id
             (or (plist-get info :worktree-path)
                 (rsr/agent-sessions--canonical-path default-directory))
             (plist-get info :repo-root)
             (plist-get info :worktree)
             (rsr/agent-sessions--now)))
      (setq-local rsr/agent-session--log-state nil)
      (setq-local rsr/agent-session--log-row
                  (caar (sqlite-select db "SELECT last_insert_rowid()"))))))

(defun rsr/agent-sessions--log-close-row (row reason)
  "Close session-log ROW with REASON, if it is still open."
  (sqlite-execute (rsr/agent-sessions--db)
                  "UPDATE sessions SET closed_at = ?, close_reason = ?
                    WHERE id = ? AND closed_at IS NULL"
                  (list (rsr/agent-sessions--now) reason row)))

(defun rsr/agent-sessions--log-supersede (row)
  "Retire ROW, whose terminal has started a *different* agent session.
Usually that means the previous agent exited without us hearing, and the row
is closed.  The exception is the fork transient: at `SessionStart' a
`--fork-session' child reports its parent's id before minting its own, so ROW
may be a copy of a session still open in another terminal.  Such a row is an
artifact of the fork rather than a session that ever ran here, so it is
deleted instead of being offered by `R' as a resumable duplicate.

Note this reads the *log*, never the fork-detection state — see CLAUDE.md on
why a `sid == parent-sid' test must not go anywhere near that logic."
  (let ((db (rsr/agent-sessions--db)))
    (if (sqlite-select db
                       "SELECT 1 FROM sessions a
                         WHERE a.id = ?
                           AND EXISTS (SELECT 1 FROM sessions b
                                        WHERE b.agent_sid = a.agent_sid
                                          AND b.id <> a.id
                                          AND b.closed_at IS NULL)"
                       (list row))
        (sqlite-execute db "DELETE FROM sessions WHERE id = ?" (list row))
      (rsr/agent-sessions--log-close-row row "superseded"))))

(defun rsr/agent-sessions--log-update (buf agent-type agent-sid)
  "Bring BUF's session-log row in line with the hook event just processed."
  (with-current-buffer buf
    (let* ((title (or rsr/agent-session-title-override rsr/agent-session-title))
           (state (list agent-sid agent-type title)))
      (unless (or (equal state rsr/agent-session--log-state)
                  (and agent-sid
                       (equal agent-sid rsr/agent-session--log-ended-sid)))
        (let ((prev-sid (car rsr/agent-session--log-state)))
          (when (and rsr/agent-session--log-row prev-sid agent-sid
                     (not (equal prev-sid agent-sid)))
            (rsr/agent-sessions--log-supersede rsr/agent-session--log-row)
            (setq-local rsr/agent-session--log-row nil))
          (unless rsr/agent-session--log-row
            (rsr/agent-sessions--log-open buf))
          (sqlite-execute (rsr/agent-sessions--db)
                          "UPDATE sessions
                              SET agent_type = ?, agent_sid = ?, title = ?
                            WHERE id = ?"
                          (list agent-type agent-sid title
                                rsr/agent-session--log-row))
          (setq-local rsr/agent-session--log-state state))))))

(defun rsr/agent-sessions--log-title (buf)
  "Write BUF's current title to its open session-log row now.
The log otherwise learns a title only at the next hook event, so a session
renamed with `t' and closed before its agent reported again would be offered
by `R' under its old name.  Does nothing until a hook has given the row an
agent identity: an earlier rename is picked up by that first hook anyway."
  (with-current-buffer buf
    (when-let ((state rsr/agent-session--log-state))
      (rsr/agent-sessions--log-update buf (nth 1 state) (car state)))))

(defun rsr/agent-sessions--log-end (buf)
  "Close BUF's current log row: its agent reported that it is exiting.
The terminal itself lives on, and running an agent in it again opens a fresh
row rather than reviving this one."
  (with-current-buffer buf
    (when rsr/agent-session--log-row
      (rsr/agent-sessions--log-close-row rsr/agent-session--log-row "agent-exit")
      (setq-local rsr/agent-session--log-ended-sid
                  (car rsr/agent-session--log-state))
      (setq-local rsr/agent-session--log-row nil)
      (setq-local rsr/agent-session--log-state nil))))

(defun rsr/agent-sessions--log-close-buffer ()
  "Close the log rows of the terminal being killed, from `kill-buffer-hook'.
Covers both `k' in the dashboard (which is a plain `kill-buffer') and `C-x k'
on the terminal.  Does nothing when the database was never opened, which means
this Emacs logged no sessions and so has none to close."
  (when (and rsr/agent-session-id (sqlitep rsr/agent-sessions--db))
    (sqlite-execute rsr/agent-sessions--db
                    "UPDATE sessions SET closed_at = ?, close_reason = 'killed'
                      WHERE emacs_sid = ? AND closed_at IS NULL"
                    (list (rsr/agent-sessions--now) rsr/agent-session-id))))

(defun rsr/agent-sessions--log-close-all ()
  "Mark every still-open session as ended by Emacs exiting.
Runs from `kill-emacs-hook'.  Also stamps the heartbeat, so that if this Emacs
is *killed* mid-exit the reap still has a recent time to date the crash from."
  (when (sqlitep rsr/agent-sessions--db)
    (rsr/agent-sessions--db-heartbeat)
    (sqlite-execute rsr/agent-sessions--db
                    "UPDATE sessions
                        SET closed_at = ?, close_reason = 'emacs-exit'
                      WHERE closed_at IS NULL"
                    (list (rsr/agent-sessions--now)))))

(provide 'agent-sessions-db)

;;; agent-sessions-db.el ends here
