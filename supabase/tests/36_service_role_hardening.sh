#!/usr/bin/env bash
# =============================================================================
# service_role hardening (migration 20261201120000)
#   A. service_role has no right at all on any TCP table, view or sequence
#      (TRUNCATE, TRIGGER, REFERENCES and, on Postgres 17, MAINTAIN included).
#   B. Signed in as service_role: emptying, reading or changing invoices,
#      payments, invoice lines, customers or staff is refused.
#   C. A table a future migration creates gives service_role nothing.
#   D. Every TCP table now has a guard against emptying: even the database
#      owner is stopped, with a plain message; only the deliberate
#      "replica" mode a restore uses gets past it.
#   E. Nothing else moved: the public, staff and the backup role keep exactly
#      the rights they had (the other tests check what they can do).
#   F. The prepared removal takes the new guards away, keeps exactly the
#      eleven that existed before, and puts the default grants back.
# =============================================================================
set -euo pipefail
DB="${TCP_TEST_DB:?run this through run-tests.sh}"
q() { psql -X -q -t -A -v ON_ERROR_STOP=1 -d "$DB" -c "$1"; }
fail() { echo "TEST FAILED: $1"; exit 1; }
refused() { local out; if out=$(q "$1" 2>&1); then fail "$3: was allowed"; fi; [[ "$out" == *"$2"* ]] || fail "$3: refused oddly: $out"; }

# ------------------------------------------------------------------ A
PRIVS="SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER"
[ "$(q "show server_version_num")" -ge 170000 ] && PRIVS="$PRIVS,MAINTAIN"
held=$(q "select coalesce(string_agg(format('%I.%I', n.nspname, c.relname), ' '), '')
            from pg_class c join pg_namespace n on n.oid = c.relnamespace
           where n.nspname in ('public', 'tcp_private') and c.relkind in ('r', 'p', 'v', 'm')
             and exists (select 1 from unnest(string_to_array('$PRIVS', ',')) p
                          where has_table_privilege('service_role', c.oid, p))")
[ -z "$held" ] || fail "A1 service_role still has rights on: $held"
seqs=$(q "select coalesce(string_agg(c.relname, ' '), '') from pg_class c join pg_namespace n on n.oid = c.relnamespace
           where n.nspname in ('public', 'tcp_private') and c.relkind = 'S'
             and (has_sequence_privilege('service_role', c.oid, 'USAGE') or has_sequence_privilege('service_role', c.oid, 'SELECT')
                  or has_sequence_privilege('service_role', c.oid, 'UPDATE'))")
[ -z "$seqs" ] || fail "A2 service_role still has rights on sequences: $seqs"

# ------------------------------------------------------------------ B
for t in public.invoices public.payments public.invoice_lines public.customers public.staff public.audit_log; do
  refused "set role service_role; truncate $t" "permission denied" "B1 service_role emptying $t"
  refused "set role service_role; select count(*) from $t" "permission denied" "B2 service_role reading $t"
  refused "set role service_role; delete from $t where false" "permission denied" "B3 service_role deleting from $t"
done

# ------------------------------------------------------------------ C
q "create table public.tcp_future_table (id int); create sequence public.tcp_future_seq;
   create function public.tcp_future_fn() returns int language sql as 'select 1';" >/dev/null
[ "$(q "select has_table_privilege('service_role', 'public.tcp_future_table', 'TRUNCATE')
           or has_table_privilege('service_role', 'public.tcp_future_table', 'SELECT')
           or has_sequence_privilege('service_role', 'public.tcp_future_seq', 'USAGE')")" = "f" ] \
  || fail "C1 a new table or sequence gave service_role rights"
# Functions: the default no longer adds service_role. (Since Checkpoint 8 a
# new function is not open to the public either; test 42 checks that.)
[ "$(q "select count(*) from pg_default_acl d join pg_namespace n on n.oid = d.defaclnamespace,
           aclexplode(d.defaclacl) a
          where n.nspname = 'public' and d.defaclrole = 'postgres'::regrole and a.grantee = 'service_role'::regrole")" = "0" ] \
  || fail "C1b service_role is still in postgres's default grants for public"
# Since Checkpoint 8 (20261207090000) signed-in users get nothing by default
# either; test 42 checks that in full.
[ "$(q "select has_table_privilege('authenticated', 'public.tcp_future_table', 'SELECT')")" = "f" ] \
  || fail "C2 since Checkpoint 8 a new table gives signed-in users nothing by default"
q "drop function public.tcp_future_fn(); drop sequence public.tcp_future_seq; drop table public.tcp_future_table;" >/dev/null

# ------------------------------------------------------------------ D
missing=$(q "select coalesce(string_agg(format('%I.%I', n.nspname, c.relname), ' '), '')
               from pg_class c join pg_namespace n on n.oid = c.relnamespace
              where n.nspname in ('public', 'tcp_private') and c.relkind in ('r', 'p')
                -- O = fires in ordinary operation, A = always. A replica-only (R)
                -- or disabled (D) trigger would not protect ordinary use.
                and not exists (select 1 from pg_trigger t where t.tgrelid = c.oid and (t.tgtype & 32) <> 0
                                  and t.tgenabled in ('O', 'A'))")
[ -z "$missing" ] || fail "D1 tables without a guard against emptying: $missing"
# The guards this migration creates fire in ordinary operation.
[ "$(q "select string_agg(distinct tgenabled::text, ',') from pg_trigger where tgname like '%_no_truncate'
         and tgfoid = 'tcp_private.guard_no_truncate()'::regprocedure")" = "O" ] || fail "D1b the new guards must be ordinary (O) triggers"
[ "$(q "select count(*) from pg_trigger where tgfoid = 'tcp_private.guard_no_truncate()'::regprocedure")" = "15" ] \
  || fail "D1c the migration should create exactly 15 guards"
for t in public.invoices public.payments public.invoice_lines public.invoice_notes public.customers public.staff \
         public.products tcp_private.number_counters; do
  refused "truncate $t cascade" "cannot be emptied all at once" "D2 the owner emptying $t"
done
before=$(q "select count(*) from public.products")
q "begin; set local session_replication_role = replica; truncate public.products cascade; rollback;" >/dev/null \
  || fail "D3 replica mode (restores) should still get past the guard"
[ "$(q "select count(*) from public.products")" = "$before" ] || fail "D4 the rolled-back check changed data"

# ------------------------------------------------------------------ E
for who in anon authenticated tcp_backup; do
  [ "$(q "select count(*) from pg_class c join pg_namespace n on n.oid = c.relnamespace
            where n.nspname in ('public', 'tcp_private') and c.relkind in ('r','p','v','m')
              and has_table_privilege('$who', c.oid, 'TRUNCATE')")" = "0" ] || fail "E1 $who can empty a table"
done
[ "$(q "select count(*) from pg_proc p join pg_namespace n on n.oid = p.pronamespace
          where n.nspname in ('public','tcp_private') and has_function_privilege('anon', p.oid, 'execute')")" = "1" ] \
  || fail "E2 the public should still run exactly one function (public_site_notice)"

# ------------------------------------------------------------------ F. the prepared removal
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
psql -X -q -v ON_ERROR_STOP=1 -d "$DB" -f "$HERE/rollback/20261201120000_service_role_hardening_remove.sql" >/dev/null \
  || fail "F1 the removal script failed"
[ -z "$(q "select proname from pg_proc where proname = 'guard_no_truncate'")" ] || fail "F2 the guard function is still there"
[ "$(q "select count(*) from pg_trigger t join pg_class c on c.oid = t.tgrelid where c.relname = 'invoices' and (t.tgtype & 32) <> 0")" = "0" ] \
  || fail "F3 invoices still has a guard against emptying"
# Exactly the eleven guards that existed before the migration remain, plus
# those later migrations add with their own guard functions
# (tcp_private.backup_start_log, 20261202170000).
# R1's four tables (20261207140000) and the publish settings (20261207190000)
# guard themselves too, like the catalogue's.
ORIGINAL="public.audit_log public.backup_events public.catalogue_draft_edits public.catalogue_releases public.credit_note_cancellations public.credit_note_lines public.credit_notes public.expense_categories public.money_accounts public.money_movements public.payment_accounts public.price_changes public.site_notice_changes tcp_private.backup_start_log tcp_private.feature_switch_changes tcp_private.feature_switches tcp_private.site_publish_settings"
guarded=$(q "select string_agg(format('%I.%I', n.nspname, c.relname), ' ' order by n.nspname, c.relname)
               from pg_class c join pg_namespace n on n.oid = c.relnamespace
              where n.nspname in ('public', 'tcp_private') and c.relkind in ('r', 'p')
                and exists (select 1 from pg_trigger t where t.tgrelid = c.oid and (t.tgtype & 32) <> 0)")
[ "$guarded" = "$ORIGINAL" ] || fail "F4 after the removal, the guarded tables should be exactly the original eleven: $guarded"
# The default grants are as they were: service_role back in postgres's defaults for public.
[ "$(q "select string_agg(distinct d.defaclobjtype::text, '' order by d.defaclobjtype::text)
          from pg_default_acl d join pg_namespace n on n.oid = d.defaclnamespace, aclexplode(d.defaclacl) a
         where n.nspname = 'public' and d.defaclrole = 'postgres'::regrole and a.grantee = 'service_role'::regrole
           and a.privilege_type in ('SELECT', 'USAGE', 'EXECUTE') ")" = "Sfr" ] \
  || fail "F5 the removal should put service_role back into the default grants for tables, sequences and functions"

echo "service_role hardening: all checks passed"
