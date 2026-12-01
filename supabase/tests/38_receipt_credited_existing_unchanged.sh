#!/usr/bin/env bash
# =============================================================================
# The "credited_before" migration changes no existing record, and its
# prepared removal puts receipts back exactly as they were.
#
# What it does
#   1. Takes the test database (every migration applied) and runs the
#      removal, so receipts are as they were before this change.
#   2. Makes records of every kind: unpaid, part paid, paid, corrected,
#      refunded and cancelled invoices, a credit note with a refund after it,
#      and a cancelled credit note.
#   3. Saves a fingerprint: every invoice and receipt document, every
#      invoice_summary row, Home, a checksum of the invoices, invoice_lines,
#      payments and credit_notes rows, and receipt_document's permissions.
#   4. Applies the migration: every receipt is the same apart from the one
#      new key; everything else is identical; the permissions are the same.
#   5. Runs the removal again: everything is back exactly as in step 3.
# =============================================================================
set -euo pipefail
DB="${TCP_TEST_DB:?run this through run-tests.sh}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OWNER="11111111-1111-1111-1111-111111111111"
PC="20261201160000"
MIGRATION="$HERE/migrations/${PC}_receipt_credited_before.sql"
REMOVE="$HERE/rollback/${PC}_receipt_credited_before_remove.sql"
PSQL=(psql -X -q -t -A -v ON_ERROR_STOP=1 --no-psqlrc -d "$DB")
fail() { echo "TEST FAILED: $1"; exit 1; }
as() { echo "set request.jwt.claim.sub = '$OWNER'; set role authenticated;"; }
q() { "${PSQL[@]}" -c "$1"; }
run() { "${PSQL[@]}" -c "$(as)" -c "$1"; }
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT

# ---------------------------------------------- 1. receipts as before
acl_with="$(q "select coalesce(proacl::text, '') from pg_proc where proname = 'receipt_document'")"
"${PSQL[@]}" -f "$REMOVE" >/dev/null
[ "$(q "select coalesce(proacl::text, '') from pg_proc where proname = 'receipt_document'")" = "$acl_with" ] \
  || fail "the removal changed receipt_document's permissions"

# ---------------------------------------------- 2. records of every kind
run "select public.set_credit_notes_switch(true, 'Test 38', gen_random_uuid());" >/dev/null
run "select public.create_customer('0241234567', 'Ama Mensah');" >/dev/null
L='[{"kind":"product","product_id":3,"quantity":10},{"kind":"delivery","quantity":1,"unit_price":150,"description":"Delivery","unit":"trip"}]'
draft() { run "select public.save_draft_invoice(null, 1, 'Kasoa', null, null, current_date + 30, 'Customer note', '$L'::jsonb);"; }
issue() { run "select public.issue_invoice($1);" >/dev/null; }
pay() { run "select (public.record_payment(p_invoice_id => $1, p_amount => $2, p_method => 'cash', p_paid_on => current_date)).id;"; }
credit() { local line; line=$(q "select id from public.invoice_lines where invoice_id = $1 and kind = 'product'")
  run "select (public.issue_credit_note(p_invoice_id => $1, p_lines => '[{\"invoice_line_id\":$line,\"kind\":\"quantity\",\"why\":\"returned\",\"quantity\":$2}]'::jsonb,
               p_reason => 'Bags back', p_request_id => gen_random_uuid())).id;"; }
I1=$(draft); issue "$I1"                                     # unpaid
I2=$(draft); issue "$I2"; pay "$I2" 100 >/dev/null           # part paid
I3=$(draft); issue "$I3"; pay "$I3" 1250 >/dev/null          # paid
I4=$(draft); issue "$I4"; P4=$(pay "$I4" 300)
run "select public.correct_payment(p_payment_id => $P4, p_reason => 'Wrong amount');" >/dev/null           # corrected
I5=$(draft); issue "$I5"; P5=$(pay "$I5" 1250)
run "select public.refund_payment(p_payment_id => $P5, p_amount => 200, p_method => 'cash', p_reason => 'Short');" >/dev/null   # refunded
I6=$(draft); issue "$I6"; run "select public.cancel_invoice($I6, 'Changed mind');" >/dev/null                 # cancelled
I7=$(draft); issue "$I7"; P7=$(pay "$I7" 1250); credit "$I7" 2 >/dev/null                                  # credit, then refund
run "select public.refund_payment(p_payment_id => $P7, p_amount => 220, p_method => 'cash', p_reason => 'Credit repaid');" >/dev/null
I8=$(draft); issue "$I8"; C8=$(credit "$I8" 3)                                                               # credit cancelled
run "select public.cancel_credit_note($C8, 'Not returned', gen_random_uuid());" >/dev/null
pay "$I8" 500 >/dev/null
INVOICES="$I1 $I2 $I3 $I4 $I5 $I6 $I7 $I8"
RECEIPTS="$(q "select string_agg(id::text, ' ' order by id) from public.payments")"

# ---------------------------------------------- 3. the fingerprint
# $1 = "strip" leaves the new key out of receipts, to compare the rest.
docs() {
  local drop=""; [ "${1:-}" = "strip" ] && drop=" - 'credited_before'"
  for i in $INVOICES; do run "select 'inv $i ' || public.invoice_document($i)::text;"; done
  for p in $RECEIPTS; do run "select 'rct $p ' || (public.receipt_document($p)$drop)::text;"; done
  run "select 'sum ' || string_agg(format('%s %s %s %s %s %s %s', id, invoice_no, total, credited, paid, balance, status), ' | ' order by id)
         from public.invoice_summary;"
  run "select 'home ' || (select format('%s %s %s %s %s %s', owed, unpaid, part_paid, overdue, drafts, in_credit) from public.back_office_home);"
  q "select 'rows ' || (select md5(string_agg(t::text, '|' order by t.id)) from public.invoices t)
               || ' ' || (select md5(string_agg(t::text, '|' order by t.id)) from public.invoice_lines t)
               || ' ' || (select md5(string_agg(t::text, '|' order by t.id)) from public.payments t)
               || ' ' || (select md5(string_agg(t::text, '|' order by t.id)) from public.credit_notes t);"
  q "select 'acl ' || coalesce(proacl::text, '') from pg_proc where proname = 'receipt_document';"
}
docs > "$TMP/before"
[ "$(grep -c '^rct ' "$TMP/before")" -ge 7 ] || fail "expected at least 7 receipts"
grep -q credited_before "$TMP/before" && fail "before the migration, no receipt should have credited_before"

# ---------------------------------------------- 4. apply the migration
"${PSQL[@]}" -f "$MIGRATION" >/dev/null
docs strip > "$TMP/after"
if ! diff -q "$TMP/before" "$TMP/after" >/dev/null; then
  diff "$TMP/before" "$TMP/after" | head -6 | tr '\n' ' ' | cut -c1-1500
  fail "something other than the new key changed (diff above)"
fi
[ "$(docs | grep -c '"credited_before"')" -eq "$(echo "$RECEIPTS" | wc -w)" ] || fail "every receipt should now have credited_before"
# The refund after I7's credit note (2 bags at 110 = 220) shows it.
R7="$(q "select max(id) from public.payments where invoice_id = $I7")"
[ "$(run "select public.receipt_document($R7) ->> 'credited_before';")" = "220.00" ] || fail "the refund after the credit note should show 220.00 credited"
# I8's later payment: its credit note was cancelled first, so none.
R8="$(q "select max(id) from public.payments where invoice_id = $I8")"
[ "$(run "select public.receipt_document($R8) ->> 'credited_before';")" = "0.00" ] || fail "a cancelled credit note should not show on a later receipt"

# ---------------------------------------------- 5. the removal
"${PSQL[@]}" -f "$REMOVE" >/dev/null
docs > "$TMP/removed"
diff -q "$TMP/before" "$TMP/removed" >/dev/null || fail "after the removal, receipts are not exactly as before"
echo "ok"
