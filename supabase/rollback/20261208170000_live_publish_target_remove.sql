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

drop function tcp_private.dispatch_inputs(public.catalogue_releases, text, text, text);

alter table tcp_private.site_publish_settings
  drop constraint site_publish_settings_one_of_two_targets,
  drop column publisher,
  add constraint site_publish_settings_target_check check (target = 'preview'),
  add constraint site_publish_settings_repo_check check (repo = 'kandadeken/kandadeken.github.io'),
  add constraint site_publish_settings_workflow_check check (workflow = 'publish-preview.yml'),
  add constraint site_publish_settings_site_url_check check (site_url = 'https://kandadeken.github.io');

commit;
