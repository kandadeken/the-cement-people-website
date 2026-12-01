-- Receipts that add up on the page, and cancelled invoices that never count
-- as money owed (found while testing on tcp-test, 1 December 2026).
--   A. The tcp-test sequence again (TCP-INV-0009): a payment, its
--      correction, a payment, a part refund, the final payment, a credit
--      note, then a refund of the credit. Every receipt's credited_before is
--      right: 0 before the credit note, 1,280 after it.
--   B. Every receipt adds up:
--        invoice total - credited_before - paid_before - this = balance after
--      (refunds and corrections are negative amounts, so taking one away
--      raises the balance).
--   C. Receipts are frozen: cancelling the credit note later does not change
--      the earlier refund receipt; a payment recorded after the cancellation
--      shows no credit.
--   D. Cancelled invoices never count as owed: an overdue one, one whose
--      payment was corrected first, and one whose credit note was cancelled
--      first. Home's owed and counts, the overdue list and "in credit" leave
--      them out; each cancellation takes exactly its own balance off "owed".
--   E. Only staff can read a receipt (unchanged).
\set QUIET on
\set owner   '''11111111-1111-1111-1111-111111111111'''
\set finance '''33333333-3333-3333-3333-333333333333'''

set request.jwt.claim.sub = :owner;
set role authenticated;
select public.set_credit_notes_switch(true, 'Test 37', gen_random_uuid()) \gset
select (public.create_customer('0241234567', 'TEST checkpoint 1')).id as cust \gset

-- ------------------------------------------------ A. the tcp-test sequence
-- 5 rolls of binding wire at 60 + 25 bags at 110 = GH₵3,050.
select public.save_draft_invoice(null, :cust, 'kaemebre', null, null, null, 'Free delivery',
  '[{"kind":"product","product_id":1,"quantity":5,"unit_price":60},
    {"kind":"product","product_id":3,"quantity":25,"unit_price":110}]'::jsonb) as x \gset
select public.issue_invoice(:x) \gset
select id as x1 from public.invoice_lines where invoice_id = :x and position = 1 \gset
select id as x2 from public.invoice_lines where invoice_id = :x and position = 2 \gset

select (public.record_payment(:x, 2000, 'cash')).id as p1 \gset
select (public.correct_payment(p_payment_id => :p1, p_reason => 'part is for other products')).id as c1 \gset
select (public.record_payment(:x, 1500, 'cash')).id as p2 \gset
select (public.refund_payment(p_payment_id => :p2, p_amount => 500, p_method => 'cash', p_reason => 'had a problem')).id as r1 \gset
select (public.record_payment(:x, 2050, 'cash')).id as p3 \gset
select (public.issue_credit_note(p_invoice_id => :x,
  p_lines => format('[{"invoice_line_id":%s,"kind":"quantity","why":"not_supplied","quantity":3},
                      {"invoice_line_id":%s,"kind":"quantity","why":"not_supplied","quantity":10}]', :x1, :x2)::jsonb,
  p_reason => 'didnt arrive on time', p_request_id => gen_random_uuid())).id as cn \gset
select (public.refund_payment(p_payment_id => :p3, p_amount => 1280, p_method => 'cash', p_reason => 'credit note repayment')).id as r2 \gset

select tcp_test.ok((public.receipt_document(:p1) ->> 'credited_before')::numeric = 0, 'A: first payment, nothing credited yet');
select tcp_test.ok((public.receipt_document(:c1) ->> 'credited_before')::numeric = 0, 'A: correction, nothing credited');
select tcp_test.ok((public.receipt_document(:p2) ->> 'credited_before')::numeric = 0, 'A: second payment, nothing credited');
select tcp_test.ok((public.receipt_document(:r1) ->> 'credited_before')::numeric = 0, 'A: part refund, nothing credited');
select tcp_test.ok((public.receipt_document(:p3) ->> 'credited_before')::numeric = 0, 'A: final payment, nothing credited');
select tcp_test.ok((public.receipt_document(:r2) ->> 'credited_before')::numeric = 1280,
                   'A: refund after the credit note shows GH₵1,280 credited (TCP-RCT-0017)');
select tcp_test.ok((public.receipt_document(:r2) ->> 'paid_before')::numeric = 3050
                   and (public.receipt_document(:r2) ->> 'balance_after')::numeric = 0,
                   'A: that refund: paid before 3,050, balance after 0');
select tcp_test.ok((public.receipt_document(:p3) ->> 'balance_after')::numeric = 0
                   and (public.receipt_document(:r1) ->> 'balance_after')::numeric = 2050,
                   'A: balances as on the tcp-test receipts');
select tcp_test.ok((select status = 'paid' and balance = 0 and credited = 1280 and paid = 1770
                      from public.invoice_summary where id = :x), 'A: the invoice: value 1,770, paid 1,770, nothing owed');

-- ------------------------------------------------ B. every receipt adds up
-- Every receipt in this database, not only the ones above.
select tcp_test.ok(not exists (
  select 1 from public.payments p,
         lateral (select public.receipt_document(p.id) as d) r
   where (r.d -> 'invoice' ->> 'total')::numeric
         - (r.d ->> 'credited_before')::numeric
         - (r.d ->> 'paid_before')::numeric
         - (r.d ->> 'amount')::numeric
         <> (r.d ->> 'balance_after')::numeric),
  'B: on every receipt, total - credited - paid before - this = balance after');
select tcp_test.ok(not exists (
  select 1 from public.payments p
   where (public.receipt_document(p.id) ->> 'credited_before')::numeric < 0),
  'B: credited_before is never negative');
-- Every other key is exactly what the receipt held before this change.
select tcp_test.ok((select array_agg(k order by k) from jsonb_object_keys(public.receipt_document(:r2)) k)
  = (select array_agg(k order by k) from unnest(array[
          'amount','balance_after','credited_before','customer_note','internal_note','internal_note_chain',
          'invoice','kind','method','paid_before','paid_on','payments_before','reason','receipt_no',
          'recorded_at','recorded_by','reference','reverses_receipt_no']) k),
  'B: the receipt gains exactly one key');
select tcp_test.ok(not (public.receipt_document(:r2) -> 'invoice') ?| array['credited','credit_notes','balance','paid','status'],
  'B: the invoice part of a receipt still leaves out the moving figures');

-- ------------------------------------------------ C. receipts are frozen
select public.receipt_document(:r2) - 'internal_note_chain' as r2_before \gset
select public.cancel_credit_note(:cn, 'Goods arrived after all', gen_random_uuid()) \gset
select tcp_test.ok(public.receipt_document(:r2) - 'internal_note_chain' = :'r2_before'::jsonb,
                   'C: cancelling the credit note later leaves the refund receipt exactly as it was');
select tcp_test.ok((select balance from public.invoice_summary where id = :x) = 1280,
                   'C: with the credit gone, GH₵1,280 is owed again');
select (public.record_payment(:x, 1280, 'cash')).id as p4 \gset
select tcp_test.ok((public.receipt_document(:p4) ->> 'credited_before')::numeric = 0
                   and (public.receipt_document(:p4) ->> 'balance_after')::numeric = 0,
                   'C: a payment after the cancellation shows no credit and settles the invoice');

-- ------------------------------------------------ D. cancelled is never owed
-- Four GH₵1,100 invoices (10 bags at 110), one left owing for comparison.
select public.save_draft_invoice(null, :cust, null, null, null, current_date - 5, null,
  '[{"kind":"product","product_id":3,"quantity":10,"unit_price":110}]'::jsonb) as y_overdue \gset
select public.save_draft_invoice(null, :cust, null, null, null, current_date + 30, null,
  '[{"kind":"product","product_id":3,"quantity":10,"unit_price":110}]'::jsonb) as y_corrected \gset
select public.save_draft_invoice(null, :cust, null, null, null, current_date + 30, null,
  '[{"kind":"product","product_id":3,"quantity":10,"unit_price":110}]'::jsonb) as y_credited \gset
select public.save_draft_invoice(null, :cust, null, null, null, current_date + 30, null,
  '[{"kind":"product","product_id":3,"quantity":10,"unit_price":110}]'::jsonb) as y_open \gset
select public.issue_invoice(:y_overdue), public.issue_invoice(:y_corrected),
       public.issue_invoice(:y_credited), public.issue_invoice(:y_open) \gset
select (public.record_payment(:y_corrected, 400, 'cash')).id as yp \gset
select id as yl from public.invoice_lines where invoice_id = :y_credited and position = 1 \gset
select (public.issue_credit_note(p_invoice_id => :y_credited,
  p_lines => format('[{"invoice_line_id":%s,"kind":"quantity","why":"returned","quantity":2}]', :yl)::jsonb,
  p_reason => 'Two bags back', p_request_id => gen_random_uuid())).id as ycn \gset

select owed as owed0 from public.back_office_home \gset
select tcp_test.ok(:owed0 = 1100 + 700 + 880 + 1100, 'D: before: 1,100 overdue + 700 part paid + 880 after credit + 1,100 open');

select public.cancel_invoice(:y_overdue, 'Raised in error') \gset
select owed as owed1 from public.back_office_home \gset
select tcp_test.ok(:owed1 = :owed0 - 1100, 'D: cancelling the overdue invoice takes exactly its GH₵1,100 off owed');

select public.correct_payment(p_payment_id => :yp, p_reason => 'Wrong invoice') \gset
select public.cancel_invoice(:y_corrected, 'Customer cancelled the order') \gset
select owed as owed2 from public.back_office_home \gset
select tcp_test.ok(:owed2 = :owed1 - 700, 'D: the corrected-then-cancelled invoice leaves owed (its 700 owed, not 1,100)');

select public.cancel_credit_note(:ycn, 'Bags not returned', gen_random_uuid()) \gset
select public.cancel_invoice(:y_credited, 'Order replaced') \gset
select owed as owed3 from public.back_office_home \gset
select tcp_test.ok(:owed3 = 1100, 'D: only the open invoice is left owing');

select tcp_test.ok(not exists (select 1 from public.overdue_invoices
                                where id in (:y_overdue, :y_corrected, :y_credited)),
                   'D: no cancelled invoice on the overdue list (even one past its pay-by date)');
select tcp_test.ok((select overdue = 0 and unpaid = 1 and part_paid = 0 and in_credit = 0 and in_credit_count = 0
                      from public.back_office_home), 'D: Home counts: only the open invoice, nothing overdue or in credit');
select tcp_test.ok((select bool_and(status = 'cancelled') from public.invoice_summary
                     where id in (:y_overdue, :y_corrected, :y_credited)),
                   'D: each cancelled invoice has the status cancelled, whatever its figures');
select tcp_test.ok((select owed from public.back_office_home) =
                   (select coalesce(sum(balance), 0) from public.invoice_list
                     where status in ('unpaid', 'part_paid', 'overdue')),
                   'D: Home owed equals the owing rows of the Invoices list');
select tcp_test.ok(not exists (select 1 from public.invoice_list
                                where state = 'cancelled' and status <> 'cancelled'),
                   'D: the Invoices list never shows a cancelled invoice as owing');

reset role;

-- ------------------------------------------------ E. who can read a receipt
set request.jwt.claim.sub = '44444444-4444-4444-4444-444444444444';  -- not staff
set role authenticated;
select tcp_test.fails(format($$select public.receipt_document(%s)$$, :r2), 'only TCP staff');
reset role;
