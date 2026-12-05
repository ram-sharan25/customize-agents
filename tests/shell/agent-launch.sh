#!/usr/bin/env bash
# agent-launch --dry-run: the window command and environment it would use.
source "$(dirname "$0")/../skills/lib.sh"
launch="$repo/emacs/agent-sessions/bin/agent-launch"
tmp=$(cd "$(mktemp -d)" && pwd -P); trap 'rm -rf "$tmp"' EXIT
task="$tmp/plans/t"; mkdir -p "$task/artifacts/r"; printf 'brief text\n' > "$task/artifacts/r/brief.md"
out="$tmp/out"

# Hermetic: drop every agent marker the invoking agent (Claude, Pi, a dashboard
# terminal) left in the environment; a case that needs one sets it itself.
scrub=()
while IFS= read -r v; do scrub+=(-u "$v"); done < <(
  env | sed 's/=.*//' | grep -E '^(CLAUDE|PI_|EMACS_AGENT|EMACSCLIENT|AGENT_|EXPLORE|LAUNCH)')
run() { env "${scrub[@]}" "$@" > "$out" 2>&1; }
has() { grep -qF -- "$1" "$out" || fail "$2: expected '$1' in: $(cat "$out")"; }
lacks() { if grep -qF -- "$1" "$out"; then fail "$2: unexpected '$1' in: $(cat "$out")"; fi; }

# Top-level, Claude, no brief: the skill and task are the first prompt.
run "$launch" --dry-run --top --skill plan-implementation --task "$task" --cwd "$tmp" \
  || fail "top: exit $?"
has "mode:   top" top
has "command: claude -n 'plan-implementation' '/plan-implementation $task/'" top

# Pi uses its skill command form.
run "$launch" --dry-run --top --agent pi --skill review-plan --task "$task" --cwd "$tmp" \
  || fail "pi: exit $?"
has "command: pi -n 'review-plan' '/skill:review-plan $task/'" pi

# agy takes Claude's skill form through -i, which keeps the session open.
run "$launch" --dry-run --top --agent agy --skill review-plan --task "$task" --cwd "$tmp" \
  || fail "agy: exit $?"
has "command: agy -i '/review-plan $task/'" agy
run "$launch" --dry-run --top --agent agy --fork --skill review-plan --task "$task" --cwd "$tmp" \
  && fail "agy fork: expected a failure"
has "--fork is not supported for agy" "agy fork"

# --model reaches each agent's own --model flag, before the first prompt.
run "$launch" --dry-run --top --agent pi --model "ollama/qwen:7b" --skill review-plan --task "$task" --cwd "$tmp" \
  || fail "pi model: exit $?"
has "command: pi -n 'review-plan' --model 'ollama/qwen:7b' '/skill:review-plan $task/'" "pi model"
run "$launch" --dry-run --top --agent agy --model "gemini-x" --skill review-plan --task "$task" --cwd "$tmp" \
  || fail "agy model: exit $?"
has "command: agy --model 'gemini-x' -i '/review-plan $task/'" "agy model"
run "$launch" --dry-run --top --agent claude --skill review-plan --task "$task" --cwd "$tmp" \
  || fail "no model: exit $?"
lacks "--model" "no model"

# --effort is --thinking for pi and --effort for claude and agy.
run "$launch" --dry-run --top --agent pi --model m --effort high --skill review-plan --task "$task" --cwd "$tmp" \
  || fail "pi effort: exit $?"
has "command: pi -n 'review-plan' --model 'm' --thinking 'high' '/skill:review-plan $task/'" "pi effort"
run "$launch" --dry-run --top --agent claude --effort xhigh --skill review-plan --task "$task" --cwd "$tmp" \
  || fail "claude effort: exit $?"
has "command: claude -n 'review-plan' --effort 'xhigh' '/review-plan $task/'" "claude effort"
run "$launch" --dry-run --top --agent agy --model g --effort low --skill review-plan --task "$task" --cwd "$tmp" \
  || fail "agy effort: exit $?"
has "command: agy --model 'g' --effort 'low' -i '/review-plan $task/'" "agy effort"

# --strength asks agent-pick; a named --agent limits the pick, a named --model
# skips it, and a refusal opens nothing.
fresh=$(date -u +%Y-%m-%dT%H:%M:%SZ)
cat > "$tmp/snap.json" <<JSON
{"entries": [
 {"provider": "claude", "updatedAt": "$fresh", "primary": {"usedPercent": 10}, "secondary": {"usedPercent": 10}},
 {"provider": "codex", "updatedAt": "$fresh", "primary": {"usedPercent": 10}, "secondary": {"usedPercent": 10}},
 {"provider": "antigravity", "updatedAt": "$fresh", "primary": {"usedPercent": 10}, "secondary": {"usedPercent": 10}}]}
JSON
cat > "$tmp/models.json" <<'JSON'
{"effort_cost": {"high": 1},
 "models": [
  {"agent": "claude", "family": "anthropic", "quota": "claude", "model": "c5", "price": 9, "efforts": {"high": 5}},
  {"agent": "pi", "family": "openai", "quota": "codex", "model": "p5", "price": 8, "efforts": {"high": 5}}]}
JSON
picker() { run env AGENT_QUOTA_BLOCKS="$tmp/no-blocks.json" CODEXBAR_SNAPSHOT="$tmp/snap.json" AGENT_MODELS="$tmp/models.json" "$@"; }
picker "$launch" --dry-run --top --strength 5 --skill review-plan --task "$task" --cwd "$tmp" \
  || fail "strength: exit $?: $(cat "$out")"
has "command: pi -n 'review-plan' --model 'p5' --thinking 'high' '/skill:review-plan $task/'" "strength"
picker "$launch" --dry-run --top --strength 5 --agent claude --skill review-plan --task "$task" --cwd "$tmp" \
  || fail "strength agent: exit $?: $(cat "$out")"
has "command: claude -n 'review-plan' --model 'c5' --effort 'high' '/review-plan $task/'" "strength agent"
picker "$launch" --dry-run --top --strength 5 --avoid openai --skill review-plan --task "$task" --cwd "$tmp" \
  || fail "strength avoid: exit $?: $(cat "$out")"
has "--model 'c5'" "strength avoid"
picker "$launch" --dry-run --top --strength 5 --agent pi --model mine --skill review-plan --task "$task" --cwd "$tmp" \
  || fail "strength model: exit $?: $(cat "$out")"
has "--model 'mine'" "strength model"
picker "$launch" --dry-run --top --strength 5 --avoid openai,anthropic --skill review-plan --task "$task" --cwd "$tmp"
[ $? -eq 3 ] || fail "strength refusal: expected exit 3: $(cat "$out")"
lacks "command:" "strength refusal"
# A named agent the filters rule out is refused, not launched anyway.
picker "$launch" --dry-run --top --strength 5 --agent claude --only pi --skill review-plan --task "$task" --cwd "$tmp"
[ $? -eq 3 ] || fail "named agent vs --only: expected exit 3: $(cat "$out")"
lacks "command:" "named agent vs --only"
# No reading and a failed refresh is 5, distinct from launcher's 2 and 4.
mkdir -p "$tmp/fake-bin"
printf '#!/bin/sh\nexit 42\n' > "$tmp/fake-bin/codexbar"
chmod +x "$tmp/fake-bin/codexbar"
run env AGENT_QUOTA_BLOCKS="$tmp/no-blocks.json" PATH="$tmp/fake-bin:$PATH" CODEXBAR_SNAPSHOT="$tmp/none.json" AGENT_MODELS="$tmp/models.json" \
  "$launch" --dry-run --top --strength 5 --skill review-plan --task "$task" --cwd "$tmp"
[ $? -eq 5 ] || fail "no reading: expected exit 5: $(cat "$out")"
# Filters without --strength, an empty strength, a bare option: refused.
picker "$launch" --dry-run --top --only pi --skill review-plan --task "$task" --cwd "$tmp"
[ $? -eq 2 ] || fail "--only without --strength: expected exit 2: $(cat "$out")"
has "--avoid and --only need --strength" "--only without --strength"
picker "$launch" --dry-run --top --strength '' --skill review-plan --task "$task" --cwd "$tmp"
[ $? -eq 2 ] || fail "empty strength: expected exit 2: $(cat "$out")"
picker "$launch" --dry-run --top --skill review-plan --task "$task" --cwd "$tmp" --strength
[ $? -eq 2 ] || fail "bare --strength: expected exit 2: $(cat "$out")"
has "--strength needs a value" "bare --strength"

# Machine preference applies only when --agent is omitted, and reaches children.
run env AGENT_DEFAULT=pi "$launch" --dry-run --top --skill review-plan --task "$task" --cwd "$tmp" \
  || fail "configured Pi: exit $?"
has "command: pi -n 'review-plan'" "configured Pi"
has "env:    AGENT_DEFAULT=pi" "preference propagation"
run env AGENT_DEFAULT=pi "$launch" --dry-run --top --agent claude --skill review-plan --task "$task" --cwd "$tmp" \
  || fail "explicit Claude: exit $?"
has "command: claude -n 'review-plan'" "explicit override"
has "env:    AGENT_DEFAULT=pi" "override preserves preference"
run env AGENT_DEFAULT=claude "$launch" --dry-run --top --agent pi --skill review-plan --task "$task" --cwd "$tmp" \
  || fail "explicit Pi: exit $?"
has "command: pi -n 'review-plan'" "explicit Pi override"
run env AGENT_DEFAULT=invalid "$launch" --dry-run --top --skill review-plan --task "$task" --cwd "$tmp"
[[ $? -eq 2 ]] || fail "invalid default: expected exit 2"

# A brief is appended after the skill line.
run "$launch" --dry-run --top --skill review-plan --task "$task" --cwd "$tmp" \
  --brief "$task/artifacts/r/brief.md" || fail "brief: exit $?"
has "cat '$task/artifacts/r/brief.md'" brief

# Child: the parent's identity reaches the child; task folder and output dir too.
run env EMACS_AGENT_SESSION_ID=7-1 CLAUDE_PID=4242 \
  "$launch" --dry-run --child --skill review-plan --task "$task" --slug review-plan \
  --dir "$task/artifacts/r" --brief "$task/artifacts/r/brief.md" --cwd "$tmp" \
  || fail "child: exit $?"
has "mode:   child" child
has "parent: terminal 7-1" child
has "EXPLORE_PARENT_AGENT=claude" child
has "EXPLORE_DIR=$task/artifacts/r" child
has "LAUNCH_TASK=$task/" child
has "LAUNCH_SKILL=review-plan" child

# The same child opened from a Pi terminal: the parent's agent is Pi.
run env EMACS_AGENT_SESSION_ID=7-1 PI_CODING_AGENT=1 PI_SESSION_ID=x \
  "$launch" --dry-run --child --skill review-plan --task "$task" --slug review-plan \
  --dir "$task/artifacts/r" --brief "$task/artifacts/r/brief.md" --cwd "$tmp" \
  || fail "pi child: exit $?"
has "EXPLORE_PARENT_AGENT=pi" "pi child"
lacks "EXPLORE_PARENT_AGENT=claude" "pi child"

# Child with no known parent cannot open anything.
run "$launch" --dry-run --child --skill review-plan --task "$task" --slug x --dir "$task/artifacts/r" --cwd "$tmp"
[[ $? -eq 2 ]] || fail "child with no parent: expected exit 2"

# A task folder that does not exist is refused.
run "$launch" --dry-run --top --skill review-plan --task "$tmp/nope" --cwd "$tmp"
[[ $? -ne 0 ]] || fail "missing task folder: expected failure"

# Neither --skill nor --prompt-file.
run "$launch" --dry-run --top --cwd "$tmp"
[[ $? -eq 2 ]] || fail "no skill: expected exit 2"
finish
