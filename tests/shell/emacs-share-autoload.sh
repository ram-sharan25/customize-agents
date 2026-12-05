#!/usr/bin/env bash
# Every Lisp function bin/emacs-share calls over emacsclient carries exactly one
# ;;;###autoload cookie on the line above its defun: the package is loaded with
# `require' today, but whoever builds a loaddefs file would lose the entry
# point that has none.
source "$(dirname "$0")/../skills/lib.sh"
dir="$repo/emacs/agent-sessions"

fns=$(grep -o '(rsr/agent-sessions-share-[a-z-]*' "$dir/bin/emacs-share" | tr -d '(' | sort -u)
[[ -n "$fns" ]] || fail "no rsr/agent-sessions-share-* call found in bin/emacs-share"
for fn in $fns; do
  file=$(grep -l "^(defun $fn " "$dir"/*.el | grep -v -e '-test\.el$' | head -1)
  [[ -n "$file" ]] || { fail "$fn: no defun found"; continue; }
  line=$(grep -n "^(defun $fn " "$file" | head -1 | cut -d: -f1)
  above=$(sed -n "$((line - 1))p" "$file")
  [[ "$above" == ";;;###autoload" ]] || fail "$fn ($file:$line): no autoload cookie above it"
  [[ "$(sed -n "$((line - 2))p" "$file")" != ";;;###autoload" ]] || fail "$fn ($file:$line): autoload cookie twice"
done
finish
