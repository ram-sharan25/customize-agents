#!/bin/bash
# AC6: input to a terminal with no pane runs; a pane attached later shows it.
. "$(dirname "$0")/lib.sh"
keel_begin AC6
keel start --id h1 --cwd "$keel_dir/repo" --size 100x30 -- /bin/sh >/dev/null || fail AC6 "keel start failed"
sleep 0.5
keel write h1 "echo hidden-ran-$$ > $keel_dir/marker" >/dev/null || fail AC6 "keel write failed"
wait_for "[ -f $keel_dir/marker ]" 5 || fail AC6 "the command did not run with no pane"
grep -q "hidden-ran-$$" "$keel_dir/marker" || fail AC6 "marker has the wrong content"
keel write h1 "echo hello-from-hidden" >/dev/null
sleep 0.5
ev '(rsr/agent-keel-adopt-all)' >/dev/null
wait_for '[ "$(ev "(and (rsr/agent-keel--buffer-for-owner-id \"h1\") t)")" = t ]' 10 || fail AC6 "attaching to the hidden terminal made no pane"
wait_for 'pane_text h1 | grep -q "hello-from-hidden"' 10 || { pane_text h1 >&2; fail AC6 "the pane does not show what ran while hidden"; }
pass AC6
