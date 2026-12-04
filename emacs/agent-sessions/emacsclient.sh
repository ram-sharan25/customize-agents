# Sourced by the hook forwarders and the bin/ commands: which emacsclient to
# run.  A graphical Emacs started from the Dock or Finder gives its terminals
# only the system PATH, and Emacs.app keeps emacsclient inside the app, so
# PATH alone often misses it.
#
# find_emacsclient sets $emacsclient and succeeds, or fails leaving it empty:
#   $EMACSCLIENT when set (the only one tried then), else `emacsclient' on
#   PATH, else the first of /Applications/Emacs.app/Contents/MacOS/bin,
#   /opt/homebrew/bin and /usr/local/bin that has one.
# $emacsclient_missing is the sentence to print when it fails.

emacsclient_missing="emacsclient not found: not on PATH, nor in /Applications/Emacs.app/Contents/MacOS/bin, /opt/homebrew/bin or /usr/local/bin; set EMACSCLIENT to its full path"

find_emacsclient() {
  emacsclient=
  if [ -n "${EMACSCLIENT:-}" ]; then
    case "$EMACSCLIENT" in
      */*) [ -x "$EMACSCLIENT" ] && emacsclient=$EMACSCLIENT ;;
      *) emacsclient=$(command -v -- "$EMACSCLIENT" 2>/dev/null) ;;
    esac
    [ -n "$emacsclient" ] && return 0
    emacsclient_missing="EMACSCLIENT is set to $EMACSCLIENT, which is not a program"
    return 1
  fi
  emacsclient=$(command -v emacsclient 2>/dev/null) && [ -n "$emacsclient" ] && return 0
  for d in /Applications/Emacs.app/Contents/MacOS/bin /opt/homebrew/bin /usr/local/bin; do
    if [ -x "$d/emacsclient" ]; then emacsclient=$d/emacsclient; return 0; fi
  done
  emacsclient=
  return 1
}
