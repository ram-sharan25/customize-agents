#!/bin/bash
# AC10: starts at login, dashboard half.  The test owner runs as the launchd
# job dev.stillness.keel-test (the only job this harness loads, from the
# scratch directory, booted out at the end); `launchctl kickstart -k' restarts
# it; it is back within seconds with a new instance id and the test Emacs's sync
# marks its old terminals gone, with no error in *Messages*.
. "$(dirname "$0")/lib.sh"
keel_dir >/dev/null
echo "AC10: dir $keel_dir"
tmux_snapshot_start
ac10_cleanup() {
  for id in $(keel_ids 2>/dev/null); do keel kill --forget "$id" >/dev/null 2>&1; done
  bash "$KEEL_SRC/scripts/test-owner.sh" stop --launchd "$keel_dir" >/dev/null 2>&1
  emacs_stop >/dev/null 2>&1
}
trap ac10_cleanup EXIT
ac10_fail() { echo "AC10: FAIL $1"; exit 1; }
# test-owner.sh would run cargo in the owner's repository when the binary is stale
[ -z "$(find "$KEEL_SRC/src" "$KEEL_SRC/Cargo.toml" -newer "$KEEL_BIN" -print -quit)" ] \
  || ac10_fail "the release binary is older than the sources; test-owner.sh would build: ask for a build"
bash "$KEEL_SRC/scripts/test-owner.sh" start --launchd "$keel_dir" || ac10_fail "the launchd job did not start"
make_repo "$keel_dir/repo"
launchctl list | grep -q 'dev.stillness.keel-test' || ac10_fail "launchctl list does not show the job"
echo "AC10: launchctl list: $(launchctl list | grep 'dev.stillness.keel-test')"
emacs_start || ac10_fail "Emacs did not start"
for n in 1 2; do keel start --id lj$n --cwd "$keel_dir/repo" --size 100x30 -- /bin/sh -c 'sleep 300' >/dev/null || ac10_fail "start failed"; done
ev '(rsr/agent-keel--sync)' >/dev/null
for n in 1 2; do [ "$(ev "(and (rsr/agent-keel--buffer-for-owner-id \"lj$n\") t)")" = t ] || ac10_fail "no pane for lj$n"; done
before=$(keel list | sed -n 's/^instance //p')
msgs_before=$(ev '(with-current-buffer "*Messages*" (point-max))')
bash "$KEEL_SRC/scripts/test-owner.sh" kickstart
t0=$SECONDS; after=
for _ in $(seq 100); do
  after=$(keel list 2>/dev/null | sed -n 's/^instance //p') || true
  [ -n "$after" ] && [ "$after" != "$before" ] && break
  sleep 0.1
done
[ -n "$after" ] && [ "$after" != "$before" ] || ac10_fail "the instance did not change ($before -> $after)"
echo "AC10: back after $((SECONDS - t0)) s, instance $before -> $after"
[ "$(keel list | wc -l | tr -d ' ')" = 1 ] || ac10_fail "the restarted owner is not empty"
ev '(rsr/agent-keel--sync)' >/dev/null
for n in 1 2; do
  [ "$(ev "(format \"%s\" (buffer-local-value 'rsr/agent-keel--exit (rsr/agent-keel--buffer-for-owner-id \"lj$n\")))" | tr -d '"')" = gone ] \
    || ac10_fail "lj$n is not marked gone: $(ev "(format \"%s\" (buffer-local-value 'rsr/agent-keel--exit (rsr/agent-keel--buffer-for-owner-id \"lj$n\")))")"
done
new=$(ev "(with-current-buffer \"*Messages*\" (buffer-substring-no-properties $msgs_before (point-max)))")
echo "AC10: Messages since the restart: $new"
echo "$new" | grep -qiE 'error|failed|not reachable' && ac10_fail "an error in *Messages*: $new"
echo "$new" | grep -q 'keel restarted: 2 terminal(s) gone' || ac10_fail "no 'keel restarted: 2 terminal(s) gone' message"
trap - EXIT
ac10_cleanup
claude_config_check AC10
echo "AC10: PASS (user tmux not compared: the run starts nothing on it)"
case $keel_dir in */kt.*) rm -rf -- "$keel_dir" ;; esac
