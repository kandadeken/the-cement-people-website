-- =============================================================================
-- R0 payment references: removal, prepared in advance.
--
-- NOT a migration. Undoes 20261201200000_r0_payment_references.sql: new
-- receipts no longer need a reference, references may repeat, and bank
-- transfers can be recorded again. No stored record changes either way.
--
-- Run in the SQL editor as postgres. Database test 40 runs it.
-- =============================================================================
begin;

drop trigger payments_check_new on public.payments;
drop function tcp_private.check_new_payment();
drop function tcp_private.bank_receipts_allowed();
drop function tcp_private.reference_key(text);

commit;
