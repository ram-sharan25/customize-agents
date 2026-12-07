#!/bin/bash
# AC7: a real Claude in a pane: a prompt typed, the answer streamed, the
# dashboard row's status following the hooks.  A throwaway conversation on the
# user's own account, ended with /exit.
. "$(dirname "$0")/lib.sh"
keel_begin AC7
ev "(rsr/agent-sessions--create-terminal \"$KEEL_PROJECT\")" >/dev/null || fail AC7 "create-terminal failed"
wait_for '[ "$(keel_alive)" = 1 ]' 10 || fail AC7 "no live terminal"
oid=$(keel_ids | head -1)
buf=$(ev "(buffer-name (rsr/agent-keel--buffer-for-owner-id \"$oid\"))" | tr -d '"')
sid=$(ev "(buffer-local-value 'rsr/agent-session-id (get-buffer \"$buf\"))" | tr -d '"')
status() { ev "(format \"%s\" (plist-get (gethash \"$sid\" rsr/agent-sessions) :status))" | tr -d '"'; }
sleep 1.5
ev "(rsr/agent-sessions--terminal-send (get-buffer \"$buf\") \"$KEEL_CLAUDE\")" >/dev/null
# A new directory asks whether to trust it; the default answer is "No, exit",
# so press Down, then Enter (terminal-send ends every string with Enter).
wait_for 'pane_text "$oid" | grep -qi "trust" || [ "$(status)" = stopped ]' 60 || { pane_text "$oid" >&2; fail AC7 "claude did not start"; }
if pane_text "$oid" | grep -qi "trust"; then
  ev "(rsr/agent-sessions--terminal-send (get-buffer \"$buf\") \"\\e[B\")" >/dev/null
fi
wait_for '[ "$(status)" = stopped ]' 60 || { echo "status: $(status)" >&2; pane_text "$oid" >&2; fail AC7 "no 'stopped' after SessionStart (status: $(status))"; }
claude_settle
ev "(rsr/agent-sessions--terminal-send (get-buffer \"$buf\") \"say hi. Answer in the terminal only: create no files and no artifacts.\")" >/dev/null
wait_for '[ "$(status)" = running ]' 60 || { echo "status: $(status)" >&2; fail AC7 "no 'running' after the prompt (status: $(status))"; }
wait_for '[ "$(status)" = needs-attention ] || [ "$(status)" = stopped ]' 120 || fail AC7 "the answer never finished (status: $(status))"
pane_text "$oid" | grep -qi "hi\|hello" || { pane_text "$oid" >&2; fail AC7 "no answer in the pane"; }
ev "(rsr/agent-sessions--terminal-send (get-buffer \"$buf\") \"/exit\")" >/dev/null
wait_for 'pane_text "$oid" | grep -qE "^[^a-zA-Z]*[❯%$] *$|Goodbye|Resume this session"' 20 || true
pass AC7
