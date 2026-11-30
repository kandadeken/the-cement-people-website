-- =============================================================================
-- tcp-test ONLY: bring the test database's price list in line with the
-- website after PR #46 (30 November 2026)
--
-- Why
--   PR #46 changed the website's price list (web/src/data/products.json) and
--   the seed, but a seed never reaches an existing database, so tcp-test
--   still has the price list from before PR #46. Catalogue pull request 1
--   (PR #45) makes "release 1" from whatever the database holds when it is
--   merged, and release 1 must be what thecementpeople.com shows.
--
-- What it does (prices confirmed by Daniel, 30 Nov 2026)
--   Supacem 42.5R (c2)     GH₵98  -> GH₵100
--   Iron rod 16 mm (i1)    GH₵102 -> GH₵100
--   Iron rod 12 mm (i3)    GH₵58  -> GH₵55
--   adds Iron rod 20 mm:   i7 GH₵160 a piece, j7 GH₵7,200 a ton (45 x 160)
--   Invoices keep the prices copied onto their lines: nothing issued changes.
--
-- Why it is not part of a migration (ChatGPT, 30 Nov 2026)
--   Migrations run in every environment. This is test data, so it is a
--   separate script, run once, by hand, in the tcp-test SQL editor, BEFORE
--   PR #45 is merged. It refuses to run anywhere else: unless the database is
--   exactly tcp-test's pre-PR-#46 price list (17 products, those three old
--   prices, no 20 mm rods) and the catalogue migration is not yet applied,
--   it stops without changing anything.
-- =============================================================================
begin;

do $$
declare
  n integer;
begin
  if exists (select 1 from pg_tables where schemaname = 'public' and tablename = 'catalogue_releases') then
    raise exception 'Stopped, nothing changed: the catalogue migration is already applied; this script is only for before PR #45 is merged';
  end if;
  select count(*) into n from public.products;
  if n <> 17
     or (select current_price from public.products where site_id = 'c2') is distinct from 98
     or (select current_price from public.products where site_id = 'i1') is distinct from 102
     or (select current_price from public.products where site_id = 'i3') is distinct from 58
     or exists (select 1 from public.products where site_id in ('i7', 'j7')) then
    raise exception 'Stopped, nothing changed: this is not tcp-test''s price list from before PR #46 (% products)', n;
  end if;
end $$;

update public.products set current_price = 100.00 where site_id = 'c2';
update public.products set current_price = 100.00 where site_id = 'i1';
update public.products set current_price = 55.00  where site_id = 'i3';
insert into public.products (site_id, name, category, unit, current_price, published, price_visible) values
  ('i7', 'Iron rod 20 mm', 'Iron Rods (Single Piece)', '30 ft rod', 160.00, true, true),
  ('j7', 'Iron rod 20 mm', 'Iron Rods (Per Ton)', 'ton', 7200.00, true, true);

-- The result, for the record: 19 products, the website's prices.
select site_id, name, unit, current_price from public.products order by category, site_id;

commit;
