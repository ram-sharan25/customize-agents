#!/bin/bash
# AC32 (AC11): the first start of the new code over the old records.  The test
# database is given the old shapes: `keel_layouts' with eight one-window states
# (as the user's: a `window-state-get' of a lone window naming a pane buffer
# `keel:<id>') and `keel_terminals' rows without the `ended' and `instance'
# columns, for terminals the owner does not list.  A new Emacs starts: no
# message names a `keel:' buffer or an error, nothing is shown, no terminal is
# lost, the layouts table is gone, and every old row is marked ended.
. "$(dirname "$0")/lib.sh"
keel_begin AC32
emacs_stop

db=$keel_dir/agent-sessions.db
# One window-state-get of a lone window, as Emacs prints it; the buffer name is a placeholder.
state=$(scrub "$EMACS_APP/Emacs" -Q --batch --eval '(let ((print-length nil) (print-level nil))
  (switch-to-buffer (get-buffer-create "KEELBUF"))
  (princ (prin1-to-string (window-state-get (selected-window) t))))' 2>/dev/null)
case "$state" in *'"KEELBUF"'*) ;; *) fail AC32 "no window state to copy: $state" ;; esac

# The old shapes: the tables are made again as the old code made them.
sqlite3 "$db" "DROP TABLE IF EXISTS keel_layouts; DROP TABLE IF EXISTS keel_terminals;
  DELETE FROM meta WHERE key = 'keel_records_v2';
  CREATE TABLE keel_terminals (
    owner_id TEXT PRIMARY KEY, id TEXT NOT NULL, group_name TEXT, cwd TEXT,
    title TEXT, status TEXT, last_event TEXT, updated_at INTEGER NOT NULL);
  CREATE TABLE keel_layouts (
    group_name TEXT NOT NULL, arrangement INTEGER NOT NULL,
    current INTEGER NOT NULL DEFAULT 0, state TEXT NOT NULL,
    updated_at INTEGER NOT NULL, PRIMARY KEY (group_name, arrangement));" || fail AC32 "could not shape the old tables"
for n in 1 2 3 4 5 6 7 8; do
  s=${state//KEELBUF/keel:old$n}; s=${s//\'/\'\'}
  sqlite3 "$db" "INSERT INTO keel_layouts (group_name, arrangement, current, state, updated_at)
                   VALUES ('grp$n', 0, 1, '$s', 1);
                 INSERT INTO keel_terminals (owner_id, id, group_name, cwd, title, status, last_event, updated_at)
                   VALUES ('old$n', 'oldid$n', 'grp$n', '/tmp', 'old', 'idle', 'x', 1);" || fail AC32 "could not write old row $n"
done
[ "$(sqlite3 "$db" "SELECT count(*) FROM keel_layouts")" = 8 ] || fail AC32 "the old layouts were not written"
[ "$(sqlite3 "$db" "SELECT count(*) FROM pragma_table_info('keel_terminals') WHERE name IN ('ended','instance')")" = 0 ] \
  || fail AC32 "the old keel_terminals has the new columns"

emacs_start || fail AC32 "Emacs did not start over the old records"
ev '(progn (rsr/agent-sessions-list) t)' >/dev/null
sleep 3
[ "$(ev '(with-current-buffer "*Messages*"
           (save-excursion (goto-char (point-min)) (and (re-search-forward "^keel:" nil t) t)))')" = nil ] \
  || fail AC32 "*Messages* has a line starting with keel:"
[ "$(ev '(with-current-buffer "*Messages*"
           (save-excursion (goto-char (point-min))
             (let ((case-fold-search t)) (and (re-search-forward "keel.*error\\|error.*keel" nil t) t))))')" = nil ] \
  || fail AC32 "*Messages* has an error that names keel"
[ -z "$(shown_panes)" ] || fail AC32 "a pane is on screen: ($(shown_panes))"
[ -z "$(lost_ids)" ] || fail AC32 "a terminal is lost: $(lost_ids)"
[ -z "$(sqlite3 "$db" "SELECT name FROM sqlite_master WHERE name = 'keel_layouts'")" ] \
  || fail AC32 "the keel_layouts table is still there"
[ "$(sqlite3 "$db" "SELECT count(*) FROM keel_terminals WHERE owner_id LIKE 'old%'")" = 8 ] \
  || fail AC32 "the old terminal rows are not all kept"
[ "$(sqlite3 "$db" "SELECT count(*) FROM keel_terminals WHERE owner_id LIKE 'old%' AND ended = 1")" = 8 ] \
  || fail AC32 "not every old row is marked ended"
pass AC32
