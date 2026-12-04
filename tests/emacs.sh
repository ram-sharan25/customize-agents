# Sourced by tests/run.sh, tests/shell/*.sh and tests/keel/lib.sh: which Emacs
# runs the tests and where its packages are, without assuming one machine.
#
#   EMACS_BIN          $EMACS_BIN, else `emacs' on PATH, else the macOS app
#                      /Applications/Emacs.app/Contents/MacOS/Emacs
#   EMACS_PACKAGE_DIR  $EMACS_PACKAGE_DIR, else elpa/ in your own Emacs
#                      directory: ~/.emacs.d, else ~/.config/emacs
#   EMACSCLIENT_BIN    $EMACSCLIENT, else the emacsclient installed beside
#                      EMACS_BIN, else `emacsclient' on PATH
#
# Both directories are exported, so a test Emacs reads them with getenv.
# `test_emacs_check [PACKAGE...]' says on stderr, one sentence each, what is
# missing (no Emacs, an Emacs older than 29, no package directory, a
# package not installed in it) and fails when anything is.

if [ -z "${EMACS_BIN:-}" ]; then
  test_emacs_p=$(command -v emacs 2>/dev/null || true)
  case "$test_emacs_p" in /*) ;; *) test_emacs_p= ;; esac   # not an alias or function
  if [ -n "$test_emacs_p" ]; then
    # A link into an app (Homebrew's, or one made by hand) names the app's
    # launcher script; the binary beside it is the Emacs itself.
    test_emacs_p=$(readlink -f "$test_emacs_p" 2>/dev/null || printf '%s' "$test_emacs_p")
    case "$test_emacs_p" in *.app/Contents/MacOS/Emacs.sh) test_emacs_p=${test_emacs_p%.sh} ;; esac
    EMACS_BIN=$test_emacs_p
  elif [ -x /Applications/Emacs.app/Contents/MacOS/Emacs ]; then
    EMACS_BIN=/Applications/Emacs.app/Contents/MacOS/Emacs
  fi
  unset test_emacs_p
fi
EMACS_BIN=${EMACS_BIN:-}

if [ -z "${EMACS_PACKAGE_DIR:-}" ]; then
  for test_emacs_d in "$HOME/.emacs.d/elpa" "${XDG_CONFIG_HOME:-$HOME/.config}/emacs/elpa"; do
    if [ -d "$test_emacs_d" ]; then EMACS_PACKAGE_DIR=$test_emacs_d; break; fi
  done
  unset test_emacs_d
fi
EMACS_PACKAGE_DIR=${EMACS_PACKAGE_DIR:-}
export EMACS_BIN EMACS_PACKAGE_DIR

if [ -n "${EMACSCLIENT:-}" ]; then
  EMACSCLIENT_BIN=$EMACSCLIENT
elif [ -n "$EMACS_BIN" ] && [ -x "$(dirname "$EMACS_BIN")/bin/emacsclient" ]; then
  EMACSCLIENT_BIN=$(dirname "$EMACS_BIN")/bin/emacsclient       # inside an app
elif [ -n "$EMACS_BIN" ] && [ -x "$(dirname "$EMACS_BIN")/emacsclient" ]; then
  EMACSCLIENT_BIN=$(dirname "$EMACS_BIN")/emacsclient
else
  EMACSCLIENT_BIN=$(command -v emacsclient 2>/dev/null || true)
fi

test_emacs_check() {
  local missing=0 p v
  if [ -z "$EMACS_BIN" ]; then
    echo "No Emacs found: none on PATH and none at /Applications/Emacs.app; set EMACS_BIN to your Emacs." >&2
    missing=1
  elif [ ! -x "$EMACS_BIN" ]; then
    echo "EMACS_BIN is not a program: $EMACS_BIN" >&2
    missing=1
  else
    v=$("$EMACS_BIN" -Q --batch --eval '(princ emacs-major-version)' 2>/dev/null)
    if [ -z "$v" ] || [ "$v" -lt 29 ]; then
      echo "$EMACS_BIN is Emacs ${v:-of unknown version}; the tests need Emacs 29 or later (set EMACS_BIN)." >&2
      missing=1
    fi
  fi
  if [ -z "$EMACS_PACKAGE_DIR" ]; then
    echo "No Emacs package directory found (~/.emacs.d/elpa or ~/.config/emacs/elpa); set EMACS_PACKAGE_DIR to the one your Emacs uses." >&2
    missing=1
  else
    for p in "$@"; do
      if ! ls -d "$EMACS_PACKAGE_DIR/$p"-[0-9]* >/dev/null 2>&1; then
        echo "The Emacs package $p is not installed in $EMACS_PACKAGE_DIR (M-x package-install RET $p, or set EMACS_PACKAGE_DIR)." >&2
        missing=1
      fi
    done
  fi
  return $missing
}
