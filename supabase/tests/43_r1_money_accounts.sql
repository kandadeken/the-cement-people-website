-- R1: money accounts (20261207140000). Design: "TCP R1 Money Accounts -
-- Design Review", 7 December 2026.
--   A. The starting accounts, and what a receipt links to.
--   B. The worked day of the design: cash box 1,200, MTN wallet 5,000;
--      receipts as entered 5,500 and after corrections 5,000 (before
--      refunds); the transfer in neither. Signs: a correction of 500 lowers
--      the balance by exactly 500.
--   C. The opening-balance cutover: what counts and what is history only.
--   D. Account status: closed and not-yet-active accounts take nothing; one
--      active account per kind; an old bank receipt can still be corrected.
--   E. Transfers, expenses, owner money, dates, and the negative warning.
--   F. Movements are never edited; reversals (once, with a reason, a
--      transfer whole, never a reversal of a reversal).
--   G. Repeated requests: same details = the same row; different = refused.
--   H. Permissions: every "No" in the design's table.
--   I. Nothing reachable directly; the overview.
\set QUIET on
\set owner    '''11111111-1111-1111-1111-111111111111'''
\set sales    '''22222222-2222-2222-2222-222222222222'''
\set finance  '''33333333-3333-3333-3333-333333333333'''
\set stranger '''44444444-4444-4444-4444-444444444444'''
\set retired  '''55555555-5555-5555-5555-555555555555'''

select id as cash  from public.money_accounts where name = 'Depot cash box' \gset
select id as momo  from public.money_accounts where name = 'MTN MoMo wallet' \gset
select id as oldbk from public.money_accounts where name = 'Old bank account' \gset
select id as transport from public.expense_categories where name = 'Transport' \gset
select id as other     from public.expense_categories where name = 'Other' \gset
select id as momofee   from public.expense_categories where name = 'Mobile Money fees and levies' \gset

-- ------------------------------------------------ A. starting accounts
select tcp_test.ok((select count(*) from public.money_accounts) = 3, 'A: three starting accounts');
select tcp_test.ok((select status from public.money_accounts where id = :cash) = 'active'
               and (select status from public.money_accounts where id = :momo) = 'active'
               and (select status from public.money_accounts where id = :oldbk) = 'closed'
               and (select opened_on from public.money_accounts where id = :oldbk) is null,
                   'A: cash box and MTN active, old bank closed with no opening');
select tcp_test.ok((select string_agg(name, ', ' order by sort_order) from public.expense_categories)
                   = 'Transport, Loading and offloading, Fuel, Utilities, Mobile Money fees and levies, Bank charges, Repairs and maintenance, Other',
                   'A: the 8 agreed expense categories, in order');
select tcp_test.ok((select needs_note from public.expense_categories where id = :other)
               and (select count(*) from public.expense_categories where needs_note) = 1,
                   'A: only Other needs a note');

-- The test day starts with made-up opening balances: cash 500, MoMo 1,000,
-- opened 10 days ago, set by the owner.
set request.jwt.claim.sub = :owner;
set role authenticated;
select public.set_account_opening(:cash, current_date - 10, 500, 'Test opening') \gset
select public.set_account_opening(:momo, current_date - 10, 1000, 'Test opening') \gset
select (public.create_customer('0241112222', 'R1 test customer')).id as cust \gset
reset role;
set request.jwt.claim.sub = :sales;
set role authenticated;
select public.save_draft_invoice(null, :cust, null, null, null, null, null,
  '[{"kind":"product","product_id":3,"quantity":500,"unit_price":110}]'::jsonb) as inv \gset
select public.issue_invoice(:inv) \gset

-- ------------------------------------------------ B. the worked day (today)
select (public.record_payment(:inv, 2000, 'cash')).id as pcash \gset
select (public.record_payment(:inv, 3000, 'mobile_money', 'MPA-1')).id as pa \gset
select (public.record_payment(:inv, 500, 'mobile_money', 'MPB-2')).id as pb \gset
reset role;
set request.jwt.claim.sub = :finance;
set role authenticated;
select public.refund_payment(:pcash, 200, 'cash', 'Two bags returned') \gset
select public.record_expense(:cash, :transport, 100, current_date, 'Truck to Kasoa') \gset
select book_balance as momo_before from public.account_position(current_date) where account_id = :momo \gset
select public.correct_payment(:pb, 'Entered on the wrong invoice') \gset
select tcp_test.ok((select book_balance from public.account_position(current_date) where account_id = :momo)
                   = :momo_before - 500, 'B: a correction of 500 lowers the balance by exactly 500');
select public.record_transfer(:cash, :momo, 1000, current_date, 'Cash paid into the wallet') \gset

select tcp_test.ok((select book_balance from public.account_position(current_date) where account_id = :cash) = 1200,
                   'B: cash box book balance 1,200');
select tcp_test.ok((select book_balance from public.account_position(current_date) where account_id = :momo) = 5000,
                   'B: MTN wallet book balance 5,000');
select tcp_test.ok((select start_balance from public.account_position(current_date) where account_id = :cash) = 500
               and (select money_in from public.account_position(current_date) where account_id = :cash) = 2000
               and (select money_out from public.account_position(current_date) where account_id = :cash) = 1300,
                   'B: cash: started 500, in 2,000, out 200 + 100 + 1,000');
reset role;
select tcp_test.ok((select sum(amount) from public.payments where invoice_id = :inv and kind = 'payment' and paid_on = current_date) = 5500,
                   'B: receipts as entered 5,500');
select tcp_test.ok((select sum(amount) from public.payments where invoice_id = :inv and kind in ('payment', 'correction') and paid_on = current_date) = 5000,
                   'B: receipts after corrections 5,000 (before refunds)');
select tcp_test.ok((select count(*) from public.payments where invoice_id = :inv and amount = 1000) = 0,
                   'B: the transfer is not a receipt');
select tcp_test.ok((select coalesce(sum(m.amount), 0) from public.money_movements m where m.kind like 'transfer%') = 0,
                   'B: the two legs of a transfer cancel out');
-- Every receipt row is linked, to the right account.
select tcp_test.ok((select count(*) from public.payments p
                     where not exists (select 1 from public.payment_accounts pa where pa.payment_id = p.id)) = 0,
                   'B: every receipt row has an account');
select tcp_test.ok((select account_id from public.payment_accounts pa join public.payments p on p.id = pa.payment_id
                     where p.reverses_payment_id = :pb and p.kind = 'correction') = :momo,
                   'B: the correction is on the MoMo account, like its payment');

-- ------------------------------------------------ C. the cutover
-- Move the opening to today with a fresh count (as at go-live). Rows before
-- today stay linked but no longer count; the movements are all dated today.
set request.jwt.claim.sub = :owner;
set role authenticated;
select public.set_account_opening(:cash, current_date, 800, 'Counted this morning') \gset
reset role;
set request.jwt.claim.sub = :sales;
set role authenticated;
-- A payment received before the opening date, entered late: history only.
select (public.record_payment(:inv, 70, 'cash', null, current_date - 2)).id as late \gset
reset role;
set request.jwt.claim.sub = :finance;
set role authenticated;
select tcp_test.ok((select book_balance from public.account_position(current_date) where account_id = :cash)
                   = 800 + 2000 - 200 - 100 - 1000, 'C: a pre-opening payment entered late does not count');
reset role;
select tcp_test.ok((select account_id from public.payment_accounts where payment_id = :late) = :cash,
                   'C: ... but it is linked to the cash box, for history');
set request.jwt.claim.sub = :finance;
set role authenticated;
-- Correcting it (today) does not count either: its money never reached the count.
select public.correct_payment(:late, 'Never received') \gset
select tcp_test.ok((select book_balance from public.account_position(current_date) where account_id = :cash) = 1500,
                   'C: correcting a pre-opening payment does not count');
reset role;
set request.jwt.claim.sub = :sales;
set role authenticated;
select (public.record_payment(:inv, 90, 'cash', null, current_date - 3)).id as old2 \gset
reset role;
set request.jwt.claim.sub = :finance;
set role authenticated;
-- A refund of a pre-opening payment, recorded today: the money leaves now.
select public.refund_payment(:old2, 40, 'cash', 'Part returned') \gset
select tcp_test.ok((select book_balance from public.account_position(current_date) where account_id = :cash) = 1460,
                   'C: a refund of a pre-opening payment counts');
-- Nothing moves before the snapshot.
select tcp_test.fails(format($$select public.record_expense(%s, %s, 10, current_date - 1)$$, :cash, :transport),
                      'nothing can be dated before its opening balance');
select tcp_test.fails(format($$select public.record_transfer(%s, %s, 10, current_date - 1)$$, :momo, :cash),
                      'nothing can be dated before its opening balance');
-- Before its opening date an account has no balance.
select tcp_test.ok((select book_balance from public.account_position(current_date - 1) where account_id = :cash) is null,
                   'C: no balance before the opening date');
-- The opening cannot move past an entry already recorded.
reset role;
set request.jwt.claim.sub = :owner;
set role authenticated;
select tcp_test.fails(format($$select public.set_account_opening(%s, current_date, 900, '  ')$$, :cash),
                      'Give the reason');
select tcp_test.fails(format($$select public.set_account_opening(%s, current_date + 1, 900, 'x')$$, :cash),
                      'cannot be in the future');
select tcp_test.fails(format($$select public.set_account_opening(%s, current_date, -1, 'x')$$, :cash),
                      'zero or more');

-- ------------------------------------------------ D. account status
-- Bank: closed, so no bank receipts or refunds (R0's message).
reset role;
set request.jwt.claim.sub = :sales;
set role authenticated;
select tcp_test.fails(format($$select public.record_payment(%s, 10, 'bank_transfer', 'GCB-9')$$, :inv),
                      'business bank account is not set up');
reset role;
-- The owner adds the new business account: not yet active, so still refused.
set request.jwt.claim.sub = :owner;
set role authenticated;
select (a).id as newbk, (a).status as newst
  from (select public.add_money_account('Business current account', 'bank', 'GCB', '4417') a) x \gset
select tcp_test.ok(:'newst' = 'not_yet_active', 'D: a new account starts not yet active');
select tcp_test.fails(format($$select public.record_payment(%s, 10, 'bank_transfer', 'GCB-9')$$, :inv),
                      'business bank account is not set up');
select tcp_test.fails(format($$select public.record_expense(%s, %s, 10)$$, :newbk, :transport), 'is not active');
select tcp_test.fails($$select public.add_money_account('business current account', 'bank')$$, 'already an account called');
select tcp_test.fails($$select public.add_money_account('Second wallet', 'mobile_money', 'MTN', '12345')$$, 'last 4 digits');
select tcp_test.fails($$select public.add_money_account('Pocket', 'savings')$$, 'Choose the kind');
-- Activated: bank receipts go through, to that account.
select public.activate_money_account(:newbk, current_date, 0) \gset
select tcp_test.ok((public.activate_money_account(:newbk, current_date, 0)).status = 'active',
                   'D: activating again with the same values (a retry) gives the same answer');
select (public.record_payment(:inv, 300, 'bank_transfer', 'GCB-1')).id as bk1 \gset
reset role;
select tcp_test.ok((select account_id from public.payment_accounts where payment_id = :bk1) = :newbk,
                   'D: a bank receipt lands in the active bank account');
-- One active account per kind.
set request.jwt.claim.sub = :owner;
set role authenticated;
select (public.add_money_account('Second cash box', 'cash')).id as cash2 \gset
select tcp_test.fails(format($$select public.activate_money_account(%s, current_date, 0)$$, :cash2),
                      'Another cash account is already active');
select tcp_test.fails(format($$select public.activate_money_account(%s, current_date + 1, 0)$$, :newbk),
                      'already active');
-- Closing the bank account: an old bank receipt can still be corrected,
-- but no new money goes in or out by bank.
select public.close_money_account(:newbk, 'Test: account closed') \gset
select tcp_test.ok((public.close_money_account(:newbk, 'again')).status = 'closed', 'D: closing again is a no-op');
select tcp_test.fails(format($$select public.record_payment(%s, 10, 'bank_transfer', 'GCB-2')$$, :inv),
                      'business bank account is not set up');
select tcp_test.fails(format($$select public.refund_payment(%s, 10, 'bank_transfer', 'x', 'R')$$, :bk1),
                      'business bank account is not set up');
select tcp_test.ok((public.correct_payment(:bk1, 'Wrong invoice')).id is not null,
                   'D: a receipt in a closed account can still be corrected (no money moves)');
reset role;
select tcp_test.ok((select account_id from public.payment_accounts pa join public.payments p on p.id = pa.payment_id
                     where p.reverses_payment_id = :bk1) = :newbk, 'D: ... on that same account');
set request.jwt.claim.sub = :owner;
set role authenticated;
select tcp_test.fails(format($$select public.close_money_account(%s, ' ')$$, :momo), 'Give the reason');
select tcp_test.fails(format($$select public.set_account_opening(%s, current_date, 1, 'x')$$, :newbk),
                      'Only an active account');
reset role;
-- Even the database owner cannot edit or delete an account directly.
select tcp_test.fails(format($$update public.money_accounts set opening_balance = 1 where id = %s$$, :cash),
                      'only through the owner''s account actions');
select tcp_test.fails(format($$delete from public.money_accounts where id = %s$$, :cash), 'never deleted');

-- ------------------------------------------------ E. movements
set request.jwt.claim.sub = :finance;
set role authenticated;
select tcp_test.fails(format($$select public.record_transfer(%s, %s, 10)$$, :cash, :cash), 'two different accounts');
select tcp_test.fails(format($$select public.record_transfer(%s, %s, 0)$$, :cash, :momo), 'more than zero');
select tcp_test.fails(format($$select public.record_transfer(%s, %s, -5)$$, :cash, :momo), 'more than zero');
select tcp_test.fails(format($$select public.record_transfer(%s, %s, 5)$$, :cash, :newbk), 'is not active');
select tcp_test.fails(format($$select public.record_transfer(%s, %s, 5)$$, :cash, :cash2), 'is not active');
select tcp_test.fails(format($$select public.record_expense(%s, 99999, 5)$$, :cash), 'Choose one of the expense categories');
select tcp_test.fails(format($$select public.record_expense(%s, %s, 5)$$, :cash, :other), 'Add a note');
select tcp_test.fails(format($$select public.record_expense(%s, %s, 5, null, '   ')$$, :cash, :other), 'Add a note');
select tcp_test.ok((public.record_expense(:cash, :other, 5, null, 'Padlock for the store')).amount = -5,
                   'E: Other with a note is fine; an expense is money out');
select tcp_test.fails(format($$select public.record_expense(%s, %s, 5, current_date + 1)$$, :cash, :transport),
                      'cannot be in the future');
-- Backdated within the account's dates: counts on the day the money moved.
select public.record_expense(:momo, :momofee, 12.5, current_date - 2, null, 'FEE-1') \gset
select tcp_test.ok((select money_out from public.account_position(current_date - 2) where account_id = :momo) = 12.5,
                   'E: a backdated expense counts on the day the money moved');
reset role;
select tcp_test.ok((select recorded_at::date from public.money_movements where reference = 'FEE-1') = current_date,
                   'E: ... and keeps the time it was entered');
set request.jwt.claim.sub = :owner;
set role authenticated;
select tcp_test.fails(format($$select public.set_account_opening(%s, current_date, 900, 'x')$$, :momo),
                      'cannot move past them');
reset role;
set request.jwt.claim.sub = :finance;
set role authenticated;
-- Owner money: owner only.
select tcp_test.fails(format($$select public.record_owner_money(%s, 'out', 50)$$, :cash), 'the finance role cannot');
reset role;
set request.jwt.claim.sub = :owner;
set role authenticated;
select (m).id as own1, (m).amount as own1amt
  from (select public.record_owner_money(:cash, 'out', 50, null, 'Owner took cash') m) x \gset
select tcp_test.ok(:own1amt = -50, 'E: owner money out is negative');
select tcp_test.ok((public.record_owner_money(:cash, 'in', 20)).amount = 20, 'E: owner money in is positive');
select tcp_test.fails(format($$select public.record_owner_money(%s, 'sideways', 50)$$, :cash), 'went in or out');
-- Below zero: allowed, and flagged.
select public.record_expense(:cash, :transport, 100000, null, 'Big test expense') \gset
select tcp_test.ok((select book_balance from public.account_position(current_date) where account_id = :cash) < 0,
                   'E: a balance can go below zero (never refused)');
select tcp_test.ok((select bool_or((p ->> 'below_zero')::boolean) from jsonb_array_elements(public.money_overview(current_date) -> 'positions') p
                     where (p ->> 'account_id')::bigint = :cash), 'E: ... and the overview flags it');

-- ------------------------------------------------ F. never edited; reversals
reset role;
select tcp_test.fails(format($$update public.money_movements set amount = -1 where id = %s$$, :own1), 'permanent record');
select tcp_test.fails(format($$delete from public.money_movements where id = %s$$, :own1), 'permanent record');
select tcp_test.fails($$update public.payment_accounts set account_id = account_id$$, 'permanent record');
select tcp_test.fails($$delete from public.expense_categories$$, 'permanent record');
set request.jwt.claim.sub = :finance;
set role authenticated;
select tcp_test.fails(format($$select public.reverse_movement(%s, 'Typed wrongly')$$, :own1), 'the finance role cannot');
reset role;
select id as big from public.money_movements where note = 'Big test expense' \gset
select id as tin from public.money_movements where kind = 'transfer_in' and amount = 1000 \gset
select id as tout from public.money_movements where kind = 'transfer_out' and amount = -1000 \gset
set request.jwt.claim.sub = :finance;
set role authenticated;
select tcp_test.fails(format($$select public.reverse_movement(%s, '  ')$$, :big), 'Give the reason');
select (m).id as rev1, (m).amount as rev1amt, (m).moved_on as rev1day
  from (select public.reverse_movement(:big, 'Typed 100,000 instead of 100') m) x \gset
select tcp_test.ok(:rev1amt = 100000 and :'rev1day'::date = current_date,
                   'E/F: a reversal is the exact opposite, dated today');
select tcp_test.fails(format($$select public.reverse_movement(%s, 'Again')$$, :big), 'already been reversed');
select tcp_test.fails(format($$select public.reverse_movement(%s, 'Undo the undo')$$, :rev1), 'cannot itself be reversed');
-- A transfer is reversed whole, from either leg.
select (public.reverse_movement(:tin, 'Cash never left the box')).id as rev2 \gset
reset role;
select tcp_test.ok((select count(*) from public.money_movements where kind = 'reversal'
                     and reverses_movement_id in (select id from public.money_movements where transfer_id =
                       (select transfer_id from public.money_movements where id = :tin) and kind like 'transfer%')) = 2,
                   'F: reversing one leg reverses both');
select tcp_test.ok((select m.kind from public.money_movements r join public.money_movements m on m.id = r.reverses_movement_id
                     where r.id = :rev2) = 'transfer_out', 'F: the answer is the reversal of the leg out');
select tcp_test.ok((select coalesce(sum(amount), 0) from public.money_movements
                     where transfer_id = (select transfer_id from public.money_movements where id = :rev2)) = 0,
                   'F: the transfer reversal nets to zero across the two accounts');
set request.jwt.claim.sub = :finance;
set role authenticated;
select tcp_test.fails(format($$select public.reverse_movement(%s, 'x')$$, :tout), 'already been reversed');
reset role;
set request.jwt.claim.sub = :owner;
set role authenticated;
select tcp_test.ok((public.reverse_movement(:own1, 'Owner did not take it')).amount = 50,
                   'F: the owner can reverse owner money');

-- ------------------------------------------------ G. repeated requests
reset role;
set request.jwt.claim.sub = :finance;
set role authenticated;
select (public.record_expense(:cash, :transport, 33, null, 'Repeat test', null, 'aaaaaaaa-0000-4000-8000-000000000001')).id as r1 \gset
select tcp_test.ok((public.record_expense(:cash, :transport, 33, null, 'Repeat test', null, 'aaaaaaaa-0000-4000-8000-000000000001')).id = :r1,
                   'G: the same expense request again returns the first row');
select tcp_test.fails($$select public.record_expense(1, 1, 34, null, 'Repeat test', null, 'aaaaaaaa-0000-4000-8000-000000000001')$$,
                      'already used for a different entry');
select (public.record_transfer(:momo, :cash, 44, null, null, null, 'aaaaaaaa-0000-4000-8000-000000000002')).id as t1 \gset
select tcp_test.ok((public.record_transfer(:momo, :cash, 44, null, null, null, 'aaaaaaaa-0000-4000-8000-000000000002')).id = :t1,
                   'G: the same transfer request again returns the first leg out');
select (public.reverse_movement(:t1, 'Repeat reversal', 'aaaaaaaa-0000-4000-8000-000000000003')).id as rv \gset
select tcp_test.ok((public.reverse_movement(:t1, 'Repeat reversal', 'aaaaaaaa-0000-4000-8000-000000000003')).id = :rv,
                   'G: the same reversal request again returns the first answer');
reset role;
select tcp_test.ok((select count(*) from public.money_movements where request_id::text like 'aaaaaaaa-0000-4000-8000-00000000000%') = 5,
                   'G: one expense + two transfer legs + two reversal legs, nothing twice');

-- ------------------------------------------------ H. permissions
set request.jwt.claim.sub = :sales;
set role authenticated;
select tcp_test.fails(format($$select public.record_expense(%s, %s, 5)$$, :cash, :transport), 'the sales role cannot');
select tcp_test.fails(format($$select public.record_transfer(%s, %s, 5)$$, :cash, :momo), 'the sales role cannot');
select tcp_test.fails(format($$select public.record_owner_money(%s, 'in', 5)$$, :cash), 'the sales role cannot');
select tcp_test.fails(format($$select public.reverse_movement(%s, 'x')$$, :t1), 'the sales role cannot');
select tcp_test.fails($$select * from public.account_position()$$, 'the sales role cannot');
select tcp_test.fails($$select public.money_overview()$$, 'the sales role cannot');
select tcp_test.fails($$select public.add_money_account('X', 'cash')$$, 'the sales role cannot');
select tcp_test.fails($$select public.add_expense_category('Food')$$, 'the sales role cannot');
reset role;
set request.jwt.claim.sub = :finance;
set role authenticated;
select tcp_test.fails($$select public.add_money_account('X', 'cash')$$, 'the finance role cannot');
select tcp_test.fails(format($$select public.activate_money_account(%s, current_date, 0)$$, :cash2), 'the finance role cannot');
select tcp_test.fails(format($$select public.close_money_account(%s, 'x')$$, :cash2), 'the finance role cannot');
select tcp_test.fails(format($$select public.set_account_opening(%s, current_date, 0, 'x')$$, :cash), 'the finance role cannot');
select tcp_test.fails($$select public.add_expense_category('Food')$$, 'the finance role cannot');
select tcp_test.ok((select count(*) from public.account_position()) >= 3, 'H: finance sees the balances');
reset role;
set request.jwt.claim.sub = :stranger;
set role authenticated;
select tcp_test.fails($$select public.money_overview()$$, 'only TCP staff');
select tcp_test.fails(format($$select public.record_expense(%s, %s, 5)$$, :cash, :transport), 'only TCP staff');
reset role;
set request.jwt.claim.sub = :retired;
set role authenticated;
select tcp_test.fails($$select * from public.account_position()$$, 'only TCP staff');
select tcp_test.fails(format($$select public.record_owner_money(%s, 'in', 5)$$, :cash), 'only TCP staff');
reset role;
set request.jwt.claim.sub = :owner;
set role authenticated;
select tcp_test.ok((public.add_expense_category('Security', false)).id is not null, 'H: the owner can add a category');
select tcp_test.ok((public.add_expense_category('security')).name = 'Security', 'H: adding it again gives the same one');
reset role;

-- ------------------------------------------------ I. nothing reachable directly
select tcp_test.ok(not has_table_privilege(r, t, p), format('I: %s has no %s on %s', r, p, t))
  from unnest(array['anon', 'authenticated', 'service_role']) r,
       unnest(array['public.money_accounts', 'public.payment_accounts', 'public.expense_categories', 'public.money_movements']) t,
       unnest(array['SELECT', 'INSERT', 'UPDATE', 'DELETE', 'TRUNCATE']) p;
select tcp_test.ok(not has_function_privilege('anon', f, 'execute'), format('I: the public cannot run %s', f))
  from unnest(array['public.money_overview(date)', 'public.account_position(date)',
                    'public.record_expense(bigint, bigint, numeric, date, text, text, uuid)',
                    'public.record_transfer(bigint, bigint, numeric, date, text, text, uuid)',
                    'public.record_owner_money(bigint, text, numeric, date, text, uuid)',
                    'public.reverse_movement(bigint, text, uuid)',
                    'public.add_money_account(text, text, text, text, uuid)',
                    'public.activate_money_account(bigint, date, numeric)',
                    'public.set_account_opening(bigint, date, numeric, text)',
                    'public.close_money_account(bigint, text)',
                    'public.add_expense_category(text, boolean)']) f;
select tcp_test.ok(not has_function_privilege(r, f, 'execute'), format('I: %s cannot run %s', r, f))
  from unnest(array['anon', 'authenticated', 'service_role']) r,
       unnest(array['tcp_private.money_entries()', 'tcp_private.account_for_new_payment(text, text, bigint, date)',
                    'tcp_private.link_payment_account()', 'tcp_private.movement_account(bigint, date)',
                    'tcp_private.repeat_movement(uuid, text)', 'tcp_private.guard_money_accounts()']) f;
-- Every new table records every change in the audit log.
select tcp_test.ok((select count(*) from pg_trigger where tgname in ('audit_money_accounts', 'audit_payment_accounts',
                    'audit_expense_categories', 'audit_money_movements')) = 4, 'I: all four tables are audited');
select tcp_test.ok((select count(*) from public.audit_log where table_name = 'money_movements') =
                   (select count(*) from public.money_movements), 'I: every movement is in the audit log');

-- The overview: the day's rows, with receipts and movements, by account.
set request.jwt.claim.sub = :owner;
set role authenticated;
select public.money_overview(current_date) as ov \gset
select tcp_test.ok(jsonb_array_length(:'ov'::jsonb -> 'categories') = 9, 'I: overview lists the categories');
select tcp_test.ok((select count(*) from jsonb_array_elements(:'ov'::jsonb -> 'rows') r where r ->> 'type' = 'receipt'
                     and (r ->> 'id')::bigint = :pcash and (r ->> 'account_id')::bigint = :cash) = 1,
                   'I: a receipt shows on its day, in its account');
select tcp_test.ok((select count(*) from jsonb_array_elements(:'ov'::jsonb -> 'rows') r where r ->> 'type' = 'receipt'
                     and (r ->> 'id')::bigint = :late and (r ->> 'counted')::boolean = false) = 0,
                   'I: a pre-opening payment shows on its own (earlier) day, not today');
select tcp_test.ok((select (r ->> 'reversed')::boolean from jsonb_array_elements(:'ov'::jsonb -> 'rows') r
                     where r ->> 'type' = 'movement' and (r ->> 'id')::bigint = :big), 'I: a reversed movement is marked');
select tcp_test.ok((select (r ->> 'other_account_id')::bigint from jsonb_array_elements(:'ov'::jsonb -> 'rows') r
                     where r ->> 'type' = 'movement' and (r ->> 'id')::bigint = :tin) = :cash,
                   'I: a transfer leg names the other account');
select tcp_test.fails($$select public.money_overview(current_date + 1)$$, 'has not happened yet');
select public.money_overview(current_date - 2) as ov2 \gset
select tcp_test.ok((select count(*) from jsonb_array_elements(:'ov2'::jsonb -> 'rows') r
                     where (r ->> 'id')::bigint = :late and (r ->> 'counted')::boolean = false) = 1,
                   'I: on its day, the pre-opening payment is shown as not counted');
reset role;

-- ------------------------------------------------ J. a wallet is replaced
-- (ChatGPT's review of PR #54.) The MTN wallet (opened 10 days ago) closes
-- today and a new wallet opens today. A receipt entered late goes to the
-- wallet that was in use on the day it was paid, not to whichever is active
-- now; and it counts in that wallet's balance.
--   J1. paid yesterday, entered today: the old wallet, counted there
--   J2. paid today: the new wallet
--   J3. paid before the old wallet opened: the old wallet (opened next
--       after that date: its opening count holds the money), not counted
--   J4. a refund (always dated today): from the new wallet
--   J5. a MoMo reference live on the old wallet can't be reused there late,
--       but the same text is a different reference on the new wallet
--   J6. once the old wallet is closed, a payment dated today never lands in it
set request.jwt.claim.sub = :owner;
set role authenticated;
select public.close_money_account(:momo, 'Test: wallet replaced') \gset
select (public.add_money_account('New MoMo wallet', 'mobile_money', 'MTN', '7788')).id as momo2 \gset
select public.activate_money_account(:momo2, current_date, 0) \gset
reset role;
set request.jwt.claim.sub = :sales;
set role authenticated;
select (public.record_payment(:inv, 60, 'mobile_money', 'MPJ-1', current_date - 1)).id as j1 \gset
select (public.record_payment(:inv, 70, 'mobile_money', 'MPJ-2')).id as j2 \gset
select (public.record_payment(:inv, 80, 'mobile_money', 'MPJ-3', current_date - 20)).id as j3 \gset
select tcp_test.fails(format($$select public.record_payment(%s, 5, 'mobile_money', 'mpa-1', current_date - 1)$$, :inv),
                      'already on receipt');
select tcp_test.ok((public.record_payment(:inv, 5, 'mobile_money', 'MPA-1')).id is not null,
                   'J5: the same text on the new wallet is a different reference');
reset role;
set request.jwt.claim.sub = :finance;
set role authenticated;
select (public.refund_payment(:j1, 10, 'mobile_money', 'Part returned', 'RF-J')).id as j4 \gset
reset role;
select tcp_test.ok((select account_id from public.payment_accounts where payment_id = :j1) = :momo,
                   'J1: a receipt paid yesterday, entered today, goes to the wallet in use yesterday');
select tcp_test.ok((select account_id from public.payment_accounts where payment_id = :j2) = :momo2,
                   'J2: a receipt paid today goes to the new wallet');
select tcp_test.ok((select account_id from public.payment_accounts where payment_id = :j3) = :momo,
                   'J3: a receipt from before any opening goes to the wallet opened next after it');
select tcp_test.ok((select account_id from public.payment_accounts where payment_id = :j4) = :momo2,
                   'J4: a refund today comes from the new wallet');
set request.jwt.claim.sub = :finance;
set role authenticated;
select tcp_test.ok((select money_in from public.account_position(current_date - 1) where account_id = :momo) = 60,
                   'J1: ... and counts in the old wallet on that day');
select tcp_test.ok((select book_balance from public.account_position(current_date) where account_id = :momo2) = 70 + 5 - 10,
                   'J2/J4: the new wallet holds today''s receipts less the refund');
select tcp_test.ok((select book_balance from public.account_position(current_date - 20) where account_id = :momo) is null,
                   'J3: before the old wallet opened it has no balance, so J3 is history only');
reset role;
-- J6: the new wallet closes too; a MoMo payment dated today has nowhere to go.
set request.jwt.claim.sub = :owner;
set role authenticated;
select public.close_money_account(:momo2, 'Test: no wallet in use') \gset
select tcp_test.fails(format($$select public.record_payment(%s, 5, 'mobile_money', 'MPJ-6')$$, :inv),
                      'no active Mobile Money account');
reset role;
