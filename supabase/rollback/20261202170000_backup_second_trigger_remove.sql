-- =============================================================================
-- Backups, second trigger and start log: removal, prepared in advance.
--
-- NOT a migration. Undoes 20261202170000_backup_second_trigger.sql: the four
-- scheduled jobs, the functions and the start log go, and website_status is
-- put back exactly as 20261130120000 (backups PR 1) left it. The pg_cron and
-- pg_net extensions stay installed (other Supabase features may use them).
-- The Vault key, if Daniel stored one, stays until he deletes it in
-- Supabase's Vault page.
--
-- Run in the SQL editor as postgres. Database test 41 runs it.
-- =============================================================================
begin;

do $$
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.unschedule(jobname) from cron.job
     where jobname in ('tcp-backup-start-0200', 'tcp-backup-start-1300',
                       'tcp-backup-check-a', 'tcp-backup-check-b');
  end if;
end;
$$;

-- website_status as in 20261130120000 (it no longer reads the start log).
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

drop function tcp_private.backup_start_problem(bigint, timestamptz);
drop function tcp_private.check_backup_starts(timestamptz);
drop function tcp_private.github_answer(bigint);
drop function tcp_private.ask_github_for_runs(timestamptz);
drop function tcp_private.start_backup_run(text);
drop function tcp_private.github_headers(text);
drop function tcp_private.backup_dispatch_token();
drop table tcp_private.backup_start_log;

commit;
