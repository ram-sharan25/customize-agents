#!/usr/bin/env bash
# Link this repo's skills into each installed agent.  Idempotent: re-running
# fixes skill links that point elsewhere and leaves correct ones alone.  A real
# file or directory already at a target is never touched; it is reported so
# you can decide what to do with it.
#
#   install.sh [--with-instructions]
#
# Also makes ~/.customize-agents/: `repo' (a link to this checkout,
# the one path every skill, instruction file and setting names) and `config'
# (your personal values, written with defaults only when absent), and seeds
# the plans directory with the workflow templates where they are missing.
#
# --with-instructions also links the owner's instruction files (their
# personal working rules, instructions/) into Claude, Pi, Codex and agy.  Without it they
# are left alone: an existing file or link there is always kept.
#
# It never writes through a link that leads out of $HOME: a link anywhere on
# the way to what it would create makes it stop before changing anything.
# The plans directory is the exception, since PLANS_DIR may name any place.
set -euo pipefail

usage() { sed -n '7p' "$0" | sed -e 's/^# \{0,1\}//'; }
die() { echo "install.sh: $1" >&2; exit 1; }

with_instructions=0
for arg in "$@"; do
  case "$arg" in
    --with-instructions) with_instructions=1 ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; die "unknown option: $arg" ;;
  esac
done

repo="$(cd "$(dirname "$0")" && pwd)"
[[ -d "$HOME" ]] || die "HOME is not a directory: $HOME"
home_phys="$(cd "$HOME" && pwd -P)"
conf_dir="$HOME/.customize-agents"
# Run through its own link (~/.customize-agents/repo/install.sh), the link
# must not be pointed at itself: name the checkout it leads to.
if [[ "$repo" == "${HOME%/}/.customize-agents/repo" ]]; then repo="$(cd "$repo" && pwd -P)"; fi

# installed AGENT: the agent's home folder exists or its command is on PATH.
# Each gets its skill folder (and its instruction files, when asked).
installed() {
  case "$1" in
    claude) [[ -d "$HOME/.claude" ]] || command -v claude >/dev/null 2>&1 ;;
    codex) [[ -d "$HOME/.agents" || -d "$HOME/.codex" ]] || command -v codex >/dev/null 2>&1 ;;
    pi) [[ -d "$HOME/.pi" ]] || command -v pi >/dev/null 2>&1 ;;
    agy) [[ -d "$HOME/.gemini" ]] || command -v agy >/dev/null 2>&1 ;;
  esac
}
skills_dir() {
  case "$1" in
    claude) echo "$HOME/.claude/skills" ;;
    codex) echo "$HOME/.agents/skills" ;;
    pi) echo "$HOME/.pi/agent/skills" ;;
    agy) echo "$HOME/.gemini/config/skills" ;;
  esac
}
agents=()
for a in claude codex pi agy; do
  if installed "$a"; then agents+=("$a"); fi
done

# The instruction files --with-instructions links: "TARGET SOURCE" pairs.
instructions=()
for a in ${agents[@]+"${agents[@]}"}; do
  case "$a" in
    claude) instructions+=("$HOME/.claude/CLAUDE.md|$repo/instructions/claude/CLAUDE.md") ;;
    pi) instructions+=("$HOME/.pi/agent/AGENTS.md|$repo/instructions/pi/AGENTS.md"
                       "$HOME/.pi/agent/APPEND_SYSTEM.md|$repo/instructions/shared/core.md") ;;
    # ~/.agents alone (other tools make it) does not mean Codex is here, nor
    # ~/.gemini alone (the Gemini CLI makes it) that agy is.
    codex) if [[ -d "$HOME/.codex" ]] || command -v codex >/dev/null 2>&1; then
             instructions+=("$HOME/.codex/AGENTS.md|$repo/instructions/shared/core.md")
           fi ;;
    agy) if [[ -d "$HOME/.gemini/antigravity-cli" ]] || command -v agy >/dev/null 2>&1; then
           instructions+=("$HOME/.gemini/GEMINI.md|$repo/instructions/shared/core.md")
         fi ;;
  esac
done

# escapes DIR: true when making or using DIR would go through a link that
# leads out of $HOME (or through one that leads nowhere).
escapes() {
  local probe=$1 phys
  while [[ ! -e "$probe" && ! -L "$probe" ]]; do probe=$(dirname "$probe"); done
  phys=$(cd "$probe" 2>/dev/null && pwd -P) || return 0
  case "$phys/" in "$home_phys"/*) return 1 ;; *) return 0 ;; esac
}

# Check every folder this run writes into before changing anything.
dirs=("$conf_dir")
for a in ${agents[@]+"${agents[@]}"}; do dirs+=("$(skills_dir "$a")"); done
if (( with_instructions )); then
  for pair in ${instructions[@]+"${instructions[@]}"}; do dirs+=("$(dirname "${pair%%|*}")"); done
fi
bad=0
for d in "${dirs[@]}"; do
  if escapes "$d"; then
    echo "install.sh: $d leads out of $HOME through a link (or through a broken one)" >&2
    bad=1
  fi
done
(( bad == 0 )) || die "nothing changed; replace that link with a real folder, or remove it, and run again"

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

# Like `link', but a link already there is kept, wherever it points.
link_once() {
  local src="$1" dst="$2"
  if [[ -L "$dst" ]]; then
    [[ "$(readlink "$dst")" == "$src" ]] || echo "kept      $dst (already a link to $(readlink "$dst"))"
  elif [[ -e "$dst" ]]; then
    echo "skipped   $dst (a real file or directory is there)"
  else
    ln -s "$src" "$dst"
    echo "linked    $dst"
  fi
}

# Things are built under a temporary name beside their target and renamed
# into place, so an interrupted run never leaves a half-made target that
# the next run would take for one to keep.
tmp=""
trap '[[ -z "$tmp" ]] || rm -rf "$tmp"' EXIT

mkdir -p "$conf_dir"
link "$repo" "$conf_dir/repo"

# A link at config, even a broken one, is the user's: kept, never written through.
if [[ -e "$conf_dir/config" || -L "$conf_dir/config" ]]; then
  echo "kept      $conf_dir/config"
else
  tmp=$(mktemp "$conf_dir/.config.XXXXXX")
  cat > "$tmp" <<'CONF'
# customize-agents: personal values.  install.sh wrote this once and never
# rewrites it; edit freely.  KEY=value, one per line.  Each value is a path
# that starts with / or ~/ (~/ means your home).

# The planning workflow's workspace: one folder per task.
PLANS_DIR=~/agent-plans

# Your notes: carve-work writes under NOTES_DIR/Areas/, and the dashboard
# looks for pulled Linear issues in NOTES_DIR/output/linear.org.
NOTES_DIR=~/notes

# Only for tests/keel/: the keel source checkout.
# KEEL_SRC=~/src/keel
CONF
  chmod 644 "$tmp"
  mv "$tmp" "$conf_dir/config"; tmp=""
  echo "wrote     $conf_dir/config"
fi

# agent-pick's model catalog: personal (it lists your plans' models), so a
# copy to edit, written once like config.
if [[ -e "$conf_dir/agent-models.json" || -L "$conf_dir/agent-models.json" ]]; then
  echo "kept      $conf_dir/agent-models.json"
else
  tmp=$(mktemp "$conf_dir/.agent-models.XXXXXX")
  cp "$repo/emacs/agent-sessions/agent-models.example.json" "$tmp"
  chmod 644 "$tmp"
  mv "$tmp" "$conf_dir/agent-models.json"; tmp=""
  echo "copied    $conf_dir/agent-models.json"
fi

# Seed the plans directory; never replace what is there.
plans="$("$repo/scripts/ca-config" PLANS_DIR)"
mkdir -p "$plans"
rm -rf "$plans"/.customize-agents-install.*   # left by an interrupted run
for item in AGENTS.md templates; do
  if [[ -e "$plans/$item" || -L "$plans/$item" ]]; then
    echo "kept      $plans/$item"
  else
    tmp=$(mktemp -d "$plans/.customize-agents-install.XXXXXX")
    cp -R "$repo/plans/$item" "$tmp/$item"
    mv "$tmp/$item" "$plans/$item"
    rm -rf "$tmp"; tmp=""
    echo "copied    $plans/$item"
  fi
done

for skill in "$repo"/skills/*/; do
  skill="${skill%/}"
  for a in ${agents[@]+"${agents[@]}"}; do
    dir=$(skills_dir "$a")
    mkdir -p "$dir"
    link "$skill" "$dir/$(basename "$skill")"
  done
done

missing=0
for pair in ${instructions[@]+"${instructions[@]}"}; do
  dst=${pair%%|*} src=${pair#*|}
  if (( with_instructions )); then
    mkdir -p "$(dirname "$dst")"
    link_once "$src" "$dst"
  elif [[ ! -e "$dst" && ! -L "$dst" ]]; then
    missing=1
  fi
done
if (( missing )); then
  echo "note      the owner's instruction files are not linked; see \"Instruction files\" in docs/INSTALL.org (--with-instructions links them)"
fi

for a in claude codex pi agy; do
  case " ${agents[*]-} " in *" $a "*) ;; *)
    echo "not found $a: no skills linked for it (install it, then run install.sh again)" ;;
  esac
done
