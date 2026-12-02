#!/usr/bin/env bash
# =============================================================================
# The prepared removal of backups pull request 1
# (supabase/rollback/20261130120000_backups_pr1_remove.sql) puts the database
# back exactly as it was: its whole structure, functions and rights are
# compared with a database that never had the migration.
# (The last step, dropping the tcp_backup role, can't run here because the
# test databases share one server and the others still use the role; on a
# real project it runs.)
# =============================================================================
set -euo pipefail
DB="${TCP_TEST_DB:?run this through run-tests.sh}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fail() { echo "TEST FAILED: $1"; exit 1; }
P=(psql -X -q -v ON_ERROR_STOP=1)
OLD="${DB}_before_backups"
createdb "$OLD"
"${P[@]}" -d "$OLD" -f "$HERE/tests/support/supabase_stub.sql" >/dev/null
# Later migrations that build on backups PR 1 are removed first on a real
# project (newest first), so they are left out of the comparison database too
# and their own removal runs before PR 1's below.
BUILDS_ON_IT="20261202170000_backup_second_trigger.sql"
for m in "$HERE"/migrations/*.sql; do
  # Every migration except the backups one and those that build on it (other
  # later migrations stay, so the two databases differ only by what the
  # removals should undo).
  b="$(basename "$m")"
  [ "$b" != "20261130120000_backups_pr1.sql" ] && [[ " $BUILDS_ON_IT " != *" $b "* ]] && "${P[@]}" -d "$OLD" -f "$m" >/dev/null
done
"${P[@]}" -d "$OLD" -f "$HERE/seed.sql" >/dev/null
"${P[@]}" -d "$OLD" -f "$HERE/tests/support/test_helpers.sql" >/dev/null

# Some records the removal must take away: an off-site record and a job record.
"${P[@]}" -d "$DB" -c "insert into public.backup_events (kind, passed, happened_at, evidence, request_id, request_fingerprint)
                       values ('off_site', true, now(), 'Drive', gen_random_uuid(), 'x'),
                              ('restore_tested', true, now(), 'Drill', gen_random_uuid(), 'y');" >/dev/null
"${P[@]}" -d "$OLD" -c "insert into public.backup_events (kind, passed, happened_at, evidence, request_id, request_fingerprint)
                        values ('restore_tested', true, now(), 'Drill', gen_random_uuid(), 'y');" >/dev/null

for b in $BUILDS_ON_IT; do
  "${P[@]}" -d "$DB" -f "$HERE/rollback/${b%.sql}_remove.sql" >/dev/null
done
out=$("${P[@]}" -d "$DB" -f "$HERE/rollback/20261130120000_backups_pr1_remove.sql" 2>&1) && true
[[ "$out" == *"cannot be dropped because some objects depend on it"* || -z "$out" ]] || fail "the removal stopped early: $out"

dump() { pg_dump -s -d "$1" | grep -vE '^(--|$)|^\\(un)?restrict ' ; }
diff <(dump "$OLD") <(dump "$DB") > /tmp/backups_removal.diff 2>&1 || fail "structure differs after the removal: $(head -40 /tmp/backups_removal.diff)"
[ "$("${P[@]}" -t -A -d "$DB" -c "select string_agg(kind, ',' order by kind) from public.backup_events")" = "restore_tested" ] \
  || fail "the removal should keep the owner's restore record and nothing of the job's or off-site"
echo "backups removal: puts everything back"
