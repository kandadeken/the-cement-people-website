-- =============================================================================
-- Test helpers and test people (local tests ONLY)
--
-- Loaded after the migration and the seed. Creates:
--   - tcp_test.ok(condition, message): stops the test with the message if the
--     condition is false
--   - tcp_test.fails(sql, expected words): runs a statement that SHOULD be
--     refused and checks the refusal message contains the expected words
--   - five test logins with fixed ids, used by every test file:
--       owner    11111111-...  (role owner, like Daniel)
--       sales    22222222-...  (role sales)
--       finance  33333333-...  (role finance)
--       stranger 44444444-...  (logged in, but not staff)
--       retired  55555555-...  (staff, but switched off)
--
-- How a test acts as someone:
--   set request.jwt.claim.sub = '11111111-1111-1111-1111-111111111111';
--   set role authenticated;
--   ... do things ...
--   reset role;
-- =============================================================================

create schema tcp_test;
grant usage on schema tcp_test to anon, authenticated, service_role;

create function tcp_test.ok(condition boolean, message text)
returns void
language plpgsql
as $$
begin
  if condition is distinct from true then
    raise exception 'TEST FAILED: %', message;
  end if;
end;
$$;

create function tcp_test.fails(statement text, expected text)
returns void
language plpgsql
as $$
begin
  begin
    execute statement;
  exception when others then
    if position(lower(expected) in lower(sqlerrm)) = 0 then
      raise exception 'TEST FAILED: "%" was refused, but with "%" instead of "%"',
        statement, sqlerrm, expected;
    end if;
    return;
  end;
  raise exception 'TEST FAILED: "%" should have been refused (expected "%")', statement, expected;
end;
$$;

-- Value of one column from a query, as text (keeps the tests short).
create function tcp_test.val(query text)
returns text
language plpgsql
as $$
declare
  result text;
begin
  execute query into result;
  return result;
end;
$$;

grant execute on all functions in schema tcp_test to anon, authenticated, service_role;

-- Change a product's live values, as a confirmed release would (tests only:
-- the real confirmation step arrives in catalogue pull request 2). Runs
-- with full rights but keeps the caller as the audit log's actor.
create function tcp_test.set_live_product(p_site_id text, p_name text, p_category text, p_unit text, p_price numeric)
returns void
language plpgsql security definer
as $$
begin
  perform set_config('tcp.catalogue_confirm', 'on', true);
  update public.products set name = p_name, category = p_category, unit = p_unit, current_price = p_price
   where site_id = p_site_id;
  perform set_config('tcp.catalogue_confirm', '', true);
end;
$$;

-- Add a live product (tests only), making its category if needed.
create function tcp_test.put_product(p_site_id text, p_name text, p_category text, p_unit text,
                                     p_price numeric, p_listed boolean default true,
                                     p_price_visible boolean default true)
returns void
language plpgsql security definer
as $$
begin
  perform set_config('tcp.catalogue_confirm', 'on', true);
  insert into public.categories (name, sort_order) values (p_category, 800) on conflict (name) do nothing;
  insert into public.products (site_id, name, category, unit, current_price, listed, price_visible)
  values (p_site_id, p_name, p_category, p_unit, p_price, p_listed, p_price_visible);
  perform set_config('tcp.catalogue_confirm', '', true);
end;
$$;

-- R1 (20261207140000): a bank receipt needs an active bank account. Tests
-- that record bank receipts open a "Test bank" (opened long ago with GH₵0,
-- so every test receipt counts) and may close it again. Tests only: real
-- accounts are added and activated by the owner's account functions.
create function tcp_test.open_test_bank()
returns bigint
language plpgsql security definer
as $$
declare
  acct bigint;
begin
  select id into acct from public.money_accounts where kind = 'bank' and status = 'active';
  if acct is null then
    insert into public.money_accounts (name, kind, status, opened_on, opening_balance, opening_reason)
    values ('Test bank ' || (select count(*) + 1 from public.money_accounts where kind = 'bank'),
            'bank', 'active', date '2000-01-01', 0, 'tests')
    returning id into acct;
  end if;
  return acct;
end;
$$;
create function tcp_test.close_test_bank()
returns void
language plpgsql security definer
as $$
begin
  perform set_config('tcp.money_account_change', 'on', true);
  update public.money_accounts set status = 'closed', closed_on = current_date, close_reason = 'tests'
   where kind = 'bank' and status = 'active';
  perform set_config('tcp.money_account_change', 'off', true);
end;
$$;

grant execute on all functions in schema tcp_test to anon, authenticated, service_role;

insert into auth.users (id, email) values
  ('11111111-1111-1111-1111-111111111111', 'owner@test.local'),
  ('22222222-2222-2222-2222-222222222222', 'sales@test.local'),
  ('33333333-3333-3333-3333-333333333333', 'finance@test.local'),
  ('44444444-4444-4444-4444-444444444444', 'stranger@test.local'),
  ('55555555-5555-5555-5555-555555555555', 'retired@test.local');

insert into public.staff (user_id, full_name, role, active) values
  ('11111111-1111-1111-1111-111111111111', 'Test Owner',   'owner',   true),
  ('22222222-2222-2222-2222-222222222222', 'Test Sales',   'sales',   true),
  ('33333333-3333-3333-3333-333333333333', 'Test Finance', 'finance', true),
  ('55555555-5555-5555-5555-555555555555', 'Test Retired', 'owner',   false);
