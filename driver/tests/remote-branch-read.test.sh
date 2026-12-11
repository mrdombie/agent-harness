#!/usr/bin/env bash
# remote-branch-read.test.sh — the driver reads origin's branch before and after each
# AI step to prove the step made no push. One failed read is the network, not a push:
# on 11 Dec a single unreadable read parked a finished 40-minute build step as "a push
# from inside a step". driver_remote_branch retries before it gives up.
# Run: bash "$0"
set -uo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/tests/lib/suite.sh" || exit 1
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/fixture.sh"
driver_fixture; on_exit_keep_status 'rm -rf "$FIX"'
. "$HERE/../ai-step.sh" || exit 1
for v in $(env | sed -n 's/^\(GIT_[A-Z_]*\)=.*/\1/p'); do unset "$v"; done

# A git that fails its first $FAILS ls-remote calls, then answers with one branch line.
shim="$FIX/remote-shim"; mkdir -p "$shim"
cat > "$shim/git" <<'SH'
#!/usr/bin/env bash
n=$(cat "$CALLS" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$CALLS"
[ "$n" -le "$FAILS" ] && exit 128
printf 'abc1234def\trefs/heads/sh-1/x\n'
SH
chmod +x "$shim/git"
export CALLS="$FIX/calls" DRIVER_LS_REMOTE_GAP=0

read_with_fails() {
  export FAILS="$1"; rm -f "$CALLS"
  out=$(PATH="$shim:$PATH" driver_remote_branch "$FIX" sh-1/x); rc=$?
  calls=$(cat "$CALLS")
}

echo "--- one failed read, then an answer: the read succeeds ---"
read_with_fails 1
want "it returns success"         "0"                    "$rc"
want "it returns origin's line"   "abc1234def"           "$(printf '%s' "$out" | cut -f1)"
want "it read twice"              "2"                    "$calls"

echo "--- two failed reads, then an answer, within the default three tries ---"
read_with_fails 2
want "it returns success"         "0"                    "$rc"
want "it read three times"        "3"                    "$calls"

echo "--- every read fails: it gives up after three tries with the failure code ---"
read_with_fails 9
want "it returns the failure"     "128"                  "$rc"
want "it stopped at three tries"  "3"                    "$calls"
want "it prints nothing"          ""                     "$out"

echo "--- the first read answers: no retry ---"
read_with_fails 0
want "it read once"               "1"                    "$calls"

suite_end "$FAILED"
