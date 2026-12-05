#!/usr/bin/env bash
# emacs-share attach, file/link --to and history: argument checks and the Lisp they
# send, with a fake emacsclient that records the expression (no running Emacs).
source "$(dirname "$0")/../skills/lib.sh"
share="$repo/emacs/agent-sessions/bin/emacs-share"
tmp=$(cd "$(mktemp -d)" && pwd -P); trap 'rm -rf "$tmp"' EXIT

# attach needs a kind and a target.
out=$(EMACS_AGENT_SESSION_ID=x "$share" attach 2>&1); code=$?
[[ $code -eq 2 ]] || fail "attach with no kind: expected exit 2, got $code"
[[ "$out" == *Usage* ]] || fail "attach with no kind: no usage message: $out"
out=$(EMACS_AGENT_SESSION_ID=x "$share" attach file 2>&1); code=$?
[[ $code -eq 2 ]] || fail "attach with no target: expected exit 2, got $code"

out=$(EMACS_AGENT_SESSION_ID=x "$share" attach file /no/such/file 2>&1); code=$?
[[ $code -ne 0 ]] || fail "attach file on a missing path: expected failure"
[[ "$out" == *"no such file"* ]] || fail "attach file on a missing path: wrong message: $out"
out=$(EMACS_AGENT_SESSION_ID=x "$share" attach plan /no/such/dir 2>&1); code=$?
[[ $code -ne 0 && "$out" == *"no such file"* ]] || fail "attach plan on a missing path: $out"

out=$(EMACS_AGENT_SESSION_ID=x "$share" attach file "$tmp" a b c 2>&1); code=$?
[[ $code -ne 0 ]] || fail "attach with too many arguments: expected failure"
out=$(EMACS_AGENT_SESSION_ID=x "$share" attach file "$tmp" --to 2>&1); code=$?
[[ $code -ne 0 && "$out" == *"--to needs"* ]] || fail "attach --to without an id: $out"

help=$("$share" help)
for verb in 'emacs-share attach KIND TARGET [LABEL] [--to RECEIVER]' 'emacs-share history' \
            'emacs-share link linear|pr URL [LABEL] [--to RECEIVER]'; do
  grep -qF -- "$verb" <<<"$help" || fail "help does not list: $verb"
done

# A Codex child's shell has its own durable id (CODEX_THREAD_ID, "codex-1"
# below): without --to it goes to Emacs, and with --to it must not, or what the
# child sends the parent would come back to the child.
# A fake emacsclient: records the expression and prints a reply.
cat > "$tmp/emacsclient" <<'FAKE'
#!/bin/sh
[ "$1" = "-e" ] || exit 1
printf '%s\n' "$2" > "$FAKE_CAPTURE"
printf '%s\n' "$FAKE_REPLY"
FAKE
chmod +x "$tmp/emacsclient"
capture="$tmp/capture"
run() {  # run REPLY ARGS... — the expression lands in $capture, output in $out
  local reply=$1; shift
  out=$(env -u CODEX_SESSION_ID CODEX_THREAD_ID=codex-1 EMACSCLIENT="$tmp/emacsclient" \
        EMACS_AGENT_SESSION_ID=sender-1 FAKE_CAPTURE="$capture" FAKE_REPLY="$reply" \
        "$share" "$@" 2>&1); code=$?
}
sent() { grep -qF -- "$1" "$capture" || fail "$2: expected '$1' in: $(cat "$capture")"; }

mkdir -p "$tmp/dir with space"
run '"Attached plan: file:/x/"' attach plan "$tmp/dir with space" "A label"
[[ $code -eq 0 && "$out" == "Attached plan: file:/x/" ]] || fail "attach plan: exit $code: $out"
sent '(rsr/agent-sessions-share-attach "sender-1" "plan" "'"$tmp"'/dir with space" "A label" "codex-1" "")' "attach plan"

# --to goes to the receiver; the sender's own durable id (the empty argument
# before the receiver) is dropped.
run '"Attached pr: https://x/pull/1"' attach pr https://x/pull/1 --to parent-9
[[ $code -eq 0 ]] || fail "attach pr --to: exit $code: $out"
sent '"sender-1" "pr" "https://x/pull/1" "" "" "parent-9")' "attach --to"
run '"Attached issue: https://x/1"' attach issue https://x/1 "Issue 1" --to parent-9
sent '"https://x/1" "Issue 1" "" "parent-9")' "attach label and --to"

# link takes a trailing --to as well, and sends the sixth argument only then:
# the Lisp an Emacs runs changes at reload, the script on PATH as soon as the
# repository is updated, and every workflow stage links without --to.
run '"Linked linear: https://linear.app/x/issue/A-1"' link linear https://linear.app/x/issue/A-1 "A-1" --to parent-9
[[ $code -eq 0 ]] || fail "link --to: exit $code: $out"
sent '(rsr/agent-sessions-share-link "sender-1" "linear" "https://linear.app/x/issue/A-1" "A-1" "" "parent-9")' "link --to"
run '"Linked pr: https://x/pull/2"' link pr https://x/pull/2
sent '(rsr/agent-sessions-share-link "sender-1" "pr" "https://x/pull/2" "" "codex-1")' "link without --to"

# file --to sends the receiver as TO, whatever it is spelled as; without --to
# the Lisp is the four-argument call an older Emacs understands.
f="$tmp/summary.md"; echo hi > "$f"
for receiver in old-1 thread-2 keel:owner-7 'agent-session:claude::thread-2::/tmp/'; do
  run '"Shared x"' file --to "$receiver" "$f" "the summary"
  [[ $code -eq 0 ]] || fail "file --to $receiver: exit $code: $out"
  sent '(rsr/agent-sessions-share-file "sender-1" "'"$f"'" "the summary" "" "'"$receiver"'")' "file --to $receiver"
done
run '"Shared x"' file "$f" "why"
sent '(rsr/agent-sessions-share-file "sender-1" "'"$f"'" "why" "codex-1")' "file without --to"
run '"No Emacs terminal registered for session id nobody"' file --to nobody "$f"
[[ $code -ne 0 && "$out" == *"nobody"* ]] || fail "file --to refused: exit $code: $out"

# A note or an agenda by `id:' link, or by a path with ~, is checked by Emacs:
# the shell neither looks for a file called id:... nor expands the ~ itself.
run '"Attached note: id:1234-abcd"' attach note id:1234-abcd
[[ $code -eq 0 && "$out" == "Attached note: id:1234-abcd" ]] || fail "attach note id:...: exit $code: $out"
sent '"sender-1" "note" "id:1234-abcd" "" "codex-1" "")' "attach note id:..."
run '"Attached agenda: id:5678"' attach agenda id:5678 "Task"
[[ $code -eq 0 ]] || fail "attach agenda id:...: exit $code: $out"
run '"Attached note: file:/h/n.org"' attach note 'file:~/n.org'
[[ $code -eq 0 ]] || fail "attach note file:~/...: exit $code: $out"
sent '"note" "file:~/n.org" "" "codex-1" "")' "attach note file:~/..."
run '"x"' attach plan id:1234-abcd
[[ $code -ne 0 && "$out" == *"no such file"* ]] || fail "attach plan id:... is a path: $out"

# Quotes, backslashes and apostrophes reach Lisp escaped, never as syntax.
run '"Attached other: x"' attach other 'org:"a\b' "it's \"odd\""
sent '"org:\"a\\b" "it'"'"'s \"odd\""' "escaping"

# history reads the caller's workspace history; a refusal is an error.
run '"No history"' history
[[ $code -eq 0 && "$out" == "No history" ]] || fail "history: exit $code: $out"
sent '(rsr/agent-sessions-share-history "sender-1" "codex-1")' "history"
run '"No Emacs terminal registered for session id sender-1"' history
[[ $code -ne 0 ]] || fail "history refused: expected failure"
out=$(EMACS_AGENT_SESSION_ID=x "$share" history extra 2>&1); code=$?
[[ $code -eq 2 ]] || fail "history with an argument: expected exit 2, got $code"

# A refusal from Emacs is an error with the message.
run '"Unknown kind `bogus'"'"'"' attach bogus "$tmp"
[[ $code -ne 0 && "$out" == *"Unknown kind"* ]] || fail "attach refused: exit $code: $out"
finish
