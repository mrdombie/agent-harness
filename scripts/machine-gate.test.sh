#!/usr/bin/env bash
# machine-gate.test.sh — heavy local work waits for the machine.
#
# Two halves. The gate itself: it holds above the load ceiling and re-checks,
# it never fails, it lets at most N gate runs go at once, and it frees a slot
# whose holder died. Then the CALL SITES: every skill that starts heavy work
# carries a bash block that calls the gate, and this suite RUNS that block from
# the skill file at a load of 99 and asserts nothing started. Delete the call
# from any one skill and its row goes red — the block either vanishes (not
# found) or runs its work straight through (it did not wait).
set -uo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/tests/lib/suite.sh" || exit 1
for _gv in $(env | sed -n 's/^\(GIT_[A-Z_]*\)=.*/\1/p'); do unset "$_gv"; done

KIT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SUT="$KIT/scripts/machine-gate.sh"
[ -f "$SUT" ] || { echo "missing $SUT"; exit 2; }

PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); echo "  ok   — $1"; }
fail() { FAIL=$((FAIL+1)); echo "  FAIL — $1"; }

T=$(cd "$(mktemp -d)" && pwd -P)
PIDS=()
cleanup() { for p in "${PIDS[@]:-}"; do [ -n "$p" ] && kill "$p" 2>/dev/null; done; rm -rf "$T"; }
on_exit_keep_status cleanup

# Never the machine's own slots, load, config or plugin env.
# SWARM_IDLE=90 by default so the load tests below test the load alone.
# A wait that ran out of time keeps its place; here each case stands alone, so that place goes stale at once.
export MACHINE_GATE_WAIT_STALE=0
export HARNESS_GATE_SLOT_DIR="$T/slots" MACHINE_GATE_POLL=0 SWARM_MAX_LOAD=32 HARNESS_GATE_SLOTS=2
export HARNESS_CFG_PATH="$T/none.json" SWARM_IDLE=90 SWARM_IDLE_CACHE="$T/idle-cache"
# Memory to spare by default, so the CPU and load tests test those alone.
export SWARM_FREE_MEM_PCT=60 SWARM_SWAP_PCT=0
unset SWARM_LOAD SWARM_LOAD_FILE SWARM_IDLE_FILE SWARM_MIN_CPU_IDLE SWARM_CORES MACHINE_GATE_MAX_WAIT HARNESS_CFG CLAUDE_PLUGIN_ROOT 2>/dev/null
unset SWARM_FREE_MEM_PCT_FILE SWARM_SWAP_PCT_FILE SWARM_MIN_FREE_MEM_PCT SWARM_MAX_SWAP_PCT SWARM_SWAP_COUNTS_BELOW SWARM_MEM_OS 2>/dev/null
LOADSH="$KIT/swarm/load.sh"
TOPFIX="$KIT/swarm/tests/fixtures/top-macos.txt"

echo "--- busy is cpu idle under the floor ---"
out=$(SWARM_IDLE=9 SWARM_LOAD=5 bash "$SUT" wait --max 1 2>&1); rc=$?
[ "$rc" = 75 ] && ok "idle 9% under a 15% floor is busy (75)" || fail "idle 9%: rc $rc"
printf '%s' "$out" | grep -q 'machine busy (cpu idle 9%, floor 15%), waiting' && ok "the busy line names idle and floor" || fail "busy line: $out"
out=$(SWARM_IDLE=15 SWARM_LOAD=5 bash "$SUT" wait --max 1 2>&1); rc=$?
[ "$rc" = 0 ] && [ -z "$out" ] && ok "idle at the floor goes ahead" || fail "idle 15%: rc $rc $out"
out=$(SWARM_IDLE=41 SWARM_LOAD=60 SWARM_CORES=10 env -u SWARM_MAX_LOAD bash "$SUT" wait --max 1 2>&1); rc=$?
[ "$rc" = 0 ] && ok "the measured case: 41% idle at load 60 on 10 cores goes ahead" || fail "41% idle, load 60: rc $rc $out"
rm -f "$T/ran"
SWARM_IDLE=3 SWARM_LOAD=1 bash "$SUT" run --max 1 -- touch "$T/ran" >/dev/null 2>&1; rc=$?
[ "$rc" = 75 ] && [ ! -e "$T/ran" ] && ok "run under the idle floor starts nothing" || fail "rc $rc ran=$([ -e "$T/ran" ] && echo yes || echo no)"
out=$(SWARM_IDLE=20 SWARM_MIN_CPU_IDLE=30 SWARM_LOAD=1 bash "$SUT" wait --max 1 2>&1); rc=$?
[ "$rc" = 75 ] && printf '%s' "$out" | grep -q 'floor 30%' && ok "SWARM_MIN_CPU_IDLE moves the floor" || fail "rc $rc $out"

echo "--- the idle falls back while it waits: it goes ahead on its own ---"
echo 2 > "$T/idle"; rm -f "$T/ran" "$T/idle.rc"
( SWARM_IDLE_FILE="$T/idle" SWARM_LOAD=1 MACHINE_GATE_POLL=1 bash "$SUT" run -- touch "$T/ran" > "$T/idle.out" 2>&1; echo $? > "$T/idle.rc" ) &
PIDS+=($!)
sleep 2
[ ! -e "$T/ran" ] && ok "held while idle is 2%" || fail "ran while busy"
echo 60 > "$T/idle"
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -f "$T/idle.rc" ] && break; sleep 1; done
[ -e "$T/ran" ] && ok "ran once idle rose" || fail "never ran: $(cat "$T/idle.out")"
grep -q 'machine clear (cpu idle 60%, load 1), going ahead' "$T/idle.out" && ok "and said what it read" || fail "no clear line: $(cat "$T/idle.out")"

echo "--- memory under the floor or swap nearly full holds a heavy command and says why; with memory to spare it runs ---"
rm -f "$T/ran"
out=$(SWARM_IDLE=80 SWARM_LOAD=1 SWARM_FREE_MEM_PCT=5 SWARM_SWAP_PCT=20 bash "$SUT" run --max 1 -- touch "$T/ran" 2>&1); rc=$?
[ "$rc" = 75 ] && [ ! -e "$T/ran" ] && ok "5% free memory holds the command (75, nothing ran)" || fail "5% free: rc $rc ran=$([ -e "$T/ran" ] && echo yes || echo no)"
printf '%s' "$out" | grep -q 'machine busy (free memory 5%, floor 10%)' && ok "the busy line names free memory and its floor" || fail "free-memory line: $out"
out=$(SWARM_IDLE=80 SWARM_LOAD=1 SWARM_FREE_MEM_PCT=20 SWARM_SWAP_PCT=97 bash "$SUT" run --max 1 -- touch "$T/ran" 2>&1); rc=$?
[ "$rc" = 75 ] && [ ! -e "$T/ran" ] && printf '%s' "$out" | grep -q 'swap 97% used, limit 90%' && ok "20% free with swap 97% holds and names the swap" || fail "swap 97%: rc $rc $out"
out=$(SWARM_IDLE=80 SWARM_LOAD=1 SWARM_FREE_MEM_PCT=60 SWARM_SWAP_PCT=10 bash "$SUT" run --max 1 -- touch "$T/ran" 2>&1); rc=$?
[ "$rc" = 0 ] && [ -e "$T/ran" ] && ! printf '%s' "$out" | grep -q busy && ok "60% free, swap 10%: runs, no busy printed" || fail "60% free: rc $rc $out"
rm -f "$T/ran"
out=$(SWARM_IDLE=80 SWARM_LOAD=1 SWARM_MEM_OS=none bash -c 'unset SWARM_FREE_MEM_PCT SWARM_SWAP_PCT; exec bash "$@"' _ "$SUT" run --max 1 -- touch "$T/ran" 2>&1); rc=$?
[ "$rc" = 0 ] && [ -e "$T/ran" ] && ok "no memory reading at all counts as clear and runs" || fail "unread memory: rc $rc $out"
echo 5 > "$T/mem-pct"; rm -f "$T/ran"
printf '#!/usr/bin/env bash\necho 60 > "%s"\n' "$T/mem-pct" > "$T/mem-raise"; chmod +x "$T/mem-raise"
out=$(SWARM_IDLE=80 SWARM_LOAD=1 SWARM_FREE_MEM_PCT_FILE="$T/mem-pct" SWARM_SWAP_PCT=0 MACHINE_GATE_ON_WAIT="$T/mem-raise" bash "$SUT" run --max 5 -- touch "$T/ran" 2>&1); rc=$?
[ "$rc" = 0 ] && [ -e "$T/ran" ] && printf '%s' "$out" | grep -q 'machine clear' && ok "memory back over the floor while it waits: it goes ahead and says clear" || fail "memory fall: rc $rc $out"
mkdir -p "$T/mem"
cat > "$T/mem/sysctl-pct" <<'SH'
#!/usr/bin/env bash
case "$2" in
  kern.memorystatus_level) echo 7 ;;
  vm.swapusage) echo "total = 2048.00M  used = 1536.00M  free = 512.00M  (encrypted)" ;;
esac
SH
chmod +x "$T/mem/sysctl-pct"
got=$(env -u SWARM_FREE_MEM_PCT -u SWARM_SWAP_PCT SWARM_MEM_OS=Darwin SWARM_SYSCTL="$T/mem/sysctl-pct" bash -c '. "$1"; printf "%s %s" "$(swarm_free_mem_pct)" "$(swarm_swap_pct)"' _ "$LOADSH")
[ "$got" = "7 75" ] && ok "Darwin: memorystatus 7% free, 1.5 of 2 GB swap is 75%" || fail "Darwin pct read '$got'"
printf 'MemTotal:       1000 kB\nMemAvailable:    80 kB\nSwapTotal:         0 kB\nSwapFree:          0 kB\n' > "$T/mem/meminfo-pct"
got=$(env -u SWARM_FREE_MEM_PCT -u SWARM_SWAP_PCT SWARM_MEM_OS=Linux SWARM_MEMINFO="$T/mem/meminfo-pct" bash -c '. "$1"; printf "%s %s" "$(swarm_free_mem_pct)" "$(swarm_swap_pct)"' _ "$LOADSH")
[ "$got" = "8 0" ] && ok "Linux: 80 of 1000 kB available is 8%, no swap total reads 0%" || fail "Linux pct read '$got'"

echo "--- swap counts only while free memory is under 25% ---"
rm -f "$T/ran"
out=$(SWARM_IDLE=80 SWARM_LOAD=1 SWARM_FREE_MEM_PCT=40 SWARM_SWAP_PCT=97 bash "$SUT" run --max 1 -- touch "$T/ran" 2>&1); rc=$?
[ "$rc" = 0 ] && [ -e "$T/ran" ] && ok "40% free with 97% swap left from earlier runs" || fail "40% free, swap 97%: rc $rc $out"

echo "--- the memory thresholds come from harness.json swarm.minFreeMemPct / swarm.maxSwapPct ---"
printf '{"swarm":{"minFreeMemPct":30}}' > "$T/memcfg.json"
rm -f "$T/ran"
out=$(HARNESS_CFG_PATH="$T/memcfg.json" SWARM_IDLE=80 SWARM_LOAD=1 SWARM_FREE_MEM_PCT=25 SWARM_SWAP_PCT=0 bash "$SUT" run --max 1 -- touch "$T/ran" 2>&1); rc=$?
[ "$rc" = 75 ] && [ ! -e "$T/ran" ] && printf '%s' "$out" | grep -q 'free memory 25%, floor 30%' && ok "swarm.minFreeMemPct 30 holds at 25% free" || fail "config floor: rc $rc $out"
printf '{"swarm":{"maxSwapPct":50}}' > "$T/swapcfg.json"
out=$(HARNESS_CFG_PATH="$T/swapcfg.json" SWARM_IDLE=80 SWARM_LOAD=1 SWARM_FREE_MEM_PCT=20 SWARM_SWAP_PCT=60 bash "$SUT" wait --max 1 2>&1); rc=$?
[ "$rc" = 75 ] && printf '%s' "$out" | grep -q 'swap 60% used, limit 50%' && ok "swarm.maxSwapPct 50 holds at 60% swap" || fail "config swap: rc $rc $out"
out=$(SWARM_IDLE=80 SWARM_LOAD=1 SWARM_FREE_MEM_PCT=60 SWARM_SWAP_PCT=10 bash "$SUT" status 2>&1)
printf '%s' "$out" | grep -q 'free memory 60% (floor 10%) · swap 10% (limit 90%)' && ok "status names free memory and swap with their limits" || fail "status: $out"

echo "--- a memory threshold or reading that is not a whole number never reads as clear ---"
out=$(SWARM_MIN_FREE_MEM_PCT=12.5 SWARM_IDLE=80 SWARM_LOAD=1 SWARM_FREE_MEM_PCT=5 bash "$SUT" wait --max 1 2>&1); rc=$?
[ "$rc" = 75 ] && printf '%s' "$out" | grep -q 'free memory 5%, floor 10%' && ok "a floor of 12.5 falls back to 10 and holds at 5% free" || fail "floor 12.5: rc $rc $out"
out=$(SWARM_MAX_SWAP_PCT=abc SWARM_IDLE=80 SWARM_LOAD=1 SWARM_FREE_MEM_PCT=20 SWARM_SWAP_PCT=97 bash "$SUT" wait --max 1 2>&1); rc=$?
[ "$rc" = 75 ] && printf '%s' "$out" | grep -q 'swap 97% used, limit 90%' && ok "a swap limit of abc falls back to 90 and holds at 97%" || fail "swap abc: rc $rc $out"
printf '5\r\n' > "$T/mem-cr"
out=$(SWARM_FREE_MEM_PCT_FILE="$T/mem-cr" SWARM_IDLE=80 SWARM_LOAD=1 bash "$SUT" wait --max 1 2>&1); rc=$?
[ "$rc" = 75 ] && printf '%s' "$out" | grep -q 'free memory 5%, floor 10%' && ok "a seam reading of 5 with a CR holds as 5" || fail "seam 5\\r: rc $rc $out"

echo "--- after a memory wait the clear line carries the memory reading ---"
echo 5 > "$T/mem-pct"
out=$(SWARM_IDLE=80 SWARM_LOAD=1 SWARM_FREE_MEM_PCT_FILE="$T/mem-pct" SWARM_SWAP_PCT=3 MACHINE_GATE_ON_WAIT="$T/mem-raise" bash "$SUT" wait --max 5 2>&1); rc=$?
[ "$rc" = 0 ] && printf '%s' "$out" | grep -q 'machine clear (cpu idle 80%, load 1, free memory 60%, swap 3%), going ahead' && ok "the clear line names free memory and swap" || fail "clear line: rc $rc $out"

echo "--- a memory hold alone is bounded: past its limit it goes ahead and says so ---"
out=$(SWARM_MEM_MAX_WAIT_SEC=1 MACHINE_GATE_POLL=1 SWARM_IDLE=80 SWARM_LOAD=1 SWARM_FREE_MEM_PCT=5 bash "$SUT" wait --max 10 2>&1); rc=$?
[ "$rc" = 0 ] && printf '%s' "$out" | grep -q 'machine still out of memory after 1s (free memory 5%, floor 10%), going ahead' && ok "5% free for over 1s with a 1s bound goes ahead and says so" || fail "mem bound: rc $rc $out"
printf '{"swarm":{"memMaxWaitSec":1}}' > "$T/memwait.json"
out=$(HARNESS_CFG_PATH="$T/memwait.json" MACHINE_GATE_POLL=1 SWARM_IDLE=80 SWARM_LOAD=1 SWARM_FREE_MEM_PCT=5 bash "$SUT" wait --max 10 2>&1); rc=$?
[ "$rc" = 0 ] && ok "swarm.memMaxWaitSec 1 bounds the memory wait" || fail "mem bound config: rc $rc $out"
out=$(SWARM_MEM_MAX_WAIT_SEC=1 MACHINE_GATE_POLL=1 SWARM_IDLE=5 SWARM_LOAD=1 SWARM_FREE_MEM_PCT=5 bash "$SUT" wait --max 3 2>&1); rc=$?
[ "$rc" = 75 ] && ok "a busy CPU is still held past the memory bound" || fail "cpu past mem bound: rc $rc $out"

echo "--- the load average is only a runaway guard, at 20 x cores ---"
out=$(SWARM_IDLE=41 SWARM_LOAD=140 SWARM_CORES=10 env -u SWARM_MAX_LOAD bash "$SUT" wait --max 1 2>&1); rc=$?
[ "$rc" = 0 ] && ok "measured 2026-10-16: load 140 at 41% idle on 10 cores goes ahead" || fail "load 140: rc $rc $out"
out=$(SWARM_IDLE=90 SWARM_LOAD=201 SWARM_CORES=10 env -u SWARM_MAX_LOAD bash "$SUT" wait --max 1 2>&1); rc=$?
[ "$rc" = 75 ] && printf '%s' "$out" | grep -q 'machine busy (load 201, limit 200), waiting' && ok "load 201 over 20 x 10 cores is busy even at 90% idle" || fail "rc $rc $out"
out=$(SWARM_IDLE=90 SWARM_LOAD=200 SWARM_CORES=10 env -u SWARM_MAX_LOAD bash "$SUT" wait --max 1 2>&1); rc=$?
[ "$rc" = 0 ] && ok "load 200 at the guard goes ahead" || fail "rc $rc $out"

echo "--- real top output from macOS: the SECOND sample is the reading ---"
# Captured 2026-10-15 23:07 on the operator's machine: sample 1 says 0.0% idle,
# sample 2 says 0.57%. The first is not a measurement over the interval.
got=$(bash -c '. "$1"; swarm_parse_top_idle < "$2"' _ "$LOADSH" "$TOPFIX")
[ "$got" = 1 ] && ok "parsed 0.57% idle from the second sample as 1" || fail "parsed '$got' from $TOPFIX"
got=$(printf 'CPU usage: 50.10%% user, 8.90%% sys, 41.0%% idle \n' | bash -c '. "$1"; swarm_parse_top_idle' _ "$LOADSH")
[ "$got" = 41 ] && ok "41.0% idle reads 41" || fail "read '$got'"
got=$(printf 'nothing here\n' | bash -c '. "$1"; swarm_parse_top_idle' _ "$LOADSH"); rc=$?
[ "$rc" != 0 ] && [ -z "$got" ] && ok "no CPU usage line is no reading, not 0" || fail "rc $rc got '$got'"
got=$(bash -c '. "$1"; swarm_parse_stat_idle "cpu  100 0 100 700 100 0 0 0 0 0" "cpu  200 0 200 1300 200 0 0 0 0 0"' _ "$LOADSH")
[ "$got" = 78 ] && ok "/proc/stat: idle + iowait over the interval (78%)" || fail "stat parsed '$got'"

echo "--- free memory: what the kernel says is available, less swap in use ---"
# Measured 2026-10-16 on the operator's machine (32 GB): memorystatus 38%, 15.5 of
# 16 GB swap used. vm_stat's free + inactive called that 6 GB free.
got=$(bash -c '. "$1"; swarm_free_mem_calc $(( 34359738368 / 100 * 38 )) 16642998272' _ "$LOADSH")
[ "$got" = 0 ] && ok "with no total the swap always counts: 38% and 15.5 GB swapped reads 0" || fail "read '$got'"
got=$(bash -c '. "$1"; swarm_free_mem_calc 17179869184 0' _ "$LOADSH")
[ "$got" = 16 ] && ok "16 GB available and no swap reads 16" || fail "read '$got'"
got=$(printf 'total = 16384.00M  used = 14747.50M  free = 1636.50M  (encrypted)\n' | bash -c '. "$1"; swarm_parse_swapusage_used' _ "$LOADSH")
[ "$got" = 15463874560 ] && ok "vm.swapusage: the used figure in bytes" || fail "parsed '$got'"
got=$(printf 'nothing here\n' | bash -c '. "$1"; swarm_parse_swapusage_used' _ "$LOADSH"); rc=$?
[ "$rc" != 0 ] && [ -z "$got" ] && ok "no swap line is no reading, not 0" || fail "rc $rc got '$got'"
got=$(bash -c '. "$1"; swarm_free_mem_calc "" 0' _ "$LOADSH"); rc=$?
[ "$rc" != 0 ] && [ -z "$got" ] && ok "no available figure is no reading" || fail "rc $rc got '$got'"
got=$(SWARM_FREE_MEM_GB=12 bash -c '. "$1"; swarm_free_mem_gb' _ "$LOADSH")
[ "$got" = 12 ] && ok "SWARM_FREE_MEM_GB stands in for the reading" || fail "seam read '$got'"

echo "--- swap counts only while memory is tight ---"
# Measured 2026-10-19 on the operator's machine (32 GB): memorystatus 71%, 11.5 GB of
# swap left over from four days up. Counting it read 6 GB and held the builders back.
# A fake sysctl drives the real Darwin branch, so the call site is under test too.
mkdir -p "$T/mem"
fake_sysctl() { # <level> <memsize> <swap-used>
  cat > "$T/mem/sysctl" <<SH
#!/usr/bin/env bash
case "\$2" in
  kern.memorystatus_level) echo $1 ;;
  hw.memsize) echo $2 ;;
  vm.swapusage) echo "total = 12288.00M  used = $3  free = 0.00M  (encrypted)" ;;
esac
SH
  chmod +x "$T/mem/sysctl"
}
memgb() { env -u SWARM_FREE_MEM_GB -u SWARM_FREE_MEM_FILE "$@" bash -c '. "$1"; swarm_free_mem_gb' _ "$LOADSH"; }
fake_sysctl 71 34359738368 11776.00M
got=$(memgb SWARM_MEM_OS=Darwin SWARM_SYSCTL="$T/mem/sysctl")
[ "$got" = 22 ] && ok "Darwin 71% of 32 GB with 11.5 GB stale swap reads 22 GB, swap ignored" || fail "Darwin high level read '$got'"
fake_sysctl 20 34359738368 4096.00M
got=$(memgb SWARM_MEM_OS=Darwin SWARM_SYSCTL="$T/mem/sysctl")
[ "$got" = 2 ] && ok "Darwin 20% of 32 GB with 4 GB swap reads 2 GB, swap subtracted" || fail "Darwin low level read '$got'"
fake_sysctl 30 34359738368 4096.00M
got=$(memgb SWARM_MEM_OS=Darwin SWARM_SYSCTL="$T/mem/sysctl" SWARM_SWAP_COUNTS_BELOW=40)
[ "$got" = 5 ] && ok "SWARM_SWAP_COUNTS_BELOW=40 counts the swap at 30%" || fail "threshold seam read '$got'"
got=$(memgb SWARM_MEM_OS=Darwin SWARM_SYSCTL="$T/mem/sysctl")
[ "$got" = 9 ] && ok "the same 30% under the default 25 ignores the swap" || fail "default threshold read '$got'"
# /proc/meminfo, in kB: 32 GB total.
printf 'MemTotal:       33554432 kB\nMemFree:         1048576 kB\nMemAvailable:   23068672 kB\nSwapTotal:      16777216 kB\nSwapFree:        4718592 kB\n' > "$T/mem/meminfo-roomy"
got=$(memgb SWARM_MEM_OS=Linux SWARM_MEMINFO="$T/mem/meminfo-roomy")
[ "$got" = 22 ] && ok "Linux 22 of 32 GB available with 11.5 GB swap reads 22 GB, swap ignored" || fail "Linux roomy read '$got'"
printf 'MemTotal:       33554432 kB\nMemFree:          524288 kB\nMemAvailable:    6291456 kB\nSwapTotal:      16777216 kB\nSwapFree:       12582912 kB\n' > "$T/mem/meminfo-tight"
got=$(memgb SWARM_MEM_OS=Linux SWARM_MEMINFO="$T/mem/meminfo-tight")
[ "$got" = 2 ] && ok "Linux 6 of 32 GB available with 4 GB swap reads 2 GB, swap subtracted" || fail "Linux tight read '$got'"
printf 'MemAvailable:   23068672 kB\nSwapTotal:      16777216 kB\nSwapFree:        4718592 kB\n' > "$T/mem/meminfo-nototal"
got=$(memgb SWARM_MEM_OS=Linux SWARM_MEMINFO="$T/mem/meminfo-nototal")
[ "$got" = 10 ] && ok "Linux with no MemTotal counts the swap, never guesses roomy" || fail "Linux no-total read '$got'"
got=$(bash -c '. "$1"; swarm_free_mem_calc $(( 34359738368 / 100 * 71 )) 12348030976 34359738368' _ "$LOADSH")
[ "$got" = 22 ] && ok "calc: 71% available with a total ignores the swap" || fail "calc high read '$got'"
got=$(env -u SWARM_IDLE -u SWARM_IDLE_FILE bash -c '. "$1"; _swarm_sample_idle() { :; }; SWARM_IDLE_CACHE="$2/none/x" swarm_cpu_idle' _ "$LOADSH" "$T")
[ -z "$got" ] && ok "a CPU sample nobody could take is no reading, not 100" || fail "unread idle read '$got'"
now=$(date +%s); mkdir -p "$T/hc"; printf '%s 40\n%s 42\n%s 38\n' $((now-900)) $((now-600)) $((now-300)) > "$T/hc/idle.history"
got=$(env -u SWARM_IDLE -u SWARM_IDLE_FILE -u SWARM_IDLE_HISTORY bash -c '. "$1"; _swarm_sample_idle() { printf 5; }; SWARM_IDLE_CACHE="$2/hc/idle" swarm_cpu_idle_smoothed' _ "$LOADSH" "$T")
[ "$got" = "39 4" ] && ok "a real sample is kept beside the cache and the gate reads the median" || fail "smoothed read '$got'"
out=$(env -u SWARM_IDLE -u SWARM_IDLE_FILE -u SWARM_IDLE_HISTORY SWARM_LOAD=1 bash -c '. "$1"; _swarm_sample_idle() { printf 5; }; SWARM_IDLE_CACHE="$2/hc/idle" swarm_busy 15 50' _ "$LOADSH" "$T"); rc=$?
[ "$rc" = 1 ] && [ "$out" = "cpu idle 39% (median of 4), load 1" ] && ok "the hold floor reads the median too, not the 5% just taken" || fail "rc $rc '$out'"
out=$(SWARM_IDLE_FILE="$T/empty-idle" SWARM_LOAD=1 bash -c ': > "$SWARM_IDLE_FILE"; . "$1"; swarm_busy 15 50' _ "$LOADSH"); rc=$?
[ "$rc" = 1 ] && [ "$out" = "cpu idle unread, load 1" ] && ok "the gate still goes on an unread idle, and says unread" || fail "rc $rc '$out'"

echo "--- under the ceiling: no wait, nothing printed ---"
out=$(SWARM_LOAD=5 bash "$SUT" wait --max 1 2>&1); rc=$?
[ "$rc" = 0 ] && ok "wait returns 0" || fail "wait returned $rc"
[ -z "$out" ] && ok "and says nothing" || fail "printed: $out"

echo "--- over the ceiling: it says so, re-checks, and never fails ---"
out=$(SWARM_LOAD=99 bash "$SUT" wait --max 1 2>&1); rc=$?
[ "$rc" = 75 ] && ok "a wait that runs out is 75, not a failure" || fail "rc $rc"
printf '%s' "$out" | grep -q 'machine busy (load 99, limit 32), waiting' && ok "the busy line names load and limit" || fail "busy line missing: $out"
[ "$(printf '%s\n' "$out" | grep -c 'machine busy')" -ge 2 ] && ok "it re-checked" || fail "checked only once"

echo "--- run: above the ceiling the command does not start ---"
rm -f "$T/ran"
SWARM_LOAD=99 bash "$SUT" run --max 1 -- touch "$T/ran" >/dev/null 2>&1; rc=$?
[ "$rc" = 75 ] && ok "75" || fail "rc $rc"
[ ! -e "$T/ran" ] && ok "nothing ran" || fail "the command ran on a busy machine"

echo "--- the load falls while it waits: it goes ahead on its own ---"
echo 99 > "$T/load"; rm -f "$T/ran"
( SWARM_LOAD_FILE="$T/load" MACHINE_GATE_POLL=1 bash "$SUT" run -- touch "$T/ran" > "$T/fall.out" 2>&1; echo $? > "$T/fall.rc" ) &
PIDS+=($!)
sleep 2
[ ! -e "$T/ran" ] && ok "held while busy" || fail "ran while busy"
echo 3 > "$T/load"
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -f "$T/fall.rc" ] && break; sleep 1; done
[ -e "$T/ran" ] && ok "ran once the load fell" || fail "never ran: $(cat "$T/fall.out")"
[ "$(cat "$T/fall.rc" 2>/dev/null)" = 0 ] && ok "and passed the command's exit through" || fail "rc $(cat "$T/fall.rc" 2>/dev/null)"

echo "--- the command's own exit code comes back ---"
SWARM_LOAD=1 bash "$SUT" run -- sh -c 'exit 3' 2>/dev/null; rc=$?
[ "$rc" = 3 ] && ok "exit 3 comes back as 3" || fail "rc $rc"
[ -z "$(ls "$T/slots" 2>/dev/null)" ] && ok "and the slot is given back" || fail "slot left behind: $(ls "$T/slots")"

echo "--- at most N gate runs at once, machine-wide ---"
: > "$T/conc.log"
export T
for i in 1 2 3 4 5; do
  ( SWARM_LOAD=1 HARNESS_GATE_SLOTS=2 bash "$SUT" run -- bash -c 'echo s >> "$T/conc.log"; sleep 1; echo e >> "$T/conc.log"' >/dev/null 2>&1 ) &
  PIDS+=($!)
done
wait
peak=$(awk '$1=="s"{n++; if(n>m)m=n} $1=="e"{n--} END{print m+0}' "$T/conc.log")
runs=$(grep -c '^s' "$T/conc.log")
[ "$runs" = 5 ] && ok "all 5 ran in the end" || fail "$runs of 5 ran"
[ "$peak" -le 2 ] && [ "$peak" -ge 1 ] && ok "never more than 2 at once (peak $peak)" || fail "peak $peak with 2 slots"

echo "--- a live holder keeps its slot ---"
mkdir -p "$T/slots"
sleep 30 & live=$!; PIDS+=($live)
mkdir "$T/slots/slot-1"; echo "$live" > "$T/slots/slot-1/pid"
rm -f "$T/ran"
out=$(SWARM_LOAD=1 HARNESS_GATE_SLOTS=1 bash "$SUT" run --max 1 -- touch "$T/ran" 2>&1); rc=$?
[ "$rc" = 75 ] && [ ! -e "$T/ran" ] && ok "full: waited, nothing ran" || fail "rc $rc, ran=$([ -e "$T/ran" ] && echo yes || echo no)"
printf '%s' "$out" | grep -q "machine busy (1 of 1 gate runs going: pid $live" && ok "it names who holds the slot" || fail "no holder line: $out"
[ "$(cat "$T/slots/slot-1/pid")" = "$live" ] && ok "the live holder still holds it" || fail "a live slot was taken"

echo "--- a dead holder's slot is recovered by pid ---"
kill "$live" 2>/dev/null; wait "$live" 2>/dev/null
rm -f "$T/ran"
out=$(SWARM_LOAD=1 HARNESS_GATE_SLOTS=1 bash "$SUT" run --max 1 -- touch "$T/ran" 2>&1); rc=$?
[ "$rc" = 0 ] && [ -e "$T/ran" ] && ok "dead pid: slot freed and the run went ahead" || fail "rc $rc: $out"
printf '%s' "$out" | grep -q "which is gone — freed" && ok "and says it freed it" || fail "silent reap: $out"

echo "--- a slot with no pid yet is mid-take, not stale ---"
mkdir -p "$T/slots/slot-1"; rm -f "$T/ran"
SWARM_LOAD=1 HARNESS_GATE_SLOTS=1 bash "$SUT" run --max 1 -- touch "$T/ran" >/dev/null 2>&1; rc=$?
[ "$rc" = 75 ] && [ -d "$T/slots/slot-1" ] && ok "a fresh pid-less slot is left alone" || fail "rc $rc"
touch -t 202001010000 "$T/slots/slot-1"
SWARM_LOAD=1 HARNESS_GATE_SLOTS=1 bash "$SUT" run --max 1 -- touch "$T/ran" >/dev/null 2>&1; rc=$?
[ "$rc" = 0 ] && ok "an old pid-less slot is reaped" || fail "rc $rc"
rm -rf "$T/slots"; mkdir -p "$T/slots"

echo "--- a reap never takes a slot that changed hands after its first look ---"
# The 2-slot run above peaked at 3: a reaper read the old holder's pid, the
# holder let go and exited, a live taker made the slot again, and the reaper then
# cleared or moved the new one. _mg_alive is where it looked, so each case makes
# the hand-over happen exactly there.
race() { # <midtake|stamped> <taker-pid> — prints "<slot-1 pid>|<reap dirs nested in it>"
  bash -c '
    . "$1"; how="$2"; taker="$3"; machine_gate_init; s="$MG_DIR/slot-1"; n=0
    rm -rf "$MG_DIR"; mkdir -p "$s"; echo 999999 > "$s/pid"
    _mg_alive() {
      n=$((n+1))
      if [ "$n" = 1 ]; then   # the old holder lets go and exits; the taker makes it again
        rm -rf "$s"; mkdir "$s"
        [ "$how" = midtake ] || echo "$taker" > "$s/pid"
        return 1
      fi
      mkdir "$s" 2>/dev/null && echo 424242 > "$s/pid"   # a third waiter tries the slot
      kill -0 "$1" 2>/dev/null
    }
    _mg_reap "$s" 2>/dev/null
    if [ -d "$s" ]; then p=$(cat "$s/pid" 2>/dev/null); else p=gone; fi
    printf "%s|%s" "${p:-unstamped}" "$(ls -A "$s" 2>/dev/null | grep -c reap)"
  ' _ "$SUT" "$1" "$2"
}
sleep 30 & taker=$!; PIDS+=($taker)
got=$(race midtake "$taker")
[ "${got%%|*}" != gone ] && ok "a slot re-made and not yet stamped is left to its taker" || fail "the taker's fresh slot was reaped: $got"
got=$(race stamped "$taker")
[ "$got" = "$taker|0" ] && ok "a slot re-taken by a live pid keeps that pid, nothing nested in it" || fail "slot-1 now holds $got (want $taker|0)"
rm -rf "$T/slots"; mkdir -p "$T/slots"

echo "--- the thresholds and slot count come from harness.json when not in the env ---"
printf '{"swarm":{"maxLoad":4,"gateSlots":1,"minCpuIdle":25}}' > "$T/cfg.json"
out=$(env -u SWARM_MAX_LOAD -u HARNESS_GATE_SLOTS HARNESS_CFG_PATH="$T/cfg.json" SWARM_LOAD=5 SWARM_IDLE=30 bash "$SUT" status 2>&1)
printf '%s' "$out" | grep -q '^busy · cpu idle 30% (floor 25%) · load 5 (limit 4) · gate slots 1' && ok "swarm.minCpuIdle, swarm.maxLoad and swarm.gateSlots read" || fail "$out"
out=$(env -u SWARM_MAX_LOAD -u HARNESS_GATE_SLOTS SWARM_CORES=10 SWARM_LOAD=5 SWARM_IDLE=30 bash "$SUT" status 2>&1)
printf '%s' "$out" | grep -q '^clear · cpu idle 30% (floor 15%) · load 5 (limit 200) · gate slots 2' && ok "defaults 15%, 20 x cores and 2 with no config" || fail "$out"

# ---- the call sites ----------------------------------------------------------
# Each skill's fenced bash block that calls machine-gate.sh, run as written.
blocks() { # <file> — every ```bash block mentioning machine-gate.sh, NUL-separated
  awk '/^[[:space:]]*```bash[[:space:]]*$/{inb=1; b=""; next}
       inb && /^[[:space:]]*```[[:space:]]*$/{inb=0; if (b ~ /machine-gate\.sh/) printf "%s%c", b, 0; next}
       inb{b=b $0 "\n"}' "$1"
}

site() { # <label> <file> <cwd> <marker-expected-absent-at-99>
  local label="$1" f="$2" n=0 b rc out
  while IFS= read -r -d '' b; do
    n=$((n+1))
    # The block's own work, standing in for what follows it in the skill: if the
    # block returns 0 at load 99, the skill goes on to start heavy work.
    out=$(cd "$3" && CLAUDE_PLUGIN_ROOT="$KIT" SWARM_LOAD=99 MACHINE_GATE_MAX_WAIT=1 \
            bash -c "$b"$'\n''touch "'"$T"'/started"' 2>&1); rc=$?
    if [ "$rc" = 75 ] && [ ! -e "$T/started" ] && printf '%s' "$out" | grep -q 'machine busy'; then
      ok "$label: block $n holds at load 99 and says so"
    else
      fail "$label: block $n did not hold at load 99 (rc $rc, started=$([ -e "$T/started" ] && echo yes || echo no))"
    fi
    rm -f "$T/started"
    out=$(cd "$3" && CLAUDE_PLUGIN_ROOT="$KIT" SWARM_LOAD=1 MACHINE_GATE_MAX_WAIT=1 \
            bash -c "$b" 2>&1); rc=$?
    [ "$rc" = 0 ] && ok "$label: block $n goes ahead at load 1" || fail "$label: block $n refused at load 1 (rc $rc): $out"
  done < <(blocks "$f")
  [ "$n" -gt 0 ] || fail "$label: no bash block calls machine-gate.sh — heavy work starts without waiting"
}

echo "--- every path that starts heavy work waits for the machine ---"
# A checked-in project whose one changed-only gate touches $MG_TEST_MARK. Read
# only: the suite never writes into it.
FIXREPO="$KIT/scripts/fixtures/machine-gate"
export MG_TEST_MARK="$T/gated"
for s in claim work auto bug finish; do site "$s" "$KIT/skills/$s/SKILL.md" "$FIXREPO"; done
site "gate-runner" "$KIT/agents/gate-runner.md" "$FIXREPO"

echo "--- finish: the gate commands themselves are what is held ---"
b=$(blocks "$KIT/skills/finish/SKILL.md" | tr '\0' '\n')
rm -f "$T/gated"
(cd "$FIXREPO" && CLAUDE_PLUGIN_ROOT="$KIT" SWARM_LOAD=99 MACHINE_GATE_MAX_WAIT=1 bash -c "$b" >/dev/null 2>&1)
[ ! -e "$T/gated" ] && ok "at load 99 no gate command ran" || fail "gates.changed ran on a busy machine"
(cd "$FIXREPO" && CLAUDE_PLUGIN_ROOT="$KIT" SWARM_LOAD=1 MACHINE_GATE_MAX_WAIT=1 bash -c "$b" >/dev/null 2>&1)
[ -e "$T/gated" ] && ok "at load 1 the gate commands ran" || fail "gates.changed never ran"
grep -nE '^[^#]*eval "\$CHANGED"' "$KIT/skills/finish/SKILL.md" >/dev/null \
  && fail "finish still runs gates.changed as a bare eval somewhere" || ok "no bare eval of gates.changed left in finish"

echo
echo "--- what runs inside the gate knows it, and a gate inside a gate takes no second slot ---"
unset MACHINE_GATE_HELD
out=$(SWARM_LOAD=1 bash "$SUT" run --max 1 -- sh -c 'printf %s "${MACHINE_GATE_HELD:-unset}"' 2>&1); rc=$?
[ "$rc" = 0 ] && [ "$out" = 1 ] && ok "the held command sees MACHINE_GATE_HELD=1" || fail "held mark: rc $rc out $out"
out=$(SWARM_LOAD=1 HARNESS_GATE_SLOTS=1 bash "$SUT" run --max 1 -- bash "$SUT" run --max 1 -- sh -c 'echo inner-ran' 2>&1); rc=$?
[ "$rc" = 0 ] && printf '%s' "$out" | grep -q inner-ran && ok "a gated run inside a gated run goes straight through with one slot" || fail "nested run: rc $rc $out"
out=$(SWARM_IDLE=3 SWARM_LOAD=1 MACHINE_GATE_HELD=1 bash "$SUT" run --max 1 -- sh -c 'echo ran-busy' 2>&1); rc=$?
[ "$rc" = 0 ] && printf '%s' "$out" | grep -q ran-busy && ok "already held: it runs even when the machine is busy" || fail "held and busy: rc $rc $out"
out=$(SWARM_IDLE=3 SWARM_LOAD=1 bash "$SUT" run --max 1 -- sh -c 'echo ran-busy' 2>&1); rc=$?
[ "$rc" = 75 ] && ok "not held: the same busy machine still holds it (75)" || fail "not held and busy: rc $rc $out"
echo "--- a slot taken by sourcing the gate is marked too, and the mark goes when the slot does ---"
out=$(SWARM_LOAD=1 HARNESS_GATE_SLOTS=1 bash -c '. "$1"; machine_gate_acquire 1 outer || exit 9
  printf "held=%s " "${MACHINE_GATE_HELD:-unset}"
  bash "$1" run --max 1 -- sh -c "printf inner-ran" || exit 8
  machine_gate_release; printf " after=%s" "${MACHINE_GATE_HELD:-unset}"' _ "$SUT" 2>&1); rc=$?
[ "$rc" = 0 ] && [ "$out" = "held=1 inner-ran after=unset" ] && ok "sourced acquire marks its children; one slot is enough; release clears the mark" || fail "sourced acquire: rc $rc out $out"
out=$(SWARM_LOAD=1 MACHINE_GATE_HELD=1 bash -c '. "$1"; machine_gate_acquire 1 inner || exit 9; machine_gate_release; printf "%s" "${MACHINE_GATE_HELD:-unset}"' _ "$SUT" 2>&1); rc=$?
[ "$rc" = 0 ] && [ "$out" = 1 ] && [ -z "$(ls "$HARNESS_GATE_SLOT_DIR" 2>/dev/null)" ] && ok "an acquire inside a held run takes no slot and leaves the parent's mark" || fail "acquire inside held: rc $rc out $out slots $(ls "$HARNESS_GATE_SLOT_DIR" 2>/dev/null)"
echo "--- a free slot goes to whoever has waited longest ---"
# 2026-12-03: a build waited 83 minutes while later arrivals took six slots.
Q="$T/fifo"; mkdir -p "$Q"
waiter() { # <name> <poll seconds>
  HARNESS_GATE_SLOT_DIR="$Q/slots" HARNESS_GATE_SLOTS=1 SWARM_LOAD=1 MACHINE_GATE_POLL="$2" bash -c '
    export MACHINE_GATE_WAIT_STALE=30; . "$1"; machine_gate_acquire 30 "$2" 2>/dev/null || exit 9
    echo "$2" >> "$3/order"; sleep 1; machine_gate_release' _ "$SUT" "$1" "$Q" &
  PIDS+=($!)
}
HARNESS_GATE_SLOT_DIR="$Q/slots" HARNESS_GATE_SLOTS=1 SWARM_LOAD=1 bash -c '
  . "$1"; machine_gate_acquire 1 holder || exit 9; sleep 6; machine_gate_release' _ "$SUT" &
PIDS+=($!); sleep 1
# The first to arrive polls slowly and the second quickly, so the second sees the free slot first.
waiter first 3; sleep 2; waiter second 1
wait
[ "$(tr '\n' ' ' < "$Q/order" 2>/dev/null)" = "first second " ] && ok "the earlier waiter takes the slot, though the later one polls faster" || fail "order was: $(tr '\n' ' ' < "$Q/order" 2>/dev/null)"
[ -z "$(ls "$Q/slots.waiting" 2>/dev/null)" ] && ok "no ticket is left once both have run" || fail "tickets left: $(ls "$Q/slots.waiting")"
mkdir -p "$Q/slots.waiting"; : > "$Q/slots.waiting/1000000000-1-1"; touch -t 202601010000 "$Q/slots.waiting/1000000000-1-1"
out=$(HARNESS_GATE_SLOT_DIR="$Q/slots" HARNESS_GATE_SLOTS=1 SWARM_LOAD=1 MACHINE_GATE_WAIT_STALE=30 bash "$SUT" run --max 2 -- sh -c 'echo ran' 2>&1); rc=$?
[ "$rc" = 0 ] && printf '%s' "$out" | grep -q ran && ok "a ticket whose waiter is gone does not hold the queue" || fail "dead ticket: rc $rc $out"
out=$(HARNESS_GATE_SLOT_DIR="$Q/slots" HARNESS_GATE_SLOTS=1 SWARM_LOAD=1 bash -c '. "$1"; machine_gate_acquire 1 a || exit 9
  bash "$1" run --max 1 -- true; echo "rc=$?"; ls "$HARNESS_GATE_SLOT_DIR.waiting" | wc -l; machine_gate_release' _ "$SUT" 2>/dev/null | tr -d ' ' | tr '\n' ' ')
[ "$out" = "rc=0 0 " ] && ok "a run inside a held slot leaves no ticket" || fail "held run: $out"
# A caller bounded by --max runs the same command again. It keeps its place across the tries.
rm -rf "$Q"; mkdir -p "$Q"
HARNESS_GATE_SLOT_DIR="$Q/slots" HARNESS_GATE_SLOTS=1 SWARM_LOAD=1 bash -c '
  . "$1"; machine_gate_acquire 1 holder || exit 9; sleep 8; machine_gate_release' _ "$SUT" &
PIDS+=($!); sleep 1
( cd "$Q" && for try in 1 2 3 4 5 6 7 8; do
    HARNESS_GATE_SLOT_DIR="$Q/slots" HARNESS_GATE_SLOTS=1 SWARM_LOAD=1 MACHINE_GATE_POLL=1 MACHINE_GATE_WAIT_STALE=30 \
      bash "$SUT" run --max 2 -- sh -c "echo bounded >> '$Q/order'; sleep 1" >/dev/null 2>&1; [ $? = 75 ] || break
  done ) &
PIDS+=($!); sleep 3
[ "$(ls "$Q/slots.waiting" 2>/dev/null | wc -l | tr -d ' ')" = 1 ] && ok "a wait that ran out of time leaves one ticket, taken up by the next try" || fail "tickets: $(ls "$Q/slots.waiting" 2>/dev/null | tr '\n' ' ')"
HARNESS_GATE_SLOT_DIR="$Q/slots" HARNESS_GATE_SLOTS=1 SWARM_LOAD=1 MACHINE_GATE_POLL=1 MACHINE_GATE_WAIT_STALE=30 \
  bash "$SUT" run -- sh -c "echo unbounded >> '$Q/order'" >/dev/null 2>&1 &
PIDS+=($!)
wait
[ "$(tr '\n' ' ' < "$Q/order" 2>/dev/null)" = "bounded unbounded " ] && ok "a bounded caller that came first still goes first after its limit ran out" || fail "bounded order was: $(tr '\n' ' ' < "$Q/order" 2>/dev/null)"
[ -z "$(ls "$Q/slots.waiting" 2>/dev/null)" ] && ok "and its ticket goes once it has run" || fail "tickets left: $(ls "$Q/slots.waiting")"
echo "machine-gate: $PASS passed, $FAIL failed"
suite_end "$FAIL"
