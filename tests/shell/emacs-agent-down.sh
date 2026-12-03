#!/usr/bin/env bash
# emacs-agent while Emacs is down: send queues, ask/wait ride it out, spawn refuses.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
bin="$(dirname "$(dirname "$here")")/emacs/agent-sessions/bin/emacs-agent"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fail=0
check() { if ! "$@"; then echo "FAIL: $*"; fail=1; fi; }
# Seconds with milliseconds: whole seconds from `date +%s` turn a 30 ms call
# into "1 s" whenever it crosses a second boundary.
now() { perl -MTime::HiRes=time -e 'printf "%.3f", time'; }
under() { perl -e 'exit !($ARGV[1] - $ARGV[0] < $ARGV[2])' "$@"; }

mkdir -p "$tmp/fake"
printf '#!/bin/sh\nexit 1\n' > "$tmp/fake/emacsclient"
chmod +x "$tmp/fake/emacsclient"

ea() {
  env -u TMUX -u TMUX_PANE PATH="$tmp/fake:/usr/bin:/bin" \
    EMACS_AGENT_SESSION_ID=1-2 EMACS_AGENT_COORDINATOR=1-1 \
    EMACS_AGENT_SPOOL="$tmp/spool" sh "$bin" "$@"
}

out=$(ea send --to 1-1 --type status --subject S --body B 2>"$tmp/err"); rc=$?
check test "$rc" -eq 0
check test "${out#Queued}" != "$out"
files=$(find "$tmp/spool/mail" -type f 2>/dev/null)
check test "$(printf '%s' "$files" | grep -c .)" -eq 1
decoded=$(while IFS= read -r l; do printf '[%s]' "$(printf '%s' "$l" | base64 -d)"; done < "$files")
check test "$decoded" = "[1-2][1-1][status][S][B][][]"
# Written in tmp/ and renamed into mail/: nothing is left behind.
check test -z "$(find "$tmp/spool/tmp" -type f 2>/dev/null)"

t0=$(date +%s)
ea ask --question Q --timeout 2 --interval 1 >/dev/null 2>"$tmp/err"; rc=$?
t1=$(date +%s)
check test "$rc" -eq 1
check test $((t1 - t0)) -ge 2
check grep -q 'not reachable for' "$tmp/err"

t0=$(now)
ea spawn --type claude --worktree "$tmp" --task T >/dev/null 2>"$tmp/err"; rc=$?
t1=$(now)
check test "$rc" -eq 1
check under "$t0" "$t1" 1.0
check grep -q 'Emacs is not running' "$tmp/err"

ea wait --timeout 2 --interval 1 >/dev/null 2>"$tmp/err"; rc=$?
check test "$rc" -eq 1
check grep -q 'not reachable' "$tmp/err"

if (( fail == 0 )); then echo "emacs-agent-down: PASS"; else echo "emacs-agent-down: FAIL"; fi
exit $fail
