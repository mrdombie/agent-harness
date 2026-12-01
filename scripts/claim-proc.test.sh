#!/usr/bin/env bash
# Fixture test for claim-proc.sh — the pid a claim records must read ALIVE while
# its holder runs and DEAD after, on every platform an agent runs on.
#
# Run by `scripts/claim-proc.test.sh`, with every other tracked suite.
#
# The Windows cases run only on Git Bash / MSYS, where they reproduce the failure
# this file exists for: a bash under a native parent sees PPID 1, `kill -0 1` is
# "no such process", and every claim taken there was released as abandoned.
# Elsewhere they print SKIP — so a green run on the macOS/Linux runner says
# nothing about Windows, and says so.
set -uo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/tests/lib/suite.sh" || exit 1

SUT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/claim-proc.sh"
[ -f "$SUT" ] || { echo "missing $SUT"; exit 2; }
. "$SUT"

PASS=0; FAIL=0; SKIP=0
ok()   { PASS=$((PASS+1)); echo "  ok   — $1"; }
fail() { FAIL=$((FAIL+1)); echo "  FAIL — $1"; }
skip() { SKIP=$((SKIP+1)); echo "  SKIP — $1"; }

echo "claim-proc: portable cases"

# The network renames a Mac; its own name is the one a claim and the sheet's owner carry.
_hn=$(mktemp -d); printf '#!/bin/sh\necho RenamedByWifi\n' > "$_hn/hostname"
printf '#!/bin/sh\n[ "$*" = "--get LocalHostName" ] && echo Own-Mac\n' > "$_hn/scutil"; chmod +x "$_hn"/*
[ "$(PATH="$_hn:$PATH" claim_host)" = Own-Mac ] && ok "the Mac's own name, whatever the network calls it" || fail "the network's name was taken: $(PATH="$_hn:$PATH" claim_host)"
printf '#!/bin/sh\nexit 1\n' > "$_hn/scutil"
[ "$(PATH="$_hn:$PATH" claim_host)" = RenamedByWifi ] && ok "no own name set: the hostname, as before" || fail "with no own name it said: $(PATH="$_hn:$PATH" claim_host)"
rm -rf "$_hn"

# A process 1 hour old whose etime reads 5.5% short, as WSL's slow uptime clock does.
( sleep 30 ) & _drift_pid=$!
_drift_now=$(date +%s); _drift_ref=$(( _drift_now - 3600 ))
_drift_case() { # <drift-pct or empty> <version-file>
  ( proc_born() { printf '%s' $(( _drift_ref + 198 )); }
    PID_BORN_DRIFT_PCT="$1" PROC_VERSION_FILE="$2" pid_born_by "$_drift_pid" "$_drift_ref" )
}
_drift_wsl=$(mktemp); echo 'Linux version 6.6 (microsoft-standard-WSL2)' > "$_drift_wsl"
_drift_plain=$(mktemp); echo 'Linux version 6.6 (ubuntu)' > "$_drift_plain"
_drift_case "" "$_drift_wsl" && ok "WSL: a live run an hour old, its clock 5.5% slow, is still the run" || fail "WSL: a drifted live run read as a stranger"
_drift_case "" "$_drift_plain" && fail "elsewhere the same reading must still be a stranger" || ok "elsewhere the same reading is still a stranger"
( proc_born() { printf '%s' $(( _drift_ref + 1800 )); }
  PID_BORN_DRIFT_PCT="" PROC_VERSION_FILE="$_drift_wsl" pid_born_by "$_drift_pid" "$_drift_ref" ) \
  && fail "WSL: a pid born half an hour after the record must still be a stranger" || ok "WSL: a pid born half an hour after the record is still a stranger"
kill "$_drift_pid" 2>/dev/null; rm -f "$_drift_wsl" "$_drift_plain"

h=$(claim_host)
if [ -n "$h" ] && [ "${h#*.}" = "$h" ]; then ok "the host is non-empty and short ($h)"
else fail "the host is '$h' — a claim with an empty host is owned by every other empty host"; fi

claim_pid_alive "$$" && ok "this shell reads alive" || fail "this shell reads dead"

( exit 0 ) & dead=$!; wait "$dead"
claim_pid_alive "$dead" && fail "an exited pid ($dead) reads alive" || ok "an exited pid reads dead"

for v in "" null abc 12x; do
  claim_pid_alive "$v" && fail "'$v' reads alive" || ok "'$v' reads dead"
done

got=$(CLAIM_SESSION_PID="$$" claim_session_pid)
[ "$got" = "$$" ] && ok "a live CLAIM_SESSION_PID is the session" || fail "CLAIM_SESSION_PID=$$ gave '$got'"

got=$(CLAIM_SESSION_PID="$dead" claim_session_pid)
[ "$got" != "$dead" ] && ok "a dead CLAIM_SESSION_PID is ignored" || fail "a dead CLAIM_SESSION_PID was recorded"

got=$(unset CLAIM_SESSION_PID; claim_session_pid)
claim_pid_alive "$got" && ok "the walked session pid ($got) reads alive" \
  || fail "the walked session pid ($got) reads dead — every claim from here would be released"

echo "claim-proc: Windows cases"
if ! claim_is_windows; then
  skip "not Git Bash / MSYS — the native-parent cases cannot run here"
else
  powershell.exe -NoProfile -NonInteractive -Command "Start-Sleep 60" >/dev/null 2>&1 &
  native=$!
  sleep 1
  winpid=$(cat "/proc/$native/winpid" 2>/dev/null || true)
  if [ -z "$winpid" ]; then
    fail "no /proc/$native/winpid for a native child"
  else
    kill -0 "$winpid" 2>/dev/null \
      && skip "kill -0 happens to see native pid $winpid (collides with an MSYS pid)" \
      || ok "kill -0 cannot see a native pid — the premise"
    claim_pid_alive "$winpid" && ok "a live native pid reads alive" || fail "a live native pid ($winpid) reads dead"
    kill "$native" 2>/dev/null; wait "$native" 2>/dev/null
    sleep 1
    claim_pid_alive "$winpid" && fail "an exited native pid ($winpid) reads alive" || ok "an exited native pid reads dead"
  fi

  # A bash launched by a native process: PPID is 1, so the old $PPID fallback
  # recorded a dead pid. Launch one through PowerShell and ask it.
  probe=$(mktemp "${TMPDIR:-/tmp}/claim-proc-probe-XXXXXX.sh")
  cat > "$probe" <<PROBE
. '$SUT'
unset CLAIM_SESSION_PID
p=\$(claim_session_pid)
echo "ppid=\$PPID session=\$p alive=\$(claim_pid_alive "\$p" && echo yes || echo no)"
PROBE
  out=$(powershell.exe -NoProfile -NonInteractive -Command "& '$(cygpath -w "$BASH")' '$(cygpath -w "$probe")'" 2>&1 | tr -d '\r')
  rm -f "$probe"
  case "$out" in
    *"ppid=1 "*"alive=yes"*) ok "under a native parent (PPID 1) the session pid reads alive ($out)" ;;
    *"alive=yes"*)           skip "the probe's PPID was not 1 ($out) — the premise did not reproduce" ;;
    *)                       fail "under a native parent the session pid reads dead ($out)" ;;
  esac

  if [ -n "${CLAUDECODE:-}" ]; then
    s=$(claim_win_session_pid)
    name=$(powershell.exe -NoProfile -NonInteractive -Command "(Get-Process -Id ${s:-0} -ErrorAction SilentlyContinue).ProcessName" 2>/dev/null | tr -d '\r')
    [ "$name" = "claude" ] && ok "inside Claude Code the walk finds claude.exe ($s)" \
      || fail "inside Claude Code the walk found '${name:-nothing}' ($s)"
  else
    skip "not inside a Claude Code session — cannot check the walk reaches claude.exe"
  fi
fi

echo
echo "claim-proc: $PASS passed, $FAIL failed, $SKIP skipped"
suite_end "$FAIL"
