#!/usr/bin/env bash
# core.md keeps only pointers to the workflow and to explain-code; five of its
# other sections are held word for word.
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

# The code-folder rule names the key that opens the folder, not the retired O menu.
require_heading "$f" "## Code folder in the Emacs dashboard"
require_text "$f" '`emacs-share folder code <that repository'"'"'s root>`'
require_text "$f" '`C-c s c`'
require_text "$f" '`rsr/agent-jump-find-codebase`'
forbid_text "$f" 'rsr/agent-jump-code'
forbid_text "$f" '`O c`'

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
require_regex "$s" "^name: explain-code$"
# The two other places that explain code hand over to the skill.
require_text "$repo/skills/understand/SKILL.md" "skills/explain-code/SKILL.md"
require_text "$repo/commands/claude/explain-pr.md" '`explain-code` skill'

# These sections, word for word as at the baseline commit.
section() { awk -v h="$1" '$0 == h {on=1; print; next} on && /^## / {exit} on {print}'; }
for h in "## Never commit unless explicitly asked" "## Answer depth" "## Installation location" \
         "## Question to User" "## Verification"; do
  before=$(git -C "$repo" show a857e3a:instructions/shared/core.md | section "$h")
  now=$(section "$h" < "$f")
  [[ -n "$before" && "$before" == "$now" ]] || fail "$f: section changed or missing: $h"
done
finish
