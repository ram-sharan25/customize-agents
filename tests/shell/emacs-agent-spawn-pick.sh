#!/usr/bin/env bash
# emacs-agent spawn --strength: agent-pick's agent, model and effort reach
# Emacs; a named --type limits the pick, a named --model skips it, and a
# refusal spawns nothing.  A fake emacsclient records the call it was sent.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
bin="$(dirname "$(dirname "$here")")/emacs/agent-sessions/bin/emacs-agent"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fail=0
check() { if ! "$@"; then echo "FAIL: $*"; fail=1; fi; }

mkdir -p "$tmp/fake"
cat > "$tmp/fake/emacsclient" <<EOF
#!/bin/sh
[ "\$2" = t ] && exit 0
printf '%s\n' "\$2" > "$tmp/call"
echo '"Spawned 9-9"'
EOF
chmod +x "$tmp/fake/emacsclient"
cat > "$tmp/fake/codexbar" <<'SH'
#!/bin/sh
printf '%s\n' "$3" >> "$CALLS"
[ "${REFRESH_OK:-0}" = 1 ] || exit 42
printf '[{"provider":"%s","usage":{"updatedAt":"%s","primary":{"usedPercent":99},"secondary":{"usedPercent":10}}}]\n' "$3" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
SH
chmod +x "$tmp/fake/codexbar"
export CALLS="$tmp/calls"

fresh=$(date -u +%Y-%m-%dT%H:%M:%SZ)
export FRESH="$fresh"
cat > "$tmp/snap.json" <<JSON
{"entries": [
 {"provider": "claude", "updatedAt": "$fresh", "primary": {"usedPercent": 10}, "secondary": {"usedPercent": 10}},
 {"provider": "codex", "updatedAt": "$fresh", "primary": {"usedPercent": 10}, "secondary": {"usedPercent": 10}}]}
JSON
cat > "$tmp/models.json" <<'JSON'
{"effort_cost": {"high": 1},
 "models": [
  {"agent": "claude", "family": "anthropic", "quota": "claude", "model": "c5", "price": 9, "efforts": {"high": 5}},
  {"agent": "pi", "family": "openai", "quota": "codex", "model": "p5", "price": 8, "efforts": {"high": 5}}]}
JSON

ea() {
  rm -f "$tmp/call"
  env -u EMACSCLIENT PATH="$tmp/fake:/usr/bin:/bin" EMACS_AGENT_SESSION_ID=1-2 \
    AGENT_QUOTA_BLOCKS="$tmp/no-blocks.json" CODEXBAR_SNAPSHOT="$tmp/snap.json" AGENT_MODELS="$tmp/models.json" \
    sh "$bin" spawn --worktree "$tmp" --task T "$@" >/dev/null 2>"$tmp/err"
}
sent() { grep -qF -- "$1" "$tmp/call" 2>/dev/null; }

ea --strength 5; check test $? -eq 0
check sent '"1-2" "pi"'
check sent '"T" "" "p5" "high")'
check test ! -e "$CALLS"

# A stale codex reading is refreshed and its low quota changes the spawn.
perl -i -pe 's/("provider": "codex", "updatedAt": ")[^"]+/$1 . "2020-01-01T00:00:00Z"/e' "$tmp/snap.json"
REFRESH_OK=1 ea --strength 5; check test $? -eq 0
check sent '"c5" "high")'
check grep -qx codex "$CALLS"
ea --strength 5; rc=$?
check test "$rc" -eq 5
check test ! -e "$tmp/call"
check grep -q 'CodexBar CLI failed (exit 42)' "$tmp/err"
perl -i -pe 's/("provider": "codex", "updatedAt": ")[^"]+/$1 . $ENV{FRESH}/e' "$tmp/snap.json"

ea --strength 5 --type claude; check test $? -eq 0
check sent '"claude"'
check sent '"c5" "high")'

ea --strength 5 --avoid openai; check test $? -eq 0
check sent '"c5" "high")'

ea --strength 5 --type pi --model mine; check test $? -eq 0
check sent '"mine" "")'

ea --strength 5 --avoid openai,anthropic; rc=$?
check test "$rc" -eq 3
check test ! -e "$tmp/call"

ea --strength 5 --type claude --only pi; rc=$?
check test "$rc" -eq 3
check test ! -e "$tmp/call"

ea --only pi --type pi; check test $? -ne 0
check grep -q 'need --strength' "$tmp/err"
check test ! -e "$tmp/call"

# A bare value option at the end used to loop for ever.
perl -e 'alarm 5; exec @ARGV' env -u EMACSCLIENT PATH="$tmp/fake:/usr/bin:/bin" \
  EMACS_AGENT_SESSION_ID=1-2 sh "$bin" spawn --worktree "$tmp" --task T --strength \
  >/dev/null 2>"$tmp/err"; rc=$?
check test "$rc" -eq 1
check grep -q -- '--strength needs a value' "$tmp/err"

ea; check test $? -ne 0
check grep -q 'needs --type' "$tmp/err"

if (( fail == 0 )); then echo "ok   emacs-agent-spawn-pick.sh"; else echo "FAIL emacs-agent-spawn-pick.sh"; fi
exit $fail
