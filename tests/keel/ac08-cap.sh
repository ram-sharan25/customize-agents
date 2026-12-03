#!/bin/bash
# AC8: the cap.  A real Claude streams essays for AC8_MINUTES (default 30) in a
# terminal under the test owner; every 30 s the owner's memory and the file's
# size are sampled (ps, stat); at the end they must be under the documented
# caps (replay <= KEEL_TAIL_MAX + 4096, file <= KEEL_FILE_MAX + KEEL_TAIL_MAX,
# owner memory grown by less than 32 MiB from the second sample), and a pane
# attached at the end shows the same last 20 lines as a pane attached from the
# start.  Then a mode: application cursor keys set at the start of a flood past the cap
# are still on for a pane attached after it.
#
# Claude draws in the alternate screen, which the owner keeps as a screen and not
# as bytes (the full-screen rule): the file and the replay stay small however
# much it streams; the check is that they do, and that the owner does not grow.
#
# This is the Task 14 soak's claude mode, rebuilt on this harness: the soak's
# own claude would start in a fresh directory (an entry in ~/.claude.json for
# every run); this one starts in $KEEL_PROJECT.  A conversation on the user's
# account, ended by the clean-up.  AC8_MINUTES=3 for a short check.
. "$(dirname "$0")/lib.sh"
MINUTES=${AC8_MINUTES:-30}
export KEEL_TAIL_MAX=${KEEL_TAIL_MAX:-4194304} KEEL_FILE_MAX=${KEEL_FILE_MAX:-8388608}
keel_begin AC8
owner=$(cat "$keel_dir/owner.pid")
raw() { echo "$keel_dir/state/terminals/$1.raw"; }
size() { stat -f %z "$(raw "$1")" 2>/dev/null || echo 0; }

# A shell pane (the adapter gives the terminal its environment), then claude in it.
# The pane stays attached throughout: it is the reference for the late pane.
new_shell "$KEEL_PROJECT" || fail AC8 "no shell"
soak=$oid
pane_run "$buf" claude
wait_for 'pane_text "$soak" | grep -qi "trust\|shift+tab\|Try \"how"' 60 || { pane_text "$soak" >&2; fail AC8 "claude did not draw"; }
pane_text "$soak" | grep -qi "trust this\|Do you trust" && fail AC8 "claude asks to trust $KEEL_PROJECT: run AC7 once first"
sleep 8
echo "seconds,rss_kib,file_bytes" > "$keel_dir/soak.csv"
topics=(printing-press steam-engine telegraph radio transistor internet lighthouse canal railway aqueduct windmill clock compass loom plow)
n=0
end=$((SECONDS + MINUTES * 60)); next_prompt=0; i=0
while [ $SECONDS -lt $end ]; do
  kill -0 "$owner" 2>/dev/null || fail AC8 "the owner died"
  if [ $SECONDS -ge $next_prompt ]; then
    # the text, then Enter apart: Claude's composer drops an Enter that arrives with a paste
    keel write --raw "$soak" "Write a 2500 word essay on the history of the ${topics[$((n % ${#topics[@]}))]}, with a heading for each century" >/dev/null
    sleep 1; keel write --raw "$soak" $'\r' >/dev/null
    n=$((n + 1)); next_prompt=$((SECONDS + 120))
  fi
  echo "$((i * 30)),$(ps -o rss= -p "$owner" | tr -d ' '),$(size $soak)" >> "$keel_dir/soak.csv"
  i=$((i + 1)); sleep 30
done
echo "$((i * 30)),$(ps -o rss= -p "$owner" | tr -d ' '),$(size $soak)" >> "$keel_dir/soak.csv"
cat "$keel_dir/soak.csv"
# let the last essay finish: the screen is quiet when the file stops growing
prev=-1; for _ in $(seq 60); do cur=$(size $soak); [ "$cur" = "$prev" ] && break; prev=$cur; sleep 5; done

replay=$(keel attach --replay-only $soak | wc -c | tr -d ' ')
file=$(size $soak)
first=$(sed -n 3p "$keel_dir/soak.csv" | cut -d, -f2); last=$(tail -n 1 "$keel_dir/soak.csv" | cut -d, -f2)
growth=$((last - first))
echo "AC8: replay ${replay}B (cap $((KEEL_TAIL_MAX + 4096))), file ${file}B (cap $((KEEL_FILE_MAX + KEEL_TAIL_MAX))), owner RSS growth ${growth} KiB (limit 32768; $first -> $last)"
[ "$replay" -le $((KEEL_TAIL_MAX + 4096)) ] || fail AC8 "replay over the cap"
[ "$file" -le $((KEEL_FILE_MAX + KEEL_TAIL_MAX)) ] || fail AC8 "file over the cap"
[ "$growth" -lt 32768 ] || fail AC8 "owner memory grew ${growth} KiB"
[ "$replay" -gt 0 ] || fail AC8 "empty replay"

# the late pane against the reference pane
ev "(rsr/agent-keel-attach \"$soak\" nil \"late8\")" >/dev/null
sleep 3
ref=$(pane_text $soak); late=$(pane_text late8)
[ "$ref" = "$late" ] || { diff <(echo "$ref") <(echo "$late") >&2; fail AC8 "the late pane's last 20 lines differ from the reference pane's"; }
echo "AC8: the late pane equals the reference pane (last 20 lines)"

# the mode carried across the cut: application cursor keys switched on at the
# start of a flood past the cap (on the normal screen: the alternate screen is
# kept as a screen, not as bytes); a late pane sends Up, and `cat -v' shows
# ^[OA when the mode is on, ^[[A when it is off.
keel start --id modes8 --cwd "$keel_dir/repo" --size 100x30 -- /bin/sh -c \
  'printf "\033[?1h"; perl -e "\$|=1; for (\$i=1;\$i<=90000;\$i++){printf qq(%09d %s\n),\$i,q(x) x 70}"; exec cat -v' >/dev/null || fail AC8 "start modes8 failed"
wait_for '[ "$(size modes8)" -gt $((KEEL_TAIL_MAX + 1048576)) ]' 60 || { keel list >&2; fail AC8 "the flood did not pass the cap (file $(size modes8))"; }
ev "(rsr/agent-keel-attach \"modes8\" nil \"modes-late\")" >/dev/null
sleep 3
ev '(with-current-buffer "modes-late" (ghostel-send-key "up") t)' >/dev/null
wait_for 'pane_text modes8 | grep -qF "^[OA" || pane_text modes8 | grep -qF "^[[A"' 10 || fail AC8 "no Up reached cat -v"
pane_text modes8 | grep -qF '^[OA' || fail AC8 "Up from the late pane was sent as ^[[A: application cursor keys did not carry across the cut"
echo "AC8: application cursor keys carried across a flood of $(size modes8) bytes"
pass AC8
