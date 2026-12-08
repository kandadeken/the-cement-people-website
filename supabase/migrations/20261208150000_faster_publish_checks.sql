-- =============================================================================
-- Faster price publishing (preview test), 8 December 2026
-- =============================================================================
-- The first real publishes took about 8 minutes from Publish to confirmed.
-- Up to 4 of those minutes were the scheduler: the job ran every 2 minutes,
-- so a release waited up to 2 minutes to be sent, and the site check asked
-- at one run was only read at the next.
--
-- This runs the same job every 20 seconds (pg_cron 1.6 on Supabase accepts
-- "20 seconds"). Nothing else changes: the same checks, the same safety
-- rules, the same 30-minute limit. When nothing is waiting or in flight the
-- job does no network work at all, so running it more often costs nothing.
--
-- Removing it: supabase/rollback/20261208150000_faster_publish_checks_remove.sql
-- (back to every 2 minutes).
-- =============================================================================

do $$
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    -- Same job name: cron.schedule replaces the existing schedule.
    perform cron.schedule('tcp-site-publish', '20 seconds', $c$select tcp_private.run_site_publish()$c$);
  end if;
end;
$$;
