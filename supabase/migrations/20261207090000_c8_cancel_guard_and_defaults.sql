-- Checkpoint 8, first fixes (findings H1 and M1 of the audit of 2 Dec 2026).
--
-- 1. The rule "an invoice that still holds money, or has an active credit
--    note, cannot be cancelled" now lives on the invoices table itself.
--    Until now only cancel_invoice() checked it, so a change made straight
--    in the database (for example in the Supabase SQL editor) could cancel
--    an invoice with money on it. cancel_invoice() is unchanged and still
--    gives its own messages first; this is the backstop behind it.
--
-- 2. Tables, sequences and functions created from now on in TCP's schemas
--    no longer give anything to the public (anon) or to signed-in users
--    (authenticated) by default. Supabase's defaults gave new tables some
--    rights (delete, truncate and more) to both, so a future table that a
--    migration forgot to lock down would have been open. Every existing
--    table is already locked down, so nothing that exists today changes.
--    Each new table must now grant exactly what it needs, as every TCP
--    migration already does.

-- ------------------------------------------------------------------ 1.
-- Same as the version in 20261121180000_desk_phase1.sql, plus the check
-- marked NEW at the moment an invoice becomes cancelled.
create or replace function tcp_private.guard_invoices()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  held numeric;
begin
  if tg_op = 'DELETE' then
    raise exception 'Invoices are never deleted; cancel it instead' using errcode = '42501';
  end if;
  -- A customer merge (merge_customers sets this flag) may move any invoice
  -- to the surviving customer record, changing nothing else about it.
  if coalesce(current_setting('tcp.merging_customers', true), '') = 'on'
     and (to_jsonb(new) - 'customer_id') = (to_jsonb(old) - 'customer_id') then
    return new;
  end if;
  if old.state = 'cancelled' then
    raise exception 'A cancelled invoice cannot be changed' using errcode = '42501';
  end if;
  if old.state = 'issued' then
    -- The only allowed change to an issued invoice is cancelling it.
    if new.state <> 'cancelled'
       or (to_jsonb(new) - array['state', 'cancelled_at', 'cancelled_by', 'cancel_reason'])
          <> (to_jsonb(old) - array['state', 'cancelled_at', 'cancelled_by', 'cancel_reason']) then
      raise exception 'An issued invoice is locked; cancel it and issue a replacement'
        using errcode = '42501';
    end if;
  end if;
  -- NEW: being cancelled (from draft or issued). Same two rules, in the same
  -- order and words, as cancel_invoice(), so whichever way the change comes
  -- the answer is the same.
  if new.state = 'cancelled' then
    if exists (select 1 from public.credit_notes cn
                where cn.invoice_id = new.id
                  and not exists (select 1 from public.credit_note_cancellations x
                                   where x.credit_note_id = cn.id)) then
      raise exception 'This invoice has active credit notes. Cancel them before cancelling the invoice.'
        using errcode = '42501';
    end if;
    select coalesce(sum(amount), 0) into held from public.payments where invoice_id = new.id;
    if held <> 0 then
      raise exception 'This invoice still holds GH₵ % in payments; correct or refund them first', held
        using errcode = '42501';
    end if;
  end if;
  return new;
end;
$$;

-- ------------------------------------------------------------------ 2.
-- "For role postgres": migrations create TCP's objects as postgres, so these
-- are the defaults that apply to them. (Objects that Supabase itself creates
-- as supabase_admin, such as extensions, follow Supabase's own defaults,
-- which TCP cannot change.)
alter default privileges for role postgres in schema public
  revoke all on tables from anon, authenticated;
alter default privileges for role postgres in schema public
  revoke all on sequences from anon, authenticated;
alter default privileges for role postgres in schema public
  revoke all on functions from anon, authenticated;

alter default privileges for role postgres in schema tcp_private
  revoke all on tables from anon, authenticated;
alter default privileges for role postgres in schema tcp_private
  revoke all on sequences from anon, authenticated;
alter default privileges for role postgres in schema tcp_private
  revoke all on functions from anon, authenticated;

-- PostgreSQL itself lets everyone (the role "public") run any new function.
-- That rule is not per schema, so it can only be switched off for all of
-- postgres's new functions at once. Every TCP function already says
-- exactly who may run it, so this changes nothing that exists today.
alter default privileges for role postgres
  revoke execute on functions from public;
