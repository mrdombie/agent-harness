#!/usr/bin/env bash
# test-db.test.sh — with tests.db configured, every step that runs the project's tests
# gets its own throwaway, migrated database, dropped after.
#
# Measured: 19 of 615 reported test commands carried a placeholder, several of them a
# stand-in for a database (`DATABASE_URL=<throwaway postgres with migrations
# applied>`), because a `*.db.test.ts` that is skipped without one reads green
# before the change and nothing could give the builder one.
#
# createdb and dropdb are stubs over a directory of "databases", so the suite needs
# no server and can see exactly what was created, set up, seen and dropped.
#
# Run: bash "$0"
set -uo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/tests/lib/suite.sh" || exit 1
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/fixture.sh"
driver_fixture; on_exit_keep_status 'rm -rf "$FIX"'
. "$HERE/../ai-step.sh" || exit 1
unset DATABASE_URL
export DRIVER_TICKET=701

DBS="$FIX/dbs"; mkdir -p "$DBS"
cat > "$BIN/createdb" <<SH
#!/usr/bin/env bash
printf 'createdb %s\n' "\$*" >> "$FIX/pg.log"
n="\${@: -1}"
[ ! -e "$DBS/\$n" ] || { echo "createdb: error: database \"\$n\" already exists" >&2; exit 1; }
[ ! -f "$FIX/createdb-fails" ] || { echo "createdb: error: connection refused" >&2; exit 1; }
# createdb-flaky holds how many more calls fail, and createdb-msg what they say.
left=\$(cat "$FIX/createdb-flaky" 2>/dev/null || echo 0)
if [ "\$left" -gt 0 ]; then echo \$((left - 1)) > "$FIX/createdb-flaky"; cat "$FIX/createdb-msg" >&2; exit 1; fi
: > "$DBS/\$n"
SH
# The host's own pg_isready would ask a real server: this one answers from a file.
cat > "$BIN/pg_isready" <<SH
#!/usr/bin/env bash
printf 'pg_isready %s\n' "\$*" >> "$FIX/pg.log"
exit "\$(cat "$FIX/pg-isready-rc" 2>/dev/null || echo 0)"
SH
# A setup that fails setup-flaky more times with setup-msg, then passes; one line a call.
cat > "$BIN/flaky-setup" <<SH
#!/usr/bin/env bash
echo call >> "$FIX/setup.calls"
left=\$(cat "$FIX/setup-flaky" 2>/dev/null || echo 0)
if [ "\$left" -gt 0 ]; then echo \$((left - 1)) > "$FIX/setup-flaky"; cat "$FIX/setup-msg" >&2; exit 1; fi
SH
chmod +x "$BIN/pg_isready" "$BIN/flaky-setup"
cat > "$BIN/dropdb" <<SH
#!/usr/bin/env bash
printf 'dropdb %s\n' "\$*" >> "$FIX/pg.log"
rm -f "$DBS/\${@: -1}"
SH
chmod +x "$BIN/createdb" "$BIN/dropdb"
: > "$FIX/pg.log"; : > "$FIX/setup.log"; : > "$FIX/seen.log"

cfg_db() { # <json-or-null> — set tests.db in the fixture's harness.json
  jq --argjson d "$1" 'if $d == null then del(.tests) else .tests.db = $d end' "$HARNESS_CFG" > "$HARNESS_CFG.tmp" \
    && mv "$HARNESS_CFG.tmp" "$HARNESS_CFG"
}
SETUP="bash -c 'printf \"%s\\n\" \"\$DATABASE_URL\" >> $FIX/setup.log'"
cfg_db "$(jq -nc --arg s "$SETUP" '{urlTemplate:"postgresql://u:p@localhost:5432/{name}?schema=public", admin:"postgresql://u:p@localhost:5432/postgres", setup:$s}')"
reset_logs() { : > "$FIX/pg.log"; : > "$FIX/setup.log"; : > "$FIX/seen.log"; : > "$FIX/setup.calls"; : > "$TLOG"; }
created() { sed -n 's/^createdb .* \(hp_[a-z0-9_]*\)$/\1/p' "$FIX/pg.log"; }
dropped() { sed -n 's/^dropdb .* \(hp_[a-z0-9_]*\)$/\1/p' "$FIX/pg.log"; }
left()    { ls "$DBS" | tr '\n' ' ' | sed 's/ $//'; }
TLOG="$STATE/driver/701/log"; mkdir -p "$STATE/driver/701"; : > "$TLOG"; : > "$FIX/setup.calls"
waits() { grep -c 'the test database did not answer' "$TLOG"; }
calls() { wc -l < "$FIX/setup.calls" | tr -d ' '; }

c() { git -C "$1" -c user.email=t@e.invalid -c user.name=T commit -qm "$2"; git -C "$1" rev-parse HEAD; }

# A db test: it records the URL it was given, is SKIPPED (green) with none, and
# otherwise needs the change.
printf 'no\n' > "$REPO/feat.txt"; git -C "$REPO" add feat.txt; c "$REPO" base >/dev/null
cat > "$REPO/feat.db.test.sh" <<SH
#!/usr/bin/env bash
printf '%s\n' "\${DATABASE_URL:-}" >> "$FIX/seen.log"
[ -n "\${DATABASE_URL:-}" ] || { echo "skipped: no DATABASE_URL"; exit 0; }
grep -q yes feat.txt || { echo " FAIL  feat > is yes"; exit 1; }
SH
git -C "$REPO" add feat.db.test.sh; TS=$(c "$REPO" "test: feat")
printf 'yes\n' > "$REPO/feat.txt"; git -C "$REPO" add feat.txt; IS=$(c "$REPO" "feat: feat")

# run_db <command> — the command given a test database the way a step's run is
# (driver_with_test_db), from the repo's root. Sets rc, out, and why: the reason kept when
# no database could be made.
run_db() {
  rm -f "$FIX/why.db"; rc=0
  out=$( cd "$REPO" && driver_with_test_db "$FIX/why.db" "$REPO" driver_run_project "${DRIVER_CMD_TIMEOUT:-900}" "$1" 2>&1 ) || rc=$?
  why=$(cat "$FIX/why.db" 2>/dev/null)
}

echo "--- a command gets a fresh, set-up database, dropped after ---"
run_db "bash feat.db.test.sh"
want "the db test runs and passes" "0" "$rc"
want "one database was created" "1" "$(created | wc -l | tr -d ' ')"
want_in "named under the prefix, for the ticket" '^hp_701_[0-9]+_[0-9]+$' "$(created | head -1)"
want_in "created through the admin URL" '^createdb --maintenance-db=postgresql://u:p@localhost:5432/postgres hp_' "$(head -1 "$FIX/pg.log")"
want "setup ran with its URL" "$(created | sed 's|^|postgresql://u:p@localhost:5432/|; s|$|?schema=public|')" "$(cat "$FIX/setup.log")"
want "the test saw the same URL setup did" "$(cat "$FIX/setup.log")" "$(cat "$FIX/seen.log")"
want "it was dropped" "$(created)" "$(dropped)"
want "none is left" "" "$(left)"
reset_logs
run_db "bash feat.db.test.sh"
run_db "bash feat.db.test.sh"
want "a second call gets a different one" "2" "$(created | sort -u | wc -l | tr -d ' ')"
want "none is left" "" "$(left)"

echo "--- a command that fails still drops its database ---"
reset_logs
run_db "bash feat.db.test.sh && false"
want "the command's own exit comes back" "1" "$rc"
want "one was created" "1" "$(created | wc -l | tr -d ' ')"
want "and dropped" "$(created)" "$(dropped)"
want "none is left" "" "$(left)"

echo "--- a command that runs out of time still drops its database ---"
reset_logs
DRIVER_CMD_TIMEOUT=2 run_db "sleep 20"
want "it is out of time" "124" "$rc"
want "and dropped what it made" "$(created)" "$(dropped)"
want "none is left" "" "$(left)"

echo "--- a setup that fails is a database not made, never the command's red ---"
reset_logs
cfg_db "$(jq -nc '{urlTemplate:"postgresql://u:p@localhost:5432/{name}", admin:"postgresql://u:p@localhost:5432/postgres", setup:"echo migration 42 failed >&2; exit 3"}')"
run_db "bash feat.db.test.sh"
want "it is 125: the command never ran" "125" "$rc"
want_in "the reason kept says the setup failed, and how" "setup \(echo migration 42 failed.*exit 3\) failed with exit 3: migration 42 failed" "$why"
want "the test never ran" "" "$(cat "$FIX/seen.log")"
want "the half-made database was dropped" "$(created)" "$(dropped)"
want "none is left" "" "$(left)"

echo "--- a database that cannot be created is the same ---"
reset_logs; touch "$FIX/createdb-fails"
cfg_db "$(jq -nc '{urlTemplate:"postgresql://u:p@localhost:5432/{name}", admin:"postgresql://u:p@localhost:5432/postgres"}')"
run_db "bash feat.db.test.sh"
want "it is 125" "125" "$rc"
want_in "naming createdb's reason" 'could not be created \(createdb exit 1\): createdb: error: connection refused' "$why"
want "the test never ran" "" "$(cat "$FIX/seen.log")"
want "nothing was dropped — nothing was made" "" "$(dropped)"
rm -f "$FIX/createdb-fails"

echo "--- a host without createdb or dropdb is named before anything starts ---"
want "a host with both is fine" "" "$(driver_test_db_tools_missing)"
NOPG="$FIX/nopg"; mkdir -p "$NOPG"
for t in bash git jq sed grep cat; do ln -sf "$(command -v $t)" "$NOPG/$t"; done
want "without them, both are named" "createdb dropdb" "$(PATH="$NOPG" driver_test_db_tools_missing)"
# The real run, on a PATH with every createdb taken out: it stops before any claim
# or step, as the machine's fault — never a ticket parked on a question.
# One directory of links to every command on PATH but createdb and dropdb: on Linux they
# share /usr/bin with bash, so dropping a directory would drop bash too.
mv "$BIN/createdb" "$FIX/createdb.off"
NOPGALL="$FIX/nopg-all"; mkdir -p "$NOPGALL"
IFS=: read -r -a _dirs <<< "$PATH"
for d in "${_dirs[@]}"; do
  for f in "$d"/*; do
    b=${f##*/}; case "$b" in createdb|dropdb) continue ;; esac
    [ -x "$f" ] && [ ! -e "$NOPGALL/$b" ] && ln -s "$f" "$NOPGALL/$b"
  done
done
mkdir -p "$FIX/nosteps"
out=$(PATH="$NOPGALL" DRIVER_STEPS_DIR="$FIX/nosteps" "$NOPGALL/bash" "$HERE/../build-ticket" 7999 2>&1); rc=$?
want "the run exits as a machine fault" "${DRIVER_E_MACHINE:-33}" "$rc"
want_in "naming the tool and the fix" 'machine fault: this host has no createdb or dropdb, and tests.db needs them \(install the PostgreSQL client\)' "$out"
want "and nothing but the log line was written for the ticket" "log" "$(ls "$STATE/driver/7999" 2>/dev/null | tr '\n' ' ' | sed 's/ $//')"
mv "$FIX/createdb.off" "$BIN/createdb"

echo "--- it never touches a database it did not make ---"
reset_logs
: > "$DBS/appdb"; : > "$DBS/hp_someone_else_1"
rc=0; out=$(driver_test_db_drop appdb 2>&1) || rc=$?
want "a name outside the prefix is refused" "1" "$rc"
want_in "saying so" "refused to drop 'appdb' — not a hp_ test database" "$out"
rc=0; out=$(driver_test_db_drop 'hp_x; DROP DATABASE appdb' 2>&1) || rc=$?
want "so is a name that only starts with it" "1" "$rc"
rc=0; out=$(driver_test_db_drop hp_someone_else_1 2>&1) || rc=$?
want "a prefixed name this run did not create is refused" "1" "$rc"
want_in "saying so" "this run did not create it" "$out"
rc=0; driver_test_db_create appdb "$REPO" || rc=$?
want "creating outside the prefix is refused" "1" "$rc"
want_in "saying so" "refused to create 'appdb'" "$DRIVER_TEST_DB_WHY"
want "no createdb or dropdb ran" "" "$(cat "$FIX/pg.log")"
want "and both databases are still there" "appdb hp_someone_else_1" "$(left)"
# A name that already exists is never adopted, so it is never dropped either.
rc=0; out=$(driver_with_test_db "$FIX/clash.why" "$REPO" true 2>&1) || rc=$?
want "a fresh name each call, so the run creates its own" "0" "$rc"
rc=0; driver_test_db_create hp_someone_else_1 "$REPO" || rc=$?
want "an existing name cannot be created over" "1" "$rc"
rc=0; driver_test_db_drop hp_someone_else_1 >/dev/null 2>&1 || rc=$?
want "and is still not this run's to drop" "1" "$rc"
want "it survives" "appdb hp_someone_else_1" "$(left)"
rm -f "$DBS/appdb" "$DBS/hp_someone_else_1"

echo "--- a template with no {name} would point at someone's database: refused ---"
reset_logs
cfg_db "$(jq -nc '{urlTemplate:"postgresql://u:p@localhost:5432/appdb", admin:"postgresql://u:p@localhost:5432/postgres"}')"
run_db "bash feat.db.test.sh"
want "it is 125" "125" "$rc"
want_in "saying why" 'urlTemplate has no \{name\}' "$why"
want "nothing was created" "" "$(cat "$FIX/pg.log")"

echo "--- the steps that run tests get one too, dropped when the step ends ---"
reset_logs
cfg_db "$(jq -nc --arg s "$SETUP" '{urlTemplate:"postgresql://u:p@localhost:5432/{name}", admin:"postgresql://u:p@localhost:5432/postgres", setup:$s}')"
cat > "$FIX/claude-db" <<SH
#!/usr/bin/env bash
printf '%s\n' "\${DATABASE_URL:-}" >> "$FIX/seen.log"
exec "$BIN/claude" "\$@"
SH
chmod +x "$FIX/claude-db"
driver_state_init 701
fix_brief build ""; fix_ai build '{"ok":true}'
DRIVER_CLAUDE="$FIX/claude-db" driver_ai_step 701 build >/dev/null 2>&1 || true
want "the build step ran with a database" "1" "$(grep -c '^postgresql://.*/hp_701_' "$FIX/seen.log")"
want "the one setup ran on" "$(cat "$FIX/setup.log")" "$(cat "$FIX/seen.log")"
want "dropped after" "$(created)" "$(dropped)"
want "none is left" "" "$(left)"
reset_logs
fix_brief plan ""; fix_ai plan '{"ok":true}'
DRIVER_CLAUDE="$FIX/claude-db" driver_ai_step 701 plan >/dev/null 2>&1 || true
want "a step that runs no tests gets none" "" "$(cat "$FIX/seen.log")"
want "and creates none" "" "$(cat "$FIX/pg.log")"

echo "--- a database that does not answer in time is waited for, not refused ---"
# Load 42 and 59 on 10 cores: the setup's connect timed out with the server up, and
# a finished build was parked on it.
FLAKY=$(jq -nc --arg s "bash $BIN/flaky-setup" '{urlTemplate:"postgresql://u:p@localhost:5432/{name}", admin:"postgresql://u:p@localhost:5432/postgres", setup:$s}')
cfg_db "$FLAKY"
export DRIVER_TEST_DB_RETRY_DELAY=0
P1001="Error: P1001: Can't reach database server at \`localhost:5432\`"
reset_logs; echo 2 > "$FIX/setup-flaky"; printf '%s\n' "$P1001" > "$FIX/setup-msg"
run_db "bash feat.db.test.sh"
want "the run waits and passes" "0" "$rc"
want "the setup ran three times" "3" "$(calls)"
want "the log says it waited, twice" "2" "$(waits)"
want_in "with the load and the wait" 'the test database did not answer \(load [0-9a-z]+\); trying again in 0s \(1 of 3\)' "$(cat "$TLOG")"
want "on the same database: one was created, not three" "1" "$(created | wc -l | tr -d ' ')"
want "the test saw a database" "1" "$(grep -c '^postgresql://' "$FIX/seen.log")"
want "dropped" "$(created)" "$(dropped)"
want "none is left" "" "$(left)"

echo "--- every message a connect timeout comes in is waited for ---"
for msg in "Error: P1001" "Can't reach database server at localhost:5432" "timeout exceeded when trying to connect" \
           "Connection terminated due to connection timeout" "psql: error: could not connect to server: Operation timed out"; do
  reset_logs; echo 1 > "$FIX/setup-flaky"; printf '%s\n' "$msg" > "$FIX/setup-msg"
  rc=0; driver_test_db_create hp_701_1_1 "$REPO" 2>/dev/null || rc=$?
  want "'$msg' is tried again and passes" "0 2 1" "$rc $(calls) $(waits)"
  driver_test_db_drop hp_701_1_1 >/dev/null 2>&1
done

echo "--- one that never answers stops at the cap, and says it was a timeout ---"
reset_logs; echo 99 > "$FIX/setup-flaky"; printf '%s\n' "$P1001" > "$FIX/setup-msg"
run_db "bash feat.db.test.sh"
want "it is 125, a database not made" "125" "$rc"
want "the setup ran once and three more times" "4" "$(calls)"
want "it waited three times" "3" "$(waits)"
want_in "in the same words as any failed setup" "setup \(bash .*flaky-setup\) failed with exit 1: Error: P1001: Can't reach database server" "$why"
want_in "naming the timeout" 'a connect timeout, not a refusal: the test database did not answer in 4 tries \(load [0-9a-z]+\)' "$why"
want "the test never ran" "" "$(cat "$FIX/seen.log")"
want "the half-made database was dropped" "$(created)" "$(dropped)"
want "none is left" "" "$(left)"

echo "--- the wait doubles, and the number of tries is the project's to set ---"
reset_logs; echo 99 > "$FIX/setup-flaky"
rc=0; DRIVER_TEST_DB_RETRY_DELAY=1 DRIVER_TEST_DB_RETRIES=2 driver_test_db_create hp_701_1_2 "$REPO" 2>/dev/null || rc=$?
want "it fails after two more tries" "1 3" "$rc $(calls)"
want "waiting 1s then 2s" "trying again in 1s (1 of 2)|trying again in 2s (2 of 2)" "$(sed -n 's/.*\(trying again in .*\)$/\1/p' "$TLOG" | tr '\n' '|' | sed 's/|$//')"
want_in "and says 3 tries" 'did not answer in 3 tries' "$DRIVER_TEST_DB_WHY"
reset_logs
rc=0; DRIVER_TEST_DB_RETRIES=0 driver_test_db_create hp_701_1_3 "$REPO" 2>/dev/null || rc=$?
want "with no more tries it fails on the first, unwaited" "1 1 0" "$rc $(calls) $(waits)"

echo "--- a migration that fails is not a timeout: it fails at once ---"
reset_logs; echo 99 > "$FIX/setup-flaky"; echo 'Error: P3018: A migration failed to apply. Migration name: 42_add_col' > "$FIX/setup-msg"
run_db "bash feat.db.test.sh"
want "it is 125" "125" "$rc"
want "the setup ran once" "1 1" "$(calls) $(created | wc -l | tr -d ' ')"
want "nothing was waited for" "0" "$(waits)"
want_in "in the words it always had" 'setup \(bash .*flaky-setup\) failed with exit 1: Error: P3018: A migration failed to apply. Migration name: 42_add_col' "$why"
want_not_in "and no word of a timeout" 'connect timeout|did not answer' "$why"
want "dropped" "$(created)" "$(dropped)"

echo "--- a server that is down is not waited for ---"
reset_logs; echo 99 > "$FIX/setup-flaky"; printf '%s\n' "$P1001" > "$FIX/setup-msg"; echo 2 > "$FIX/pg-isready-rc"
rc=0; driver_test_db_create hp_701_1_4 "$REPO" 2>/dev/null || rc=$?
want "it fails on the first try" "1 1 0" "$rc $(calls) $(waits)"
want_in "saying the server is not answering" 'failed with exit 1: Error: P1001.*the database server is not answering at all \(pg_isready\)' "$DRIVER_TEST_DB_WHY"
want_in "asked through the admin URL" '^pg_isready .*-d postgresql://u:p@localhost:5432/postgres' "$(grep '^pg_isready' "$FIX/pg.log" | head -1)"
want "and the half-made database was dropped" "" "$(left)"
echo 0 > "$FIX/pg-isready-rc"; echo 0 > "$FIX/setup-flaky"

echo "--- createdb that times out is waited for too ---"
reset_logs; echo 2 > "$FIX/createdb-flaky"; echo 'createdb: error: could not connect to server: Operation timed out' > "$FIX/createdb-msg"
run_db "bash feat.db.test.sh"
want "the run waits and passes" "0" "$rc"
want "it waited twice" "2" "$(waits)"
want "createdb ran three times" "3" "$(grep -c '^createdb ' "$FIX/pg.log")"
want "both dropped, none left" "$(created | sort -u)|" "$(dropped | sort)|$(left)"
reset_logs; echo 99 > "$FIX/createdb-flaky"
rc=0; driver_test_db_create hp_701_1_5 "$REPO" 2>/dev/null || rc=$?
want "one that never answers stops at the cap" "1 4 3" "$rc $(grep -c '^createdb ' "$FIX/pg.log") $(waits)"
want_in "in createdb's words, naming the timeout" 'could not be created \(createdb exit 1\): createdb: error: could not connect to server.*a connect timeout, not a refusal: the test database did not answer in 4 tries' "$DRIVER_TEST_DB_WHY"
want "nothing was dropped — nothing was made" "" "$(dropped)"

echo "--- a refused connection is a refusal, as it always was ---"
reset_logs; echo 99 > "$FIX/createdb-flaky"
echo 'createdb: error: connection to server at "localhost" (::1), port 5432 failed: Connection refused' > "$FIX/createdb-msg"
rc=0; driver_test_db_create hp_701_1_6 "$REPO" 2>/dev/null || rc=$?
want "it fails at once" "1 1 0" "$rc $(grep -c '^createdb ' "$FIX/pg.log") $(waits)"
want_not_in "in the words it always had, no timeout named" 'connect timeout|not answering' "$DRIVER_TEST_DB_WHY"
echo 0 > "$FIX/createdb-flaky"
unset DRIVER_TEST_DB_RETRY_DELAY

echo "--- with no tests.db, nothing changes ---"
reset_logs
cfg_db null
run_db "bash feat.db.test.sh"
want "the command runs as it is, and the db test skips itself" "0" "$rc"
want "no database was created" "" "$(cat "$FIX/pg.log")"
want "the test ran once" "1" "$(wc -l < "$FIX/seen.log" | tr -d ' ')"
want "and saw no DATABASE_URL" "0" "$(grep -c . "$FIX/seen.log")"

suite_end "$FAILED"
