-- =============================================================================
-- Backups pull request 1: FULL REMOVAL, prepared in advance
--
-- What this file is
--   NOT a migration (nothing runs it automatically). It undoes
--   20261130120000_backups_pr1.sql and puts back exactly what was there
--   before: record_backup_event and website_status as catalogue pull request
--   1 made them, backup_events without the off-site kind and the job's
--   columns, and no tcp_backup role.
--
-- What is lost
--   The backup job's records and the owner's off-site records. They are
--   records only; no invoice, payment or price depends on them.
--
-- When it may be used
--   Any time. Run it in the SQL editor as postgres. If tcp_backup still has a
--   password and the scheduled job is set up, switch the job off first.
--
-- How it is checked
--   Database test 35 applies the migration, runs this file, and compares the
--   whole structure (tables, functions, rights) with a database that never
--   had the migration.
-- =============================================================================
set client_min_messages = warning;
begin;

-- The job's functions
drop function public.record_backup_run(text, boolean, text, text, jsonb);
drop function tcp_private.backup_figures();
revoke execute on function tcp_private.release_fingerprint(integer, jsonb) from tcp_backup;

-- backup_events as it was (the job's records and off-site records go)
set local session_replication_role = replica;   -- past the append-only guard
delete from public.backup_events where run_id is not null or kind = 'off_site';
set local session_replication_role = origin;
drop index public.backup_events_one_per_run;
alter table public.backup_events drop constraint backup_events_job_fields;
alter table public.backup_events drop column run_id, drop column manifest_sha256, drop column details;
alter table public.backup_events drop constraint backup_events_kind_check;
alter table public.backup_events add constraint backup_events_kind_check
  check (kind in ('created', 'verified', 'restore_tested'));

-- The two functions as catalogue pull request 1 made them (copied unchanged)
create or replace function public.record_backup_event(
  p_kind        text,
  p_passed      boolean,
  p_happened_at timestamptz,
  p_evidence    text,
  p_request_id  uuid default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  fp    text;
  prior public.backup_events;
begin
  perform tcp_private.require_role('owner');
  if p_request_id is null then
    raise exception 'A request id is needed';
  end if;
  if p_kind is null or p_kind not in ('created', 'verified', 'restore_tested') then
    raise exception 'Say whether a backup was created, verified or restore-tested';
  end if;
  if p_passed is null then
    raise exception 'Say whether it passed';
  end if;
  if p_happened_at is null or p_happened_at > now() + interval '5 minutes' then
    raise exception 'Give when it happened (not in the future)';
  end if;
  if p_evidence is null or length(trim(p_evidence)) = 0 then
    raise exception 'Describe the evidence: where the copy is, what was checked';
  end if;
  if char_length(trim(p_evidence)) > 2000 then
    raise exception 'The evidence can be at most 2000 characters';
  end if;
  perform tcp_private.request_lock(p_request_id);
  fp := encode(sha256(convert_to(jsonb_build_object('kind', p_kind, 'passed', p_passed,
          'at', p_happened_at, 'evidence', trim(p_evidence))::text, 'UTF8')), 'hex');
  select * into prior from public.backup_events where request_id = p_request_id;
  if found then
    if prior.request_fingerprint <> fp then
      raise exception 'This request id was already used for a different record';
    end if;
    return public.website_status();
  end if;
  insert into public.backup_events (kind, passed, happened_at, evidence, recorded_by, request_id, request_fingerprint)
  values (p_kind, p_passed, p_happened_at, trim(p_evidence), auth.uid(), p_request_id, fp);
  return public.website_status();
end;
$$;

-- Everything the Website tab and Home need, in one call.
create or replace function public.website_status()
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  live   record;
  q      record;
  backup jsonb;
  warns  jsonb := '[]';
  k      text;
  last   public.backup_events;
begin
  perform tcp_private.require_role('owner', 'sales', 'finance');
  select r.release_no, r.note, r.fingerprint, l.since, l.how into live
    from public.site_live l join public.catalogue_releases r on r.id = l.release_id;
  select r.release_no, r.note, q2.requested_at, q2.status into q
    from public.site_publish_requests q2 join public.catalogue_releases r on r.id = q2.release_id
   where q2.status in ('queued', 'building', 'unresolved')
   order by case q2.status when 'queued' then 1 else 0 end, r.release_no limit 1;
  backup := '{}';
  foreach k in array array['created', 'verified', 'restore_tested'] loop
    select * into last from public.backup_events where kind = k order by happened_at desc, id desc limit 1;
    backup := backup || jsonb_build_object(k, case when last.id is null then null else jsonb_build_object(
      'passed', last.passed, 'happened_at', last.happened_at, 'evidence', last.evidence) end);
    if last.id is null then
      warns := warns || to_jsonb(case k when 'created' then 'No backup has been recorded yet'
                                        when 'verified' then 'No backup has been verified yet'
                                        else 'No restore test has been recorded yet' end);
    elsif not last.passed then
      warns := warns || to_jsonb(case k when 'created' then 'The last backup failed'
                                        when 'verified' then 'The last backup check failed'
                                        else 'The last restore test failed' end);
    elsif k in ('created', 'verified') and last.happened_at < now() - interval '8 days' then
      warns := warns || to_jsonb(case k when 'created' then 'No backup in the last 8 days'
                                        else 'No backup verified in the last 8 days' end);
    elsif k = 'restore_tested' and last.happened_at < now() - interval '90 days' then
      warns := warns || to_jsonb('No restore test in the last 90 days'::text);
    end if;
    last := null;
  end loop;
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

-- The two trigger functions' rights as they were (see the migration's tidy-up)
grant execute on function tcp_private.invoices_notes_length() to public;
grant execute on function tcp_private.guard_invoice_notes() to public;

commit;

-- The role last, outside the transaction: it can only go once nothing in any
-- database still refers to it.
revoke pg_read_all_data from tcp_backup;
drop role tcp_backup;
