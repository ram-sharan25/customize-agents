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
    test_emacs_check magit ghostel || exit 2
    [ -x "$EMACSCLIENT_BIN" ] ||
      { echo "test-emacs.sh: no emacsclient beside $EMACS_BIN or on PATH; set EMACSCLIENT" >&2; exit 2; }
    [ $gui = 0 ] || [ -n "$EMACS_APP_BUNDLE" ] ||
      { echo "test-emacs.sh: --gui opens an Emacs.app, and $EMACS_BIN is not in one; set EMACS_BIN to the app's Contents/MacOS/Emacs" >&2; exit 2; }
    mkdir -p "$DIR/emacs" "$DIR/spool"
    envs=(KEEL_SOCKET="$DIR/sock" EMACS_AGENT_SPOOL="$DIR/spool"
          AGENT_SESSIONS_TEST_DB="$DIR/agent-sessions.db"
          AGENT_SESSIONS_WORKTREE="$KEEL_WORKTREE"
          EMACS_PACKAGE_DIR="$EMACS_PACKAGE_DIR"
          KEEL_EMACS_SERVER="$KEEL_EMACS_SERVER" KEEL_TMUX_SOCKET="$KEEL_TMUX_SOCKET"
          KEEL_TEST_DIR="$DIR")
    if [ $gui = 1 ]; then
      # A separate graphical Emacs on the user's screen: `open -g' leaves it in
      # the background, and launchd's environment (not this shell's) is what
      # it inherits, so only the names given here reach it.  Its frame says
      # "keel test Emacs (safe to ignore)" (init.el); its pid is read back over
      # its server below, and `stop' ends it.
      genv=()
      for e in "${envs[@]}" KEEL_TEST_GUI=1 PATH="$PATH" HOME="$HOME"; do genv+=(--env "$e"); done
      open -g -n -a "$EMACS_APP_BUNDLE" "${genv[@]}" \
        --stdout "$DIR/emacs.log" --stderr "$DIR/emacs.log" \
        --args --init-directory "$DIR/emacs" -l "$KEEL_WORKTREE/tests/keel/init.el" || exit 1
      # A private tmux server a script makes goes at `stop' too.
      touch "$DIR/tmux-started-here"
    else
      scrub tmux -L "$KEEL_TMUX_SOCKET" -f /dev/null new-session -d -s e -x 160 -y 50 \
        -c "$KEEL_WORKTREE" \
        "env $(printf '%q ' "${envs[@]}")$(printf '%q' "$EMACS_BIN") -nw --init-directory $(printf '%q' "$DIR/emacs") -l tests/keel/init.el 2>$(printf '%q' "$DIR/emacs.log")" || exit 1
      touch "$DIR/tmux-started-here"
      scrub "${T[@]}" display-message -p -t e '#{pane_pid}' > "$DIR/emacs.pid"
    fi
    for _ in $(seq 150); do
      if [ "$(ev t 2>/dev/null)" = t ]; then
        [ $gui = 1 ] && ev '(emacs-pid)' > "$DIR/emacs.pid"
        exit 0
      fi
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
