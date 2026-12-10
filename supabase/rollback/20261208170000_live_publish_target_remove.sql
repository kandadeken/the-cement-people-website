-- Undoes 20261208170000_live_publish_target.sql: back to the preview only.
-- Refuses once the setting row names the live target or a live request was
-- ever made (then the live route has been used and is removed by a reviewed
-- migration, not this script).
begin;

do $$
begin
  if exists (select 1 from tcp_private.site_publish_settings where target <> 'preview') then
    raise exception 'The publishing setting names the live site: not removing it here';
  end if;
  if exists (select 1 from public.site_publish_requests where request_ref like 'tcp-live-publish-%') then
    raise exception 'A live publish has been made: not removing it here';
  end if;
end;
$$;

drop function public.publish_current_release(text, uuid);

-- The 20261207190000 versions of the changed functions.
create or replace function tcp_private.preview_dispatch_token()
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
  if s.next_test_failure is not null then
    update tcp_private.site_publish_settings set next_test_failure = null, updated_at = now() where id = 1;
  end if;
  return r;
end;
$$;

-- The deciding step of 20261207190000 (full fingerprints only).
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

drop function tcp_private.site_shows(text, public.catalogue_releases);
drop function tcp_private.public_fingerprint(public.catalogue_releases);
drop function tcp_private.public_release_text(public.catalogue_releases);
drop function tcp_private.public_catalogue(jsonb);
drop function tcp_private.dispatch_inputs(public.catalogue_releases, text, text, text);

alter table tcp_private.site_publish_settings
  drop constraint site_publish_settings_one_of_two_targets,
  drop column publisher,
  add constraint site_publish_settings_target_check check (target = 'preview'),
  add constraint site_publish_settings_repo_check check (repo = 'kandadeken/kandadeken.github.io'),
  add constraint site_publish_settings_workflow_check check (workflow = 'publish-preview.yml'),
  add constraint site_publish_settings_site_url_check check (site_url = 'https://kandadeken.github.io');

commit;
