#!/usr/bin/env bash
# Full suite: every structural and shell check, then the ERT tests in batch.
# Exits non-zero when anything fails.  The Emacs and its package directory
# are found by tests/emacs.sh (EMACS_BIN and EMACS_PACKAGE_DIR override).
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
repo="$(dirname "$here")"
. "$here/emacs.sh"
# Run from a session terminal, these would send the scripts under test to the
# live Emacs instead of the tests' stand-in emacsclient.
unset EMACSCLIENT EMACS_SOCKET_NAME $(compgen -v EMACS_AGENT_)
status=0

for check in "$here"/skills/*.sh "$here"/shell/*.sh; do
  [[ -e "$check" && "$(basename "$check")" != lib.sh ]] || continue
  bash "$check" || status=1
done

if ! test_emacs_check magit; then
  echo "ERT tests not run: see above."
  status=1
else
  ert_files=()
  for f in "$repo"/emacs/agent-sessions/*-test.el; do ert_files+=(-l "$f"); done
  if ! ert_out=$(cd "$repo/emacs/agent-sessions" && "$EMACS_BIN" -Q --batch \
      --eval '(progn (setq package-user-dir (getenv "EMACS_PACKAGE_DIR")) (package-initialize))' \
      -L . "${ert_files[@]}" -f ert-run-tests-batch-and-exit 2>&1); then
    echo "$ert_out" | grep -E 'FAILED|unexpected|Error|error' | head -40
    status=1
  fi
  echo "$ert_out" | grep -E '^Ran [0-9]+ tests'
fi

if (( status == 0 )); then echo "SUITE: PASS"; else echo "SUITE: FAIL"; fi
exit $status
