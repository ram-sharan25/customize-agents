#!/usr/bin/env bash
# emacs-agent with a long reply: an emacsclient older than its server does not
# understand the server's -print-nonl chunks and prints them still quoted
# (spaces as &_, "-" as &-) after an "Unknown message" error.  `list' must come
# back as plain text anyway, so replies travel through a file, not stdout.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
bin="$(dirname "$(dirname "$here")")/emacs/agent-sessions/bin/emacs-agent"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fail=0
check() { if ! "$@"; then echo "FAIL: $*"; fail=1; fi; }

# A stand-in for the old client.  The text is the worker list of a busy day.
mkdir -p "$tmp/fake"
for i in $(seq 1 40); do
  printf '54803-%d  agy     running         research: phases 4-5 code map (agy)\n' "$i"
done > "$tmp/text"
cat > "$tmp/fake/emacsclient" <<FAKE
#!/bin/sh
[ "\$1" = -e ] || exit 1
case "\$2" in
  t) echo t; exit 0 ;;
esac
# A reply written to a file named in the form: only a short acknowledgement
# goes over the socket.
f=\$(printf '%s' "\$2" | sed -n 's/.*with-temp-file "\([^"]*\)".*/\1/p')
if [ -n "\$f" ]; then
  cp "$tmp/text" "\$f"
  echo '"ok"'
  exit 0
fi
echo '*ERROR*: Unknown message: print-nonl &_(pi)'
sed -e 's/ /\&_/g' -e 's/-/\&-/g' "$tmp/text"
exit 1
FAKE
chmod +x "$tmp/fake/emacsclient"

ea() {
  env -u EMACSCLIENT PATH="$tmp/fake:/usr/bin:/bin" TMPDIR="$tmp" \
    EMACS_AGENT_SESSION_ID=1-2 EMACS_AGENT_COORDINATOR=1-1 \
    EMACS_AGENT_SPOOL="$tmp/spool" sh "$bin" "$@"
}

out=$(ea list 2>"$tmp/err"); rc=$?
check test "$rc" -eq 0
check test "$out" = "$(cat "$tmp/text")"
check test -z "$(grep -F '&' <<<"$out")"
# No reply file is left behind.
check test -z "$(find "$tmp" -maxdepth 1 -name 'emacs-agent.*')"

if (( fail == 0 )); then echo "emacs-agent-long-reply: PASS"; else echo "emacs-agent-long-reply: FAIL"; fi
exit $fail
