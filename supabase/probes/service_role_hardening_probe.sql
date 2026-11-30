-- =============================================================================
-- Rolled-back probe of the service_role hardening on a real Supabase project
--
-- In ONE transaction: records what service_role (on tables, views and
-- sequences) and everyone else may do,
-- applies the migration (pasted in place of the @@MIGRATION@@ line), checks
-- again, then ENDS WITH AN ERROR listing the results, so everything is
-- undone. Nothing is left behind; the error message is the result.
-- Run it in the SQL editor as postgres.
-- =============================================================================
begin;

-- Every right of the public, staff and backup roles, as one fingerprint
-- (service_role left out: it is what this migration changes).
create function pg_temp.others_fingerprint() returns text language sql as $f$
  select md5(string_agg(l, E'\n' order by l)) from (
    select format('%s %s.%s %s', w, n.nspname, c.relname,
                  (select string_agg(p, ',' order by p) from unnest(array['SELECT','INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER']) p
                    where has_table_privilege(w, c.oid, p))) as l
      from pg_class c join pg_namespace n on n.oid = c.relnamespace,
           unnest(array['anon','authenticated','tcp_backup']) w
     where n.nspname in ('public','tcp_private') and c.relkind in ('r','p','v','m')
    union all
    select format('fn %s %s.%s(%s)', w, n.nspname, p.proname, pg_get_function_identity_arguments(p.oid))
      from pg_proc p join pg_namespace n on n.oid = p.pronamespace, unnest(array['anon','authenticated','tcp_backup']) w
     where n.nspname in ('public','tcp_private') and p.proname <> 'guard_no_truncate'
       and has_function_privilege(w, p.oid, 'execute')
    union all
    select format('rls %s.%s %s', n.nspname, c.relname, c.relrowsecurity)
      from pg_class c join pg_namespace n on n.oid = c.relnamespace
     where n.nspname in ('public','tcp_private') and c.relkind in ('r','p')
    union all
    select format('policy %s.%s %s %s %s', schemaname, tablename, policyname, cmd, roles) from pg_policies
     where schemaname in ('public','tcp_private')) x
$f$;
create function pg_temp.service_role_objects() returns text language sql as $f$
  select coalesce(string_agg(format('%s.%s', n.nspname, c.relname), ' ' order by 1), '')
    from pg_class c join pg_namespace n on n.oid = c.relnamespace
   where n.nspname in ('public','tcp_private') and c.relkind in ('r','p','v','m','S')
     and exists (select 1 from unnest(array['SELECT','INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER']
                                 || case when current_setting('server_version_num')::int >= 170000 then array['MAINTAIN'] else '{}'::text[] end) p
                  where c.relkind <> 'S' and has_table_privilege('service_role', c.oid, p))
$f$;
-- Sequences separately (USAGE, SELECT, UPDATE are a sequence's rights).
create function pg_temp.service_role_sequences() returns text language sql as $f$
  select coalesce(string_agg(format('%s.%s', n.nspname, c.relname), ' ' order by 1), '')
    from pg_class c join pg_namespace n on n.oid = c.relnamespace
   where n.nspname in ('public','tcp_private') and c.relkind = 'S'
     and (has_sequence_privilege('service_role', c.oid, 'USAGE') or has_sequence_privilege('service_role', c.oid, 'SELECT')
          or has_sequence_privilege('service_role', c.oid, 'UPDATE'))
$f$;
create temp table probe_before as
  select pg_temp.others_fingerprint() as others, pg_temp.service_role_objects() as sr,
         pg_temp.service_role_sequences() as seqs,
         (select count(*) from pg_class c join pg_namespace n on n.oid = c.relnamespace
           where n.nspname in ('public','tcp_private') and c.relkind = 'S') as n_seqs;

-- @@MIGRATION@@

do $probe$
declare
  b        record;
  after_sr text;
  bad      text := '';
  passed   int := 0;
  n_before int;
  stmt     text;
begin
  select * into b from probe_before;
  n_before := coalesce(array_length(string_to_array(nullif(b.sr, ''), ' '), 1), 0);
  after_sr := pg_temp.service_role_objects();
  if after_sr = '' then passed := passed + 1; else bad := bad || format('[service_role still holds rights on: %s] ', after_sr); end if;
  if pg_temp.service_role_sequences() = '' then passed := passed + 1;
  else bad := bad || format('[service_role still holds rights on sequences: %s] ', pg_temp.service_role_sequences()); end if;
  if pg_temp.others_fingerprint() = b.others then passed := passed + 1;
  else bad := bad || '[the public, staff or backup rights changed] '; end if;

  -- service_role, signed in as itself, can't empty, read or delete
  grant service_role to postgres with inherit false, set true;
  foreach stmt in array array['truncate public.invoices', 'truncate public.payments', 'truncate public.staff',
                              'select count(*) from public.invoices', 'delete from public.customers where false'] loop
    begin
      set local role service_role;
      execute stmt;
      reset role;
      bad := bad || format('[service_role allowed: %s] ', stmt);
    exception when insufficient_privilege then reset role; passed := passed + 1;
    end;
  end loop;

  -- even the owner can't empty the business tables
  foreach stmt in array array['truncate public.invoices cascade', 'truncate public.payments cascade',
                              'truncate public.customers cascade', 'truncate tcp_private.number_counters'] loop
    begin
      execute stmt;
      bad := bad || format('[owner allowed: %s] ', stmt);
    exception when insufficient_privilege then passed := passed + 1;
    end;
  end loop;

  -- a table a future migration creates gives service_role nothing
  create table public.probe_future (id int);
  if not has_table_privilege('service_role', 'public.probe_future', 'TRUNCATE')
     and not has_table_privilege('service_role', 'public.probe_future', 'SELECT') then passed := passed + 1;
  else bad := bad || '[a new table gave service_role rights] '; end if;

  raise exception 'PROBE RESULT (everything is undone): % checks passed%. service_role held rights on % TCP tables/views before, on % after; on % of % sequences before (%), on 0 after. Before: %',
    passed, case when bad = '' then ', all passed' else '; FAILED: ' || bad end,
    n_before, coalesce(array_length(string_to_array(nullif(after_sr, ''), ' '), 1), 0),
    coalesce(array_length(string_to_array(nullif(b.seqs, ''), ' '), 1), 0), b.n_seqs,
    case when b.seqs = '' then 'none' else b.seqs end, b.sr;
end;
$probe$;

commit;
