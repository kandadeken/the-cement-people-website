-- =============================================================================
-- Checkpoint 8 first fixes: removal, prepared in advance.
--
-- NOT a migration. Undoes the invoice part of
-- 20261207090000_c8_cancel_guard_and_defaults.sql: guard_invoices goes back
-- to its 20261121180000_desk_phase1.sql version, so only cancel_invoice()
-- again refuses cancelling an invoice that holds money or has an active
-- credit note.
--
-- On purpose it leaves the closed defaults in place: new tables, sequences
-- and functions still give nothing to the public or signed-in users. Those
-- were a separate gap the audit found, so undoing the invoice fix should not
-- reopen them. (What the old defaults were also differed between databases,
-- so there is no one "before" to restore.)
--
-- No stored record changes either way.
--
-- Run in the SQL editor as postgres. Database test 42 runs it.
-- =============================================================================
begin;

create or replace function tcp_private.guard_invoices()
returns trigger
language plpgsql
set search_path = ''
as $$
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
  return new;
end;
$$;

commit;
