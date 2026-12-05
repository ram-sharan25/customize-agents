#!/usr/bin/env bash
# The test guard (tests/emacs.sh, TEST_EMACS_ISOLATE) protects the database
# of the user who runs the tests, also in a test Emacs started under another
# HOME, as the config checks start theirs.  Here a disposable home stands in
# for the user's: its database must refuse a child Emacs whose HOME differs,
# and be left as it was.
source "$(dirname "$0")/../skills/lib.sh"
source "$repo/tests/emacs.sh"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
parent="$tmp/parent home"
child="$tmp/child home"
mkdir -p "$parent/.emacs.d" "$child/.emacs.d"
sentinel="$parent/.emacs.d/agent-sessions.db"

if [ -z "$EMACS_BIN" ]; then
  fail 'test guard: no Emacs'
elif ! sqlite3 "$sentinel" "CREATE TABLE sentinel (x); INSERT INTO sentinel VALUES (1);"; then
  fail 'test guard: could not make the sentinel database'
else
  before=$(sqlite3 "$sentinel" .dump)
  # As run.sh would be for that user: emacs.sh is read under the parent's
  # HOME, and the child Emacs then runs under its own.
  env -u AGENT_SESSIONS_PROTECTED_DB -u AGENT_SESSIONS_TEST_OPENED HOME="$parent" \
      TEST_GUARD_DB="$sentinel" TEST_GUARD_CHILD="$child" EMACS_BIN="$EMACS_BIN" \
      bash -c '. "$1/tests/emacs.sh"
               HOME="$TEST_GUARD_CHILD" "$EMACS_BIN" -Q --batch --eval "$TEST_EMACS_ISOLATE" \
                 --eval "(let ((db (sqlite-open (getenv \"TEST_GUARD_DB\"))))
                           (sqlite-execute db \"CREATE TABLE written (x)\"))"' \
      _ "$repo" >"$tmp/out" 2>&1
  status=$?
  [ "$status" -ne 0 ] || fail 'test guard: the child Emacs opened the parent database'
  grep -q 'A test opened the live agent-sessions database' "$tmp/out" \
    || fail "test guard: no refusal: $(tail -n 3 "$tmp/out")"
  [ "$(sqlite3 "$sentinel" .dump)" = "$before" ] \
    || fail 'test guard: the parent database changed'
fi
finish
