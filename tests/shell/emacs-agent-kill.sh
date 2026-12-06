#!/usr/bin/env bash
# emacs-agent kill: the verb sends the caller and the address to Emacs, with
# --force as t; --done sends the caller alone.  A refusal is one line on stderr
# and exit 1; a kill and a --done report print and exit 0.  A fake emacsclient
# records the form it was sent and answers with $ANSWER.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
bin="$(dirname "$(dirname "$here")")/emacs/agent-sessions/bin/emacs-agent"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fail=0
check() { if ! "$@"; then echo "FAIL: $*"; fail=1; fi; }

mkdir -p "$tmp/fake"
cat > "$tmp/fake/emacsclient" <<EOS
#!/bin/sh
[ "\$2" = t ] && exit 0
printf '%s\n' "\$2" > "$tmp/call"
printf '%s\n' "\$ANSWER"
EOS
chmod +x "$tmp/fake/emacsclient"

ea() { # ea ANSWER ARGS... ; stdout in $tmp/out, stderr in $tmp/err
  local answer=$1; shift
  rm -f "$tmp/call"
  env -u EMACSCLIENT PATH="$tmp/fake:/usr/bin:/bin" EMACS_AGENT_SESSION_ID=1-2 \
    TMPDIR="$tmp" ANSWER="$answer" sh "$bin" kill "$@" >"$tmp/out" 2>"$tmp/err"
}
sent() { grep -qF -- "$1" "$tmp/call" 2>/dev/null; }

# A kill names the caller and the address; force is off unless asked.
ea '"Killed 1-5 (job)"' --to 1-5; check test $? -eq 0
check sent '(rsr/agent-orchestration-kill "1-2" "1-5" nil)'
check grep -qx 'Killed 1-5 (job)' "$tmp/out"

ea '"Killed 1-5"' --to agent-session:claude:abc:/w --force; check test $? -eq 0
check sent '"agent-session:claude:abc:/w" t)'

# A refusal is one line on stderr, exit 1, nothing on stdout.
ea '"Refusing to kill 1-5: it has not sent done and its worktree has uncommitted changes"' --to 1-5
check test $? -eq 1
check test ! -s "$tmp/out"
check test "$(wc -l < "$tmp/err" | tr -d ' ')" -eq 1
check grep -q '^Refusing to kill 1-5' "$tmp/err"

ea '"No live terminal for 9-9"' --to 9-9; check test $? -eq 1

# --done sends the caller alone and prints the whole report.
ea '"killed 1-5 (a)
skipped 1-6 (b): worktree not clean
Done: killed 1, skipped 1"' --done
check test $? -eq 0
check sent '(rsr/agent-orchestration-kill-done "1-2")'
check grep -q '^killed 1-5' "$tmp/out"
check grep -q '^skipped 1-6.*not clean' "$tmp/out"
check grep -q '^Done: killed 1, skipped 1' "$tmp/out"

# Emacs's own failures are not a report.
ea '"No Emacs terminal registered for session id 1-2"' --done; check test $? -eq 1

# The arguments are checked before Emacs is asked.
ea '"x"'; check test $? -ne 0; check test ! -e "$tmp/call"
ea '"x"' --to 1-5 --done; check test $? -ne 0; check test ! -e "$tmp/call"
ea '"x"' --done --force; check test $? -ne 0; check test ! -e "$tmp/call"
ea '"x"' --to; check test $? -ne 0; check test ! -e "$tmp/call"

# Outside an agent terminal it fails loudly.
env -u EMACSCLIENT -u EMACS_AGENT_SESSION_ID PATH="$tmp/fake:/usr/bin:/bin" \
  sh "$bin" kill --done >/dev/null 2>"$tmp/err"
check test $? -ne 0
check grep -q 'EMACS_AGENT_SESSION_ID' "$tmp/err"

# The usage names it.
check grep -q 'emacs-agent kill --to ADDRESS' <(sh "$bin" help)
check grep -q 'emacs-agent kill --done' <(sh "$bin" help)

exit "$fail"
