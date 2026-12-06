#!/usr/bin/env bash
# Structural checks for the ordered agent-sessions module split.
source "$(dirname "$0")/../skills/lib.sh"
source "$repo/tests/emacs.sh"

# Feature names, in load order: the thirteen parts of the split, with the
# workspace and attachments stores between the keyed stores and shared.
modules=(agent-sessions-base agent-sessions-wiring agent-sessions-db
         agent-sessions-terminals agent-sessions-store
         agent-sessions-picker agent-workspace agent-attachments
         agent-sessions-shared agent-sessions-render agent-sessions-display
         agent-sessions-commands agent-sessions-restore
         agent-sessions-orchestration agent-sessions-worktrees agent-sessions-hooks)
entry="$repo/emacs/agent-sessions/agent-sessions.el"
previous=0
for feature in "${modules[@]}"; do
  file="$repo/emacs/agent-sessions/$feature.el"
  if [[ ! -f "$file" ]]; then
    fail "emacs/agent-sessions/$feature.el: missing"
  else
    require_text "$file" "(provide '$feature)"
  fi
  line=$(grep -nFx "(require '$feature)" "$entry" | cut -d: -f1)
  if [[ -z "$line" ]]; then
    fail "emacs/agent-sessions/agent-sessions.el: missing require for $feature"
  elif (( line <= previous )); then
    fail "emacs/agent-sessions/agent-sessions.el: require for $feature out of order"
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
    --eval "$TEST_EMACS_ISOLATE" \
    --eval '(progn (setq package-user-dir (getenv "EMACS_PACKAGE_DIR")) (package-initialize))' \
    -L "$repo/emacs/agent-sessions" -l agent-sessions \
    --eval '(princ (mapconcat #'"'"'symbol-name rsr/agent-sessions--modules " "))' 2>/dev/null)
  [[ "$listed" == "${modules[*]}" ]] \
    || fail "rsr/agent-sessions--modules: '$listed' differs from '${modules[*]}'"
  "$EMACS_BIN" -Q --batch \
    --eval "$TEST_EMACS_ISOLATE" \
    --eval '(progn (setq package-user-dir (getenv "EMACS_PACKAGE_DIR")) (package-initialize))' \
    -L "$repo/emacs/agent-sessions" -l agent-sessions \
    || fail 'agent-sessions: batch load failed'
else
  fail 'agent-sessions: batch Emacs prerequisites missing'
fi
finish
