#!/usr/bin/env bash
# =============================================================================
# Proves a backup copy restores: restores it into an EMPTY Supabase database
# (a throwaway local one) and checks it against its own manifest.
# (TCP Backup Routine v1.4, section 3, step 2.)
#
# Never point TARGET_DB_URL at tcp-test or production: the restore writes.
#
# The restore, in order (as in Supabase's own guide, plus TCP's roles file):
#   supabase/roles.sql, the extensions the manifest lists, schema.sql,
#   then data.sql and logins.sql with triggers and foreign-key checks
#   switched off (session_replication_role = replica), all in ONE
#   transaction: either everything is restored or nothing is.
#
# Then the checks (every one must pass; the names are what the Back Office
# records):
#   files_match            the three files are there, with the sizes and
#                          fingerprints the manifest lists
#   restored               the restore ran without a single error
#   figures_match          tcp_private.backup_figures() on the restored copy
#                          equals the figures taken inside the frozen moment
#                          (rows in every table, invoices, payments, credit
#                          notes, releases, logins, identities, staff)
#   releases_recompute     every release's fingerprint recomputes
#   staff_have_logins      every staff record points at a login that exists
#   active_staff_have_email_identity
#   logins_hold_no_secrets no password hash, token or pending change came back
#   no_super_admin_logins  no login came back as a Supabase super admin
#   logins_hold_no_phone_numbers  no phone number came back
#   migration_matches      the copy's latest migration is the repository's
#                          latest (only when EXPECT_MIGRATION is given)
#
# Settings: COPY_DIR, TARGET_DB_URL (required); EXPECT_MIGRATION, CHECKS_OUT.
# Exit code 0 = every check passed.
# =============================================================================
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
: "${COPY_DIR:?COPY_DIR is required}"
: "${TARGET_DB_URL:?TARGET_DB_URL is required}"
CHECKS_OUT="${CHECKS_OUT:-$COPY_DIR/checks.json}"
PSQL=(psql -X -q -t -A -v ON_ERROR_STOP=1 --no-psqlrc "$TARGET_DB_URL")
declare -A CHECK
note() { echo "[check-copy] $*" >&2; }
finish() {
  python3 - "$CHECKS_OUT" "$@" <<'PY'
import json, sys
out, pairs = sys.argv[1], sys.argv[2:]
checks = {pairs[i]: pairs[i + 1] == "true" for i in range(0, len(pairs), 2)}
json.dump({"checks": checks}, open(out, "w"), sort_keys=True)
PY
}
report() {
  local args=() k ok=0
  for k in "${!CHECK[@]}"; do args+=("$k" "${CHECK[$k]}"); [ "${CHECK[$k]}" = true ] || ok=1; done
  finish "${args[@]}"
  for k in $(printf '%s\n' "${!CHECK[@]}" | sort); do note "$(printf '%-34s %s' "$k" "${CHECK[$k]}")"; done
  exit $ok
}
stop() { note "FAILED: $*"; report; }

# ---------------------------------------------------------------- files
CHECK[files_match]=false
[ -f "$COPY_DIR/manifest.json" ] || stop "manifest.json is missing"
python3 - "$COPY_DIR" <<'PY' || stop "a file is missing, empty or damaged"
import hashlib, json, os, sys
d = sys.argv[1]
m = json.load(open(os.path.join(d, "manifest.json")))
assert sorted(m["files"]) == ["data.sql", "logins.sql", "schema.sql"], "the manifest must list exactly three files"
for name, want in m["files"].items():
    p = os.path.join(d, name)
    assert os.path.isfile(p), f"{name} is missing"
    assert os.path.getsize(p) == want["bytes"] > 0, f"{name}: size differs or empty"
    assert hashlib.sha256(open(p, "rb").read()).hexdigest() == want["sha256"], f"{name}: fingerprint differs"
PY
CHECK[files_match]=true

# ---------------------------------------------------------------- restore
CHECK[restored]=false
EXT_SQL=$(python3 - "$COPY_DIR/manifest.json" <<'PY'
import json, sys
for e in json.load(open(sys.argv[1]))["extensions"]:
    if e["name"] == "plpgsql":
        continue
    # A system schema (pg_catalog: where Supabase puts pg_cron) always exists
    # and may not be created; naming it in "create schema" is an error.
    if not e["schema"].startswith("pg_"):
        print(f'create schema if not exists "{e["schema"]}";')
    print(f'create extension if not exists "{e["name"]}" with schema "{e["schema"]}";')
PY
)
[ -z "$("${PSQL[@]}" -c "select to_regclass('public.invoices')")" ] || stop "the target already has TCP's tables: restore only into an empty database"
note "restoring"
if ! "${PSQL[@]}" --single-transaction \
      -f "$HERE/../roles.sql" \
      -c "$EXT_SQL" \
      -f "$COPY_DIR/schema.sql" \
      -c "set session_replication_role = replica" \
      -f "$COPY_DIR/data.sql" \
      -c "set session_replication_role = replica" \
      -f "$COPY_DIR/logins.sql" > "$COPY_DIR/restore.log" 2>&1; then
  stop "the restore stopped: $(grep -m3 -E 'ERROR|FATAL' "$COPY_DIR/restore.log" || tail -3 "$COPY_DIR/restore.log")"
fi
CHECK[restored]=true

# ---------------------------------------------------------------- figures
GOT=$("${PSQL[@]}" -c "select tcp_private.backup_figures()::text")
WANT=$(python3 -c "import json,sys; print(json.dumps(json.load(open(sys.argv[1]))['figures']))" "$COPY_DIR/manifest.json")
same=$(python3 -c "import json,sys; print(str(json.loads(sys.argv[1]) == json.loads(sys.argv[2])).lower())" "$GOT" "$WANT")
CHECK[figures_match]=$same
if [ "$same" != true ]; then
  python3 - "$GOT" "$WANT" >&2 <<'PY'
import json, sys
got, want = json.loads(sys.argv[1]), json.loads(sys.argv[2])
def walk(a, b, path=""):
    if isinstance(a, dict) and isinstance(b, dict):
        for k in sorted(set(a) | set(b)):
            walk(a.get(k), b.get(k), f"{path}.{k}")
    elif a != b:
        print(f"[check-copy]   differs at {path}: restored {a!r}, copy {b!r}")
walk(got, want)
PY
fi
fig() { python3 -c "import json,sys; d=json.loads(sys.argv[1]); print(json.dumps(eval('d'+sys.argv[2])))" "$GOT" "$1"; }
[ "$(fig "['releases']['all_fingerprints_recompute']")" = "true" ] && CHECK[releases_recompute]=true || CHECK[releases_recompute]=false
[ "$(fig "['logins']['staff_without_login']")" = "0" ] && CHECK[staff_have_logins]=true || CHECK[staff_have_logins]=false
[ "$(fig "['logins'].get('active_staff_without_email_identity')")" = "0" ] \
  && CHECK[active_staff_have_email_identity]=true || CHECK[active_staff_have_email_identity]=false

# ---------------------------------------------------------------- no secrets
secrets=$("${PSQL[@]}" -c "select count(*) from auth.users
  where coalesce(encrypted_password, '') || coalesce(confirmation_token, '') || coalesce(recovery_token, '')
     || coalesce(email_change_token_new, '') || coalesce(email_change_token_current, '')
     || coalesce(phone_change_token, '') || coalesce(reauthentication_token, '')
     || coalesce(email_change, '') || coalesce(phone_change, '') <> ''")
[ "$secrets" = "0" ] && CHECK[logins_hold_no_secrets]=true || CHECK[logins_hold_no_secrets]=false
super=$("${PSQL[@]}" -c "select count(*) from auth.users where coalesce(is_super_admin, false)")
[ "$super" = "0" ] && CHECK[no_super_admin_logins]=true || CHECK[no_super_admin_logins]=false
phones=$("${PSQL[@]}" -c "select count(*) from auth.users where phone is not null or phone_confirmed_at is not null")
[ "$phones" = "0" ] && CHECK[logins_hold_no_phone_numbers]=true || CHECK[logins_hold_no_phone_numbers]=false

# ---------------------------------------------------------------- migration
if [ -n "${EXPECT_MIGRATION:-}" ]; then
  have=$(python3 -c "import json,sys; print(json.load(open(sys.argv[1]))['latest_migration'])" "$COPY_DIR/manifest.json")
  [ "$have" = "$EXPECT_MIGRATION" ] && CHECK[migration_matches]=true || CHECK[migration_matches]=false
fi
report
