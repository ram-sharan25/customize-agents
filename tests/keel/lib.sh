# Shared by the keel acceptance scripts: source it.  Everything it starts runs
# through `scrub`, with its own socket and state directory; it never addresses
# the user's Emacs, the user's tmux server or the owner that holds their terminals.

KEEL_TESTS=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
KEEL_WORKTREE=$(cd "$KEEL_TESTS/../.." && pwd)
KEEL_SRC=${KEEL_SRC:-/Users/me/Workspace/Development/keel}
KEEL_BIN=${KEEL_BIN:-$KEEL_SRC/target/release/keel}
EMACS_APP=/Applications/Emacs.app/Contents/MacOS
KEEL_TMUX_SOCKET=keel-test-tmux

scrub() {
  env -u TMUX -u TMUX_PANE -u EMACS_AGENT_SESSION_ID -u EMACS_AGENT_ROLE \
    -u EMACS_AGENT_COORDINATOR -u EMACS_AGENT_TASK_BRIEF -u EMACS_AGENT_PARENT \
    -u EMACS_SOCKET_NAME -u CLAUDECODE -u CLAUDE_CODE_ENTRYPOINT \
    -u CLAUDE_CODE_CHILD_SESSION -u CLAUDE_CODE_SESSION_ID -u CLAUDE_PID \
    -u PI_CODING_AGENT_DIR -u PI_CODING_AGENT -u PI_SESSION_ID -u PI_SESSION_FILE \
    -u EXPLORE_SLUG -u EXPLORE_DIR -u EXPLORE_PARENT_AGENT -u EXPLORE_PARENT_TMUX \
    -u EXPLORE_PARENT_PID -u EXPLORE_PARENT_SESSION_ID -u EXPLORE_PARENT_NAME \
    -u LAUNCH_SKILL -u LAUNCH_TASK "$@"
}

# keel_dir: the scratch directory (KEEL_TEST_DIR, else a fresh one); printed.
keel_dir() {
  if [ -z "${keel_dir:-}" ]; then
    keel_dir=${KEEL_TEST_DIR:-$(mktemp -d "$(printf %s "${TMPDIR:-/tmp}" | sed "s|/*\$||")/kt.XXXXXX")}
    keel_dir=${keel_dir%/}
    mkdir -p "$keel_dir"
    export KEEL_TEST_DIR=$keel_dir
  fi
  # a Unix socket path must fit in 103 bytes
  [ ${#keel_dir} -le 90 ] || { echo "keel_dir too long for a socket: $keel_dir" >&2; exit 2; }
  echo "$keel_dir"
}

# keel ARGS: the owner's CLI against the test owner.
keel() { KEEL_SOCKET=$keel_dir/sock scrub "$KEEL_BIN" "$@"; }
# `keel list` prints "instance X", then one line per terminal:
#   ID alive|exit N COLSxROWS viewers=N pid=N CWD -- CMD...
keel_ids()   { keel list | awk 'NR>1{print $1}'; }
keel_alive() { keel list | awk 'NR>1 && $2=="alive"' | wc -l | tr -d ' '; }
keel_pid()   { keel list | awk -v id="$1" 'NR>1 && $1==id{for(i=1;i<=NF;i++) if($i ~ /^pid=/){sub("pid=","",$i); print $i}}'; }
keel_cols()  { keel list | awk -v id="$1" 'NR>1 && $1==id{for(i=2;i<=NF;i++) if($i ~ /^[0-9]+x[0-9]+$/){split($i,a,"x"); print a[1]; exit}}'; }
keel_rows()  { keel list | awk -v id="$1" 'NR>1 && $1==id{for(i=2;i<=NF;i++) if($i ~ /^[0-9]+x[0-9]+$/){split($i,a,"x"); print a[2]; exit}}'; }

owner_start() {
  # test-owner.sh would run cargo in the keel repository if its sources were
  # newer than the binary; this harness never builds there.
  if [ ! -x "$KEEL_SRC/target/release/keel" ] ||
     [ -n "$(find "$KEEL_SRC/src" "$KEEL_SRC/Cargo.toml" -newer "$KEEL_SRC/target/release/keel" -print -quit)" ]; then
    echo "owner_start: $KEEL_SRC/target/release/keel is missing or older than its sources; ask for a rebuild" >&2
    return 1
  fi
  bash "$KEEL_SRC/scripts/test-owner.sh" start "$keel_dir"
}

owner_stop() {
  [ -f "$keel_dir/owner.pid" ] || return 0
  # end the terminals first so no program outlives the owner
  local id
  for id in $(keel_ids 2>/dev/null); do
    keel kill --forget "$id" >/dev/null 2>&1 || true
  done
  bash "$KEEL_SRC/scripts/test-owner.sh" stop "$keel_dir"
}

emacs_start() { bash "$KEEL_TESTS/test-emacs.sh" start "$@" "$keel_dir"; }
emacs_stop()  { bash "$KEEL_TESTS/test-emacs.sh" stop "$keel_dir"; }
emacs_crash() { bash "$KEEL_TESTS/test-emacs.sh" crash "$keel_dir"; }

# ev EXPR: evaluate in the test Emacs only.
ev() { scrub "$EMACS_APP/bin/emacsclient" -s keel-test -e "$1"; }

# pane_text ID: the last 20 lines of the pane on the owner's terminal ID (or of
# the buffer named ID), after drawing its screen.  Trailing blanks are cut and
# runs of spaces squeezed: emacsclient garbles long replies full of spaces.
pane_text() {
  ev "(let ((b (or (rsr/agent-keel--buffer-for-owner-id \"$1\") (get-buffer \"$1\"))))
        (if (not b) \"no pane\"
          (rsr/agent-keel-sync-screen b)
          (with-current-buffer b
            (mapconcat #'identity
                       (mapcar (lambda (l) (replace-regexp-in-string \"  +\" \" \" (string-trim-right l)))
                               (last (split-string (string-trim-right (buffer-substring-no-properties (point-min) (point-max))) \"\\n\") 20))
                       \"\\n\"))))" | sed -e 's/\\n/\
/g' -e 's/\\"/"/g' -e 's/^"//' -e 's/"$//'
}

# wait_for 'cmd' SECONDS: poll until cmd succeeds.
wait_for() {
  local end=$((SECONDS + ${2:-10}))
  while ! eval "$1" >/dev/null 2>&1; do
    [ $SECONDS -lt $end ] || return 1
    sleep 0.2
  done
}

tmux_user_snapshot() {
  # Read-only, on the user's default server.
  scrub tmux list-windows -a -F '#{session_name}:#{window_id}' 2>/dev/null | sort || true
  return 0
}
tmux_snapshot_start() {
  snap_before=$(tmux_user_snapshot)
  [ -n "$snap_before" ] || snap_before="no server"
}

keel_cleanup() {
  emacs_stop >/dev/null 2>&1 || true
  owner_stop >/dev/null 2>&1 || true
}

# fail NAME MSG: print the failure, clean up, exit 1.
fail() {
  echo "$1: FAIL $2"
  keel_cleanup
  exit 1
}

# pass NAME: clean up, compare the user's tmux snapshot, then print PASS.
# The user's tmux is busy with other agents' windows coming and going, so a bare
# difference is not proof of a leak from this run: it is a FAIL when a window
# that appeared there belongs to this run (its path or command names the scratch
# directory or the private tmux socket); other changes are printed as a NOTE.
pass() {
  keel_cleanup
  local after; after=$(tmux_user_snapshot); [ -n "$after" ] || after="no server"
  if [ "$after" != "$snap_before" ]; then
    local added mine
    added=$(diff <(echo "$snap_before") <(echo "$after") | sed -n 's/^> //p')
    mine=$(scrub tmux list-windows -a -F '#{session_name}:#{window_id} #{pane_current_path} #{pane_start_command}' 2>/dev/null \
             | grep -F -f <(echo "$added") | grep -F -e "$keel_dir" -e "$KEEL_TMUX_SOCKET" || true)
    if [ -n "$mine" ]; then
      echo "$1: FAIL a window of this run appeared on the user's tmux: $mine"
      exit 1
    fi
    echo "$1: NOTE the user's tmux windows changed during the run, none of them this run's:"
    diff <(echo "$snap_before") <(echo "$after") | head -6
  fi
  echo "$1: PASS (user tmux snapshot compared)"
}

# A throwaway git repository under the scratch directory.
make_repo() {
  mkdir -p "$1"
  git -C "$1" init -q
  git -C "$1" -c user.name=t -c user.email=t@t commit -q --allow-empty -m init
}

# keel_begin NAME: the preamble every script runs.
keel_begin() {
  keel_dir >/dev/null
  echo "$1: dir $keel_dir"
  tmux_snapshot_start
  trap 'keel_cleanup' EXIT
  owner_start || fail "$1" "owner did not start"
  make_repo "$keel_dir/repo"
  emacs_start || fail "$1" "Emacs did not start"
}

shopt -u patsub_replacement 2>/dev/null  # bash 5.2 would expand "&" in a replacement
# ev_with EXPR NAME VALUE...: EXPR with each @NAME@ replaced by its VALUE.
ev_with() {
  local e=$1; shift
  while [ $# -gt 1 ]; do e=${e//@$1@/$2}; shift 2; done
  ev "$e"
}
