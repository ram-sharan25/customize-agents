#!/bin/bash
# AC2: Emacs crashes; the program keeps running; the new Emacs shows the screen
# with no tick missing or doubled, and the replay is quick.
. "$(dirname "$0")/lib.sh"
keel_begin AC2
keel start --id tick1 --cwd "$keel_dir/repo" --size 100x30 -- \
  /bin/sh -c 'i=0; while :; do i=$((i+1)); echo "tick $i"; sleep 0.2; done' >/dev/null \
  || fail AC2 "keel start failed"
ev '(rsr/agent-keel-reattach)' >/dev/null
wait_for '[ "$(ev "(and (rsr/agent-keel--buffer-for-owner-id \"tick1\") t)")" = t ]' 10 || fail AC2 "no pane before the crash"
sleep 3
pid=$(keel_pid tick1)
emacs_crash
sleep 1
kill -0 "$pid" 2>/dev/null && ps -p "$pid" >/dev/null || fail AC2 "the loop (pid $pid) died with Emacs"
sleep 1
emacs_start || fail AC2 "second Emacs did not start"
wait_for '[ "$(ev "(and (rsr/agent-keel--buffer-for-owner-id \"tick1\") t)")" = t ]' 15 || fail AC2 "no pane after restart"
sleep 1
out=$(ev "(let ((b (rsr/agent-keel--buffer-for-owner-id \"tick1\")))
  (rsr/agent-keel-sync-screen b)
  (with-current-buffer b
    (let* ((txt (buffer-substring-no-properties (point-min) (point-max))) (nums nil) (p 0) (gaps 0) (prev nil))
      (while (string-match \"tick \\\\([0-9]+\\\\)\" txt p) (push (string-to-number (match-string 1 txt)) nums) (setq p (match-end 0)))
      (setq nums (nreverse nums))
      (dolist (n nums) (when (and prev (/= n (1+ prev))) (setq gaps (1+ gaps))) (setq prev n))
      (format \"first %d last %d count %d breaks %d replay %.3f\" (car nums) prev (length nums) gaps
              (- rsr/agent-keel--replayed-at rsr/agent-keel--attached-at)))))")
echo "$out"
echo "$out" | grep -q "breaks 0" || fail AC2 "ticks have a gap or a repeat: $out"
first=$(echo "$out" | sed -n 's/.*first \([0-9]*\).*/\1/p')
[ "${first:-99}" -le 2 ] || fail AC2 "the replay does not start at the first tick: $out"
count=$(echo "$out" | sed -n 's/.*count \([0-9]*\).*/\1/p')
[ "${count:-0}" -ge 20 ] || fail AC2 "too few ticks ($count) shown after the restart"
replay=$(echo "$out" | sed -n 's/.*replay \([0-9.]*\)".*/\1/p;s/.*replay \([0-9.]*\)$/\1/p')
awk -v r="${replay:-9}" 'BEGIN{exit !(r < 0.5)}' || fail AC2 "replay took ${replay}s"
pass AC2
