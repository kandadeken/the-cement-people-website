#!/usr/bin/env bash
# =============================================================================
# Backups, second trigger and start log (20261202170000).
#
# The test database is plain Postgres, without Supabase's Vault, pg_net or
# pg_cron, so Vault and pg_net are stood in for: a "vault.decrypted_secrets"
# holding a test key, a "net.http_post" / "net.http_get" that write down what
# they were asked to send, and a "net._http_response" table where the test
# plays GitHub's answers.
#
#   A. No key: "no_token" logged, nothing sent, Home says so at once.
#   B. Key, no pg_net: "no_net" logged, Home says so.
#   C. Sent: exactly one call to GitHub's Run workflow address with the slot,
#      the key as a Bearer token and GitHub's headers; "sent" is only
#      "queued": too early, Home says nothing.
#   D. GitHub refuses (401): "rejected", Home warns with the HTTP status.
#   E. GitHub accepts (204): the checker asks for runs; THIS start's run
#      (named "[start tcp-test-<id>]") is seen: "run_started".
#   F. Accepted, but only other runs appear (one started by hand, another
#      start's): "no_run", Home warns. Never a false "started".
#   G. No answer within 15 minutes: "no_answer", Home warns.
#   H. Accepted, but the run list never comes back: run_seen "no_answer".
#   I. Waiting: no warning before 30 minutes, a warning after.
#   J. Running the checker again adds nothing (one entry per step).
#   K. The log is append-only and cannot be emptied.
#   L. The key never appears in the log.
#   M. Only slots 0200 and 1300; a bad slot sends nothing.
#   N. Nobody but the database owner can use any of it.
#   O. No schedule without pg_cron.
#   P. The removal puts Home back as it was and drops everything else.
#   R. After run_started: no checked copy within an hour (cancelled in
#      GitHub's queue, failed, or still running) -> Home warns; a checked
#      copy after the start, or in the 3 hours before it -> quiet.
#   Q. The job's skip rule (supabase/backup/recent-copy.sh): skip only if an
#      encrypted copy was stored in the window; a run that stored nothing
#      (skipped, failed, or another workflow), an expired copy, an older copy
#      or a different artifact never counts; every page of the list is read.
# =============================================================================
set -euo pipefail
DB="${TCP_TEST_DB:?run this through run-tests.sh}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REMOVE="$HERE/rollback/20261202170000_backup_second_trigger_remove.sql"
OWNER="11111111-1111-1111-1111-111111111111"
PSQL=(psql -X -q -t -A -v ON_ERROR_STOP=1 --no-psqlrc -d "$DB")
fail() { echo "TEST FAILED: $1"; exit 1; }
q() { "${PSQL[@]}" -c "$1"; }
start() { q "select tcp_private.start_backup_run('$1')"; }
check() { q "select tcp_private.check_backup_starts(${1:-now()})"; }
home() { "${PSQL[@]}" -c "set request.jwt.claim.sub = '$OWNER'; set role authenticated;" \
           -c "select coalesce(string_agg(w, ' | '), '') from jsonb_array_elements_text(public.website_status() -> 'backup_warnings') w"; }
newest() { q "select id from tcp_private.backup_start_log where step = 'asked' order by id desc limit 1"; }
step_of() { q "select coalesce(string_agg(outcome || coalesce(':' || http_status, ''), ','), '-') from tcp_private.backup_start_log where start_id = $1 and step = '$2'"; }
answer() { q "insert into net._http_response (id, status_code, content) values ($1, $2, \$j\$$3\$j\$)" >/dev/null; }
last_call() { q "select max(id) from net.calls_for_test"; }

# ---------------------------------------------- A. no key
[ "$(start 0200)" = "no_token" ] || fail "A1 with no Vault the answer should be no_token"
[ "$(q "select outcome from tcp_private.backup_start_log where id = $(newest)")" = "no_token" ] || fail "A2 no_token should be logged"
home | grep -q "no GitHub key is stored" || fail "A3 Home should say at once that no key is stored: $(home)"
q "create schema vault;
   create table vault.secrets_for_test (name text, decrypted_secret text);
   create view vault.decrypted_secrets as select name, decrypted_secret from vault.secrets_for_test;
   insert into vault.secrets_for_test values ('some_other_key', 'not-this-one'), ('tcp_backup_dispatch_token', '   ');" >/dev/null
[ "$(start 0200)" = "no_token" ] || fail "A4 a blank key, or a key with another name, counts as none"

# ---------------------------------------------- B. key, no pg_net
q "update vault.secrets_for_test set decrypted_secret = '  github_pat_TEST123  ' where name = 'tcp_backup_dispatch_token'" >/dev/null
[ "$(start 1300)" = "no_net" ] || fail "B1 without pg_net the answer should be no_net"
home | grep -q "could not reach GitHub" || fail "B2 Home should say GitHub could not be reached: $(home)"

# ---------------------------------------------- C. sent (queued only)
q "create schema net;
   create sequence net.req_seq;
   create table net.calls_for_test (id bigint, method text, url text, body jsonb, headers jsonb, timeout_milliseconds int);
   create table net._http_response (id bigint, status_code int, content text, error_msg text);
   create function net.http_post(url text, body jsonb default '{}', params jsonb default '{}',
                                 headers jsonb default '{}', timeout_milliseconds int default 5000)
     returns bigint language sql as \$\$
       insert into net.calls_for_test select nextval('net.req_seq'), 'POST', url, body, headers, timeout_milliseconds returning id \$\$;
   create function net.http_get(url text, params jsonb default '{}', headers jsonb default '{}',
                                timeout_milliseconds int default 5000)
     returns bigint language sql as \$\$
       insert into net.calls_for_test select nextval('net.req_seq'), 'GET', url, null, headers, timeout_milliseconds returning id \$\$;" >/dev/null
[ "$(start 1300)" = "sent" ] || fail "C1 with a key and pg_net the answer should be sent"
S1=$(newest); R1=$(last_call)
[ "$(q "select count(*) from net.calls_for_test")" = "1" ] || fail "C2 exactly one call to GitHub"
[ "$(q "select method || ' ' || url from net.calls_for_test where id = $R1")" = "POST https://api.github.com/repos/kandadeken/tcp-backups/actions/workflows/backup.yml/dispatches" ] \
  || fail "C3 the call must go to GitHub's Run workflow address for backup.yml in tcp-backups"
[ "$(q "select body = jsonb_build_object('ref', 'main', 'inputs', jsonb_build_object('slot', '1300', 'start_ref', 'tcp-test-$S1'))
               from net.calls_for_test where id = $R1")" = "t" ] \
  || fail "C4 the body must ask for main with the slot and this start's reference: $(q "select body from net.calls_for_test where id = $R1")"
[ "$(q "select headers ->> 'Authorization' from net.calls_for_test where id = $R1")" = "Bearer github_pat_TEST123" ] \
  || fail "C5 the key must be sent as a Bearer token, spaces trimmed"
[ "$(q "select headers ->> 'Accept' = 'application/vnd.github+json' and headers ->> 'X-GitHub-Api-Version' = '2022-11-28'
               and headers ? 'User-Agent' and timeout_milliseconds = 10000 from net.calls_for_test where id = $R1")" = "t" ] \
  || fail "C6 GitHub's headers and a 10-second limit"
[ "$(q "select request_id from tcp_private.backup_start_log where id = $S1")" = "$R1" ] || fail "C7 the log keeps pg_net's request id"
[ "$(check)" = "0" ] || fail "C8 with no answer yet and under 15 minutes, the checker waits"
[ -z "$(home)" ] || [ -z "$(home | grep -i 'backup start\|backup scheduler')" ] || fail "C9 'sent' is too early to warn: $(home)"

# ---------------------------------------------- D. GitHub refuses
answer "$R1" 401 '{"message":"Bad credentials"}'
check >/dev/null
[ "$(step_of "$S1" github_answer)" = "rejected:401" ] || fail "D1 a 401 should be logged as rejected"
home | grep -q "GitHub refused the .* backup start (HTTP 401)" || fail "D2 Home should say GitHub refused, with the status: $(home)"

# ---------------------------------------------- E. accepted, run seen
start 0200 >/dev/null; S2=$(newest); R2=$(last_call)
answer "$R2" 204 ''
check >/dev/null
[ "$(step_of "$S2" github_answer)" = "accepted:204" ] || fail "E1 a 204 should be logged as accepted"
G2=$(last_call)
[ "$G2" != "$R2" ] || fail "E2 an accepted start should make the checker ask GitHub for its runs"
q "select url from net.calls_for_test where id = $G2" | grep -q "/actions/workflows/backup.yml/runs?event=workflow_dispatch&per_page=30&created=%3E%3D20" \
  || fail "E3 the run question must ask for this workflow's Run-workflow runs since the start: $(q "select url from net.calls_for_test where id = $G2")"
[ "$(q "select request_id from tcp_private.backup_start_log where start_id = $S2 and step = 'github_answer'")" = "$G2" ] || fail "E4 the log keeps the run question's id"
answer "$G2" 200 "{\"total_count\":2,\"workflow_runs\":[{\"id\":7,\"display_title\":\"Backup tcp-test\"},{\"id\":8,\"display_title\":\"Backup tcp-test [start tcp-test-$S2]\"}]}"
check >/dev/null
[ "$(step_of "$S2" run_seen)" = "run_started:200" ] || fail "E5 this start's run seen should be logged as run_started"
[ "$(q "select detail from tcp_private.backup_start_log where start_id = $S2 and step = 'run_seen'")" = "GitHub run 8" ] || fail "E5b the log names the run"
[ -z "$(home | grep -i 'backup start\|backup scheduler\|backup run')" ] || fail "E6 a start whose run began should not warn (yet): $(home)"

# ---------------------------------------------- F. accepted, no run
start 1300 >/dev/null; S3=$(newest); answer "$(last_call)" 204 ''; check >/dev/null
# Only a run started by hand and another start's run: neither is this one.
answer "$(last_call)" 200 "{\"total_count\":2,\"workflow_runs\":[{\"id\":9,\"display_title\":\"Backup tcp-test\"},{\"id\":10,\"display_title\":\"Backup tcp-test [start tcp-test-$S2]\"}]}"; check >/dev/null
[ "$(step_of "$S3" run_seen)" = "no_run:200" ] || fail "F1 other runs must not count: no_run"
home | grep -q "no backup run appeared" || fail "F2 Home should warn that no run appeared: $(home)"

# ---------------------------------------------- G. no answer
start 0200 >/dev/null; S4=$(newest)
[ "$(check "now() + interval '10 minutes'")" = "0" ] || fail "G1 under 15 minutes the checker still waits"
check "now() + interval '16 minutes'" >/dev/null
[ "$(step_of "$S4" github_answer)" = "no_answer" ] || fail "G2 nothing in 15 minutes should be logged as no_answer"
home | grep -q "GitHub did not answer the" || fail "G3 Home should warn there was no answer: $(home)"

# ---------------------------------------------- H. accepted, run list never comes
start 1300 >/dev/null; S5=$(newest); answer "$(last_call)" 204 ''; check >/dev/null
check "now() + interval '16 minutes'" >/dev/null
[ "$(step_of "$S5" run_seen)" = "no_answer" ] || fail "H1 a run question with no answer in 15 minutes should be no_answer"
home | grep -q "Could not check whether the .* backup run started" || fail "H2 Home should say the run could not be checked: $(home)"

# ---------------------------------------------- I. waiting
start 0200 >/dev/null; S6=$(newest)
[ -z "$(q "select tcp_private.backup_start_problem($S6, now() + interval '20 minutes')")" ] || fail "I1 no answer yet at 20 minutes is not a warning"
q "select tcp_private.backup_start_problem($S6, now() + interval '31 minutes')" | grep -q "has not answered" || fail "I2 no answer at 31 minutes is a warning"
answer "$(last_call)" 204 ''; check >/dev/null
[ -z "$(q "select tcp_private.backup_start_problem($S6, now() + interval '20 minutes')")" ] || fail "I3 accepted, run not checked yet at 20 minutes is not a warning"
q "select tcp_private.backup_start_problem($S6, now() + interval '31 minutes')" | grep -q "no run has been seen yet" || fail "I4 accepted with no run check at 31 minutes is a warning"

# ---------------------------------------------- R. a checked copy must follow
ev() { q "insert into public.backup_events (kind, passed, happened_at, evidence, request_id, request_fingerprint)
          values ('verified', true, $1, 'test 41', gen_random_uuid(), 'r')" >/dev/null; }
q "set session_replication_role = replica; delete from public.backup_events" >/dev/null
[ -z "$(q "select tcp_private.backup_start_problem($S2, now() + interval '50 minutes')")" ] || fail "R1 within the hour, no warning yet"
q "select tcp_private.backup_start_problem($S2, now() + interval '61 minutes')" | grep -q "no checked copy was recorded within an hour" \
  || fail "R2 no checked copy an hour after the start must warn (a cancelled run cannot vanish silently)"
ev "now() + interval '4 minutes'"
[ -z "$(q "select tcp_private.backup_start_problem($S2, now() + interval '61 minutes')")" ] || fail "R3 a checked copy after the start: no warning"
q "set session_replication_role = replica; delete from public.backup_events" >/dev/null
ev "now() - interval '2 hours'"
[ -z "$(q "select tcp_private.backup_start_problem($S2, now() + interval '61 minutes')")" ] || fail "R4 a checked copy in the 3 hours before (the run skipped itself): no warning"
q "set session_replication_role = replica; delete from public.backup_events" >/dev/null
ev "now() - interval '4 hours'"
q "select tcp_private.backup_start_problem($S2, now() + interval '61 minutes')" | grep -q "no checked copy" || fail "R5 a copy older than the window does not count"

# ---------------------------------------------- J. one entry per step
before=$(q "select count(*) from tcp_private.backup_start_log")
check >/dev/null; check >/dev/null
[ "$(q "select count(*) from tcp_private.backup_start_log")" = "$before" ] || fail "J running the checker again must add nothing"
if q "insert into tcp_private.backup_start_log (start_id, slot, step, outcome) values ($S1, '1300', 'github_answer', 'accepted')" >/dev/null 2>&1; then
  fail "J2 a second answer for one start must be refused"; fi

# ---------------------------------------------- K. append-only
for sql in "update tcp_private.backup_start_log set outcome = 'sent' where id = $S1" \
           "delete from tcp_private.backup_start_log where id = $S1" \
           "truncate tcp_private.backup_start_log"; do
  if q "$sql" >/dev/null 2>&1; then fail "K the log must refuse: $sql"; fi
done

# ---------------------------------------------- L. the key is never logged
[ "$(q "select count(*) from tcp_private.backup_start_log t where t::text ilike '%github_pat%' or t::text ilike '%TEST123%'")" = "0" ] \
  || fail "L the key must never appear in the log"

# ---------------------------------------------- M. slots
calls=$(q "select count(*) from net.calls_for_test")
for bad in "'0300'" "''" "null"; do
  if q "select tcp_private.start_backup_run($bad)" >/dev/null 2>&1; then fail "M slot $bad should be refused"; fi
done
[ "$(q "select count(*) from net.calls_for_test")" = "$calls" ] || fail "M a refused slot must send nothing"

# ---------------------------------------------- N. who can use it
for r in anon authenticated service_role; do
  for f in "tcp_private.start_backup_run(text)" "tcp_private.check_backup_starts(timestamptz)" \
           "tcp_private.backup_dispatch_token()" "tcp_private.ask_github_for_runs(timestamptz)" \
           "tcp_private.github_answer(bigint)" "tcp_private.backup_start_problem(bigint,timestamptz)" \
           "tcp_private.github_headers(text)"; do
    [ "$(q "select has_function_privilege('$r', '$f', 'execute')")" = "f" ] || fail "N $r must not be able to run $f"
  done
  [ "$(q "select has_table_privilege('$r', 'tcp_private.backup_start_log', 'select')")" = "f" ] || fail "N $r must not read the log"
done

# ---------------------------------------------- O. no schedule without pg_cron
if [ "$(q "select count(*) from pg_extension where extname = 'pg_cron'")" = "0" ]; then
  [ -z "$(q "select 1 from pg_namespace where nspname = 'cron'")" ] || fail "O without pg_cron nothing should be scheduled"
fi

# ---------------------------------------------- Q. the job's skip rule
RC="$HERE/backup/recent-copy.sh"
since="2026-12-03T00:45:00Z"
decide() { printf '%s' "$1" | bash "$RC" "$since"; }
[ "$(decide '{"total_count":0,"artifacts":[]}')" = "go" ] || fail "Q1 no copies: go"
[ "$(decide '{"artifacts":[{"name":"tcp-test-111-1-0200","expired":false,"created_at":"2026-12-03T02:21:00Z"}]}')" = "skip" ] \
  || fail "Q2 a copy stored in the window: skip"
[ "$(decide '{"artifacts":[{"name":"tcp-test-111-1-0200","expired":false,"created_at":"2026-12-02T23:59:00Z"}]}')" = "go" ] \
  || fail "Q3 a copy older than the window: go"
[ "$(decide '{"artifacts":[{"name":"tcp-test-111-1-0200","expired":true,"created_at":"2026-12-03T02:21:00Z"}]}')" = "go" ] \
  || fail "Q4 an expired copy: go"
[ "$(decide '{"artifacts":[{"name":"github-pages","expired":false,"created_at":"2026-12-03T02:21:00Z"}]}')" = "go" ] \
  || fail "Q5 another workflow's artifact: go"
[ "$(decide '{"artifacts":[{"name":"github-pages","expired":false,"created_at":"2026-12-03T02:30:00Z"},
                          {"name":"tcp-test-222-1-manual","expired":false,"created_at":"2026-12-03T01:00:00Z"}]}')" = "skip" ] \
  || fail "Q6 a hand-made copy in the window also counts: skip"
if printf '{}' | bash "$RC" >/dev/null 2>&1; then fail "Q7 the time is required"; fi
# Two pages, as "gh api --paginate" prints them: the copy is on page 2.
[ "$(decide '{"artifacts":[{"name":"github-pages","expired":false,"created_at":"2026-12-03T02:30:00Z"}]}{"artifacts":[{"name":"tcp-test-333-1-0200","expired":false,"created_at":"2026-12-03T02:21:00Z"}]}')" = "skip" ] \
  || fail "Q8 every page is read: a copy on page 2 counts"

# ---------------------------------------------- P. removal
"${PSQL[@]}" -f "$REMOVE" >/dev/null
[ -z "$(q "select 1 from pg_proc where proname in ('start_backup_run', 'check_backup_starts', 'backup_start_problem',
             'backup_dispatch_token', 'ask_github_for_runs', 'github_answer', 'github_headers')")" ] || fail "P1 the removal should drop every function"
[ -z "$(q "select to_regclass('tcp_private.backup_start_log')")" ] || fail "P2 the removal should drop the start log"
q "select prosrc from pg_proc where proname = 'website_status'" | grep -q "backup_start" && fail "P3 Home should no longer read the start log"
home >/dev/null || fail "P4 Home should still work after the removal"
echo "ok"
