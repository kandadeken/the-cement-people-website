#!/usr/bin/env bash
# =============================================================================
# Existing records are unchanged by catalogue pull request 1, and the
# prepared full removal puts everything back (test 26's method).
#
# What it does
#   1. Builds a database as it was BEFORE the catalogue migration: every
#      earlier migration, the price list as it was loaded then, the test
#      staff.
#   2. Makes records of every kind there: a draft; unpaid, part paid, paid,
#      corrected, refunded and cancelled invoices; a credit note; notes. The
#      first publishing design has also queued its one request, as on
#      tcp-test.
#   3. Saves a fingerprint of everything: every invoice, receipt and credit
#      note document, every invoice_summary row, Home, a checksum of every
#      invoices, invoice_lines, payments and credit_notes row, every product
#      and publish request; plus the definitions and permissions of what the
#      migration replaces.
#   4. Applies the migration and checks every document, figure and row is
#      the same; the products' values are the same (with "listed" for
#      "published"); release 1 holds exactly those values; the old request
#      is retired with its old state kept.
#   5. Drafts and publishes changes, and checks nothing above moved: drafts
#      and releases never touch an invoice or a live price.
#   6. Runs the prepared removal and checks everything, definitions and
#      permissions included, is exactly as before the migration.
#   7. Applies the migration again, then pretends a release went live and
#      checks the removal refuses to run.
# =============================================================================
set -euo pipefail
DB="${TCP_TEST_DB:?run this through run-tests.sh}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OWNER="11111111-1111-1111-1111-111111111111"
PC="20261128120000"
OLD="${DB}_before_catalogue"
REMOVE="$HERE/rollback/${PC}_catalogue_pr1_remove.sql"
PSQL=(psql -X -q -t -A -v ON_ERROR_STOP=1 --no-psqlrc)
fail() { echo "TEST FAILED: $1"; exit 1; }
as() { echo "set request.jwt.claim.sub = '$OWNER'; set role authenticated;"; }
q() { "${PSQL[@]}" -d "$OLD" -c "$1"; }
run() { "${PSQL[@]}" -d "$OLD" -c "$(as)" -c "$1"; }
apply() { "${PSQL[@]}" -d "$OLD" -f "$HERE/migrations/${PC}_catalogue_pr1.sql" >/dev/null; }

# ---------------------------------------------- 1. the database before
createdb "$OLD"
trap 'dropdb --if-exists "$OLD" >/dev/null 2>&1 || true; rm -f /tmp/$OLD.*' EXIT
"${PSQL[@]}" -d "$OLD" -f "$HERE/tests/support/supabase_stub.sql" >/dev/null
for m in "$HERE"/migrations/*.sql; do
  [[ "$(basename "$m")" < "$PC" ]] && "${PSQL[@]}" -d "$OLD" -f "$m" >/dev/null
done
"${PSQL[@]}" -d "$OLD" -f "$HERE/tests/support/seed_before_catalogue.sql" >/dev/null
"${PSQL[@]}" -d "$OLD" -f "$HERE/tests/support/test_helpers.sql" >/dev/null
[ "$(q "select count(*) from pg_tables where tablename = 'catalogue_releases'")" = "0" ] || fail "the old database already has the catalogue"
[ "$(q "select count(*) from public.site_publish_requests where status = 'pending'")" = "1" ] || fail "expected the first design's one queued request"

# ---------------------------------------------- 2. records of every kind
run "select public.create_customer('0241234567', 'Ama Mensah');" >/dev/null
L='[{"kind":"product","product_id":3,"quantity":10},{"kind":"delivery","quantity":1,"unit_price":150,"description":"Delivery","unit":"trip"}]'
draft() { run "select public.save_draft_invoice(null, 1, 'Kasoa', null, null, current_date + 30, 'Customer note', '$L'::jsonb);"; }
issue() { run "select public.issue_invoice($1);" >/dev/null; }
pay() { run "select (public.record_payment(p_invoice_id => $1, p_amount => $2, p_method => 'cash', p_paid_on => current_date)).id;"; }
I1=$(draft)                                                  # draft
I2=$(draft); issue "$I2"                                     # unpaid
I3=$(draft); issue "$I3"; pay "$I3" 100 >/dev/null           # part paid
I4=$(draft); issue "$I4"; pay "$I4" 1250 >/dev/null          # paid
I5=$(draft); issue "$I5"; P5=$(pay "$I5" 300)
run "select public.correct_payment(p_payment_id => $P5, p_reason => 'Wrong amount');" >/dev/null           # corrected
I6=$(draft); issue "$I6"; P6=$(pay "$I6" 1250)
run "select public.refund_payment(p_payment_id => $P6, p_amount => 200, p_method => 'cash', p_reason => 'Short');" >/dev/null   # refunded
I7=$(draft); issue "$I7"; run "select public.cancel_invoice($I7, 'Changed mind');" >/dev/null                 # cancelled
I8=$(draft); issue "$I8"
run "select public.set_credit_notes_switch(true, 'Test', gen_random_uuid());" >/dev/null
LINE=$(q "select id from public.invoice_lines where invoice_id = $I8 and kind = 'product'")
run "select public.issue_credit_note(p_invoice_id => $I8, p_lines => '[{\"invoice_line_id\":$LINE,\"kind\":\"quantity\",\"why\":\"returned\",\"quantity\":2}]'::jsonb,
                                    p_reason => 'Two bags back', p_request_id => gen_random_uuid());" >/dev/null   # in credit
run "select public.add_invoice_note($I2, 'Customer will pay Friday');" >/dev/null
INVOICES="$I1 $I2 $I3 $I4 $I5 $I6 $I7 $I8"
RECEIPTS="$(q "select string_agg(id::text, ' ' order by id) from public.payments")"
CNS="$(q "select string_agg(id::text, ' ' order by id) from public.credit_notes")"

# ---------------------------------------------- 3. the fingerprint
docs() {
  for i in $INVOICES; do run "select 'inv $i ' || public.invoice_document($i)::text;"; done
  for p in $RECEIPTS; do run "select 'rct $p ' || public.receipt_document($p)::text;"; done
  for c in $CNS; do run "select 'cn $c ' || public.credit_note_document($c)::text;"; done
  run "select 'sum ' || string_agg(format('%s %s %s %s %s %s %s', id, invoice_no, total, credited, paid, balance, status), ' | ' order by id)
         from public.invoice_summary;"
  run "select 'home ' || (select format('%s %s %s %s %s %s', owed, unpaid, part_paid, overdue, drafts, in_credit) from public.back_office_home);"
  q "select 'rows ' || (select md5(string_agg(t::text, '|' order by t.id)) from public.invoices t)
               || ' ' || (select md5(string_agg(t::text, '|' order by t.id)) from public.invoice_lines t)
               || ' ' || (select md5(string_agg(t::text, '|' order by t.id)) from public.payments t)
               || ' ' || (select md5(string_agg(t::text, '|' order by t.id)) from public.credit_notes t);"
  # The products' own values, whatever the "published" column is called now.
  q "select 'prod ' || string_agg(format('%s %s %s %s %s %s %s %s %s', id, site_id, name, category, unit, current_price,
                                         coalesce(to_jsonb(p) -> 'listed', to_jsonb(p) -> 'published'), price_visible,
                                         price_updated_at), ' | ' order by id) from public.products p;"
}
reqs() { q "select 'req ' || string_agg(format('%s %s %s %s', id, requested_at, reason,
                                               coalesce(to_jsonb(r) ->> 'legacy_status', status)), ' | ' order by id)
              from public.site_publish_requests r where coalesce(to_jsonb(r) ->> 'release_id', '') = '';"; }
defs() {  # what the migration replaces, and the invoice functions that read products
  q "select 'view ' || c.relname || ' ' || md5(pg_get_viewdef(c.oid)) || ' ' || coalesce(c.relacl::text, '')
       from pg_class c where c.relnamespace = 'public'::regnamespace
        and c.relname in ('public_catalogue', 'site_price_status', 'invoice_summary', 'back_office_home') order by 1;"
  q "select 'func ' || p.oid::regprocedure::text || ' ' || md5(p.prosrc) || ' ' || coalesce(p.proacl::text, '')
       from pg_proc p where p.proname in ('save_product', 'claim_site_publish', 'finish_site_publish', 'queue_site_publish',
                                          'add_invoice_line', 'save_draft_invoice', 'invoice_document', 'issue_invoice')
       order by 1;"
  q "select 'trig ' || string_agg(tgname, ',' order by tgname) from pg_trigger where tgrelid = 'public.products'::regclass and not tgisinternal;"
  q "select 'cols ' || string_agg(attname, ',' order by attnum) from pg_attribute
      where attrelid = 'public.products'::regclass and attnum > 0 and not attisdropped;"
  q "select 'reqcols ' || string_agg(attname, ',' order by attnum) from pg_attribute
      where attrelid = 'public.site_publish_requests'::regclass and attnum > 0 and not attisdropped;"
  q "select 'reqcon ' || string_agg(pg_get_constraintdef(oid), ' ; ' order by conname) from pg_constraint
      where conrelid = 'public.site_publish_requests'::regclass;"
  q "select 'idx ' || string_agg(indexdef, ' ; ' order by indexname) from pg_indexes where tablename = 'site_publish_requests';"
  q "select 'state ' || count(*) || ' ' || coalesce((select relacl::text from pg_class where relname = 'site_catalogue_state'), '')
       from pg_policies where tablename = 'site_catalogue_state';"
  q "select 'objects ' || (select count(*) from pg_class where relname in ('categories', 'catalogue_releases', 'product_drafts',
              'category_drafts', 'catalogue_draft_edits', 'price_changes', 'site_live', 'site_notice', 'site_notice_changes',
              'backup_events', 'price_draft_edits'))
             || ' ' || (select count(*) from pg_proc where proname in ('catalogue_state', 'publish_release', 'website_status'));"
}
docs > "/tmp/$OLD.before"
reqs > "/tmp/$OLD.reqs"
defs > "/tmp/$OLD.defs"
[ "$(grep -c '^inv ' "/tmp/$OLD.before")" = "8" ] && [ "$(grep -c '^cn ' "/tmp/$OLD.before")" = "1" ] || fail "expected 8 invoices and 1 credit note"

# ---------------------------------------------- 4. apply the migration
apply
docs > "/tmp/$OLD.after"
if ! diff -q "/tmp/$OLD.before" "/tmp/$OLD.after" >/dev/null; then
  diff "/tmp/$OLD.before" "/tmp/$OLD.after" | head -6 | tr '\n' ' ' | cut -c1-1500
  fail "something changed after the migration (diff above)"
fi
reqs > "/tmp/$OLD.reqs2"
diff -q "/tmp/$OLD.reqs" "/tmp/$OLD.reqs2" >/dev/null || fail "the earlier publish request changed"
[ "$(q "select status || ' ' || legacy_status from public.site_publish_requests")" = "retired pending" ] || fail "the old request is not retired with its state kept"
[ "$(q "select count(*) from public.catalogue_releases")" = "1" ] || fail "expected release 1"
# Release 1 holds exactly the live values.
[ "$(q "select count(*) from public.products p join public.catalogue_releases r on r.release_no = 1
          join lateral jsonb_array_elements(r.catalogue -> 'products') x on x ->> 'site_id' = p.site_id
         where (x ->> 'price')::numeric = p.current_price and x ->> 'name' = p.name and x ->> 'unit' = p.unit
           and x ->> 'category' = p.category and (x ->> 'listed')::boolean = p.listed")" = "17" ] || fail "release 1 differs from the live values"

# ---------------------------------------------- 5. drafts and releases touch nothing
run "select public.draft_bulk_price_change(array[1, 2, 3, 4], 'amount', 10, 'Test', gen_random_uuid());" >/dev/null
run "select public.draft_product_change(3, 'availability', '\"unavailable\"', null, gen_random_uuid());" >/dev/null
run "select public.publish_release('Test', gen_random_uuid());" >/dev/null
run "select public.set_site_notice(true, 'Test notice', null, gen_random_uuid());" >/dev/null
docs > "/tmp/$OLD.after2"
if ! diff -q "/tmp/$OLD.before" "/tmp/$OLD.after2" >/dev/null; then
  diff "/tmp/$OLD.before" "/tmp/$OLD.after2" | head -6 | tr '\n' ' ' | cut -c1-1500
  fail "a draft or release changed a record (diff above)"
fi

# ---------------------------------------------- 6. the full removal
"${PSQL[@]}" -d "$OLD" -f "$REMOVE" >/dev/null || fail "the removal script failed"
docs > "/tmp/$OLD.removed"
diff -q "/tmp/$OLD.before" "/tmp/$OLD.removed" >/dev/null || fail "a figure, document or product differs after the removal"
reqs > "/tmp/$OLD.reqs3"
diff -q "/tmp/$OLD.reqs" "/tmp/$OLD.reqs3" >/dev/null || fail "the earlier publish request differs after the removal"
[ "$(q "select status from public.site_publish_requests")" = "pending" ] || fail "the old request did not get its state back"
defs > "/tmp/$OLD.defs2"
if ! diff -q "/tmp/$OLD.defs" "/tmp/$OLD.defs2" >/dev/null; then
  diff "/tmp/$OLD.defs" "/tmp/$OLD.defs2" | head -8 | tr '\n' ' ' | cut -c1-1800
  fail "a definition or permission differs after the removal (diff above)"
fi
# The database still works as before: the old way of changing a price.
run "select public.save_product('c1', 'Supacem 32.5R', 'Cement', '50 kg bag', 76);" >/dev/null || fail "save_product failed after the removal"
pay "$I2" 100 >/dev/null || fail "a payment failed after the removal"

# ---------------------------------------------- 7. never once a release went live
apply || fail "the migration could not be applied again after the removal"
q "select set_config('tcp.catalogue_confirm', 'on', false); update public.site_live set how = 'confirmed';" >/dev/null
if "${PSQL[@]}" -d "$OLD" -f "$REMOVE" >/dev/null 2>&1; then fail "the removal ran after a release went live"; fi
[ "$(q "select count(*) from public.catalogue_releases")" = "1" ] || fail "the refused removal changed something"

echo "existing records unchanged; removal checked"
