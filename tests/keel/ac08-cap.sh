# AC8: the cap.  A local flood (a perl loop printing numbered text, no agent of
# any kind) streams into a shell pane under the test owner for AC8_MINUTES
# (default 30) at AC8_KIB_PER_S KiB/s (default 256); every 30 s the owner's
# memory and the file's size are sampled (ps, stat); at the end they must be
# under the documented caps (replay <= KEEL_TAIL_MAX + 4096, file <=
# KEEL_FILE_MAX + KEEL_TAIL_MAX, owner memory grown by less than 32 MiB from the
# second sample), and a pane attached at the end shows the same last 20 lines as
# a pane attached from the start.  Then a mode: application cursor keys set at
# the start of a flood past the cap are still on for a pane attached after it.
#
# The flood is on the normal screen, so the file and the replay are bytes that
# the cap has to cut: at the default rate one minute already passes
# KEEL_FILE_MAX.  An earlier version drove a real Claude to write essays; it
# published artifacts on the user's account, so this script starts no agent.
# AC8_MINUTES=1 for a short check.
. "$(dirname "$0")/lib.sh"
MINUTES=${AC8_MINUTES:-30}
export KEEL_TAIL_MAX=${KEEL_TAIL_MAX:-4194304} KEEL_FILE_MAX=${KEEL_FILE_MAX:-8388608}
keel_begin AC8
owner=$(cat "$keel_dir/owner.pid")
raw() { echo "$keel_dir/state/terminals/$1.raw"; }
size() { stat -f %z "$(raw "$1")" 2>/dev/null || echo 0; }

# A shell pane (the adapter gives the terminal its environment), then the flood
# in it.  The pane stays attached throughout: it is the reference for the late pane.
new_shell "$KEEL_PROJECT" || fail AC8 "no shell"
soak=$oid
cat > "$keel_dir/flood.pl" <<'PERL'
use Time::HiRes qw(time sleep);
$| = 1;
my ($secs, $kib) = @ARGV;
my $end = time + $secs;
my $line = 'x' x 70;
my $i = 0;
while (time < $end) {
  # about $kib KiB per second, in 100 ms ticks of 80-byte lines
  for (1 .. int($kib * 1024 / 10 / 80)) { printf "%09d %s\n", ++$i, $line; }
  sleep 0.1;
}
PERL
pane_run "$buf" "perl $keel_dir/flood.pl $((MINUTES * 60)) ${AC8_KIB_PER_S:-256}; echo AC8-FLOOD-DONE"
wait_for '[ "$(size $soak)" -gt 65536 ]' 30 || { pane_text "$soak" >&2; fail AC8 "the flood did not start"; }
echo "seconds,rss_kib,file_bytes" > "$keel_dir/soak.csv"
end=$((SECONDS + MINUTES * 60)); i=0
while [ $SECONDS -lt $end ]; do
  kill -0 "$owner" 2>/dev/null || fail AC8 "the owner died"
  echo "$((i * 30)),$(ps -o rss= -p "$owner" | tr -d ' '),$(size $soak)" >> "$keel_dir/soak.csv"
  i=$((i + 1)); sleep 30
done
echo "$((i * 30)),$(ps -o rss= -p "$owner" | tr -d ' '),$(size $soak)" >> "$keel_dir/soak.csv"
cat "$keel_dir/soak.csv"
# let the flood finish: the file stops growing once the shell prompt is back
wait_for 'pane_text "$soak" | grep -qxE "AC8-FLOOD-DONE *"' 120 || { pane_text "$soak" >&2; fail AC8 "the flood did not end"; }
prev=-1; for _ in $(seq 60); do cur=$(size $soak); [ "$cur" = "$prev" ] && break; prev=$cur; sleep 2; done

# the flood must have written past the cap, or the cap checks pass vacuously
# (each flood line is 80 bytes and starts with its number)
lines=$(pane_text "$soak" | sed -n 's/^\([0-9]\{9\}\) x.*/\1/p' | tail -n 1 | sed 's/^0*//')
[ -n "$lines" ] && [ $((lines * 80)) -gt $((KEEL_FILE_MAX + KEEL_TAIL_MAX)) ] \
  || fail AC8 "the flood wrote ${lines:-?} lines (80 B each), not past the cap $((KEEL_FILE_MAX + KEEL_TAIL_MAX)): the cap was never reached"
echo "AC8: the flood wrote $((lines * 80)) B, past the cap $((KEEL_FILE_MAX + KEEL_TAIL_MAX))"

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
