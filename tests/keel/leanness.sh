#!/usr/bin/env bash
# AC29: leanness reported (Q1).  Prints three numbers, a reported measure and
# not a gate: the Emacs Lisp the keel backend adds, the tmux backend's 953 lines
# at the baseline, and the lines removing tmux deletes (needs the dry-run branch
# keel-removal; "not made" without it).  The asserts are the "no proxy buffers,
# no view sessions, no PATH workaround, no resurrect hooks" half of Q1.
# Starts nothing and touches no Emacs, no tmux and no owner: it reads files and git.
set -uo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
repo=$(cd "$here/../.." && pwd)
cd "$repo" || exit 2
dir=emacs/agent-sessions
baseline=ae92995          # the adapter's baseline in customize-agents
tmux_lines=953            # lines of agent-sessions-tmux.el at the baseline

keel_files=("$dir/agent-sessions-keel.el" "$dir/agent-sessions-keel-layout.el"
            "$dir/agent-sessions-keel-move.el" "$dir/agent-sessions-spool.el")

fail() { echo "AC29: FAIL $*"; exit 1; }

lines() { git show "$1:$2" 2>/dev/null | wc -l | tr -d ' '; }
own=$(cat "${keel_files[@]}" | wc -l | tr -d ' ')
added=$(git diff "$baseline"..HEAD --numstat -- "$dir/agent-sessions.el" | awk '{s+=$1} END{print s+0}')
# Re-indenting an existing body counts every one of its lines as added.
added_w=$(git diff -w "$baseline"..HEAD --numstat -- "$dir/agent-sessions.el" | awk '{s+=$1} END{print s+0}')
total=$((own + added))

echo "keel backend, Emacs Lisp lines: $total ($own in the four keel files + $added added to agent-sessions.el)"
echo "  ignoring re-indentation:      $((own + added_w)) ($added_w added to agent-sessions.el by git diff -w)"
echo "tmux backend at the baseline:   $tmux_lines (agent-sessions-tmux.el)"
if git rev-parse --verify -q keel-removal >/dev/null; then
  deleted=$(git diff HEAD..keel-removal --numstat -- "$dir" "$dir/bin" |
            awk '{d+=$2; a+=$1} END{print d-a}')
  echo "removing tmux deletes, net:     $deleted (lines deleted minus added, $dir and its bin)"
  # End to end: the terminal layer before (tmux) and after the removal (keel).
  before=$((tmux_lines + $(lines "$baseline" "$dir/agent-sessions.el")))
  after=0
  for f in agent-sessions-keel.el agent-sessions-keel-layout.el agent-sessions-spool.el agent-sessions.el; do
    after=$((after + $(lines keel-removal "$dir/$f")))
  done
  echo "end to end:                     $after after the removal (keel, layout and spool files + agent-sessions.el on keel-removal)"
  echo "                                $before at the baseline (agent-sessions-tmux.el + agent-sessions.el): $((after - before)) more"
else
  echo "removing tmux deletes, net:     not made (branch keel-removal does not exist)"
fi

# Q1's second half, over the keel files and the lines the adapter added elsewhere.
added_text=$(git diff "$baseline"..HEAD -- "$dir/agent-sessions.el" | grep '^+' | grep -v '^+++')
check() {  # NAME PATTERN
  local hits
  hits=$(grep -nE "$2" "${keel_files[@]}" 2>/dev/null
         printf '%s\n' "$added_text" | grep -E "$2" | sed 's/^/agent-sessions.el(added): /')
  [ -z "$hits" ] || fail "$1: $hits"
}
check "proxy buffer"   'rsr/agent-tmux-make-proxy'
check "view session"   '~view-'
check "PATH workaround" '"env"|\(concat "PATH=|"PATH='
check "resurrect"      'resurrect'

echo "AC29: counted"
