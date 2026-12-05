#!/usr/bin/env bash
# When Emacs cannot write the reply file, the form has already run (a sent
# message is stored, a checked inbox consumed).  The reply must still come
# back, as text over the socket, not as a failure.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
bin="$(dirname "$(dirname "$here")")/emacs/agent-sessions/bin/emacs-agent"
. "$here/../emacs.sh"
if [ -z "${EMACS_BIN:-}" ] || [ -z "${EMACSCLIENT_BIN:-}" ]; then
  echo "emacs-agent-write-fails: SKIP (needs Emacs and emacsclient)"; exit 0
fi
tmp="$(mktemp -d /tmp/ea-wf.XXXXXX)"   # short: a unix socket path is limited
pid=
trap '[ -z "$pid" ] || { kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; }; rm -rf "$tmp"' EXIT
fail=0
check() { if ! "$@"; then echo "FAIL: $*"; fail=1; fi; }

# The stand-in counts its runs and answers "mail 1".
"$EMACS_BIN" -Q --fg-daemon="$tmp/srv" \
  --eval '(defvar ea-runs 0)' \
  --eval '(defun rsr/agent-orchestration-check (&rest _) (setq ea-runs (1+ ea-runs)) "mail 1")' \
  --eval '(defun ea-runs () ea-runs)' >"$tmp/emacs.log" 2>&1 &
pid=$!
for _ in $(seq 1 100); do [ -S "$tmp/srv" ] && break; sleep 0.1; done

# A reply directory the run cannot write into: make it vanish under the call.
fake="$tmp/fake"; mkdir "$fake"
cat > "$fake/emacsclient" <<FAKE
#!/bin/sh
rm -rf "\$TMPDIR"/emacs-agent.*
exec "$EMACSCLIENT_BIN" -s "$tmp/srv" "\$@"
FAKE
chmod +x "$fake/emacsclient"

out=$(env -u EMACSCLIENT EMACSCLIENT="$fake/emacsclient" TMPDIR="$tmp" \
  EMACS_AGENT_SESSION_ID=1-2 EMACS_AGENT_SPOOL="$tmp/spool" \
  sh "$bin" check 2>"$tmp/err"); rc=$?
check test "$rc" -eq 0
check test "$out" = "mail 1"
check test "$("$EMACSCLIENT_BIN" -s "$tmp/srv" -e '(ea-runs)')" = 1

if (( fail == 0 )); then echo "emacs-agent-write-fails: PASS"; else echo "emacs-agent-write-fails: FAIL"; fi
exit $fail
