#!/usr/bin/env bash
# emacs-share history: usage, and the call it makes, against a stand-in emacsclient.
source "$(dirname "$0")/../skills/lib.sh"
share="$repo/emacs/agent-sessions/bin/emacs-share"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

"$share" help | grep -q 'emacs-share history' || fail "help does not list the history verb"

out=$(EMACS_AGENT_SESSION_ID=x "$share" history extra 2>&1); code=$?
[[ $code -eq 2 ]] || fail "history with an argument: expected exit 2, got $code"
[[ "$out" == *Usage* ]] || fail "history with an argument: no usage message: $out"

out=$(env -u EMACS_AGENT_SESSION_ID "$share" history 2>&1); code=$?
[[ $code -ne 0 ]] || fail "history outside a session terminal: expected failure"
[[ "$out" == *"not inside an Emacs agent session"* ]] || fail "history outside a session: wrong message: $out"

# A stand-in emacsclient that records its argument and prints the reply in $REPLY_FILE.
cat > "$tmp/emacsclient" <<STUB
#!/bin/sh
printf '%s\n' "\$2" > "$tmp/call"
cat "$tmp/reply"
STUB
chmod +x "$tmp/emacsclient"

printf '"2026-12-05 10:00\\tfolder F\n2026-12-05 10:00\\tfolder F\\tplan\\tOld plan\\tfile:/p/"' > "$tmp/reply"
out=$(EMACSCLIENT="$tmp/emacsclient" EMACS_AGENT_SESSION_ID=t1 "$share" history 2>&1); code=$?
[[ $code -eq 0 ]] || fail "history: expected success, got $code: $out"
[[ "$out" == *$'\t'"Old plan"$'\t'* ]] || fail "history: tabs lost in: $out"
[[ "$out" == *"folder F"* ]] || fail "history: lines lost in: $out"
grep -q '(rsr/agent-sessions-share-history "t1" "")' "$tmp/call" || fail "history: wrong call: $(cat "$tmp/call")"

printf '"No history"' > "$tmp/reply"
out=$(EMACSCLIENT="$tmp/emacsclient" EMACS_AGENT_SESSION_ID=t1 "$share" history 2>&1); code=$?
[[ $code -eq 0 && "$out" == "No history" ]] || fail "history with none: got $code: $out"

printf '"No Emacs terminal registered for session id t9"' > "$tmp/reply"
out=$(EMACSCLIENT="$tmp/emacsclient" EMACS_AGENT_SESSION_ID=t9 "$share" history 2>&1); code=$?
[[ $code -ne 0 && "$out" == *"No Emacs terminal registered"* ]] || fail "history for an unknown terminal: got $code: $out"
finish
