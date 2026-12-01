-- =============================================================================
-- R0: payment references (daily reconciliation, Checkpoint 7)
--
-- Design: "TCP Daily Reconciliation - Design Review (Checkpoint 7)", agreed
-- with Daniel and reviewed by ChatGPT on 1 December 2026. R0 only.
--
-- What changes, for NEW receipts only (nothing stored is touched):
--   1. A Mobile Money or bank-transfer payment must carry its transaction
--      reference. Cash needs none.
--   2. One live payment per reference, per method: a reference already on
--      a payment that has not been corrected is refused. Spaces and capital
--      letters are ignored ("MP24 1201" = "mp241201"). Only payments count:
--      a correction copies its original's reference, and that is not a
--      second use. A payment that has been corrected ("recorded wrongly")
--      frees its reference, so the right payment can be recorded with the
--      same MoMo ID, as the Back Office tells staff to do. If that one is
--      corrected too, the reference is free again: at any moment at most
--      one live payment carries it.
--   3. While TCP has no business bank account in operation, new
--      bank-transfer payments and bank-transfer refunds are refused.
--      Correcting an OLD bank receipt still works (it moves no money).
--
-- How:
--   - A check that runs before every new row in payments, whichever function
--     writes it (record_payment, refund_payment, correct_payment), so no path
--     can skip it. It gives a plain message the Back Office shows as is.
--   - Two receipts saved at the same moment cannot both pass: the check
--     takes a lock on the cleaned reference first, so the second waits and
--     then sees the first. (A plain unique index cannot be used: it cannot
--     tell that a payment was later corrected.)
--   - tcp_private.bank_receipts_allowed() answers "no" for now. R1 replaces
--     it with "is a business bank account active?" (money_accounts). No
--     temporary account system is built here.
--
-- Before the check is switched on, existing payments are checked for a shared
-- reference. If any exist, this migration stops and lists them, and nothing
-- is changed: history is never rewritten to make a rule fit.
--
-- Removal: supabase/rollback/20261201200000_r0_payment_references_remove.sql
-- =============================================================================

-- A reference as compared: lower case, no spaces; empty means none.
create function tcp_private.reference_key(p_reference text)
returns text
language sql immutable
set search_path = ''
as $$
  select nullif(lower(regexp_replace(coalesce(p_reference, ''), '\s', '', 'g')), '');
$$;
comment on function tcp_private.reference_key(text) is
  'A payment reference as compared for duplicates: lower case, spaces removed, empty = none.';

-- Is a business bank account in operation? Not yet (1 December 2026: the old
-- account is discontinued, the new one is being opened). R1 replaces this
-- with a check of money_accounts.
create function tcp_private.bank_receipts_allowed()
returns boolean
language sql stable
set search_path = ''
as $$
  select false;
$$;
comment on function tcp_private.bank_receipts_allowed() is
  'R0: no business bank account yet, so no new bank-transfer payments or refunds. Replaced in R1.';

-- The check on every new payments row.
create function tcp_private.check_new_payment()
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

create trigger payments_check_new
  before insert on public.payments
  for each row execute function tcp_private.check_new_payment();

-- Existing live payments sharing a reference: stop and list them.
do $$
declare
  clash text;
begin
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
    raise exception 'R0 stopped: these payments already share a reference, so the rule cannot be added without changing history: %', clash;
  end if;
end;
$$;

-- Nobody calls these directly; they run inside the receipt functions.
revoke all on function tcp_private.reference_key(text) from public, anon, authenticated, service_role;
revoke all on function tcp_private.bank_receipts_allowed() from public, anon, authenticated, service_role;
revoke all on function tcp_private.check_new_payment() from public, anon, authenticated, service_role;
