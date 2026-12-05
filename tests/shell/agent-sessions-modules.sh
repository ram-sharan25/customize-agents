#!/usr/bin/env bash
# Structural checks for the ordered agent-sessions module split.
source "$(dirname "$0")/../skills/lib.sh"
source "$repo/tests/emacs.sh"

modules=(base wiring db terminals store shared render display commands restore orchestration worktrees hooks)
checked=${#modules[@]}
entry="$repo/emacs/agent-sessions/agent-sessions.el"
previous=0
for part in "${modules[@]:0:checked}"; do
  file="$repo/emacs/agent-sessions/agent-sessions-$part.el"
  if [[ ! -f "$file" ]]; then
    fail "emacs/agent-sessions/agent-sessions-$part.el: missing"
  else
    require_text "$file" "(provide 'agent-sessions-$part)"
  fi
  line=$(grep -nFx "(require 'agent-sessions-$part)" "$entry" | cut -d: -f1)
  if [[ -z "$line" ]]; then
    fail "emacs/agent-sessions/agent-sessions.el: missing require for $part"
  elif (( line <= previous )); then
    fail "emacs/agent-sessions/agent-sessions.el: require for $part out of order"
  else
    previous=$line
  fi
done

if (( $(wc -l < "$entry") >= 400 )); then
  fail 'agent-sessions.el: more than 400 lines'
fi
require_text "$entry" '(defun rsr/agent-sessions-reload'
require_text "$repo/emacs/agent-sessions/CLAUDE.md" 'rsr/agent-sessions-reload'

if test_emacs_check magit; then
  listed=$("$EMACS_BIN" -Q --batch \
    --eval '(progn (setq package-user-dir (getenv "EMACS_PACKAGE_DIR")) (package-initialize))' \
    -L "$repo/emacs/agent-sessions" -l agent-sessions \
    --eval '(princ (mapconcat (lambda (m) (substring (symbol-name m) (length "agent-sessions-"))) rsr/agent-sessions--modules " "))' 2>/dev/null)
  [[ "$listed" == "${modules[*]}" ]] \
    || fail "rsr/agent-sessions--modules: '$listed' differs from '${modules[*]}'"
  "$EMACS_BIN" -Q --batch \
    --eval '(progn (setq package-user-dir (getenv "EMACS_PACKAGE_DIR")) (package-initialize))' \
    -L "$repo/emacs/agent-sessions" -l agent-sessions \
    || fail 'agent-sessions: batch load failed'
else
  fail 'agent-sessions: batch Emacs prerequisites missing'
fi
finish
