#!/bin/bash
# AC14: nothing else in the owner.  Reads the keel repository's documents,
# sources and Cargo.lock (read-only; no cargo is run there) and the adapter's
# four files.  Starts no process.
. "$(dirname "$0")/lib.sh"
keel_need_src
name=AC14
bad() { echo "$name: FAIL $1"; exit 1; }

# 1. The verbs of the protocol document are exactly the six.
ops=$(grep -o '"op":"[a-z]*"' "$KEEL_SRC/docs/PROTOCOL.md" | sed 's/"op":"\(.*\)"/\1/' | sort -u | tr '\n' ' ')
[ "$ops" = "attach kill list resize start write " ] || bad "ops in PROTOCOL.md: $ops"

# 2. No struct for layout, keys, mail, hooks, agents, sessions, panes or windows.
hits=$(grep -rnE 'struct +[A-Za-z]*(Layout|Key|Mail|Hook|Agent|Session|Pane|Window)' "$KEEL_SRC/src" || true)
[ -z "$hits" ] || bad "such a struct in the owner: $hits"

# 3. No JSON field of those names.
hits=$(grep -rnE '"(layout|keys?|mail|hooks?|agent|session|pane|window)"' "$KEEL_SRC/src" || true)
[ -z "$hits" ] || bad "such a field in the owner: $hits"

# 4. No terminal-emulation crate in the dependency set.  The plan names
# `cargo tree`; this reads Cargo.lock, which lists every crate cargo tree would
# (dev dependencies included) and needs no cargo run in the owner's repository.
for crate in vt100 alacritty_terminal termwiz vte ghostty; do
  grep -qE "^name = \"$crate[-_a-z]*\"" "$KEEL_SRC/Cargo.lock" && bad "Cargo.lock names $crate"
done

# 5. E18: the adapter reaches the owner only by `rsr/agent-keel--call' and the
# attach connection: exactly two make-network-process call sites in its files.
A=$KEEL_WORKTREE/emacs/agent-sessions
files=(agent-sessions.el agent-sessions-spool.el agent-sessions-keel.el agent-sessions-keel-layout.el)
for f in "${files[@]}"; do [ -f "$A/$f" ] || bad "listed file is missing: $f"; done
n=$(cat "${files[@]/#/$A/}" | grep -c 'make-network-process') || true
[ "$n" = 2 ] || bad "make-network-process appears $n times in the adapter, wanted 2"
sites=$(grep -n 'make-network-process' "$A/agent-sessions-keel.el" | wc -l | tr -d ' ')
[ "$sites" = 2 ] || bad "the two sites are not both in agent-sessions-keel.el"
grep -q '^(defun rsr/agent-keel--call ' "$A/agent-sessions-keel.el" || bad "no rsr/agent-keel--call"
grep -q '^(defun rsr/agent-keel--connect ' "$A/agent-sessions-keel.el" || bad "no rsr/agent-keel--connect"
# ... and the only terminal state kept outside the owner is two database tables.
tables=$(cat "${files[@]/#/$A/}" | grep -o 'CREATE TABLE IF NOT EXISTS keel_[a-z_]*' | sort -u | sed 's/.* //' | tr '\n' ' ')
[ "$tables" = "keel_sets keel_terminals " ] || bad "keel tables: $tables"
echo "$name: PASS (ops: $ops; $n network sites; tables: $tables)"
