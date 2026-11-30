#!/usr/bin/env bash
# =============================================================================
# Sign-in and permission test on a RESTORED copy, run against a throwaway
# local Supabase (its sign-in service and its test mailbox, Mailpit). No real
# email is ever sent. (TCP Backup Routine v1.4, section 3, step 2.)
#
# For each ACTIVE staff member in the restored copy, the same flow as the
# Back Office (signInWithOtp, then verifyOtp with the emailed code):
#   1. ask the sign-in service for an email code (create_user = false, so a
#      login that didn't come back can't be quietly re-created);
#   2. read the code from the local test mailbox;
#   3. verify it and get a session;
#   4. with that session, my_staff() must answer with the role in the staff
#      table (so the restored login is still linked to the right person);
#   5. the staff list must show every staff row to an owner and only their
#      own row to anyone else; the audit log (owners only) must show nothing
#      to anyone else.
# Then a throwaway login with NO staff record must be refused by my_staff()
# and see no staff rows, and an anonymous caller must be refused too.
#
# Settings: API_URL, ANON_KEY, MAILPIT_URL, TARGET_DB_URL (all required),
#           CHECKS_OUT (adds its results to this JSON file's "checks").
# Exit code 0 = every check passed.
# =============================================================================
set -euo pipefail
: "${API_URL:?}" "${ANON_KEY:?}" "${MAILPIT_URL:?}" "${TARGET_DB_URL:?}"
PSQL=(psql -X -q -t -A -v ON_ERROR_STOP=1 --no-psqlrc "$TARGET_DB_URL")
note() { echo "[signin-test] $*" >&2; }
FAILS=0
bad() { note "FAILED: $*"; FAILS=$((FAILS + 1)); }
json() { python3 -c "import json,sys; d=json.loads(sys.stdin.read() or 'null'); print(eval(sys.argv[1]))" "$1"; }
post() {  # path, body, [bearer]  -> prints "STATUS BODY"
  curl -sS -o /tmp/signin.body -w '%{http_code}' -X POST "$API_URL$1" -H "apikey: $ANON_KEY" \
       -H "Authorization: Bearer ${3:-$ANON_KEY}" -H "Content-Type: application/json" -d "$2" || echo 000
}
get() { curl -sS -o /tmp/signin.body -w '%{http_code}' "$API_URL$1" -H "apikey: $ANON_KEY" -H "Authorization: Bearer ${2:-$ANON_KEY}" || echo 000; }

# Asks for a code, reads it from the mailbox, verifies it: prints the session token.
session_for() {
  local email="$1" create="$2" code="" id st
  curl -sS -X DELETE "$MAILPIT_URL/api/v1/messages" >/dev/null || true
  st=$(post /auth/v1/otp "{\"email\":\"$email\",\"create_user\":$create}")
  [ "$st" = 200 ] || { bad "$email: asking for a code gave $st $(cat /tmp/signin.body)"; return 1; }
  for _ in $(seq 1 40); do
    id=$(curl -sS "$MAILPIT_URL/api/v1/search?query=to:%22$email%22" | json "(d.get('messages') or [{}])[0].get('ID','')")
    [ -n "$id" ] && break; sleep 0.5
  done
  [ -n "$id" ] || { bad "$email: no email arrived in the test mailbox"; return 1; }
  code=$(curl -sS "$MAILPIT_URL/api/v1/message/$id" | json "__import__('re').findall(r'\\b\\d{6}\\b', d.get('Text',''))[0]")
  st=$(post /auth/v1/verify "{\"type\":\"email\",\"email\":\"$email\",\"token\":\"$code\"}")
  [ "$st" = 200 ] || { bad "$email: verifying the code gave $st $(cat /tmp/signin.body)"; return 1; }
  json "d['access_token']" < /tmp/signin.body
}

STAFF_ROWS=$("${PSQL[@]}" -c "select count(*) from public.staff")
AUDIT_ANY=$("${PSQL[@]}" -c "select count(*) from (select 1 from public.audit_log limit 1) a")
ACTIVE=$("${PSQL[@]}" -c "select u.email || ' ' || s.role from public.staff s join auth.users u on u.id = s.user_id
                           where s.active order by u.email")
[ -n "$ACTIVE" ] || bad "the restored copy has no active staff to sign in"
n=0
while read -r email role; do
  [ -n "$email" ] || continue
  n=$((n + 1))
  tok=$(session_for "$email" false) || continue
  st=$(post /rest/v1/rpc/my_staff '{}' "$tok")
  got=$(json "d.get('role') if isinstance(d, dict) else None" < /tmp/signin.body)
  [ "$st" = 200 ] && [ "$got" = "$role" ] || bad "$email: my_staff gave $st, role $got (expected $role)"
  # The staff list: everyone to an owner, only their own row to anyone else.
  st=$(get "/rest/v1/staff?select=user_id" "$tok")
  seen=$(json "len(d) if isinstance(d, list) else -1" < /tmp/signin.body)
  want=$([ "$role" = owner ] && echo "$STAFF_ROWS" || echo 1)
  [ "$st" = 200 ] && [ "$seen" = "$want" ] || bad "$email ($role): the staff list showed $seen rows (expected $want)"
  # The audit log: owners only.
  st=$(get "/rest/v1/audit_log?select=id&limit=1" "$tok")
  seen=$(json "len(d) if isinstance(d, list) else -1" < /tmp/signin.body)
  want=$([ "$role" = owner ] && echo "$AUDIT_ANY" || echo 0)
  [ "$st" = 200 ] && [ "$seen" = "$want" ] || bad "$email ($role): the audit log showed $seen rows (expected $want)"
  note "$email signed in as $role"
done <<< "$ACTIVE"

STRANGER="not-staff-$RANDOM@example.com"
if tok=$(session_for "$STRANGER" true); then
  st=$(post /rest/v1/rpc/my_staff '{}' "$tok")
  [ "$st" -ge 400 ] || bad "a login with no staff record was let in by my_staff ($st)"
  get "/rest/v1/staff?select=user_id" "$tok" >/dev/null
  [ "$(json "len(d) if isinstance(d, list) else 0" < /tmp/signin.body)" = 0 ] || bad "a login with no staff record saw staff rows"
  get "/rest/v1/audit_log?select=id&limit=1" "$tok" >/dev/null
  [ "$(json "len(d) if isinstance(d, list) else 0" < /tmp/signin.body)" = 0 ] || bad "a login with no staff record saw the audit log"
fi
st=$(post /rest/v1/rpc/my_staff '{}')
[ "$st" -ge 400 ] || bad "an anonymous caller was let in by my_staff ($st)"

if [ -n "${CHECKS_OUT:-}" ] && [ -f "$CHECKS_OUT" ]; then
  python3 - "$CHECKS_OUT" "$FAILS" "$n" <<'PY'
import json, sys
p, fails, n = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
d = json.load(open(p))
d["checks"]["sign_in_and_permissions"] = fails == 0 and n > 0
json.dump(d, open(p, "w"), sort_keys=True)
PY
fi
[ "$FAILS" = 0 ] && [ "$n" -gt 0 ] && note "every active staff member ($n) signed in with the right role; strangers refused"
[ "$FAILS" = 0 ] && [ "$n" -gt 0 ]
