#!/bin/bash
# A separate Emacs for the keel checks, in the one terminal ("e") of a private
# screen owner (socket DIR/scr), so the user's Emacs and owner are never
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
          KEEL_EMACS_SERVER="$KEEL_EMACS_SERVER"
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
    else
      keel_need_src
      [ -x "$KEEL_BIN" ] || { echo "test-emacs.sh: $KEEL_BIN is missing; ask for a build" >&2; exit 2; }
      # The screen owner: the shell writes its own pid, then becomes it.  One
      # left by `crash' is used again, without the terminal the Emacs died in.
      if screen list >/dev/null 2>&1; then
        screen kill --forget e >/dev/null 2>&1 || true
      else
        scrub sh -c 'echo $$ > "$1"; shift; exec "$@"' _ "$DIR/screen.pid" \
          "$KEEL_BIN" serve --socket "$KEEL_SCREEN_SOCKET" --state-dir "$DIR/screen-state" \
          >"$DIR/screen.log" 2>&1 </dev/null &
      fi
      for _ in $(seq 50); do screen list >/dev/null 2>&1 && break; sleep 0.1; done
      screen list >/dev/null 2>&1 ||
        { echo "test-emacs: the screen owner did not start; see $DIR/screen.log" >&2; exit 1; }
      # A terminal gets exactly the environment it is given: this shell's,
      # scrubbed, then the test's own names and a TERM a terminal Emacs can draw on.
      eargs=()
      for n in $(scrub bash -c 'compgen -e'); do
        case ${!n} in *$'\n'*) continue ;; esac
        eargs+=(--env "$n=${!n}")
      done
      for e in "${envs[@]}" TERM=xterm-256color; do eargs+=(--env "$e"); done
      screen start --id e --no-file --cwd "$KEEL_WORKTREE" --size 160x50 "${eargs[@]}" -- \
        sh -c 'log=$1; shift; exec "$@" 2>"$log"' _ "$DIR/emacs.log" \
        "$EMACS_BIN" -nw --init-directory "$DIR/emacs" -l tests/keel/init.el >/dev/null || exit 1
      screen list | awk '$1=="e"{for(i=1;i<=NF;i++) if($i ~ /^pid=/){sub("pid=","",$i); print $i}}' > "$DIR/emacs.pid"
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
    if [ -f "$DIR/screen.pid" ]; then
      screen kill --forget e >/dev/null 2>&1 || true
      kill "$(cat "$DIR/screen.pid")" 2>/dev/null || true   # the recorded pid only
      rm -f "$DIR/screen.pid"
    fi
    exit 0 ;;
  eval)
    ev "$expr" ;;
  *)
    echo "usage: test-emacs.sh start [--gui]|stop|crash|eval EXPR [DIR]" >&2; exit 2 ;;
esac
