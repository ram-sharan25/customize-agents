#!/usr/bin/env bash
# agent-pick: the cheapest fitting option, the --avoid/--only/--trait filters,
# quota floors, and the refusals (exit 3 nothing fits, exit 4 no fresh
# reading).  A small catalog and a fake CodexBar snapshot; nothing live.
source "$(dirname "$0")/../skills/lib.sh"
pick="$repo/emacs/agent-sessions/bin/agent-pick"
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
out="$tmp/out"; err="$tmp/err"

cat > "$tmp/catalog.json" <<'JSON'
{ "max_age_minutes": 15,
  "min_left_percent": { "session": 10, "week": 10 },
  "effort_cost": { "low": 0.5, "medium": 0.75, "high": 1, "xhigh": 1.5 },
  "models": [
    { "agent": "claude", "family": "anthropic", "quota": "claude", "model": "cheap-c",
      "price": 1, "efforts": { "low": 1 }, "traits": [] },
    { "agent": "claude", "family": "anthropic", "quota": "claude", "model": "big-c",
      "price": 20, "efforts": { "medium": 4, "xhigh": 5 }, "traits": ["coding"] },
    { "agent": "pi", "family": "openai", "quota": "codex", "model": "terra",
      "price": 5, "efforts": { "medium": 3 }, "traits": ["low-hallucination"] },
    { "agent": "pi", "family": "openai", "quota": "codex", "model": "astra",
      "price": 40, "efforts": { "high": 5 }, "traits": ["coding"] },
    { "agent": "agy", "family": "google", "quota": "antigravity", "model": "gem-high",
      "price": 10, "efforts": { "high": 4 }, "traits": [] } ] }
JSON

# snapshot CLAUDE_SESSION_USED CODEX_SESSION_USED AGY_WEEK_LEFT [AGE_MINUTES]
snapshot() {
  python3 - "$@" > "$tmp/snap.json" <<'PY'
import datetime as dt, json, sys
c, x, g = (float(v) for v in sys.argv[1:4])
age = float(sys.argv[4]) if len(sys.argv) > 4 else 0
t = (dt.datetime.now(dt.timezone.utc) - dt.timedelta(minutes=age)).strftime("%Y-%m-%dT%H:%M:%SZ")
print(json.dumps({"entries": [
  {"provider": "claude", "updatedAt": t, "primary": {"usedPercent": c}, "secondary": {"usedPercent": 5}},
  {"provider": "codex", "updatedAt": t, "primary": {"usedPercent": x}, "secondary": {"usedPercent": 5}},
  {"provider": "antigravity", "updatedAt": t, "primary": {"usedPercent": 5},
   "usageRows": [{"id": "antigravity-quota-summary-gemini-weekly", "percentLeft": g}]}]}))
PY
}
run() { CODEXBAR_SNAPSHOT="$tmp/snap.json" "$pick" --catalog "$tmp/catalog.json" "$@" > "$out" 2> "$err"; }
picks() { # picks EXPECTED_STDOUT LABEL ARGS...
  local want=$1 label=$2; shift 2
  run "$@" || fail "$label: exit $?: $(cat "$err")"
  [ "$(cat "$out")" = "$want" ] || fail "$label: got '$(cat "$out")', want '$want'"
}
refuses() { # refuses CODE LABEL ARGS...
  local code=$1 label=$2; shift 2
  run "$@"; local got=$?
  [ "$got" = "$code" ] || fail "$label: exit $got, want $code: $(cat "$err")"
  [ ! -s "$out" ] || fail "$label: printed a pick on refusal: $(cat "$out")"
}

snapshot 10 10 90
picks "--agent claude --model cheap-c --effort low" "cheapest" --strength 1
picks "--agent pi --model terra --effort medium" "strength 3" --strength 3
picks "--agent agy --model gem-high --effort high" "strength 4" --strength 4
picks "--agent pi --model astra --effort high" "avoid" --strength 5 --avoid anthropic
picks "--agent agy --model gem-high --effort high" "only by agent" --strength 2 --only agy
picks "--agent claude --model big-c --effort medium" "trait" --strength 1 --trait coding
run --strength 3; grep -q "^agent-pick: pi terra medium: strength 3 (needed 3), cost 3.75, codex 90% session / 95% week left$" "$err" \
  || fail "reason line: $(cat "$err")"

# Quota floors: a family under min_left_percent is passed over, never picked.
snapshot 95 10 90
picks "--agent pi --model astra --effort high" "claude session low" --strength 5
snapshot 10 10 5
picks "--agent claude --model big-c --effort medium" "agy week low (usageRows)" --strength 4 --avoid openai

# Refusals.
snapshot 10 95 90
refuses 3 "nothing fits" --strength 5 --only pi
grep -q "codex session 5% left (min 10)" "$err" || fail "nothing-fits reason: $(cat "$err")"
refuses 3 "no family left" --strength 1 --avoid claude --only claude
refuses 3 "trait nobody has at strength" --strength 5 --trait low-hallucination
snapshot 10 10 90 30
refuses 4 "stale reading" --strength 1
grep -q "reading is 30 min old" "$err" || fail "stale reason: $(cat "$err")"
# A stale reading for an excluded family does not block the pick.
python3 - "$tmp/snap.json" <<'PY'
import json, sys, datetime as dt
p = sys.argv[1]; d = json.load(open(p))
now = dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
for e in d["entries"]:
    if e["provider"] == "codex": e["updatedAt"] = now
json.dump(d, open(p, "w"))
PY
picks "--agent pi --model terra --effort medium" "stale but excluded" --strength 3 --only pi
rm "$tmp/snap.json"
refuses 4 "no snapshot" --strength 1

# Bad arguments.
snapshot 10 10 90
refuses 2 "no strength" --only pi
refuses 2 "strength range" --strength 6
refuses 2 "unknown trait" --strength 1 --trait fast
refuses 2 "unknown family" --strength 1 --avoid mistral

# The shipped example catalog parses and gives a pick.
CODEXBAR_SNAPSHOT="$tmp/snap.json" "$pick" --catalog "$repo/emacs/agent-sessions/agent-models.example.json" \
  --strength 5 --avoid claude > "$out" 2> "$err" || fail "example catalog: $(cat "$err")"
grep -q "^--agent " "$out" || fail "example catalog printed: $(cat "$out")"

finish
