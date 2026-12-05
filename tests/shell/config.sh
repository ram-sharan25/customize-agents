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
el_defaults=$(sed -n 's/^ *'"'"'*(*("\([A-Z_]*\)" \. "\(.*\)").*/\1=\2/p' "$repo/emacs/agent-sessions/agent-sessions-base.el" | sort)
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

# The three readers give one answer: spaces kept, repeated and trailing
# slashes dropped, a relative value refused.
. "$here/../emacs.sh"
cross() { # cross KEY VALUE EXPECTED|refused
  local h="$tmp/x home" out
  mkdir -p "$h/.customize-agents"
  printf '%s=%s\n' "$1" "$2" > "$h/.customize-agents/config"
  out=$(HOME="$h" "$repo/scripts/ca-config" "$1" 2>/dev/null) || out=refused
  check test "sh $out" = "sh $3"
  if command -v node >/dev/null 2>&1; then
    out=$(cd "$tmp" && HOME="$h" node --experimental-strip-types --no-warnings --input-type=module -e \
      "import {configValue} from '$repo/extensions/pi/lib/config.ts'; try { console.log(configValue('$1')) } catch { console.log('refused') }")
    check test "ts $out" = "ts $3"
  fi
  if [ -n "$EMACS_BIN" ]; then
    out=$(cd "$tmp" && HOME="$h" "$EMACS_BIN" -Q --batch --eval "$TEST_EMACS_ISOLATE" \
      -L "$repo/emacs/agent-sessions" \
      --eval "(progn (setq package-user-dir (getenv \"EMACS_PACKAGE_DIR\")) (package-initialize) (require 'agent-sessions)
                (princ (condition-case nil (rsr/agent-sessions-config \"$1\") (error \"refused\"))))" 2>/dev/null)
    check test "el $out" = "el $3"
  fi
}
cross PLANS_DIR '~/Plans With Space///' "$tmp/x home/Plans With Space"
cross NOTES_DIR '//n//o/' /n/o
cross NOTES_DIR '~' "$tmp/x home"
cross PLANS_DIR 'Plans/rel' refused

# install.sh from a checkout path with a space, into a HOME with a space,
# where Claude and Pi are installed and Codex and agy are not.
ln -s "$repo" "$tmp/my checkout"
inst() { env -i HOME="$home" PATH="${shim:+$shim:}/usr/bin:/bin" bash "$tmp/my checkout/install.sh" "$@"; }
home="$tmp/my home"; mkdir -p "$home/.claude" "$home/.pi"
inst > "$tmp/run1" 2>&1; check test $? -eq 0
check test "$(readlink "$home/.customize-agents/repo")" = "$tmp/my checkout"
check grep -q '^PLANS_DIR=~/agent-plans$' "$home/.customize-agents/config"
check test -f "$home/agent-plans/templates/plan.org"
check test -f "$home/agent-plans/AGENTS.md"
check test -f "$home/.claude/skills/clarify-requirements/SKILL.md"
check test -f "$home/.pi/agent/skills/clarify-requirements/SKILL.md"
check test ! -e "$home/.gemini"
check test ! -e "$home/.agents"
check grep -q '^not found agy' "$tmp/run1"
# The owner's instruction files only on request.
check test ! -e "$home/.pi/agent/APPEND_SYSTEM.md"
check test ! -e "$home/.claude/CLAUDE.md"
check grep -q -- '--with-instructions' "$tmp/run1"
check test -z "$(find "$home" -name '.customize-agents-install.*' -o -name '.config.*')"

# The hook commands in settings/claude/settings.json run from that home.
grep -o '"command": "\\"\$HOME/.customize-agents/repo/[^"]*\\""' "$repo/settings/claude/settings.json" \
  | sed -e 's/^"command": "//' -e 's/"$//' -e 's/\\"/"/g' | sort -u > "$tmp/hookcmds"
check test "$(wc -l < "$tmp/hookcmds")" -eq 1
while IFS= read -r c; do
  : | env -i HOME="$home" PATH=/usr/bin:/bin sh -c "$c"; check test $? -eq 0
done < "$tmp/hookcmds"

# A second run changes nothing and says only what it kept.
inst > "$tmp/run2" 2>&1; check test $? -eq 0
check test -z "$(grep -E '^(linked|relinked|wrote|copied)' "$tmp/run2")"
check grep -q '^kept      .*/.customize-agents/config$' "$tmp/run2"

# --with-instructions links them, and keeps a link that is already there.
ln -s /elsewhere/CLAUDE.md "$home/.claude/CLAUDE.md"
inst --with-instructions > "$tmp/run3" 2>&1; check test $? -eq 0
check test "$(readlink "$home/.pi/agent/APPEND_SYSTEM.md")" = "$tmp/my checkout/instructions/shared/core.md"
check test "$(readlink "$home/.pi/agent/AGENTS.md")" = "$tmp/my checkout/instructions/pi/AGENTS.md"
check test "$(readlink "$home/.claude/CLAUDE.md")" = /elsewhere/CLAUDE.md
check grep -q '^kept      .*/.claude/CLAUDE.md (already a link' "$tmp/run3"

# Edited values and files are kept; a new plans directory is seeded.
echo "PLANS_DIR=~/elsewhere" >> "$home/.customize-agents/config"
echo mine > "$home/agent-plans/AGENTS.md"
inst > "$tmp/run4" 2>&1; check test $? -eq 0
check grep -q '^PLANS_DIR=~/elsewhere$' "$home/.customize-agents/config"
check test "$(cat "$home/agent-plans/AGENTS.md")" = mine
check test -f "$home/elsewhere/templates/plan.org"

# ~/.agents alone gets skills but no Codex instruction file.
mkdir -p "$home/.agents"
inst --with-instructions > "$tmp/run-agents-only" 2>&1; check test $? -eq 0
check test -L "$home/.agents/skills/commit"
check test ! -e "$home/.codex"

# Codex gets core.md as its global AGENTS.md; a real file there is kept.
mkdir -p "$home/.codex"
inst --with-instructions > "$tmp/run-codex-link" 2>&1; check test $? -eq 0
check test "$(readlink "$home/.codex/AGENTS.md")" = "$tmp/my checkout/instructions/shared/core.md"
rm "$home/.codex/AGENTS.md"; echo mine > "$home/.codex/AGENTS.md"
inst --with-instructions > "$tmp/run-codex-kept" 2>&1; check test $? -eq 0
check test "$(cat "$home/.codex/AGENTS.md")" = mine
check grep -q '^skipped   .*/.codex/AGENTS.md' "$tmp/run-codex-kept"

# Run through ~/.customize-agents/repo (HOME with a trailing slash too), the
# link is not pointed at itself: it names the checkout's real path.
env -i HOME="$home/" PATH=/usr/bin:/bin bash "$home/.customize-agents/repo/install.sh" > "$tmp/run-self-link" 2>&1; check test $? -eq 0
check test -f "$home/.customize-agents/repo/install.sh"
check test "$(readlink "$home/.customize-agents/repo")" = "$(cd "$repo" && pwd -P)"

# ~/.gemini alone gets skills but no agy instruction file; with agy's own
# folder there, agy gets core.md as its global GEMINI.md.
mkdir -p "$home/.gemini"
inst --with-instructions > "$tmp/run-gemini-only" 2>&1; check test $? -eq 0
check test -L "$home/.gemini/config/skills/commit"
check test ! -e "$home/.gemini/GEMINI.md"
mkdir -p "$home/.gemini/antigravity-cli"
inst --with-instructions > "$tmp/run-agy-link" 2>&1; check test $? -eq 0
check test "$(readlink "$home/.gemini/GEMINI.md")" = "$tmp/my checkout/instructions/shared/core.md"

# Never through a link out of HOME: a linked ~/.customize-agents, a linked
# skills folder, or a broken link at config.
out="$tmp/outside"; mkdir -p "$out"
home="$tmp/h2"; mkdir -p "$home/.claude"
ln -s "$out" "$home/.customize-agents"
inst > "$tmp/run5" 2>&1; check test $? -ne 0
check grep -q 'leads out of' "$tmp/run5"
check test -z "$(ls -A "$out")"
check test ! -e "$home/agent-plans"
rm "$home/.customize-agents"
ln -s "$out" "$home/.claude/skills"
inst > "$tmp/run6" 2>&1; check test $? -ne 0
check test -z "$(ls -A "$out")"
check test ! -e "$home/.customize-agents"
rm "$home/.claude/skills"
mkdir -p "$home/.customize-agents"
ln -s "$out/made-config" "$home/.customize-agents/config"
inst > "$tmp/run7" 2>&1; check test $? -eq 0
check test ! -e "$out/made-config"
check grep -q '^kept      .*/config$' "$tmp/run7"

# An interrupted copy leaves nothing a later run would keep.
home="$tmp/h3"; mkdir -p "$home/.claude"
shim="$tmp/shim"; mkdir -p "$shim"
cat > "$shim/cp" <<'SH'
#!/bin/sh
case "$*" in
  *templates*) d=$(eval echo \${$#}); mkdir -p "$d"; printf 'partial' > "$d/plan.org"; exit 99 ;;
esac
exec /bin/cp "$@"
SH
chmod +x "$shim/cp"
inst > "$tmp/run8" 2>&1; check test $? -ne 0
check test ! -e "$home/agent-plans/templates"
shim=""
inst > "$tmp/run9" 2>&1; check test $? -eq 0
check grep -q '^copied    .*/templates$' "$tmp/run9"
check cmp -s "$repo/plans/templates/plan.org" "$home/agent-plans/templates/plan.org"
check test -z "$(find "$home/agent-plans" -name '.customize-agents-install.*')"

if (( fail )); then echo "FAIL config.sh"; for f in "$tmp"/run*; do echo "== $f"; cat "$f"; done | head -80; exit 1; fi
echo "ok   config.sh"
