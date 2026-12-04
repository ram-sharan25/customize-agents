#!/usr/bin/env bash
# The hook forwarders spool their payload when emacsclient fails, and leave
# the spool alone when it succeeds.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
hooks="$(dirname "$(dirname "$here")")/emacs/agent-sessions"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fail=0
check() { if ! "$@"; then echo "FAIL: $*"; fail=1; fi; }

mkdir -p "$tmp/bad" "$tmp/good"
printf '#!/bin/sh\nexit 1\n' > "$tmp/bad/emacsclient"
printf '#!/bin/sh\nexit 0\n' > "$tmp/good/emacsclient"
chmod +x "$tmp/bad/emacsclient" "$tmp/good/emacsclient"

# run NAME DIR [ARG]: feed the Stop payload to a hook with a fake emacsclient.
run() {
  local name=$1 fake=$2; shift 2
  printf '%s' '{"hook_event_name":"Stop","session_id":"s"}' \
    | env -u EMACSCLIENT PATH="$fake:/usr/bin:/bin" TMPDIR="$tmp" \
        EMACS_AGENT_SESSION_ID=1-2 EMACS_AGENT_SPOOL="$tmp/spool" \
        sh "$hooks/agent-sessions-$name-hook.sh" "$@" >/dev/null
}

spooled() { find "$tmp/spool/hooks" -name "$1" -type f 2>/dev/null; }

for agent in claude codex agy; do
  rm -rf "$tmp/spool"
  arg=(); [[ $agent == agy ]] && arg=(Stop)
  run "$agent" "$tmp/bad" "${arg[@]}"
  files=$(spooled "1-2.$agent.*")
  check test "$(printf '%s' "$files" | grep -c .)" -eq 1
  check grep -q '"hook_event_name":"Stop"' $files
  check grep -q '"session_id":"s"' $files
  check test "$(find "$tmp/spool/hooks" -type f | wc -l)" -eq 1
  check test -z "$(find "$tmp/spool/tmp" -type f 2>/dev/null)"

  rm -rf "$tmp/spool"
  run "$agent" "$tmp/good" "${arg[@]}"
  check test ! -e "$tmp/spool/hooks"
done

for needle in EMACS_AGENT_SPOOL renameSync; do
  check grep -q "$needle" "$hooks/agent-sessions-pi-hook.ts"
done

if (( fail )); then echo "hook-spool: FAIL"; exit 1; fi
echo "hook-spool: ok"
