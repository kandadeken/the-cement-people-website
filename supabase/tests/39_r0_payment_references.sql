-- R0 (Checkpoint 7): payment references and no bank transfers yet.
--   A. MoMo and bank payments need a reference; cash does not.
--   B. One live payment per reference, per method (spaces and case
--      ignored); a correction copying it is fine; each correction frees the
--      reference for the next payment, so at most one live payment ever
--      carries it.
--   C. No new bank-transfer payment or bank refund while no business bank
--      account is active; correcting an old bank receipt still works.
--   D. The rule is in the database: it holds whichever function writes.
--   E. Nobody can call the new helper functions directly.
\set QUIET on
\set sales   '''22222222-2222-2222-2222-222222222222'''
\set finance '''33333333-3333-3333-3333-333333333333'''

set request.jwt.claim.sub = :sales;
set role authenticated;
select (public.create_customer('0241234567', 'R0 test customer')).id as cust \gset
select public.save_draft_invoice(null, :cust, null, null, null, null, null,
  '[{"kind":"product","product_id":3,"quantity":100,"unit_price":110}]'::jsonb) as inv \gset
select public.issue_invoice(:inv) \gset

-- ------------------------------------------------ A. references required
select tcp_test.fails(format($$select public.record_payment(%s, 100, 'mobile_money')$$, :inv),
                      'Enter the MoMo transaction ID');
select tcp_test.fails(format($$select public.record_payment(%s, 100, 'mobile_money', '   ')$$, :inv),
                      'Enter the MoMo transaction ID');
select tcp_test.ok((public.record_payment(:inv, 100, 'cash')).id is not null, 'A: cash needs no reference');
select tcp_test.ok((select count(*) from public.payments where invoice_id = :inv) = 1,
                   'A: the refused MoMo receipts recorded nothing (no receipt number used)');

-- ------------------------------------------------ B. one reference, one payment
select (public.record_payment(:inv, 200, 'mobile_money', 'MP24 1201')).id as m1 \gset
select tcp_test.fails(format($$select public.record_payment(%s, 300, 'mobile_money', 'mp241201')$$, :inv),
                      'already on receipt');
select tcp_test.fails(format($$select public.record_payment(%s, 300, 'mobile_money', ' MP241201 ')$$, :inv),
                      'already on receipt');
select (public.record_payment(:inv, 300, 'mobile_money', 'MP241202')).id as m2 \gset
select tcp_test.ok(:m2 is not null, 'B: a different reference is fine');
-- A correction copies the reference: not a second use.
reset role;
set request.jwt.claim.sub = :finance;
set role authenticated;
select (public.correct_payment(:m1, 'Typed 200, customer sent 250')).id as c1 \gset
reset role;
set request.jwt.claim.sub = :sales;
set role authenticated;
select tcp_test.ok((select reference from public.payments where id = :c1) = 'MP24 1201',
                   'B: the correction carries the original reference');
-- The payment was recorded wrongly, so the right one may use the same MoMo ID ...
select (public.record_payment(:inv, 250, 'mobile_money', 'MP241201')).id as m1b \gset
select tcp_test.ok(:m1b is not null, 'B: after a correction, the right payment can use the same MoMo ID');
-- ... while it is live, nobody else can.
select tcp_test.fails(format($$select public.record_payment(%s, 250, 'mobile_money', 'MP241201')$$, :inv),
                      'already on receipt');
-- If the replacement is corrected too, the reference is free again: the rule
-- is one LIVE payment per reference, not a count of uses.
reset role;
set request.jwt.claim.sub = :finance;
set role authenticated;
select public.correct_payment(:m1b, 'Wrong invoice as well') \gset
reset role;
set request.jwt.claim.sub = :sales;
set role authenticated;
select (public.record_payment(:inv, 260, 'mobile_money', 'mp 241201')).id as m1c \gset
select tcp_test.ok(:m1c is not null, 'B: corrected twice, the third payment may use it');
select tcp_test.fails(format($$select public.record_payment(%s, 260, 'mobile_money', 'MP241201')$$, :inv),
                      'already on receipt');
reset role;   -- the helper is private: count as the database owner
select tcp_test.ok((select count(*) from public.payments p
                     where p.kind = 'payment' and tcp_private.reference_key(p.reference) = 'mp241201'
                       and not exists (select 1 from public.payments c
                                        where c.reverses_payment_id = p.id and c.kind = 'correction')) = 1,
                   'B: exactly one live payment carries the reference');
set request.jwt.claim.sub = :sales;
set role authenticated;
-- A refund's reference is its own, never checked against payments.
reset role;
set request.jwt.claim.sub = :finance;
set role authenticated;
select tcp_test.ok((public.refund_payment(:m2, 10, 'mobile_money', 'Over-delivery', 'MP241202')).id is not null,
                   'B: a MoMo refund may carry any reference');
reset role;

-- ------------------------------------------------ C. no bank transfers yet
set request.jwt.claim.sub = :sales;
set role authenticated;
select tcp_test.fails(format($$select public.record_payment(%s, 100, 'bank_transfer', 'GCB-1')$$, :inv),
                      'business bank account is not set up');
reset role;
-- An OLD bank receipt, from before (made with the switch on, as R1 will do
-- when the new account is active), then the switch off again.
create or replace function tcp_private.bank_receipts_allowed() returns boolean
  language sql stable set search_path = '' as $$ select true $$;
set request.jwt.claim.sub = :sales;
set role authenticated;
select (public.record_payment(:inv, 400, 'bank_transfer', 'GCB-OLD-1')).id as b1 \gset
select (public.record_payment(:inv, 120, 'bank_transfer', 'GCB-OLD-2')).id as b2 \gset
select tcp_test.fails(format($$select public.record_payment(%s, 50, 'bank_transfer', 'gcb-old-1')$$, :inv),
                      'already on receipt');
select tcp_test.ok((public.record_payment(:inv, 50, 'mobile_money', 'GCB-OLD-1')).id is not null,
                   'B: the same text on a different method is a different reference');
reset role;
create or replace function tcp_private.bank_receipts_allowed() returns boolean
  language sql stable set search_path = '' as $$ select false $$;
set request.jwt.claim.sub = :finance;
set role authenticated;
select tcp_test.fails(format($$select public.refund_payment(%s, 50, 'bank_transfer', 'Two bags back', 'GCB-R1')$$, :b1),
                      'business bank account is not set up');
select tcp_test.ok((public.refund_payment(:b1, 50, 'cash', 'Two bags back')).id is not null,
                   'C: the same refund in cash is fine');
select tcp_test.ok((public.correct_payment(:b2, 'Recorded against the wrong invoice')).id is not null,
                   'C: an old bank receipt can still be corrected (no money moves)');
reset role;

-- ------------------------------------------------ D. in the database itself
-- Even a direct insert by the table owner meets the rule.
select tcp_test.fails(format($$insert into public.payments (receipt_no, invoice_id, kind, amount, method, reference)
                               values ('TEST-R0-1', %s, 'payment', 10, 'mobile_money', null)$$, :inv),
                      'Enter the MoMo transaction ID');
select tcp_test.fails(format($$insert into public.payments (receipt_no, invoice_id, kind, amount, method, reference)
                               values ('TEST-R0-2', %s, 'payment', 10, 'mobile_money', 'MP 241202')$$, :inv),
                      'already on receipt');
select tcp_test.fails(format($$insert into public.payments (receipt_no, invoice_id, kind, amount, method, reference)
                               values ('TEST-R0-3', %s, 'payment', 10, 'bank_transfer', 'GCB-NEW')$$, :inv),
                      'business bank account is not set up');

-- ------------------------------------------------ E. helpers are private
select tcp_test.ok(not has_function_privilege(r, f, 'execute'), format('E: %s cannot run %s', r, f))
  from unnest(array['anon', 'authenticated', 'service_role']) r,
       unnest(array['tcp_private.reference_key(text)', 'tcp_private.bank_receipts_allowed()',
                    'tcp_private.check_new_payment()']) f;
select tcp_test.ok(tcp_private.reference_key('  MP 24 12 01 ') = 'mp241201' and tcp_private.reference_key('   ') is null,
                   'E: references compare without spaces or case; blank is none');
