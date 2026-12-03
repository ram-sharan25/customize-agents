#!/bin/bash
# AC13: a client that is not Emacs (the owner's own CLI) performs all six verbs;
# two viewers of different sizes on one terminal: the size of the one that
# typed last wins.  No Emacs: the test owner only.
. "$(dirname "$0")/lib.sh"
keel_dir >/dev/null
echo "AC13: dir $keel_dir"
trap 'keel_cleanup' EXIT
owner_start || fail AC13 "owner did not start"
make_repo "$keel_dir/repo"

keel start --id p1 --cwd "$keel_dir/repo" --size 80x24 -- /bin/sh >/dev/null || fail AC13 "start failed"
keel list | grep -q '^p1 alive 80x24' || fail AC13 "list does not show p1 at 80x24: $(keel list)"
sleep 0.5
keel write p1 'echo six-verbs-$((6*7))' >/dev/null || fail AC13 "write failed"
sleep 0.5
keel attach --replay-only p1 | grep -aq 'six-verbs-42' || fail AC13 "attach --replay-only does not show the output"

# Two viewers, two sizes.  Each "types" by resizing the terminal to its own
# window and then writing; both lines of `stty size` must be the last typer's.
sz() { keel resize p1 "$1" "$2" >/dev/null; keel write p1 "stty size > $keel_dir/size.$3" >/dev/null; wait_for "[ -s $keel_dir/size.$3 ]" 5; }
sz 100 30 a || fail AC13 "viewer a: no stty output"
sz 60 20 b  || fail AC13 "viewer b: no stty output"
[ "$(cat "$keel_dir/size.a")" = "30 100" ] || fail AC13 "viewer a saw $(cat "$keel_dir/size.a")"
[ "$(cat "$keel_dir/size.b")" = "20 60" ]  || fail AC13 "viewer b saw $(cat "$keel_dir/size.b")"
# a types again after b: its size is the one now
rm -f "$keel_dir/size.c"; sz 100 30 c || fail AC13 "viewer a again: no stty output"
[ "$(cat "$keel_dir/size.c")" = "30 100" ] || fail AC13 "the last typer's size did not win: $(cat "$keel_dir/size.c")"
# a second terminal, to show the sizes are per terminal
keel start --id p2 --cwd "$keel_dir/repo" --size 50x10 -- /bin/sh >/dev/null || fail AC13 "second start failed"
keel list | grep -q '^p2 alive 50x10' || fail AC13 "p2 was resized by p1"

keel kill p1 >/dev/null || fail AC13 "kill failed"
wait_for 'keel list | grep -q "^p1 ended"' 5 || fail AC13 "p1 did not end"
keel kill --forget p1 >/dev/null || fail AC13 "kill --forget failed"
keel list | grep -q '^p1 ' && fail AC13 "p1 still listed after forget"
echo "AC13: PASS (six verbs by the CLI; sizes $(cat "$keel_dir/size.a" "$keel_dir/size.b" "$keel_dir/size.c" | tr '\n' ',') )"
keel_cleanup; trap - EXIT
[ -z "${keel_dir_made:-}" ] || case $keel_dir in */kt.*) rm -rf -- "$keel_dir" ;; esac
