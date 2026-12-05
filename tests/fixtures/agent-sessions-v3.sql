-- A schema-3 agent-sessions database, as the code before workspaces left it.
-- Loaded by agent-workspace-test.el, which fills in the placeholders from a
-- real git repository it makes in a temporary directory:
--   @ROOT@  the main checkout (REPO/main/), canonical, with a trailing slash
--   @WT@    its linked worktree (REPO/feature/), the same form
--   @LINK@  a symbolic link to the worktree: a second spelling of @WT@
--   @PLANS@ a task folder, @FILE@ a file an agent sent, @SNAP1@ and @SNAP2@
--           the two saved versions of it
--   @PID@   this Emacs's pid, so the terminals it names count as running
--
-- One repository group: folder F with two agents (A1 in a keel terminal, A2
-- in a terminal of this Emacs), a plain shell in no folder, a stopped
-- terminal, links at the workspace, folder and session levels (one Linear),
-- a registered Plans folder, an unread shared file with two versions, and
-- one directory linked twice under two spellings.

CREATE TABLE IF NOT EXISTS meta (
  key   TEXT PRIMARY KEY,
  value TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS sessions (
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
  close_reason TEXT);
CREATE INDEX IF NOT EXISTS sessions_recent ON sessions (closed_at DESC);
CREATE INDEX IF NOT EXISTS sessions_open
  ON sessions (emacs_sid) WHERE closed_at IS NULL;
CREATE INDEX IF NOT EXISTS sessions_agent ON sessions (agent_sid);
CREATE TABLE IF NOT EXISTS folders (
  id   INTEGER PRIMARY KEY,
  repo TEXT NOT NULL,
  name TEXT NOT NULL COLLATE NOCASE,
  UNIQUE (repo, name));
CREATE TABLE IF NOT EXISTS session_folders (
  agent_sid TEXT PRIMARY KEY,
  folder_id INTEGER NOT NULL);
CREATE TABLE IF NOT EXISTS notes (
  kind       TEXT NOT NULL,
  key        TEXT NOT NULL,
  note       TEXT NOT NULL,
  updated_at INTEGER NOT NULL,
  PRIMARY KEY (kind, key));
CREATE TABLE IF NOT EXISTS session_states (
  kind       TEXT NOT NULL,
  key        TEXT NOT NULL,
  state      TEXT NOT NULL,
  updated_at INTEGER NOT NULL,
  PRIMARY KEY (kind, key));
CREATE TABLE IF NOT EXISTS order_entries (
  kind           TEXT    NOT NULL,
  scope_repo     TEXT    NOT NULL DEFAULT '',
  scope_worktree TEXT    NOT NULL DEFAULT '',
  member         TEXT    NOT NULL,
  position       INTEGER NOT NULL,
  PRIMARY KEY (kind, scope_repo, scope_worktree, member));
CREATE INDEX IF NOT EXISTS order_group
  ON order_entries (kind, scope_repo, scope_worktree, position);
CREATE TABLE IF NOT EXISTS mail (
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
  read_at    INTEGER);
CREATE INDEX IF NOT EXISTS mail_inbox ON mail (to_kind, to_key, read_at);
CREATE TABLE IF NOT EXISTS shared_files (
  kind       TEXT    NOT NULL,
  key        TEXT    NOT NULL,
  path       TEXT    NOT NULL,
  label      TEXT,
  shared_at  INTEGER NOT NULL,
  updated_at INTEGER NOT NULL,
  visited_at INTEGER,
  PRIMARY KEY (kind, key, path));
CREATE TABLE IF NOT EXISTS shared_file_snapshots (
  kind          TEXT    NOT NULL,
  key           TEXT    NOT NULL,
  path          TEXT    NOT NULL,
  previous_path TEXT,
  current_path  TEXT    NOT NULL,
  updated_at    INTEGER NOT NULL,
  PRIMARY KEY (kind, key, path));
CREATE TABLE IF NOT EXISTS shared_links (
  owner_kind TEXT    NOT NULL,
  owner_key  TEXT    NOT NULL,
  link_kind  TEXT    NOT NULL,
  url        TEXT    NOT NULL,
  label      TEXT,
  shared_at  INTEGER NOT NULL,
  updated_at INTEGER NOT NULL,
  visited_at INTEGER,
  PRIMARY KEY (owner_kind, owner_key, url));
CREATE TABLE IF NOT EXISTS registered_folders (
  owner_kind  TEXT    NOT NULL,
  owner_key   TEXT    NOT NULL,
  folder_kind TEXT    NOT NULL,
  path        TEXT    NOT NULL,
  shared_at   INTEGER NOT NULL,
  PRIMARY KEY (owner_kind, owner_key, folder_kind, path));
CREATE TABLE IF NOT EXISTS keel_terminals (
  owner_id TEXT PRIMARY KEY, id TEXT NOT NULL, group_name TEXT, cwd TEXT,
  title TEXT, status TEXT, last_event TEXT, updated_at INTEGER NOT NULL,
  ended INTEGER NOT NULL DEFAULT 0, instance TEXT, set_id TEXT);
CREATE INDEX IF NOT EXISTS keel_terminals_id ON keel_terminals (id);
CREATE TABLE IF NOT EXISTS keel_sets (
  set_id TEXT PRIMARY KEY, state TEXT NOT NULL, updated_at INTEGER NOT NULL);

INSERT INTO meta VALUES ('schema_version', '3');

INSERT INTO folders (id, repo, name) VALUES (1, '@ROOT@', 'F');

INSERT INTO sessions (emacs_sid, agent_type, agent_sid, worktree, repo, label,
                      title, opened_at, closed_at, close_reason) VALUES
  ('@PID@-1', 'claude', 'sid-a1', '@ROOT@', '@ROOT@', 'main (main)',
   'Agent one', 100, NULL, NULL),
  ('@PID@-2', 'claude', 'sid-a2', '@WT@', '@ROOT@', 'feature (feature)',
   'Agent two', 110, NULL, NULL),
  ('old-9', 'claude', 'sid-stop', '@ROOT@', '@ROOT@', 'main (main)',
   'Stopped one', 90, 95, 'emacs-exit');

INSERT INTO session_folders VALUES ('sid-a1', 1), ('sid-a2', 1);

INSERT INTO keel_terminals (owner_id, id, group_name, cwd, title, status,
                            last_event, updated_at, ended, instance) VALUES
  ('own-a1', '@PID@-1', 'repo', '@ROOT@', 'Agent one', 'stopped', 'Stop', 120, 0, 'i1'),
  ('own-sh', '@PID@-3', 'repo', '@ROOT@', NULL, NULL, NULL, 105, 0, 'i1'),
  ('own-stop', 'old-9', 'repo', '@ROOT@', 'Stopped one', 'stopped', 'Stop', 95, 0, 'i0'),
  ('own-done', 'old-8', 'repo', '@ROOT@', 'Ended', NULL, NULL, 80, 1, 'i0');

INSERT INTO shared_links VALUES
  ('workspace', '@ROOT@', 'plan', 'file:@PLANS@', 'The task', 10, 10, NULL),
  ('folder', '1', 'agenda', 'id:FIXTURE-HEADING', 'Do the thing', 20, 20, NULL),
  ('session', 'sid-a1', 'linear', 'https://linear.app/team/issue/AB-1', 'AB-1', 30, 30, 31),
  ('session', 'sid-a2', 'code', 'file:@WT@', 'older label', 40, 40, NULL),
  ('session', 'sid-a2', 'code', 'file:@LINK@', 'newer label', 41, 45, NULL);

INSERT INTO registered_folders VALUES ('session', 'sid-a1', 'plans', '@PLANS@', 50);

INSERT INTO shared_files VALUES ('session', 'sid-a2', '@FILE@', 'findings', 60, 70, NULL);
INSERT INTO shared_file_snapshots VALUES
  ('session', 'sid-a2', '@FILE@', '@SNAP1@', '@SNAP2@', 70);
