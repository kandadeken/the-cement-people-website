-- =============================================================================
-- Backups, second trigger: removal, prepared in advance.
--
-- NOT a migration. Undoes 20261202170000_backup_second_trigger.sql: the two
-- scheduled calls and the function go. The pg_cron and pg_net extensions are
-- left installed (other Supabase features may use them). The Vault key, if
-- Daniel stored one, stays until he deletes it in Supabase's Vault page.
--
-- Run in the SQL editor as postgres. Database test 41 runs it.
-- =============================================================================
begin;

do $$
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.unschedule(jobname) from cron.job
     where jobname in ('tcp-backup-start-0200', 'tcp-backup-start-1300');
  end if;
end;
$$;
drop function tcp_private.start_backup_run(text);

commit;
