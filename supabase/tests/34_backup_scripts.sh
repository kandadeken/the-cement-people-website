#!/usr/bin/env bash
# =============================================================================
# The backup scripts themselves, end to end, on local throwaway databases
# (TCP Backup Routine v1.4, section 3 and acceptance tests 2 to 5).
# supabase/backup/make-copy.sh runs AS tcp_backup against the test database;
# supabase/backup/check-copy.sh restores into a second, empty database.
# (The same scripts against a real local Supabase, with the sign-in test,
# run in the "Backup acceptance" GitHub workflow.)
#
#   A. A copy restores and passes every check; no password hash, token,
#      pending change or phone number is copied; unknown login JSON keys are left out and
#      named in the manifest.
#   B. One moment: a customer added while the copy is being made is in
#      neither the copy nor its figures (and the restored copy still matches
#      its figures); the next copy has it.
#   C. Session A ended before the dumps: the run fails, no copy is left.
#   D. A migration that finishes during the copy: the run fails.
#   E. A migration that changes a table waits for the copy (lock timeout).
#   F. A role outside Supabase's standard set and roles.sql: the run fails.
#   G. A login with a password hash (Supabase gives logins made by an emailed
#      code a random one): the copy goes ahead, the hash is not copied, and
#      the manifest counts it.
#   G2. A login marked as a Supabase super admin: the run stops; the copy
#      never carries that flag (it is always written false), and a copy with
#      it slipped in fails its check.
#   H. Run as an administrator instead of tcp_backup: refused.
#   I. Damaged copies are never passed: a missing, empty or changed file; and,
#      with the manifest's fingerprints made to match so only the contents
#      can give them away: a login removed, a login's id changed, an
#      identity unlinked, a staff role altered.
# =============================================================================
set -euo pipefail
DB="${TCP_TEST_DB:?run this through run-tests.sh}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
W="$(mktemp -d)"
trap 'rm -rf "$W"' EXIT
q() { psql -X -q -t -A -v ON_ERROR_STOP=1 -d "$DB" -c "$1"; }
fail() { echo "TEST FAILED: $1"; exit 1; }
URL() { echo "postgresql://$1@/$2?host=$PGHOST&port=$PGPORT"; }
make_copy() {  # out-dir [extra env...]
  local out="$1"; shift
  env "$@" SOURCE_DB_URL="$(URL tcp_backup "$DB")" OUT_DIR="$out" PROJECT_LABEL=test RUN_ID=t \
    bash "$HERE/backup/make-copy.sh" 2>"$out.log"
}
n_target=0
check_copy() {  # copy-dir -> exit code of check-copy.sh, into a brand-new empty database
  n_target=$((n_target + 1)); local t="${DB}_restore_$n_target"
  createdb "$t"
  psql -X -q -v ON_ERROR_STOP=1 -d "$t" -f "$HERE/tests/support/supabase_stub.sql" >/dev/null 2>&1
  psql -X -q -v ON_ERROR_STOP=1 -d "$t" -f "$HERE/tests/support/supabase_auth_columns.sql" >/dev/null
  COPY_DIR="$1" TARGET_DB_URL="$(URL postgres "$t")" EXPECT_MIGRATION="$LATEST" \
    bash "$HERE/backup/check-copy.sh" 2>"$1.check.log"
}
check_of() { python3 -c "import json,sys; print(str(json.load(open(sys.argv[1]))['checks'].get(sys.argv[2])).lower())" "$1/checks.json" "$2"; }
wait_for() { for _ in $(seq 1 100); do [ -e "$1" ] && return 0; sleep 0.1; done; fail "timed out waiting for $1"; }
refit_manifest() {  # make the manifest's sizes and fingerprints match the (changed) files
  python3 - "$1" <<'PY'
import hashlib, json, os, sys
d = sys.argv[1]; p = os.path.join(d, "manifest.json"); m = json.load(open(p))
for name in m["files"]:
    f = os.path.join(d, name)
    m["files"][name] = {"bytes": os.path.getsize(f), "sha256": hashlib.sha256(open(f, "rb").read()).hexdigest()}
json.dump(m, open(p, "w"), indent=2, sort_keys=True)
PY
}

# ------------------------------------------------------------------ set-up
psql -X -q -v ON_ERROR_STOP=1 -d "$DB" -f "$HERE/tests/support/supabase_auth_columns.sql" >/dev/null
LATEST=$(ls "$HERE/migrations" | tail -1 | cut -d_ -f1)
q "insert into supabase_migrations.schema_migrations
   select split_part(f, '_', 1) from unnest(string_to_array('$(ls "$HERE/migrations" | paste -sd, -)', ',')) f;" >/dev/null
q "update auth.users set aud = 'authenticated', role = 'authenticated', email_confirmed_at = now(), created_at = now(),
       raw_app_meta_data = '{\"provider\": \"email\", \"providers\": [\"email\"]}',
       raw_user_meta_data = '{\"email_verified\": true, \"favourite_colour\": \"blue\"}';
   update auth.users set recovery_token = 'a-one-time-token', email_change = 'new@test.local',
          phone = '233201234567', phone_confirmed_at = now() where id = '11111111-1111-1111-1111-111111111111';
   insert into auth.identities (id, user_id, provider, provider_id, identity_data, created_at)
   select gen_random_uuid(), id, 'email', id::text, jsonb_build_object('sub', id::text, 'email', email, 'email_verified', true), now()
     from auth.users;" >/dev/null
q "insert into public.customers (code, name, phone) values ('C9099', 'Backup Script Customer', '+233241234567');" >/dev/null

# ------------------------------------------------------------------ A. happy path
make_copy "$W/a" || fail "A1 make-copy failed: $(cat "$W/a.log")"
check_copy "$W/a" || fail "A2 check-copy failed: $(cat "$W/a.check.log")"
for c in files_match restored figures_match releases_recompute staff_have_logins active_staff_have_email_identity \
         logins_hold_no_secrets no_super_admin_logins logins_hold_no_phone_numbers migration_matches; do
  [ "$(check_of "$W/a" "$c")" = true ] || fail "A3 check $c"
done
! grep -q "a-one-time-token\|new@test.local" "$W/a/logins.sql" || fail "A4 a token or pending change was copied"
! grep -q "233201234567" "$W/a/logins.sql" || fail "A4b a phone number was copied"
python3 -c "import json,sys; m=json.load(open(sys.argv[1])); assert m['logins_phone_numbers_left_out']==1" "$W/a/manifest.json" \
  || fail "A4c the manifest should count the phone number left out"
! grep -q "favourite_colour\|blue" "$W/a/logins.sql" || fail "A5 an unknown JSON key was copied"
python3 -c "import json,sys; m=json.load(open(sys.argv[1])); assert m['logins_keys_left_out']==['auth.users.raw_user_meta_data.favourite_colour'], m['logins_keys_left_out']" \
  "$W/a/manifest.json" || fail "A6 the left-out key is not named in the manifest"
grep -q '"database_bytes"' "$W/a/details.json" || fail "A7 details.json"

# ------------------------------------------------------------------ B. one moment
before=$(q "select count(*) from public.customers")
make_copy "$W/b" BACKUP_TEST_PAUSE="$W/pause-b" & pid=$!
wait_for "$W/pause-b.ready"
q "insert into public.customers (code, name, phone) values ('C9100', 'Arrived during the copy', '+233200000100');" >/dev/null
touch "$W/pause-b.go"; wait $pid || fail "B1 make-copy failed: $(cat "$W/b.log")"
! grep -q "C9100" "$W/b/data.sql" || fail "B2 the customer added during the copy is in the copy"
python3 -c "import json,sys; m=json.load(open(sys.argv[1])); assert m['figures']['table_rows']['public.customers']==int(sys.argv[2])" \
  "$W/b/manifest.json" "$before" || fail "B3 the figures counted the customer added during the copy"
check_copy "$W/b" || fail "B4 the copy made during a write does not match its figures: $(cat "$W/b.check.log")"
make_copy "$W/b2" || fail "B5 $(cat "$W/b2.log")"
grep -q "C9100" "$W/b2/data.sql" || fail "B6 the next copy should have the new customer"

# ------------------------------------------------------------------ C. session A ended early
! make_copy "$W/c" BACKUP_TEST_END_A_EARLY=1 || fail "C1 a copy was made after its moment ended"
grep -qE 'invalid snapshot identifier|snapshot "[0-9A-F-]+" does not exist' "$W/c.log" || fail "C2 expected pg_dump to refuse the ended snapshot: $(cat "$W/c.log")"
[ ! -e "$W/c" ] || fail "C3 a failed run left files behind"

# ------------------------------------------------------------------ D. migration during the copy
make_copy "$W/d" BACKUP_TEST_PAUSE="$W/pause-d" & pid=$!
wait_for "$W/pause-d.ready"
q "insert into supabase_migrations.schema_migrations values ('29991231000000');" >/dev/null
touch "$W/pause-d.go"
! wait $pid || fail "D1 a copy was kept although a migration finished during it"
grep -q "a migration finished during the backup" "$W/d.log" || fail "D2 $(cat "$W/d.log")"
q "delete from supabase_migrations.schema_migrations where version = '29991231000000';" >/dev/null

# ------------------------------------------------------------------ E. a table change waits
make_copy "$W/e" BACKUP_TEST_PAUSE="$W/pause-e" & pid=$!
wait_for "$W/pause-e.ready"
out=$(psql -X -q -v ON_ERROR_STOP=1 -d "$DB" -c "set lock_timeout = '1s'; alter table public.payments add column during_copy int;" 2>&1) \
  && fail "E1 a table was changed while the copy held its locks"
[[ "$out" == *"lock timeout"* ]] || fail "E2 expected a lock timeout: $out"
touch "$W/pause-e.go"; wait $pid || fail "E3 $(cat "$W/e.log")"

# ------------------------------------------------------------------ F. an unknown role
q "create role tcp_rogue nologin;" >/dev/null
! make_copy "$W/f" || fail "F1 a copy was made with an unknown role present"
grep -q "tcp_rogue" "$W/f.log" || fail "F2 $(cat "$W/f.log")"
q "drop role tcp_rogue;" >/dev/null

# ------------------------------------------------------------------ G. a login with a password hash
# Supabase gives a login made by an emailed code a random password nobody
# knows. The copy goes ahead; the hash is never copied; the manifest counts it.
q "update auth.users set encrypted_password = '\$2a\$10\$abcdefghijklmnopqrstuv' where id = '22222222-2222-2222-2222-222222222222';" >/dev/null
make_copy "$W/g" || fail "G1 $(cat "$W/g.log")"
! grep -q 'abcdefghijklmnopqrstuv' "$W/g/logins.sql" || fail "G2 a password hash was copied"
python3 -c "import json,sys; assert json.load(open(sys.argv[1]))['logins_password_hashes_left_out']==1" "$W/g/manifest.json" \
  || fail "G3 the manifest should count the hash left out"
check_copy "$W/g" || fail "G4 $(cat "$W/g.check.log")"
q "update auth.users set encrypted_password = '' where id = '22222222-2222-2222-2222-222222222222';" >/dev/null

# ------------------------------------------------------------------ G2. a super admin login
q "update auth.users set is_super_admin = true where id = '33333333-3333-3333-3333-333333333333';" >/dev/null
! make_copy "$W/g2" || fail "G5 a copy was made although a login is a super admin"
grep -q "super admins" "$W/g2.log" || fail "G6 $(cat "$W/g2.log")"
[ ! -e "$W/g2" ] || fail "G7 a stopped run left files behind"
q "update auth.users set is_super_admin = false where id = '33333333-3333-3333-3333-333333333333';" >/dev/null

# ------------------------------------------------------------------ H. as an administrator
! env SOURCE_DB_URL="$(URL postgres "$DB")" OUT_DIR="$W/h" bash "$HERE/backup/make-copy.sh" 2>"$W/h.log" \
  || fail "H1 make-copy ran as an administrator"
grep -q "must run as tcp_backup" "$W/h.log" || fail "H2 $(cat "$W/h.log")"

# ------------------------------------------------------------------ I. damaged copies
damaged() {  # name, python that changes files in the copy dir, refit?(yes/no), check that must be false
  local d="$W/i-$1"; cp -r "$W/a" "$d"; rm -f "$d/checks.json"
  python3 - "$d" <<<"$2"
  [ "$3" = yes ] && refit_manifest "$d"
  ! check_copy "$d" || fail "I $1: a damaged copy passed"
  [ "$(check_of "$d" "$4")" = false ] || fail "I $1: expected $4 to fail: $(cat "$d.check.log")"
}
damaged missing   'import os,sys; os.remove(sys.argv[1] + "/logins.sql")'                                 no files_match
damaged empty     'import sys; open(sys.argv[1] + "/data.sql", "w").close()'                              no files_match
damaged changed   'import sys; p=sys.argv[1]+"/schema.sql"; b=bytearray(open(p,"rb").read()); b[500]^=1; open(p,"wb").write(b)' no files_match
LOGIN_EDIT='
import re, sys
p = sys.argv[1] + "/logins.sql"; s = open(p).read()
OWNER = "11111111-1111-1111-1111-111111111111"
'
damaged login-removed "$LOGIN_EDIT
s = \"\\n\".join(l for l in s.split(\"\\n\") if not (l.startswith(OWNER + ',')))
open(p, 'w').write(s)" yes staff_have_logins
damaged login-id-changed "$LOGIN_EDIT
s = s.replace(OWNER + ',', '11111111-1111-1111-1111-111111111112,', 1)
open(p, 'w').write(s)" yes figures_match
damaged identity-unlinked "$LOGIN_EDIT
lines = s.split(\"\\n\"); i = lines.index(next(l for l in lines if l.startswith('COPY auth.identities')))
lines = lines[:i+1] + [l for l in lines[i+1:] if (',' + OWNER + ',') not in l]
open(p, 'w').write(\"\\n\".join(lines))" yes active_staff_have_email_identity
damaged super-admin-slipped-in '
import csv, io, sys
p = sys.argv[1] + "/logins.sql"; lines = open(p).read().split("\n")
i = next(n for n, l in enumerate(lines) if l.startswith("COPY auth.users"))
cols = lines[i][lines[i].index("(") + 1:lines[i].index(")")].split(", ")
row = next(csv.reader([lines[i + 1]])); row[cols.index("is_super_admin")] = "t"
out = io.StringIO(); csv.writer(out, lineterminator="").writerow(row); lines[i + 1] = out.getvalue()
open(p, "w").write("\n".join(lines))' yes no_super_admin_logins
damaged staff-role-altered '
import sys
p = sys.argv[1] + "/data.sql"; lines = open(p).read().split("\n")
i = next(n for n, l in enumerate(lines) if l.startswith("COPY \"public\".\"staff\""))
cols = lines[i][lines[i].index("(") + 1:lines[i].index(")")].replace("\"", "").split(", ")
r = cols.index("role")
for n in range(i + 1, len(lines)):
    if lines[n] == "\\.": break
    f = lines[n].split("\t")
    if f[r] == "owner": f[r] = "sales"; lines[n] = "\t".join(f); break
open(p, "w").write("\n".join(lines))' yes figures_match

echo "backup scripts: all checks passed"
