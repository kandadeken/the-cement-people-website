-- =============================================================================
-- Starting price list (seed data)
--
-- The 19 products on thecementpeople.com today, copied from
-- web/src/data/products.json on 21 November 2026 (prices and the 20 mm rod
-- updated 29 November 2026). Supabase loads this file
-- into local and test databases. For the real project it is the starting
-- price list, loaded once at go-live (see DEPLOYMENT.md); after that, prices
-- are changed in the admin system, not here.
-- =============================================================================

-- The live catalogue may only be written by a release's confirmation step
-- (see the catalogue migration of 28 November 2026); loading the starting
-- price list is the one other time it is written, so it says so here.
select set_config('tcp.catalogue_confirm', 'on', false);

insert into public.products (site_id, name, category, unit, current_price, listed, price_visible) values
  ('c1', 'Supacem 32.5R', 'Cement', '50 kg bag', 75.00, true, true),
  ('c2', 'Supacem 42.5R', 'Cement', '50 kg bag', 100.00, true, true),
  ('c3', 'Dzata 42.5R', 'Cement', '50 kg bag', 110.00, true, true),
  ('c4', 'Ghacem Waterproof 42.5N', 'Cement', '50 kg bag', 120.00, true, true),
  ('i1', 'Iron rod 16 mm', 'Iron Rods (Single Piece)', '30 ft rod', 100.00, true, true),
  ('i2', 'Iron rod 14 mm', 'Iron Rods (Single Piece)', '30 ft rod', 75.00, true, true),
  ('i3', 'Iron rod 12 mm', 'Iron Rods (Single Piece)', '30 ft rod', 55.00, true, true),
  ('i4', 'Iron rod 11.5 mm', 'Iron Rods (Single Piece)', '30 ft rod', 48.00, true, true),
  ('i5', 'Iron rod 10 mm', 'Iron Rods (Single Piece)', '30 ft rod', 40.00, true, true),
  ('i6', 'Iron rod 8 mm', 'Iron Rods (Single Piece)', '30 ft rod', 25.00, true, true),
  ('j1', 'Iron rod 16 mm', 'Iron Rods (Per Ton)', 'ton', 6800.00, true, true),
  ('j2', 'Iron rod 14 mm', 'Iron Rods (Per Ton)', 'ton', 6800.00, true, true),
  ('j3', 'Iron rod 12 mm', 'Iron Rods (Per Ton)', 'ton', 6800.00, true, true),
  ('j4', 'Iron rod 11.5 mm', 'Iron Rods (Per Ton)', 'ton', 6800.00, true, true),
  ('j5', 'Iron rod 10 mm', 'Iron Rods (Per Ton)', 'ton', 6800.00, true, true),
  ('j6', 'Iron rod 8 mm', 'Iron Rods (Per Ton)', 'ton', 6800.00, true, true),
  ('i8', 'Binding wire', 'Binding Wire', 'roll', 60.00, true, true),
  -- Added 29 Nov 2026 (PR #46). Listed last so the numbers of the products
  -- above stay the same; sort_order below puts them first in each rods tab.
  ('i7', 'Iron rod 20 mm', 'Iron Rods (Single Piece)', '30 ft rod', 160.00, true, true),
  ('j7', 'Iron rod 20 mm', 'Iron Rods (Per Ton)', 'ton', 7200.00, true, true);

-- The website's order, photos and size tags (as in products.json).
update public.products p
   set sort_order = v.sort_order, image_path = v.image_path,
       image_alt = v.image_alt, size_label = v.size_label
  from (values
    ('c1', 10, '/images/products/supacem-32-5.webp', 'Supacem Supa Fast 32.5R bag, green and kraft brown', null),
    ('c2', 20, '/images/products/supacem-42-5.webp', 'Supacem Supa Power 42.5R bag, kraft brown with black panel', null),
    ('c3', 30, '/images/products/dzata-42-5.webp', 'Dzata 42.5R bag, kraft brown with black and white lion panel', null),
    ('c4', 40, '/images/products/ghacem-waterproof-42-5.webp', 'Ghacem Super Strong Waterproof 42.5N bag, black and yellow panel with blue waves', null),
    ('i7', 5, null, null, '20 mm'), ('j7', 5, null, null, '20 mm'),
    ('i1', 10, null, null, '16 mm'), ('i2', 20, null, null, '14 mm'), ('i3', 30, null, null, '12 mm'),
    ('i4', 40, null, null, '11.5 mm'), ('i5', 50, null, null, '10 mm'), ('i6', 60, null, null, '8 mm'),
    ('j1', 10, null, null, '16 mm'), ('j2', 20, null, null, '14 mm'), ('j3', 30, null, null, '12 mm'),
    ('j4', 40, null, null, '11.5 mm'), ('j5', 50, null, null, '10 mm'), ('j6', 60, null, null, '8 mm'),
    ('i8', 10, '/images/products/binding-wire.webp', 'Coil of black annealed binding wire', null)
  ) as v(site_id, sort_order, image_path, image_alt, size_label)
 where p.site_id = v.site_id;
select set_config('tcp.catalogue_confirm', '', false);

-- Release 1: the starting catalogue, which is what the website shows.
select tcp_private.adopt_catalogue_baseline();
