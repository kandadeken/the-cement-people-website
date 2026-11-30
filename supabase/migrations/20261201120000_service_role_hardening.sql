-- =============================================================================
-- The Cement People: service_role hardening
--
-- Why
--   A read-only audit of tcp-test on 30 November 2026 compared every
--   permission with what the migrations say. Everything matched, except one
--   thing the migrations never touched: Supabase's built-in "service_role"
--   still held TRUNCATE, TRIGGER, REFERENCES and MAINTAIN on 30 of TCP's
--   tables and views (Supabase's default grants). TRUNCATE empties a whole
--   table without firing the row-by-row triggers that keep records
--   permanent, and invoices, payments, invoice lines, customers and staff
--   had no separate guard against it. TCP never uses service_role, so it
--   needs none of these rights.
--
-- What this does
--   1. Takes away every right service_role has on TCP's own tables, views
--      and sequences (schemas public and tcp_private). On tcp-test that is
--      exactly the four rights above; nothing else is held. Objects that
--      belong to extensions are left alone, and nothing outside TCP's two
--      schemas is touched.
--   2. Stops Supabase's default grants giving service_role rights on tables,
--      sequences and functions that future migrations create.
--   3. Adds a guard against emptying (TRUNCATE) to every TCP table that did
--      not have one yet: 15 tables. Eleven already had one (audit log,
--      credit notes, backups, catalogue records, feature switches). This
--      blocks ordinary emptying, by anyone, including the database owner by
--      mistake. It is not a barrier against deliberate database
--      administration: the "session_replication_role = replica" a restore
--      uses gets past it, and an administrator can still drop a table.
--      Privileged administration stays privileged; the service-role key and
--      the database password must still be kept out of the website and of
--      everyday work.
--
-- Nothing else changes: no rights for the public, staff or the backup role,
-- no function, no data.
-- =============================================================================


-- -----------------------------------------------------------------------------
-- 1. service_role: no rights on TCP's tables, views and sequences
-- -----------------------------------------------------------------------------
do $revoke$
declare
  t record;
begin
  for t in
    select format('%I.%I', n.nspname, c.relname) as name,
           case when c.relkind = 'S' then 'sequence' else 'table' end as kind
      from pg_class c
      join pg_namespace n on n.oid = c.relnamespace
     where n.nspname in ('public', 'tcp_private')
       and c.relkind in ('r', 'p', 'v', 'm', 'S')
       -- not objects that belong to an extension
       and not exists (select 1 from pg_depend d
                        where d.classid = 'pg_class'::regclass and d.objid = c.oid and d.deptype = 'e')
  loop
    execute format('revoke all on %s %s from service_role', t.kind, t.name);
  end loop;
end;
$revoke$;


-- -----------------------------------------------------------------------------
-- 2. ...and none on what future migrations create
--    (Supabase's defaults grant to service_role on new objects made by
--    postgres in public; this removes service_role from those defaults only.)
-- -----------------------------------------------------------------------------
alter default privileges for role postgres in schema public revoke all on tables    from service_role;
alter default privileges for role postgres in schema public revoke all on sequences from service_role;
alter default privileges for role postgres in schema public revoke all on functions from service_role;


-- -----------------------------------------------------------------------------
-- 3. No emptying TCP's tables
-- -----------------------------------------------------------------------------
create function tcp_private.guard_no_truncate()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  raise exception 'TCP''s records in %.% cannot be emptied all at once (TRUNCATE)', tg_table_schema, tg_table_name
    using errcode = '42501';
end;
$$;
revoke all on function tcp_private.guard_no_truncate() from public, anon, authenticated, service_role;

create trigger categories_no_truncate            before truncate on public.categories            for each statement execute function tcp_private.guard_no_truncate();
create trigger category_drafts_no_truncate       before truncate on public.category_drafts       for each statement execute function tcp_private.guard_no_truncate();
create trigger customer_code_aliases_no_truncate before truncate on public.customer_code_aliases for each statement execute function tcp_private.guard_no_truncate();
create trigger customers_no_truncate             before truncate on public.customers             for each statement execute function tcp_private.guard_no_truncate();
create trigger invoice_lines_no_truncate         before truncate on public.invoice_lines         for each statement execute function tcp_private.guard_no_truncate();
create trigger invoice_notes_no_truncate         before truncate on public.invoice_notes         for each statement execute function tcp_private.guard_no_truncate();
create trigger invoices_no_truncate              before truncate on public.invoices              for each statement execute function tcp_private.guard_no_truncate();
create trigger payments_no_truncate              before truncate on public.payments              for each statement execute function tcp_private.guard_no_truncate();
create trigger product_drafts_no_truncate        before truncate on public.product_drafts        for each statement execute function tcp_private.guard_no_truncate();
create trigger products_no_truncate              before truncate on public.products              for each statement execute function tcp_private.guard_no_truncate();
create trigger site_live_no_truncate             before truncate on public.site_live             for each statement execute function tcp_private.guard_no_truncate();
create trigger site_notice_no_truncate           before truncate on public.site_notice           for each statement execute function tcp_private.guard_no_truncate();
create trigger site_publish_requests_no_truncate before truncate on public.site_publish_requests for each statement execute function tcp_private.guard_no_truncate();
create trigger staff_no_truncate                 before truncate on public.staff                 for each statement execute function tcp_private.guard_no_truncate();
create trigger number_counters_no_truncate       before truncate on tcp_private.number_counters  for each statement execute function tcp_private.guard_no_truncate();
