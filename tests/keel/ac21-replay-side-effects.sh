#!/bin/bash
# AC21: replay without side effects.  A terminal whose program sent a desktop
# notification (OSC 777) and a clipboard write (OSC 52) is reattached: no second
# notification and the clipboard is unchanged.  Touches the real clipboard, so
# it is saved first and put back by the EXIT trap.
. "$(dirname "$0")/lib.sh"
saved=$(pbpaste)
trap 'printf "%s" "$saved" | pbcopy; keel_cleanup' EXIT
keel_begin AC21
trap 'printf "%s" "$saved" | pbcopy; keel_cleanup' EXIT
# The test Emacs counts notifications from the start.
ev "(progn (defvar keel-test-notified 0) (setq ghostel-enable-osc52 t)
           (setq ghostel-notification-functions (list (lambda (&rest _) (setq keel-test-notified (1+ keel-test-notified)))))
           t)" >/dev/null
keel start --id osc1 --cwd "$keel_dir/repo" --size 100x30 -- /bin/sh -c \
  'printf "\033]777;notify;T;B\a\033]52;c;%s\a" "$(printf hi | base64)"; echo printed-osc; sleep 300' >/dev/null || fail AC21 "start failed"
sleep 1
known="keel-test-clipboard-$$"
printf '%s' "$known" | pbcopy
ev '(rsr/agent-keel--sync)' >/dev/null     # first pane: the replay carries both sequences
wait_for 'pane_text osc1 | grep -q printed-osc' 10 || fail AC21 "no pane or no output"
sleep 1
printf '%s' "$known" | pbcopy
ev "(setq keel-test-notified 0 kill-ring (list \"$known\"))" >/dev/null
detach_pane osc1 || fail AC21 "no pane after the detach"
wait_for 'pane_text osc1 | grep -q printed-osc' 10 || fail AC21 "the reattached pane is empty"
sleep 1
n=$(ev 'keel-test-notified')
[ "$n" = 0 ] || fail AC21 "a notification fired on reattach (count $n)"
[ "$(pbpaste)" = "$known" ] || fail AC21 "the clipboard changed on reattach"
# the terminal Emacs has no system clipboard: OSC 52 lands in the kill ring
[ "$(ev '(car kill-ring)' | tr -d '"')" = "$known" ] || fail AC21 "the kill ring changed on reattach: $(ev '(car kill-ring)')"
echo "AC21: notified=$n, clipboard unchanged"
# The check has teeth only if a live clipboard write does reach the clipboard
# in this Emacs (OSC 52 is switched on globally above).  A pane never fires
# ghostel-notification-functions, live or replayed: the adapter sets it to nil
# in every pane (agent-sessions-keel.el, rsr/agent-keel-attach), so the
# notification half is true by that setting, and is reported as such.
keel start --id live1 --cwd "$keel_dir/repo" --size 100x30 -- /bin/sh >/dev/null || fail AC21 "start failed"
ev '(rsr/agent-keel--sync)' >/dev/null
wait_for 'pane_text live1 | grep -q .' 10
[ "$(ev "(buffer-local-value 'ghostel-notification-functions (rsr/agent-keel--buffer-for-owner-id \"live1\"))")" = nil ] \
  && echo "AC21: NOTE panes have ghostel-notification-functions nil buffer-locally, live and replayed: the notification half holds by that setting"
keel write live1 "printf '\\033]52;c;%s\\a' \$(printf live-clip | base64)" >/dev/null
wait_for '[ "$(ev "(car kill-ring)" | tr -d "\"")" = live-clip ]' 10 || fail AC21 "a live OSC 52 did not reach the kill ring here: the unchanged clipboard above proves nothing"
printf '%s' "$saved" | pbcopy
pass AC21
