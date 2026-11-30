-- =============================================================================
-- Rolled-back probe of backups pull request 1 on a real Supabase project
--
-- What it does
--   In ONE transaction: applies the migration (pasted in place of the
--   @@MIGRATION@@ line), then checks, AS tcp_backup on the real project:
--     - it sees every row of every TCP table and of the two login tables
--       (the same counts as postgres, which is allowed past row-level
--       security);
--     - inserting, changing, deleting, emptying a table and creating a
--       table are all refused, on TCP's tables and on the login table;
--     - it may run exactly three TCP functions;
--     - record_backup_run works for it, and refuses a bad record;
--     - backup_figures: every staff member has a login and an email
--       identity, and every release fingerprint recomputes;
--   then ENDS WITH AN ERROR that lists the results, so Postgres undoes
--   everything: the role, the functions, the columns, the test record.
--   Nothing is left behind. The error message IS the result.
--
-- Run it in the SQL editor as postgres. "PROBE RESULT ... all passed" means
-- the migration applies on this project and the role behaves as designed.
-- =============================================================================
begin;

-- @@MIGRATION@@

do $probe$
declare
  t        record;
  n_admin  bigint;
  n_backup bigint;
  bad      text := '';
  passed   int := 0;
  files    jsonb := jsonb_build_object(
             'schema.sql', jsonb_build_object('bytes', 1, 'sha256', repeat('a', 64)),
             'data.sql',   jsonb_build_object('bytes', 1, 'sha256', repeat('a', 64)),
             'logins.sql', jsonb_build_object('bytes', 1, 'sha256', repeat('a', 64)));
  fig      jsonb;
  funcs    text;
  stmt     text;
  rec_id   bigint;
begin
  -- Let this session act as tcp_backup (undone with everything else).
  grant tcp_backup to postgres with inherit false, set true;

  -- 1. Reads: tcp_backup sees every row.
  for t in
    select format('%I.%I', n.nspname, c.relname) as q
      from pg_class c join pg_namespace n on n.oid = c.relnamespace
     where (n.nspname in ('public', 'tcp_private') and c.relkind in ('r', 'p'))
        or (n.nspname = 'auth' and c.relname in ('users', 'identities'))
     order by 1
  loop
    execute 'select count(*) from ' || t.q into n_admin;
    set local role tcp_backup;
    set local row_security = off;
    execute 'select count(*) from ' || t.q into n_backup;
    reset role;
    set local row_security = on;
    if n_admin <> n_backup then bad := bad || format('[read %s: %s vs %s] ', t.q, n_admin, n_backup);
    else passed := passed + 1; end if;
  end loop;

  -- 2. Writes: every one refused.
  foreach stmt in array array[
    'insert into public.customers (code, name) values (''PROBE1'', ''Probe'')',
    'update public.staff set full_name = full_name',
    'delete from public.audit_log',
    'truncate public.payments',
    'create table public.probe_was_here (x int)',
    'update auth.users set email = email',
    'select public.record_backup_event(''off_site'', true, now(), ''x'', gen_random_uuid())'
  ] loop
    begin
      set local role tcp_backup;
      execute stmt;
      reset role;
      bad := bad || format('[allowed: %s] ', stmt);
    exception when insufficient_privilege then
      reset role;
      passed := passed + 1;
    end;
  end loop;

  -- 3. Exactly three TCP functions.
  select string_agg(n.nspname || '.' || p.proname, ' ' order by n.nspname || '.' || p.proname) into funcs
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname in ('public', 'tcp_private') and has_function_privilege('tcp_backup', p.oid, 'execute');
  if funcs = 'public.record_backup_run tcp_private.backup_figures tcp_private.release_fingerprint' then passed := passed + 1;
  else bad := bad || format('[functions: %s] ', funcs); end if;

  -- 4. Recording, as tcp_backup.
  set local role tcp_backup;
  rec_id := public.record_backup_run('created', true, 'probe-run', repeat('a', 64), jsonb_build_object('files', files));
  begin
    perform public.record_backup_run('verified', true, 'probe-run', repeat('b', 64),
                                     jsonb_build_object('files', files, 'checks', jsonb_build_object('x', true)));
    bad := bad || '[verified with another manifest was accepted] ';
  exception when others then passed := passed + 1;
  end;
  fig := tcp_private.backup_figures();
  reset role;
  if (select recorded_by is null and run_id = 'probe-run' from public.backup_events where id = rec_id) then passed := passed + 1;
  else bad := bad || '[the created record] '; end if;

  -- 5. Figures from the real data.
  if (fig -> 'logins' ->> 'staff_without_login') = '0' then passed := passed + 1;
  else bad := bad || format('[staff without login: %s] ', fig -> 'logins' ->> 'staff_without_login'); end if;
  if (fig -> 'logins' ->> 'active_staff_without_email_identity') = '0' then passed := passed + 1;
  else bad := bad || format('[active staff without email identity: %s] ', fig -> 'logins' ->> 'active_staff_without_email_identity'); end if;
  if (fig -> 'releases' ->> 'all_fingerprints_recompute') = 'true' then passed := passed + 1;
  else bad := bad || '[a release fingerprint does not recompute] '; end if;

  raise exception 'PROBE RESULT (everything is undone): % checks passed%. tcp_backup: login=%, bypassrls=%, member of=%; figures: % tables, % invoices, % payments, % logins, % staff',
    passed,
    case when bad = '' then ', all passed' else '; FAILED: ' || bad end,
    (select rolcanlogin from pg_roles where rolname = 'tcp_backup'),
    (select rolbypassrls from pg_roles where rolname = 'tcp_backup'),
    (select string_agg(r.rolname, ',') from pg_auth_members m join pg_roles r on r.oid = m.roleid
      where m.member = 'tcp_backup'::regrole),
    (select count(*) from jsonb_object_keys(fig -> 'table_rows')),
    fig -> 'invoices' ->> 'count', fig -> 'payments' ->> 'count',
    fig -> 'logins' ->> 'users', fig -> 'logins' ->> 'staff';
end;
$probe$;

commit;
