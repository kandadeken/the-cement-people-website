-- =============================================================================
-- Catalogue publishing, preview test: removal, prepared in advance.
--
-- NOT a migration. Undoes 20261207190000_preview_publish.sql: the schedule,
-- the functions, the settings and the columns it added to
-- site_publish_requests. Releases and requests keep what they were.
--
-- It refuses, changing nothing, once any publish has been started (a request
-- has a request_ref): from then on the requests' history and any confirmed
-- prices depend on it, so it is removed by a follow-up migration instead.
--
-- Run in the SQL editor as postgres. Database test 45 runs it.
-- =============================================================================
begin;

lock table public.site_publish_requests in exclusive mode;

do $$
begin
  if exists (select 1 from public.site_publish_requests where request_ref is not null) then
    raise exception 'Removal stopped: a publish has already been started, so its history depends on this. Nothing was changed.';
  end if;
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.unschedule('tcp-site-publish');
  end if;
end;
$$;

drop function public.restore_published_site();
drop function public.set_publish_test(boolean, integer);
drop function public.site_publish_state();
drop function tcp_private.run_site_publish();
drop function tcp_private.check_site_publish(timestamptz);
drop function tcp_private.run_state(jsonb);
drop function tcp_private.observe_site_publish(bigint, jsonb, timestamptz);
drop function tcp_private.dispatch_verdict(integer);
drop function tcp_private.confirm_site_publish(bigint);
drop function tcp_private.start_site_publish();
drop function tcp_private.begin_site_publish();
drop function tcp_private.dispatch_preview(public.catalogue_releases, text, text, text);
drop function tcp_private.preview_dispatch_token();

alter table public.site_publish_requests
  drop column request_ref, drop column test_failure, drop column dispatch_request_id,
  drop column dispatch_result, drop column runs_request_id, drop column site_request_id,
  drop column served_fingerprint, drop column served_checked_at, drop column flagged_at,
  drop column restore_requested_at, drop column restore_dispatch_request_id, drop column check_note,
  drop column github_run_done_at, drop column site_request_sent_at, drop column served_asked_at,
  drop column restore_attempts, drop column restore_ref, drop column restore_dispatch_result,
  drop column restore_run_id, drop column restore_run_url, drop column restore_result, drop column restore_done_at;

drop table tcp_private.site_publish_settings;

commit;
