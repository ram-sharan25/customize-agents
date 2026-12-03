#!/bin/bash
# AC1: a new terminal shows in a live pane; what is typed runs and draws.
. "$(dirname "$0")/lib.sh"
keel_begin AC1
ev "(rsr/agent-sessions--create-terminal \"$keel_dir/repo\")" >/dev/null || fail AC1 "create-terminal failed"
wait_for '[ "$(keel_alive)" = 1 ]' 10 || fail AC1 "owner has no live terminal"
id=$(keel_ids | head -1)
size="$(keel_rows "$id") $(keel_cols "$id")"
sleep 1.5   # the login shell's prompt
buf=$(ev "(buffer-name (rsr/agent-keel--buffer-for-owner-id \"$id\"))" | tr -d '"')
ev "(rsr/agent-sessions--terminal-send (get-buffer \"$buf\") \"stty size\")" >/dev/null
ev "(rsr/agent-sessions--terminal-send (get-buffer \"$buf\") \"echo hi\")" >/dev/null
wait_for 'pane_text "$id" | grep -q "^hi"' 10 || { pane_text "$id" >&2; fail AC1 "echo hi did not draw"; }
# stty prints "rows cols": the owner's size, and that is the pane's window's.
pane_text "$id" | grep -q "^$size\$" || { pane_text "$id" >&2; fail AC1 "stty size is not '$size'"; }
win=$(win_size "$buf")
[ "$win" = "$size" ] || fail AC1 "the terminal is $size, its window $win"
pass AC1
