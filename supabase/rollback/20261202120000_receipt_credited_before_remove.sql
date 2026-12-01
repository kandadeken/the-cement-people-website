-- =============================================================================
-- Receipts show what had been credited before them: removal, prepared in
-- advance.
--
-- NOT a migration. Undoes 20261202120000_receipt_credited_before.sql by
-- putting receipt_document back exactly as 20261126120000 (credit notes,
-- Phase 2.3) left it, without the "credited_before" key. Nothing stored
-- changes either way. The Back Office simply shows no credited row on
-- receipts when the key is missing.
--
-- Run in the SQL editor as postgres. Database test 37 runs it at the end.
-- =============================================================================
begin;

create or replace function public.receipt_document(p_payment_id bigint)
returns jsonb
language plpgsql stable security definer
set search_path = ''
as $$
declare
  pay public.payments;
  doc jsonb;
begin
  perform tcp_private.require_role('owner', 'sales', 'finance');
  select * into pay from public.payments where id = p_payment_id;
  if not found then
    raise exception 'No such receipt';
  end if;
  doc := public.invoice_document(pay.invoice_id);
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
    'paid_before', (select coalesce(sum(amount), 0) from public.payments
                     where invoice_id = pay.invoice_id and id < pay.id),
    'invoice', doc - 'payments' - 'paid' - 'balance' - 'status' - 'internal_notes'
                   - 'credited' - 'credit_notes'
  );
end;
$$;


commit;
