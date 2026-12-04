#!/usr/bin/env bash
# agent-launch with no Emacs, or an Emacs that says no: dies at once, opens nothing.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
bin="$(dirname "$(dirname "$here")")/emacs/agent-sessions/bin/agent-launch"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fail=0
check() { if ! "$@"; then echo "FAIL: $*"; fail=1; fi; }

mkdir -p "$tmp/fake" "$tmp/task"
printf '#!/bin/sh\nexit 1\n' > "$tmp/fake/emacsclient"
chmod +x "$tmp/fake/emacsclient"

t0=$(date +%s)
env -i HOME="$HOME" PATH="$tmp/fake:/usr/bin:/bin" \
  sh "$bin" --top --skill understand --task "$tmp/task" >/dev/null 2>"$tmp/err"; rc=$?
t1=$(date +%s)
check test "$rc" -eq 2
check test $((t1 - t0)) -lt 2
check grep -q 'Emacs is not running' "$tmp/err"

# Emacs answered but refused: its reason is reported, not "not running".
printf '#!/bin/sh\nprintf "%%s\\n" "\\"No Emacs terminal registered for session id 9-9\\""\n' > "$tmp/fake/emacsclient"
env -i HOME="$HOME" PATH="$tmp/fake:/usr/bin:/bin" \
  sh "$bin" --top --skill understand --task "$tmp/task" >/dev/null 2>"$tmp/err3"; rc=$?
check test "$rc" -ne 0
check grep -q 'Emacs declined: No Emacs terminal registered for session id 9-9' "$tmp/err3"
check test "$(grep -c 'not running' "$tmp/err3")" -eq 0

# Emacs answered with an error (emacsclient fails, yet `-e t' answers).
cat > "$tmp/fake/emacsclient" <<'SH'
#!/bin/sh
[ "$2" = t ] && { echo t; exit 0; }
echo '*ERROR*: Symbol’s function definition is void: rsr/agent-sessions-launch-spawn'
exit 1
SH
env -i HOME="$HOME" PATH="$tmp/fake:/usr/bin:/bin" \
  sh "$bin" --top --skill understand --task "$tmp/task" >/dev/null 2>"$tmp/err4"; rc=$?
check test "$rc" -ne 0
check grep -q 'Emacs refused: .*void: rsr/agent-sessions-launch-spawn' "$tmp/err4"
check test "$(grep -c 'not running' "$tmp/err4")" -eq 0

if (( fail == 0 )); then echo "agent-launch-down: PASS"; else echo "agent-launch-down: FAIL"; fi
exit $fail
