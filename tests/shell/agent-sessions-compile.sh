#!/usr/bin/env bash
# Byte-compiles each agent-sessions module and the entry on its own, and fails
# on an unresolved rsr/ function or variable.  A forward reference a split
# leaves without a declare-function shows up here; run.sh's ERT tests only
# find it when a test reaches the call.
#
# It compiles a copy in a temporary directory, so no .elc lands in the tree.
# AGENT_SESSIONS_SRC names the directory to copy (default: the package's).
source "$(dirname "$0")/../skills/lib.sh"
source "$repo/tests/emacs.sh"

modules=(agent-sessions-base agent-sessions-wiring agent-sessions-db
         agent-sessions-terminals agent-sessions-store
         agent-sessions-picker agent-workspace agent-attachments
         agent-sessions-shared agent-sessions-render agent-sessions-display
         agent-sessions-commands agent-sessions-restore
         agent-sessions-orchestration agent-sessions-worktrees agent-sessions-hooks
         agent-sessions-spool agent-sessions-keel agent-sessions-keel-layout)
src="${AGENT_SESSIONS_SRC:-$repo/emacs/agent-sessions}"

if ! test_emacs_check magit; then
  fail 'agent-sessions-compile: batch Emacs prerequisites missing'
  finish
fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
for f in "$src"/*.el; do
  case "$f" in *-test.el) ;; *) cp "$f" "$tmp/" ;; esac
done

files=()
for feature in "${modules[@]}"; do files+=("$feature.el"); done
files+=(agent-sessions.el)

for file in "${files[@]}"; do
  if [[ ! -f "$tmp/$file" ]]; then
    fail "$file: missing"
    continue
  fi
  out=$(cd "$tmp" && "$EMACS_BIN" -Q --batch \
    --eval "$TEST_EMACS_ISOLATE" \
    --eval '(progn (setq package-user-dir (getenv "EMACS_PACKAGE_DIR")) (package-initialize))' \
    -L "$tmp" --eval '(setq byte-compile-error-on-warn nil)' \
    -f batch-byte-compile "$file" 2>&1)
  warnings=$(printf '%s\n' "$out" \
    | grep -E 'is not known to be defined|reference to free variable|assignment to free variable' \
    | grep -E "rsr/" || true)
  if [[ -n "$warnings" ]]; then
    fail "$file: unresolved rsr/ symbols:"
    printf '%s\n' "$warnings"
  fi
  rm -f "$tmp"/*.elc
done
finish
