#!/usr/bin/env bash
# =============================================================================
# Backups pull request 1 (TCP Backup Routine v1.4, sections 3 to 5 and the
# acceptance tests in section 8).
#
# Most checks sign in AS tcp_backup itself (a real login session, not
# "set role"), because that is how the backup job will connect: the role's
# own settings, such as read-only by default, only apply to a real login.
#
#   A. The role: exactly the attributes and the one membership it should
#      have, and no password.
#   B. Reading: it sees every row of every TCP table and of the two login
#      tables, row-level security included. A role with pg_read_all_data but
#      WITHOUT bypassrls sees nothing in a protected table, and pg_dump's
#      setting (row_security = off) stops it with an error: the two
#      permissions really are separate.
#   C. Writing: even inside a read-write transaction, every insert, change,
#      delete and empty-the-table on every TCP table and on the login tables
#      is refused, and so is creating anything.
#   D. Functions: it may run record_backup_run, backup_figures and
#      release_fingerprint, and NO other TCP function. Nobody else (anon,
#      authenticated, service_role, the public) may run record_backup_run.
#   E. record_backup_run: refused in the role's default read-only
#      transaction, works in its own read-write one; every rule (kinds,
#      run id, manifest, files, created-before-verified, checks, errors,
#      repeats, no backdating).
#   F. website_status: the warnings for copies twice a day and for the Free
#      plan's limits.
#   G. One moment: inside the job's frozen snapshot the figures don't move
#      while someone adds a payment, and a session that imports the same
#      snapshot counts exactly the same; while the snapshot session holds
#      its locks, a migration changing a table has to wait.
#   H. backup_figures gives the same answer to tcp_backup and the owner of
#      the database, and spots a staff member whose login is missing.
# =============================================================================
set -euo pipefail
DB="${TCP_TEST_DB:?run this through run-tests.sh}"
OWNER="11111111-1111-1111-1111-111111111111"
SHA="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
SHA2="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
q()   { psql -X -q -t -A -v ON_ERROR_STOP=1 -d "$DB" -c "$1"; }                 # as the database owner
bk()  { psql -X -q -t -A -v ON_ERROR_STOP=1 -U tcp_backup -d "$DB" -c "$1"; }   # signed in as tcp_backup
own() { psql -X -q -t -A -v ON_ERROR_STOP=1 -d "$DB" -c "set request.jwt.claim.sub = '$OWNER'; set role authenticated;" -c "$1"; }
fail() { echo "TEST FAILED: $1"; exit 1; }
# Runs SQL that must be refused; passes only if the refusal mentions $2.
refused() {
  local out
  if out=$(eval "$1" 2>&1); then fail "$3: was allowed"; fi
  [[ "$out" == *"$2"* ]] || fail "$3: refused, but not with \"$2\": $out"
}
# A passed "created" details object: three files with sizes and fingerprints.
files() {
  echo "{\"schema.sql\":{\"bytes\":${1:-100},\"sha256\":\"$SHA\"},\"data.sql\":{\"bytes\":200,\"sha256\":\"$SHA\"},\"logins.sql\":{\"bytes\":30,\"sha256\":\"$SHA\"}}"
}
run_rec() {  # kind passed run manifest details  (as tcp_backup, read-write)
  bk "begin read write; select public.record_backup_run('$1', $2, '$3', '$4', '$5'::jsonb); commit;"
}

# Some business rows, so row-level security has something to hide.
q "insert into public.customers (code, name, phone) values ('C9001', 'Backup Test Customer', '+233200000001');" >/dev/null
q "insert into auth.identities (id, user_id, provider, provider_id, identity_data)
   select gen_random_uuid(), u.id, 'email', u.id::text, jsonb_build_object('sub', u.id::text, 'email', u.email)
     from auth.users u;" >/dev/null

# ------------------------------------------------------------------ A. role
[ "$(q "select concat_ws(',', rolcanlogin, rolinherit, rolbypassrls, rolsuper, rolcreaterole, rolcreatedb, rolreplication, rolconnlimit)
          from pg_roles where rolname = 'tcp_backup'")" = "t,t,t,f,f,f,f,4" ] || fail "A1 role attributes"
[ "$(q "select rolpassword is null from pg_authid where rolname = 'tcp_backup'")" = "t" ] || fail "A2 the role must have no password"
[ "$(q "select string_agg(r.rolname, ',' order by r.rolname) from pg_auth_members m
          join pg_roles r on r.oid = m.roleid join pg_roles u on u.oid = m.member where u.rolname = 'tcp_backup'")" \
  = "pg_read_all_data" ] || fail "A3 the only membership is pg_read_all_data"
[ "$(bk "show default_transaction_read_only")" = "on" ] || fail "A4 a tcp_backup session starts read-only"
[ "$(q "select count(*) from pg_auth_members m join pg_roles r on r.oid = m.roleid
          join pg_roles u on u.oid = m.member where r.rolname = 'tcp_backup'")" = "0" ] || fail "A5 nobody is a member of tcp_backup"

# ------------------------------------------------------------------ B. reading
TABLES=$(q "select string_agg(format('%I.%I', n.nspname, c.relname), ' ' order by n.nspname, c.relname)
              from pg_class c join pg_namespace n on n.oid = c.relnamespace
             where (n.nspname in ('public', 'tcp_private') and c.relkind in ('r', 'p'))
                or (n.nspname = 'auth' and c.relname in ('users', 'identities'))")
[ "$(q "select count(*) from pg_class c join pg_namespace n on n.oid = c.relnamespace
          where n.nspname = 'public' and c.relkind = 'r' and not c.relrowsecurity")" = "0" ] \
  || fail "B0 every public table has row-level security (the premise of these tests)"
for t in $TABLES; do
  a=$(q "select count(*) from $t"); b=$(bk "set row_security = off; select count(*) from $t")
  [ "$a" = "$b" ] || fail "B1 $t: the owner counts $a rows, tcp_backup $b"
done
[ "$(q "select count(*) from public.staff")" -gt 0 ] || fail "B2 the test needs staff rows"
# Without bypassrls: pg_read_all_data alone hides protected rows, and pg_dump's setting stops.
q "create role tcp_test_reader nologin; grant pg_read_all_data to tcp_test_reader;" >/dev/null
[ "$(q "set role tcp_test_reader; select count(*) from public.staff")" = "0" ] \
  || fail "B3 pg_read_all_data alone should not get past row-level security"
refused "q \"set role tcp_test_reader; set row_security = off; select count(*) from public.staff\"" \
  "row-level security" "B4 pg_dump's row_security = off without bypassrls"
q "drop owned by tcp_test_reader; drop role tcp_test_reader;" >/dev/null

# ------------------------------------------------------------------ C. writing
# One read-write transaction per table; every statement must be refused for lack of rights.
for t in $TABLES; do
  col=$(q "select quote_ident(attname) from pg_attribute where attrelid = '$t'::regclass and attnum > 0
            and not attisdropped and attidentity = '' and attgenerated = '' order by attnum limit 1")
  for stmt in "insert into $t default values" "update $t set $col = $col where false" \
              "delete from $t where false" "truncate $t"; do
    refused "bk \"begin read write; $stmt; commit;\"" "permission denied" "C1 $stmt"
  done
done
refused "bk \"begin read write; create table public.tcp_backup_was_here (x int); commit;\"" "permission denied" "C2 create table"
refused "bk \"begin read write; create schema tcp_backup_was_here; commit;\"" "permission denied" "C3 create schema"
refused "bk \"begin read write; create function public.tcp_backup_fn() returns int language sql as 'select 1'; commit;\"" \
  "permission denied" "C4 create function"
refused "bk \"begin read write; alter table public.products add column x int; commit;\"" "must be owner" "C5 alter table"

# ------------------------------------------------------------------ D. functions
ALLOWED="public.record_backup_run tcp_private.backup_figures tcp_private.release_fingerprint"
CAN=$(q "select coalesce(string_agg(n.nspname || '.' || p.proname, ' ' order by n.nspname || '.' || p.proname), '')
           from pg_proc p join pg_namespace n on n.oid = p.pronamespace
          where n.nspname in ('public', 'tcp_private')
            and has_function_privilege('tcp_backup', p.oid, 'execute')")
[ "$CAN" = "$ALLOWED" ] || fail "D1 tcp_backup may run exactly: $ALLOWED (it may run: $CAN)"
for who in anon authenticated service_role; do
  [ "$(q "select has_function_privilege('$who', 'public.record_backup_run(text, boolean, text, text, jsonb)', 'execute')")" = "f" ] \
    || fail "D2 $who may run record_backup_run"
done
[ "$(q "select coalesce(bool_or(a.grantee = 0), false) from pg_proc p, aclexplode(p.proacl) a
          where p.oid = 'public.record_backup_run(text, boolean, text, text, jsonb)'::regprocedure")" = "f" ] \
  || fail "D2 the public may run record_backup_run"
FILES=$(files)
refused "own \"select public.record_backup_run('created', true, 'r1', '$SHA', '\$FILES'::jsonb)\"" "permission denied" "D3 the owner's web session"
refused "bk \"begin read write; select public.record_backup_event('off_site', true, now(), 'x', gen_random_uuid()); commit;\"" \
  "permission denied" "D4 tcp_backup typing an owner record"
refused "bk \"select public.website_status()\"" "permission denied" "D5 tcp_backup reading website_status"
# The fixed search path: nothing the caller sets changes what the function refers to.
[ "$(q "select proconfig = array['search_path=\"\"'] from pg_proc where oid = 'public.record_backup_run(text, boolean, text, text, jsonb)'::regprocedure")" \
  = "t" ] || fail "D6 record_backup_run must have an empty, fixed search path"
[ "$(q "select prosecdef and pg_get_userbyid(proowner) = current_user from pg_proc
          where oid = 'public.record_backup_run(text, boolean, text, text, jsonb)'::regprocedure")" = "t" ] \
  || fail "D7 record_backup_run runs with the rights of the database owner"
[ "$(q "select not prosecdef from pg_proc where oid = 'tcp_private.backup_figures()'::regprocedure")" = "t" ] \
  || fail "D8 backup_figures runs with the caller's rights"

# ------------------------------------------------------------------ E. record_backup_run
DETAILS="{\"files\":$FILES}"
refused "bk \"select public.record_backup_run('created', true, 'r1', '$SHA', '\$DETAILS'::jsonb)\"" \
  "read-only transaction" "E1 in the role's default read-only transaction"
refused "run_rec restore_tested true r1 $SHA '$(files)'" 'only "created" or "verified"' "E2 restore_tested"
refused "run_rec off_site true r1 $SHA '$(files)'" 'only "created" or "verified"' "E3 off_site"
refused "run_rec created true 'r 1' $SHA '$(files)'" "A run id is needed" "E4 run id with a space"
refused "run_rec created true r1 abc '$(files)'" "sha256" "E5 bad manifest fingerprint"
refused "run_rec created true r1 $SHA '[]'" "JSON object" "E6 details not an object"
refused "run_rec created true r1 $SHA '{\"files\":{\"schema.sql\":{\"bytes\":1,\"sha256\":\"$SHA\"},\"data.sql\":{\"bytes\":1,\"sha256\":\"$SHA\"}}}'" \
  "logins.sql" "E7 a file missing"
refused "run_rec created true r1 $SHA '{\"files\":$(files 0)}'" "schema.sql" "E8 an empty file"
refused "run_rec created true r1 $SHA '{\"files\":{\"schema.sql\":{\"bytes\":1,\"sha256\":\"x\"},\"data.sql\":{\"bytes\":1,\"sha256\":\"$SHA\"},\"logins.sql\":{\"bytes\":1,\"sha256\":\"$SHA\"}}}'" \
  "schema.sql" "E9 a damaged fingerprint"
refused "run_rec created false r1 $SHA '{}'" "say what went wrong" "E10 a failure without its error"
refused "run_rec verified true r1 $SHA '{\"files\":$(files),\"checks\":{\"figures\":true}}'" \
  "after the same run recorded it as created" "E11 verified before created"
ID=$(run_rec created true r1 $SHA "{\"files\":$(files),\"database_bytes\":15000000}")
[ "$(run_rec created true r1 $SHA "{\"files\":$(files),\"database_bytes\":15000000}")" = "$ID" ] || fail "E12 the same record twice is one record"
refused "run_rec created true r1 $SHA '{\"files\":$(files 101)}'" "already recorded a different" "E13 a different record for the same run"
refused "run_rec verified true r1 $SHA2 '{\"files\":$(files),\"checks\":{\"figures\":true}}'" \
  "after the same run recorded it as created" "E14 verified with another manifest"
refused "run_rec verified true r1 $SHA '{\"files\":$(files 999),\"checks\":{\"figures\":true}}'" \
  "not the files that were recorded" "E15 verified with other files"
refused "run_rec verified true r1 $SHA '{\"files\":$(files),\"checks\":{}}'" "every one passed" "E16 no checks"
refused "run_rec verified true r1 $SHA '{\"files\":$(files),\"checks\":{\"figures\":true,\"logins\":false}}'" \
  "every one passed" "E17 a check that failed"
run_rec verified true r1 $SHA "{\"files\":$(files),\"checks\":{\"figures\":true,\"logins\":true,\"sign_in\":true},\"database_bytes\":15000000,\"stored_copies_bytes\":1000000}" >/dev/null
run_rec created false r2 $SHA2 '{"error":"tcp-test did not answer (paused?)"}' >/dev/null
[ "$(q "select count(*) from public.backup_events where run_id is not null and recorded_by is null
          and happened_at > now() - interval '1 minute' and recorded_at > now() - interval '1 minute'")" = "3" ] \
  || fail "E18 the three job records, stamped now, by nobody in particular"
[ "$(q "select evidence from public.backup_events where run_id = 'r2'")" \
  = "Backup job run r2: making the copy failed. tcp-test did not answer (paused?)" ] || fail "E19 failure evidence"
refused "bk \"begin read write; update public.backup_events set passed = true where run_id = 'r2'; commit;\"" \
  "permission denied" "E20 tcp_backup changing a record"

# ------------------------------------------------------------------ F. warnings
W=$(own "select public.website_status() -> 'backup_warnings'")
[ "$W" = '["The last backup copy failed", "No off-site copy has been recorded yet", "No restore test has been recorded yet"]' ] \
  || fail "F1 a failed copy is warned about at once: $W"
run_rec created true r3 $SHA2 "{\"files\":$(files),\"downloaded_bytes\":1000000000}" >/dev/null
run_rec verified true r3 $SHA2 "{\"files\":$(files),\"checks\":{\"figures\":true},\"database_bytes\":400000000,\"stored_copies_bytes\":400000000}" >/dev/null
q "insert into public.backup_events (kind, passed, happened_at, evidence, request_id, request_fingerprint, run_id, manifest_sha256, details)
   values ('created', true, now() - interval '3 days', 'old', gen_random_uuid(), 'x', 'r4', '$SHA', '{\"downloaded_bytes\": 1300000000}');" >/dev/null
W=$(own "select public.website_status() -> 'backup_warnings'")
[ "$W" = '["No off-site copy has been recorded yet", "No restore test has been recorded yet", "The database is over 350 MB (the Free plan allows 500 MB)", "Stored backup copies are over 350 MB (GitHub Free allows 500 MB)", "Backup copies used over 2 GB of bandwidth in the last 30 days (the Free plan allows 5 GB a month)"]' ] \
  || fail "F2 the Free plan's limits: $W"
q "insert into public.backup_events (kind, passed, happened_at, evidence, request_id, request_fingerprint, run_id, manifest_sha256, details)
   values ('created', true, now() - interval '2 days', 'older', gen_random_uuid(), 'x', 'r5', '$SHA', '{}'),
          ('verified', true, now() - interval '2 days', 'older', gen_random_uuid(), 'x', 'r5', '$SHA', '{}');" >/dev/null
q "set session_replication_role = replica; delete from public.backup_events where run_id in ('r1', 'r2', 'r3', 'r4');" >/dev/null
W=$(own "select public.website_status() -> 'backup_warnings'")
[ "$W" = '["No backup copy in the last day", "No verified backup in the last day", "No off-site copy has been recorded yet", "No restore test has been recorded yet"]' ] \
  || fail "F3 copies older than a day: $W"

# ------------------------------------------------------------------ G. one moment
# Session A: exactly what the job does. Kept open with a coprocess.
coproc A { psql -X -q -t -A -v ON_ERROR_STOP=1 -U tcp_backup -d "$DB" 2>&1; }
A_IN=${A[1]} A_OUT=${A[0]} A_KEEP_PID=$A_PID
say() { echo "$1" >&"$A_IN"; }
hear() { local line; IFS= read -r -t 20 line <&"$A_OUT" || fail "G: session A did not answer"; echo "$line"; }
LOCKS=$(q "select string_agg(format('%I.%I', n.nspname, c.relname), ', ' order by n.nspname, c.relname)
             from pg_class c join pg_namespace n on n.oid = c.relnamespace
            where (n.nspname in ('public', 'tcp_private') and c.relkind in ('r', 'p'))
               or (n.nspname = 'auth' and c.relname in ('users', 'identities'))")
say "begin isolation level repeatable read read only;"
say "set lock_timeout = '60s'; set idle_in_transaction_session_timeout = 0;"
say "lock table $LOCKS in access share mode;"
say "select pg_export_snapshot();"
SNAP=$(hear)
[[ "$SNAP" =~ ^[0-9A-F-]+$ ]] || fail "G1 no snapshot id: $SNAP"
say "select tcp_private.backup_figures()::text;"
F1=$(hear)
# Someone records a payment-sized change meanwhile (a new customer here) and commits.
q "insert into public.customers (code, name, phone) values ('C9002', 'Arrived during the backup', '+233200000002');" >/dev/null
say "select tcp_private.backup_figures()::text;"
F2=$(hear)
[ "$F1" = "$F2" ] || fail "G2 the figures moved inside the frozen snapshot"
# Another session adopts the same moment, as pg_dump --snapshot does.
F3=$(psql -X -q -t -A -v ON_ERROR_STOP=1 -U tcp_backup -d "$DB" \
       -c "begin isolation level repeatable read read only; set transaction snapshot '$SNAP'; select tcp_private.backup_figures()::text; commit;")
[ "$F1" = "$F3" ] || fail "G3 a session adopting the snapshot counts differently"
F4=$(bk "select tcp_private.backup_figures()::text")
[ "$F1" != "$F4" ] || fail "G4 a fresh count should include the new customer"
# A migration that changes a table has to wait for the backup.
refused "q \"set lock_timeout = '1s'; alter table public.customers add column during_backup int;\"" \
  "lock timeout" "G5 a table change while the backup holds its locks"
say "commit;"
exec {A_IN}>&-; wait "$A_KEEP_PID" 2>/dev/null || true
# The snapshot ended with session A: adopting it now fails, so a late dump can't use another moment.
out=$(psql -X -q -t -A -v ON_ERROR_STOP=1 -U tcp_backup -d "$DB" \
        -c "begin isolation level repeatable read; set transaction snapshot '$SNAP'; commit;" 2>&1) \
  && fail "G6 a snapshot was adopted after its session ended"
[[ "$out" == *"invalid snapshot identifier"* || "$out" == *"does not exist"* ]] || fail "G6 unexpected: $out"

# ------------------------------------------------------------------ H. figures
[ "$(bk "select tcp_private.backup_figures()::text")" = "$(q "select tcp_private.backup_figures()::text")" ] \
  || fail "H1 tcp_backup and the owner count the same"
[ "$(q "select tcp_private.backup_figures() -> 'logins' ->> 'staff_without_login'")" = "0" ] || fail "H2 every staff member has a login"
[ "$(q "select tcp_private.backup_figures() -> 'logins' ->> 'active_staff_without_email_identity'")" = "0" ] || fail "H3 identities"
[ "$(q "select tcp_private.backup_figures() -> 'releases' ->> 'all_fingerprints_recompute'")" = "true" ] || fail "H4 releases recompute"
q "set session_replication_role = replica; delete from auth.identities where user_id = '$OWNER'; delete from auth.users where id = '$OWNER';" >/dev/null
[ "$(q "select tcp_private.backup_figures() -> 'logins' ->> 'staff_without_login'")" = "1" ] || fail "H5 a missing login is spotted"

echo "backups: all checks passed"
