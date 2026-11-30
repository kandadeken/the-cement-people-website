-- =============================================================================
-- service_role hardening: removal, prepared in advance
--
-- NOT a migration. Undoes 20261201120000_service_role_hardening.sql:
--   - removes the 15 guards against emptying tables and their function;
--   - puts service_role back into postgres's default grants for public.
--
-- Deliberately NOT given back: service_role's rights on TCP's existing
-- tables (TRUNCATE, TRIGGER, REFERENCES, MAINTAIN). They were never needed,
-- and restoring them would reopen the gap the migration closed. If they are
-- ever wanted, that is a decision of its own.
--
-- Run in the SQL editor as postgres. Database test 36 runs it at the end.
-- =============================================================================
begin;

drop trigger categories_no_truncate            on public.categories;
drop trigger category_drafts_no_truncate       on public.category_drafts;
drop trigger customer_code_aliases_no_truncate on public.customer_code_aliases;
drop trigger customers_no_truncate             on public.customers;
drop trigger invoice_lines_no_truncate         on public.invoice_lines;
drop trigger invoice_notes_no_truncate         on public.invoice_notes;
drop trigger invoices_no_truncate              on public.invoices;
drop trigger payments_no_truncate              on public.payments;
drop trigger product_drafts_no_truncate        on public.product_drafts;
drop trigger products_no_truncate              on public.products;
drop trigger site_live_no_truncate             on public.site_live;
drop trigger site_notice_no_truncate           on public.site_notice;
drop trigger site_publish_requests_no_truncate on public.site_publish_requests;
drop trigger staff_no_truncate                 on public.staff;
drop trigger number_counters_no_truncate       on tcp_private.number_counters;
drop function tcp_private.guard_no_truncate();

alter default privileges for role postgres in schema public grant all on tables    to service_role;
alter default privileges for role postgres in schema public grant all on sequences to service_role;
alter default privileges for role postgres in schema public grant all on functions to service_role;

commit;
