-- =============================================================================
-- R1: money accounts (daily reconciliation, after Checkpoint 8)
--
-- Design: "TCP R1 Money Accounts - Design Review", agreed by Daniel and
-- signed off by ChatGPT on 7 December 2026, building on "TCP Daily
-- Reconciliation - Design Review (Checkpoint 7)" of 1 December.
--
-- What R1 adds, beside the existing records and never changing them:
--   1. money_accounts      places money sits: the depot cash box and the MTN
--                          MoMo wallet (active), the old bank account (closed,
--                          for history). A new account starts "not yet
--                          active" and receives nothing until the owner
--                          activates it with an opening date and balance.
--   2. payment_accounts    which account each receipt row's money went into.
--                          Filled by the database itself, in the same step as
--                          the receipt, so a receipt is never saved without
--                          its account. Past receipts are linked here.
--   3. expense_categories  the 8 agreed expense types.
--   4. money_movements     money in or out that is not a customer receipt:
--                          expenses, transfers between accounts, owner money
--                          in or out, and reversals of these.
--   5. account_position(day) and money_overview(day): each account's book
--      balance (read only).
--
-- The book balance of an account on a day is its opening balance plus the
-- plain sum of every signed row counted for it up to that day. Nothing is
-- stored as a total, so nothing can drift out of step. An opening balance
-- is a snapshot taken on the morning of the opening date, before that day's
-- first transaction, so it already holds every earlier receipt:
--   - a payment counts if it is dated on or after the opening date;
--   - a correction counts only if the payment it undoes counts (otherwise
--     that payment's money never reached the opening count);
--   - a refund counts if it is dated on or after the opening date (it is
--     always dated the day it is recorded, when the money really leaves);
--   - a movement can never be dated before the opening date.
-- Rows that do not count stay linked to their account, for history.
--
-- The R0 reference rule (one live payment per MoMo or bank reference) now
-- applies per account instead of per method. While each kind has a single
-- account this is the same rule. "No bank transfers yet" becomes "no active
-- bank account yet": the same message, decided by money_accounts.
--
-- R1 allows one active account per kind (cash, MoMo, bank): there is no
-- screen yet to choose between two. Activating a second one is refused with
-- a clear message.
--
-- Removal: supabase/rollback/20261207140000_r1_money_accounts_remove.sql
-- =============================================================================


-- -----------------------------------------------------------------------------
-- 1. Money accounts
-- -----------------------------------------------------------------------------
create table public.money_accounts (
  id               bigint generated always as identity primary key,
  name             text not null unique check (length(trim(name)) between 1 and 60),
  kind             text not null check (kind in ('cash', 'mobile_money', 'bank')),
  provider         text check (provider is null or length(trim(provider)) between 1 and 40),
  last_digits      text check (last_digits is null or last_digits ~ '^[0-9]{4}$'),
  status           text not null check (status in ('not_yet_active', 'active', 'closed')),
  opened_on        date,
  opening_balance  numeric(14, 2),
  opening_reason   text,
  closed_on        date,
  close_reason     text,
  created_at       timestamptz not null default now(),
  created_by       uuid default auth.uid(),
  request_id       uuid unique,
  -- An opening date and balance come together, or not at all (the old bank
  -- account has none: it only holds history).
  constraint money_accounts_opening_pair check ((opened_on is null) = (opening_balance is null)),
  -- A not-yet-active account has no opening yet; an active one always has.
  constraint money_accounts_status_fields check (
    (status = 'not_yet_active' and opened_on is null and closed_on is null)
    or (status = 'active' and opened_on is not null and closed_on is null)
    or (status = 'closed' and closed_on is not null)
  )
);
comment on table public.money_accounts is
  'R1: places money sits (cash box, MoMo wallet, bank account). Changed only by the owner''s account functions; every change is in the audit log.';

-- One active account per kind, until there is a screen to choose between two.
create unique index money_accounts_one_active_per_kind
  on public.money_accounts (kind) where status = 'active';

-- Which payment method goes with which kind of account.
create function tcp_private.account_kind_for_method(p_method text)
returns text
language sql immutable
set search_path = ''
as $$
  select case p_method when 'cash' then 'cash'
                       when 'mobile_money' then 'mobile_money'
                       when 'bank_transfer' then 'bank' end;
$$;

-- Accounts change only through the owner's functions below (they switch
-- this on for their own transaction), and are never deleted.
create function tcp_private.guard_money_accounts()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if tg_op = 'DELETE' then
    raise exception 'Money accounts are never deleted; close the account instead' using errcode = '42501';
  end if;
  if coalesce(current_setting('tcp.money_account_change', true), '') <> 'on' then
    raise exception 'Money accounts change only through the owner''s account actions' using errcode = '42501';
  end if;
  if new.id <> old.id or new.kind <> old.kind or new.created_at <> old.created_at
     or new.created_by is distinct from old.created_by or new.request_id is distinct from old.request_id then
    raise exception 'An account''s kind and history cannot change' using errcode = '42501';
  end if;
  if old.status = 'closed' then
    raise exception 'A closed account cannot change' using errcode = '42501';
  end if;
  return new;
end;
$$;
create trigger money_accounts_guard
  before update or delete on public.money_accounts
  for each row execute function tcp_private.guard_money_accounts();
create trigger audit_money_accounts after insert or update or delete on public.money_accounts
  for each row execute function tcp_private.write_audit();
create trigger money_accounts_no_truncate before truncate on public.money_accounts
  for each statement execute function tcp_private.guard_append_only();

-- The starting accounts (decided by Daniel on 1 December 2026). The cash box
-- and the MoMo wallet open on the date of their earliest receipt with
-- GH₵0 (decision 5 of the R1 review, for tcp-test), so every past receipt
-- counts and the balance equals exactly what was recorded. On a database
-- with no receipts they open today with GH₵0. Production's real opening
-- balances are set by the owner at go-live (set_account_opening).
insert into public.money_accounts (name, kind, provider, status, opened_on, opening_balance, opening_reason, created_by)
values
  ('Depot cash box', 'cash', null, 'active',
   coalesce((select min(paid_on) from public.payments where method = 'cash'), current_date), 0,
   'R1 starting point: opened on the earliest cash receipt with GH₵0', null),
  ('MTN MoMo wallet', 'mobile_money', 'MTN', 'active',
   coalesce((select min(paid_on) from public.payments where method = 'mobile_money'), current_date), 0,
   'R1 starting point: opened on the earliest MoMo receipt with GH₵0', null);
insert into public.money_accounts (name, kind, provider, status, closed_on, close_reason, created_by)
values ('Old bank account', 'bank', null, 'closed', current_date,
        'Discontinued (decision of 1 December 2026); kept so past bank receipts have an account', null);


-- -----------------------------------------------------------------------------
-- 2. Which account each receipt row's money went into
-- -----------------------------------------------------------------------------
create table public.payment_accounts (
  id          bigint generated always as identity primary key,
  payment_id  bigint not null unique references public.payments (id),
  account_id  bigint not null references public.money_accounts (id),
  linked_at   timestamptz not null default now()
);
create index payment_accounts_account_idx on public.payment_accounts (account_id);
comment on table public.payment_accounts is
  'R1: the account each payment, correction and refund row belongs to. Written by the database in the same step as the receipt. Never changed.';
create trigger payment_accounts_append_only before update or delete on public.payment_accounts
  for each row execute function tcp_private.guard_append_only();
create trigger payment_accounts_no_truncate before truncate on public.payment_accounts
  for each statement execute function tcp_private.guard_append_only();
create trigger audit_payment_accounts after insert or update or delete on public.payment_accounts
  for each row execute function tcp_private.write_audit();

-- Past receipts: each linked by its method (a correction carries its
-- original's method, so it lands on the same account).
insert into public.payment_accounts (payment_id, account_id)
select p.id, a.id
  from public.payments p
  join public.money_accounts a on a.kind = tcp_private.account_kind_for_method(p.method)
 where (a.kind = 'bank') or a.status = 'active'
 order by p.id;

do $$
begin
  if exists (select 1 from public.payments p
              where not exists (select 1 from public.payment_accounts pa where pa.payment_id = p.id)) then
    raise exception 'R1 stopped: some receipts could not be linked to an account';
  end if;
end;
$$;

-- The account a NEW payments row belongs to:
--   - a correction: the account of the payment it undoes (even if that
--     account has since closed: a correction moves no money);
--   - a payment or refund: the account of its method's kind that was open
--     on the row's date (paid_on): opened on or before it, and either still
--     active or closed after it. On the day one account closes and another
--     opens, the new one takes it. So a receipt entered late, after a wallet
--     was replaced, goes to the wallet that was in use when it was paid
--     (ChatGPT's review of PR #54, 7 Dec 2026). A refund is always dated
--     today, so it always comes from the account in use today.
--   - a payment dated before any account of its kind opened: the account
--     that opened next after that date, whose opening count already holds
--     that money (it is linked for history and does not count).
--   Nothing fits (no account of that kind in use on that date or later,
--   such as a bank transfer today): refused, with R0's message for banks.
-- The account row is locked (shared) until the end of the transaction, so it
-- cannot be closed or replaced while the receipt is being saved.
create function tcp_private.account_for_new_payment(p_kind text, p_method text, p_reverses bigint, p_on date)
returns bigint
language plpgsql
set search_path = ''
as $$
declare
  acct bigint;
  k    text := tcp_private.account_kind_for_method(p_method);
  d    date := coalesce(p_on, current_date);
begin
  if p_kind = 'correction' then
    select pa.account_id into acct from public.payment_accounts pa where pa.payment_id = p_reverses;
    if acct is null then
      raise exception 'The payment being corrected has no account';
    end if;
    perform 1 from public.money_accounts where id = acct for share;
    return acct;
  end if;
  -- The account in use on that date (the newest, if two meet on a changeover day).
  select a.id into acct
    from public.money_accounts a
   where a.kind = k and a.opened_on is not null and a.opened_on <= d
     and (a.status = 'active' or (a.status = 'closed' and a.closed_on > d))
   order by a.opened_on desc, a.id desc
   limit 1
   for share;
  -- Before any account of that kind opened: the first one opened after it.
  if acct is null and p_kind = 'payment' then
    select a.id into acct
      from public.money_accounts a
     where a.kind = k and a.opened_on is not null and a.opened_on > d
       and (a.status = 'active' or a.closed_on > d)
     order by a.opened_on, a.id
     limit 1
     for share;
  end if;
  if acct is null then
    if k = 'bank' then
      raise exception 'Bank transfers cannot be recorded yet: TCP''s business bank account is not set up. If the money came by Mobile Money or cash, record it that way.';
    end if;
    raise exception 'There is no active % account to record this in. Ask the owner to activate one.',
      case k when 'cash' then 'cash' else 'Mobile Money' end;
  end if;
  return acct;
end;
$$;

-- R0's "is a business bank account in operation?" now reads money_accounts.
create or replace function tcp_private.bank_receipts_allowed()
returns boolean
language sql stable
set search_path = ''
as $$
  select exists (select 1 from public.money_accounts where kind = 'bank' and status = 'active');
$$;
comment on function tcp_private.bank_receipts_allowed() is
  'R1: true while a bank money account is active.';

-- The check on every new payments row (replaces R0's version). Same rules
-- and messages; the reference rule now applies per account.
create or replace function tcp_private.check_new_payment()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  acct bigint;
  used text;
begin
  -- No active account of that kind (for bank: "not set up") stops it here.
  acct := tcp_private.account_for_new_payment(new.kind, new.method, new.reverses_payment_id, new.paid_on);

  if new.kind = 'payment' and new.method in ('mobile_money', 'bank_transfer') then
    -- 1. The transaction reference is required.
    if tcp_private.reference_key(new.reference) is null then
      raise exception '%', case new.method
        when 'mobile_money' then 'Enter the MoMo transaction ID: every Mobile Money receipt needs it.'
        else 'Enter the bank reference: every bank-transfer receipt needs it.' end;
    end if;
    -- 2. Not used before on a live payment into the same account. The lock
    --    (held to the end of this transaction) makes two saves of the same
    --    reference at the same moment take turns.
    perform pg_advisory_xact_lock(hashtextextended(
      'tcp-payment-ref:account:' || acct || ':' || tcp_private.reference_key(new.reference), 0));
    select p.receipt_no into used
      from public.payments p
      join public.payment_accounts pa on pa.payment_id = p.id
     where pa.account_id = acct and p.kind = 'payment'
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
  'R1: MoMo and bank payments need a reference, never reused on the same account; every row needs an active account (a correction uses its original''s).';

-- After the row is saved: link it to its account, in the same step.
create function tcp_private.link_payment_account()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  insert into public.payment_accounts (payment_id, account_id)
  values (new.id, tcp_private.account_for_new_payment(new.kind, new.method, new.reverses_payment_id, new.paid_on));
  return null;
end;
$$;
create trigger payments_link_account
  after insert on public.payments
  for each row execute function tcp_private.link_payment_account();


-- -----------------------------------------------------------------------------
-- 3. Expense categories
-- -----------------------------------------------------------------------------
create table public.expense_categories (
  id          bigint generated always as identity primary key,
  name        text not null unique check (length(trim(name)) between 1 and 60),
  needs_note  boolean not null default false,
  sort_order  integer not null,
  created_at  timestamptz not null default now(),
  created_by  uuid default auth.uid()
);
comment on table public.expense_categories is
  'R1: the allowed expense types. The owner can add more; none is ever changed or removed.';
create trigger expense_categories_append_only before update or delete on public.expense_categories
  for each row execute function tcp_private.guard_append_only();
create trigger expense_categories_no_truncate before truncate on public.expense_categories
  for each statement execute function tcp_private.guard_append_only();
create trigger audit_expense_categories after insert or update or delete on public.expense_categories
  for each row execute function tcp_private.write_audit();

-- The 8 agreed on 1 December 2026.
insert into public.expense_categories (name, needs_note, sort_order, created_by) values
  ('Transport', false, 1, null),
  ('Loading and offloading', false, 2, null),
  ('Fuel', false, 3, null),
  ('Utilities', false, 4, null),
  ('Mobile Money fees and levies', false, 5, null),
  ('Bank charges', false, 6, null),
  ('Repairs and maintenance', false, 7, null),
  ('Other', true, 8, null);


-- -----------------------------------------------------------------------------
-- 4. Money movements
--    Signed like payments: money in positive, money out negative.
--      expense       out (-), one of the categories
--      transfer_out  out (-) of one account   } written together, sharing a
--      transfer_in   in  (+) to the other     } transfer_id; never income
--      owner_in      in  (+), the owner's own money put in
--      owner_out     out (-), the owner's own money taken out
--      reversal      the exact opposite of one movement, with a reason
--    A reversal is dated the day it is recorded (like a correction), so a day
--    that has passed never changes after the fact.
-- -----------------------------------------------------------------------------
create table public.money_movements (
  id                    bigint generated always as identity primary key,
  account_id            bigint not null references public.money_accounts (id),
  kind                  text not null check (kind in ('expense', 'transfer_out', 'transfer_in',
                                                      'owner_in', 'owner_out', 'reversal')),
  amount                numeric(14, 2) not null check (amount <> 0),
  moved_on              date not null,
  category_id           bigint references public.expense_categories (id),
  reference             text,
  note                  text,
  transfer_id           uuid,
  reverses_movement_id  bigint unique references public.money_movements (id),
  reason                text,
  request_id            uuid,
  request_fingerprint   text,
  recorded_at           timestamptz not null default now(),
  recorded_by           uuid default auth.uid(),
  constraint money_movements_sign check (
    (kind in ('expense', 'transfer_out', 'owner_out') and amount < 0)
    or (kind in ('transfer_in', 'owner_in') and amount > 0)
    or kind = 'reversal'
  ),
  constraint money_movements_fields check (
    (kind = 'expense') = (category_id is not null)
    and ((kind in ('transfer_out', 'transfer_in')) <= (transfer_id is not null))
    and ((kind = 'reversal') = (reverses_movement_id is not null))
    and (kind <> 'reversal' or (reason is not null and length(trim(reason)) > 0))
  )
);
create index money_movements_account_day_idx on public.money_movements (account_id, moved_on);
create index money_movements_transfer_idx on public.money_movements (transfer_id);
-- One request makes at most one row per account (a transfer: one per leg).
create unique index money_movements_request_idx on public.money_movements (request_id, account_id)
  where request_id is not null;
comment on table public.money_movements is
  'R1: money in or out that is not a customer receipt. Never edited or deleted: a mistake is undone by a reversal.';
create trigger money_movements_append_only before update or delete on public.money_movements
  for each row execute function tcp_private.guard_append_only();
create trigger money_movements_no_truncate before truncate on public.money_movements
  for each statement execute function tcp_private.guard_append_only();
create trigger audit_money_movements after insert or update or delete on public.money_movements
  for each row execute function tcp_private.write_audit();


-- -----------------------------------------------------------------------------
-- 5. Shared helpers for the functions below
-- -----------------------------------------------------------------------------

-- An account that can take a new movement dated p_on: active, and the date
-- between its opening date and today. Locks it (shared) so it cannot be
-- closed or re-opened while the movement is being saved.
create function tcp_private.movement_account(p_account_id bigint, p_on date)
returns public.money_accounts
language plpgsql
set search_path = ''
as $$
declare
  a public.money_accounts;
begin
  select * into a from public.money_accounts where id = p_account_id for share;
  if not found then
    raise exception 'That account does not exist';
  end if;
  if a.status <> 'active' then
    raise exception '% is not active, so nothing can be recorded in it', a.name;
  end if;
  if p_on is null or p_on > tcp_private.ghana_today() then
    raise exception 'The date cannot be in the future';
  end if;
  if p_on < a.opened_on then
    raise exception '% opened on %: nothing can be dated before its opening balance', a.name, to_char(a.opened_on, 'DD Mon YYYY');
  end if;
  return a;
end;
$$;

-- An amount as typed: more than zero, two decimals.
create function tcp_private.movement_amount(p_amount numeric)
returns numeric
language plpgsql immutable
set search_path = ''
as $$
begin
  if p_amount is null or round(p_amount, 2) <= 0 then
    raise exception 'The amount must be more than zero';
  end if;
  if round(p_amount, 2) > 999999999999.99 then
    raise exception 'The amount is too large';
  end if;
  return round(p_amount, 2);
end;
$$;

-- A repeated request: the first row it made, if its details are the same;
-- refused if the same request id came with different details. Null when the
-- request is new. Takes a lock on the request id so two copies of the same
-- request at the same moment take turns.
create function tcp_private.repeat_movement(p_request_id uuid, p_fingerprint text)
returns public.money_movements
language plpgsql
set search_path = ''
as $$
declare
  m public.money_movements;
begin
  if p_request_id is null then
    return null;
  end if;
  perform pg_advisory_xact_lock(hashtextextended('tcp-money-request:' || p_request_id::text, 0));
  select * into m from public.money_movements where request_id = p_request_id order by id limit 1;
  if not found then
    return null;
  end if;
  if m.request_fingerprint is distinct from p_fingerprint then
    raise exception 'This request was already used for a different entry. Start again from the form.';
  end if;
  return m;
end;
$$;

-- A clean optional text: trimmed, empty = none.
create function tcp_private.clean_text(p text, p_max integer)
returns text
language plpgsql immutable
set search_path = ''
as $$
declare
  t text := nullif(trim(coalesce(p, '')), '');
begin
  if t is not null and length(t) > p_max then
    raise exception 'That text is too long (at most % characters)', p_max;
  end if;
  return t;
end;
$$;


-- -----------------------------------------------------------------------------
-- 6. Recording money that is not a customer receipt
-- -----------------------------------------------------------------------------

-- An expense paid from one account. Finance and owner.
create function public.record_expense(
  p_account_id  bigint,
  p_category_id bigint,
  p_amount      numeric,
  p_moved_on    date default null,
  p_note        text default null,
  p_reference   text default null,
  p_request_id  uuid default null
)
returns public.money_movements
language plpgsql security definer
set search_path = ''
as $$
declare
  on_day date := coalesce(p_moved_on, tcp_private.ghana_today());
  amt    numeric;
  cat    public.expense_categories;
  fp     text;
  m      public.money_movements;
begin
  perform tcp_private.require_role('owner', 'finance');
  fp := md5(concat_ws('|', 'expense', p_account_id, p_category_id, round(p_amount, 2), on_day,
                      tcp_private.clean_text(p_note, 500), tcp_private.clean_text(p_reference, 80)));
  m := tcp_private.repeat_movement(p_request_id, fp);
  if m.id is not null then
    return m;
  end if;
  amt := tcp_private.movement_amount(p_amount);
  perform tcp_private.movement_account(p_account_id, on_day);
  select * into cat from public.expense_categories where id = p_category_id;
  if not found then
    raise exception 'Choose one of the expense categories';
  end if;
  if cat.needs_note and tcp_private.clean_text(p_note, 500) is null then
    raise exception 'Add a note saying what the "%" expense was for', cat.name;
  end if;
  insert into public.money_movements (account_id, kind, amount, moved_on, category_id, reference, note,
                                      request_id, request_fingerprint)
  values (p_account_id, 'expense', -amt, on_day, cat.id, tcp_private.clean_text(p_reference, 80),
          tcp_private.clean_text(p_note, 500), p_request_id, fp)
  returning * into m;
  return m;
end;
$$;

-- Money moved from one account to another (for example cash paid into the
-- MoMo wallet). Both legs or neither; never income. Finance and owner.
-- Returns the leg out of p_from_account.
create function public.record_transfer(
  p_from_account bigint,
  p_to_account   bigint,
  p_amount       numeric,
  p_moved_on     date default null,
  p_note         text default null,
  p_reference    text default null,
  p_request_id   uuid default null
)
returns public.money_movements
language plpgsql security definer
set search_path = ''
as $$
declare
  on_day date := coalesce(p_moved_on, tcp_private.ghana_today());
  amt    numeric;
  fp     text;
  tid    uuid := gen_random_uuid();
  m      public.money_movements;
begin
  perform tcp_private.require_role('owner', 'finance');
  fp := md5(concat_ws('|', 'transfer', p_from_account, p_to_account, round(p_amount, 2), on_day,
                      tcp_private.clean_text(p_note, 500), tcp_private.clean_text(p_reference, 80)));
  m := tcp_private.repeat_movement(p_request_id, fp);
  if m.id is not null then
    -- The leg out, whichever row the repeat found first.
    select * into m from public.money_movements
     where transfer_id = m.transfer_id and kind = 'transfer_out';
    return m;
  end if;
  if p_from_account is not distinct from p_to_account then
    raise exception 'A transfer needs two different accounts';
  end if;
  amt := tcp_private.movement_amount(p_amount);
  -- Lock in id order so two transfers between the same pair never deadlock.
  perform tcp_private.movement_account(least(p_from_account, p_to_account), on_day);
  perform tcp_private.movement_account(greatest(p_from_account, p_to_account), on_day);
  insert into public.money_movements (account_id, kind, amount, moved_on, reference, note, transfer_id,
                                      request_id, request_fingerprint)
  values (p_to_account, 'transfer_in', amt, on_day, tcp_private.clean_text(p_reference, 80),
          tcp_private.clean_text(p_note, 500), tid, p_request_id, fp);
  insert into public.money_movements (account_id, kind, amount, moved_on, reference, note, transfer_id,
                                      request_id, request_fingerprint)
  values (p_from_account, 'transfer_out', -amt, on_day, tcp_private.clean_text(p_reference, 80),
          tcp_private.clean_text(p_note, 500), tid, p_request_id, fp)
  returning * into m;
  return m;
end;
$$;

-- The owner's own money put into, or taken out of, an account. Owner only.
create function public.record_owner_money(
  p_account_id bigint,
  p_direction  text,
  p_amount     numeric,
  p_moved_on   date default null,
  p_note       text default null,
  p_request_id uuid default null
)
returns public.money_movements
language plpgsql security definer
set search_path = ''
as $$
declare
  on_day date := coalesce(p_moved_on, tcp_private.ghana_today());
  amt    numeric;
  fp     text;
  m      public.money_movements;
begin
  perform tcp_private.require_role('owner');
  if p_direction is null or p_direction not in ('in', 'out') then
    raise exception 'Say whether the owner''s money went in or out';
  end if;
  fp := md5(concat_ws('|', 'owner_' || p_direction, p_account_id, round(p_amount, 2), on_day,
                      tcp_private.clean_text(p_note, 500)));
  m := tcp_private.repeat_movement(p_request_id, fp);
  if m.id is not null then
    return m;
  end if;
  amt := tcp_private.movement_amount(p_amount);
  perform tcp_private.movement_account(p_account_id, on_day);
  insert into public.money_movements (account_id, kind, amount, moved_on, note, request_id, request_fingerprint)
  values (p_account_id, 'owner_' || p_direction, case p_direction when 'in' then amt else -amt end,
          on_day, tcp_private.clean_text(p_note, 500), p_request_id, fp)
  returning * into m;
  return m;
end;
$$;

-- Undo a movement entered wrongly: a new row with the opposite amount, dated
-- today, with a reason. A transfer is undone whole (both legs). Each
-- movement can be reversed once; a reversal is never reversed. Finance and
-- owner; owner money only by the owner. The account may have closed since:
-- a reversal only puts the record right. Returns the reversal row (for a
-- transfer, the one undoing the leg out).
create function public.reverse_movement(
  p_movement_id bigint,
  p_reason      text,
  p_request_id  uuid default null
)
returns public.money_movements
language plpgsql security definer
set search_path = ''
as $$
declare
  orig  public.money_movements;
  leg   public.money_movements;
  fp    text;
  tid   uuid := gen_random_uuid();
  first public.money_movements;
  m     public.money_movements;
begin
  perform tcp_private.require_role('owner', 'finance');
  select * into orig from public.money_movements where id = p_movement_id;
  if not found then
    raise exception 'That entry does not exist';
  end if;
  if orig.kind in ('owner_in', 'owner_out') then
    perform tcp_private.require_role('owner');
  end if;
  fp := md5(concat_ws('|', 'reversal', coalesce(orig.transfer_id::text, orig.id::text), tcp_private.clean_text(p_reason, 500)));
  m := tcp_private.repeat_movement(p_request_id, fp);
  if m.id is not null then
    if m.transfer_id is not null then
      select * into m from public.money_movements r
       where r.transfer_id = m.transfer_id
         and (select o.kind from public.money_movements o where o.id = r.reverses_movement_id) = 'transfer_out';
    end if;
    return m;
  end if;
  if orig.kind = 'reversal' then
    raise exception 'A reversal cannot itself be reversed; record the entry again instead';
  end if;
  if tcp_private.clean_text(p_reason, 500) is null then
    raise exception 'Give the reason this entry is being reversed';
  end if;
  -- Every row being undone: the movement, or both legs of a transfer.
  -- Locked so two reversals of the same entry at once take turns.
  for leg in
    select * from public.money_movements
     where (orig.transfer_id is not null and transfer_id = orig.transfer_id and kind in ('transfer_in', 'transfer_out'))
        or id = orig.id
     order by id
     for update
  loop
    if exists (select 1 from public.money_movements where reverses_movement_id = leg.id) then
      raise exception 'This entry has already been reversed';
    end if;
    insert into public.money_movements (account_id, kind, amount, moved_on, transfer_id, reverses_movement_id,
                                        reason, request_id, request_fingerprint)
    values (leg.account_id, 'reversal', -leg.amount, tcp_private.ghana_today(),
            case when orig.transfer_id is not null then tid end, leg.id,
            tcp_private.clean_text(p_reason, 500), p_request_id, fp)
    returning * into m;
    if leg.kind = 'transfer_out' or first.id is null then
      first := m;
    end if;
  end loop;
  return first;
end;
$$;


-- -----------------------------------------------------------------------------
-- 7. The owner's account actions
-- -----------------------------------------------------------------------------

-- A new account, not yet active: it receives nothing until activated.
create function public.add_money_account(
  p_name        text,
  p_kind        text,
  p_provider    text default null,
  p_last_digits text default null,
  p_request_id  uuid default null
)
returns public.money_accounts
language plpgsql security definer
set search_path = ''
as $$
declare
  a public.money_accounts;
begin
  perform tcp_private.require_role('owner');
  if p_request_id is not null then
    perform pg_advisory_xact_lock(hashtextextended('tcp-money-request:' || p_request_id::text, 0));
    select * into a from public.money_accounts where request_id = p_request_id;
    if found then
      if a.name <> trim(p_name) or a.kind <> p_kind then
        raise exception 'This request was already used for a different account. Start again from the form.';
      end if;
      return a;
    end if;
  end if;
  if tcp_private.clean_text(p_name, 60) is null then
    raise exception 'Give the account a name';
  end if;
  if p_kind is null or p_kind not in ('cash', 'mobile_money', 'bank') then
    raise exception 'Choose the kind of account: cash, Mobile Money or bank';
  end if;
  if exists (select 1 from public.money_accounts where lower(name) = lower(trim(p_name))) then
    raise exception 'There is already an account called %', trim(p_name);
  end if;
  -- Only the last 4 digits are ever stored, never a full account number.
  if nullif(trim(coalesce(p_last_digits, '')), '') !~ '^[0-9]{4}$' then
    raise exception 'Enter only the last 4 digits of the account number';
  end if;
  insert into public.money_accounts (name, kind, provider, last_digits, status, request_id)
  values (trim(p_name), p_kind, tcp_private.clean_text(p_provider, 40),
          nullif(trim(coalesce(p_last_digits, '')), ''), 'not_yet_active', p_request_id)
  returning * into a;
  return a;
end;
$$;

-- Start using an account: its opening date and the money in it that morning,
-- before that day's first transaction.
create function public.activate_money_account(
  p_account_id      bigint,
  p_opened_on       date,
  p_opening_balance numeric
)
returns public.money_accounts
language plpgsql security definer
set search_path = ''
as $$
declare
  a public.money_accounts;
begin
  perform tcp_private.require_role('owner');
  select * into a from public.money_accounts where id = p_account_id for update;
  if not found then
    raise exception 'That account does not exist';
  end if;
  -- Asked again after it worked (a retry): the same answer.
  if a.status = 'active' and a.opened_on = p_opened_on and a.opening_balance = round(p_opening_balance, 2) then
    return a;
  end if;
  if a.status <> 'not_yet_active' then
    raise exception '% is already % and cannot be activated', a.name, replace(a.status, '_', ' ');
  end if;
  if p_opened_on is null or p_opened_on > tcp_private.ghana_today() then
    raise exception 'The opening date cannot be in the future';
  end if;
  if p_opening_balance is null or round(p_opening_balance, 2) < 0 then
    raise exception 'The opening balance must be zero or more';
  end if;
  if exists (select 1 from public.money_accounts where kind = a.kind and status = 'active') then
    raise exception 'Another % account is already active. Close it first: for now TCP uses one active account of each kind.',
      case a.kind when 'cash' then 'cash' when 'mobile_money' then 'Mobile Money' else 'bank' end;
  end if;
  perform set_config('tcp.money_account_change', 'on', true);
  update public.money_accounts
     set status = 'active', opened_on = p_opened_on, opening_balance = round(p_opening_balance, 2),
         opening_reason = 'Activated'
   where id = a.id
  returning * into a;
  perform set_config('tcp.money_account_change', 'off', true);
  return a;
end;
$$;

-- Set an active account's opening date and balance again (for example the
-- real cash count at go-live). The old values stay in the audit log.
-- Refused if a movement is dated before the new opening date.
create function public.set_account_opening(
  p_account_id      bigint,
  p_opened_on       date,
  p_opening_balance numeric,
  p_reason          text
)
returns public.money_accounts
language plpgsql security definer
set search_path = ''
as $$
declare
  a public.money_accounts;
begin
  perform tcp_private.require_role('owner');
  select * into a from public.money_accounts where id = p_account_id for update;
  if not found then
    raise exception 'That account does not exist';
  end if;
  if a.status <> 'active' then
    raise exception 'Only an active account''s opening balance can be set';
  end if;
  if tcp_private.clean_text(p_reason, 500) is null then
    raise exception 'Give the reason the opening balance is being set';
  end if;
  if p_opened_on is null or p_opened_on > tcp_private.ghana_today() then
    raise exception 'The opening date cannot be in the future';
  end if;
  if p_opening_balance is null or round(p_opening_balance, 2) < 0 then
    raise exception 'The opening balance must be zero or more';
  end if;
  if exists (select 1 from public.money_movements where account_id = a.id and moved_on < p_opened_on) then
    raise exception 'Some entries in % are dated before %; the opening date cannot move past them',
      a.name, to_char(p_opened_on, 'DD Mon YYYY');
  end if;
  perform set_config('tcp.money_account_change', 'on', true);
  update public.money_accounts
     set opened_on = p_opened_on, opening_balance = round(p_opening_balance, 2),
         opening_reason = tcp_private.clean_text(p_reason, 500)
   where id = a.id
  returning * into a;
  perform set_config('tcp.money_account_change', 'off', true);
  return a;
end;
$$;

-- Stop using an account. Its history stays; nothing new can go into it, and
-- a closed account never changes again.
create function public.close_money_account(
  p_account_id bigint,
  p_reason     text
)
returns public.money_accounts
language plpgsql security definer
set search_path = ''
as $$
declare
  a public.money_accounts;
begin
  perform tcp_private.require_role('owner');
  select * into a from public.money_accounts where id = p_account_id for update;
  if not found then
    raise exception 'That account does not exist';
  end if;
  if a.status = 'closed' then
    return a;
  end if;
  if tcp_private.clean_text(p_reason, 500) is null then
    raise exception 'Give the reason the account is being closed';
  end if;
  perform set_config('tcp.money_account_change', 'on', true);
  update public.money_accounts
     set status = 'closed', closed_on = tcp_private.ghana_today(),
         close_reason = tcp_private.clean_text(p_reason, 500)
   where id = a.id
  returning * into a;
  perform set_config('tcp.money_account_change', 'off', true);
  return a;
end;
$$;

-- A new expense category. Owner only.
create function public.add_expense_category(
  p_name      text,
  p_needs_note boolean default false
)
returns public.expense_categories
language plpgsql security definer
set search_path = ''
as $$
declare
  c public.expense_categories;
begin
  perform tcp_private.require_role('owner');
  if tcp_private.clean_text(p_name, 60) is null then
    raise exception 'Give the category a name';
  end if;
  select * into c from public.expense_categories where lower(name) = lower(trim(p_name));
  if found then
    return c;   -- already there (or a retry): the same category
  end if;
  insert into public.expense_categories (name, needs_note, sort_order)
  values (trim(p_name), coalesce(p_needs_note, false),
          (select coalesce(max(sort_order), 0) + 1 from public.expense_categories))
  returning * into c;
  return c;
end;
$$;


-- -----------------------------------------------------------------------------
-- 8. Balances
-- -----------------------------------------------------------------------------

-- Every row that moves an account's money, with the day it counts on and
-- whether it counts (see the header). Read only; used by the two functions
-- below.
create function tcp_private.money_entries()
returns table (account_id bigint, day date, amount numeric, source text, source_id bigint, counted boolean)
language sql stable
set search_path = ''
as $$
  select pa.account_id, p.paid_on, p.amount, p.kind, p.id,
         a.opened_on is not null and case p.kind
           when 'correction' then o.paid_on >= a.opened_on
           else p.paid_on >= a.opened_on end
    from public.payments p
    join public.payment_accounts pa on pa.payment_id = p.id
    join public.money_accounts a on a.id = pa.account_id
    left join public.payments o on o.id = p.reverses_payment_id
  union all
  select m.account_id, m.moved_on, m.amount, m.kind, m.id, true
    from public.money_movements m;
$$;

-- Each account's position on a day: the opening balance, the book balance at
-- the start of the day, money in and out during it, and the book balance at
-- its close. Balances are null before the account's opening date, and for an
-- account with no opening (the old bank account). Finance and owner.
create function public.account_position(p_day date default null)
returns table (
  account_id      bigint,
  name            text,
  kind            text,
  provider        text,
  last_digits     text,
  status          text,
  opened_on       date,
  opening_balance numeric,
  start_balance   numeric,
  money_in        numeric,
  money_out       numeric,
  book_balance    numeric
)
language plpgsql stable security definer
set search_path = ''
as $$
declare
  d date := coalesce(p_day, tcp_private.ghana_today());
begin
  perform tcp_private.require_role('owner', 'finance');
  return query
  select a.id, a.name, a.kind, a.provider, a.last_digits, a.status, a.opened_on, a.opening_balance,
         case when a.opened_on <= d then a.opening_balance + coalesce(sum(e.amount) filter (where e.day < d), 0) end,
         case when a.opened_on <= d then coalesce(sum(e.amount) filter (where e.day = d and e.amount > 0), 0) end,
         case when a.opened_on <= d then coalesce(-sum(e.amount) filter (where e.day = d and e.amount < 0), 0) end,
         case when a.opened_on <= d then a.opening_balance + coalesce(sum(e.amount) filter (where e.day <= d), 0) end
    from public.money_accounts a
    left join tcp_private.money_entries() e on e.account_id = a.id and e.counted
   where a.status <> 'not_yet_active' or a.opened_on is not null
   group by a.id
   order by case a.status when 'active' then 0 when 'not_yet_active' then 1 else 2 end, a.id;
end;
$$;

-- Everything the Money tab shows for one day: each account's position, the
-- day's rows (receipts and movements) with their details, the expense
-- categories, and every account (for the owner's account actions).
-- Finance and owner.
create function public.money_overview(p_day date default null)
returns jsonb
language plpgsql stable security definer
set search_path = ''
as $$
declare
  d   date := coalesce(p_day, tcp_private.ghana_today());
  out jsonb;
begin
  perform tcp_private.require_role('owner', 'finance');
  if d > tcp_private.ghana_today() then
    raise exception 'That day has not happened yet';
  end if;
  select jsonb_build_object(
    'day', d,
    'today', tcp_private.ghana_today(),
    'positions', coalesce((select jsonb_agg(to_jsonb(p) || jsonb_build_object(
                    'below_zero', p.book_balance < 0)) from public.account_position(d) p), '[]'),
    'accounts', coalesce((select jsonb_agg(jsonb_build_object(
                    'id', a.id, 'name', a.name, 'kind', a.kind, 'provider', a.provider,
                    'last_digits', a.last_digits, 'status', a.status, 'opened_on', a.opened_on,
                    'opening_balance', a.opening_balance, 'closed_on', a.closed_on) order by a.id)
                  from public.money_accounts a), '[]'),
    'categories', coalesce((select jsonb_agg(jsonb_build_object(
                    'id', c.id, 'name', c.name, 'needs_note', c.needs_note) order by c.sort_order, c.id)
                  from public.expense_categories c), '[]'),
    'rows', coalesce((select jsonb_agg(r order by r ->> 'recorded_at', (r ->> 'id')::bigint) from (
        select jsonb_build_object(
                 'type', 'receipt', 'id', p.id, 'kind', p.kind, 'account_id', pa.account_id,
                 'amount', p.amount, 'day', p.paid_on, 'recorded_at', p.recorded_at,
                 'receipt_no', p.receipt_no, 'invoice_id', p.invoice_id, 'invoice_no', i.invoice_no,
                 'reference', p.reference, 'counted', e.counted) as r
          from public.payments p
          join public.payment_accounts pa on pa.payment_id = p.id
          join public.invoices i on i.id = p.invoice_id
          join tcp_private.money_entries() e on e.source_id = p.id and e.source in ('payment', 'correction', 'refund')
         where p.paid_on = d
        union all
        select jsonb_build_object(
                 'type', 'movement', 'id', m.id, 'kind', m.kind, 'account_id', m.account_id,
                 'amount', m.amount, 'day', m.moved_on, 'recorded_at', m.recorded_at,
                 'category', c.name, 'note', m.note, 'reference', m.reference, 'reason', m.reason,
                 'transfer_id', m.transfer_id,
                 'other_account_id', (select o.account_id from public.money_movements o
                                       where o.transfer_id = m.transfer_id and o.id <> m.id
                                         and m.kind in ('transfer_in', 'transfer_out') limit 1),
                 'reverses_movement_id', m.reverses_movement_id,
                 'reversed', exists (select 1 from public.money_movements r where r.reverses_movement_id = m.id),
                 'counted', true)
          from public.money_movements m
          left join public.expense_categories c on c.id = m.category_id
         where m.moved_on = d
      ) x), '[]')
  ) into out;
  return out;
end;
$$;


-- -----------------------------------------------------------------------------
-- 9. Who can reach what
--    The tables are read and written only through the functions above.
-- -----------------------------------------------------------------------------
alter table public.money_accounts     enable row level security;
alter table public.payment_accounts   enable row level security;
alter table public.expense_categories enable row level security;
alter table public.money_movements    enable row level security;
revoke all on public.money_accounts, public.payment_accounts, public.expense_categories,
              public.money_movements
  from public, anon, authenticated, service_role;
revoke all on all sequences in schema public from anon, authenticated, service_role;

revoke all on function tcp_private.account_kind_for_method(text) from public, anon, authenticated, service_role;
revoke all on function tcp_private.guard_money_accounts() from public, anon, authenticated, service_role;
revoke all on function tcp_private.account_for_new_payment(text, text, bigint, date) from public, anon, authenticated, service_role;
revoke all on function tcp_private.link_payment_account() from public, anon, authenticated, service_role;
revoke all on function tcp_private.movement_account(bigint, date) from public, anon, authenticated, service_role;
revoke all on function tcp_private.movement_amount(numeric) from public, anon, authenticated, service_role;
revoke all on function tcp_private.repeat_movement(uuid, text) from public, anon, authenticated, service_role;
revoke all on function tcp_private.clean_text(text, integer) from public, anon, authenticated, service_role;
revoke all on function tcp_private.money_entries() from public, anon, authenticated, service_role;
revoke all on function tcp_private.bank_receipts_allowed() from public, anon, authenticated, service_role;
revoke all on function tcp_private.check_new_payment() from public, anon, authenticated, service_role;

revoke all on function
  public.record_expense(bigint, bigint, numeric, date, text, text, uuid),
  public.record_transfer(bigint, bigint, numeric, date, text, text, uuid),
  public.record_owner_money(bigint, text, numeric, date, text, uuid),
  public.reverse_movement(bigint, text, uuid),
  public.add_money_account(text, text, text, text, uuid),
  public.activate_money_account(bigint, date, numeric),
  public.set_account_opening(bigint, date, numeric, text),
  public.close_money_account(bigint, text),
  public.add_expense_category(text, boolean),
  public.account_position(date),
  public.money_overview(date)
  from public, anon, authenticated, service_role;
grant execute on function
  public.record_expense(bigint, bigint, numeric, date, text, text, uuid),
  public.record_transfer(bigint, bigint, numeric, date, text, text, uuid),
  public.record_owner_money(bigint, text, numeric, date, text, uuid),
  public.reverse_movement(bigint, text, uuid),
  public.add_money_account(text, text, text, text, uuid),
  public.activate_money_account(bigint, date, numeric),
  public.set_account_opening(bigint, date, numeric, text),
  public.close_money_account(bigint, text),
  public.add_expense_category(text, boolean),
  public.account_position(date),
  public.money_overview(date)
  to authenticated;
