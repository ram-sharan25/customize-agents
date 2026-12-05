#!/usr/bin/env bash
# emacs-agent killed by a signal while emacsclient is still answering leaves
# no reply file behind.  The signal goes to the whole process group, as a
# terminal or a killed session sends it.
set -uo pipefail
set -m

here="$(cd "$(dirname "$0")" && pwd)"
bin="$(dirname "$(dirname "$here")")/emacs/agent-sessions/bin/emacs-agent"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fail=0
check() { if ! "$@"; then echo "FAIL: $*"; fail=1; fi; }

mkdir -p "$tmp/fake"
printf '#!/bin/sh\nsleep 2\necho "\\"\\""\n' > "$tmp/fake/emacsclient"
chmod +x "$tmp/fake/emacsclient"

for sig in INT TERM HUP; do
  env -u EMACSCLIENT PATH="$tmp/fake:/usr/bin:/bin" TMPDIR="$tmp" \
    EMACS_AGENT_SESSION_ID=1-2 EMACS_AGENT_COORDINATOR=1-1 \
    EMACS_AGENT_SPOOL="$tmp/spool" sh "$bin" list >/dev/null 2>&1 &
  pid=$!
  sleep 0.5
  # While emacsclient runs, the reply file exists.
  check test -n "$(find "$tmp" -name 'emacs-agent.*' -o -path "$tmp/emacs-agent.*/*" 2>/dev/null | head -1)"
  kill -"$sig" -- "-$pid" 2>/dev/null
  wait "$pid" 2>/dev/null
  sleep 0.3
  check test -z "$(find "$tmp" -name 'emacs-agent.*' 2>/dev/null)"
done

if (( fail == 0 )); then echo "emacs-agent-signal: PASS"; else echo "emacs-agent-signal: FAIL"; fi
exit $fail
