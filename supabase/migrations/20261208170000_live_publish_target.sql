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
--   5. public.publish_current_release (owner): a new release holding exactly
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
-- 3. What a build request carries (no network here, so the tests can read
--    it). The live target adds the publisher name; the preview workflow has
--    no such input, and GitHub refuses inputs a workflow does not declare.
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
    'fingerprint', p_release.fingerprint,
    'release_text', jsonb_build_object('release', p_release.release_no, 'catalogue', p_release.catalogue)::text,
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
revoke all on function public.publish_current_release(text, uuid) from public, anon, authenticated, service_role;
grant execute on function public.publish_current_release(text, uuid) to authenticated;
