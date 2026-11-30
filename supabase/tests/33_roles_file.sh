#!/usr/bin/env bash
# =============================================================================
# supabase/roles.sql stays in step with the migrations (TCP Backup Routine,
# section 3, "No roles file").
#   A. The block between the @@TCP-ROLES markers is identical, character for
#      character, in supabase/roles.sql and in the migration that creates
#      tcp_backup.
#   B. Running roles.sql on a database that already has the role changes
#      nothing (a restore may run it more than once).
#   C. Every role a migration creates is in roles.sql: the migrations create
#      no role other than tcp_backup.
# =============================================================================
set -euo pipefail
DB="${TCP_TEST_DB:?run this through run-tests.sh}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
q() { psql -X -q -t -A -v ON_ERROR_STOP=1 -d "$DB" -c "$1"; }
fail() { echo "TEST FAILED: $1"; exit 1; }
block() { sed -n '/@@TCP-ROLES-BEGIN/,/@@TCP-ROLES-END/p' "$1"; }

# A
FROM_MIGRATIONS=$(for f in "$HERE"/migrations/*.sql; do block "$f"; done)
[ -n "$FROM_MIGRATIONS" ] || fail "A1 no roles block found in the migrations"
[ "$FROM_MIGRATIONS" = "$(block "$HERE/roles.sql")" ] || fail "A2 roles.sql differs from the migration's roles block"

# B
before=$(q "select concat_ws(',', rolcanlogin, rolinherit, rolbypassrls, rolsuper, rolcreaterole, rolcreatedb,
                              rolreplication, rolconnlimit, rolconfig::text)
              from pg_roles where rolname = 'tcp_backup'")
psql -X -q -v ON_ERROR_STOP=1 -d "$DB" -f "$HERE/roles.sql" >/dev/null
psql -X -q -v ON_ERROR_STOP=1 -d "$DB" -f "$HERE/roles.sql" >/dev/null
after=$(q "select concat_ws(',', rolcanlogin, rolinherit, rolbypassrls, rolsuper, rolcreaterole, rolcreatedb,
                             rolreplication, rolconnlimit, rolconfig::text)
             from pg_roles where rolname = 'tcp_backup'")
[ "$before" = "$after" ] || fail "B1 running roles.sql again changed the role: $before -> $after"

# C
created=$(grep -hoiE "create role [a-z_]+" "$HERE"/migrations/*.sql | awk '{print tolower($3)}' | sort -u | tr '\n' ' ')
[ "$created" = "tcp_backup " ] || fail "C1 the migrations create roles not covered by roles.sql: $created"

echo "roles file: in step"
