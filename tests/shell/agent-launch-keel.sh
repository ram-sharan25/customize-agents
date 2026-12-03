#!/usr/bin/env bash
# agent-launch outside tmux, with Emacs answering as it does for a keel terminal:
# "Opened OWNER-ID TERMINAL-ID" (no tmux window id).  It must report via: emacs.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
bin="$(dirname "$(dirname "$here")")/emacs/agent-sessions/bin/agent-launch"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fail=0
check() { if ! "$@"; then echo "FAIL: $*"; fail=1; fi; }

mkdir -p "$tmp/fake" "$tmp/task"
printf '#!/bin/sh\necho "\\"Opened 77-2 77-2\\""\n' > "$tmp/fake/emacsclient"
chmod +x "$tmp/fake/emacsclient"

env -u TMUX -u TMUX_PANE PATH="$tmp/fake:/usr/bin:/bin" \
  sh "$bin" --top --skill understand --task "$tmp/task" >"$tmp/out" 2>"$tmp/err"; rc=$?
check test "$rc" -eq 0
check grep -q '^via: *emacs (terminal 77-2)' "$tmp/out"
check test ! -s "$tmp/err"

if (( fail == 0 )); then echo "agent-launch-keel: PASS"; else echo "agent-launch-keel: FAIL"; cat "$tmp/err"; fi
exit $fail
