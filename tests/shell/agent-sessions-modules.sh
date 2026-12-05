#!/usr/bin/env bash
# Structural checks for the ordered agent-sessions module split.
source "$(dirname "$0")/../skills/lib.sh"
source "$repo/tests/emacs.sh"

modules=(base wiring db terminals store shared render display commands restore orchestration worktrees hooks)
# Extend this count as each group of modules is moved.
checked=6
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

if test_emacs_check magit; then
  "$EMACS_BIN" -Q --batch \
    --eval '(progn (setq package-user-dir (getenv "EMACS_PACKAGE_DIR")) (package-initialize))' \
    -L "$repo/emacs/agent-sessions" -l agent-sessions \
    || fail 'agent-sessions: batch load failed'
else
  fail 'agent-sessions: batch Emacs prerequisites missing'
fi
finish
