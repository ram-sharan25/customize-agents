# Shared by the keel acceptance scripts: source it.  Everything it starts runs
# through `scrub`, with its own socket and state directory; it never addresses
# the user's Emacs or the owner that holds their terminals.
# The test Emacs runs in a terminal of a second private owner, the screen
# owner (test-emacs.sh): it is the harness's screen, apart from the owner
# under test, which the checks stop, restart and count the terminals of.

KEEL_TESTS=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
KEEL_WORKTREE=$(cd "$KEEL_TESTS/../.." && pwd)
# The keel checkout: $KEEL_SRC, else KEEL_SRC in ~/.customize-agents/config.
KEEL_SRC=${KEEL_SRC:-$("$KEEL_WORKTREE/scripts/ca-config" KEEL_SRC || true)}
# keel_need_src: stop with one sentence when there is no keel checkout.
keel_need_src() {
  [ -n "$KEEL_SRC" ] && [ -d "$KEEL_SRC" ] && return 0
  echo "keel tests: no keel checkout${KEEL_SRC:+ at $KEEL_SRC}; set KEEL_SRC (or KEEL_SRC in ~/.customize-agents/config) to your clone of github.com/ram-sharan25/keel" >&2
  exit 2
}
KEEL_BIN=${KEEL_BIN:-$KEEL_SRC/target/release/keel}
# The test Emacs, its packages and its emacsclient (tests/emacs.sh: EMACS_BIN,
# EMACS_PACKAGE_DIR and EMACSCLIENT override).  The graphical pass opens the
# app EMACS_BIN is in, so it needs an Emacs.app.
. "$KEEL_TESTS/../emacs.sh"
EMACSCLIENT_DIR=$(dirname "${EMACSCLIENT_BIN:-/nonexistent/emacsclient}")
case "$EMACS_BIN" in
  */Contents/MacOS/*) EMACS_APP_BUNDLE=${EMACS_BIN%/Contents/MacOS/*} ;;
  *) EMACS_APP_BUNDLE= ;;
esac
# The one project directory every real agent of every run starts in.  Claude
# records each directory it runs in as a project in ~/.claude.json, so a fresh
# directory per run grew the user's configuration by an entry each time;
# reused, there is one.  Sockets, state directories and spools stay per run.
KEEL_PROJECT=${KEEL_PROJECT:-$HOME/.cache/keel-test/project}

# keel_names DIR: name this run's test Emacs server and screen owner's socket
# after its scratch directory, so two runs (a review beside an implementer,
# two worktrees) never reach, or stop, each other's.
keel_names() {
  KEEL_RUN=$(basename "${1%/}")
  KEEL_EMACS_SERVER=keel-test-$KEEL_RUN
  KEEL_SCREEN_SOCKET=${1%/}/scr
}
[ -z "${KEEL_TEST_DIR:-}" ] || keel_names "$KEEL_TEST_DIR"

scrub() {
  env -u TMUX -u TMUX_PANE -u EMACS_AGENT_SESSION_ID -u EMACS_AGENT_ROLE \
    -u EMACS_AGENT_COORDINATOR -u EMACS_AGENT_TASK_BRIEF -u EMACS_AGENT_PARENT \
    -u EMACS_SOCKET_NAME -u CLAUDECODE -u CLAUDE_CODE_ENTRYPOINT \
    -u CLAUDE_CODE_CHILD_SESSION -u CLAUDE_CODE_SESSION_ID -u CLAUDE_PID \
    -u PI_CODING_AGENT_DIR -u PI_CODING_AGENT -u PI_SESSION_ID -u PI_SESSION_FILE \
    -u EXPLORE_SLUG -u EXPLORE_DIR -u EXPLORE_PARENT_AGENT \
    -u EXPLORE_PARENT_PID -u EXPLORE_PARENT_SESSION_ID -u EXPLORE_PARENT_NAME \
    -u LAUNCH_SKILL -u LAUNCH_TASK "$@"
}

# keel_dir: the scratch directory (KEEL_TEST_DIR, else a fresh one); printed.
# Call it in the shell that runs the checks, not in $(...): it also sets the
# run's names.
keel_dir() {
  if [ -z "${keel_dir:-}" ]; then
    [ -n "${KEEL_TEST_DIR:-}" ] || keel_dir_made=1
    keel_dir=${KEEL_TEST_DIR:-$(mktemp -d "$(printf %s "${TMPDIR:-/tmp}" | sed "s|/*\$||")/kt.XXXXXX")}
    keel_dir=${keel_dir%/}
    mkdir -p "$keel_dir"
    export KEEL_TEST_DIR=$keel_dir
  fi
  keel_names "$keel_dir"
  # a Unix socket path must fit in 103 bytes
  [ ${#keel_dir} -le 90 ] || { echo "keel_dir too long for a socket: $keel_dir" >&2; exit 2; }
  echo "$keel_dir"
}

# keel ARGS: the owner's CLI against the test owner.
keel() { KEEL_SOCKET=$keel_dir/sock scrub "$KEEL_BIN" "$@"; }
# screen ARGS: the owner's CLI against the screen owner, whose one terminal,
# "e", is the test Emacs's.
screen() { KEEL_SOCKET=$KEEL_SCREEN_SOCKET scrub "$KEEL_BIN" "$@"; }
# `keel list` prints "instance X", then one line per terminal:
#   ID alive|exit N COLSxROWS viewers=N pid=N CWD -- CMD...
keel_ids()   { keel list | awk 'NR>1{print $1}'; }
keel_alive() { keel list | awk 'NR>1 && $2=="alive"' | wc -l | tr -d ' '; }
keel_pid()   { keel list | awk -v id="$1" 'NR>1 && $1==id{for(i=1;i<=NF;i++) if($i ~ /^pid=/){sub("pid=","",$i); print $i}}'; }
keel_cols()  { keel list | awk -v id="$1" 'NR>1 && $1==id{for(i=2;i<=NF;i++) if($i ~ /^[0-9]+x[0-9]+$/){split($i,a,"x"); print a[1]; exit}}'; }
keel_rows()  { keel list | awk -v id="$1" 'NR>1 && $1==id{for(i=2;i<=NF;i++) if($i ~ /^[0-9]+x[0-9]+$/){split($i,a,"x"); print a[2]; exit}}'; }

owner_start() {
  keel_need_src
  # The owner runs from KEEL_BIN, as the CLI does, and this harness never
  # builds: test-owner.sh would run `cargo build --release` in the keel
  # repository when its sources are newer than the binary, and that binary is
  # the one the user's own owner runs from.  Point KEEL_BIN at a build in
  # another target directory to test an owner change.
  [ -x "$KEEL_BIN" ] || {
    echo "owner_start: $KEEL_BIN is missing; ask for a build" >&2
    return 1
  }
  if [ "$KEEL_BIN" = "$KEEL_SRC/target/release/keel" ] &&
     [ -n "$(find "$KEEL_SRC/src" "$KEEL_SRC/Cargo.toml" -newer "$KEEL_BIN" -print -quit)" ]; then
    echo "owner_start: NOTE the binary is older than its sources; using it as it is" >&2
  fi
  scrub sh -c 'echo $$ > "$1"; shift; exec "$@"' _ "$keel_dir/owner.pid" \
    "$KEEL_BIN" serve --socket "$keel_dir/sock" --state-dir "$keel_dir/state" \
    >"$keel_dir/owner.log" 2>&1 </dev/null &
  local _
  for _ in $(seq 50); do
    keel list >/dev/null 2>&1 && return 0
    sleep 0.1
  done
  return 1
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

# KEEL_TEST_GUI=1 makes it a graphical Emacs (Q10's graphical pass).
emacs_start() { bash "$KEEL_TESTS/test-emacs.sh" start ${KEEL_TEST_GUI:+--gui} "$@" "$keel_dir"; }
emacs_stop()  { bash "$KEEL_TESTS/test-emacs.sh" stop "$keel_dir"; }
emacs_crash() { bash "$KEEL_TESTS/test-emacs.sh" crash "$keel_dir"; }

# ev EXPR: evaluate in the test Emacs only.
ev() { scrub "$EMACSCLIENT_BIN" -s "$KEEL_EMACS_SERVER" -e "$1"; }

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
                       \"\\n\"))))" | LC_ALL=C sed -e 's/\\n/\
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

# pass NAME: clean up, check ~/.claude.json, then print PASS.
pass() {
  keel_cleanup
  # An agent ended by the clean-up still sends its last hook into the spool
  # (Emacs is gone) and writes ~/.claude.json as it exits: give it a moment.
  sleep 3
  claude_config_check "$1"
  echo "$1: PASS (~/.claude.json checked)"
  # A scratch directory this run made goes with it; a given KEEL_TEST_DIR stays.
  if [ -n "${keel_dir_made:-}" ]; then
    case $keel_dir in */kt.*) rm -rf -- "$keel_dir" ;; esac
  fi
}

# claude_config_check NAME: FAIL when ~/.claude.json names a directory of
# this run's scratch directory: an agent was started outside $KEEL_PROJECT.
# Read-only, and quiet: nothing of the file is printed.
claude_config_check() {
  [ -f "$HOME/.claude.json" ] || return 0
  if grep -qF "/$KEEL_RUN/" "$HOME/.claude.json"; then
    echo "$1: FAIL ~/.claude.json gained a project under this run's scratch directory ($KEEL_RUN); real agents must start in \$KEEL_PROJECT"
    exit 1
  fi
}

# A throwaway git repository, made once: a repository already there is kept.
make_repo() {
  mkdir -p "$1"
  git -C "$1" rev-parse -q --verify HEAD >/dev/null 2>&1 && return 0
  git -C "$1" init -q
  git -C "$1" -c user.name=t -c user.email=t@t commit -q --allow-empty -m init
}

# keel_begin NAME: the preamble every script runs.
keel_begin() {
  keel_dir >/dev/null
  echo "$1: dir $keel_dir"
  trap 'keel_cleanup' EXIT
  owner_start || fail "$1" "owner did not start"
  keel_claude_shim || fail "$1" "no claude on PATH for the test shim"
  make_repo "$keel_dir/repo"
  make_repo "$KEEL_PROJECT"
  emacs_start || fail "$1" "Emacs did not start"
}

shopt -u patsub_replacement 2>/dev/null  # bash 5.2 would expand "&" in a replacement
# ev_with EXPR NAME VALUE...: EXPR with each @NAME@ replaced by its VALUE.
ev_with() {
  local e=$1; shift
  while [ $# -gt 1 ]; do e=${e//@$1@/$2}; shift 2; done
  ev "$e"
}

# --- helpers for the hook, mail and spawn checks (AC16-AC18) ---------------

# elisp_str TEXT: TEXT as the inside of an elisp string literal.
elisp_str() { printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'; }

# test_project DIR: a git project whose .claude/settings.json allows
# emacs-agent (project-settings.json) and forwards the hook events to this
# worktree's hook script, wired by the package's own function.  Needs the test
# Emacs running.  DIR is $KEEL_PROJECT, shared by every run: the file is
# written whole and renamed into place, so a run beside this one never reads
# it half written.
test_project() {
  make_repo "$1"
  mkdir -p "$1/.claude"
  local tmp; tmp=$(mktemp "$1/.claude/settings.json.XXXXXX")
  cp "$KEEL_TESTS/project-settings.json" "$tmp"
  mv -f "$tmp" "$1/.claude/settings.json"
  ev "(rsr/agent-sessions--wire \"$1/.claude/settings.json\" rsr/agent-sessions-claude-hook-events (shell-quote-argument \"$KEEL_WORKTREE/emacs/agent-sessions/agent-sessions-claude-hook.sh\"))" >/dev/null
}

# KEEL_DENY: the tools no test Claude may use.  A test agent must never publish
# or write anything on the user's account: Artifact and its companions, and
# every MCP tool (the claude.ai connectors: Docs, Linear, Slack, ...).
KEEL_DENY="Artifact ArtifactData ArtifactComments PublishPlugin ShareOnboardingGuide RemoteTrigger DesignSync mcp__*"

# keel_claude_shim: write $keel_dir/bin/claude, a wrapper that runs the real
# claude with no MCP servers (--strict-mcp-config, no --mcp-config) and the
# KEEL_DENY tools denied.  emacs_env puts it first on the test terminals' PATH
# and KEEL_CLAUDE names it, so every way a test starts a Claude (typed
# command, start_claude, emacs-agent spawn, agent-launch) goes through it.
# --disallowedTools is variadic, so --strict-mcp-config follows it to end its
# list before the caller's arguments (a prompt) begin.
keel_claude_shim() {
  keel_dir >/dev/null
  local real; real=$(PATH=${KEEL_REAL_PATH:-$PATH} command -v claude) || return 1
  mkdir -p "$keel_dir/bin"
  printf '#!/bin/sh\nexec %q --disallowedTools "%s" --strict-mcp-config "$@"\n' "$real" "$KEEL_DENY" > "$keel_dir/bin/claude"
  chmod +x "$keel_dir/bin/claude"
  KEEL_CLAUDE="$keel_dir/bin/claude"
}
[ -n "${KEEL_REAL_PATH:-}" ] || KEEL_REAL_PATH=$PATH

# emacs_env: the test Emacs's terminals get the claude shim and this
# worktree's bin on PATH (so claude is restricted, and emacs-agent and
# agent-launch are this worktree's) and spawn leaves the user's ~/.claude.json
# alone (a worker's trust prompt is answered by hand).
emacs_env() {
  keel_claude_shim || return 1
  ev "(progn (setenv \"PATH\" (concat \"$keel_dir/bin:$KEEL_WORKTREE/emacs/agent-sessions/bin:$EMACSCLIENT_DIR:\" (getenv \"PATH\")))
             (setq rsr/agent-orchestration-trust-new-worktrees nil) t)" >/dev/null
}

# new_shell DIR: a plain shell pane; sets $oid (owner id), $buf, $sid.
new_shell() {
  local before after
  before=$(keel_ids | sort)
  ev "(rsr/agent-sessions--create-terminal \"$1\")" >/dev/null || return 1
  wait_for '[ "$(keel_ids | sort | wc -l)" -gt "$(echo "$before" | grep -c .)" ]' 10 || return 1
  oid=$(comm -13 <(echo "$before") <(keel_ids | sort) | head -1)
  buf=$(ev "(buffer-name (rsr/agent-keel--buffer-for-owner-id \"$oid\"))" | tr -d '"')
  sid=$(ev "(buffer-local-value 'rsr/agent-session-id (get-buffer \"$buf\"))" | tr -d '"')
  sleep 1.5
}

# pane_run BUF CMD: type CMD and Enter into the pane BUF.
pane_run() { ev "(rsr/agent-sessions--terminal-send (get-buffer \"$1\") \"$(elisp_str "$2")\")" >/dev/null; }

# row_field SID FIELD: a field of the dashboard row, as text.
row_field() { ev "(format \"%s\" (plist-get (gethash \"$1\" rsr/agent-sessions) :$2))" | tr -d '"'; }

# file_in_workspace SID NAME: file SID in a new folder of its own workspace;
# print the assigned folder id, or fail if the folder was not assigned.
file_in_workspace() {
  local folder
  folder=$(ev_with '(let* ((s (rsr/agent-sessions--session-for-id "@S@"))
                           (m (rsr/agent-workspace--member (rsr/agent-workspace--session-key s)))
                           (f (rsr/agent-sessions--folder-create "@N@" (plist-get m :workspace-id))))
                      (rsr/agent-sessions--folder-set s (plist-get f :id))
                      (rsr/agent-sessions--folder-for-session s))' S "$1" N "$(elisp_str "$2")") || return 1
  [[ "$folder" =~ ^[0-9]+$ ]] || return 1
  echo "$folder"
}

# answer_trust OID BUF: if the pane asks about trusting the folder, choose "Yes".
answer_trust() {
  if pane_text "$1" | grep -qi "trust"; then
    ev "(rsr/agent-sessions--terminal-send (get-buffer \"$2\") \"\\e[B\")" >/dev/null
    sleep 1
  fi
}

# KEEL_CLAUDE (set by keel_claude_shim, which keel_begin runs): how every real
# Claude in these scripts is started: the shim, so it has no MCP servers or
# connectors and cannot publish.

# start_claude OID BUF SID: run claude in the shell pane and wait for SessionStart.
start_claude() {
  pane_run "$2" "$KEEL_CLAUDE"
  # $KEEL_PROJECT is trusted after its first run: then SessionStart comes
  # without a question.
  wait_for "pane_text $1 | grep -qi trust || [ \"\$(row_field $3 status)\" = stopped ]" 60 || return 1
  answer_trust "$1" "$2"
  wait_for "[ \"\$(row_field $3 status)\" = stopped ]" 60 || return 1
  claude_settle
}

# claude_settle: SessionStart comes before Claude's prompt takes input; a
# prompt typed at once stays in the composer with its Enter lost.
claude_settle() { sleep 3; }

# win_size BUF: "ROWS COLS" of the window showing the pane BUF, as the
# adapter computes it for a resize (what `stty size' must say), or "no window".
win_size() {
  ev "(let ((w (get-buffer-window (get-buffer \"$1\") t)))
        (if (not w) \"no window\"
          (let ((s (rsr/agent-keel--window-size w))) (format \"%d %d\" (cdr s) (car s)))))" | tr -d '"'
}

# pane_count OID REGEX: how many times REGEX matches in the whole pane text.
pane_count() {
  ev "(let ((b (rsr/agent-keel--buffer-for-owner-id \"$1\")))
        (rsr/agent-keel-sync-screen b)
        (with-current-buffer b
          (let ((s (buffer-substring-no-properties (point-min) (point-max))) (n 0) (p 0))
            (while (string-match \"$2\" s p) (setq n (1+ n) p (match-end 0)))
            n)))" | tr -d '"'
}

# --- helpers added with the Task 29 scripts ----------------------------------

# detach_pane OID: kill the pane's buffer answering "n" to the kill prompt
# (`y-or-n-p', see `rsr/agent-keel--query-kill'; the terminal keeps running),
# then wait for the adoption that follows at once; sets $buf to the new pane's
# buffer.  Fails unless the prompt was asked, the old buffer is gone and the
# terminal is still alive.
detach_pane() {
  local old asked
  old=$(ev "(let ((b (rsr/agent-keel--buffer-for-owner-id \"$1\"))) (and b (buffer-name b)))" | tr -d '"')
  [ -n "$old" ] && [ "$old" != nil ] || { echo "detach_pane: no pane for $1" >&2; return 1; }
  asked=$(ev "(let ((b (rsr/agent-keel--buffer-for-owner-id \"$1\")) (asked nil))
        (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) (setq asked t) nil)))
          (kill-buffer b))
        (format \"%s %s\" asked (buffer-live-p b)))" | tr -d '"')
  [ "$asked" = "t nil" ] || { echo "detach_pane: asked/still-live was [$asked], wanted [t nil]" >&2; return 1; }
  wait_for "[ \"\$(ev '(and (rsr/agent-keel--buffer-for-owner-id \"$1\") t)')\" = t ]" 10 || return 1
  buf=$(ev "(buffer-name (rsr/agent-keel--buffer-for-owner-id \"$1\"))" | tr -d '"')
  keel list | awk -v id="$1" 'NR>1 && $1==id && $2=="alive"{f=1} END{exit !f}' || { echo "detach_pane: terminal $1 is not alive after the detach" >&2; return 1; }
  sleep 1
}

# pane_all OID: the whole text of the pane's buffer (squeezed like pane_text).
pane_all() {
  ev "(let ((b (rsr/agent-keel--buffer-for-owner-id \"$1\")))
        (rsr/agent-keel-sync-screen b)
        (with-current-buffer b
          (mapconcat (lambda (l) (replace-regexp-in-string \"  +\" \" \" (string-trim-right l)))
                     (split-string (buffer-substring-no-properties (point-min) (point-max)) \"\\n\") \"\\n\")))" \
    | LC_ALL=C sed -e 's/\\n/\
/g' -e 's/\\"/"/g' -e 's/^"//' -e 's/"$//'
}

# --- helpers added with the fluid-panes scripts -------------------------------

# dash_goto SID: point on the row of SID in *Agent Sessions*; fails when absent.
dash_goto() {
  [ "$(ev_with '(with-current-buffer "*Agent Sessions*"
                   (and (rsr/agent-sessions--goto-session-id "@S@") t))' S "$1")" = t ]
}

# dash_select: select the dashboard's window (showing it when it has none).
# Point must move after this: a window keeps its own point, so a goto done
# before select-window is undone by it and RET lands on a heading.
dash_select() {
  ev '(progn (select-window (or (get-buffer-window "*Agent Sessions*" t)
                                (progn (switch-to-buffer "*Agent Sessions*") (selected-window))))
             t)' >/dev/null
}

# dash_key SID KEY: select the dashboard's window, point on SID's row, then KEY's command.
dash_key() {
  dash_select
  dash_goto "$1" || return 1
  ev_with '(with-current-buffer "*Agent Sessions*"
             (call-interactively (key-binding (kbd "@K@")))
             t)' K "$(elisp_str "$2")" >/dev/null
}

# dash_heading_line NAME: the workspace or folder heading of NAME (empty
# when absent), leaving point on it.  Match the section's name, not row text.
dash_heading_line() {
  ev_with '(with-current-buffer "*Agent Sessions*"
             (rsr/agent-sessions--ensure-fresh)
             (goto-char (point-min))
             (let (found)
               (while (and (not found) (not (eobp)))
                 (let ((s (magit-section-at)))
                   (if (and s (memq (oref s type) (quote (rsr/agent-session-workspace rsr/agent-session-folder)))
                            (equal "@N@" (rsr/agent-sessions--section-name s)))
                       (setq found (buffer-substring-no-properties (line-beginning-position) (line-end-position)))
                     (forward-line 1))))
               (or found "")))' N "$(elisp_str "$1")" | sed -e 's/^"//' -e 's/"$//'
}

# dash_heading_key NAME KEY: invoke KEY on the workspace or folder heading.
dash_heading_key() {
  dash_select
  [ -n "$(dash_heading_line "$1")" ] || return 1
  ev_with '(with-current-buffer "*Agent Sessions*"
             (call-interactively (key-binding (kbd "@K@")))
             t)' K "$(elisp_str "$2")" >/dev/null
}

# pane_key BUF KEY: select BUF's window (or switch to it), then KEY's command.
pane_key() {
  ev_with "(progn (select-window (or (get-buffer-window \"@B@\" t) (progn (switch-to-buffer \"@B@\") (selected-window))))
                  (call-interactively (key-binding (kbd \"@K@\"))) t)" B "$1" K "$(elisp_str "$2")" >/dev/null
}

# main_only: one window in the main area, selected; side windows stay.  The
# main window is an internal window once the main area is split, so selecting
# it fails, and delete-other-windows on it deletes only the side windows.
main_only() {
  ev '(let ((w (seq-find (lambda (w) (not (window-parameter w (quote window-side))))
                         (window-list nil (quote nomini)))))
        (select-window w)
        (dolist (o (window-list nil (quote nomini)))
          (unless (or (eq o w) (not (window-live-p o)) (window-parameter o (quote window-side)))
            (delete-window o)))
        t)' >/dev/null
}

# win_record: one line per window: the buffer's name and the window's edges,
# from the frame's first window, so a change of selection is no change.
win_record() {
  ev '(mapconcat (lambda (w) (format "%s %S" (buffer-name (window-buffer w)) (window-edges w)))
                 (window-list nil (quote nomini) (frame-first-window)) "\n")' \
    | LC_ALL=C sed -e 's/\\n/\
/g' -e 's/\\"/"/g' -e 's/^"//' -e 's/"$//'
}

# shown_panes: the names of the pane buffers in windows, in window order.
shown_panes() {
  ev '(mapconcat (lambda (w) (buffer-name (window-buffer w)))
                 (seq-filter (lambda (w) (rsr/agent-keel-pane-p (window-buffer w)))
                             (window-list nil (quote nomini))) " ")' | tr -d '"'
}

# lost_ids: the owner id of each entry of rsr/agent-keel--lost.
lost_ids() {
  ev '(mapconcat (lambda (e) (format "%s" (plist-get e :owner-id))) rsr/agent-keel--lost " ")' | tr -d '"'
}

# lost_row_p SID: t when rsr/agent-keel-lost-p finds SID.
lost_row_p() { ev_with '(and (rsr/agent-keel-lost-p "@S@") t)' S "$1"; }

# row_glyph SID: the first non-blank character of the row's line and its face.
row_glyph() {
  ev_with '(with-current-buffer "*Agent Sessions*"
             (and (rsr/agent-sessions--goto-session-id "@S@")
                  (save-excursion
                    (beginning-of-line) (skip-chars-forward " \t")
                    (format "%c %s" (char-after) (get-text-property (point) (quote font-lock-face))))))' S "$1" | tr -d '"'
}

# set_of BUF: the split set of the pane BUF.
set_of() { ev "(rsr/agent-keel-set-of (get-buffer \"$1\"))"; }

# pick_window BUF: the test Emacs's aw-select returns BUF's window.
pick_window() {
  ev "(progn (setq keel-test-pick \"$1\")
             (defun aw-select (&rest _) (get-buffer-window keel-test-pick t)) t)" >/dev/null
}

# pick_split BUF: aw-select returns a new window split to the right of BUF's window.
pick_split() {
  ev "(progn (setq keel-test-pick \"$1\")
             (defun aw-select (&rest _) (split-window (get-buffer-window keel-test-pick t) nil (quote right))) t)" >/dev/null
}

# stub_read VALUE / unstub_read: completing-read returns VALUE (an advice
# reading keel-test-read) until unstubbed; the candidates it was given are
# kept in keel-test-cands.
stub_read() {
  ev_with '(progn (defvar keel-test-read nil)
                  (setq keel-test-read "@V@")
                  (defvar keel-test-cands nil)
                  (defun keel-test-read-advice (orig &rest args)
                    (setq keel-test-cands (all-completions "" (nth 1 args)))
                    (if keel-test-read keel-test-read (apply orig args)))
                  (advice-add (quote completing-read) :around (function keel-test-read-advice))
                  t)' V "$(elisp_str "$1")" >/dev/null
}
unstub_read() {
  ev '(progn (setq keel-test-read nil)
             (advice-remove (quote completing-read) (function keel-test-read-advice)) t)' >/dev/null
}

# owner_restart: stop the owner as a crash does, then start it again.  Its
# terminals are not killed first: with Emacs attached, a kill reaches the pane
# as an `x' frame and marks the record ended, so nothing would be lost.
owner_restart() {
  bash "$KEEL_SRC/scripts/test-owner.sh" stop "$keel_dir"
  sleep 1
  owner_start || return 1
  [ "$(keel_alive)" = 0 ] || { echo "owner_restart: the new owner is not empty" >&2; return 1; }
}

# --- helpers moved from ac24 so later scripts share them ---------------------
pane_height() { ev "(window-total-height (get-buffer-window \"$1\" t))"; }
pane_left() { ev "(car (window-edges (get-buffer-window \"$1\" t)))"; }
pane_top() { ev "(nth 1 (window-edges (get-buffer-window \"$1\" t)))"; }
shown() { ev "(and (get-buffer-window \"$1\" t) t)"; }
row_id() { ev "(buffer-local-value 'rsr/agent-session-id (get-buffer \"$1\"))" | tr -d '"'; }
# the bounding box of every pane window on screen
place_box() {
  ev '(let ((es (mapcar (function window-edges)
                        (seq-filter (lambda (w) (rsr/agent-keel-pane-p (window-buffer w)))
                                    (window-list nil (quote nomini))))))
        (list (apply (function min) (mapcar (function car) es))
              (apply (function min) (mapcar (lambda (e) (nth 1 e)) es))
              (apply (function max) (mapcar (lambda (e) (nth 2 e)) es))
              (apply (function max) (mapcar (lambda (e) (nth 3 e)) es))))'
}
sorted_panes() { shown_panes | tr ' ' '\n' | sort | tr '\n' ' '; }
sorted_of() { printf '%s\n' "$@" | sort | tr '\n' ' '; }
# grab_new BEFORE: the owner id, buffer and row id of the terminal that appeared since BEFORE.
grab_new() {
  local before=$1
  wait_for '[ "$(keel_ids | wc -l)" -gt "$(echo "$before" | grep -c .)" ]' 10 || return 1
  oid=$(comm -13 <(echo "$before") <(keel_ids | sort) | head -1)
  buf=$(ev "(buffer-name (rsr/agent-keel--buffer-for-owner-id \"$oid\"))" | tr -d '"')
  sid=$(row_id "$buf")
  sleep 1
}
# new_workspace_shell NAME DIR: create a workspace and open its first shell
# in DIR.  Like new_shell, sets oid, buf and sid.
new_workspace_shell() {
  local before; before=$(keel_ids | sort)
  ev_with '(rsr/agent-workspace-new "@N@" "@D@")' N "$(elisp_str "$1")" D "$(elisp_str "$2")" >/dev/null || return 1
  grab_new "$before"
}

# split_below BUF: C-b " in BUF's window; the new shell's names land in oid, buf, sid.
split_below() {
  local before; before=$(keel_ids | sort)
  pane_key "$1" 'C-b "'
  grab_new "$before"
}
is_set_id() { [[ "$1" == \"* ]]; }
