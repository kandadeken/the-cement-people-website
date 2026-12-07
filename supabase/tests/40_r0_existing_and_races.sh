#!/usr/bin/env bash
# =============================================================================
# R0 payment references: existing records, history that already breaks the
# rule, the prepared removal, and two saves at the same moment.
#
#   1. With R0 removed, records of every kind are made (MoMo with and without
#      a reference, bank transfers, cash, a correction, a refund). Their
#      invoice and receipt documents, summaries, Home and the payments rows
#      are fingerprinted. Applying R0 changes none of it; removing it again
#      changes none of it.
#   2. Two live MoMo payments already sharing a reference: R0 stops with a
#      list naming them and adds nothing (no check left behind). If one of
#      the two was corrected, R0 applies.
#   3. The same new MoMo reference saved on two invoices at the same moment:
#      exactly one is recorded.
# =============================================================================
set -euo pipefail
DB="${TCP_TEST_DB:?run this through run-tests.sh}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OWNER="11111111-1111-1111-1111-111111111111"
MIGRATION="$HERE/migrations/20261201200000_r0_payment_references.sql"
REMOVE="$HERE/rollback/20261201200000_r0_payment_references_remove.sql"
PSQL=(psql -X -q -t -A -v ON_ERROR_STOP=1 --no-psqlrc -d "$DB")
fail() { echo "TEST FAILED: $1"; exit 1; }
as() { echo "set request.jwt.claim.sub = '$OWNER'; set role authenticated;"; }
q() { "${PSQL[@]}" -c "$1"; }
run() { "${PSQL[@]}" -c "$(as)" -c "$1"; }
has_check() { q "select count(*) from pg_trigger where tgname = 'payments_check_new'"; }
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT

# ---------------------------------------------- 1. existing records unchanged
# R1 (money accounts) builds on R0, so it is removed first, with its own
# prepared removal; this test is about R0 on its own.
"${PSQL[@]}" -f "$HERE/rollback/20261207140000_r1_money_accounts_remove.sql" >/dev/null
"${PSQL[@]}" -f "$REMOVE" >/dev/null
[ "$(has_check)" = "0" ] || fail "the removal should leave no check"
run "select public.create_customer('0241234567', 'Ama Mensah');" >/dev/null
L='[{"kind":"product","product_id":3,"quantity":20}]'
inv() { local d; d=$(run "select public.save_draft_invoice(null, 1, 'Kasoa', null, null, current_date + 30, null, '$L'::jsonb);")
        run "select public.issue_invoice($d);" >/dev/null; echo "$d"; }
I1=$(inv); I2=$(inv); I3=$(inv); I4=$(inv)
run "select public.record_payment($I1, 100, 'mobile_money');" >/dev/null                 # no reference (allowed before R0)
run "select public.record_payment($I1, 200, 'mobile_money', 'MP 777');" >/dev/null
run "select public.record_payment($I2, 300, 'bank_transfer', 'GCB-1');" >/dev/null       # bank (allowed before R0)
P3=$(run "select (public.record_payment($I3, 400, 'cash')).id;")
run "select public.correct_payment($P3, 'Wrong invoice');" >/dev/null
P4=$(run "select (public.record_payment($I4, 500, 'mobile_money', 'MP-888')).id;")
run "select public.refund_payment($P4, 50, 'bank_transfer', 'Short', 'GCB-R');" >/dev/null # bank refund (allowed before R0)
INVOICES="$I1 $I2 $I3 $I4"
fingerprint() {
  for i in $INVOICES; do run "select 'inv $i ' || public.invoice_document($i)::text;"; done
  for p in $(q "select string_agg(id::text, ' ' order by id) from public.payments"); do
    run "select 'rct $p ' || public.receipt_document($p)::text;"; done
  run "select 'sum ' || string_agg(format('%s %s %s %s', id, total, paid, status), ' | ' order by id) from public.invoice_summary;"
  run "select 'home ' || (select format('%s %s %s %s', owed, unpaid, part_paid, overdue) from public.back_office_home);"
  q "select 'rows ' || md5(string_agg(t::text, '|' order by t.id)) from public.payments t;"
}
fingerprint > "$TMP/before"
[ "$(grep -c '^rct ' "$TMP/before")" = "7" ] || fail "expected 7 receipts"
"${PSQL[@]}" --single-transaction -f "$MIGRATION" >/dev/null
[ "$(has_check)" = "1" ] || fail "R0 should add its check"
fingerprint > "$TMP/after"
diff -q "$TMP/before" "$TMP/after" >/dev/null || { diff "$TMP/before" "$TMP/after" | head -4; fail "R0 changed existing records"; }
"${PSQL[@]}" -f "$REMOVE" >/dev/null
fingerprint > "$TMP/removed"
diff -q "$TMP/before" "$TMP/removed" >/dev/null || fail "the removal changed existing records"

# ---------------------------------------------- 2. history that breaks the rule
D1=$(run "select (public.record_payment($I2, 10, 'mobile_money', 'MPDUP')).id;")
D2=$(run "select (public.record_payment($I3, 20, 'mobile_money', 'mp dup')).id;")
D1_NO=$(q "select receipt_no from public.payments where id = $D1")
D2_NO=$(q "select receipt_no from public.payments where id = $D2")
if out=$("${PSQL[@]}" --single-transaction -f "$MIGRATION" 2>&1); then fail "R0 should stop when live payments share a reference"; fi
echo "$out" | grep -q "R0 stopped" || fail "R0 should explain why it stopped: $out"
echo "$out" | grep -q "$D1_NO" && echo "$out" | grep -q "$D2_NO" || fail "R0 should name both receipts: $out"
[ "$(has_check)" = "0" ] || fail "a stopped R0 must leave nothing behind"
# Once one of the two is corrected (it was recorded wrongly), R0 applies.
run "select public.correct_payment($D2, 'Typed the reference of another payment');" >/dev/null
"${PSQL[@]}" --single-transaction -f "$MIGRATION" >/dev/null || fail "R0 should apply once the clash is corrected"
[ "$(has_check)" = "1" ] || fail "R0 should now be in place"

# ---------------------------------------------- 3. two saves at the same moment
for i in "$I1" "$I4"; do
  ( run "select pg_sleep(0.3); select public.record_payment($i, 5, 'mobile_money', 'MP-RACE');" >/dev/null 2>&1 && echo ok ) &
done > "$TMP/race"; wait
[ "$(grep -c ok "$TMP/race" || true)" = "1" ] || fail "exactly one of two racing saves of one reference should succeed"
[ "$(q "select count(*) from public.payments where tcp_private.reference_key(reference) = 'mp-race'")" = "1" ] \
  || fail "the reference should be on exactly one receipt"
echo "ok"
