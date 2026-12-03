#!/bin/bash
# A separate Emacs for the keel checks, in a terminal inside a private tmux
# server (socket keel-test-tmux-<run>), so the user's Emacs and tmux are never
# touched.  Its server is keel-test-<run>; <run> is DIR's last component.
#   test-emacs.sh start [--gui] [DIR] | stop [DIR] | crash [DIR] | eval EXPR [DIR]
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
. "$HERE/lib.sh"

cmd=${1:-}; shift || true
gui=0; args=()
for a in "$@"; do
  case $a in --gui) gui=1 ;; *) args+=("$a") ;; esac
done
expr=
if [ "$cmd" = eval ]; then expr=${args[0]:-}; args=("${args[@]:1}"); fi
DIR=${args[0]:-${KEEL_TEST_DIR:-}}
[ -n "$DIR" ] || { echo "test-emacs.sh: no DIR (give one or set KEEL_TEST_DIR)" >&2; exit 2; }
DIR=${DIR%/}
keel_names "$DIR"
T=(tmux -L "$KEEL_TMUX_SOCKET" -f /dev/null)

case $cmd in
  start)
    mkdir -p "$DIR/emacs" "$DIR/spool"
    envs=(KEEL_SOCKET="$DIR/sock" EMACS_AGENT_SPOOL="$DIR/spool"
          AGENT_SESSIONS_TEST_DB="$DIR/agent-sessions.db"
          AGENT_SESSIONS_WORKTREE="$KEEL_WORKTREE"
          KEEL_EMACS_SERVER="$KEEL_EMACS_SERVER" KEEL_TMUX_SOCKET="$KEEL_TMUX_SOCKET")
    if [ $gui = 1 ]; then
      (cd "$KEEL_WORKTREE" && scrub env "${envs[@]}" "$EMACS_APP/Emacs" \
         --init-directory "$DIR/emacs" -l tests/keel/init.el \
         >"$DIR/emacs.log" 2>&1 </dev/null & echo $! > "$DIR/emacs.pid")
    else
      scrub tmux -L "$KEEL_TMUX_SOCKET" -f /dev/null new-session -d -s e -x 160 -y 50 \
        -c "$KEEL_WORKTREE" \
        "env ${envs[*]} $EMACS_APP/Emacs -nw --init-directory $DIR/emacs -l tests/keel/init.el 2>$DIR/emacs.log" || exit 1
      touch "$DIR/tmux-started-here"
      scrub "${T[@]}" display-message -p -t e '#{pane_pid}' > "$DIR/emacs.pid"
    fi
    for _ in $(seq 150); do
      [ "$(ev t 2>/dev/null)" = t ] && exit 0
      sleep 0.2
    done
    echo "test-emacs: Emacs did not answer; see $DIR/emacs.log" >&2
    exit 1 ;;
  crash)
    [ -f "$DIR/emacs.pid" ] && kill -9 "$(cat "$DIR/emacs.pid")" 2>/dev/null
    exit 0 ;;
  stop)
    ev '(kill-emacs)' >/dev/null 2>&1 || true
    if [ -f "$DIR/emacs.pid" ]; then
      pid=$(cat "$DIR/emacs.pid")
      for _ in $(seq 50); do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
      kill -9 "$pid" 2>/dev/null || true   # the recorded pid only
      rm -f "$DIR/emacs.pid"
    fi
    if [ -f "$DIR/tmux-started-here" ]; then
      scrub "${T[@]}" kill-server 2>/dev/null || true
      rm -f "$DIR/tmux-started-here"
    fi
    exit 0 ;;
  eval)
    ev "$expr" ;;
  *)
    echo "usage: test-emacs.sh start [--gui]|stop|crash|eval EXPR [DIR]" >&2; exit 2 ;;
esac
