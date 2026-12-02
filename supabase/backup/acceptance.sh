#!/usr/bin/env bash
# =============================================================================
# Backup acceptance test on REAL (local, throwaway) Supabase, as run by the
# "Backup acceptance" GitHub workflow. (TCP Backup Routine v1.4, section 8.)
#
# Two local Supabase projects are started on the GitHub machine, with
# Supabase's own CLI and images; nothing touches tcp-test or production, and
# no real email is sent (Supabase's local test mailbox catches it).
#   SOURCE  TCP's migrations and starting price list, three staff logins
#           (owner, sales, retired), a customer, an issued invoice and a
#           payment. The tcp_backup role gets a throwaway local password.
#   TARGET  an empty Supabase project, on other ports, started fresh by each
#           run (exactly as the scheduled job does).
#
# Steps:
#   1. The real tcp_backup account on real Supabase: sees every row of the
#      protected tables; may not insert, change, delete or create; may record
#      through record_backup_run only in a read-write transaction.
#   2. run-scheduled.sh (what the twice-daily job runs) with the copy damaged
#      on purpose before its check: recorded as a failed check; Home warns.
#      A login marked super admin: the copy stops, recorded as failed.
#   3. A good run: make-copy.sh as tcp_backup, encrypt to two keys, restore
#      into a fresh empty local Supabase (check-copy.sh), sign in as each
#      active staff member with an emailed code (signin-test.sh).
#   4. A copy that could not be stored is recorded as a failed copy.
#   5. The good run recorded: "created" and "verified"; no copy warnings.
#   6. The second ("paper") key alone decrypts every stored file to the
#      fingerprint in the manifest; a stranger's key can't; the readable
#      manifest holds no names or emails.
#   7. Sizes, raw and compressed, for the storage estimate.
# Needs: supabase CLI, docker, psql/pg_dump 17, age, python3, curl.
# =============================================================================
set -euo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
T="$(mktemp -d)"
LOCAL_PW="local-acceptance-only"
SUMMARY="${GITHUB_STEP_SUMMARY:-/dev/null}"
step() { echo; echo "=== $*"; }
fail() { echo "ACCEPTANCE FAILED: $*"; exit 1; }
cleanup() {
  (cd "$T/src" 2>/dev/null && supabase stop --no-backup >/dev/null 2>&1) || true
}
trap cleanup EXIT

# shellcheck disable=SC1091
source "$REPO/supabase/backup/lib-local-supabase.sh"

# ---------------------------------------------------------------- SOURCE
step "Starting the SOURCE Supabase (TCP's migrations and seed)"
make_project "$T/src" tcp-src yes 543
start_project "$T/src" SRC
S=(psql -X -q -t -A -v ON_ERROR_STOP=1 "$SRC_DB")
LATEST=$(ls "$REPO/supabase/migrations" | tail -1 | cut -d_ -f1)

# Staff logins made with an emailed code, as in the Back Office. (Supabase
# gives such a login a random password nobody knows; the backup never copies it.)
new_login() {  # email -> id
  local id code
  curl -sS -X DELETE "$SRC_MAIL/api/v1/messages" >/dev/null || true
  curl -sS -X POST "$SRC_API/auth/v1/otp" -H "apikey: $SRC_ANON" -H "Content-Type: application/json" \
       -d "{\"email\":\"$1\",\"create_user\":true}" >/dev/null
  for _ in $(seq 1 40); do
    id=$(curl -sS "$SRC_MAIL/api/v1/search?query=to:%22$1%22" | python3 -c "import json,sys; m=json.load(sys.stdin).get('messages') or [{}]; print(m[0].get('ID',''))")
    [ -n "$id" ] && break; sleep 0.5
  done
  code=$(curl -sS "$SRC_MAIL/api/v1/message/$id" | python3 -c "import json,re,sys; print(re.findall(r'\b\d{6}\b', json.load(sys.stdin)['Text'])[0])")
  curl -sS -X POST "$SRC_API/auth/v1/verify" -H "apikey: $SRC_ANON" -H "Content-Type: application/json" \
       -d "{\"type\":\"email\",\"email\":\"$1\",\"token\":\"$code\"}" \
  | python3 -c "import json,sys; print(json.load(sys.stdin)['user']['id'])"
}
OWNER=$(new_login owner@tcp.test); SALES=$(new_login sales@tcp.test); RETIRED=$(new_login retired@tcp.test)

"${S[@]}" -c "insert into public.staff (user_id, full_name, role, active) values
  ('$OWNER', 'Acceptance Owner', 'owner', true), ('$SALES', 'Acceptance Sales', 'sales', true),
  ('$RETIRED', 'Acceptance Retired', 'owner', false);" >/dev/null
"${S[@]}" -c "set request.jwt.claim.sub = '$OWNER'; set role authenticated;" -c "
  do \$\$ declare c bigint; i bigint; begin
    c := (public.create_customer('0241234567', 'Acceptance Customer')).id;
    i := public.save_draft_invoice(null, c, 'Kasoa', null, null, null, 'Acceptance invoice',
           '[{\"kind\":\"product\",\"product_id\":3,\"quantity\":10}]'::jsonb, gen_random_uuid());
    perform public.issue_invoice(i);
    perform public.record_payment(p_invoice_id => i, p_amount => 100, p_method => 'cash', p_paid_on => current_date,
                                  p_request_id => gen_random_uuid());
  end \$\$;" >/dev/null || fail "could not create the sample invoice"
"${S[@]}" -c "alter role tcp_backup password '$LOCAL_PW';" >/dev/null   # throwaway, local only
BK_URL=$(python3 -c "import sys,urllib.parse as u; p=u.urlparse(sys.argv[1]); print(p._replace(netloc=f'tcp_backup:{sys.argv[2]}@{p.hostname}:{p.port}').geturl())" "$SRC_DB" "$LOCAL_PW")
B=(psql -X -q -t -A -v ON_ERROR_STOP=1 "$BK_URL")

# ---------------------------------------------------------------- 1. the real account
step "1. tcp_backup on real Supabase"
[ "$("${B[@]}" -c "select current_user || ' ' || current_setting('default_transaction_read_only')")" = "tcp_backup on" ] \
  || fail "1a tcp_backup should sign in read-only"
for t in public.staff public.invoices public.payments public.customers public.audit_log auth.users auth.identities; do
  [ "$("${B[@]}" -c "set row_security = off; select count(*) from $t")" = "$("${S[@]}" -c "select count(*) from $t")" ] \
    || fail "1b tcp_backup does not see every row of $t"
done
for stmt in "insert into public.customers (code, name) values ('X1', 'x')" "update public.payments set amount = amount" \
            "delete from public.staff" "truncate public.audit_log" "create table public.x (a int)" \
            "update auth.users set email = email"; do
  out=$("${B[@]}" -c "begin read write; $stmt; commit;" 2>&1) && fail "1c allowed: $stmt"
  [[ "$out" == *"permission denied"* || "$out" == *"must be owner"* ]] || fail "1c $stmt refused oddly: $out"
done
echo "tcp_backup: reads everything, writes nothing (checked on real Supabase)"

# ---------------------------------------------------------------- 1d. second trigger
# Migration 20261202170000 on real Supabase: pg_cron and pg_net installed,
# the four jobs scheduled, Vault read, and a real request to GitHub. With a
# deliberately FAKE key, GitHub answers 401 and the start is logged as
# refused: the whole chain (Vault -> pg_net -> GitHub -> checker -> Home)
# runs for real, and nothing can start a backup.
step "1d. the second backup trigger on real Supabase"
home() { "${S[@]}" -c "set request.jwt.claim.sub = '$OWNER'; set role authenticated;" -c "select public.website_status() ->> 'backup_warnings'"; }
[ "$("${S[@]}" -c "select string_agg(e.extname || '@' || n.nspname, ' ' order by e.extname) from pg_extension e
                    join pg_namespace n on n.oid = e.extnamespace where e.extname in ('pg_cron', 'pg_net')")" \
  = "pg_cron@pg_catalog pg_net@extensions" ] || fail "1d1 pg_cron (pg_catalog) and pg_net (extensions) should be installed"
[ "$("${S[@]}" -c "select string_agg(jobname || ' ' || schedule || ' ' || command, ' | ' order by jobname) from cron.job
                    where jobname like 'tcp-backup-%' and active")" \
  = "tcp-backup-check-a 50,55 2,13 * * * select tcp_private.check_backup_starts() | tcp-backup-check-b 0,10,20 3,14 * * * select tcp_private.check_backup_starts() | tcp-backup-start-0200 45 2 * * * select tcp_private.start_backup_run('0200') | tcp-backup-start-1300 45 13 * * * select tcp_private.start_backup_run('1300')" ] \
  || fail "1d2 the four jobs should be scheduled: $("${S[@]}" -c "select string_agg(jobname || ' ' || schedule, ' | ') from cron.job")"
[ "$("${S[@]}" -c "select tcp_private.start_backup_run('1300')")" = "no_token" ] || fail "1d3 with no key in Vault: no_token"
"${S[@]}" -c "select vault.create_secret('github_pat_FAKE_KEY_FOR_ACCEPTANCE', 'tcp_backup_dispatch_token')" >/dev/null
[ "$("${S[@]}" -c "select tcp_private.start_backup_run('1300')")" = "sent" ] || fail "1d4 with a key in Vault and pg_net: sent"
SID=$("${S[@]}" -c "select max(id) from tcp_private.backup_start_log where step = 'asked'")
for i in $(seq 1 30); do
  [ -n "$("${S[@]}" -c "select 1 from net._http_response r join tcp_private.backup_start_log l on l.request_id = r.id where l.id = $SID")" ] && break
  sleep 2
done
"${S[@]}" -c "select tcp_private.check_backup_starts()" >/dev/null
GOT=$("${S[@]}" -c "select outcome || ':' || coalesce(http_status::text, '') from tcp_private.backup_start_log where start_id = $SID and step = 'github_answer'")
[ "$GOT" = "rejected:401" ] || fail "1d5 GitHub should refuse a fake key (401): got '$GOT'"
home | grep -q "GitHub refused the .* backup start (HTTP 401)" || fail "1d6 Home should say GitHub refused: $(home)"
[ "$("${S[@]}" -c "select count(*) from tcp_private.backup_start_log t where t::text like '%FAKE_KEY%'")" = "0" ] \
  || fail "1d7 the key must never be in the log"
"${S[@]}" -c "delete from vault.secrets where name = 'tcp_backup_dispatch_token'" >/dev/null
echo "second trigger: pg_cron, pg_net, Vault and a real (refused) GitHub request work on real Supabase"

# ---------------------------------------------------------------- 2-5. scheduled runs
age-keygen -o "$T/everyday.key" 2>/dev/null; age-keygen -o "$T/paper.key" 2>/dev/null
export AGE_RECIPIENTS="$(age-keygen -y "$T/everyday.key") $(age-keygen -y "$T/paper.key")"
export SOURCE_DB_URL="$BK_URL" PROJECT_LABEL=acceptance EXPECT_MIGRATION="$LATEST"
RUNP="acc-${GITHUB_RUN_ID:-local}-${GITHUB_RUN_ATTEMPT:-1}"
scheduled() {  # name make|record [env...]
  local name="$1" part="$2"; shift 2
  env "$@" RUN_ID="$RUNP-$name" STATE_DIR="$T/$name/state" OUT_DIR="$T/$name/out" TARGET_DIR="$T/$name/target" \
    bash "$REPO/supabase/backup/run-scheduled.sh" "$part"
}

step "2. a run whose check fails is recorded as failed"
! scheduled broken make BACKUP_TEST_BREAK_COPY=1 || fail "2a a damaged copy passed its checks"
! scheduled broken record UPLOAD_OK=true || fail "2b a failed check was recorded as passed"
[[ "$(home)" == *"The last backup check failed"* ]] || fail "2c Home does not show the failed check: $(home)"

step "2c. a super admin login stops the copy, and is recorded as a failed copy"
"${S[@]}" -c "update auth.users set is_super_admin = true where id = '$SALES';" >/dev/null
! scheduled superadmin make || fail "2c a copy was made although a login is a super admin"
! scheduled superadmin record UPLOAD_OK=false || fail "2c the stopped copy was recorded as made"
grep -q "super admins" "$T/superadmin/state/make.log" || fail "2c unexpected reason: $(cat "$T/superadmin/state/make.log")"
[[ "$(home)" == *"The last backup copy failed"* ]] || fail "2c Home does not show the failed copy: $(home)"
"${S[@]}" -c "update auth.users set is_super_admin = false where id = '$SALES';" >/dev/null

# A staff phone number: Supabase may hold one, but sign-in is by email, so it is never copied.
"${S[@]}" -c "update auth.users set phone = '233201234567', phone_confirmed_at = now() where id = '$SALES';" >/dev/null

step "3. a good run: copy, encrypt, restore, check, sign in"
scheduled good make || fail "3a the good run failed"
python3 -c "import json,sys; c=json.load(open(sys.argv[1]))['checks']['checks']; assert c and all(c.values()), c; print(c)" \
  "$T/good/state/result.json" || fail "3b not every check passed"

step "4. a copy that could not be stored is not 'created'"
cp -r "$T/good" "$T/noupload"
! scheduled noupload record UPLOAD_OK=false || fail "4a recorded as created without being stored"
[[ "$(home)" == *"The last backup copy failed"* ]] || fail "4b Home does not show the failed copy: $(home)"

step "5. the good run recorded"
scheduled good record UPLOAD_OK=true STORED_BYTES=123456 || fail "5a recording the good run"
W=$(home)
[[ "$W" != *"backup copy"* && "$W" != *"check failed"* && "$W" != *"verified"* ]] || fail "5b Home still warns about copies: $W"
[ "$("${S[@]}" -c "select string_agg(kind || ':' || passed, ' ' order by kind) from public.backup_events where run_id = '$RUNP-good'")" \
  = "created:true verified:true" ] || fail "5c the good run's records"
echo "Home's backup warnings now: $W"

# ---------------------------------------------------------------- 6. encryption
step "6. the paper key alone decrypts the stored copy"
for f in schema.sql data.sql logins.sql; do
  want=$(python3 -c "import json,sys; print(json.load(open(sys.argv[1]))['files'][sys.argv[2]]['sha256'])" "$T/good/out/manifest.json" "$f")
  got=$(age -d -i "$T/paper.key" "$T/good/out/$f.gz.age" | gunzip | sha256sum | cut -d' ' -f1)
  [ "$got" = "$want" ] || fail "6a $f did not decrypt to the file the manifest lists"
done
! age -d -i <(age-keygen 2>/dev/null) "$T/good/out/data.sql.gz.age" >/dev/null 2>&1 || fail "6b a stranger's key decrypted a copy"
! grep -qi "acceptance customer\|@tcp.test" "$T/good/out/manifest.json" || fail "6c the readable manifest holds a name or an email"
age -d -i "$T/paper.key" "$T/good/out/logins.sql.gz.age" | gunzip > "$T/logins.check"
! grep -q "233201234567" "$T/logins.check" || fail "6d the stored copy holds a phone number"
python3 -c "import json,sys; m=json.load(open(sys.argv[1])); assert m['logins_phone_numbers_left_out']==1 and m['logins_password_hashes_left_out']>=1, m" \
  "$T/good/out/manifest.json" || fail "6e the manifest should count what was left out"
echo "the paper key alone decrypts every file; a stranger's key does not; the manifest holds no names or emails"

# ---------------------------------------------------------------- 7. sizes
step "7. sizes"
{
  echo "### Backup acceptance"
  echo
  echo "| File | Bytes | Compressed and encrypted |"
  echo "|---|---|---|"
  for f in schema.sql data.sql logins.sql; do
    echo "| $f | $(stat -c %s "$T/good/state/copy/$f") | $(stat -c %s "$T/good/out/$f.gz.age") |"
  done
  echo
  echo "Checks: \`$(python3 -c "import json,sys; print(json.dumps(json.load(open(sys.argv[1]))['checks']['checks'], sort_keys=True))" "$T/good/state/result.json")\`"
} | tee -a "$SUMMARY"
echo; echo "ACCEPTANCE PASSED"
