#!/bin/bash
# AC3: resizing the Emacs window resizes the terminal.
. "$(dirname "$0")/lib.sh"
keel_begin AC3
ev "(rsr/agent-sessions--create-terminal \"$keel_dir/repo\")" >/dev/null || fail AC3 "create-terminal failed"
wait_for '[ "$(keel_alive)" = 1 ]' 10 || fail AC3 "no live terminal"
id=$(keel_ids | head -1)
buf=$(ev "(buffer-name (rsr/agent-keel--buffer-for-owner-id \"$id\"))" | tr -d '"')
sleep 1.5
if [ -n "${KEEL_TEST_GUI:-}" ]; then
  # A graphical frame starts at about 80 columns, the pane beside the
  # dashboard: make it wider, and the pane's columns must follow.
  before=$(keel_cols "$id")
  ev "(progn (set-frame-size (selected-frame) 160 40) t)" >/dev/null || fail AC3 "set-frame-size failed"
  wait_for '[ "$(keel_cols "$id")" != "$before" ]' 10 \
    || fail AC3 "the owner's size did not change from $before columns: $(keel list)"
else
  scrub tmux -L "$KEEL_TMUX_SOCKET" resize-window -t e -x 100 -y 30 || fail AC3 "resize-window failed"
  # the owner's size follows the pane's window
  wait_for '[ "$(keel_cols "$id")" -lt 100 ] && [ "$(keel_cols "$id")" -gt 50 ]' 10 \
    || fail AC3 "the owner's size did not change: $(keel list)"
fi
# ...and is exactly the window's, not merely another size.
wait_for '[ "$(keel_rows "$id") $(keel_cols "$id")" = "$(win_size "$buf")" ]' 10 \
  || fail AC3 "the terminal is $(keel_rows "$id") $(keel_cols "$id"), its window $(win_size "$buf")"
rows=$(keel_rows "$id"); cols=$(keel_cols "$id")
ev "(rsr/agent-sessions--terminal-send (get-buffer \"$buf\") \"stty size\")" >/dev/null
wait_for 'pane_text "$id" | grep -q "^$rows $cols\$"' 10 || { pane_text "$id" >&2; fail AC3 "stty size in the pane is not '$rows $cols'"; }
pass AC3
