#!/usr/bin/env bash
# agent-launch with no Emacs: dies at once outside tmux, keeps the tmux fallback inside it.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
bin="$(dirname "$(dirname "$here")")/emacs/agent-sessions/bin/agent-launch"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fail=0
check() { if ! "$@"; then echo "FAIL: $*"; fail=1; fi; }

mkdir -p "$tmp/fake" "$tmp/task"
printf '#!/bin/sh\nexit 1\n' > "$tmp/fake/emacsclient"
printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "%s/tmux.log"\n[ "$1" = has-session ] && exit 0\nexit 1\n' "$tmp" > "$tmp/fake/tmux"
chmod +x "$tmp/fake/emacsclient" "$tmp/fake/tmux"

t0=$(date +%s)
env -u TMUX -u TMUX_PANE PATH="$tmp/fake:/usr/bin:/bin" \
  sh "$bin" --top --skill understand --task "$tmp/task" >/dev/null 2>"$tmp/err"; rc=$?
t1=$(date +%s)
check test "$rc" -eq 2
check test $((t1 - t0)) -lt 2
check grep -q 'Emacs is not running' "$tmp/err"
check test ! -e "$tmp/tmux.log"
check test "$(grep -c 'plain tmux' "$tmp/err")" -eq 0

env PATH="$tmp/fake:/usr/bin:/bin" TMUX=/x,1,2 TMUX_PANE=%1 \
  AGENT_LAUNCH_FAKE_PANE='s	@1	1	%1' \
  sh "$bin" --top --skill understand --task "$tmp/task" >/dev/null 2>"$tmp/err2"
check test -e "$tmp/tmux.log"
check grep -q 'new-window' "$tmp/tmux.log"
check grep -q 'plain tmux' "$tmp/err2"

if (( fail == 0 )); then echo "agent-launch-down: PASS"; else echo "agent-launch-down: FAIL"; fi
exit $fail
