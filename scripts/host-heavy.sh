#!/usr/bin/env bash
# host-heavy.sh — the heavy jobs running on this host, from one ps snapshot.
#
#   . "$KIT_ROOT/scripts/host-heavy.sh"
#   host_heavy_untracked [tracked pid…]
#
# A heavy unit is a build-ticket driver, a `claude -p --name <step>` session (run directly
# or under node) or the develop-hook-red sweep. Each prints once, at its top-most process, as
#   <pid>\t<kind>\t<label>
# kind: build (label: the ticket), the session's step name (label: its --add-dir
# tree's basename, else -), hook-sweep (label: -). A unit under another heavy unit,
# or under a tracked pid, is not printed: the tracked runs are counted already.
#
# A build or a sweep holds a place only when it is the installed kit's: its script's path
# is under a kit home (host_heavy_kit_homes). One run from anywhere else (this kit's own
# suites run build-ticket <fixture number> from a development clone or a temp tree, with a
# stubbed model, for seconds) prints a fourth column, not-installed, and the caller names
# it without counting it; the machine's load check answers for what it really costs. A
# path that is not absolute cannot be placed, so it counts. A session is never placed by
# path (its command line names no kit), and one under a not-installed build prints as
# its own unit: a real session holds a place whatever started it.
#
# COORDINATOR_HOST_PS    the command that lists "pid ppid command" lines; default ps.
# COORDINATOR_KIT_HOMES  the kit homes, colon-separated; default: from KIT_ROOT.

host_heavy_snapshot() {
  if [ -n "${COORDINATOR_HOST_PS:-}" ]; then "$COORDINATOR_HOST_PS"
  else ps -Ao pid=,ppid=,command= 2>/dev/null; fi
}

# host_heavy_kit_homes — the directories an installed kit runs from, one a line. Every
# real build (spawned, briefed or hand-run) is <plugin cache>/<version>/driver/build-ticket,
# so the home of a kit at <home>/<version> is <home>: an older or newer version beside
# this one is still the installed kit. A kit not under a version directory is its own
# home. Each is given as written and with its links resolved.
host_heavy_kit_homes() {
  if [ -n "${COORDINATOR_KIT_HOMES:-}" ]; then printf '%s\n' "$COORDINATOR_KIT_HOMES" | tr ':' '\n'; return 0; fi
  local k="${KIT_ROOT:-}" h
  [ -n "$k" ] || k=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." 2>/dev/null && pwd)
  [ -n "$k" ] || return 0
  case "$(basename "$k")" in ''|*[!0-9.]*) h=$k ;; *) h=$(dirname "$k") ;; esac
  printf '%s\n' "$h"; (cd "$h" 2>/dev/null && pwd -P)
}

host_heavy_untracked() { # [tracked pid…]
  host_heavy_snapshot | HOST_HEAVY_KIT_HOMES="$(host_heavy_kit_homes)" awk -v tracked="$*" '
    function base(p) { sub(/.*\//, "", p); return p }
    # Is this script under a kit home? No home known, or no absolute path: yes.
    function installed(p,   j) {
      if (nh == 0 || p !~ /^\//) return 1
      for (j = 1; j <= nh; j++) if (index(p, home[j] "/") == 1) return 1
      return 0
    }
    BEGIN {
      n = split(tracked, t, " "); for (i = 1; i <= n; i++) if (t[i] != "") trk[t[i]] = 1
      n = split(ENVIRON["HOST_HEAVY_KIT_HOMES"], t, "\n"); nh = 0
      for (i = 1; i <= n; i++) { sub(/\/+$/, "", t[i]); if (t[i] != "") home[++nh] = t[i] }
    }
    $1 ~ /^[0-9]+$/ {
      pid = $1; par[pid] = $2; order[++rows] = pid; k = ""; l = "-"; own = 1
      # The driver itself, run directly or through its shell: an editor or grep on the path is not.
      for (i = 3; i <= 4 && i < NF; i++) {
        if (i == 4 && $3 !~ /(^|\/)(ba|z)?sh$/) break
        if ($i ~ /(^|\/)build-ticket$/ && $(i+1) ~ /^[0-9]+$/) { k = "build"; l = $(i+1); own = installed($i); break }
      }
      # The CLI run directly, or as a script under node (an npm install).
      c = 0
      if (base($3) == "claude") c = 4
      else if (base($3) == "node" && NF >= 4 && base($4) == "claude") c = 5
      if (k == "" && c) {
        p = 0; nm = ""; dir = ""
        for (i = c; i <= NF; i++) {
          if ($i == "-p") p = 1
          else if ($i == "--name" && i < NF) nm = $(i+1)
          else if ($i == "--add-dir" && i < NF) dir = $(i+1)
        }
        # A coordinator judge session is short and never a build.
        if (p && nm != "" && nm !~ /^judge-/) { k = nm; if (dir != "") l = base(dir) }
      }
      if (k == "") for (i = 3; i < NF; i++)
        if ($i ~ /(^|\/)develop-hook-red\.sh$/ && $(i+1) == "sweep") { k = "hook-sweep"; own = installed($i); break }
      if (k != "") { kind[pid] = k; label[pid] = l; if (!own) stray[pid] = 1 }
    }
    END {
      for (r = 1; r <= rows; r++) {
        pid = order[r]
        if (!(pid in kind) || (pid in trk)) continue
        keep = 1; a = par[pid]
        for (d = 0; d < 64 && a != "" && a != "0"; d++) {
          # Under a not-installed unit, only its own kind folds into it.
          if ((a in trk) || ((a in kind) && (!(a in stray) || (pid in stray)))) { keep = 0; break }
          if (!(a in par) || par[a] == a) break
          a = par[a]
        }
        if (keep) printf "%s\t%s\t%s%s\n", pid, kind[pid], label[pid], (pid in stray) ? "\tnot-installed" : ""
      }
    }'
}
