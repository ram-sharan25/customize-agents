;;; agent-sessions-db.el --- The SQLite store, schema, meta and session log of agent-sessions

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'sqlite)
(require 'agent-sessions-base)
(require 'agent-sessions-wiring)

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

    "CREATE TABLE IF NOT EXISTS folders (
       id   INTEGER PRIMARY KEY,
       repo TEXT NOT NULL,
       name TEXT NOT NULL COLLATE NOCASE,
       UNIQUE (repo, name))"
    "CREATE TABLE IF NOT EXISTS session_folders (
       agent_sid TEXT PRIMARY KEY,
       folder_id INTEGER NOT NULL)"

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

    ;; Keep the repo-scoped `folders' table and its callers intact until the
    ;; v4 migration can replace it with this workspace-scoped table.
    "CREATE TABLE IF NOT EXISTS folders_v4 (
       id           INTEGER PRIMARY KEY,
       workspace_id INTEGER NOT NULL,
       name         TEXT NOT NULL COLLATE NOCASE,
       UNIQUE (workspace_id, name))"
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

    ;; Files an agent handed the user to look at, keyed by the same identity a
    ;; session's note uses.  Two timestamps, not one: `shared_at' is the first
    ;; time a path was shared and is what orders the list, while `updated_at'
    ;; is the latest, so an agent re-sharing a changed file can light its row
    ;; up again without the row moving out from under the cursor.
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

    "CREATE TABLE IF NOT EXISTS shared_files (
       kind       TEXT    NOT NULL,
       key        TEXT    NOT NULL,
       path       TEXT    NOT NULL,
       label      TEXT,
       shared_at  INTEGER NOT NULL,
       updated_at INTEGER NOT NULL,
       visited_at INTEGER,
       PRIMARY KEY (kind, key, path))"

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
       PRIMARY KEY (kind, key, path))"

    ;; External work items an agent wants to keep visible beside its shared
    ;; files.  Each URL has its own row; retrying a registration is idempotent.
    "CREATE TABLE IF NOT EXISTS shared_links (
       owner_kind TEXT    NOT NULL,
       owner_key  TEXT    NOT NULL,
       link_kind  TEXT    NOT NULL,
       url        TEXT    NOT NULL,
       label      TEXT,
       shared_at  INTEGER NOT NULL,
       updated_at INTEGER NOT NULL,
       visited_at INTEGER,
       PRIMARY KEY (owner_kind, owner_key, url))"

    ;; Folders a workflow stage registered for its session: the task's Plans
    ;; folder and its code folder(s).  They are not rendered as rows; `O' on
    ;; the dashboard opens them (agent-workflow.el).
    "CREATE TABLE IF NOT EXISTS registered_folders (
       owner_kind  TEXT    NOT NULL,
       owner_key   TEXT    NOT NULL,
       folder_kind TEXT    NOT NULL,
       path        TEXT    NOT NULL,
       shared_at   INTEGER NOT NULL,
       PRIMARY KEY (owner_kind, owner_key, folder_kind, path))")
  "Statements that bring an empty or existing database up to date.
Schema migrations are handled by `rsr/agent-sessions--db-migrate'.")

(defun rsr/agent-sessions--db-migrate (db)
  "Migrate existing tables in DB after the additive schema is installed."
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
      (sqlite-execute db "ALTER TABLE attachments ADD COLUMN label_generated INTEGER NOT NULL DEFAULT 0"))))

(defun rsr/agent-sessions--now () (truncate (float-time)))

(defun rsr/agent-sessions--db ()
  "Return the open database handle, creating the file on first use.
Opening also reaps (see `rsr/agent-sessions--db-reap'), which is why every
caller goes through here rather than touching `rsr/agent-sessions--db'."
  (if (sqlitep rsr/agent-sessions--db)
      rsr/agent-sessions--db
    (let ((db (sqlite-open rsr/agent-sessions-db-file)))
      ;; WAL so a second Emacs reading the file can't block this one; the
      ;; timeout so that if one does write, we wait rather than signalling.
      (sqlite-execute db "PRAGMA journal_mode=WAL")
      (sqlite-execute db "PRAGMA busy_timeout=3000")
      (with-sqlite-transaction db
        (dolist (stmt rsr/agent-sessions--db-schema)
          (sqlite-execute db stmt))
        ;; The new tables are additive until the v4 migration lands.  Even a
        ;; fresh database is still v3 on disk: old callers write v3 rows.
        (sqlite-execute db "INSERT OR IGNORE INTO meta VALUES ('schema_version', '3')")
        (rsr/agent-sessions--db-migrate db))
      (setq rsr/agent-sessions--db db)
      (rsr/agent-sessions--db-reap db)
      db)))

;; Re-run the schema against an already-open handle, so *loading* this file
;; picks up a schema addition.  `--db' migrates only when it opens the file,
;; and the handle is cached for the life of the Emacs — so without this the
;; documented way to develop this package (reload into the running server)
;; leaves the new code querying a table the old connection never created,
;; which is a flood of "no such table" rather than a clean failure.  Every
;; statement is `IF NOT EXISTS', so re-running them costs nothing.
(when (sqlitep rsr/agent-sessions--db)
  (with-sqlite-transaction rsr/agent-sessions--db
    (dolist (stmt rsr/agent-sessions--db-schema)
      (sqlite-execute rsr/agent-sessions--db stmt))
    (rsr/agent-sessions--db-migrate rsr/agent-sessions--db)))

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
