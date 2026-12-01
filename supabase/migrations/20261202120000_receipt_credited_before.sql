-- =============================================================================
-- Receipts show what had been credited before them.
--
-- Why
--   Testing on tcp-test (refund receipt TCP-RCT-0017 against credit note
--   TCP-CN-0003) showed a receipt whose figures did not add up on the page:
--     Invoice total 3,050 - paid before 3,050 - this refund (-1,280)
--     printed "Balance after 0", where the visible rows give 1,280.
--   The balance was right: it counts the credit note. The receipt simply
--   never said so, because receipt_document leaves credit notes out (so a
--   receipt never changes after it is recorded).
--
-- What changes
--   receipt_document gains ONE key, "credited_before": what had been
--   credited on the invoice (active credit notes) when this receipt was
--   recorded. Every other key is exactly as before.
--
-- How it is worked out
--   Each receipt's balance_after was stored at the moment it was recorded,
--   with the invoice locked, as
--       balance_after = invoice total - credited then - paid then
--   where "paid then" is every earlier receipt on the invoice plus this one.
--   An issued invoice's lines can never change, so the credit in force then
--   is exactly
--       credited_before = total - paid_before - amount - balance_after
--   It comes only from figures stored when the receipt was recorded, so it
--   is frozen like the rest of the receipt: a credit note issued or
--   cancelled LATER never changes an earlier receipt. A receipt with no
--   stored balance (none exist; kept safe anyway) gets null, and the Back
--   Office then shows no credited row.
--
-- Nothing else changes: no table, no stored record, no permission.
-- Removal: supabase/rollback/20261202120000_receipt_credited_before_remove.sql
-- =============================================================================

create or replace function public.receipt_document(p_payment_id bigint)
returns jsonb
language plpgsql stable security definer
set search_path = ''
as $$
declare
  pay public.payments;
  doc jsonb;
  paid_before numeric;
begin
  perform tcp_private.require_role('owner', 'sales', 'finance');
  select * into pay from public.payments where id = p_payment_id;
  if not found then
    raise exception 'No such receipt';
  end if;
  doc := public.invoice_document(pay.invoice_id);
  -- Every earlier receipt on the same invoice (receipt ids follow the order
  -- they were recorded in, because recording locks the invoice).
  select coalesce(sum(amount), 0) into paid_before
    from public.payments
   where invoice_id = pay.invoice_id and id < pay.id;
  return jsonb_build_object(
    'receipt_no', pay.receipt_no,
    'kind', pay.kind,
    'amount', pay.amount,
    'method', pay.method,
    'reference', pay.reference,
    'paid_on', pay.paid_on,
    'reason', pay.reason,
    'reverses_receipt_no', (select o.receipt_no from public.payments o
                            where o.id = pay.reverses_payment_id),
    'balance_after', pay.balance_after,
    'recorded_by', tcp_private.staff_name(pay.recorded_by),
    'customer_note', pay.customer_note,
    'internal_note', pay.internal_note,
    'recorded_at', pay.recorded_at,
    'internal_note_chain', tcp_private.note_chain(null, pay.id),
    'payments_before', (select count(*) from public.payments
                         where invoice_id = pay.invoice_id and id < pay.id),
    'paid_before', paid_before,
    -- New: the credit in force when this receipt was recorded (see above).
    'credited_before', ((doc ->> 'total')::numeric - paid_before - pay.amount
                        - pay.balance_after)::numeric(14, 2),
    'invoice', doc - 'payments' - 'paid' - 'balance' - 'status' - 'internal_notes'
                   - 'credited' - 'credit_notes'
  );
end;
$$;
