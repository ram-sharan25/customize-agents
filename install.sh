#!/usr/bin/env bash
# Link this repo's skills into every agent harness and shared instructions into Pi.  Idempotent: re-running
# fixes links that point elsewhere and leaves correct ones alone.  A real
# file or directory already at a target is never touched; it is reported so
# you can decide what to do with it.
#
# Also makes ~/.customize-agents/: `repo' (a link to this checkout,
# the one path every skill, instruction file and setting names) and `config'
# (your personal values, written with defaults only when absent), and seeds
# the plans directory with the workflow templates where they are missing.
set -euo pipefail

repo="$(cd "$(dirname "$0")" && pwd)"
conf_dir="$HOME/.customize-agents"

# Where each harness looks for skills.
harness_dirs=(
  "$HOME/.claude/skills"
  "$HOME/.agents/skills"
  "$HOME/.pi/agent/skills"
  "$HOME/.gemini/config/skills"
)

link() {
  local src="$1" dst="$2"
  if [[ -L "$dst" ]]; then
    [[ "$(readlink "$dst")" == "$src" ]] && return 0
    ln -sfn "$src" "$dst"
    echo "relinked  $dst"
  elif [[ -e "$dst" ]]; then
    echo "skipped   $dst (a real file or directory is there)"
  else
    ln -s "$src" "$dst"
    echo "linked    $dst"
  fi
}

mkdir -p "$conf_dir"
link "$repo" "$conf_dir/repo"

if [[ -e "$conf_dir/config" ]]; then
  echo "kept      $conf_dir/config"
else
  cat > "$conf_dir/config" <<'CONF'
# customize-agents: personal values.  install.sh wrote this once and never
# rewrites it; edit freely.  KEY=value, one per line; ~/ means your home.

# The planning workflow's workspace: one folder per task.
PLANS_DIR=~/agent-plans

# Your notes: carve-work writes under NOTES_DIR/Areas/, and the dashboard
# looks for pulled Linear issues in NOTES_DIR/output/linear.org.
NOTES_DIR=~/notes

# Only for tests/keel/: the keel source checkout.
# KEEL_SRC=~/src/keel
CONF
  echo "wrote     $conf_dir/config"
fi

# Seed the plans directory; never replace what is there.
plans="$("$repo/scripts/ca-config" PLANS_DIR)"
mkdir -p "$plans"
for item in AGENTS.md templates; do
  if [[ -e "$plans/$item" ]]; then
    echo "kept      $plans/$item"
  else
    cp -R "$repo/plans/$item" "$plans/$item"
    echo "copied    $plans/$item"
  fi
done

mkdir -p "$HOME/.pi/agent"
link "$repo/instructions/pi/AGENTS.md" "$HOME/.pi/agent/AGENTS.md"
link "$repo/instructions/shared/core.md" "$HOME/.pi/agent/APPEND_SYSTEM.md"

for skill in "$repo"/skills/*/; do
  skill="${skill%/}"
  for dir in "${harness_dirs[@]}"; do
    mkdir -p "$dir"
    link "$skill" "$dir/$(basename "$skill")"
  done
done
