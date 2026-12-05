#!/usr/bin/env bash
# agent-pick: the cheapest fitting option and its tie-breaks, the
# --avoid/--only/--agent/--trait filters, quota floors, and the refusals
# (exit 3 nothing fits, exit 5 no fresh reading, exit 2 bad input).  A small
# catalog and a fake CodexBar snapshot; nothing live.
source "$(dirname "$0")/../skills/lib.sh"
pick="$repo/emacs/agent-sessions/bin/agent-pick"
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
out="$tmp/out"; err="$tmp/err"
mkdir -p "$tmp/bin"
cat > "$tmp/bin/codexbar" <<'SH'
#!/bin/sh
printf '%s\n' "$3" >> "$CALLS"
[ "${REFRESH_SLOW:-0}" = 1 ] && sleep 5
[ -n "${REFRESH_SLEEP:-}" ] && sleep "$REFRESH_SLEEP"
[ "${REFRESH_OK:-0}" = 1 ] || exit 42
python3 - "$3" <<'PY'
import datetime as dt, json, os, sys
provider = sys.argv[1]
usage = {"updatedAt": dt.datetime.now(dt.timezone.utc).isoformat(),
         "primary": {"usedPercent": 99 if provider == "codex" else 10},
         "secondary": {"usedPercent": 10}}
if provider == "antigravity":  # what the real CLI sends: the week is only here
    del usage["secondary"]
    usage["extraRateWindows"] = [
        {"id": "antigravity-quota-summary-gemini-5h", "window": {"windowMinutes": 300, "usedPercent": 1}},
        {"id": "antigravity-quota-summary-gemini-weekly",
         "window": {"windowMinutes": 10080, "usedPercent": float(os.environ.get("AGY_WEEK_USED", 7))}}]
print(json.dumps([{"provider": provider, "usage": usage}]))
PY
SH
chmod +x "$tmp/bin/codexbar"
export PATH="$tmp/bin:$PATH" CALLS="$tmp/calls"
# The user's own block file must never reach a test; $blocks starts absent.
blocks="$tmp/blocks.json"; export AGENT_QUOTA_BLOCKS="$blocks"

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
# AGE_MINUTES may be negative (dated in the future).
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
# patch PYTHON: edit the snapshot `d' in place, `now' is a fresh time.
patch() {
  python3 - "$tmp/snap.json" "$1" <<'PY'
import datetime as dt, json, sys
p, code = sys.argv[1:]
d = json.load(open(p))
now = dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
by = {e["provider"]: e for e in d["entries"]}
exec(code)
json.dump(d, open(p, "w"))
PY
}
run() { CODEXBAR_SNAPSHOT="$tmp/snap.json" "$pick" --catalog "${catalog:-$tmp/catalog.json}" "$@" > "$out" 2> "$err"; }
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
said() { grep -qF -- "$1" "$err" || fail "$2: expected '$1' in: $(cat "$err")"; }

snapshot 10 10 90
rm -f "$CALLS"
picks "--agent claude --model cheap-c --effort low" "cheapest" --strength 1
picks "--agent pi --model terra --effort medium" "strength 3" --strength 3
picks "--agent agy --model gem-high --effort high" "strength 4" --strength 4
picks "--agent pi --model astra --effort high" "avoid" --strength 5 --avoid anthropic
picks "--agent agy --model gem-high --effort high" "only by agent" --strength 2 --only agy
picks "--agent claude --model big-c --effort medium" "trait" --strength 1 --trait coding
picks "--agent claude --model big-c --effort medium" "named agent" --strength 3 --agent claude
run --strength 3
said "agent-pick: pi terra medium: strength 3 (needed 3), cost 3.75, codex 90% session / 95% week left" "reason line"
[ ! -e "$CALLS" ] || fail "fresh readings must not invoke CLI"

# Only the stale provider is fetched, and its new number changes the pick.
snapshot 10 10 90
patch 'by["codex"]["updatedAt"] = "2020-01-01T00:00:00Z"'
REFRESH_OK=1 picks "--agent agy --model gem-high --effort high" "refresh changes pick" --strength 3
[ "$(cat "$CALLS")" = codex ] || fail "refresh called wrong providers"
snapshot 10 10 90 30
refuses 5 "refresh failure" --strength 1 --only pi
said "CodexBar CLI failed (exit 42)" "refresh failure reason"
# A CLI that outlives the budget is cut off and the pick refuses.
REFRESH_SLOW=1 REFRESH_OK=1 AGENT_PICK_REFRESH_TIMEOUT=1 refuses 5 "refresh timeout" --strength 1 --only pi
said "CodexBar refresh timed out" "refresh timeout reason"
# CodexBar not installed at all: same refusal, saying so.
PATH="/usr/bin:/bin" refuses 5 "no CLI" --strength 1 --only pi
said "CodexBar CLI not found on PATH" "no CLI reason"
snapshot 10 10 90

# Quota blocks: a refusal CodexBar cannot see (agy's per-user limit) is recorded
# with --block, and the family counts as having nothing left until it resets.
snapshot 10 10 90
blocked_until() { python3 -I - "$blocks" "$1" <<'PY'
import datetime as dt, json, sys
d = json.load(open(sys.argv[1]))
t = dt.datetime.fromisoformat(d[sys.argv[2]].replace("Z", "+00:00"))
print(round((t - dt.datetime.now(dt.timezone.utc)).total_seconds()))
PY
}
rm -f "$blocks"
"$pick" --catalog "$tmp/catalog.json" --block agy --for 2h19m20s > "$out" 2> "$err" \
  || fail "--block --for: exit $?: $(cat "$err")"
[ ! -s "$out" ] || fail "--block printed on stdout: $(cat "$out")"
said "agy blocked until" "block confirmation"
left=$(blocked_until agy); [ "$left" -ge 8355 ] && [ "$left" -le 8365 ] || fail "block lasts $left s, want 8360"
picks "--agent claude --model big-c --effort medium" "blocked agy is passed over" --strength 4
refuses 3 "only a blocked family" --strength 2 --only agy
said "agy blocked until" "blocked reason"
said "quota refusal recorded" "blocked reason says why"
run --strength 4 --explain
said "gem-high" "explain lists the blocked option"
# Blocked options are not read: no CLI call and no reading needed for agy.
patch 'by["antigravity"]["primary"] = "x"'
rm -f "$CALLS"
picks "--agent claude --model big-c --effort medium" "blocked family needs no reading" --strength 4
[ ! -e "$CALLS" ] || fail "a blocked family must not be refreshed"
snapshot 10 10 90
# A block matches the agent, the family or the quota provider.
for name in google antigravity; do
  rm -f "$blocks"
  "$pick" --catalog "$tmp/catalog.json" --block $name --until 2999-01-01T00:00:00Z 2> "$err" \
    || fail "--block $name: $(cat "$err")"
  picks "--agent claude --model big-c --effort medium" "block by $name" --strength 4
done
[ "$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["antigravity"])' "$blocks")" = 2999-01-01T00:00:00Z ] \
  || fail "--until not stored in UTC form"
# --until with an offset is stored as UTC; a second block replaces the first
# and keeps the others.
"$pick" --catalog "$tmp/catalog.json" --block pi --until 2999-01-01T02:00:00+02:00 2> "$err" || fail "offset: $(cat "$err")"
"$pick" --catalog "$tmp/catalog.json" --block antigravity --for 1h 2> "$err" || fail "replace: $(cat "$err")"
left=$(blocked_until antigravity); [ "$left" -le 3605 ] || fail "block was not replaced: $left"
[ "$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["pi"])' "$blocks")" = 2999-01-01T00:00:00Z ] \
  || fail "offset time or other block lost"
# Durations may be spaced or mixed case, as pasted from a refusal message.
rm -f "$blocks"
"$pick" --catalog "$tmp/catalog.json" --block agy --for "2h 19m 20S" 2> "$err" || fail "spaced duration: $(cat "$err")"
left=$(blocked_until agy); [ "$left" -ge 8355 ] && [ "$left" -le 8365 ] || fail "spaced duration lasts $left s"
# A block that has expired is ignored, and is dropped on the next write.
printf '{"agy": "2020-01-01T00:00:00Z"}\n' > "$blocks"
picks "--agent agy --model gem-high --effort high" "expired block" --strength 4
"$pick" --catalog "$tmp/catalog.json" --block pi --for 1h 2> "$err" || fail "write after expiry: $(cat "$err")"
grep -q agy "$blocks" && fail "expired block kept: $(cat "$blocks")"
# --unblock clears one family and says nothing when it was not blocked.
"$pick" --catalog "$tmp/catalog.json" --unblock pi 2> "$err" || fail "--unblock: $(cat "$err")"
grep -q '"pi"' "$blocks" && fail "--unblock left it: $(cat "$blocks")"
said "pi unblocked" "unblock confirmation"
"$pick" --catalog "$tmp/catalog.json" --unblock pi 2> "$err" || fail "--unblock twice: $(cat "$err")"
said "pi is not blocked" "unblock of a free family"
# Mistakes are refused, and nothing is written.
rm -f "$blocks"
blockbad() { # blockbad LABEL ARGS...
  local label=$1; shift
  "$pick" --catalog "$tmp/catalog.json" "$@" > "$out" 2> "$err"
  [ $? -eq 2 ] || fail "$label: expected exit 2: $(cat "$err")"
  [ ! -e "$blocks" ] || fail "$label wrote a block file"
}
blockbad "unknown family" --block mistral --for 1h
blockbad "no end" --block agy
blockbad "both ends" --block agy --for 1h --until 2999-01-01T00:00:00Z
blockbad "bad duration" --block agy --for soon
blockbad "zero duration" --block agy --for 0s
blockbad "huge duration" --block agy --for 999999999999d
blockbad "huge 'until' year" --block agy --until 9999-12-31T23:59:59-23:00
blockbad "bad time" --block agy --until tomorrow
blockbad "past time" --block agy --until 2020-01-01T00:00:00Z
blockbad "--for alone" --for 1h
cat > "$tmp/many.json" <<'JSON'
{ "effort_cost": { "high": 1 },
  "models": [
JSON
for i in 1 2 3 4 5 6 7 8; do
  sep=,; [ $i = 8 ] && sep=
  printf '    { "agent": "fam%s", "family": "f%s", "quota": "q%s", "model": "m", "price": 1, "efforts": { "high": 3 } }%s\n' $i $i $i "$sep" >> "$tmp/many.json"
done
printf '  ] }\n' >> "$tmp/many.json"
# Names that mean the same thing are one block: --unblock agy undoes --block
# antigravity, and the reason quotes the block that lasts longest.
rm -f "$blocks"
"$pick" --catalog "$tmp/catalog.json" --block antigravity --for 1h 2> "$err" || fail "alias block: $(cat "$err")"
"$pick" --catalog "$tmp/catalog.json" --unblock agy 2> "$err" || fail "alias unblock: $(cat "$err")"
said "agy unblocked" "alias unblock says what it did"
grep -q antigravity "$blocks" && fail "alias unblock left the block: $(cat "$blocks")"
printf '{"agy": "2999-01-01T01:00:00Z", "antigravity": "2999-01-01T03:00:00Z", "google": "2999-01-01T02:00:00Z"}\n' > "$blocks"
refuses 3 "several blocks on one family" --strength 2 --only agy
said "blocked until 2999-01-01T03:00:00Z" "longest block quoted"
"$pick" --catalog "$tmp/catalog.json" --unblock agy 2> "$err" || fail "unblock all aliases: $(cat "$err")"
[ "$(python3 -I -c 'import json,sys; print(len(json.load(open(sys.argv[1]))))' "$blocks")" = 0 ] \
  || fail "aliases left behind: $(cat "$blocks")"
# A block on a wider name (a family with two agents) is not undone by naming one agent.
cat > "$tmp/wide.json" <<'JSON'
{ "effort_cost": { "high": 1 },
  "models": [
    { "agent": "agy", "family": "google", "quota": "antigravity", "model": "a", "price": 1, "efforts": { "high": 3 } },
    { "agent": "gcli", "family": "google", "quota": "gemini", "model": "b", "price": 1, "efforts": { "high": 3 } } ] }
JSON
printf '{"google": "2999-01-01T00:00:00Z"}\n' > "$blocks"
"$pick" --catalog "$tmp/wide.json" --unblock agy 2> "$err"; [ $? -eq 1 ] || fail "narrow unblock of a wide block: exit $?"
said "still blocked via google until 2999-01-01T00:00:00Z" "wide block named"
grep -q google "$blocks" || fail "wide block was dropped"
printf '{"agy": "2999-01-01T00:00:00Z", "gcli": "2999-01-01T00:00:00Z", "unrelated": "2999-01-01T00:00:00Z"}\n' > "$blocks"
"$pick" --catalog "$tmp/wide.json" --unblock google 2> "$err" || fail "wide unblock: $(cat "$err")"
[ "$(python3 -I -c 'import json,sys; print(sorted(json.load(open(sys.argv[1]))))' "$blocks")" = "['unrelated']" ] \
  || fail "wide unblock kept: $(cat "$blocks")"
rm -f "$blocks"
# Concurrent --block calls for different families all land: the read-modify-write
# is serialised, and no temporary file is left behind.
rm -f "$blocks"
for i in 1 2 3 4 5 6 7 8; do
  "$pick" --catalog "$tmp/many.json" --block "fam$i" --for 1h 2> /dev/null &
done
wait
n=$(python3 -I -c 'import json,sys; print(len(json.load(open(sys.argv[1]))))' "$blocks")
[ "$n" = 8 ] || fail "concurrent blocks: $n of 8 kept: $(cat "$blocks")"
[ "$(ls "$tmp" | grep -c 'blocks.json.*tmp')" = 0 ] || fail "temporary block file left behind"
# A damaged block file is an error, never silently no blocks.
printf 'not json' > "$blocks"
refuses 2 "damaged block file" --strength 1
printf '{"agy": "whenever"}' > "$blocks"
refuses 2 "damaged block entry" --strength 1
rm -f "$blocks"
# A link to nothing is a configured file that cannot be read, not "no blocks";
# --block must not replace it either.
ln -s "$tmp/nowhere.json" "$blocks"
refuses 2 "dangling block file" --strength 1
"$pick" --catalog "$tmp/catalog.json" --block agy --for 1h > "$out" 2> "$err"
[ $? -eq 2 ] || fail "--block over a dangling link: expected exit 2: $(cat "$err")"
[ -L "$blocks" ] || fail "--block replaced the dangling link"
rm -f "$blocks"
# The default place is ~/.customize-agents/quota-blocks.json.
home2="$tmp/home2"; mkdir -p "$home2"
env -u AGENT_QUOTA_BLOCKS HOME="$home2" "$pick" --catalog "$tmp/catalog.json" --block agy --for 1h 2> "$err" \
  || fail "default location: $(cat "$err")"
[ -s "$home2/.customize-agents/quota-blocks.json" ] || fail "block not written under HOME"

# The week window of antigravity is only in extraRateWindows, in the snapshot
# and in what the CLI returns; 10080 minutes is the week, 300 the session.
snapshot 10 10 90
patch 'e = by["antigravity"]; del e["usageRows"]; e["extraRateWindows"] = [{"id": "x", "window": {"windowMinutes": 300, "usedPercent": 1}}, {"id": "y", "window": {"windowMinutes": 10080, "usedPercent": 97}}]'
refuses 3 "week in extraRateWindows" --strength 2 --only agy
said "antigravity week 3% left (min 10)" "extraRateWindows week read"
patch 'by["antigravity"]["extraRateWindows"][1]["window"]["usedPercent"] = 20'
picks "--agent agy --model gem-high --effort high" "extraRateWindows week with room" --strength 2 --only agy
snapshot 10 10 90 30
rm -f "$CALLS"
REFRESH_OK=1 AGY_WEEK_USED=95 refuses 3 "CLI week in extraRateWindows" --strength 2 --only agy
said "antigravity week 5% left (min 10)" "CLI extraRateWindows week read"
REFRESH_OK=1 AGY_WEEK_USED=7 picks "--agent agy --model gem-high --effort high" "CLI week with room" --strength 2 --only agy
# With no snapshot at all, every provider that could win is asked of the CLI.
rm -f "$CALLS" "$tmp/snap.json"
REFRESH_OK=1 picks "--agent claude --model cheap-c --effort low" "no snapshot, refresh works" --strength 1
[ "$(sort "$CALLS" | tr '\n' ' ')" = "antigravity claude codex " ] || fail "no snapshot asked: $(cat "$CALLS")"
# The 30 s budget is shared: with 3 s and 2 s per call, the second provider
# gets only the 1 s left and times out; the first call's success does not reset it.
rm -f "$CALLS"
REFRESH_OK=1 REFRESH_SLEEP=2 AGENT_PICK_REFRESH_TIMEOUT=3 refuses 5 "shared budget" --strength 1
said "CodexBar refresh timed out" "shared budget reason"
[ "$(wc -l < "$CALLS" | tr -d ' ')" = 2 ] || fail "budget: expected exactly 2 calls: $(cat "$CALLS")"
snapshot 10 10 90
# --until with no time zone is the caller's local time.
rm -f "$blocks"
naive=$(python3 -I -c 'import datetime as dt; print((dt.datetime.now() + dt.timedelta(hours=2)).strftime("%Y-%m-%dT%H:%M:%S"))')
"$pick" --catalog "$tmp/catalog.json" --block agy --until "$naive" 2> "$err" || fail "naive --until: $(cat "$err")"
left=$(blocked_until agy); [ "$left" -ge 7190 ] && [ "$left" -le 7205 ] || fail "naive time kept as $left s from now, want 7200"
rm -f "$blocks"
# Mixed commands and options that do not belong are refused.
blockbad "block and unblock" --block agy --unblock agy --for 1h
blockbad "unblock with a time" --unblock agy --for 1h
blockbad "block with strength" --block agy --for 1h --strength 3
blockbad "block with explain" --block agy --for 1h --explain
blockbad "block with avoid" --block agy --for 1h --avoid claude
refuses 2 "--for without --block" --strength 1 --for 1h

# Ties: equal cost goes to the stronger option, then to catalog order.
cat > "$tmp/ties.json" <<'JSON'
{ "effort_cost": { "high": 1 },
  "models": [
    { "agent": "pi", "family": "openai", "quota": "codex", "model": "first", "price": 1, "efforts": { "high": 2 } },
    { "agent": "pi", "family": "openai", "quota": "codex", "model": "second", "price": 1, "efforts": { "high": 3 } },
    { "agent": "pi", "family": "openai", "quota": "codex", "model": "third", "price": 1, "efforts": { "high": 3 } } ] }
JSON
catalog=$tmp/ties.json picks "--agent pi --model second --effort high" "tie: stronger wins" --strength 2
catalog=$tmp/ties.json picks "--agent pi --model second --effort high" "tie: catalog order" --strength 3

# Quota floors: a family under min_left_percent is passed over, never picked.
snapshot 95 10 90
picks "--agent pi --model astra --effort high" "claude session low" --strength 5
snapshot 10 10 5
picks "--agent claude --model big-c --effort medium" "agy week low (usageRows)" --strength 4 --avoid openai

# Nothing fits: exit 3 with the reasons.
snapshot 10 95 90
refuses 3 "nothing fits" --strength 5 --only pi
said "codex session 5% left (min 10)" "nothing-fits reason"
refuses 3 "no family left" --strength 1 --avoid claude --only claude
refuses 3 "named agent ruled out by --only" --strength 3 --agent claude --only pi
refuses 3 "named agent avoided" --strength 3 --agent claude --avoid anthropic
refuses 3 "trait nobody has at strength" --strength 5 --trait low-hallucination
# An impossible request is 3 even with no reading at all: quota is not the issue.
patch 'd["entries"] = [by["claude"], by["codex"]]'
refuses 3 "impossible for the only family" --strength 5 --only agy

# No usable reading for a family that could win: exit 5.
snapshot 10 10 90 30
refuses 5 "stale reading" --strength 1
said "reading is 30 min old" "stale reason"
snapshot 10 10 90 -1440
refuses 5 "dated a day ahead" --strength 1 --only claude
said "dated 1440 min in the future" "future reason"
snapshot 10 10 90
patch 'del by["codex"]["secondary"]'
refuses 5 "no week window" --strength 5 --only pi
said "reading has no week window" "week reason"
snapshot 10 10 90
patch 'by["claude"]["updatedAt"] = "2026-12-04T10:00:00"'
refuses 5 "no time zone" --strength 1 --only claude
rm "$tmp/snap.json"
refuses 5 "no snapshot" --strength 1

# A reading that does not matter never blocks a pick, however broken.
snapshot 10 10 90 30
patch 'by["codex"]["updatedAt"] = now'
picks "--agent pi --model terra --effort medium" "stale but excluded" --strength 3 --only pi
snapshot 10 10 90
patch 'by["claude"]["updatedAt"] = None; by["antigravity"]["primary"] = "x"'
picks "--agent pi --model astra --effort high" "malformed but excluded" --strength 5 --only pi
snapshot 10 10 90
patch 'd["entries"] = [by["claude"], by["codex"]]'
picks "--agent claude --model big-c --effort xhigh" "missing provider too weak to matter" --strength 5 --avoid openai

# A bad refresh budget is a bad argument, not a traceback.
for v in soon 0 -5 nan inf; do
  AGENT_PICK_REFRESH_TIMEOUT=$v refuses 2 "refresh timeout $v" --strength 1
  said "AGENT_PICK_REFRESH_TIMEOUT" "refresh timeout $v named"
done
# Bad arguments and catalogs: exit 2.
snapshot 10 10 90
refuses 2 "no strength" --only pi
refuses 2 "empty strength" --strength ''
refuses 2 "strength range" --strength 6
refuses 2 "unknown trait" --strength 1 --trait fast
refuses 2 "unknown family" --strength 1 --avoid mistral
refuses 2 "empty --only" --strength 2 --only ','
refuses 2 "agent not in catalog" --strength 2 --agent codex
bad_catalog() { # bad_catalog LABEL PYTHON
  python3 - "$tmp/catalog.json" "$2" > "$tmp/bad.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1])); m = d["models"]
exec(sys.argv[2])
print(json.dumps(d))
PY
  catalog=$tmp/bad.json refuses 2 "$1" --strength 1
}
bad_catalog "model without family" 'del m[0]["family"]'
bad_catalog "model name with a space" 'm[2]["model"] = "Model A"'
bad_catalog "effort with no cost" 'm[0]["efforts"] = {"custom": 1}'
bad_catalog "strength out of range" 'm[0]["efforts"] = {"low": 9}'
bad_catalog "no models list" 'd["models"] = None'

# The personal catalog: a link to nothing is an error, not the example.
home="$tmp/home"; mkdir -p "$home/.customize-agents"
ln -s "$tmp/nowhere.json" "$home/.customize-agents/agent-models.json"
HOME="$home" CODEXBAR_SNAPSHOT="$tmp/snap.json" "$pick" --strength 1 > "$out" 2> "$err"
[ $? -eq 2 ] || fail "dangling personal catalog: expected exit 2: $(cat "$err")"

# The shipped example catalog parses and gives a pick.
catalog=$repo/emacs/agent-sessions/agent-models.example.json run --strength 5 --avoid claude \
  || fail "example catalog: $(cat "$err")"
[ "$(cat "$out")" = "--agent pi --model openai-codex/gpt-6.2-astra --effort high" ] \
  || fail "example catalog printed: $(cat "$out")"

finish
