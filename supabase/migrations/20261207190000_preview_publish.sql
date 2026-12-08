-- =============================================================================
-- Catalogue publishing, preview test (catalogue pull request 2, part 1)
--
-- Design: "TCP Catalogue Test Publish - Proposal", agreed with ChatGPT and
-- Daniel on 7 December 2026, on top of "TCP Catalogue and Publishing Design
-- (v1.3)". This migration lets a release published in the Back Office reach
-- the PREVIEW site (https://kandadeken.github.io, noindex) and nowhere else.
-- thecementpeople.com, and the first live price release, are separate
-- decisions for later.
--
-- How a release travels (the proposal's six steps):
--   1. Publish (exists): release N is frozen with its fingerprint; its
--      request waits, "queued".
--   2. Start: every 2 minutes Supabase's scheduler takes the queued request,
--      marks it "building" and asks GitHub to run the preview repository's
--      publish-preview.yml workflow for release N. The release itself goes
--      with the request: the exact text whose sha256 is its fingerprint, so
--      the workflow checks it is complete and unchanged before using it.
--      Nothing new is exposed to the public: no public reader is added.
--      The key: a GitHub fine-grained token that can only start workflows in
--      kandadeken/kandadeken.github.io, stored by Daniel in the Vault as
--      tcp_preview_dispatch_token. Never in this repository, never logged,
--      never seen by Claude.
--   3-5. The workflow (in the preview repository) writes the site's price
--      list from the release, builds and checks it, and only if every check
--      passes publishes it with a release.json naming N and its fingerprint.
--   6. Confirm: the scheduler reads release.json from the preview site. Only
--      when it shows release N's fingerprint does the confirmation step run,
--      in one transaction: live values in products and categories,
--      price_changes, site_live, the drafts it included, and the request
--      "live".
--
-- Safety (the proposal's "Safety" section and ChatGPT's reviews):
--   - The settings can only name the preview site and repository (checks on
--     the table): this migration can never publish to thecementpeople.com.
--   - One release in flight at a time (existing unique index): while a
--     request is "building" or "unresolved", nothing else is started. That
--     is also the pause after a timeout.
--   - A build that fails while the site still shows the previous release:
--     "failed", nothing live changes.
--   - Not confirmed within 30 minutes: the request stays "unresolved" (never
--     "failed" on a guess) and is flagged; further deploys stay paused until
--     the site is seen showing release N (then it is confirmed), or the owner
--     restores the previous release and the site is seen showing it again
--     (then "failed").
--   - An unclear answer from GitHub to a start (a gateway error, a timeout,
--     no answer) is not a refusal: the request goes "unresolved" and stays
--     paused until the run or the site is checked. Only a clear refusal
--     (4xx) fails it.
--   - "The site still shows the previous release" only counts when that
--     site read was asked AFTER the run in question finished (and every
--     read carries a fresh query, so it is not a cached copy).
--   - A restore is decided by its own run: while it is pending nothing is
--     confirmed or failed; once it has finished, a site read asked after it
--     finished decides.
--   - Live values change only inside the confirmation step (the existing
--     guard on products, categories and site_live).
--
-- Test switches (owner, for the test publish): set_publish_test() makes the
-- next build stop at its checks (run B), or holds the site checks for some
-- minutes so a successful publish goes unconfirmed (run C).
--
-- Databases without pg_cron or pg_net (the database tests) get everything
-- but the schedule; the tests drive the steps directly.
--
-- Removal: supabase/rollback/20261207190000_preview_publish_remove.sql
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
-- 1. Settings: one row, the preview only
-- -----------------------------------------------------------------------------
create table tcp_private.site_publish_settings (
  id                     integer primary key default 1 check (id = 1),
  -- Only the preview, enforced here: publishing to thecementpeople.com needs
  -- a new migration, approved separately.
  target                 text not null default 'preview' check (target = 'preview'),
  repo                   text not null default 'kandadeken/kandadeken.github.io'
                         check (repo = 'kandadeken/kandadeken.github.io'),
  workflow               text not null default 'publish-preview.yml'
                         check (workflow = 'publish-preview.yml'),
  site_url               text not null default 'https://kandadeken.github.io'
                         check (site_url = 'https://kandadeken.github.io'),
  confirm_within         interval not null default interval '30 minutes'
                         check (confirm_within between interval '5 minutes' and interval '6 hours'),
  -- Test switches (owner, set_publish_test): the next build stops at its
  -- checks; site checks held until a time (an unconfirmed publish).
  next_test_failure      text check (next_test_failure in ('checks')),
  hold_site_checks_until timestamptz,
  updated_at             timestamptz not null default now()
);
insert into tcp_private.site_publish_settings default values;
create trigger site_publish_settings_no_truncate before truncate on tcp_private.site_publish_settings
  for each statement execute function tcp_private.guard_append_only();
create trigger audit_site_publish_settings after insert or update or delete on tcp_private.site_publish_settings
  for each row execute function tcp_private.write_audit();
comment on table tcp_private.site_publish_settings is
  'Where releases are published: the preview site only (checks on the columns). Test switches for the test publish.';


-- -----------------------------------------------------------------------------
-- 2. What each request records as it travels
-- -----------------------------------------------------------------------------
alter table public.site_publish_requests
  add column request_ref                 text unique,       -- "tcp-test-publish-<id>", in the run's name
  add column test_failure                text,              -- the test switch this build carried
  add column dispatch_request_id         bigint,            -- pg_net's id for the start
  add column dispatch_result             text,              -- accepted | rejected | uncertain | no_net
  add column github_run_done_at          timestamptz,       -- when GitHub says the run finished
  add column runs_request_id             bigint,            -- pg_net: the latest "which runs exist?"
  add column site_request_id             bigint,            -- pg_net: the latest read of release.json
  add column site_request_sent_at        timestamptz,       -- when that read was asked
  add column served_fingerprint          text,              -- what release.json showed last
  add column served_asked_at             timestamptz,       -- when the read that showed it was asked
  add column served_checked_at           timestamptz,       -- when that answer was taken in
  add column flagged_at                  timestamptz,       -- not confirmed in time: paused, flagged
  add column restore_attempts            integer not null default 0,
  add column restore_ref                 text,              -- "<request_ref>-restore-<n>", in the restore run's name
  add column restore_requested_at        timestamptz,       -- owner asked to put the previous release back
  add column restore_dispatch_request_id bigint,
  add column restore_dispatch_result     text,              -- accepted | rejected | uncertain | no_net
  add column restore_run_id              bigint,
  add column restore_run_url             text,
  add column restore_result              text,              -- the restore run's state or conclusion
  add column restore_done_at             timestamptz,       -- when GitHub says the restore run finished
  add column check_note                  text check (check_note is null or char_length(check_note) <= 300);


-- -----------------------------------------------------------------------------
-- 3. Talking to GitHub (the backups' helpers are reused for headers and
--    answers: tcp_private.github_headers, tcp_private.github_answer)
-- -----------------------------------------------------------------------------
create function tcp_private.preview_dispatch_token()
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
              where name = ''tcp_preview_dispatch_token'' limit 1' into token;
  exception when undefined_table or invalid_schema_name then
    return null;
  end;
  return nullif(btrim(token), '');
end;
$$;

-- Ask GitHub to run the preview workflow for one release. The release goes
-- as the exact text whose sha256 is its fingerprint. Returns pg_net's id, or
-- null without a key or pg_net (the caller records which).
create function tcp_private.dispatch_preview(
  p_release public.catalogue_releases,
  p_ref     text,
  p_mode    text,
  p_fail_at text
)
returns bigint
language plpgsql
security definer
set search_path = ''
as $$
declare
  s     tcp_private.site_publish_settings;
  token text := tcp_private.preview_dispatch_token();
  req   bigint;
begin
  if token is null then
    return null;
  end if;
  select * into s from tcp_private.site_publish_settings where id = 1;
  execute 'select net.http_post(url := $1, body := $2, headers := $3, timeout_milliseconds := 10000)'
    into req
    using 'https://api.github.com/repos/' || s.repo || '/actions/workflows/' || s.workflow || '/dispatches',
          jsonb_build_object('ref', 'main', 'inputs', jsonb_build_object(
            'release_no', p_release.release_no::text,
            'fingerprint', p_release.fingerprint,
            'release_text', jsonb_build_object('release', p_release.release_no, 'catalogue', p_release.catalogue)::text,
            'request_ref', p_ref,
            'mode', p_mode,
            'fail_at', coalesce(p_fail_at, 'none'))),
          tcp_private.github_headers(token);
  return req;
exception when undefined_function or invalid_schema_name then
  return null;
end;
$$;


-- What GitHub's answer to a start means. 204: started. A 4xx (except 408,
-- a timeout) is a clear refusal: nothing runs. Anything else (5xx, a
-- timeout, a broken connection, no status) is unclear: GitHub may or may not
-- have started the run, so it is never treated as a refusal.
create function tcp_private.dispatch_verdict(p_status integer)
returns text
language sql
immutable
set search_path = ''
as $$
  select case when p_status = 204 then 'accepted'
              when p_status between 400 and 499 and p_status <> 408 then 'rejected'
              else 'uncertain' end;
$$;


-- -----------------------------------------------------------------------------
-- 4. Starting: the queued request becomes "building"
-- -----------------------------------------------------------------------------
-- The step that moves the request (no network). Returns the request, or
-- null when nothing can start: none queued, or one already in flight
-- (including one paused after a timeout).
create function tcp_private.begin_site_publish()
returns public.site_publish_requests
language plpgsql
security definer
set search_path = ''
as $$
declare
  r public.site_publish_requests;
  s tcp_private.site_publish_settings;
begin
  -- One start at a time.
  perform pg_advisory_xact_lock(hashtextextended('tcp-site-publish', 0));
  if exists (select 1 from public.site_publish_requests where status in ('building', 'unresolved')) then
    return null;
  end if;
  select * into r from public.site_publish_requests where status = 'queued' for update;
  if not found then
    return null;
  end if;
  select * into s from tcp_private.site_publish_settings where id = 1 for update;
  update public.site_publish_requests
     set status = 'building', started_at = now(), request_ref = 'tcp-test-publish-' || id,
         test_failure = s.next_test_failure,
         check_note = 'Building on the preview site'
   where id = r.id
  returning * into r;
  -- A test switch is used once.
  if s.next_test_failure is not null then
    update tcp_private.site_publish_settings set next_test_failure = null, updated_at = now() where id = 1;
  end if;
  return r;
end;
$$;

-- Begin, then ask GitHub. Called by the scheduler.
create function tcp_private.start_site_publish()
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  r   public.site_publish_requests;
  rel public.catalogue_releases;
  req bigint;
begin
  -- Without the key nothing moves: the release stays queued.
  if tcp_private.preview_dispatch_token() is null then
    return 'no_token';
  end if;
  r := tcp_private.begin_site_publish();
  if r.id is null then
    return 'nothing';
  end if;
  select * into rel from public.catalogue_releases where id = r.release_id;
  req := tcp_private.dispatch_preview(rel, r.request_ref, 'publish', r.test_failure);
  update public.site_publish_requests
     set dispatch_request_id = req,
         dispatch_result = case when req is null then 'no_net' end
   where id = r.id;
  return 'sent';
end;
$$;


-- -----------------------------------------------------------------------------
-- 5. Confirming: one transaction, only once the site shows the release
-- -----------------------------------------------------------------------------
create function tcp_private.confirm_site_publish(p_request_id bigint)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  r    public.site_publish_requests;
  rel  public.catalogue_releases;
  s    tcp_private.site_publish_settings;
  item jsonb;
  prod public.products;
  newp numeric;
begin
  select * into r from public.site_publish_requests where id = p_request_id for update;
  select * into rel from public.catalogue_releases where id = r.release_id;
  select * into s from tcp_private.site_publish_settings where id = 1;
  perform tcp_private.catalogue_lock(true);
  perform set_config('tcp.catalogue_confirm', 'on', true);

  -- Categories first (products refer to them by name).
  update public.categories c
     set note = nullif(x ->> 'note', ''), sort_order = (x ->> 'sort_order')::integer,
         listed = (x ->> 'listed')::boolean
    from jsonb_array_elements(rel.catalogue -> 'categories') x
   where c.name = x ->> 'name';

  for item in select * from jsonb_array_elements(rel.catalogue -> 'products') loop
    select * into prod from public.products where site_id = item ->> 'site_id' for update;
    if not found then
      continue;   -- adding products is not in this step (proposal: not in scope)
    end if;
    newp := round((item ->> 'price')::numeric, 2);
    if newp <> prod.current_price then
      insert into public.price_changes (product_id, release_id, old_price, new_price, from_edit_id, published_by, live_at)
      values (prod.id, rel.id, prod.current_price, newp,
              (select (e ->> 'edit_id')::bigint from jsonb_array_elements(rel.included_edits) e
                where e ->> 'target' = 'product' and (e ->> 'id')::bigint = prod.id and e ->> 'field' = 'price' limit 1),
              rel.published_by, now());
    end if;
    update public.products
       set name = item ->> 'name', category = item ->> 'category', unit = item ->> 'unit',
           current_price = newp,
           price_updated_at = case when newp <> prod.current_price then now() else price_updated_at end,
           price_visible = (item ->> 'show_price')::boolean, availability = item ->> 'availability',
           listed = (item ->> 'listed')::boolean, description = item ->> 'description',
           sort_order = (item ->> 'sort_order')::integer, image_alt = item ->> 'image_alt',
           size_label = item ->> 'size'
     where id = prod.id;
  end loop;

  -- The drafts this release included are now live: they go, unless edited
  -- again since (a newer edit stays a draft for the next release).
  delete from public.product_drafts d
   using jsonb_array_elements(rel.included_edits) e
   where e ->> 'target' = 'product' and d.product_id = (e ->> 'id')::bigint
     and d.field = e ->> 'field' and d.edit_id = (e ->> 'edit_id')::bigint;
  delete from public.category_drafts d
   using jsonb_array_elements(rel.included_edits) e
   where e ->> 'target' = 'category' and d.category_id = (e ->> 'id')::bigint
     and d.field = e ->> 'field' and d.edit_id = (e ->> 'edit_id')::bigint;

  update public.site_live
     set release_id = rel.id, since = now(), how = 'Confirmed from ' || s.site_url || '/release.json'
   where id = 1;
  update public.site_publish_requests
     set status = 'live', confirmed_at = now(), finished_at = now(),
         check_note = 'Confirmed: ' || s.site_url || ' shows release ' || rel.release_no
   where id = r.id;
  perform set_config('tcp.catalogue_confirm', '', true);
end;
$$;


-- -----------------------------------------------------------------------------
-- 6. Deciding: what the latest observations mean (no network, so the tests
--    can drive it). p_seen holds what the last check took in, any key may be
--    missing:
--      dispatch, restore_dispatch   accepted | rejected | uncertain
--      run, restore_run             GitHub's state (queued, in_progress) or
--                                   conclusion (success, failure, cancelled,
--                                   timed_out, startup_failure)
--      run_id, run_url, run_done_at             the publish run
--      restore_run_id, restore_run_url, restore_done_at   the restore run
--      served                       the fingerprint release.json showed
--      served_asked_at              when that read was asked
-- -----------------------------------------------------------------------------
create function tcp_private.observe_site_publish(
  p_request_id bigint,
  p_seen       jsonb,
  p_now        timestamptz default now()
)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  r        public.site_publish_requests;
  rel      public.catalogue_releases;
  live_fp  text;
  s        tcp_private.site_publish_settings;
  p_served text := p_seen ->> 'served';
  failed_run boolean;
begin
  select * into r from public.site_publish_requests where id = p_request_id for update;
  if r.status not in ('building', 'unresolved') then
    return r.status;
  end if;
  select * into rel from public.catalogue_releases where id = r.release_id;
  select cr.fingerprint into live_fp
    from public.site_live l join public.catalogue_releases cr on cr.id = l.release_id;
  select * into s from tcp_private.site_publish_settings where id = 1;

  -- Record what was seen (keeping earlier values where nothing new came).
  update public.site_publish_requests
     set dispatch_result = coalesce(p_seen ->> 'dispatch', dispatch_result),
         github_run_id = coalesce((p_seen ->> 'run_id')::bigint, github_run_id),
         github_run_url = coalesce(p_seen ->> 'run_url', github_run_url),
         github_result = coalesce(p_seen ->> 'run', github_result),
         github_run_done_at = coalesce((p_seen ->> 'run_done_at')::timestamptz, github_run_done_at),
         served_fingerprint = coalesce(p_served, served_fingerprint),
         served_asked_at = case when p_served is not null then (p_seen ->> 'served_asked_at')::timestamptz else served_asked_at end,
         served_checked_at = case when p_served is not null then p_now else served_checked_at end,
         restore_dispatch_result = case when restore_requested_at is null then restore_dispatch_result
                                        else coalesce(p_seen ->> 'restore_dispatch', restore_dispatch_result) end,
         restore_run_id = case when restore_requested_at is null then restore_run_id
                               else coalesce((p_seen ->> 'restore_run_id')::bigint, restore_run_id) end,
         restore_run_url = case when restore_requested_at is null then restore_run_url
                                else coalesce(p_seen ->> 'restore_run_url', restore_run_url) end,
         restore_result = case when restore_requested_at is null then restore_result
                               else coalesce(p_seen ->> 'restore_run', restore_result) end,
         restore_done_at = case when restore_requested_at is null then restore_done_at
                                else coalesce((p_seen ->> 'restore_done_at')::timestamptz, restore_done_at) end
   where id = r.id
  returning * into r;
  failed_run := r.github_result in ('failure', 'cancelled', 'timed_out', 'startup_failure');

  -- A restore in progress decides everything: its own run, then a site read
  -- asked after that run finished. Nothing is confirmed or failed before.
  if r.restore_requested_at is not null then
    if r.restore_dispatch_result = 'rejected' then
      update public.site_publish_requests
         set restore_requested_at = null,
             check_note = 'GitHub refused the restore; nothing changed. Publishing is still paused; the owner can try again.'
       where id = r.id;
      return 'unresolved';
    end if;
    if r.restore_done_at is null then
      if r.restore_run_id is null and r.restore_requested_at < p_now - s.confirm_within then
        update public.site_publish_requests
           set restore_requested_at = null,
               check_note = 'The restore did not start within ' || to_char(s.confirm_within, 'FMMI')
                            || ' minutes. Publishing is still paused; the owner can try again.'
         where id = r.id;
      end if;
      return 'unresolved';
    end if;
    if r.served_asked_at is null or r.served_asked_at <= r.restore_done_at then
      update public.site_publish_requests
         set check_note = 'The restore run finished (' || r.restore_result || '); checking what the site shows now'
       where id = r.id;
      return 'unresolved';
    end if;
    if r.served_fingerprint = live_fp then
      update public.site_publish_requests
         set status = 'failed', finished_at = p_now,
             check_note = 'Not confirmed; the previous release was restored and the site shows it again'
       where id = r.id;
      return 'failed';
    end if;
    if r.served_fingerprint = rel.fingerprint and r.restore_result <> 'success' then
      -- The restore did not run, and the site shows release N after it: N is
      -- what customers see, so it is confirmed.
      perform tcp_private.confirm_site_publish(r.id);
      return 'live';
    end if;
    update public.site_publish_requests
       set restore_requested_at = null,
           check_note = 'The restore run ended (' || r.restore_result || ') but the site does not show the previous release. '
                        || 'Publishing is still paused; the owner can try again.'
     where id = r.id;
    return 'unresolved';
  end if;

  -- The site shows release N: confirm (from building or unresolved).
  if p_served = rel.fingerprint then
    perform tcp_private.confirm_site_publish(r.id);
    return 'live';
  end if;

  -- GitHub clearly refused the start: nothing was built.
  if r.status = 'building' and r.dispatch_result = 'rejected' then
    update public.site_publish_requests
       set status = 'failed', finished_at = p_now, check_note = 'GitHub refused to start the build; nothing was published'
     where id = r.id;
    return 'failed';
  end if;

  -- GitHub's answer to the start was unclear: it may have started. Paused
  -- until the run or the site is checked.
  if r.status = 'building' and r.dispatch_result = 'uncertain' then
    update public.site_publish_requests
       set status = 'unresolved',
           check_note = 'GitHub''s answer to the start was unclear; publishing is paused until the build or the site is checked'
     where id = r.id
    returning * into r;
  end if;

  -- The build failed and a site read asked after it finished still shows
  -- the previous release.
  if failed_run and r.served_fingerprint = live_fp
     and r.github_run_done_at is not null and r.served_asked_at > r.github_run_done_at then
    update public.site_publish_requests
       set status = 'failed', finished_at = p_now,
           check_note = 'The build stopped (' || r.github_result || '); the site still shows the previous release'
     where id = r.id;
    return 'failed';
  end if;

  -- Finished (or failed) but the site is not yet seen showing N or, after
  -- the run, the previous release: unresolved, never failed on a guess.
  if r.status = 'building' and (r.github_result = 'success' or failed_run) then
    update public.site_publish_requests
       set status = 'unresolved',
           check_note = case when r.github_result = 'success'
                             then 'Built and published; waiting to see release ' || rel.release_no || ' on the site'
                             else 'The build stopped; checking what the site shows' end
     where id = r.id
    returning * into r;
  end if;

  -- Not confirmed in time: flag it and keep everything paused.
  if r.flagged_at is null and r.started_at < p_now - s.confirm_within then
    update public.site_publish_requests
       set status = 'unresolved', flagged_at = p_now,
           check_note = 'Not confirmed within ' || to_char(s.confirm_within, 'FMMI') || ' minutes: the site may show release '
                        || rel.release_no || ' while live prices are still the previous release''s. Publishing is paused.'
     where id = r.id
    returning * into r;
  end if;
  return r.status;
end;
$$;


-- -----------------------------------------------------------------------------
-- 7. Checking: gather GitHub's and the site's answers, then decide. Every
--    question is asked through pg_net and answered by the next check (two
--    minutes later), so nothing here waits on the network.
-- -----------------------------------------------------------------------------
-- A run's state as the deciding step reads it: the conclusion once it has
-- completed, otherwise its status.
create function tcp_private.run_state(p_run jsonb)
returns text
language sql
immutable
set search_path = ''
as $$
  select case when p_run is null then null
              when p_run ->> 'status' = 'completed' then p_run ->> 'conclusion'
              else p_run ->> 'status' end;
$$;

create function tcp_private.check_site_publish(p_now timestamptz default now())
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  r       public.site_publish_requests;
  s       tcp_private.site_publish_settings;
  token   text := tcp_private.preview_dispatch_token();
  ans     record;
  runs    jsonb;
  run     jsonb;
  restore jsonb;
  seen    jsonb := '{}'::jsonb;
  served  text;
  req     bigint;
begin
  select * into r from public.site_publish_requests where status in ('building', 'unresolved') for update;
  if not found then
    return 'nothing';
  end if;
  select * into s from tcp_private.site_publish_settings where id = 1;

  -- GitHub's answers to the starts (the publish, and any restore).
  if r.dispatch_result is null and r.dispatch_request_id is not null then
    select * into ans from tcp_private.github_answer(r.dispatch_request_id);
    if ans.has_answer then
      seen := seen || jsonb_build_object('dispatch', tcp_private.dispatch_verdict(ans.status_code));
    end if;
  end if;
  if r.restore_requested_at is not null and r.restore_dispatch_result is null and r.restore_dispatch_request_id is not null then
    select * into ans from tcp_private.github_answer(r.restore_dispatch_request_id);
    if ans.has_answer then
      seen := seen || jsonb_build_object('restore_dispatch', tcp_private.dispatch_verdict(ans.status_code));
    end if;
  end if;

  -- The runs, found by their names ("[tcp-test-publish-<id>]" and
  -- "[tcp-test-publish-<id>-restore-<n>]"; the brackets keep them apart).
  if r.runs_request_id is not null then
    select * into ans from tcp_private.github_answer(r.runs_request_id);
    if ans.has_answer and ans.status_code = 200 then
      begin
        runs := ans.content::jsonb -> 'workflow_runs';
      exception when others then
        runs := null;
      end;
      select x into run from jsonb_array_elements(runs) x
       where x ->> 'display_title' like '%[' || r.request_ref || ']%'
       order by (x ->> 'id')::bigint desc limit 1;
      if run is not null then
        seen := seen || jsonb_build_object('run', tcp_private.run_state(run), 'run_id', (run ->> 'id')::bigint,
                  'run_url', run ->> 'html_url',
                  'run_done_at', case when run ->> 'status' = 'completed' then run ->> 'updated_at' end);
      end if;
      if r.restore_ref is not null then
        select x into restore from jsonb_array_elements(runs) x
         where x ->> 'display_title' like '%[' || r.restore_ref || ']%'
         order by (x ->> 'id')::bigint desc limit 1;
        if restore is not null then
          seen := seen || jsonb_build_object('restore_run', tcp_private.run_state(restore),
                    'restore_run_id', (restore ->> 'id')::bigint, 'restore_run_url', restore ->> 'html_url',
                    'restore_done_at', case when restore ->> 'status' = 'completed' then restore ->> 'updated_at' end);
        end if;
      end if;
    end if;
  end if;

  -- What the site shows (unless the test switch holds the checks), with
  -- the time that read was asked.
  if s.hold_site_checks_until is null or s.hold_site_checks_until <= p_now then
    if r.site_request_id is not null then
      select * into ans from tcp_private.github_answer(r.site_request_id);
      if ans.has_answer and ans.status_code = 200 then
        begin
          served := nullif(ans.content::jsonb ->> 'fingerprint', '');
        exception when others then
          served := null;
        end;
        if served is not null then
          seen := seen || jsonb_build_object('served', served, 'served_asked_at', r.site_request_sent_at);
        end if;
      end if;
    end if;
  end if;

  -- Ask again, for the next check. The site read carries a new query each
  -- time, so it is never answered from a cache.
  begin
    if token is not null then
      execute 'select net.http_get(url := $1, headers := $2, timeout_milliseconds := 10000)'
        into req
        using 'https://api.github.com/repos/' || s.repo || '/actions/workflows/' || s.workflow || '/runs?per_page=30',
              tcp_private.github_headers(token);
      update public.site_publish_requests set runs_request_id = req where id = r.id;
    end if;
    execute 'select net.http_get(url := $1, headers := $2, timeout_milliseconds := 10000)'
      into req
      using s.site_url || '/release.json?check=' || r.id || '-' || (extract(epoch from p_now) * 1000)::bigint,
            '{"Cache-Control": "no-cache"}'::jsonb;
    update public.site_publish_requests set site_request_id = req, site_request_sent_at = p_now where id = r.id;
  exception when undefined_function or invalid_schema_name then
    null;   -- no pg_net (database tests)
  end;

  return tcp_private.observe_site_publish(r.id, seen, p_now);
end;
$$;

-- What the scheduler runs every 2 minutes: check the one in flight, then
-- start the next if nothing is in flight.
create function tcp_private.run_site_publish()
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  checked text;
  started text;
begin
  checked := tcp_private.check_site_publish();
  started := tcp_private.start_site_publish();
  return checked || ' / ' || started;
end;
$$;


-- -----------------------------------------------------------------------------
-- 8. What staff can see and the owner can do
-- -----------------------------------------------------------------------------
-- Publishing as the Back Office shows it: the request in flight (if any),
-- the last one finished, where it publishes, and the test switches.
create function public.site_publish_state()
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  s tcp_private.site_publish_settings;
  live_fp text;
begin
  perform tcp_private.require_role('owner', 'sales', 'finance');
  select * into s from tcp_private.site_publish_settings where id = 1;
  select cr.fingerprint into live_fp from public.site_live l join public.catalogue_releases cr on cr.id = l.release_id;
  return jsonb_build_object(
    'target', s.target, 'site_url', s.site_url,
    'connected', tcp_private.preview_dispatch_token() is not null,
    'next_test_failure', s.next_test_failure,
    'hold_site_checks_until', s.hold_site_checks_until,
    'in_flight', (select jsonb_build_object(
        'release_no', cr.release_no, 'status', q.status, 'started_at', q.started_at,
        'run_url', q.github_run_url, 'run_result', q.github_result, 'flagged', q.flagged_at is not null,
        'flagged_at', q.flagged_at, 'restore_requested', q.restore_requested_at is not null,
        'restore_run_url', q.restore_run_url, 'restore_result', q.restore_result,
        'site_shows', case when q.served_fingerprint is null then null
                           when q.served_fingerprint = cr.fingerprint then 'this release'
                           when q.served_fingerprint = live_fp then 'the previous release'
                           else 'another release' end,
        'note', q.check_note)
      from public.site_publish_requests q join public.catalogue_releases cr on cr.id = q.release_id
     where q.status in ('building', 'unresolved')),
    'last', (select jsonb_build_object(
        'release_no', cr.release_no, 'status', q.status, 'finished_at', q.finished_at,
        'run_url', q.github_run_url, 'note', q.check_note)
      from public.site_publish_requests q join public.catalogue_releases cr on cr.id = q.release_id
     where q.status in ('live', 'failed')
     order by q.finished_at desc nulls last, q.id desc limit 1));
end;
$$;

-- The owner's test switches for the test publish: make the next build stop
-- at its checks (run B), and/or hold the site checks for some minutes so a
-- successful publish goes unconfirmed (run C). p_hold_minutes 0 releases it.
create function public.set_publish_test(p_fail_next_build boolean, p_hold_minutes integer default null)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
begin
  perform tcp_private.require_role('owner');
  if p_hold_minutes is not null and (p_hold_minutes < 0 or p_hold_minutes > 360) then
    raise exception 'Hold the checks for 0 to 360 minutes';
  end if;
  update tcp_private.site_publish_settings
     set next_test_failure = case when p_fail_next_build then 'checks' end,
         hold_site_checks_until = case when p_hold_minutes is null then hold_site_checks_until
                                       when p_hold_minutes = 0 then null
                                       else now() + make_interval(mins => p_hold_minutes) end,
         updated_at = now()
   where id = 1;
  return public.site_publish_state();
end;
$$;

-- After a flagged timeout: put the previous release back on the site. The
-- request stays unresolved until the restore run has finished and a site
-- read asked after it shows the previous release; then it becomes "failed"
-- and publishing resumes. Each attempt has its own reference, so an earlier
-- attempt's run is never mistaken for this one.
create function public.restore_published_site()
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  r   public.site_publish_requests;
  rel public.catalogue_releases;
  req bigint;
begin
  perform tcp_private.require_role('owner');
  select * into r from public.site_publish_requests where status = 'unresolved' for update;
  if not found or r.flagged_at is null then
    raise exception 'Nothing to restore: no publish is waiting past its time limit';
  end if;
  if r.restore_requested_at is not null then
    raise exception 'A restore is already under way; wait for it to finish';
  end if;
  if tcp_private.preview_dispatch_token() is null then
    raise exception 'Publishing is not connected (no key in the Vault)';
  end if;
  select cr.* into rel from public.site_live l join public.catalogue_releases cr on cr.id = l.release_id;
  r.restore_attempts := r.restore_attempts + 1;
  r.restore_ref := r.request_ref || '-restore-' || r.restore_attempts;
  req := tcp_private.dispatch_preview(rel, r.restore_ref, 'restore', null);
  update public.site_publish_requests
     set restore_attempts = r.restore_attempts, restore_ref = r.restore_ref,
         restore_requested_at = now(), restore_dispatch_request_id = req,
         restore_dispatch_result = case when req is null then 'no_net' end,
         restore_run_id = null, restore_run_url = null, restore_result = null, restore_done_at = null,
         check_note = 'Restoring release ' || rel.release_no || ' on the site; waiting to see it'
   where id = r.id;
  return public.site_publish_state();
end;
$$;


-- -----------------------------------------------------------------------------
-- 9. The schedule (Supabase only)
-- -----------------------------------------------------------------------------
do $$
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.schedule('tcp-site-publish', '*/2 * * * *', $c$select tcp_private.run_site_publish()$c$);
  end if;
end;
$$;


-- -----------------------------------------------------------------------------
-- 10. Who can reach what
-- -----------------------------------------------------------------------------
revoke all on tcp_private.site_publish_settings from public, anon, authenticated, service_role;
revoke all on function tcp_private.preview_dispatch_token() from public, anon, authenticated, service_role;
revoke all on function tcp_private.dispatch_preview(public.catalogue_releases, text, text, text) from public, anon, authenticated, service_role;
revoke all on function tcp_private.begin_site_publish() from public, anon, authenticated, service_role;
revoke all on function tcp_private.start_site_publish() from public, anon, authenticated, service_role;
revoke all on function tcp_private.confirm_site_publish(bigint) from public, anon, authenticated, service_role;
revoke all on function tcp_private.dispatch_verdict(integer) from public, anon, authenticated, service_role;
revoke all on function tcp_private.run_state(jsonb) from public, anon, authenticated, service_role;
revoke all on function tcp_private.observe_site_publish(bigint, jsonb, timestamptz) from public, anon, authenticated, service_role;
revoke all on function tcp_private.check_site_publish(timestamptz) from public, anon, authenticated, service_role;
revoke all on function tcp_private.run_site_publish() from public, anon, authenticated, service_role;
revoke all on function public.site_publish_state() from public, anon, authenticated, service_role;
revoke all on function public.set_publish_test(boolean, integer) from public, anon, authenticated, service_role;
revoke all on function public.restore_published_site() from public, anon, authenticated, service_role;
grant execute on function public.site_publish_state(), public.set_publish_test(boolean, integer),
  public.restore_published_site() to authenticated;
