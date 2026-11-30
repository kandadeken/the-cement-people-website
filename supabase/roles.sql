-- =============================================================================
-- TCP's own database roles, for a restore
--
-- What this file is
--   NOT a migration. A restore runs it FIRST, before schema.sql and the data
--   (TCP Backup Routine, section 3, "No roles file"). Every new Supabase
--   project, local or hosted, already has Supabase's standard roles; this
--   adds the only role TCP creates itself, tcp_backup, exactly as the
--   migration 20261130120000_backups_pr1.sql does. It sets NO password.
--
--   Staff roles (owner, sales, finance) are not database roles: they are
--   rows in public.staff, so they come back with the data.
--
--   Database test 33 checks that the block below is identical to the one in
--   the migration, so the two can't drift apart. The backup job also checks,
--   on every run, that the live database has no role outside Supabase's
--   standard set and this file.
--
--   Safe to run more than once.
-- =============================================================================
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
