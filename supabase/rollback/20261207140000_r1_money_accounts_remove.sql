-- =============================================================================
-- R1 money accounts: removal, prepared in advance.
--
-- NOT a migration. Undoes 20261207140000_r1_money_accounts.sql and puts R0's
-- rules back exactly: one live payment per reference per METHOD, and no new
-- bank-transfer receipts or refunds. No receipt, invoice or credit note
-- changes either way. The audit log keeps its entries about the removed
-- tables (it is never edited).
--
-- It refuses, changing nothing, when:
--   - any money movement exists (an expense, transfer or owner money would
--     be lost: those exist only in R1's tables);
--   - two live payments of the same method share a reference. R1 allows
--     that across two accounts of the same kind, but R0's rule could not be
--     put back over them. This is checked even when there are no movements.
--
-- Run in the SQL editor as postgres. Database tests 40 and 43 run it.
-- =============================================================================
begin;

-- Nothing may be added while the checks run and the tables go.
lock table public.payments, public.money_movements, public.money_accounts in exclusive mode;

do $$
declare
  n     bigint;
  clash text;
begin
  select count(*) into n from public.money_movements;
  if n > 0 then
    raise exception 'R1 removal stopped: % money movements exist (expenses, transfers or owner money) and would be lost. Nothing was changed.', n;
  end if;
  select string_agg(format('%s "%s" on %s', method, ref, receipts), '; ')
    into clash
    from (select method, tcp_private.reference_key(reference) as ref,
                 string_agg(receipt_no, ', ' order by id) as receipts
            from public.payments
           where kind = 'payment' and method in ('mobile_money', 'bank_transfer')
             and tcp_private.reference_key(reference) is not null
             and not exists (select 1 from public.payments c
                              where c.reverses_payment_id = payments.id and c.kind = 'correction')
           group by 1, 2
          having count(*) > 1) d;
  if clash is not null then
    raise exception 'R1 removal stopped: these live payments share a reference, so R0''s rule (one per method) cannot come back: %. Nothing was changed.', clash;
  end if;
end;
$$;

-- The receipt link and R1's version of the check.
drop trigger payments_link_account on public.payments;
drop function tcp_private.link_payment_account();

-- R0's check and switch, exactly as R0 made them.
create or replace function tcp_private.bank_receipts_allowed()
returns boolean
language sql stable
set search_path = ''
as $$
  select false;
$$;
comment on function tcp_private.bank_receipts_allowed() is
  'R0: no business bank account yet, so no new bank-transfer payments or refunds. Replaced in R1.';

create or replace function tcp_private.check_new_payment()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  used text;
begin
  -- 3. No bank account in operation: no money in or out by bank transfer.
  if new.method = 'bank_transfer' and new.kind in ('payment', 'refund')
     and not tcp_private.bank_receipts_allowed() then
    raise exception 'Bank transfers cannot be recorded yet: TCP''s business bank account is not set up. If the money came by Mobile Money or cash, record it that way.';
  end if;

  if new.kind = 'payment' and new.method in ('mobile_money', 'bank_transfer') then
    -- 1. The transaction reference is required.
    if tcp_private.reference_key(new.reference) is null then
      raise exception '%', case new.method
        when 'mobile_money' then 'Enter the MoMo transaction ID: every Mobile Money receipt needs it.'
        else 'Enter the bank reference: every bank-transfer receipt needs it.' end;
    end if;
    -- 2. Not used before on a live payment of the same method. The lock
    --    (held to the end of this transaction) makes two saves of the same
    --    reference at the same moment take turns.
    perform pg_advisory_xact_lock(hashtextextended(
      'tcp-payment-ref:' || new.method || ':' || tcp_private.reference_key(new.reference), 0));
    select p.receipt_no into used
      from public.payments p
     where p.kind = 'payment' and p.method = new.method
       and tcp_private.reference_key(p.reference) = tcp_private.reference_key(new.reference)
       and not exists (select 1 from public.payments c
                        where c.reverses_payment_id = p.id and c.kind = 'correction')
     limit 1;
    if used is not null then
      raise exception 'That reference is already on receipt %. Each payment has its own transaction ID: check it and try again.', used;
    end if;
  end if;
  return new;
end;
$$;
comment on function tcp_private.check_new_payment() is
  'R0: MoMo and bank payments need a reference, never reused; no bank transfers until a business bank account exists.';
revoke all on function tcp_private.bank_receipts_allowed() from public, anon, authenticated, service_role;
revoke all on function tcp_private.check_new_payment() from public, anon, authenticated, service_role;

-- R1's functions.
drop function public.money_overview(date);
drop function public.account_position(date);
drop function public.add_expense_category(text, boolean);
drop function public.close_money_account(bigint, text);
drop function public.set_account_opening(bigint, date, numeric, text);
drop function public.activate_money_account(bigint, date, numeric);
drop function public.add_money_account(text, text, text, text, uuid);
drop function public.reverse_movement(bigint, text, uuid);
drop function public.record_owner_money(bigint, text, numeric, date, text, uuid);
drop function public.record_transfer(bigint, bigint, numeric, date, text, text, uuid);
drop function public.record_expense(bigint, bigint, numeric, date, text, text, uuid);
drop function tcp_private.money_entries();
drop function tcp_private.clean_text(text, integer);
drop function tcp_private.repeat_movement(uuid, text);
drop function tcp_private.movement_amount(numeric);
drop function tcp_private.movement_account(bigint, date);
drop function tcp_private.account_for_new_payment(text, text, bigint, date);
drop function tcp_private.account_kind_for_method(text);

-- R1's tables (their triggers go with them).
drop table public.money_movements;
drop table public.expense_categories;
drop table public.payment_accounts;
drop table public.money_accounts;
drop function tcp_private.guard_money_accounts();


commit;
