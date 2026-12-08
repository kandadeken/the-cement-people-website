-- Catalogue pull request 1 (Catalogue and Publishing Design v1.3).
-- Drafts and their history, releases, the live-values guard, the notice,
-- backup records, permissions, and the promise that nothing here can change
-- a live price, an invoice or the website.
\set QUIET on
\set owner   '''11111111-1111-1111-1111-111111111111'''
\set sales   '''22222222-2222-2222-2222-222222222222'''
\set finance '''33333333-3333-3333-3333-333333333333'''

-- ===================================================== A. the starting point
-- Release 1 is the catalogue as loaded, and the website shows it.
select tcp_test.ok((select count(*) from public.catalogue_releases) = 1, 'A1 one release: the baseline');
select tcp_test.ok((select r.release_no from public.site_live l join public.catalogue_releases r on r.id = l.release_id) = 1,
                   'A2 the website shows release 1');
select tcp_test.ok((select how from public.site_live) = 'baseline', 'A3 marked as the baseline');
select tcp_test.ok((select fingerprint = tcp_private.release_fingerprint(release_no, catalogue)
                      from public.catalogue_releases where release_no = 1), 'A4 fingerprint recomputes');
select tcp_test.ok((select jsonb_array_length(catalogue -> 'products') from public.catalogue_releases where release_no = 1) = 19,
                   'A5 19 products in release 1');
select tcp_test.ok((select jsonb_array_length(catalogue -> 'categories') from public.catalogue_releases where release_no = 1) = 4,
                   'A6 4 categories in release 1');
-- The same values the website file has (spot checks across every kind).
select tcp_test.ok((select x from public.catalogue_releases r, jsonb_array_elements(r.catalogue -> 'products') x
                     where r.release_no = 1 and x ->> 'site_id' = 'c1')
                   @> '{"name": "Supacem 32.5R", "category": "Cement", "unit": "50 kg bag", "price": 75.00,
                        "show_price": true, "availability": "available", "listed": true,
                        "image": "/images/products/supacem-32-5.webp"}', 'A7 c1 as on the website');
select tcp_test.ok((select x ->> 'size' from public.catalogue_releases r, jsonb_array_elements(r.catalogue -> 'products') x
                     where r.release_no = 1 and x ->> 'site_id' = 'j4') = '11.5 mm', 'A8 size tag kept');
select tcp_test.ok((select x ->> 'note' from public.catalogue_releases r, jsonb_array_elements(r.catalogue -> 'categories') x
                     where r.release_no = 1 and x ->> 'name' = 'Iron Rods (Single Piece)')
                   = 'Sold by the piece. Each rod is 30 ft long.', 'A9 category note kept');
-- The website's order: categories, then products within them.
select tcp_test.ok((select string_agg(x ->> 'site_id', ',' order by n) from public.catalogue_releases r,
                      jsonb_array_elements(r.catalogue -> 'products') with ordinality as t(x, n) where r.release_no = 1)
                   = 'c1,c2,c3,c4,i7,i1,i2,i3,i4,i5,i6,j7,j1,j2,j3,j4,j5,j6,i8', 'A10 the website order (20 mm first)');
select tcp_test.ok((select count(*) from public.site_publish_requests) = 0, 'A11 nothing queued');

-- ======================================================= B. the live guard
-- Even with full database rights, live values cannot be written directly.
select tcp_test.fails($$update public.products set current_price = 1 where site_id = 'c1'$$, 'confirmed live');
select tcp_test.fails($$update public.products set listed = false where site_id = 'c1'$$, 'confirmed live');
select tcp_test.fails($$insert into public.products (site_id, name, category, unit, current_price) values ('z9', 'Z', 'Cement', 'bag', 1)$$, 'confirmed live');
select tcp_test.fails($$update public.categories set note = 'x' where name = 'Cement'$$, 'confirmed live');
select tcp_test.fails($$delete from public.categories where name = 'Binding Wire'$$, 'confirmed live');
select tcp_test.fails($$update public.site_live set how = 'confirmed'$$, 'confirmed live');
-- The browser has no write access at all, and cannot read the new tables.
set request.jwt.claim.sub = :owner;
set role authenticated;
select tcp_test.fails($$update public.products set current_price = 1$$, 'permission denied');
select tcp_test.fails($$select * from public.catalogue_releases$$, 'permission denied');
select tcp_test.fails($$select * from public.product_drafts$$, 'permission denied');
select tcp_test.fails($$select * from public.catalogue_draft_edits$$, 'permission denied');
select tcp_test.fails($$insert into public.product_drafts values (1, 'price', '1', 1)$$, 'permission denied');
select tcp_test.fails($$select tcp_private.put_product_draft(p, 'price', '1', 'x', gen_random_uuid(), 'x') from public.products p limit 1$$, 'permission denied');
select tcp_test.fails($$select tcp_private.make_release('{}', '[]', 'x', null, gen_random_uuid(), 'x')$$, 'permission denied');
reset role;

-- No web role holds any right on the new tables, whatever Supabase's
-- defaults would give them.
select tcp_test.ok(not exists (
  select 1 from unnest(array['categories', 'catalogue_draft_edits', 'product_drafts', 'category_drafts', 'price_changes',
                             'catalogue_releases', 'site_live', 'site_notice', 'site_notice_changes', 'backup_events',
                             'price_draft_edits']) t,
                unnest(array['anon', 'authenticated']) r,
                unnest(array['select', 'insert', 'update', 'delete']) priv
   where has_table_privilege(r, 'public.' || t, priv)), 'B1 no web role can touch the new tables');

-- The public may run exactly one new function: the notice text.
select tcp_test.ok((select string_agg(p.proname, ',' order by p.proname) from pg_proc p
                     where p.pronamespace in ('public'::regnamespace, 'tcp_private'::regnamespace)
                       and p.proname in ('catalogue_state', 'draft_product_change', 'discard_product_drafts', 'draft_bulk_price_change',
                         'draft_category_change', 'product_history', 'preview_release', 'publish_release', 'bring_back_release',
                         'release_list', 'release_detail', 'set_site_notice', 'public_site_notice', 'record_backup_event', 'website_status',
                         'catalogue_snapshot', 'make_release', 'put_product_draft', 'adopt_catalogue_baseline', 'catalogue_diff')
                       and has_function_privilege('anon', p.oid, 'execute')) = 'public_site_notice', 'B2 anon runs only public_site_notice');

-- ============================================================ C. drafts
set request.jwt.claim.sub = :owner;
set role authenticated;
-- A price needs a reason, and must be a sensible amount.
select tcp_test.fails($$select public.draft_product_change(1, 'price', '78', null, gen_random_uuid())$$, 'why the price');
select tcp_test.fails($$select public.draft_product_change(1, 'price', '0', 'x', gen_random_uuid())$$, 'more than zero');
select tcp_test.fails($$select public.draft_product_change(1, 'price', '-5', 'x', gen_random_uuid())$$, 'more than zero');
select tcp_test.fails($$select public.draft_product_change(1, 'price', '78.555', 'x', gen_random_uuid())$$, 'two decimal places');
select tcp_test.fails($$select public.draft_product_change(1, 'price', '"78"', 'x', gen_random_uuid())$$, 'must be a number');
select tcp_test.fails($$select public.draft_product_change(1, 'price', '2000000', 'x', gen_random_uuid())$$, 'at most');
select tcp_test.fails($$select public.draft_product_change(1, 'colour', '"red"', 'x', gen_random_uuid())$$, 'Unknown product field');
select tcp_test.fails($$select public.draft_product_change(1, 'availability', '"sold out"', null, gen_random_uuid())$$, 'Availability must be');
select tcp_test.fails($$select public.draft_product_change(1, 'category', '"Sand"', null, gen_random_uuid())$$, 'existing categories');
select tcp_test.fails($$select public.draft_product_change(1, 'name', '"Supacem 42.5R"', null, gen_random_uuid())$$, 'already has that name');
select tcp_test.fails($$select public.draft_product_change(5, 'image_alt', '"x"', null, gen_random_uuid())$$, 'has no photo');
select tcp_test.fails($$select public.draft_product_change(999, 'price', '1', 'x', gen_random_uuid())$$, 'Unknown product');
select tcp_test.fails($$select public.draft_product_change(1, 'price', '78', 'x', null)$$, 'request id');
-- No draft is made for the live value itself.
select tcp_test.ok((public.draft_product_change(1, 'price', '75', 'same', gen_random_uuid()) ->> 'changed')::boolean = false,
                   'C1 drafting the live price changes nothing');
reset role;
select tcp_test.ok((select count(*) from public.catalogue_draft_edits) = 0, 'C2 and records nothing');
set request.jwt.claim.sub = :owner;
set role authenticated;

-- ChatGPT's example: three edits, then publish.
select public.draft_product_change(1, 'price', '78', 'Supplier increase', 'aaaaaaaa-0000-0000-0000-000000000001') \gset
select public.draft_product_change(1, 'price', '80', 'Supplier revised', 'aaaaaaaa-0000-0000-0000-000000000002') \gset
select public.draft_product_change(1, 'price', '82', 'Transport cost', 'aaaaaaaa-0000-0000-0000-000000000003') \gset
reset role;
select tcp_test.ok((select count(*) from public.price_draft_edits where product_id = 1) = 3, 'C3 three draft edits kept');
select tcp_test.ok((select string_agg(old_price || '>' || new_price, ' ' order by id) from public.price_draft_edits where product_id = 1)
                   = '75.00>78.00 78.00>80.00 80.00>82.00', 'C4 each edit says from what to what');
select tcp_test.ok((select count(*) from public.price_draft_edits where product_id = 1 and live_price = 75) = 3, 'C5 live price recorded');
select tcp_test.ok((select value from public.product_drafts where product_id = 1 and field = 'price') = '82.00', 'C6 one draft: GH₵82');
select tcp_test.ok((select edit_id from public.product_drafts where product_id = 1 and field = 'price')
                   = (select max(id) from public.price_draft_edits where product_id = 1), 'C7 the draft carries its edit id');
select tcp_test.ok((select current_price from public.products where id = 1) = 75, 'C8 the live price is still GH₵75');

-- A replay returns the same answer and records nothing new; a reused id
-- with a different change is refused.
set request.jwt.claim.sub = :owner;
set role authenticated;
select tcp_test.ok((public.draft_product_change(1, 'price', '82', 'Transport cost', 'aaaaaaaa-0000-0000-0000-000000000003') ->> 'replayed')::boolean,
                   'C9 replay recognised');
select tcp_test.fails($$select public.draft_product_change(1, 'price', '90', 'Other', 'aaaaaaaa-0000-0000-0000-000000000003')$$, 'already used');
reset role;
select tcp_test.ok((select count(*) from public.price_draft_edits where product_id = 1) = 3, 'C10 still three edits');

-- Other fields, and discarding.
set request.jwt.claim.sub = :owner;
set role authenticated;
select public.draft_product_change(5, 'availability', '"unavailable"', null, gen_random_uuid());
select public.draft_product_change(5, 'description', '"  Ribbed   steel bar  "', null, gen_random_uuid());
select public.draft_product_change(2, 'show_price', 'false', null, gen_random_uuid());
select public.draft_product_change(3, 'listed', 'false', null, gen_random_uuid());
reset role;
select tcp_test.ok((select value from public.product_drafts where product_id = 5 and field = 'description') = '"Ribbed steel bar"',
                   'C11 text tidied');
set request.jwt.claim.sub = :owner;
set role authenticated;
select tcp_test.ok((public.discard_product_drafts(5, 'description', gen_random_uuid()) ->> 'discarded')::int = 1, 'C12 one draft discarded');
reset role;
select tcp_test.ok(not exists (select 1 from public.product_drafts where product_id = 5 and field = 'description'), 'C13 gone');
select tcp_test.ok((select count(*) from public.catalogue_draft_edits where product_id = 5 and field = 'description') = 2
                   and (select new_value from public.catalogue_draft_edits where product_id = 5 and field = 'description' order by id desc limit 1) is null,
                   'C14 the discard is recorded too');

-- Bulk: all cement up GH₵5, from each one's draft or live price.
set request.jwt.claim.sub = :owner;
set role authenticated;
select tcp_test.ok((public.draft_bulk_price_change(array[1, 2, 3, 4], 'amount', 5, 'Supplier increase', 'bbbbbbbb-0000-0000-0000-000000000001') ->> 'changed')::int = 4,
                   'C15 four prices changed');
reset role;
select tcp_test.ok((select string_agg(p.site_id || '=' || d.value::text, ' ' order by p.id) from public.product_drafts d
                      join public.products p on p.id = d.product_id where d.field = 'price')
                   = 'c1=87.00 c2=105.00 c3=115.00 c4=125.00', 'C16 from the draft (c1 82+5) or live price');
set request.jwt.claim.sub = :owner;
set role authenticated;
select tcp_test.ok((public.draft_bulk_price_change(array[1, 2, 3, 4], 'amount', 5, 'Supplier increase', 'bbbbbbbb-0000-0000-0000-000000000001') ->> 'replayed')::boolean,
                   'C17 bulk replay recognised');
-- All or nothing: one price would fall below zero, so none change.
select tcp_test.fails($$select public.draft_bulk_price_change(array[1, 11], 'amount', -100, 'x', gen_random_uuid())$$, 'zero or below');
select public.draft_bulk_price_change(array[11, 12], 'percent', 10, 'Steel up 10%', gen_random_uuid());
select tcp_test.fails($$select public.draft_bulk_price_change(array[1], 'percent', 150, 'x', gen_random_uuid())$$, 'at most 100');
select tcp_test.fails($$select public.draft_bulk_price_change(array[1], 'amount', 0, 'x', gen_random_uuid())$$, 'amount to add');
select tcp_test.fails($$select public.draft_bulk_price_change(array[1], 'amount', 5, null, gen_random_uuid())$$, 'why the prices');
select tcp_test.fails($$select public.draft_bulk_price_change(array[1, 999], 'amount', 5, 'x', gen_random_uuid())$$, 'Unknown product');
reset role;
select tcp_test.ok((select value from public.product_drafts where product_id = 1 and field = 'price') = '87.00', 'C18 nothing half-done');
select tcp_test.ok((select string_agg(d.value::text, ' ' order by d.product_id) from public.product_drafts d
                     where d.product_id in (11, 12) and d.field = 'price') = '7480.00 7480.00', 'C19 percentage, to the pesewa');

-- Categories.
set request.jwt.claim.sub = :owner;
set role authenticated;
select public.draft_category_change(2, 'note', '"Sold by the piece. 30 ft each."', gen_random_uuid());
select tcp_test.fails($$select public.draft_category_change(2, 'banner', '"x"', gen_random_uuid())$$, 'Unknown category field');
select tcp_test.fails($$select public.draft_category_change(2, 'sort_order', '1.5', gen_random_uuid())$$, 'whole number');
reset role;
select tcp_test.ok((select count(*) from public.category_drafts) = 1, 'C20 one category draft');

-- ======================================================= D. permissions
set request.jwt.claim.sub = :sales;
set role authenticated;
select tcp_test.ok(jsonb_array_length(public.catalogue_state() -> 'products') = 19, 'D1 sales sees the catalogue');
select tcp_test.ok(public.website_status() ? 'live', 'D2 sales sees the website status');
select tcp_test.ok(jsonb_typeof(public.product_history(1) -> 'edits') = 'array', 'D3 sales sees a history');
select tcp_test.fails($$select public.draft_product_change(1, 'price', '90', 'x', gen_random_uuid())$$, 'sales role cannot');
select tcp_test.fails($$select public.draft_bulk_price_change(array[1], 'amount', 5, 'x', gen_random_uuid())$$, 'sales role cannot');
select tcp_test.fails($$select public.discard_product_drafts(1, null, gen_random_uuid())$$, 'sales role cannot');
select tcp_test.fails($$select public.draft_category_change(2, 'listed', 'false', gen_random_uuid())$$, 'sales role cannot');
select tcp_test.fails($$select public.publish_release('x', gen_random_uuid())$$, 'sales role cannot');
select tcp_test.fails($$select public.bring_back_release(1, 'x', gen_random_uuid())$$, 'sales role cannot');
select tcp_test.fails($$select public.set_site_notice(true, 'x', null, gen_random_uuid())$$, 'sales role cannot');
select tcp_test.fails($$select public.record_backup_event('off_site', true, now(), 'x', gen_random_uuid())$$, 'sales role cannot');
reset role;
set request.jwt.claim.sub = :finance;
set role authenticated;
select tcp_test.fails($$select public.draft_product_change(1, 'price', '90', 'x', gen_random_uuid())$$, 'finance role cannot');
select tcp_test.fails($$select public.publish_release('x', gen_random_uuid())$$, 'finance role cannot');
select tcp_test.fails($$select public.set_site_notice(false, null, null, gen_random_uuid())$$, 'finance role cannot');
reset role;
set request.jwt.claim.sub = '44444444-4444-4444-4444-444444444444';
set role authenticated;
select tcp_test.fails($$select public.catalogue_state()$$, 'only TCP staff');
select tcp_test.fails($$select public.website_status()$$, 'only TCP staff');
select tcp_test.fails($$select public.preview_release()$$, 'only TCP staff');
reset role;
set request.jwt.claim.sub = '';
set role anon;
select tcp_test.fails($$select public.catalogue_state()$$, 'permission denied');
select tcp_test.fails($$select public.publish_release('x', gen_random_uuid())$$, 'permission denied');
select tcp_test.fails($$select public.website_status()$$, 'permission denied');
select tcp_test.ok(public.public_site_notice() is null, 'D4 the public may read the notice (off: nothing)');
reset role;

-- ====================================================== E. publishing
set request.jwt.claim.sub = :owner;
set role authenticated;
-- The preview lists every change against the website's release.
select tcp_test.ok(jsonb_array_length(public.preview_release() -> 'changes') = 10, 'E1 ten changes previewed');
select tcp_test.fails($$select public.publish_release(null, gen_random_uuid())$$, 'short note');
select public.publish_release('Cement and steel up', 'cccccccc-0000-0000-0000-000000000001') as pub \gset
reset role;
select tcp_test.ok((:'pub'::jsonb ->> 'release_no')::int = 2, 'E2 release 2 made');
select tcp_test.ok((select fingerprint = tcp_private.release_fingerprint(release_no, catalogue)
                      from public.catalogue_releases where release_no = 2), 'E3 fingerprint matches the content');
select tcp_test.ok((select status from public.site_publish_requests q join public.catalogue_releases r on r.id = q.release_id
                     where r.release_no = 2) = 'queued', 'E4 queued, waiting');
-- Nothing live changed: the website's release, live prices, the counter.
select tcp_test.ok((select r.release_no from public.site_live l join public.catalogue_releases r on r.id = l.release_id) = 1,
                   'E5 the website still shows release 1');
select tcp_test.ok((select string_agg(current_price::text, ' ' order by id) from public.products where id <= 4)
                   = '75.00 100.00 110.00 120.00', 'E6 live prices unchanged');
select tcp_test.ok((select availability from public.products where id = 5) = 'available', 'E7 availability unchanged');
select tcp_test.ok((select count(*) from public.price_changes) = 0, 'E8 no live change recorded');
-- Drafts stay until a confirmation (pull request 2) clears them.
select tcp_test.ok((select count(*) from public.product_drafts) = 9, 'E9 drafts kept');
-- The release records exactly the drafts it included, by edit id.
select tcp_test.ok((select jsonb_array_length(included_edits) from public.catalogue_releases where release_no = 2) = 10,
                   'E10 ten drafts included');
select tcp_test.ok((select included_edits @> jsonb_build_array(jsonb_build_object('target', 'product', 'id', 1, 'field', 'price',
                       'edit_id', (select edit_id from public.product_drafts where product_id = 1 and field = 'price')))
                      from public.catalogue_releases where release_no = 2), 'E11 c1 price included with its edit id');
select tcp_test.ok((select x ->> 'price' from public.catalogue_releases r, jsonb_array_elements(r.catalogue -> 'products') x
                     where r.release_no = 2 and x ->> 'site_id' = 'c1') = '87.00', 'E12 the release holds the draft price');
-- An invoice still uses the live price.
set request.jwt.claim.sub = :owner;
set role authenticated;
select public.create_customer('0241234567', 'Kwame Mensah');
select public.create_draft_invoice(1) as inv \gset
select public.add_invoice_line(:inv, 'product', 2, 1);
reset role;
select tcp_test.ok((select unit_price from public.invoice_lines where invoice_id = :inv) = 75, 'E13 invoices use the live price');

-- A replay of Publish returns release 2; Publish with nothing waiting is refused.
set request.jwt.claim.sub = :owner;
set role authenticated;
select tcp_test.ok((public.publish_release('Cement and steel up', 'cccccccc-0000-0000-0000-000000000001') ->> 'release_no')::int = 2,
                   'E14 replay returns release 2');
select tcp_test.fails($$select public.publish_release('Other', 'cccccccc-0000-0000-0000-000000000001')$$, 'already used');
-- Case A: a second release while 2 only waits replaces it.
select public.draft_product_change(4, 'price', '130', 'Waterproof up', gen_random_uuid());
select public.publish_release('Waterproof up', gen_random_uuid());
reset role;
select tcp_test.ok((select string_agg(r.release_no || ':' || q.status, ' ' order by r.release_no) from public.site_publish_requests q
                      join public.catalogue_releases r on r.id = q.release_id) = '2:superseded 3:queued', 'E15 case A: 2 superseded by 3');
select tcp_test.ok((select superseded_by_release from public.site_publish_requests q join public.catalogue_releases r on r.id = q.release_id
                     where r.release_no = 2) = 3, 'E16 says which release replaced it');
-- Release 3 carries release 2's drafts too, so nothing is lost.
select tcp_test.ok((select jsonb_array_length(included_edits) from public.catalogue_releases where release_no = 3) = 10,
                   'E17 release 3 includes the earlier drafts too');
-- Case B (the database side): a release in flight is never touched; the new
-- one waits behind it. Pull request 1 has no way to start a build, so the
-- test moves release 3 to "building" with full rights.
update public.site_publish_requests set status = 'building' where status = 'queued';
set request.jwt.claim.sub = :owner;
set role authenticated;
select public.draft_product_change(4, 'price', '131', 'Correction', gen_random_uuid());
select public.publish_release('Correction', gen_random_uuid());
reset role;
select tcp_test.ok((select string_agg(r.release_no || ':' || q.status, ' ' order by r.release_no) from public.site_publish_requests q
                      join public.catalogue_releases r on r.id = q.release_id) = '2:superseded 3:building 4:queued',
                   'E18 case B: 3 untouched, 4 waits');

-- ====================================== F. releases and requests can't be bent
select tcp_test.fails($$update public.catalogue_releases set note = 'x' where release_no = 2$$, 'never be changed');
select tcp_test.fails($$delete from public.catalogue_releases where release_no = 2$$, 'never be changed');
select tcp_test.fails($$truncate public.catalogue_releases cascade$$, 'never be changed');
select tcp_test.fails($$update public.site_publish_requests set status = 'queued' where status = 'superseded'$$, 'cannot go from superseded');
select tcp_test.fails($$update public.site_publish_requests set status = 'live' where status = 'queued'$$, 'cannot go from queued to live');
select tcp_test.fails($$update public.site_publish_requests set release_id = 1 where status = 'queued'$$, 'keeps its release');
select tcp_test.fails($$delete from public.site_publish_requests$$, 'never deleted');
select tcp_test.fails($$insert into public.site_publish_requests (release_id, status) select id, 'queued' from public.catalogue_releases where release_no = 1$$,
                      'site_publish_one_queued');
select tcp_test.fails($$insert into public.site_publish_requests (status) values ('queued')$$, 'site_publish_requests_release_check');
-- Permanent records stay permanent.
select tcp_test.fails($$update public.catalogue_draft_edits set reason = 'x'$$, 'permanent record');
select tcp_test.fails($$delete from public.catalogue_draft_edits$$, 'permanent record');
select tcp_test.fails($$truncate public.catalogue_draft_edits cascade$$, 'permanent record');

-- ========================================================= G. bring back
set request.jwt.claim.sub = :owner;
set role authenticated;
select tcp_test.fails($$select public.bring_back_release(1, 'x', gen_random_uuid())$$, 'what the website shows already');
select tcp_test.fails($$select public.bring_back_release(99, 'x', gen_random_uuid())$$, 'no release 99');
select tcp_test.fails($$select public.bring_back_release(2, null, gen_random_uuid())$$, 'why this release');
select public.bring_back_release(2, 'Correction was wrong', gen_random_uuid()) as bb \gset
reset role;
select tcp_test.ok((:'bb'::jsonb ->> 'release_no')::int = 5, 'G1 brought back as a new release, 5');
select tcp_test.ok((select brought_back_from from public.catalogue_releases where release_no = 5) = 2, 'G2 says where from');
select tcp_test.ok((select catalogue from public.catalogue_releases where release_no = 5)
                   = (select catalogue from public.catalogue_releases where release_no = 2), 'G3 same catalogue as release 2');
select tcp_test.ok((select fingerprint from public.catalogue_releases where release_no = 5)
                   <> (select fingerprint from public.catalogue_releases where release_no = 2), 'G4 its own fingerprint');
select tcp_test.ok((select string_agg(r.release_no || ':' || q.status, ' ' order by r.release_no) from public.site_publish_requests q
                      join public.catalogue_releases r on r.id = q.release_id) = '2:superseded 3:building 4:superseded 5:queued',
                   'G5 it queues like any release');
select tcp_test.ok((select count(*) from public.product_drafts) = 9, 'G6 drafts untouched');

-- ============================================================ H. history
set request.jwt.claim.sub = :owner;
set role authenticated;
select public.product_history(1) as h \gset
reset role;
select tcp_test.ok(jsonb_array_length(:'h'::jsonb -> 'edits') = 4, 'H1 four edits for c1 (three plus the bulk change)');
-- Only the edit in effect at Publish went into a release; the three before
-- it were replaced while still drafts, and the history shows that.
select tcp_test.ok((select string_agg(coalesce(e ->> 'release_no', '-'), ',' order by (e ->> 'id')::int)
                      from jsonb_array_elements(:'h'::jsonb -> 'edits') e) = '-,-,-,2', 'H2 earlier drafts in no release, the last first in release 2');
select tcp_test.ok((select e ->> 'edited_by' from jsonb_array_elements(:'h'::jsonb -> 'edits') e limit 1) = 'Test Owner', 'H3 says who');
select tcp_test.ok(jsonb_array_length(:'h'::jsonb -> 'live_changes') = 0, 'H4 no live changes yet');

-- ============================================================= I. notice
set request.jwt.claim.sub = :owner;
set role authenticated;
select tcp_test.fails($$select public.set_site_notice(true, null, null, gen_random_uuid())$$, 'Write the notice');
select tcp_test.fails($$select public.set_site_notice(true, repeat('x', 141), null, gen_random_uuid())$$, 'at most 140');
select tcp_test.fails($$select public.set_site_notice(true, 'x', now() - interval '1 hour', gen_random_uuid())$$, 'in the future');
select public.set_site_notice(true, 'No deliveries today: roads closed', null, 'dddddddd-0000-0000-0000-000000000001');
reset role;
set role anon;
select tcp_test.ok(public.public_site_notice() ->> 'message' = 'No deliveries today: roads closed', 'I1 the public sees the notice');
reset role;
-- An ended notice stops showing, with no change to it.
set request.jwt.claim.sub = :owner;
set role authenticated;
select public.set_site_notice(true, 'Prices under review', now() + interval '1 hour', gen_random_uuid());
reset role;
set role anon;
select tcp_test.ok(public.public_site_notice() ->> 'message' = 'Prices under review', 'I2 the new text shows');
reset role;
-- Simulate the end time passing (full rights; the history keeps the real one).
update public.site_notice set ends_at = now() - interval '1 minute';
set role anon;
select tcp_test.ok(public.public_site_notice() is null, 'I3 an ended notice shows nothing');
reset role;
set request.jwt.claim.sub = :owner;
set role authenticated;
select tcp_test.ok(not (public.website_status() -> 'notice' ->> 'showing')::boolean, 'I4 the status says it is not showing');
select public.set_site_notice(false, null, null, gen_random_uuid());
reset role;
set role anon;
select tcp_test.ok(public.public_site_notice() is null, 'I5 switched off: nothing');
reset role;
select tcp_test.ok((select count(*) from public.site_notice_changes) = 3, 'I6 every change recorded');
select tcp_test.fails($$update public.site_notice_changes set message = 'x'$$, 'permanent record');

-- ============================================================ J. backups
-- Updated by backups pull request 1: the owner now records only the weekly
-- off-site copy and the restore drill; copies and their checks come from the
-- backup job (record_backup_run, tested in 32_backups.sql).
set request.jwt.claim.sub = :owner;
set role authenticated;
select tcp_test.ok(jsonb_array_length(public.website_status() -> 'backup_warnings') = 4, 'J1 nothing recorded: four warnings');
select tcp_test.fails($$select public.record_backup_event('copied', true, now(), 'x', gen_random_uuid())$$, 'Record an off-site copy or a restore test');
select tcp_test.fails($$select public.record_backup_event('created', true, now(), 'x', gen_random_uuid())$$, 'recorded by the backup job');
select tcp_test.fails($$select public.record_backup_event('verified', true, now(), 'x', gen_random_uuid())$$, 'recorded by the backup job');
select tcp_test.fails($$select public.record_backup_event('off_site', true, now() + interval '1 day', 'x', gen_random_uuid())$$, 'not in the future');
select tcp_test.fails($$select public.record_backup_event('off_site', true, now(), ' ', gen_random_uuid())$$, 'Describe the evidence');
select public.record_backup_event('off_site', true, now() - interval '10 days', 'TCP-Backups/2026-11-20 in Google Drive', gen_random_uuid());
select public.record_backup_event('restore_tested', true, now() - interval '100 days', 'Drill passed, all nine steps', gen_random_uuid());
select public.website_status() -> 'backup_warnings' as w \gset
reset role;
select tcp_test.ok(:'w'::jsonb = '["No backup copy has been made yet", "No backup has been verified yet", "No off-site copy in the last 8 days", "No restore test in the last 95 days"]',
                   'J2 each state warned about on its own');
set request.jwt.claim.sub = :owner;
set role authenticated;
select public.record_backup_event('off_site', true, now(), 'TCP-Backups/2026-11-30 in Google Drive', gen_random_uuid());
select public.record_backup_event('restore_tested', true, now(), 'Drill passed', gen_random_uuid());
select tcp_test.ok(public.website_status() -> 'backup_warnings' = '["No backup copy has been made yet", "No backup has been verified yet"]',
                   'J3 the owner''s records current: only the job''s two remain');
reset role;
select tcp_test.fails($$delete from public.backup_events$$, 'permanent record');

-- ======================================= K. no way to the website in PR 1
-- No function can start, confirm or fail a release, and none is granted to
-- the server role.
select tcp_test.ok(not exists (select 1 from pg_proc where proname in ('claim_site_publish', 'finish_site_publish',
                   'confirm_site_release', 'release_for_build', 'save_product')), 'K1 no publishing or direct-price function');
select tcp_test.ok(not exists (select 1 from pg_proc p where p.pronamespace in ('public'::regnamespace, 'tcp_private'::regnamespace)
                     and p.proname not like 'guard%' and p.prosrc ~ $re$status\s*=\s*'(building|live|unresolved|failed)'$re$
                     and p.prosrc ~* 'update\s+public\.site_publish_requests'
                     -- Since 20261207190000 the preview test publish moves requests, through
                     -- these functions only (test 45); they can only publish to the preview.
                     -- (restore_published_site only reads an unresolved request and notes the
                     -- restore; its status changes in observe_site_publish.)
                     and p.proname not in ('begin_site_publish', 'confirm_site_publish', 'observe_site_publish',
                                           'restore_published_site')),
                   'K2 only the preview publishing steps move a request past queued');
select tcp_test.ok(not exists (select 1 from pg_proc p where p.prosrc like '%tcp.catalogue_confirm%'
                     and p.proname not in ('guard_live_catalogue', 'adopt_catalogue_baseline',
                                           'confirm_site_publish')   -- since 20261207190000 (test 45)
                     and p.pronamespace in ('public'::regnamespace, 'tcp_private'::regnamespace)),
                   'K3 only the baseline and the confirmation step may write live values');
set request.jwt.claim.sub = :owner;
set role authenticated;
select tcp_test.ok(not (public.website_status() ->> 'publishing_connected')::boolean, 'K4 the status says publishing is not connected');
reset role;
