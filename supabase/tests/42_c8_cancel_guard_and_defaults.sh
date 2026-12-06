#!/usr/bin/env bash
# =============================================================================
# Checkpoint 8, first fixes (20261207090000_c8_cancel_guard_and_defaults.sql).
#
#   A. The invoices table itself refuses to cancel an invoice that still holds
#      money or has an active credit note, even for a change made straight in
#      the database as postgres (as in the Supabase SQL editor). Once the money
#      is refunded, or the credit note cancelled, it can be cancelled. A draft
#      can still be discarded. cancel_invoice() gives the same answers.
#   B. Anything new that a migration creates gives nothing to the public or to
#      signed-in users until the migration grants it: shown with a throwaway
#      table, sequence and function in each TCP schema (rolled back).
#   C. Every TCP table today: row security on; the public and signed-in users
#      can't write to any table or view; every view runs as the person asking
#      except the public price list; the public can only run the site notice.
#   D. The prepared removal puts the old guard back but keeps the closed
#      defaults, and the migration can be applied again.
# =============================================================================
set -euo pipefail
DB="${TCP_TEST_DB:?run this through run-tests.sh}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OWNER="11111111-1111-1111-1111-111111111111"
MIGRATION="$HERE/migrations/20261207090000_c8_cancel_guard_and_defaults.sql"
REMOVE="$HERE/rollback/20261207090000_c8_cancel_guard_and_defaults_remove.sql"
PSQL=(psql -X -q -t -A -v ON_ERROR_STOP=1 --no-psqlrc -d "$DB")
fail() { echo "TEST FAILED: $1"; exit 1; }
as() { echo "set request.jwt.claim.sub = '$OWNER'; set role authenticated;"; }
q() { "${PSQL[@]}" -c "$1"; }
run() { "${PSQL[@]}" -c "$(as)" -c "$1"; }
# Runs SQL as postgres inside a transaction that is always rolled back, and
# prints "ok" or the error message.
try_admin() {
  q "do \$\$ begin $1; raise exception 'tcp-ok'; exception when others then
       raise notice '%', case when sqlerrm = 'tcp-ok' then 'ok' else sqlerrm end; end \$\$;" 2>&1 \
    | sed -n 's/^NOTICE: *//p'
}
try_owner() {
  "${PSQL[@]}" -c "$(as)" -c "do \$\$ begin perform $1; raise exception 'tcp-ok'; exception when others then
       raise notice '%', case when sqlerrm = 'tcp-ok' then 'ok' else sqlerrm end; end \$\$;" 2>&1 \
    | sed -n 's/^NOTICE: *//p'
}

# ------------------------------------------------------------ A. cancel guard
run "select public.create_customer('0241234567', 'C8 test customer');" >/dev/null
CUST=$(q "select max(id) from public.customers")
L='[{"kind":"product","product_id":3,"quantity":10,"unit_price":110}]'
new_issued() { local d; d=$(run "select public.save_draft_invoice(null, $CUST, null, null, null, null, null, '$L'::jsonb);")
               run "select public.issue_invoice($d);" >/dev/null; echo "$d"; }

I1=$(new_issued)
P1=$(run "select (public.record_payment($I1, 100, 'cash')).id;")
CANCEL="update public.invoices set state = 'cancelled', cancelled_at = now(), cancel_reason = 'direct' where id = $I1"
out=$(try_admin "$CANCEL")
[[ "$out" == *"still holds GH₵ 100.00"* ]] || fail "A1 a direct cancel with money held must be refused, got: $out"
out=$(try_owner "public.cancel_invoice($I1, 'test')")
[[ "$out" == *"still holds GH₵ 100.00"* ]] || fail "A2 cancel_invoice must give the same answer, got: $out"
[ "$(q "select state from public.invoices where id = $I1")" = "issued" ] || fail "A3 the invoice must still be issued"

# Refunded in full: now it may be cancelled, either way.
run "select public.refund_payment($P1, 100, 'cash', 'Order called off');" >/dev/null
[ "$(try_admin "$CANCEL")" = "ok" ] || fail "A4 with the money refunded a direct cancel is allowed"
run "select public.cancel_invoice($I1, 'Order called off');" >/dev/null
[ "$(q "select state from public.invoices where id = $I1")" = "cancelled" ] || fail "A5 cancel_invoice works once refunded"

# A draft (never holds money) can still be discarded, both ways.
D=$(run "select public.save_draft_invoice(null, $CUST, null, null, null, null, null, '$L'::jsonb);")
[ "$(try_admin "update public.invoices set state = 'cancelled', cancelled_at = now(), cancel_reason = 'x' where id = $D")" = "ok" ] \
  || fail "A6 a draft can be cancelled directly"
run "select public.cancel_invoice($D, 'Not needed');" >/dev/null
[ "$(q "select state from public.invoices where id = $D")" = "cancelled" ] || fail "A7 a draft can be discarded"

# An active credit note: refused until the credit note is cancelled.
run "select public.set_credit_notes_switch(true, 'Test', gen_random_uuid());" >/dev/null
I2=$(new_issued)
LINE=$(q "select min(id) from public.invoice_lines where invoice_id = $I2")
CN=$(run "select (public.issue_credit_note(p_invoice_id => $I2,
          p_lines => '[{\"invoice_line_id\":$LINE,\"kind\":\"quantity\",\"why\":\"returned\",\"quantity\":2}]'::jsonb,
          p_reason => 'Two bags returned', p_request_id => gen_random_uuid())).id;")
CANCEL2="update public.invoices set state = 'cancelled', cancelled_at = now(), cancel_reason = 'direct' where id = $I2"
out=$(try_admin "$CANCEL2")
[[ "$out" == *"active credit notes"* ]] || fail "A8 a direct cancel with an active credit note must be refused, got: $out"
run "select public.cancel_credit_note($CN, 'Issued by mistake', gen_random_uuid());" >/dev/null
[ "$(try_admin "$CANCEL2")" = "ok" ] || fail "A9 once the credit note is cancelled the invoice may be cancelled"

# The other locks on issued invoices are unchanged.
out=$(try_admin "update public.invoices set due_date = current_date where id = $I2")
[[ "$out" == *"issued invoice is locked"* ]] || fail "A10 an issued invoice is still locked, got: $out"

# ------------------------------------------------------ B. new things are closed
for s in public tcp_private; do
  r=$(q "begin;
         create table $s.c8_probe (id int);
         create sequence $s.c8_probe_seq;
         create function $s.c8_probe_fn() returns int language sql as 'select 1';
         select string_agg(r || ':' || k, ',' order by r, k)
           from unnest(array['anon','authenticated']) r,
                unnest(array['select','insert','update','delete','truncate','references','trigger']) k
          where has_table_privilege(r, '$s.c8_probe', k);
         select string_agg(r, ',') from unnest(array['anon','authenticated']) r
          where has_sequence_privilege(r, '$s.c8_probe_seq', 'usage') or has_sequence_privilege(r, '$s.c8_probe_seq', 'select');
         select string_agg(r, ',') from unnest(array['anon','authenticated']) r
          where has_function_privilege(r, '$s.c8_probe_fn()', 'execute');
         select count(*) from information_schema.routine_privileges
          where routine_schema = '$s' and routine_name = 'c8_probe_fn' and grantee = 'PUBLIC';
         rollback;" | tr '\n' '|')
  [ "$r" = "|||0|" ] || fail "B a new table, sequence or function in $s must give nothing to anon or signed-in users (got: $r)"
done

# ------------------------------------------------------- C. every TCP table now
no_rls=$(q "select coalesce(string_agg(c.relname, ' '), '') from pg_class c join pg_namespace n on n.oid = c.relnamespace
            where n.nspname = 'public' and c.relkind in ('r','p') and not c.relrowsecurity")
[ -z "$no_rls" ] || fail "C1 every table in public must have row security on: $no_rls"
# tcp_private is TCP's back room: nobody outside may even read its tables.
private=$(q "select coalesce(string_agg(c.relname||':'||r, ' '), '')
               from pg_class c join pg_namespace n on n.oid = c.relnamespace, unnest(array['anon','authenticated']) r
              where n.nspname = 'tcp_private' and c.relkind in ('r','p','v','m')
                and has_table_privilege(r, c.oid, 'select,insert,update,delete,truncate,references,trigger')")
[ -z "$private" ] || fail "C1b the public and signed-in users must have no rights at all on tcp_private tables: $private"
writes=$(q "select coalesce(string_agg(n.nspname||'.'||c.relname||':'||r||':'||k, ' '), '')
              from pg_class c join pg_namespace n on n.oid = c.relnamespace,
                   unnest(array['anon','authenticated']) r,
                   unnest(array['insert','update','delete','truncate','references','trigger']) k
             where n.nspname in ('public','tcp_private') and c.relkind in ('r','p','v','m')
               and has_table_privilege(r, c.oid, k)")
[ -z "$writes" ] || fail "C2 the public and signed-in users must not write to any TCP table or view: $writes"
views=$(q "select coalesce(string_agg(c.relname, ' '), '') from pg_class c join pg_namespace n on n.oid = c.relnamespace
           where n.nspname in ('public','tcp_private') and c.relkind = 'v' and c.relname <> 'public_catalogue'
             and not coalesce('security_invoker=true' = any(c.reloptions), false)")
[ -z "$views" ] || fail "C3 every view except the public price list must run as the person asking: $views"
anon_fns=$(q "select coalesce(string_agg(p.proname, ' ' order by p.proname), '') from pg_proc p join pg_namespace n on n.oid = p.pronamespace
              where n.nspname in ('public','tcp_private') and has_function_privilege('anon', p.oid, 'execute')")
[ "$anon_fns" = "public_site_notice" ] || fail "C4 the public may only run public_site_notice, got: $anon_fns"

# ------------------------------------------------ D. the removal, then again
"${PSQL[@]}" -f "$REMOVE" >/dev/null
I3=$(new_issued)
run "select public.record_payment($I3, 50, 'cash');" >/dev/null
[ "$(try_admin "update public.invoices set state = 'cancelled', cancelled_at = now(), cancel_reason = 'x' where id = $I3")" = "ok" ] \
  || fail "D1 after the removal only cancel_invoice checks for money held (old behaviour)"
out=$(try_owner "public.cancel_invoice($I3, 'test')")
[[ "$out" == *"still holds GH₵ 50.00"* ]] || fail "D2 cancel_invoice still refuses after the removal, got: $out"
# Undoing the invoice fix keeps the closed defaults (the separate M1 fix).
r=$(q "begin; create function public.c8_probe_fn() returns int language sql as 'select 1';
       select count(*) from information_schema.routine_privileges
        where routine_schema = 'public' and routine_name = 'c8_probe_fn' and grantee in ('PUBLIC','anon','authenticated');
       create table public.c8_probe (id int);
       select has_table_privilege('authenticated', 'public.c8_probe', 'select,delete,truncate'); rollback;" | tr '\n' '|')
[ "$r" = "0|f|" ] || fail "D2b after the removal new functions and tables must still be closed (got: $r)"
"${PSQL[@]}" -f "$MIGRATION" >/dev/null
out=$(try_admin "update public.invoices set state = 'cancelled', cancelled_at = now(), cancel_reason = 'x' where id = $I3")
[[ "$out" == *"still holds GH₵ 50.00"* ]] || fail "D3 applied again, the guard is back, got: $out"

echo "ok - 42 Checkpoint 8 first fixes: cancel guard, closed defaults, removal"
