#!/usr/bin/env bash
# core.md keeps only a pointer to the workflow; its other sections are untouched.
source "$(dirname "$0")/lib.sh"
f="$repo/instructions/shared/core.md"

forbid_text "$f" "Implementation preflight"
forbid_text "$f" "fresh user-started session"
forbid_text "$f" "Plan-backed implementation"
forbid_text "$f" "Requirements-only implementation"

require_heading "$f" "## Planning workflow"
require_regex "$f" "opt-in"
order=$(grep -oE '`(clarify-requirements|review-requirements|plan-implementation|review-plan|implement-plan|review-implementation)`' "$f" \
  | tr -d '`' | awk '!seen[$0]++' | paste -sd, -)
[[ "$order" == "clarify-requirements,review-requirements,plan-implementation,review-plan,implement-plan,review-implementation" ]] \
  || fail "$f: stage skills not listed in order: $order"
require_regex "$f" "rules live (only )?in (its|the) (stage )?skill"
require_text "$f" "issue-workflow"
require_regex "$f" "fresh session"
require_text "$f" "PLANS_DIR"
require_text "$f" "~/.customize-agents/config"
require_text "$f" "workflow-conventions.md"

# Answer depth: the dial, its default, and what it does not size.
require_heading "$f" "## Answer depth"
for m in '`~~1` or none' '`~~2`' '`~~3`' '`~~a`' '`~~raw`'; do require_text "$f" "$m"; done
require_regex "$f" "A marker always wins"
require_regex "$f" "sizes explanation, never the work"
require_regex "$f" "Never announce the depth"

# Explaining code: only a pointer; the rule and its model reply live in the skill.
require_heading "$f" "## Explaining code"
require_text "$f" "skills/explain-code/SKILL.md"
require_regex "$f" "depth 1 for this kind of answer"
forbid_text "$f" "<example>"
s="$repo/skills/explain-code/SKILL.md"
parts=$(grep -oE '^[0-9]\. \*\*What [a-z ]+\.?\*\*' "$s" | paste -sd, -)
[[ "$parts" == "1. **What the code does.**,2. **What the problem is**,3. **What the fix does.**" ]] \
  || fail "$s: parts missing or out of order: $parts"
require_text "$s" "<example>"
require_text "$s" "Which part is still unclear"

# The other sections, word for word as at the baseline.
section() { awk -v h="$1" '$0 == h {on=1; print; next} on && /^## / {exit} on {print}'; }
for h in "## Never commit unless explicitly asked" "## Installation location" \
         "## Question to User" "## Verification"; do
  before=$(git -C "$repo" show 71ac60c:instructions/shared/core.md | section "$h")
  now=$(section "$h" < "$f")
  [[ -n "$before" && "$before" == "$now" ]] || fail "$f: section changed or missing: $h"
done
finish
