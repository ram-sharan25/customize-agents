#!/usr/bin/env bash
# emacs-agent when the socket delivers a long reply in pieces.  emacsclient
# reads the server's reply in separate reads and does not rejoin a message
# that straddles two of them: it prints "Unknown message" for the fragments
# and leaves the rest still quoted (spaces as &_, "-" as &-).  A busy machine
# splits a long reply this way, a short one rarely.  This test makes it
# certain: a real Emacs server and the real emacsclient, with a proxy between
# them that delivers 100 bytes at a time.  `list' must still print plain text,
# so replies travel through a file, not emacsclient's stdout.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
bin="$(dirname "$(dirname "$here")")/emacs/agent-sessions/bin/emacs-agent"
. "$here/../emacs.sh"
if ! command -v python3 >/dev/null || [ -z "${EMACS_BIN:-}" ] || [ -z "${EMACSCLIENT_BIN:-}" ]; then
  echo "emacs-agent-split-reply: SKIP (needs python3, Emacs and emacsclient)"; exit 0
fi
tmp="$(mktemp -d /tmp/ea-split.XXXXXX)"   # short: a unix socket path is limited
pids=()
cleanup() {
  if [ -n "${pids[*]:-}" ]; then
    kill "${pids[@]}" 2>/dev/null
    wait "${pids[@]}" 2>/dev/null || true
  fi
  rm -rf "$tmp"
}
trap cleanup EXIT
fail=0
check() { if ! "$@"; then echo "FAIL: $*"; fail=1; fi; }

for i in $(seq 1 40); do
  printf '54803-%d  agy     running         research: phases 4-5 code map (agy)\n' "$i"
done > "$tmp/text"

"$EMACS_BIN" -Q --fg-daemon="$tmp/srv" \
  --eval "(defun rsr/agent-orchestration-list (_id) (with-temp-buffer (insert-file-contents \"$tmp/text\") (buffer-string)))" \
  >"$tmp/emacs.log" 2>&1 &
pids+=($!)
for _ in $(seq 1 100); do [ -S "$tmp/srv" ] && break; sleep 0.1; done
python3 -I "$here/split-proxy.py" "$tmp/srv" "$tmp/px" 100 >/dev/null 2>&1 &
pids+=($!)
for _ in $(seq 1 50); do [ -S "$tmp/px" ] && break; sleep 0.1; done
if [ ! -S "$tmp/px" ] || [ ! -S "$tmp/srv" ]; then
  echo "FAIL: test Emacs server or proxy did not start"; exit 1
fi

# The premise: asked directly, the real client mangles this reply.
raw=$("$EMACSCLIENT_BIN" -s "$tmp/px" -e '(rsr/agent-orchestration-list "1-2")' 2>&1)
check test -n "$(grep -F 'Unknown message' <<<"$raw")"

out=$(env -u EMACSCLIENT EMACSCLIENT="$EMACSCLIENT_BIN" EMACS_SOCKET_NAME="$tmp/px" \
  TMPDIR="$tmp" EMACS_AGENT_SESSION_ID=1-2 EMACS_AGENT_COORDINATOR=1-1 \
  EMACS_AGENT_SPOOL="$tmp/spool" sh "$bin" list 2>"$tmp/err"); rc=$?
check test "$rc" -eq 0
check test "$out" = "$(cat "$tmp/text")"
check test -z "$(grep -F 'Unknown message' <<<"$out")"
# No reply file is left behind.
check test -z "$(find "$tmp" -maxdepth 1 -name 'emacs-agent.*')"

if (( fail == 0 )); then echo "emacs-agent-split-reply: PASS"; else echo "emacs-agent-split-reply: FAIL"; fi
exit $fail
