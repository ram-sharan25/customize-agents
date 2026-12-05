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

# The database of the user running the tests, which no test Emacs may open:
# their own Emacs directory's, as a true name.  Worked out once, from the HOME
# this file is first read under, and exported, so a test Emacs started under
# another HOME (the config checks give theirs a scratch one) still refuses it.
if [ -z "${AGENT_SESSIONS_PROTECTED_DB:-}" ]; then
  test_emacs_d="$HOME/.emacs.d"
  if [ ! -d "$test_emacs_d" ] && [ -d "${XDG_CONFIG_HOME:-$HOME/.config}/emacs" ]; then
    test_emacs_d="${XDG_CONFIG_HOME:-$HOME/.config}/emacs"
  fi
  if [ -d "$test_emacs_d" ]; then test_emacs_d=$(cd "$test_emacs_d" && pwd -P); fi
  AGENT_SESSIONS_PROTECTED_DB="$test_emacs_d/agent-sessions.db"
  unset test_emacs_d
fi
export AGENT_SESSIONS_PROTECTED_DB

# Lisp for a test Emacs's first --eval, before any -l: it keeps the run off
# the user's own agent-sessions database.  `emacs -Q --batch' still has
# ~/.emacs.d as `user-emacs-directory', so a test that opened the database
# without binding `rsr/agent-sessions-db-file' reached the live file (and a
# schema change then migrated it).  So the directory is a fresh temporary
# one, deleted at exit, the database file is set inside it before the package
# loads (a defcustom keeps a value set first), and `sqlite-open' refuses the
# real file, its own Emacs directory's and $AGENT_SESSIONS_PROTECTED_DB.
# Every file it opens is listed in $AGENT_SESSIONS_TEST_OPENED when that is
# set, which run.sh checks after the run.
TEST_EMACS_ISOLATE='(progn
  (defvar rsr/agent-sessions-test--live-db
    (file-truename (expand-file-name "agent-sessions.db" user-emacs-directory)))
  (defvar rsr/agent-sessions-test--directory
    (file-name-as-directory (make-temp-file "agent-sessions-test-ued-" t)))
  (setq user-emacs-directory rsr/agent-sessions-test--directory)
  (setq rsr/agent-sessions-db-file
        (expand-file-name "agent-sessions.db" rsr/agent-sessions-test--directory))
  (add-hook (quote kill-emacs-hook)
            (lambda () (delete-directory rsr/agent-sessions-test--directory t)))
  (advice-add (quote sqlite-open) :before
              (lambda (&optional file)
                (when file
                  (let ((true (file-truename (expand-file-name file))))
                    (when (getenv "AGENT_SESSIONS_TEST_OPENED")
                      (write-region (concat true "\n") nil
                                    (getenv "AGENT_SESSIONS_TEST_OPENED") t (quote silent)))
                    (when (or (equal true rsr/agent-sessions-test--live-db)
                              (and (getenv "AGENT_SESSIONS_PROTECTED_DB")
                                   (equal true (file-truename
                                                (getenv "AGENT_SESSIONS_PROTECTED_DB")))))
                      (error "A test opened the live agent-sessions database %s" true)))))))'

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
