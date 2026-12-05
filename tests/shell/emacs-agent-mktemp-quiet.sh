#!/usr/bin/env bash
# When no reply file can be made, emacs-agent answers over the socket and says
# nothing about it: mktemp's own complaint does not reach the caller's stderr.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
bin="$(dirname "$(dirname "$here")")/emacs/agent-sessions/bin/emacs-agent"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fail=0
check() { if ! "$@"; then echo "FAIL: $*"; fail=1; fi; }

# The reply directory is gone before the first call, as when the disk is full
# or $TMPDIR was cleaned: the stand-in removes it, and `wait' polls again.
mkdir -p "$tmp/fake"
cat > "$tmp/fake/emacsclient" <<'FAKE'
#!/bin/sh
rm -rf "$TMPDIR"/emacs-agent.*
[ "$2" = t ] && exit 0
echo '"wait: continue\\n"'
FAKE
chmod +x "$tmp/fake/emacsclient"

env -u EMACSCLIENT PATH="$tmp/fake:/usr/bin:/bin" TMPDIR="$tmp" \
  EMACS_AGENT_SESSION_ID=1-2 EMACS_AGENT_COORDINATOR=1-1 \
  EMACS_AGENT_SPOOL="$tmp/spool" \
  sh "$bin" wait --timeout 3 --interval 1 >"$tmp/out" 2>"$tmp/err"
check test ! -s "$tmp/err"

if (( fail == 0 )); then echo "emacs-agent-mktemp-quiet: PASS"; else echo "emacs-agent-mktemp-quiet: FAIL"; fi
exit $fail
