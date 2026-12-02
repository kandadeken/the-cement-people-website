#!/usr/bin/env bash
# =============================================================================
# Backups, second trigger (20261202170000): tcp_private.start_backup_run.
#
# The test database is plain Postgres, without Supabase's Vault or pg_net,
# so both are stood in for here: a "vault.decrypted_secrets" holding a test
# key, and a "net.http_post" that writes down what it was asked to send.
#   A. No Vault at all, no key, or a blank key: "no_token", nothing sent.
#   B. A key but no pg_net: "no_net".
#   C. With both: "sent", and exactly one call to GitHub's "Run workflow"
#      address for backup.yml on main, with the slot, the key as a Bearer
#      token (spaces trimmed) and GitHub's headers.
#   D. Only slots 0200 and 1300.
#   E. Nobody but the database owner can call it.
#   F. Without pg_cron (this database) the migration scheduled nothing.
#   G. The prepared removal takes the function away.
# =============================================================================
set -euo pipefail
DB="${TCP_TEST_DB:?run this through run-tests.sh}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REMOVE="$HERE/rollback/20261202170000_backup_second_trigger_remove.sql"
PSQL=(psql -X -q -t -A -v ON_ERROR_STOP=1 --no-psqlrc -d "$DB")
fail() { echo "TEST FAILED: $1"; exit 1; }
q() { "${PSQL[@]}" -c "$1"; }
start() { q "select tcp_private.start_backup_run('$1')"; }

# ---------------------------------------------- A. no key
[ "$(start 0200)" = "no_token" ] || fail "A1 with no Vault the answer should be no_token"
q "create schema vault;
   create table vault.secrets_for_test (name text, decrypted_secret text);
   create view vault.decrypted_secrets as select name, decrypted_secret from vault.secrets_for_test;" >/dev/null
[ "$(start 0200)" = "no_token" ] || fail "A2 with no key stored the answer should be no_token"
q "insert into vault.secrets_for_test values ('tcp_backup_dispatch_token', '   ')" >/dev/null
[ "$(start 0200)" = "no_token" ] || fail "A3 a blank key counts as none"
q "insert into vault.secrets_for_test values ('some_other_key', 'not-this-one')" >/dev/null
[ "$(start 0200)" = "no_token" ] || fail "A4 only the key with the agreed name is used"

# ---------------------------------------------- B. key, no pg_net
q "delete from vault.secrets_for_test where name = 'tcp_backup_dispatch_token';
   insert into vault.secrets_for_test values ('tcp_backup_dispatch_token', '  github_pat_TEST123  ')" >/dev/null
[ "$(start 1300)" = "no_net" ] || fail "B without pg_net the answer should be no_net"

# ---------------------------------------------- C. key and pg_net
q "create schema net;
   create table net.calls_for_test (url text, body jsonb, headers jsonb, timeout_milliseconds int);
   create function net.http_post(url text, body jsonb default '{}', params jsonb default '{}',
                                 headers jsonb default '{}', timeout_milliseconds int default 5000)
     returns bigint language sql as \$\$
       insert into net.calls_for_test values (url, body, headers, timeout_milliseconds) returning 1::bigint \$\$;" >/dev/null
[ "$(start 1300)" = "sent" ] || fail "C1 with a key and pg_net the answer should be sent"
[ "$(q "select count(*) from net.calls_for_test")" = "1" ] || fail "C2 exactly one call to GitHub"
[ "$(q "select url from net.calls_for_test")" = "https://api.github.com/repos/kandadeken/tcp-backups/actions/workflows/backup.yml/dispatches" ] \
  || fail "C3 the call must go to GitHub's Run workflow address for backup.yml in tcp-backups"
[ "$(q "select body = '{\"ref\": \"main\", \"inputs\": {\"slot\": \"1300\"}}'::jsonb from net.calls_for_test")" = "t" ] \
  || fail "C4 the body must ask for main with the slot: $(q "select body from net.calls_for_test")"
[ "$(q "select headers ->> 'Authorization' from net.calls_for_test")" = "Bearer github_pat_TEST123" ] \
  || fail "C5 the key must be sent as a Bearer token, spaces trimmed"
[ "$(q "select headers ->> 'Accept' = 'application/vnd.github+json' and headers ->> 'X-GitHub-Api-Version' = '2022-11-28'
               and headers ? 'User-Agent' from net.calls_for_test")" = "t" ] || fail "C6 GitHub's headers"
[ "$(q "select timeout_milliseconds from net.calls_for_test")" = "10000" ] || fail "C7 a 10-second limit"

# ---------------------------------------------- D. slots
for bad in "'0300'" "''" "null"; do
  if q "select tcp_private.start_backup_run($bad)" >/dev/null 2>&1; then fail "D slot $bad should be refused"; fi
done
[ "$(q "select count(*) from net.calls_for_test")" = "1" ] || fail "D a refused slot must send nothing"

# ---------------------------------------------- E. who can call it
for r in anon authenticated service_role; do
  [ "$(q "select has_function_privilege('$r', 'tcp_private.start_backup_run(text)', 'execute')")" = "f" ] \
    || fail "E $r must not be able to start a backup"
done

# ---------------------------------------------- F. no schedule without pg_cron
if [ "$(q "select count(*) from pg_extension where extname = 'pg_cron'")" = "0" ]; then
  [ -z "$(q "select 1 from pg_namespace where nspname = 'cron'")" ] || fail "F without pg_cron nothing should be scheduled"
fi

# ---------------------------------------------- G. removal
"${PSQL[@]}" -f "$REMOVE" >/dev/null
[ -z "$(q "select 1 from pg_proc where proname = 'start_backup_run'")" ] || fail "G the removal should drop the function"
echo "ok"
