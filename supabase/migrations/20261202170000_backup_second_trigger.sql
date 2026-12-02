-- =============================================================================
-- Backups: a second trigger that does not depend on GitHub's timer, and a
-- start log that says straight away when a start goes wrong.
--
-- Why
--   The backup job in the private tcp-backups repository works when started
--   by hand (runs on 30 November and 2 December passed every check), but
--   GitHub's own timer never started it: 1 Dec 02:00 and 13:00, 2 Dec 02:17
--   and 13:17 were all missed, with the workflow active, Actions allowed and
--   no warning shown.
--
-- What this adds
--   1. Supabase's own scheduler (pg_cron) presses GitHub's "Run workflow"
--      button for the backup job at 02:45 and 13:45 Accra time (UTC), through
--      pg_net. That is 28 minutes after GitHub's own 02:17 and 13:17 slots. The backup
--      job skips a scheduler run if an encrypted copy was already stored in
--      the last 3 hours (that check is in the job itself).
--   2. tcp_private.backup_start_log: an append-only log of each start, kept
--      apart from backup_events (which stays the record of copies made and
--      checked). One start can have up to three entries:
--        asked          sent | no_token | no_net
--        github_answer  accepted (HTTP 204) | rejected (any other answer) |
--                       no_answer (nothing within 15 minutes)
--        run_seen       run_started | no_run | no_answer
--      "sent" only means pg_net queued the request. Whether GitHub accepted
--      it, and whether ITS run then appeared, are the next two entries: each
--      start passes its own reference (start_ref "tcp-test-<log id>") to the
--      job, which puts it in the run's name ("[start tcp-test-<id>]"), and
--      the checker looks for exactly that run, never just any run.
--      After run_started, the job's own "created" and "verified" records in
--      backup_events say whether the copy was made and passed its checks.
--      If no checked copy is recorded within an hour of a start (and none in
--      the 3 hours before it), Home says so: a run that GitHub cancelled
--      while it waited in its queue (a newer start replaces a waiting one),
--      failed, or never finished can therefore never disappear silently.
--   3. A checker, 5 to 35 minutes after each start, that reads GitHub's
--      answers (net._http_response) and asks GitHub whether a run appeared.
--   4. Home (website_status) warns as soon as the newest start went wrong:
--      no key, GitHub refused, no answer, no run, or no checked copy within
--      an hour.
--
-- The key
--   A GitHub fine-grained token that can only work with Actions in
--   kandadeken/tcp-backups ("Actions: read and write" on that repository
--   only), at most one year's expiry. Daniel creates it and stores it in
--   Supabase's Vault (tcp-test only) as tcp_backup_dispatch_token. It is
--   never in this repository, never in a backup (make-copy.sh leaves the
--   vault and cron schemas out), never in the log, and never seen by Claude.
--   Until it is stored, every start is logged "no_token" and Home says so.
--
-- Databases without pg_cron or pg_net (the plain Postgres of the database
-- tests) get the functions and the log but no schedule.
--
-- Removal: supabase/rollback/20261202170000_backup_second_trigger_remove.sql
-- =============================================================================

do $$
begin
  if exists (select 1 from pg_available_extensions where name = 'pg_cron') then
    create extension if not exists pg_cron with schema pg_catalog;
  end if;
  if exists (select 1 from pg_available_extensions where name = 'pg_net') then
    create extension if not exists pg_net with schema extensions;
  end if;
end;
$$;

-- -----------------------------------------------------------------------------
-- 1. The start log
-- -----------------------------------------------------------------------------
create table tcp_private.backup_start_log (
  id          bigint generated always as identity primary key,  -- also the start's reference
  start_id    bigint references tcp_private.backup_start_log (id),  -- the "asked" entry this follows
  at          timestamptz not null default now(),
  slot        text not null check (slot in ('0200', '1300')),
  step        text not null check (step in ('asked', 'github_answer', 'run_seen')),
  outcome     text not null,
  http_status integer,
  request_id  bigint,          -- pg_net's id for the request this entry sent
  detail      text check (char_length(detail) <= 300),
  constraint backup_start_log_outcome check (
       (step = 'asked'         and outcome in ('sent', 'no_token', 'no_net'))
    or (step = 'github_answer' and outcome in ('accepted', 'rejected', 'no_answer'))
    or (step = 'run_seen'      and outcome in ('run_started', 'no_run', 'no_answer'))),
  constraint backup_start_log_chain check ((step = 'asked') = (start_id is null))
);
create unique index backup_start_log_one_per_step
  on tcp_private.backup_start_log (start_id, step) where start_id is not null;
comment on table tcp_private.backup_start_log is
  'Each time Supabase''s scheduler asks GitHub to start the backup job, and what happened next. Append-only. Never holds the key.';

create trigger backup_start_log_append_only before update or delete on tcp_private.backup_start_log
  for each row execute function tcp_private.guard_append_only();
create trigger backup_start_log_no_truncate before truncate on tcp_private.backup_start_log
  for each statement execute function tcp_private.guard_append_only();
revoke all on table tcp_private.backup_start_log from public, anon, authenticated, service_role;

-- -----------------------------------------------------------------------------
-- 2. Talking to GitHub
-- -----------------------------------------------------------------------------
-- The key from Supabase's Vault, or null. Read by name only; never logged.
create function tcp_private.backup_dispatch_token()
returns text
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  token text;
begin
  begin
    execute 'select decrypted_secret from vault.decrypted_secrets
              where name = ''tcp_backup_dispatch_token'' limit 1' into token;
  exception when undefined_table or invalid_schema_name then
    return null;
  end;
  return nullif(btrim(token), '');
end;
$$;

create function tcp_private.github_headers(p_token text)
returns jsonb
language sql
immutable
set search_path = ''
as $$
  select jsonb_build_object('Authorization', 'Bearer ' || p_token,
                            'Accept', 'application/vnd.github+json',
                            'X-GitHub-Api-Version', '2022-11-28',
                            'User-Agent', 'tcp-backup-start',
                            'Content-Type', 'application/json');
$$;

-- Ask GitHub to start the backup job for one slot. Logs and returns what it
-- did: "sent" means only that pg_net queued the request.
create function tcp_private.start_backup_run(p_slot text)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  token text;
  req   bigint;
  sid   bigint;
begin
  if p_slot is null or p_slot not in ('0200', '1300') then
    raise exception 'Unknown backup slot: %', coalesce(p_slot, 'none');
  end if;
  token := tcp_private.backup_dispatch_token();
  if token is null then
    insert into tcp_private.backup_start_log (slot, step, outcome) values (p_slot, 'asked', 'no_token');
    return 'no_token';
  end if;
  -- The log entry's id is taken first: it is this start's reference, passed
  -- to GitHub so the checker can find exactly this start's run.
  sid := nextval(pg_get_serial_sequence('tcp_private.backup_start_log', 'id'));
  begin
    execute 'select net.http_post(url := $1, body := $2, headers := $3, timeout_milliseconds := 10000)'
      into req
      using 'https://api.github.com/repos/kandadeken/tcp-backups/actions/workflows/backup.yml/dispatches',
            jsonb_build_object('ref', 'main', 'inputs',
                               jsonb_build_object('slot', p_slot, 'start_ref', 'tcp-test-' || sid)),
            tcp_private.github_headers(token);
  exception when undefined_function or invalid_schema_name then
    insert into tcp_private.backup_start_log (id, slot, step, outcome) overriding system value
    values (sid, p_slot, 'asked', 'no_net');
    return 'no_net';
  end;
  insert into tcp_private.backup_start_log (id, slot, step, outcome, request_id) overriding system value
  values (sid, p_slot, 'asked', 'sent', req);
  return 'sent';
end;
$$;
comment on function tcp_private.start_backup_run(text) is
  'Asks GitHub to start the tcp-backups backup job for slot 0200 or 1300 (key: Vault tcp_backup_dispatch_token). Called by pg_cron. "sent" = queued only.';

-- Ask GitHub for the backup workflow's 50 newest runs, on every branch and
-- of every kind. The checker then looks for this start's title in the list.
-- No filters on purpose: tested on 2 Dec 2026, GitHub's filtered run lists
-- (by event, branch or created time) left out a run that the plain list
-- already showed, so a filtered question could wrongly say "no run".
-- 50 runs is weeks of history at four runs a day.
-- Returns pg_net's request id, or null if it cannot ask (no key, no pg_net).
create function tcp_private.ask_github_for_runs()
returns bigint
language plpgsql
security definer
set search_path = ''
as $$
declare
  token text := tcp_private.backup_dispatch_token();
  req   bigint;
begin
  if token is null then
    return null;
  end if;
  execute 'select net.http_get(url := $1, headers := $2, timeout_milliseconds := 10000)'
    into req
    using 'https://api.github.com/repos/kandadeken/tcp-backups/actions/workflows/backup.yml/runs?per_page=50',
          tcp_private.github_headers(token);
  return req;
exception when undefined_function or invalid_schema_name then
  return null;
end;
$$;

-- GitHub's answer to one pg_net request, or no row yet.
create function tcp_private.github_answer(p_request_id bigint, out status_code integer, out content text, out has_answer boolean)
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  has_answer := false;
  if p_request_id is null then
    return;
  end if;
  begin
    execute 'select status_code, coalesce(content, error_msg) from net._http_response where id = $1'
      into status_code, content using p_request_id;
    has_answer := status_code is not null or content is not null;
  exception when undefined_table or invalid_schema_name then
    has_answer := false;
  end;
end;
$$;

-- -----------------------------------------------------------------------------
-- 3. The checker: follows each start in the last 6 hours (pg_net keeps
--    answers for 6 hours). p_now exists so the tests can move the clock.
-- -----------------------------------------------------------------------------
create function tcp_private.check_backup_starts(p_now timestamptz default now())
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  a      tcp_private.backup_start_log;
  ans    record;
  run_id text;
  listed boolean;
  n      integer := 0;
begin
  -- GitHub's answer to each start that was sent.
  for a in select l.* from tcp_private.backup_start_log l
            where l.step = 'asked' and l.outcome = 'sent' and l.at > p_now - interval '6 hours'
              and not exists (select 1 from tcp_private.backup_start_log x
                               where x.start_id = l.id and x.step = 'github_answer')
            order by l.id loop
    select * into ans from tcp_private.github_answer(a.request_id);
    if ans.has_answer and ans.status_code = 204 then
      -- Accepted. Now ask whether a run appeared (read on the next check).
      insert into tcp_private.backup_start_log (start_id, at, slot, step, outcome, http_status, request_id)
      values (a.id, p_now, a.slot, 'github_answer', 'accepted', 204,
              tcp_private.ask_github_for_runs());
      n := n + 1;
    elsif ans.has_answer then
      insert into tcp_private.backup_start_log (start_id, at, slot, step, outcome, http_status, detail)
      values (a.id, p_now, a.slot, 'github_answer', 'rejected', ans.status_code, left(ans.content, 300));
      n := n + 1;
    elsif a.at < p_now - interval '15 minutes' then
      insert into tcp_private.backup_start_log (start_id, at, slot, step, outcome, detail)
      values (a.id, p_now, a.slot, 'github_answer', 'no_answer', 'No answer from GitHub within 15 minutes');
      n := n + 1;
    end if;
  end loop;

  -- For each accepted start: did a run appear?
  for a in select l.* from tcp_private.backup_start_log l
            where l.step = 'github_answer' and l.outcome = 'accepted' and l.at > p_now - interval '6 hours'
              and not exists (select 1 from tcp_private.backup_start_log x
                               where x.start_id = l.start_id and x.step = 'run_seen')
            order by l.id loop
    select * into ans from tcp_private.github_answer(a.request_id);
    if ans.has_answer and ans.status_code = 200 then
      -- Only THIS start's run counts: its name carries "[start tcp-test-<id>]".
      begin
        select r ->> 'id' into run_id
          from jsonb_array_elements(ans.content::jsonb -> 'workflow_runs') r
         where r ->> 'display_title' like '%[start tcp-test-' || a.start_id || ']%'
         limit 1;
        listed := true;
      exception when others then
        listed := false;
      end;
      insert into tcp_private.backup_start_log (start_id, at, slot, step, outcome, http_status, detail)
      values (a.start_id, p_now, a.slot, 'run_seen',
              case when not listed then 'no_answer' when run_id is not null then 'run_started' else 'no_run' end,
              200, case when not listed then 'GitHub''s list of runs could not be read'
                        when run_id is not null then 'GitHub run ' || run_id end);
      n := n + 1;
    elsif ans.has_answer then
      insert into tcp_private.backup_start_log (start_id, at, slot, step, outcome, http_status, detail)
      values (a.start_id, p_now, a.slot, 'run_seen', 'no_answer', ans.status_code, left(ans.content, 300));
      n := n + 1;
    elsif a.request_id is null or a.at < p_now - interval '15 minutes' then
      insert into tcp_private.backup_start_log (start_id, at, slot, step, outcome, detail)
      values (a.start_id, p_now, a.slot, 'run_seen', 'no_answer',
              case when a.request_id is null then 'Could not ask GitHub for its runs'
                   else 'No answer from GitHub within 15 minutes' end);
      n := n + 1;
    end if;
  end loop;
  return n;
end;
$$;

-- What went wrong with one start, in plain words, or null (fine, or too
-- early to say). Used by Home.
create function tcp_private.backup_start_problem(p_start_id bigint, p_now timestamptz default now())
returns text
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  a    tcp_private.backup_start_log;
  ans  tcp_private.backup_start_log;
  run  tcp_private.backup_start_log;
  hhmm text;
begin
  select * into a from tcp_private.backup_start_log where id = p_start_id and step = 'asked';
  if a.id is null then
    return null;
  end if;
  hhmm := to_char(a.at at time zone 'UTC', 'HH24:MI');
  if a.outcome = 'no_token' then
    return format('The backup scheduler could not start the %s backup: no GitHub key is stored (Supabase Vault: tcp_backup_dispatch_token)', hhmm);
  elsif a.outcome = 'no_net' then
    return format('The backup scheduler could not reach GitHub at %s (pg_net is missing)', hhmm);
  end if;
  select * into ans from tcp_private.backup_start_log where start_id = a.id and step = 'github_answer';
  if ans.id is null then
    return case when a.at < p_now - interval '30 minutes'
                then format('GitHub has not answered the %s backup start', hhmm) end;
  elsif ans.outcome = 'rejected' then
    return format('GitHub refused the %s backup start (HTTP %s)', hhmm, ans.http_status);
  elsif ans.outcome = 'no_answer' then
    return format('GitHub did not answer the %s backup start', hhmm);
  end if;
  select * into run from tcp_private.backup_start_log where start_id = a.id and step = 'run_seen';
  if run.id is null then
    return case when ans.at < p_now - interval '30 minutes'
                then format('GitHub accepted the %s backup start, but no run has been seen yet', hhmm) end;
  elsif run.outcome = 'no_run' then
    return format('GitHub accepted the %s backup start, but no backup run appeared', hhmm);
  elsif run.outcome = 'no_answer' then
    return format('Could not check whether the %s backup run started', hhmm);
  end if;
  -- run_started: a checked copy must follow within an hour (or one was
  -- already made in the 3 hours before, which is why the run skipped itself).
  if exists (select 1 from public.backup_events e
              where e.kind = 'verified' and e.passed and e.happened_at >= a.at - interval '3 hours') then
    return null;
  end if;
  return case when a.at < p_now - interval '1 hour'
              then format('The %s backup run started on GitHub, but no checked copy was recorded within an hour (cancelled in GitHub''s queue, failed, or still running)', hhmm) end;
end;
$$;

-- Only the scheduler and the database owner use these.
revoke all on function tcp_private.backup_dispatch_token() from public, anon, authenticated, service_role;
revoke all on function tcp_private.github_headers(text) from public, anon, authenticated, service_role;
revoke all on function tcp_private.start_backup_run(text) from public, anon, authenticated, service_role;
revoke all on function tcp_private.ask_github_for_runs() from public, anon, authenticated, service_role;
revoke all on function tcp_private.github_answer(bigint) from public, anon, authenticated, service_role;
revoke all on function tcp_private.check_backup_starts(timestamptz) from public, anon, authenticated, service_role;
revoke all on function tcp_private.backup_start_problem(bigint, timestamptz) from public, anon, authenticated, service_role;

-- -----------------------------------------------------------------------------
-- 4. Home: website_status, as in 20261130120000, plus the start warning
-- -----------------------------------------------------------------------------
create or replace function public.website_status()
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  live    record;
  q       record;
  backup  jsonb;
  warns   jsonb := '[]';
  k       text;
  last    public.backup_events;
  mb      constant numeric := 1024 * 1024;
  dl      numeric;
  st      tcp_private.backup_start_log;
  problem text;
begin
  perform tcp_private.require_role('owner', 'sales', 'finance');
  select r.release_no, r.note, r.fingerprint, l.since, l.how into live
    from public.site_live l join public.catalogue_releases r on r.id = l.release_id;
  select r.release_no, r.note, q2.requested_at, q2.status into q
    from public.site_publish_requests q2 join public.catalogue_releases r on r.id = q2.release_id
   where q2.status in ('queued', 'building', 'unresolved')
   order by case q2.status when 'queued' then 1 else 0 end, r.release_no limit 1;
  backup := '{}';
  foreach k in array array['created', 'verified', 'off_site', 'restore_tested'] loop
    select * into last from public.backup_events where kind = k order by happened_at desc, id desc limit 1;
    backup := backup || jsonb_build_object(k, case when last.id is null then null else jsonb_build_object(
      'passed', last.passed, 'happened_at', last.happened_at, 'evidence', last.evidence) end);
    if last.id is null then
      warns := warns || to_jsonb(case k when 'created'  then 'No backup copy has been made yet'
                                        when 'verified' then 'No backup has been verified yet'
                                        when 'off_site' then 'No off-site copy has been recorded yet'
                                        else 'No restore test has been recorded yet' end);
    elsif not last.passed then
      warns := warns || to_jsonb(case k when 'created'  then 'The last backup copy failed'
                                        when 'verified' then 'The last backup check failed'
                                        when 'off_site' then 'The last off-site copy failed'
                                        else 'The last restore test failed' end);
    elsif k in ('created', 'verified') and last.happened_at < now() - interval '1 day' then
      warns := warns || to_jsonb(case k when 'created' then 'No backup copy in the last day'
                                        else 'No verified backup in the last day' end);
    elsif k = 'off_site' and last.happened_at < now() - interval '8 days' then
      warns := warns || to_jsonb('No off-site copy in the last 8 days'::text);
    elsif k = 'restore_tested' and last.happened_at < now() - interval '95 days' then
      warns := warns || to_jsonb('No restore test in the last 95 days'::text);
    end if;
    last := null;
  end loop;

  -- The Free plan's limits, from what the job measured.
  select * into last from public.backup_events
   where kind = 'verified' and passed and details is not null
   order by happened_at desc, id desc limit 1;
  if last.id is not null then
    if coalesce((last.details ->> 'database_bytes')::numeric, 0) > 350 * mb then
      warns := warns || to_jsonb('The database is over 350 MB (the Free plan allows 500 MB)'::text);
    end if;
    if coalesce((last.details ->> 'stored_copies_bytes')::numeric, 0) > 350 * mb then
      warns := warns || to_jsonb('Stored backup copies are over 350 MB (GitHub Free allows 500 MB)'::text);
    end if;
  end if;
  select coalesce(sum((e.details ->> 'downloaded_bytes')::numeric), 0) into dl
    from public.backup_events e
   where e.kind = 'created' and e.passed and e.details ? 'downloaded_bytes'
     and e.happened_at > now() - interval '30 days';
  if dl > 2048 * mb then
    warns := warns || to_jsonb('Backup copies used over 2 GB of bandwidth in the last 30 days (the Free plan allows 5 GB a month)'::text);
  end if;

  -- The second trigger (Supabase's scheduler, 20261202170000): if its newest
  -- start in the last 26 hours went wrong, say how, straight away (the
  -- "No backup copy in the last day" warning above only comes a day later).
  select * into st from tcp_private.backup_start_log
   where step = 'asked' and at > now() - interval '26 hours'
   order by at desc, id desc limit 1;
  if st.id is not null then
    problem := tcp_private.backup_start_problem(st.id, now());
    if problem is not null then
      warns := warns || to_jsonb(problem);
    end if;
  end if;

  return jsonb_build_object(
    'live', case when live.release_no is null then null else jsonb_build_object(
      'release_no', live.release_no, 'note', live.note, 'fingerprint', live.fingerprint,
      'since', live.since, 'how', live.how) end,
    'waiting', case when q.release_no is null then null else jsonb_build_object(
      'release_no', q.release_no, 'note', q.note, 'requested_at', q.requested_at, 'status', q.status) end,
    'publishing_connected', false,
    'draft_count', (select count(*) from public.product_drafts) + (select count(*) from public.category_drafts),
    'notice', (select jsonb_build_object('message', n.message, 'is_on', n.is_on, 'ends_at', n.ends_at,
                       'showing', n.is_on and (n.ends_at is null or n.ends_at > now()), 'set_at', n.set_at)
                 from public.site_notice n where n.id = 1),
    'backups', backup,
    'backup_warnings', warns);
end;
$$;

-- website_status keeps its grants (replaced in place).

-- -----------------------------------------------------------------------------
-- 5. The schedule (UTC = Accra): start at 02:45 and 13:45; check at 02:50,
--    02:55, 03:00, 03:10, 03:20 (and the same after 13:45).
-- -----------------------------------------------------------------------------
do $$
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.schedule('tcp-backup-start-0200', '45 2 * * *', $c$select tcp_private.start_backup_run('0200')$c$);
    perform cron.schedule('tcp-backup-start-1300', '45 13 * * *', $c$select tcp_private.start_backup_run('1300')$c$);
    perform cron.schedule('tcp-backup-check-a', '50,55 2,13 * * *', $c$select tcp_private.check_backup_starts()$c$);
    perform cron.schedule('tcp-backup-check-b', '0,10,20 3,14 * * *', $c$select tcp_private.check_backup_starts()$c$);
  end if;
end;
$$;
