#!/usr/bin/env bash
# ~/.customize-agents: install.sh's link and personal-values file, the three
# readers' default tables, and scripts/ca-config's parsing.  Runs install.sh
# against a scratch HOME only.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
repo="$(dirname "$(dirname "$here")")"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fail=0
check() { if ! "$@"; then echo "FAIL: $*"; fail=1; fi; }

# The same defaults in the shell, Lisp and TypeScript readers.
sh_defaults=$(sed -n 's/^ *\([A-Z_]*\)) echo '"'"'\(.*\)'"'"' ;;$/\1=\2/p' "$repo/scripts/ca-config" | sort)
el_defaults=$(sed -n 's/^ *'"'"'*(*("\([A-Z_]*\)" \. "\(.*\)").*/\1=\2/p' "$repo/emacs/agent-sessions/agent-sessions.el" | sort)
ts_defaults=$(sed -n 's/^	\([A-Z_]*\): "\(.*\)",$/\1=\2/p' "$repo/extensions/pi/lib/config.ts" | sort)
check test -n "$sh_defaults"
check test "$sh_defaults" = "$el_defaults"
check test "$sh_defaults" = "$ts_defaults"

# ca-config: last line wins, ~/ expands, blank falls back, unknown fails.
printf '# PLANS_DIR=~/no\nPLANS_DIR=~/a\n PLANS_DIR = ~/b/Plans  \nNOTES_DIR=\n' > "$tmp/conf"
cfg() { HOME=/h CUSTOMIZE_AGENTS_CONFIG="$tmp/conf" "$repo/scripts/ca-config" "$@"; }
check test "$(cfg PLANS_DIR)" = /h/b/Plans
check test "$(cfg NOTES_DIR)" = /h/notes
check test -z "$(cfg KEEL_SRC)"
cfg KEEL_SRC >/dev/null; check test $? -eq 1

# install.sh in a scratch home: link, config, plans seed; a re-run keeps all.
home="$tmp/home"; mkdir -p "$home"
HOME="$home" bash "$repo/install.sh" > "$tmp/run1" 2>&1; check test $? -eq 0
check test "$(readlink "$home/.customize-agents/repo")" = "$repo"
check grep -q '^PLANS_DIR=~/agent-plans$' "$home/.customize-agents/config"
check test -f "$home/agent-plans/templates/plan.org"
check test -f "$home/agent-plans/AGENTS.md"
check test -f "$home/.claude/skills/clarify-requirements/SKILL.md"
echo "PLANS_DIR=~/elsewhere" >> "$home/.customize-agents/config"
echo mine > "$home/agent-plans/AGENTS.md"
HOME="$home" bash "$repo/install.sh" > "$tmp/run2" 2>&1; check test $? -eq 0
check grep -q '^kept      .*/.customize-agents/config$' "$tmp/run2"
check grep -q '^PLANS_DIR=~/elsewhere$' "$home/.customize-agents/config"
check test "$(cat "$home/agent-plans/AGENTS.md")" = mine
check test -f "$home/elsewhere/templates/plan.org"

if (( fail )); then echo "FAIL config.sh"; exit 1; fi
echo "ok   config.sh"
