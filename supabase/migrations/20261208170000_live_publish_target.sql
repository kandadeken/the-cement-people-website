-- =============================================================================
-- Live price publishing: the second target (thecementpeople.com), built but OFF
-- =============================================================================
-- Plan: "TCP Live Price Publishing - Plan" (8 Dec 2026), agreed with ChatGPT
-- and Daniel: build and test now; switch on only once the Back Office runs on
-- the production database, so the website and new invoices share one set of
-- approved prices from day one.
--
-- What this adds (nothing here turns live publishing on):
--   1. The publishing setting row may name one of exactly two targets:
--        preview  kandadeken/kandadeken.github.io, publish-preview.yml,
--                 https://kandadeken.github.io            (tcp-test, as today)
--        live     kandadeken/the-cement-people-website, publish-live.yml,
--                 https://thecementpeople.com, plus a publisher name
--      Every database starts on the preview. Moving production to "live" is
--      one SQL statement Daniel runs at the switch-on (plan, step 4).
--   2. Each target reads its OWN key from the Vault: tcp_preview_dispatch_token
--      or tcp_live_dispatch_token. tcp-test never holds the live key, so it
--      cannot start a live build even if its row were changed.
--   3. A live build request carries the publisher name; publish-live.yml
--      refuses a request whose name differs from the repository's setting.
--   4. Live requests are labelled "tcp-live-publish-<id>" (preview:
--      "tcp-test-publish-<id>"), so the two never match each other's runs.
--   5. Only what the website shows is ever sent (3a, ChatGPT 10 Dec 2026).
--   6. public.publish_current_release (owner): a new release holding exactly
--      the catalogue the site shows, published the normal way. Used once at
--      the switch-on, to prove the live route without changing any price
--      (Publish itself needs a change waiting).
--
-- Removing it: supabase/rollback/20261208170000_live_publish_target_remove.sql
-- (refuses once any database row names the live target).
-- =============================================================================


-- -----------------------------------------------------------------------------
-- 1. Two targets, nothing else
-- -----------------------------------------------------------------------------
alter table tcp_private.site_publish_settings
  drop constraint site_publish_settings_target_check,
  drop constraint site_publish_settings_repo_check,
  drop constraint site_publish_settings_workflow_check,
  drop constraint site_publish_settings_site_url_check,
  -- A name only production and the website repository's settings know
  -- (letters, digits and dashes, 8 to 64): the live workflow checks it.
  add column publisher text check (publisher ~ '^[a-z0-9-]{8,64}$'),
  add constraint site_publish_settings_one_of_two_targets check (
       (target = 'preview' and repo = 'kandadeken/kandadeken.github.io'
        and workflow = 'publish-preview.yml' and site_url = 'https://kandadeken.github.io')
    or (target = 'live' and repo = 'kandadeken/the-cement-people-website'
        and workflow = 'publish-live.yml' and site_url = 'https://thecementpeople.com'
        and publisher is not null));


-- -----------------------------------------------------------------------------
-- 2. Each target's own key (the function keeps its name: every caller from
--    20261207190000 reads the key through it)
-- -----------------------------------------------------------------------------
create or replace function tcp_private.preview_dispatch_token()
returns text
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  token  text;
  target text;
begin
  select s.target into target from tcp_private.site_publish_settings s where s.id = 1;
  begin
    execute 'select decrypted_secret from vault.decrypted_secrets where name = $1 limit 1'
      into token
      using case when target = 'live' then 'tcp_live_dispatch_token' else 'tcp_preview_dispatch_token' end;
  exception when undefined_table or invalid_schema_name then
    return null;
  end;
  return nullif(btrim(token), '');
end;
$$;


-- -----------------------------------------------------------------------------
-- 3a. Only what the website shows leaves the database (ChatGPT's review of
--     PR #57, 10 Dec 2026). The website repositories are public, and GitHub
--     prints a run's inputs in its public log, so a build request carries a
--     PUBLIC copy of the release:
--       - listed categories only;
--       - listed products in listed categories only;
--       - a product's price only when its price is on show.
--     Its fingerprint is taken of that public text; the site's release.json
--     shows it, and the database confirms against it. (Releases sent before
--     this change carried the full text: their full fingerprint is accepted
--     too, for the same release only: site_shows.)
-- -----------------------------------------------------------------------------
create function tcp_private.public_catalogue(p_catalogue jsonb)
returns jsonb
language sql
immutable
set search_path = ''
as $$
  with cats as (
    select c from jsonb_array_elements(p_catalogue -> 'categories') c where (c ->> 'listed')::boolean
  )
  select jsonb_build_object(
    'categories', coalesce((select jsonb_agg(c) from cats), '[]'),
    'products', coalesce((
      select jsonb_agg(case when (p ->> 'show_price')::boolean then p else p - 'price' end)
        from jsonb_array_elements(p_catalogue -> 'products') p
       where (p ->> 'listed')::boolean
         and exists (select 1 from cats where c ->> 'name' = p ->> 'category')), '[]'));
$$;

create function tcp_private.public_release_text(p_release public.catalogue_releases)
returns text
language sql
immutable
set search_path = ''
as $$
  select jsonb_build_object('release', p_release.release_no,
                            'catalogue', tcp_private.public_catalogue(p_release.catalogue))::text;
$$;

create function tcp_private.public_fingerprint(p_release public.catalogue_releases)
returns text
language sql
immutable
set search_path = ''
as $$
  select encode(sha256(convert_to(tcp_private.public_release_text(p_release), 'UTF8')), 'hex');
$$;

-- Does a fingerprint read from the site mean "the site shows this release"?
create function tcp_private.site_shows(p_served text, p_release public.catalogue_releases)
returns boolean
language sql
immutable
set search_path = ''
as $$
  select p_served is not null and p_release.id is not null
     and p_served in (tcp_private.public_fingerprint(p_release), p_release.fingerprint);
$$;

-- The deciding step of 20261207190000, unchanged except that every "does the
-- site show release X" goes through site_shows (the public fingerprint).
create or replace function tcp_private.observe_site_publish(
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
  live_rel public.catalogue_releases;
  s        tcp_private.site_publish_settings;
  p_served text := p_seen ->> 'served';
  failed_run boolean;
begin
  select * into r from public.site_publish_requests where id = p_request_id for update;
  if r.status not in ('building', 'unresolved') then
    return r.status;
  end if;
  select * into rel from public.catalogue_releases where id = r.release_id;
  select cr.* into live_rel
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
    if tcp_private.site_shows(r.served_fingerprint, live_rel) then
      update public.site_publish_requests
         set status = 'failed', finished_at = p_now,
             check_note = 'Not confirmed; the previous release was restored and the site shows it again'
       where id = r.id;
      return 'failed';
    end if;
    if tcp_private.site_shows(r.served_fingerprint, rel) and r.restore_result <> 'success' then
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
  if tcp_private.site_shows(p_served, rel) then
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
  if failed_run and tcp_private.site_shows(r.served_fingerprint, live_rel)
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
-- 3. What a build request carries (no network here, so the tests can read
--    it). The live target adds the publisher name; the preview workflow has
--    no such input, and GitHub refuses inputs a workflow does not declare.
--    Release text and fingerprint: the PUBLIC copy (3a).
-- -----------------------------------------------------------------------------
create function tcp_private.dispatch_inputs(
  p_release public.catalogue_releases,
  p_ref     text,
  p_mode    text,
  p_fail_at text
)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  s tcp_private.site_publish_settings;
  inputs jsonb;
begin
  select * into s from tcp_private.site_publish_settings where id = 1;
  inputs := jsonb_build_object(
    'release_no', p_release.release_no::text,
    'fingerprint', tcp_private.public_fingerprint(p_release),
    'release_text', tcp_private.public_release_text(p_release),
    'request_ref', p_ref,
    'mode', p_mode,
    'fail_at', coalesce(p_fail_at, 'none'));
  if s.target = 'live' then
    inputs := inputs || jsonb_build_object('publisher', s.publisher);
  end if;
  return inputs;
end;
$$;

create or replace function tcp_private.dispatch_preview(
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
          jsonb_build_object('ref', 'main', 'inputs', tcp_private.dispatch_inputs(p_release, p_ref, p_mode, p_fail_at)),
          tcp_private.github_headers(token);
  return req;
exception when undefined_function or invalid_schema_name then
  return null;
end;
$$;


-- -----------------------------------------------------------------------------
-- 4. Starting: as in 20261207190000, with the label and note per target
-- -----------------------------------------------------------------------------
create or replace function tcp_private.begin_site_publish()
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
     set status = 'building', started_at = now(),
         request_ref = case when s.target = 'live' then 'tcp-live-publish-' else 'tcp-test-publish-' end || id,
         test_failure = s.next_test_failure,
         check_note = case when s.target = 'live' then 'Building for thecementpeople.com' else 'Building on the preview site' end
   where id = r.id
  returning * into r;
  -- A test switch is used once.
  if s.next_test_failure is not null then
    update tcp_private.site_publish_settings set next_test_failure = null, updated_at = now() where id = 1;
  end if;
  return r;
end;
$$;


-- -----------------------------------------------------------------------------
-- 5. Publish the current release (owner): a new release with exactly the
--    catalogue the site shows. Drafts waiting are left waiting (not in it).
-- -----------------------------------------------------------------------------
create function public.publish_current_release(p_reason text, p_request_id uuid default null)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  fp   text;
  rel  public.catalogue_releases;
  cur  public.catalogue_releases;
begin
  perform tcp_private.require_role('owner');
  if p_request_id is null then
    raise exception 'A request id is needed';
  end if;
  if p_reason is null or length(trim(p_reason)) = 0 then
    raise exception 'Say why the current release is being published again';
  end if;
  -- 160: the release note adds 34 characters and holds at most 200.
  if char_length(trim(p_reason)) > 160 then
    raise exception 'The reason can be at most 160 characters';
  end if;
  perform tcp_private.request_lock(p_request_id);
  fp := encode(sha256(convert_to(jsonb_build_object('op', 'publish_current_release',
          'reason', trim(p_reason))::text, 'UTF8')), 'hex');
  select * into rel from public.catalogue_releases where request_id = p_request_id;
  if found then
    if rel.request_fingerprint <> fp then
      raise exception 'This request id was already used for a different release';
    end if;
    return jsonb_build_object('release_no', rel.release_no, 'fingerprint', rel.fingerprint, 'replayed', true);
  end if;
  perform tcp_private.catalogue_lock(true);
  select r.* into cur from public.site_live l join public.catalogue_releases r on r.id = l.release_id;
  if not found then
    raise exception 'No release is recorded as on the website yet';
  end if;
  rel := tcp_private.make_release(cur.catalogue, '[]', 'Current release published again: ' || trim(p_reason),
                                  cur.release_no, p_request_id, fp);
  return jsonb_build_object('release_no', rel.release_no, 'fingerprint', rel.fingerprint, 'replayed', false);
end;
$$;


-- -----------------------------------------------------------------------------
-- 6. Who can reach what
-- -----------------------------------------------------------------------------
revoke all on function tcp_private.dispatch_inputs(public.catalogue_releases, text, text, text) from public, anon, authenticated, service_role;
revoke all on function tcp_private.public_catalogue(jsonb) from public, anon, authenticated, service_role;
revoke all on function tcp_private.public_release_text(public.catalogue_releases) from public, anon, authenticated, service_role;
revoke all on function tcp_private.public_fingerprint(public.catalogue_releases) from public, anon, authenticated, service_role;
revoke all on function tcp_private.site_shows(text, public.catalogue_releases) from public, anon, authenticated, service_role;
revoke all on function public.publish_current_release(text, uuid) from public, anon, authenticated, service_role;
grant execute on function public.publish_current_release(text, uuid) to authenticated;
