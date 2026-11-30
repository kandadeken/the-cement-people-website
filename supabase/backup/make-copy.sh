#!/usr/bin/env bash
# =============================================================================
# Makes one backup copy of a TCP database, all from one frozen moment.
# (TCP Backup Routine v1.4, section 3, step 1.)
#
# It ONLY reads. It must be run as the tcp_backup role and refuses to run as
# anyone else, so an administrator password is never used for backups.
#
# What it makes, in OUT_DIR:
#   schema.sql     TCP's tables, rules, functions and grants
#   data.sql       every row of TCP's own tables (schemas public, tcp_private)
#   logins.sql     the staff logins, column by column: no password hashes,
#                  one-time tokens, pending changes, phone numbers or
#                  sessions; never a super admin
#   manifest.json  written last: when, what, the check figures, and the size
#                  and sha256 fingerprint of each of the three files
#   details.json   what the backup records in the Back Office (no customer data)
#
# The order, which is what makes the copy and its figures one moment:
#   1. Session A (kept open in the background) starts a read-only
#      "repeatable read" transaction and LOCKS every TCP table and the two
#      login tables in ACCESS SHARE mode. That lock lets staff keep working
#      (reading and writing rows) but makes a migration that changes a table
#      wait until the backup ends.
#   2. Session A exports its snapshot (the frozen moment) and, inside it,
#      reads the check figures, the latest migration and the logins.
#   3. pg_dump runs twice with --snapshot=<that moment>: structure, then data.
#   4. A fresh connection checks the latest migration again. If a migration
#      finished during the backup (one that only adds functions would not
#      have waited for the locks), the copy is thrown away and the run fails.
#   5. Only then is session A ended. If session A died early, pg_dump fails
#      with "invalid snapshot identifier": a copy from another moment can't
#      be made by accident.
#
# Settings (environment):
#   SOURCE_DB_URL   postgresql://tcp_backup...@host:5432/postgres (required).
#                   On Supabase's Free plan, use the SESSION pooler address
#                   (port 5432): GitHub's machines have no IPv6 for the direct
#                   address, and the transaction pooler (6543) can't keep a
#                   session open.
#   OUT_DIR         where to write the files (required, must not exist yet)
#   PROJECT_LABEL   e.g. tcp-test (for the manifest)
#   RUN_ID          e.g. the GitHub run id, attempt and slot
#   Test hooks (acceptance tests only; never set by the real job):
#   BACKUP_TEST_PAUSE  a path: after step 2 the script creates <path>.ready
#                      and waits until <path>.go exists
#   BACKUP_TEST_END_A_EARLY  if "1": session A is ended before the dumps
#
# Exit code 0 = a complete copy. Anything else = no copy (OUT_DIR is removed).
# =============================================================================
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
: "${SOURCE_DB_URL:?SOURCE_DB_URL is required}"
: "${OUT_DIR:?OUT_DIR is required}"
PROJECT_LABEL="${PROJECT_LABEL:-unknown}"
RUN_ID="${RUN_ID:-manual-$(date -u +%Y%m%dT%H%M%SZ)}"

say_step() { echo "[make-copy] $*" >&2; }
die() { echo "[make-copy] FAILED: $*" >&2; rm -rf "$OUT_DIR"; exit 1; }

[ ! -e "$OUT_DIR" ] || { echo "[make-copy] FAILED: $OUT_DIR already exists" >&2; exit 1; }
mkdir -p "$OUT_DIR"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

export PGCONNECT_TIMEOUT=20 PGAPPNAME="tcp-backup $RUN_ID"
PSQL=(psql -X -q -t -A -v ON_ERROR_STOP=1 --no-psqlrc "$SOURCE_DB_URL")

# ---------------------------------------------------------------- 0. checks
say_step "connecting"
if ! "${PSQL[@]}" -c "select 1" >/dev/null 2>"$WORK/err"; then
  # Say which of the usual causes it is, so the failure email is clear.
  if grep -q "password authentication failed" "$WORK/err"; then
    die "the database turned down tcp_backup's password. Check that the password in the TCP_TEST_BACKUP_DB_URL secret matches the one set with 'alter role tcp_backup password ...'. ($(head -c 200 "$WORK/err"))"
  fi
  die "could not reach the database. If it is a Supabase Free project, it may be paused after a week without use: resume it in the dashboard. ($(head -c 300 "$WORK/err"))"
fi

who=$("${PSQL[@]}" -c "select current_user || ',' || r.rolsuper || ',' || r.rolbypassrls
                         from pg_roles r where r.rolname = current_user")
[ "$who" = "tcp_backup,false,true" ] \
  || die "must run as tcp_backup (not an administrator, and allowed past row-level security). Connected as: $who"

server_major=$("${PSQL[@]}" -c "show server_version_num" | cut -c1-2)
dump_major=$(pg_dump --version | sed -E 's/^[^0-9]*([0-9]+).*/\1/')
[ "$server_major" = "$dump_major" ] || die "pg_dump $dump_major does not match the database's Postgres $server_major"

# Roles: nothing outside Supabase's standard set and supabase/roles.sql.
OWN_ROLES=$(grep -oiE "create role [a-z_]+" "$HERE/../roles.sql" | awk '{print tolower($3)}' | sort -u | paste -sd, -)
unknown=$("${PSQL[@]}" -c "
  select coalesce(string_agg(rolname, ', ' order by rolname), '') from pg_roles
   where rolname !~ '^(pg_|supabase_|pgsodium_)'
     and rolname not in ('anon', 'authenticated', 'authenticator', 'dashboard_user', 'pgbouncer',
                         'postgres', 'service_role')
     and rolname <> all (string_to_array('$OWN_ROLES', ','))")
[ -z "$unknown" ] || die "the database has roles that are neither Supabase's standard roles nor in supabase/roles.sql: $unknown. Add them to roles.sql (and a migration) or remove them."
members=$("${PSQL[@]}" -c "select string_agg(r.rolname, ',' order by r.rolname) from pg_auth_members m
                             join pg_roles r on r.oid = m.roleid where m.member = 'tcp_backup'::regrole")
[ "$members" = "pg_read_all_data" ] || die "tcp_backup should belong to pg_read_all_data only, not: $members"


# The tables session A locks: every TCP table and the two login tables.
TABLES=$("${PSQL[@]}" -c "
  select string_agg(format('%I.%I', n.nspname, c.relname), ', ' order by n.nspname, c.relname)
    from pg_class c join pg_namespace n on n.oid = c.relnamespace
   where (n.nspname in ('public', 'tcp_private') and c.relkind in ('r', 'p'))
      or (n.nspname = 'auth' and c.relname in ('users', 'identities'))")

# ---------------------------------------------------------------- 1-2. session A
# Allow-lists for the JSON inside the login tables (key names seen on
# tcp-test on 30 Nov 2026). Any other key is left out; its NAME (never its
# value) is noted in the manifest so a change is noticed.
APP_KEYS="'provider','providers'"
USER_KEYS="'email','email_verified','phone_verified','sub'"
IDENTITY_KEYS="'email','email_verified','phone_verified','sub'"
pick() { echo "(select coalesce(jsonb_object_agg(k.key, k.value), '{}') from jsonb_each(coalesce($1, '{}')) k where k.key in ($2))"; }

# Only what restoring a person's identity and email sign-in needs
# (TCP Backup Routine, section 3, "Exactly what is copied from the logins"):
#   - is_super_admin is never trusted from the source: the run stops if any
#     login has it (see the check below), and the copy always says false;
#   - not copied at all: phone numbers and their confirmation (TCP signs in
#     by email), invitation and last-sign-in times, password hashes,
#     one-time tokens and pending changes (those are written empty, because
#     Supabase's sign-in service expects empty text there, not blanks).
USERS_COLS="id, instance_id, aud, role, email, email_confirmed_at, raw_app_meta_data, raw_user_meta_data, is_super_admin, created_at, updated_at, banned_until, is_sso_user, deleted_at, is_anonymous, email_change_confirm_status, encrypted_password, confirmation_token, recovery_token, email_change_token_new, email_change_token_current, phone_change_token, reauthentication_token, email_change, phone_change"
USERS_SELECT="select id, instance_id, aud, role, email, email_confirmed_at,
  $(pick raw_app_meta_data "$APP_KEYS"), $(pick raw_user_meta_data "$USER_KEYS"),
  false, created_at, updated_at, banned_until, is_sso_user, deleted_at,
  is_anonymous, email_change_confirm_status,
  '', '', '', '', '', '', '', '', ''
  from auth.users order by id"
IDS_COLS="id, user_id, provider, provider_id, identity_data, created_at, updated_at"
IDS_SELECT="select id, user_id, provider, provider_id, $(pick identity_data "$IDENTITY_KEYS"),
  created_at, updated_at from auth.identities order by id"
DROPPED_SELECT="select coalesce(jsonb_agg(distinct x), '[]') from (
  select 'auth.users.raw_app_meta_data.' || k as x from auth.users, jsonb_object_keys(coalesce(raw_app_meta_data, '{}')) k where k not in ($APP_KEYS)
  union select 'auth.users.raw_user_meta_data.' || k from auth.users, jsonb_object_keys(coalesce(raw_user_meta_data, '{}')) k where k not in ($USER_KEYS)
  union select 'auth.identities.identity_data.' || k from auth.identities, jsonb_object_keys(coalesce(identity_data, '{}')) k where k not in ($IDENTITY_KEYS)) d"
MIGRATION_SELECT="select case when to_regclass('supabase_migrations.schema_migrations') is null then ''
                  else (select coalesce(max(version), '') from supabase_migrations.schema_migrations) end"

say_step "freezing one moment (session A)"
coproc SESSION_A { psql -X -q -t -A -v ON_ERROR_STOP=1 --no-psqlrc "$SOURCE_DB_URL" 2>&1; }
A_IN=${SESSION_A[1]} A_OUT=${SESSION_A[0]} A_PID=$SESSION_A_PID
# Sends SQL to session A and returns its answer (everything up to a marker).
ask() {
  local line out=""
  printf '%s\n\\echo @@done@@\n' "$1" >&"$A_IN"
  while IFS= read -r -t 120 line <&"$A_OUT"; do
    [ "$line" = "@@done@@" ] && { printf '%s' "$out"; return 0; }
    out+="${out:+$'\n'}$line"
  done
  die "session A stopped answering: $out"
}
r=$(ask "begin isolation level repeatable read read only;
set lock_timeout = '60s';
set idle_in_transaction_session_timeout = 0;
set statement_timeout = 0;
lock table $TABLES in access share mode;")
[ -z "$r" ] || die "could not lock the tables (is a migration running?): $r"
SNAP=$(ask "select pg_export_snapshot();")
[[ "$SNAP" =~ ^[0-9A-F]+-[0-9A-F]+-[0-9]+$ ]] || die "no snapshot: $SNAP"
FIGURES=$(ask "select tcp_private.backup_figures()::text;")
MIGRATION=$(ask "$MIGRATION_SELECT;")
DB_BYTES=$(ask "select pg_database_size(current_database());")
EXTENSIONS=$(ask "select coalesce(jsonb_agg(jsonb_build_object('name', e.extname, 'schema', n.nspname) order by e.extname), '[]')
                    from pg_extension e join pg_namespace n on n.oid = e.extnamespace;")
DROPPED=$(ask "$DROPPED_SELECT;")
# TCP signs in with email codes only, so password hashes are never copied.
# Supabase itself gives a login made by an emailed code a random password
# nobody knows, so a hash being there is normal; how many were left out is
# noted in the manifest.
PW_LEFT_OUT=$(ask "select count(*) from auth.users where coalesce(encrypted_password, '') <> '';")
# No login may be a Supabase super admin: TCP's staff never need it, and a
# restore must never bring elevated rights back. Checked in the same moment.
SUPER=$(ask "select count(*) from auth.users where coalesce(is_super_admin, false);")
[ "$SUPER" = "0" ] || die "$SUPER login(s) are marked as Supabase super admins. TCP's staff never need that; the backup stops rather than carry it. Nothing was copied."
PHONES_LEFT_OUT=$(ask "select count(*) from auth.users where phone is not null;")
# \copy must be on one line.
NL=$'\n'; USERS_LINE="${USERS_SELECT//$NL/ }"; IDS_LINE="${IDS_SELECT//$NL/ }"
r=$(ask "\\copy ($USERS_LINE) to '$WORK/users.csv' with (format csv)
\\copy ($IDS_LINE) to '$WORK/identities.csv' with (format csv)")
[ -z "$r" ] || die "could not read the logins: $r"
[[ "$FIGURES" == \{* ]] || die "could not read the check figures: $FIGURES"
say_step "snapshot $SNAP, latest migration ${MIGRATION:-none}"

if [ -n "${BACKUP_TEST_PAUSE:-}" ]; then
  touch "$BACKUP_TEST_PAUSE.ready"
  for _ in $(seq 1 600); do [ -e "$BACKUP_TEST_PAUSE.go" ] && break; sleep 0.2; done
fi
if [ "${BACKUP_TEST_END_A_EARLY:-}" = "1" ]; then
  ask "commit;" >/dev/null || true
fi

# ---------------------------------------------------------------- 3. pg_dump
# The same settings as "supabase db dump" (CLI 2.122.1, from its --dry-run),
# with two changes: --snapshot (the frozen moment), and no "--role postgres"
# (tcp_backup is deliberately not allowed to act as postgres).
EXCLUDE='information_schema|pg_*|_analytics|_realtime|_supavisor|auth|etl|extensions|pgbouncer|realtime|storage|supabase_functions|supabase_migrations|cron|dbdev|graphql|graphql_public|net|pgmq|pgsodium|pgsodium_masks|pgtle|repack|tiger|tiger_data|timescaledb_*|_timescaledb_*|topology|vault'
say_step "dumping the structure"
pg_dump "$SOURCE_DB_URL" --snapshot="$SNAP" --schema-only --quote-all-identifier --exclude-schema "$EXCLUDE" 2>"$WORK/err" \
| sed -E 's/^\\(un)?restrict .*$/-- &/' \
| sed -E 's/^CREATE SCHEMA "/CREATE SCHEMA IF NOT EXISTS "/' \
| sed -E 's/^CREATE TABLE "/CREATE TABLE IF NOT EXISTS "/' \
| sed -E 's/^CREATE SEQUENCE "/CREATE SEQUENCE IF NOT EXISTS "/' \
| sed -E 's/^CREATE VIEW "/CREATE OR REPLACE VIEW "/' \
| sed -E 's/^CREATE FUNCTION "/CREATE OR REPLACE FUNCTION "/' \
| sed -E 's/^CREATE TRIGGER "/CREATE OR REPLACE TRIGGER "/' \
| sed -E 's/^CREATE PUBLICATION "supabase_realtime/-- &/' \
| sed -E 's/^CREATE EVENT TRIGGER /-- &/' \
| sed -E 's/^         WHEN TAG IN /-- &/' \
| sed -E 's/^   EXECUTE FUNCTION /-- &/' \
| sed -E 's/^ALTER EVENT TRIGGER /-- &/' \
| sed -E 's/^ALTER PUBLICATION "supabase_realtime_/-- &/' \
| sed -E 's/^ALTER FOREIGN DATA WRAPPER (.+) OWNER TO /-- &/' \
| sed -E 's/^ALTER DEFAULT PRIVILEGES FOR ROLE "supabase_admin"/-- &/' \
| sed -E 's/^GRANT ALL ON FOREIGN DATA WRAPPER (.+) TO "postgres" WITH GRANT OPTION/-- &/' \
| sed -E "s/^GRANT (.+) ON (.+) \"($EXCLUDE)\"/-- &/" \
| sed -E "s/^REVOKE (.+) ON (.+) \"($EXCLUDE)\"/-- &/" \
| sed -E 's/^(CREATE EXTENSION IF NOT EXISTS "pg_tle").+/\1;/' \
| sed -E 's/^(CREATE EXTENSION IF NOT EXISTS "pgsodium").+/\1;/' \
| sed -E 's/^(CREATE EXTENSION IF NOT EXISTS "pgmq").+/\1;/' \
| sed -E 's/^COMMENT ON EXTENSION (.+)/-- &/' \
| sed -E 's/^CREATE POLICY "cron_job_/-- &/' \
| sed -E 's/^ALTER TABLE "cron"/-- &/' \
| sed -E 's/^SET transaction_timeout = 0;/-- &/' \
| sed -E '/^--/d' > "$OUT_DIR/schema.sql" \
  || die "pg_dump (structure) failed: $(head -c 500 "$WORK/err")"
# pg_dump may warn (e.g. about tables that refer to themselves, which the
# restore handles by switching foreign-key checks off); anything else stops.
dump_ok() { ! grep -vqE '^pg_dump: (warning|detail|hint): ' "$WORK/err"; }
dump_ok || die "pg_dump (structure) complained: $(head -c 500 "$WORK/err")"

say_step "dumping the data"
{ pg_dump "$SOURCE_DB_URL" --snapshot="$SNAP" --data-only --quote-all-identifier \
    --schema public --schema tcp_private 2>"$WORK/err" | sed -E 's/^\\(un)?restrict .*$/-- &/'
  echo "RESET ALL;"; } > "$OUT_DIR/data.sql"
dump_ok || die "pg_dump (data) failed: $(head -c 500 "$WORK/err")"
grep -q "PostgreSQL database dump complete" "$OUT_DIR/data.sql" || die "pg_dump (data) did not finish"

# ---------------------------------------------------------------- 4. migrations
NOW_MIGRATION=$("${PSQL[@]}" -c "$MIGRATION_SELECT")
[ "$NOW_MIGRATION" = "$MIGRATION" ] \
  || die "a migration finished during the backup (${MIGRATION:-none} -> $NOW_MIGRATION). The copy was thrown away; the next run will include it."

# ---------------------------------------------------------------- 5. end session A
ask "commit;" >/dev/null || true
exec {A_IN}>&-
wait "$A_PID" 2>/dev/null || true

# ---------------------------------------------------------------- the files
{
  echo "-- TCP backup: staff logins only (TCP Backup Routine, section 3)."
  echo "-- No password hashes, one-time tokens, pending changes, phone numbers or sessions; is_super_admin is always false."
  echo "-- Restore AFTER schema.sql, with session_replication_role = replica."
  echo "COPY auth.users ($USERS_COLS) FROM stdin WITH (FORMAT csv);"
  cat "$WORK/users.csv"; echo '\.'
  echo "COPY auth.identities ($IDS_COLS) FROM stdin WITH (FORMAT csv);"
  cat "$WORK/identities.csv"; echo '\.'
} > "$OUT_DIR/logins.sql"

for f in schema.sql data.sql logins.sql; do [ -s "$OUT_DIR/$f" ] || die "$f is empty"; done

export TCP_PROJECT="$PROJECT_LABEL" TCP_RUN="$RUN_ID" TCP_MAJOR="$server_major" TCP_MIGRATION="$MIGRATION" \
       TCP_SNAP="$SNAP" TCP_EXT="$EXTENSIONS" TCP_DROPPED="$DROPPED" TCP_FIGURES="$FIGURES" TCP_DB_BYTES="$DB_BYTES" \
       TCP_PW="$PW_LEFT_OUT" TCP_PHONES="$PHONES_LEFT_OUT"
python3 - "$OUT_DIR" <<'PY'
import hashlib, json, os, subprocess, sys
out = sys.argv[1]
E = os.environ
files = {}
for name in ("schema.sql", "data.sql", "logins.sql"):
    p = os.path.join(out, name)
    files[name] = {"bytes": os.path.getsize(p), "sha256": hashlib.sha256(open(p, "rb").read()).hexdigest()}
manifest = {
    "format": 1,
    "made_at": subprocess.check_output(["date", "-u", "+%Y-%m-%dT%H:%M:%SZ"]).decode().strip(),
    "project": E["TCP_PROJECT"],
    "run_id": E["TCP_RUN"],
    "postgres_major": E["TCP_MAJOR"],
    "pg_dump": subprocess.check_output(["pg_dump", "--version"]).decode().strip(),
    "latest_migration": E["TCP_MIGRATION"],
    "snapshot": E["TCP_SNAP"],
    "extensions": json.loads(E["TCP_EXT"]),
    "logins_keys_left_out": json.loads(E["TCP_DROPPED"]),
    "logins_password_hashes_left_out": int(E["TCP_PW"]),
    "logins_phone_numbers_left_out": int(E["TCP_PHONES"]),
    "figures": json.loads(E["TCP_FIGURES"]),
    "files": files,
}
open(os.path.join(out, "manifest.json"), "w").write(json.dumps(manifest, indent=2, sort_keys=True) + "\n")
msha = hashlib.sha256(open(os.path.join(out, "manifest.json"), "rb").read()).hexdigest()
details = {
    "files": files,
    "manifest_sha256": msha,
    "latest_migration": E["TCP_MIGRATION"],
    "database_bytes": int(E["TCP_DB_BYTES"]),
    "downloaded_bytes": sum(f["bytes"] for f in files.values()),
    "logins_keys_left_out": manifest["logins_keys_left_out"],
}
open(os.path.join(out, "details.json"), "w").write(json.dumps(details, sort_keys=True) + "\n")
PY
say_step "done: $(cd "$OUT_DIR" && ls -l schema.sql data.sql logins.sql | awk '{s+=$5} END {print s}') bytes in 3 files"
