#!/usr/bin/env bash
# =============================================================================
# R1 money accounts: existing records, the prepared removal, and saves at the
# same moment.
#
#   1. With R1 removed, receipts of every kind are made (cash dated earlier
#      and today, MoMo with references, a correction, a refund). Their
#      invoice and receipt documents, summaries, Home, the payments rows and
#      the backup check figures are fingerprinted. Applying R1 changes none of
#      it, links every receipt to the account of its method, and opens each
#      account on its earliest receipt with GH₵0, so the balance is exactly
#      what was recorded. Removing R1 changes none of it either, and puts
#      R0's rules back.
#   2. The removal refuses, changing nothing, when two live payments of one
#      method share a reference (possible in R1 across two accounts of one
#      kind) and when any money movement exists.
#   3. At the same moment: two transfers out of one account both land; the
#      same expense or transfer request sent twice is recorded once; two
#      reversals of one movement: one wins; one MoMo reference saved on two
#      invoices: one wins.
# =============================================================================
set -euo pipefail
DB="${TCP_TEST_DB:?run this through run-tests.sh}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OWNER="11111111-1111-1111-1111-111111111111"
FINANCE="33333333-3333-3333-3333-333333333333"
MIGRATION="$HERE/migrations/20261207140000_r1_money_accounts.sql"
REMOVE="$HERE/rollback/20261207140000_r1_money_accounts_remove.sql"
PSQL=(psql -X -q -t -A -v ON_ERROR_STOP=1 --no-psqlrc -d "$DB")
fail() { echo "TEST FAILED: $1"; exit 1; }
as() { echo "set request.jwt.claim.sub = '${2:-$OWNER}'; set role authenticated;"; }
q() { "${PSQL[@]}" -c "$1"; }
run() { "${PSQL[@]}" -c "$(as)" -c "$1"; }
fin() { "${PSQL[@]}" -c "$(as x "$FINANCE")" -c "$1"; }
has_r1() { q "select count(*) from pg_class where relname = 'money_accounts'"; }
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT

# ---------------------------------------------- 1. existing records unchanged
"${PSQL[@]}" -f "$REMOVE" >/dev/null
[ "$(has_r1)" = "0" ] || fail "1: the removal should drop R1's tables"
[ "$(q "select count(*) from pg_trigger where tgname = 'payments_link_account'")" = "0" ] || fail "1: the link trigger should go"
run "select public.create_customer('0241234567', 'Ama Mensah');" >/dev/null
L='[{"kind":"product","product_id":3,"quantity":50}]'
inv() { local d; d=$(run "select public.save_draft_invoice(null, 1, 'Kasoa', null, null, current_date + 30, null, '$L'::jsonb);")
        run "select public.issue_invoice($d);" >/dev/null; echo "$d"; }
I1=$(inv); I2=$(inv); I3=$(inv); I4=$(inv)
run "select public.record_payment($I1, 300, 'cash', null, current_date - 6);" >/dev/null
run "select public.record_payment($I1, 200, 'mobile_money', 'MP 777', current_date - 4);" >/dev/null
P3=$(run "select (public.record_payment($I2, 400, 'cash')).id;")
run "select public.correct_payment($P3, 'Wrong invoice');" >/dev/null
P4=$(run "select (public.record_payment($I3, 500, 'mobile_money', 'MP-888', current_date - 1)).id;")
run "select public.refund_payment($P4, 50, 'cash', 'Short');" >/dev/null
# R0 still holds without R1: no bank transfers.
if run "select public.record_payment($I4, 10, 'bank_transfer', 'GCB-1');" >/dev/null 2>&1; then
  fail "1: with R1 removed, R0 should still refuse bank transfers"; fi
INVOICES="$I1 $I2 $I3 $I4"
fingerprint() {
  for i in $INVOICES; do run "select 'inv $i ' || public.invoice_document($i)::text;"; done
  for p in $(q "select string_agg(id::text, ' ' order by id) from public.payments"); do
    run "select 'rct $p ' || public.receipt_document($p)::text;"; done
  run "select 'sum ' || string_agg(format('%s %s %s %s', id, total, paid, status), ' | ' order by id) from public.invoice_summary;"
  run "select 'home ' || (select format('%s %s %s %s', owed, unpaid, part_paid, overdue) from public.back_office_home);"
  q "select 'rows ' || md5(string_agg(t::text, '|' order by t.id)) from public.payments t;"
  q "select 'figs ' || (f -> 'invoices')::text || (f -> 'payments')::text || (f -> 'credit_notes')::text
       from (select tcp_private.backup_figures() f) x;"
}
fingerprint > "$TMP/before"
[ "$(grep -c '^rct ' "$TMP/before")" = "6" ] || fail "1: expected 6 receipts"
"${PSQL[@]}" --single-transaction -f "$MIGRATION" >/dev/null
[ "$(has_r1)" = "1" ] || fail "1: R1 should add its tables"
fingerprint > "$TMP/after"
diff -q "$TMP/before" "$TMP/after" >/dev/null || { diff "$TMP/before" "$TMP/after" | head -4; fail "1: R1 changed existing records"; }
# Every receipt linked, by method.
[ "$(q "select count(*) from public.payments p left join public.payment_accounts pa on pa.payment_id = p.id
         left join public.money_accounts a on a.id = pa.account_id
        where a.id is null or a.kind <> case p.method when 'bank_transfer' then 'bank' else p.method end")" = "0" ] \
  || fail "1: every receipt should be linked to the account of its method"
[ "$(q "select count(*) from public.payment_accounts")" = "6" ] || fail "1: six links, one per receipt"
# Opened on the earliest receipt with GH₵0: the balance is what was recorded.
[ "$(q "select opened_on = current_date - 6 and opening_balance = 0 from public.money_accounts where name = 'Depot cash box'")" = "t" ] \
  || fail "1: the cash box should open on its earliest receipt with GH₵0"
[ "$(q "select opened_on = current_date - 4 from public.money_accounts where name = 'MTN MoMo wallet'")" = "t" ] \
  || fail "1: the MoMo wallet should open on its earliest receipt"
CASH=$(fin "select book_balance from public.account_position() where name = 'Depot cash box';")
MOMO=$(fin "select book_balance from public.account_position() where name = 'MTN MoMo wallet';")
[ "$CASH" = "$(q "select sum(amount) from public.payments where method = 'cash'")" ] || fail "1: cash balance $CASH should equal the cash recorded"
[ "$CASH" = "250.00" ] || fail "1: cash = 300 + 400 - 400 correction - 50 refund = 250, got $CASH"
[ "$MOMO" = "700.00" ] || fail "1: MoMo = 200 + 500 = 700, got $MOMO"
# Removing it again changes nothing either, and R0 is back.
"${PSQL[@]}" -f "$REMOVE" >/dev/null
fingerprint > "$TMP/removed"
diff -q "$TMP/before" "$TMP/removed" >/dev/null || fail "1: the removal changed existing records"
[ "$(q "select pg_get_functiondef('tcp_private.check_new_payment()'::regprocedure) like '%p.method = new.method%'")" = "t" ] \
  || fail "1: the removal should put R0's per-method check back"
[ "$(q "select tcp_private.bank_receipts_allowed()")" = "f" ] || fail "1: R0's switch should be back, off"
"${PSQL[@]}" --single-transaction -f "$MIGRATION" >/dev/null

# ---------------------------------------------- 2. when the removal refuses
# Two MoMo accounts in turn: the same reference is allowed on each (R1's
# rule is per account), but R0's per-method rule could not come back.
W1=$(q "select id from public.money_accounts where name = 'MTN MoMo wallet'")
run "select public.close_money_account($W1, 'Test: replaced by a new wallet');" >/dev/null
[ "$(q "select status from public.money_accounts where id = $W1")" = "closed" ] || fail "2: the first wallet should be closed"
W2=$(run "select (public.add_money_account('Second wallet', 'mobile_money', 'MTN')).id;")
run "select public.activate_money_account($W2, current_date, 0);" >/dev/null
C1=$(run "select (public.record_payment($I4, 15, 'mobile_money', 'mp -888')).id;")
C1_NO=$(q "select receipt_no from public.payments where id = $C1")
P4_NO=$(q "select receipt_no from public.payments where id = $P4")
if out=$("${PSQL[@]}" -f "$REMOVE" 2>&1); then fail "2: the removal should refuse when a reference is on two accounts of one kind"; fi
echo "$out" | grep -q "share a reference" || fail "2: the removal should say why: $out"
echo "$out" | grep -q "$C1_NO" && echo "$out" | grep -q "$P4_NO" || fail "2: the removal should name both receipts: $out"
[ "$(has_r1)" = "1" ] || fail "2: a refused removal must change nothing"
run "select public.correct_payment($C1, 'Test: clears the clash');" >/dev/null
# A movement: the removal refuses (it would be lost).
CASHID=$(q "select id from public.money_accounts where name = 'Depot cash box'")
fin "select public.record_expense($CASHID, $(q "select id from public.expense_categories where name = 'Fuel'"), 25);" >/dev/null
if out=$("${PSQL[@]}" -f "$REMOVE" 2>&1); then fail "2: the removal should refuse while a movement exists"; fi
echo "$out" | grep -q "money movements exist" || fail "2: the removal should say a movement would be lost: $out"
[ "$(has_r1)" = "1" ] || fail "2: a refused removal must change nothing"

# ---------------------------------------------- 3. at the same moment
# a. Two transfers out of one account: both land, four legs.
for n in 1 2; do
  ( fin "select pg_sleep(0.3); select public.record_transfer($CASHID, $W2, 1$n);" >/dev/null 2>&1 && echo ok ) &
done > "$TMP/race_a"; wait
[ "$(grep -c ok "$TMP/race_a" || true)" = "2" ] || fail "3a: both transfers should land"
[ "$(q "select count(*) from public.money_movements where kind like 'transfer%' and abs(amount) in (11, 12)")" = "4" ] \
  || fail "3a: two transfers = four legs"
# b. The same expense request twice: one row.
REQ="bbbbbbbb-0000-4000-8000-000000000001"
FUEL=$(q "select id from public.expense_categories where name = 'Fuel'")
for n in 1 2; do
  ( fin "select pg_sleep(0.3); select public.record_expense($CASHID, $FUEL, 7, null, null, null, '$REQ');" >/dev/null 2>&1 && echo ok ) &
done > "$TMP/race_b"; wait
[ "$(grep -c ok "$TMP/race_b" || true)" = "2" ] || fail "3b: both copies should get an answer"
[ "$(q "select count(*) from public.money_movements where request_id = '$REQ'")" = "1" ] || fail "3b: one expense, not two"
# c. The same transfer request twice: two legs, not four.
REQ="bbbbbbbb-0000-4000-8000-000000000002"
for n in 1 2; do
  ( fin "select pg_sleep(0.3); select public.record_transfer($W2, $CASHID, 9, null, null, null, '$REQ');" >/dev/null 2>&1 && echo ok ) &
done > "$TMP/race_c"; wait
[ "$(q "select count(*) from public.money_movements where request_id = '$REQ'")" = "2" ] || fail "3c: one transfer, two legs"
[ "$(q "select count(distinct transfer_id) from public.money_movements where request_id = '$REQ'")" = "1" ] \
  || fail "3c: the two legs belong to one transfer"
# d. Two reversals of one movement: one wins.
M=$(q "select id from public.money_movements where request_id = 'bbbbbbbb-0000-4000-8000-000000000001'")
for n in 1 2; do
  ( fin "select pg_sleep(0.3); select public.reverse_movement($M, 'Race $n');" >/dev/null 2>&1 && echo ok ) &
done > "$TMP/race_d"; wait
[ "$(grep -c ok "$TMP/race_d" || true)" = "1" ] || fail "3d: exactly one of two racing reversals should succeed"
[ "$(q "select count(*) from public.money_movements where reverses_movement_id = $M")" = "1" ] || fail "3d: reversed once"
# e. One MoMo reference on two invoices at once: one receipt. The first
#    save holds its transaction open for a second, so the second save
#    certainly arrives before the first is committed: only the lock on the
#    reference can make it wait and then see the first.
( "${PSQL[@]}" -c "begin; $(as) select public.record_payment($I1, 5, 'mobile_money', 'MPRACER1'); select pg_sleep(1); commit;" >/dev/null 2>&1 && echo ok ) > "$TMP/race_e1" &
( run "select pg_sleep(0.4); select public.record_payment($I3, 5, 'mobile_money', 'mp racer 1');" >/dev/null 2>&1 && echo ok ) > "$TMP/race_e2" &
wait
cat "$TMP/race_e1" "$TMP/race_e2" > "$TMP/race_e"
[ "$(cat "$TMP/race_e1")" = "ok" ] || fail "3e: the first save should succeed"
[ "$(grep -c ok "$TMP/race_e" || true)" = "1" ] || fail "3e: exactly one of two racing saves of one reference should succeed"
[ "$(q "select count(*) from public.payments where tcp_private.reference_key(reference) = 'mpracer1'")" = "1" ] \
  || fail "3e: the reference should be on exactly one receipt"
# Every receipt made in this test is linked; the balances still add up.
[ "$(q "select count(*) from public.payments p where not exists (select 1 from public.payment_accounts pa where pa.payment_id = p.id)")" = "0" ] \
  || fail "3: every receipt should be linked"
echo "ok"
