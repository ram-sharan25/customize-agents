#!/usr/bin/env bash
# emacsclient.sh: $EMACSCLIENT wins, then PATH; a missing one is one sentence.
# Never runs an emacsclient: every one it finds is a fake.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
lib="$(dirname "$(dirname "$here")")/emacs/agent-sessions/emacsclient.sh"
bin="$(dirname "$lib")/bin"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fail=0
check() { if ! "$@"; then echo "FAIL: $*"; fail=1; fi; }

mkdir -p "$tmp/path" "$tmp/my dir"
printf '#!/bin/sh\nexit 0\n' > "$tmp/path/emacsclient"
printf '#!/bin/sh\nexit 0\n' > "$tmp/my dir/ec"
chmod +x "$tmp/path/emacsclient" "$tmp/my dir/ec"
find_with() { env -i PATH="$1" ${2:+EMACSCLIENT="$2"} sh -c '. "$0"; find_emacsclient; echo "$emacsclient"' "$lib"; }

check test "$(find_with "$tmp/path:/usr/bin:/bin")" = "$tmp/path/emacsclient"
check test "$(find_with "$tmp/path:/usr/bin:/bin" "$tmp/my dir/ec")" = "$tmp/my dir/ec"
# Set but wrong: it fails rather than falling back to another.
check test -z "$(find_with "$tmp/path:/usr/bin:/bin" /nonexistent/emacsclient)"

# A command with none says so in one sentence and opens nothing.
err=$(env -i HOME="$tmp" PATH=/usr/bin:/bin EMACSCLIENT=/nonexistent/emacsclient \
  EMACS_AGENT_SESSION_ID=1-2 sh "$bin/emacs-agent" list 2>&1); rc=$?
check test "$rc" -ne 0
check test "$(printf '%s\n' "$err" | wc -l | tr -d ' ')" -eq 1
check grep -q 'EMACSCLIENT is set to /nonexistent/emacsclient' <<<"$err"

if (( fail == 0 )); then echo "ok   emacsclient.sh"; else echo "FAIL emacsclient.sh"; fi
exit $fail
