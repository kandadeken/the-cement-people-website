-- =============================================================================
-- Backups: a second trigger that does not depend on GitHub's timer.
--
-- Why
--   The backup job in the private tcp-backups repository works when started
--   by hand (runs on 30 November and 2 December passed every check), but
--   GitHub's own timer never started it: 1 Dec 02:00 and 13:00, 2 Dec 02:17
--   and 13:17 were all missed, with the workflow active, Actions allowed and
--   no warning shown.
--
-- What this adds
--   Supabase's own scheduler (pg_cron) presses GitHub's "Run workflow" button
--   for the backup job twice a day, at 02:45 and 13:45 Accra time (UTC), by
--   calling GitHub's API through pg_net. 45 minutes after GitHub's own 02:17
--   and 13:17 slots, so if GitHub's timer ever works again its run has
--   finished first, and the backup job skips a second copy made within 3
--   hours of a good one (that check is in the backup job itself).
--
-- The key
--   A GitHub fine-grained token that can do ONE thing: start workflows in
--   kandadeken/tcp-backups ("Actions: read and write" on that repository
--   only). Daniel creates it and stores it in Supabase's Vault under the name
--   tcp_backup_dispatch_token. It is never in this repository, never in a
--   backup (make-copy.sh leaves the vault and cron schemas out), and never
--   seen by Claude. Until it is stored, the scheduled call does nothing and
--   says "no_token" in cron.job_run_details.
--
-- Where the results show
--   cron.job_run_details: each scheduled call and what it returned
--     ("sent", "no_token" or "no_net").
--   net._http_response: GitHub's answer (204 = run started; kept 6 hours).
--   The backup job itself records "created" and "verified" in the Back
--   Office as before, and Home warns if no copy is less than a day old.
--
-- Databases without pg_cron or pg_net (the plain Postgres used by the
-- database tests) get the function but no schedule.
--
-- Removal: supabase/rollback/20261202170000_backup_second_trigger_remove.sql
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

-- Ask GitHub to start the backup job for one slot. Returns what it did.
create function tcp_private.start_backup_run(p_slot text)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  token text;
begin
  if p_slot is null or p_slot not in ('0200', '1300') then
    raise exception 'Unknown backup slot: %', coalesce(p_slot, 'none');
  end if;

  -- The key, from Supabase's Vault. Read by name only; never logged.
  begin
    execute 'select decrypted_secret from vault.decrypted_secrets
              where name = ''tcp_backup_dispatch_token'' limit 1' into token;
  exception when undefined_table or invalid_schema_name then
    token := null;
  end;
  if token is null or btrim(token) = '' then
    return 'no_token';
  end if;

  -- GitHub's "Run workflow" button for backup.yml on main, with the slot so
  -- the run is labelled 0200 or 1300 in the Back Office.
  begin
    execute 'select net.http_post(url := $1, body := $2, headers := $3, timeout_milliseconds := 10000)'
      using 'https://api.github.com/repos/kandadeken/tcp-backups/actions/workflows/backup.yml/dispatches',
            jsonb_build_object('ref', 'main', 'inputs', jsonb_build_object('slot', p_slot)),
            jsonb_build_object('Authorization', 'Bearer ' || btrim(token),
                               'Accept', 'application/vnd.github+json',
                               'X-GitHub-Api-Version', '2022-11-28',
                               'User-Agent', 'tcp-backup-start',
                               'Content-Type', 'application/json');
  exception when undefined_function or invalid_schema_name then
    return 'no_net';
  end;
  return 'sent';
end;
$$;
comment on function tcp_private.start_backup_run(text) is
  'Asks GitHub to start the tcp-backups backup job for slot 0200 or 1300, using the Vault key tcp_backup_dispatch_token. Called by pg_cron.';

-- Only the scheduler (running as postgres) calls it.
revoke all on function tcp_private.start_backup_run(text) from public, anon, authenticated, service_role;

-- The schedule: 02:45 and 13:45 UTC (= Accra) every day.
do $$
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.schedule('tcp-backup-start-0200', '45 2 * * *', $c$select tcp_private.start_backup_run('0200')$c$);
    perform cron.schedule('tcp-backup-start-1300', '45 13 * * *', $c$select tcp_private.start_backup_run('1300')$c$);
  end if;
end;
$$;
