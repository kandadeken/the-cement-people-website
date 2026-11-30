-- =============================================================================
-- The Cement People: Backups, pull request 1
--
-- What this file is
--   It follows "TCP Backup Routine (v1.4)", whose design ChatGPT approved on
--   30 November 2026 for a first pull request against tcp-test. It prepares
--   the database for the automatic backup job; it does not make a backup,
--   and it creates no password or other credential.
--
-- What it adds
--   1. tcp_backup: a database role that can read everything (including the
--      tables protected by row-level security) and write nothing. It has NO
--      password: nobody can sign in as it until Daniel sets one himself.
--      The same statements are in supabase/roles.sql, which a restore runs
--      first; test 33 keeps the two identical.
--   2. backup_events gains a fourth kind, "off_site" (the weekly Google
--      Drive copy), and three columns for the job's own records: run id,
--      manifest fingerprint and details.
--   3. record_backup_run: the ONE way tcp_backup can write anything. It
--      records only "created" or "verified", stamps the time itself, and
--      refuses a verified record without a matching created record and
--      every file listed with its size and fingerprint.
--   4. record_backup_event (the owner's form in the Back Office) now records
--      only what a person does: the weekly off-site copy and the quarterly
--      restore drill. Copies and their checks are recorded by the job, so
--      nobody can type "verified" by hand any more.
--   5. website_status: warnings for a nightly-and-midday routine and for the
--      Free plan's limits (design sections 3 and 5).
--   6. tcp_private.backup_figures(): the check figures. The job runs the same
--      function on tcp-test (inside its frozen snapshot) and on the restored
--      copy, so both sides are counted in exactly the same way.
--
-- Nothing about invoices, payments, receipts, credit notes, notes or the
-- catalogue changes. Merging this into main deploys it to tcp-test only.
-- =============================================================================


-- -----------------------------------------------------------------------------
-- 1. The backup-only role
--    Two separate permissions, both on purpose (design section 4):
--      - pg_read_all_data: may read every table and use every schema, but
--        this alone does NOT get past row-level security;
--      - bypassrls: gets past row-level security, which pg_dump needs, or it
--        stops at TCP's protected tables.
--    No write rights of any kind. default_transaction_read_only is only a
--    seatbelt (any role can start a read-write transaction); what really
--    stops writing is that the role has no right to insert, change, delete
--    or create anything. Created WITHOUT a password.
--    Only the attributes Supabase lets its "postgres" account change are
--    named in the "alter role" line (superuser, replication and createdb
--    stay at their default "no" from "create role").
-- -----------------------------------------------------------------------------
-- @@TCP-ROLES-BEGIN (identical in supabase/roles.sql; test 33 checks)
do $roles$
begin
  if not exists (select 1 from pg_roles where rolname = 'tcp_backup') then
    create role tcp_backup with login inherit bypassrls nocreaterole nocreatedb noreplication connection limit 4;
  end if;
end;
$roles$;
alter role tcp_backup with login inherit bypassrls nocreaterole connection limit 4;
grant pg_read_all_data to tcp_backup;
alter role tcp_backup set default_transaction_read_only = on;
alter role tcp_backup set idle_in_transaction_session_timeout = '30min';
comment on role tcp_backup is 'TCP backup job: reads everything, writes nothing except through public.record_backup_run. Password set by Daniel only.';
-- @@TCP-ROLES-END


-- -----------------------------------------------------------------------------
-- 2. Backup records: the off-site kind and the job's own fields
-- -----------------------------------------------------------------------------
alter table public.backup_events drop constraint backup_events_kind_check;
alter table public.backup_events add constraint backup_events_kind_check
  check (kind in ('created', 'verified', 'restore_tested', 'off_site'));

alter table public.backup_events
  add column run_id          text,
  add column manifest_sha256 text,
  add column details         jsonb;

-- A job record has all three fields; a record typed by the owner has none.
alter table public.backup_events add constraint backup_events_job_fields check (
  (run_id is null and manifest_sha256 is null and details is null)
  or (run_id ~ '^[A-Za-z0-9._-]{1,100}$'
      and manifest_sha256 ~ '^[0-9a-f]{64}$'
      and jsonb_typeof(details) = 'object'));

-- One record of each kind per job run.
create unique index backup_events_one_per_run on public.backup_events (kind, run_id)
  where run_id is not null;

comment on column public.backup_events.run_id is
  'The backup job run that made this record (GitHub run id, attempt and slot). Empty for records typed by the owner.';
comment on column public.backup_events.manifest_sha256 is
  'sha256 of the copy''s manifest.json, which lists every file with its size and fingerprint.';
comment on column public.backup_events.details is
  'What the job measured: files, sizes, checks, database size, stored copies. Counts and fingerprints only, no customer data.';


-- -----------------------------------------------------------------------------
-- 3. The check figures (design section 3, "The check figures")
--    Runs with the rights of whoever calls it (security invoker):
--      - the job calls it as tcp_backup, inside its frozen snapshot;
--      - the restore check calls it on the restored copy.
--    Only counts, sums and fingerprints: no names, phones or emails leave
--    the database in it (emails are only inside a fingerprint).
--    "Status" (overdue and so on) is left out on purpose: it depends on
--    today's date, so it could differ between the copy and the check.
-- -----------------------------------------------------------------------------
create function tcp_private.backup_figures()
returns jsonb
language plpgsql
stable
security invoker
set search_path = ''
as $$
declare
  t        record;
  n        bigint;
  rows     jsonb := '{}';
  figures  jsonb;
  ids      jsonb;
begin
  -- Rows in every TCP table (public and tcp_private), by name.
  for t in
    select ns.nspname, c.relname
      from pg_catalog.pg_class c
      join pg_catalog.pg_namespace ns on ns.oid = c.relnamespace
     where ns.nspname in ('public', 'tcp_private') and c.relkind in ('r', 'p')
     order by ns.nspname, c.relname
  loop
    execute format('select count(*) from %I.%I', t.nspname, t.relname) into n;
    rows := rows || jsonb_build_object(t.nspname || '.' || t.relname, n);
  end loop;

  select jsonb_build_object(
    'table_rows', rows,
    'invoices', (
      select jsonb_build_object(
        'count', count(*),
        'total', coalesce(sum(s.total), 0),
        'balance', coalesce(sum(s.balance), 0),
        'fingerprint', encode(sha256(convert_to(coalesce(string_agg(
            concat_ws('|', s.id, s.invoice_no, s.state, s.total, s.credited, s.paid, s.balance),
            E'\n' order by s.id), ''), 'UTF8')), 'hex'))
        from public.invoice_summary s),
    'payments', (
      select jsonb_build_object(
        'count', count(*),
        'sum', coalesce(sum(p.amount), 0),
        'fingerprint', encode(sha256(convert_to(coalesce(string_agg(
            concat_ws('|', p.id, p.receipt_no, p.invoice_id, p.kind, p.amount),
            E'\n' order by p.id), ''), 'UTF8')), 'hex'))
        from public.payments p),
    'credit_notes', (
      select jsonb_build_object('count', count(*), 'sum', coalesce(sum(cn.amount), 0))
        from public.credit_notes cn),
    'releases', (
      select jsonb_build_object(
        'latest_no', max(r.release_no),
        'latest_fingerprint', (select r2.fingerprint from public.catalogue_releases r2
                                order by r2.release_no desc limit 1),
        'all_fingerprints_recompute', coalesce(bool_and(
            r.fingerprint = tcp_private.release_fingerprint(r.release_no, r.catalogue)), true))
        from public.catalogue_releases r),
    'logins', jsonb_build_object(
      'users', (select count(*) from auth.users),
      'users_fingerprint', (select encode(sha256(convert_to(coalesce(string_agg(
            concat_ws('|', u.id, lower(u.email)), E'\n' order by u.id), ''), 'UTF8')), 'hex')
          from auth.users u),
      'staff', (select count(*) from public.staff),
      'staff_fingerprint', (select encode(sha256(convert_to(coalesce(string_agg(
            concat_ws('|', s.user_id, s.role, s.active), E'\n' order by s.user_id), ''), 'UTF8')), 'hex')
          from public.staff s),
      'staff_without_login', (select count(*) from public.staff s
                               where not exists (select 1 from auth.users u where u.id = s.user_id)))
  ) into figures;

  -- Email identities: present on Supabase (and in the local test stand-in).
  if to_regclass('auth.identities') is not null then
    execute $q$
      select jsonb_build_object(
        'identities', (select count(*) from auth.identities),
        'identities_fingerprint', (select encode(sha256(convert_to(coalesce(string_agg(
              concat_ws('|', i.id, i.user_id, i.provider, i.provider_id), E'\n' order by i.id), ''), 'UTF8')), 'hex')
            from auth.identities i),
        'active_staff_without_email_identity', (select count(*) from public.staff s
             where s.active and not exists (select 1 from auth.identities i
                                             where i.user_id = s.user_id and i.provider = 'email')))
    $q$ into ids;
    figures := jsonb_set(figures, '{logins}', (figures -> 'logins') || ids);
  end if;
  return figures;
end;
$$;


-- -----------------------------------------------------------------------------
-- 4. record_backup_run: the backup job's one way to write (design section 4)
--    - runs with its owner's rights (security definer) and a fixed, empty
--      search path, so every name below is written out in full and nothing
--      the caller sets can change what it refers to;
--    - only tcp_backup may run it (permissions, section 7 below);
--    - records only "created" or "verified", and stamps the time itself;
--    - a passed record must list schema.sql, data.sql and logins.sql, each
--      with its size and sha256 fingerprint;
--    - "verified" needs a passed "created" record from the same run with the
--      same manifest and the same files, and a list of checks, all passed;
--    - a failed record must say what went wrong;
--    - the same run sending the same record twice is harmless; sending a
--      different one is refused.
-- -----------------------------------------------------------------------------
create function public.record_backup_run(
  p_kind            text,
  p_passed          boolean,
  p_run_id          text,
  p_manifest_sha256 text,
  p_details         jsonb
)
returns bigint
language plpgsql
security definer
set search_path = ''
as $$
declare
  files   jsonb;
  f       text;
  made    public.backup_events;
  prior   public.backup_events;
  rid     uuid;
  fp      text;
  ev      text;
  new_id  bigint;
  total   numeric := 0;
begin
  if p_kind is null or p_kind not in ('created', 'verified') then
    raise exception 'The backup job records only "created" or "verified"';
  end if;
  if p_passed is null then
    raise exception 'Say whether it passed';
  end if;
  if p_run_id is null or p_run_id !~ '^[A-Za-z0-9._-]{1,100}$' then
    raise exception 'A run id is needed (letters, digits, dot, dash, underscore; at most 100)';
  end if;
  if p_manifest_sha256 is null or p_manifest_sha256 !~ '^[0-9a-f]{64}$' then
    raise exception 'The manifest fingerprint must be a sha256 (64 lower-case hex characters)';
  end if;
  if p_details is null or jsonb_typeof(p_details) <> 'object' then
    raise exception 'Details must be a JSON object';
  end if;
  if char_length(p_details::text) > 20000 then
    raise exception 'Details can be at most 20000 characters';
  end if;

  if p_passed then
    files := p_details -> 'files';
    foreach f in array array['schema.sql', 'data.sql', 'logins.sql'] loop
      if jsonb_typeof(files -> f) is distinct from 'object'
         or jsonb_typeof(files -> f -> 'bytes') is distinct from 'number'
         or (files -> f ->> 'bytes')::numeric <= 0
         or coalesce(files -> f ->> 'sha256', '') !~ '^[0-9a-f]{64}$' then
        raise exception 'A passed "%" record must list % with its size and sha256 fingerprint', p_kind, f;
      end if;
      total := total + (files -> f ->> 'bytes')::numeric;
    end loop;
    if p_kind = 'verified' then
      select * into made from public.backup_events
       where kind = 'created' and passed and run_id = p_run_id and manifest_sha256 = p_manifest_sha256;
      if not found then
        raise exception 'A copy can only be verified after the same run recorded it as created, with the same manifest';
      end if;
      if (made.details -> 'files') is distinct from files then
        raise exception 'The verified files are not the files that were recorded as created';
      end if;
      if jsonb_typeof(p_details -> 'checks') is distinct from 'object'
         or p_details -> 'checks' = '{}'::jsonb
         or exists (select 1 from jsonb_each(p_details -> 'checks') c where c.value <> 'true'::jsonb) then
        raise exception 'A passed check must list its checks, every one passed';
      end if;
    end if;
  elsif coalesce(trim(p_details ->> 'error'), '') = '' then
    raise exception 'A failed run must say what went wrong (details.error)';
  end if;

  -- One record per kind per run; a repeat of the same record is harmless.
  rid := md5('backup-run:' || p_kind || ':' || p_run_id)::uuid;
  perform tcp_private.request_lock(rid);
  fp := encode(sha256(convert_to(jsonb_build_object('kind', p_kind, 'passed', p_passed,
          'manifest', p_manifest_sha256, 'details', p_details)::text, 'UTF8')), 'hex');
  select * into prior from public.backup_events where request_id = rid;
  if found then
    if prior.request_fingerprint <> fp then
      raise exception 'This run already recorded a different "%" result', p_kind;
    end if;
    return prior.id;
  end if;

  ev := case
          when not p_passed then
            format('Backup job run %s: %s failed. %s', p_run_id,
                   case p_kind when 'created' then 'making the copy' else 'checking the copy' end,
                   trim(p_details ->> 'error'))
          when p_kind = 'created' then
            format('Backup job run %s: copy made, 3 files, %s bytes, manifest %s', p_run_id, total,
                   left(p_manifest_sha256, 12))
          else
            format('Backup job run %s: copy restored into a local Supabase and checked, %s checks passed, manifest %s',
                   p_run_id, (select count(*) from jsonb_object_keys(p_details -> 'checks')),
                   left(p_manifest_sha256, 12))
        end;
  insert into public.backup_events (kind, passed, happened_at, evidence, recorded_by, request_id,
                                    request_fingerprint, run_id, manifest_sha256, details)
  values (p_kind, p_passed, now(), left(ev, 2000), null, rid, fp, p_run_id, p_manifest_sha256, p_details)
  returning id into new_id;
  return new_id;
end;
$$;


-- -----------------------------------------------------------------------------
-- 5. The owner's records: only what a person does
--    Same as before (catalogue pull request 1), except the kinds: the weekly
--    off-site copy and the quarterly restore drill. "created" and "verified"
--    now come only from the job, through record_backup_run.
-- -----------------------------------------------------------------------------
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
  if p_kind is null or p_kind not in ('off_site', 'restore_tested') then
    raise exception 'Record an off-site copy or a restore test here (copies and their checks are recorded by the backup job)';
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


-- -----------------------------------------------------------------------------
-- 6. website_status: backup warnings for copies made twice a day, and the
--    Free plan's limits (design section 3, step 5, and section 5)
--    Unchanged apart from the backup part:
--      - no backup copy, or no verified copy, in the last day;
--      - no off-site copy in the last 8 days; no restore drill in 95 days;
--      - any failure, at once;
--      - from the latest verified copy: database over 350 MB (Free allows
--        500 MB), stored copies over 350 MB (GitHub Free allows 500 MB);
--      - copies downloaded in the last 30 days over 2 GB (Free allows 5 GB
--        of bandwidth a month).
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


-- -----------------------------------------------------------------------------
-- 7. Permissions
--    - record_backup_run: tcp_backup only. Not the public, not the website's
--      roles (anon, authenticated), not service_role.
--    - backup_figures and release_fingerprint (which it uses): tcp_backup,
--      so the job can count inside its snapshot. Both only read.
--    - Everything else stays as it was: tcp_backup can run no other TCP
--      function (test 32 checks every one).
-- -----------------------------------------------------------------------------
revoke all on function public.record_backup_run(text, boolean, text, text, jsonb)
  from public, anon, authenticated, service_role;
grant execute on function public.record_backup_run(text, boolean, text, text, jsonb) to tcp_backup;

revoke all on function tcp_private.backup_figures() from public, anon, authenticated, service_role;
grant execute on function tcp_private.backup_figures() to tcp_backup;
grant execute on function tcp_private.release_fingerprint(integer, jsonb) to tcp_backup;

-- record_backup_event and website_status keep their grants (replaced in place).

-- Tidy-up found by test 32: two trigger functions from the notes migration
-- (20261125120000) were never revoked from the public. A trigger function
-- can't be called directly, so nothing could be done with them, but they
-- are revoked now so that "who may run what" is exact.
revoke all on function tcp_private.invoices_notes_length() from public, anon, authenticated;
revoke all on function tcp_private.guard_invoice_notes() from public, anon, authenticated;
