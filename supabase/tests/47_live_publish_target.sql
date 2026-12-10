-- Live price publishing target (20261208170000), built but off. Plan: "TCP
-- Live Price Publishing - Plan", 8 Dec 2026.
--   T. The setting row names one of exactly two targets, whole: the preview
--      or the live site (with a publisher name). Every database starts on
--      the preview.
--   K. Each target reads its own key from the Vault (a stand-in Vault here):
--      on the preview the live key is never read, and the reverse.
--   D. What a build request carries: the preview gets no publisher input
--      (its workflow has none); the live site gets production's publisher
--      name; the release text matches the release's fingerprint.
--   R. Labels: preview requests "tcp-test-publish-<id>", live requests
--      "tcp-live-publish-<id>", each with its own note.
--   C. "Publish the current release" (owner): a new release with exactly the
--      catalogue the site shows; drafts stay waiting; once confirmed no price
--      changes and nothing is recorded as a price change; replays and
--      refusals.
--   X. Only what the website shows is sent (ChatGPT, 10 Dec 2026): the public
--      copy leaves out unlisted categories, unlisted products and products
--      in unlisted categories, and removes hidden prices; a release with an
--      unlisted product and a hidden price sends neither (by name, id or
--      price); the fingerprint sent is of exactly that text; the site's
--      public fingerprint (or a release's old full one) confirms it, and no
--      other release's does.
--   P. Permissions.
\set QUIET on
\set owner   '''11111111-1111-1111-1111-111111111111'''
\set sales   '''22222222-2222-2222-2222-222222222222'''
\set finance '''33333333-3333-3333-3333-333333333333'''

-- ------------------------------------------------ T. two targets, whole
select tcp_test.ok((select target from tcp_private.site_publish_settings) = 'preview', 'T: a database starts on the preview');
select tcp_test.fails($$update tcp_private.site_publish_settings set target = 'live'$$, 'one_of_two_targets');
select tcp_test.fails($$update tcp_private.site_publish_settings set site_url = 'https://thecementpeople.com'$$, 'one_of_two_targets');
select tcp_test.fails($$update tcp_private.site_publish_settings set target = 'live', repo = 'kandadeken/the-cement-people-website',
  workflow = 'publish-live.yml', site_url = 'https://thecementpeople.com'$$, 'one_of_two_targets');
select tcp_test.fails($$update tcp_private.site_publish_settings set target = 'live', repo = 'kandadeken/kandadeken.github.io',
  workflow = 'publish-live.yml', site_url = 'https://thecementpeople.com', publisher = 'tcp-production-1'$$, 'one_of_two_targets');
select tcp_test.fails($$update tcp_private.site_publish_settings set target = 'live', repo = 'kandadeken/the-cement-people-website',
  workflow = 'publish-live.yml', site_url = 'https://thecementpeople.com', publisher = 'Bad Name'$$, 'publisher_check');
select tcp_test.fails($$update tcp_private.site_publish_settings set target = 'live', repo = 'kandadeken/the-cement-people-website',
  workflow = 'publish-preview.yml', site_url = 'https://thecementpeople.com', publisher = 'tcp-production-1'$$, 'one_of_two_targets');
select tcp_test.fails($$update tcp_private.site_publish_settings set site_url = 'https://example.com'$$, 'one_of_two_targets');

-- ------------------------------------------------ K. each target's own key
-- A stand-in Vault holding both keys (the test database has none).
create schema vault;
create table vault.decrypted_secrets (name text, decrypted_secret text);
insert into vault.decrypted_secrets values ('tcp_preview_dispatch_token', 'preview-key'), ('tcp_live_dispatch_token', 'live-key');
select tcp_test.ok(tcp_private.preview_dispatch_token() = 'preview-key', 'K: on the preview, the preview key');
update tcp_private.site_publish_settings set target = 'live', repo = 'kandadeken/the-cement-people-website',
  workflow = 'publish-live.yml', site_url = 'https://thecementpeople.com', publisher = 'tcp-production-1';
select tcp_test.ok(tcp_private.preview_dispatch_token() = 'live-key', 'K: on the live site, the live key');
delete from vault.decrypted_secrets where name = 'tcp_live_dispatch_token';
select tcp_test.ok(tcp_private.preview_dispatch_token() is null, 'K: live with no live key (tcp-test): no key at all, never the preview key');
update tcp_private.site_publish_settings set target = 'preview', repo = 'kandadeken/kandadeken.github.io',
  workflow = 'publish-preview.yml', site_url = 'https://kandadeken.github.io', publisher = null;
select tcp_test.ok(tcp_private.preview_dispatch_token() = 'preview-key', 'K: back on the preview');
drop schema vault cascade;

-- ------------------------------------------------ D. what a build request carries
select tcp_test.ok(not (tcp_private.dispatch_inputs(r, 'tcp-test-publish-1', 'publish', null) ? 'publisher'),
                   'D: the preview request has no publisher input')
  from public.catalogue_releases r where release_no = 1;
select tcp_test.ok(encode(sha256(convert_to(tcp_private.dispatch_inputs(r, 'x', 'publish', null) ->> 'release_text', 'UTF8')), 'hex')
                     = tcp_private.dispatch_inputs(r, 'x', 'publish', null) ->> 'fingerprint'
               and tcp_private.dispatch_inputs(r, 'x', 'publish', null) ->> 'fingerprint' = tcp_private.public_fingerprint(r),
                   'D: the fingerprint sent is of exactly the text sent (the public copy)')
  from public.catalogue_releases r where release_no = 1;
update tcp_private.site_publish_settings set target = 'live', repo = 'kandadeken/the-cement-people-website',
  workflow = 'publish-live.yml', site_url = 'https://thecementpeople.com', publisher = 'tcp-production-1';
select tcp_test.ok(tcp_private.dispatch_inputs(r, 'tcp-live-publish-1', 'restore', null) ->> 'publisher' = 'tcp-production-1'
               and tcp_private.dispatch_inputs(r, 'tcp-live-publish-1', 'restore', null) ->> 'mode' = 'restore'
               and tcp_private.dispatch_inputs(r, 'tcp-live-publish-1', 'restore', null) ->> 'fail_at' = 'none',
                   'D: the live request carries the publisher name')
  from public.catalogue_releases r where release_no = 1;

-- ------------------------------------------------ R. labels per target (live now)
set request.jwt.claim.sub = :owner;
set role authenticated;
select public.draft_product_change((select id from public.products where site_id = 'c3'), 'price', '111', 'Test', gen_random_uuid()) \gset
select (public.publish_release('Live label test', gen_random_uuid())) ->> 'release_no' as r2 \gset
reset role;
select (q).id as q2, (q).request_ref as ref2, (q).check_note as note2 from (select tcp_private.begin_site_publish() q) x \gset
select tcp_test.ok(:'ref2' = 'tcp-live-publish-' || :q2, 'R: a live request is labelled tcp-live-publish-<id>');
select tcp_test.ok(:'note2' = 'Building for thecementpeople.com', 'R: ... and says where it is going');
-- (This test leaves it as failed and goes back to the preview.)
select tcp_private.observe_site_publish(:q2, jsonb_build_object('dispatch', 'rejected')) \gset
update tcp_private.site_publish_settings set target = 'preview', repo = 'kandadeken/kandadeken.github.io',
  workflow = 'publish-preview.yml', site_url = 'https://kandadeken.github.io', publisher = null;
set request.jwt.claim.sub = :owner;
set role authenticated;
select (public.publish_release('Preview label test', gen_random_uuid())) ->> 'release_no' as r3 \gset
reset role;
select (q).id as q3, (q).request_ref as ref3 from (select tcp_private.begin_site_publish() q) x \gset
select tcp_test.ok(:'ref3' = 'tcp-test-publish-' || :q3, 'R: a preview request is still tcp-test-publish-<id>');
select tcp_private.observe_site_publish(:q3, jsonb_build_object('dispatch', 'rejected')) \gset

-- ------------------------------------------------ C. publish the current release
select cr.release_no as live_no, cr.catalogue::text as live_cat from public.site_live l join public.catalogue_releases cr on cr.id = l.release_id \gset
select count(*) as changes_before from public.price_changes \gset
create temp table prices_before as select site_id, current_price from public.products;
grant all on prices_before to authenticated;
set request.jwt.claim.sub = :sales;
set role authenticated;
select tcp_test.fails($$select public.publish_current_release('x', gen_random_uuid())$$, 'the sales role cannot');
reset role;
set request.jwt.claim.sub = :finance;
set role authenticated;
select tcp_test.fails($$select public.publish_current_release('x', gen_random_uuid())$$, 'the finance role cannot');
reset role;
set request.jwt.claim.sub = :owner;
set role authenticated;
select tcp_test.fails($$select public.publish_current_release(' ', gen_random_uuid())$$, 'Say why');
select tcp_test.fails(format('select public.publish_current_release(%L, gen_random_uuid())', repeat('x', 161)), 'at most 160');
select tcp_test.fails($$select public.publish_current_release('x')$$, 'A request id is needed');
select gen_random_uuid() as cur_req \gset
select (public.publish_current_release('Switch-on proof', :'cur_req')) ->> 'release_no' as r4 \gset
select tcp_test.ok((public.publish_current_release('Switch-on proof', :'cur_req')) ->> 'replayed' = 'true', 'C: the same request again is a replay');
select tcp_test.fails(format('select public.publish_current_release(%L, %L)', 'Other words', :'cur_req'), 'already used for a different release');
reset role;
select tcp_test.ok((select catalogue::text from public.catalogue_releases where release_no = :r4) = :'live_cat',
                   'C: the new release holds exactly the catalogue the site shows');
select tcp_test.ok((select note from public.catalogue_releases where release_no = :r4) = 'Current release published again: Switch-on proof'
               and (select brought_back_from from public.catalogue_releases where release_no = :r4) = :live_no,
                   'C: ... with a note saying so, and which release it repeats');
select tcp_test.ok((select count(*) from public.product_drafts) = 1, 'C: the waiting draft (Dzata 111) is left waiting, not in it');
select tcp_test.ok((select s.status from public.site_publish_requests s join public.catalogue_releases r on r.id = s.release_id
                     where r.release_no = :r4) = 'queued', 'C: it waits to be published the normal way');
-- Published and confirmed: nothing a customer or an invoice sees changes.
select (tcp_private.begin_site_publish()).id as q4 \gset
select fingerprint as fp4 from public.catalogue_releases where release_no = :r4 \gset
select tcp_test.ok(tcp_private.observe_site_publish(:q4, jsonb_build_object('served', :'fp4', 'served_asked_at', now())) = 'live',
                   'C: confirmed when the site shows it');
select tcp_test.ok((select cr.release_no from public.site_live l join public.catalogue_releases cr on cr.id = l.release_id) = :r4,
                   'C: the site is recorded as showing the new release');
select tcp_test.ok(not exists (select site_id, current_price from public.products except select * from prices_before),
                   'C: every price is unchanged');
select tcp_test.ok((select count(*) from public.price_changes) = :changes_before, 'C: no price change recorded');
select tcp_test.ok((select count(*) from public.product_drafts) = 1, 'C: the draft is still waiting');

-- ------------------------------------------------ X. only what the website shows
-- The filter itself, on a hand-made catalogue.
select tcp_private.public_catalogue('{"categories":[{"name":"Cement","listed":true},{"name":"Secret","listed":false}],
  "products":[{"site_id":"a","name":"Shown","category":"Cement","price":10,"show_price":true,"listed":true},
              {"site_id":"b","name":"Hidden price","category":"Cement","price":987,"show_price":false,"listed":true},
              {"site_id":"c","name":"Unlisted","category":"Cement","price":555,"show_price":true,"listed":false},
              {"site_id":"d","name":"In a secret category","category":"Secret","price":444,"show_price":true,"listed":true}]}')::text as pub \gset
select tcp_test.ok(:'pub' like '%"Shown"%' and :'pub' like '%"price": 10%', 'X: a listed product with its price on show is sent whole');
select tcp_test.ok(:'pub' like '%"Hidden price"%' and :'pub' not like '%987%', 'X: a hidden price is removed (the product stays, its price does not)');
select tcp_test.ok(:'pub' not like '%Unlisted%' and :'pub' not like '%555%', 'X: an unlisted product is left out entirely');
select tcp_test.ok(:'pub' not like '%Secret%' and :'pub' not like '%444%' and :'pub' not like '%secret category%',
                   'X: an unlisted category and its products are left out entirely');
-- The real path: a release with an unlisted product and a hidden price.
set request.jwt.claim.sub = :owner;
set role authenticated;
select public.draft_product_change((select id from public.products where site_id = 'c1'), 'listed', 'false', 'Test: unlist', gen_random_uuid()) \gset
select public.draft_product_change((select id from public.products where site_id = 'c2'), 'show_price', 'false', 'Test: hide', gen_random_uuid()) \gset
select public.draft_product_change((select id from public.products where site_id = 'c2'), 'price', '104.37', 'Test: hide', gen_random_uuid()) \gset
select (public.publish_release('Test: private bits', gen_random_uuid())) ->> 'release_no' as r5 \gset
reset role;
select tcp_private.dispatch_inputs(r, 'tcp-test-publish-0', 'publish', null)::text as sent, r.catalogue::text as full_cat,
       tcp_private.public_fingerprint(r) as pfp5, r.fingerprint as ffp5
  from public.catalogue_releases r where r.release_no = :r5 \gset
select tcp_test.ok(:'full_cat' like '%Supacem 32.5R%' and :'full_cat' like '%104.37%', 'X: (the full release does hold both)');
select tcp_test.ok(:'sent' not like '%Supacem 32.5R%' and :'sent' not like '%"c1"%', 'X: the unlisted product is not sent, by name or id');
select tcp_test.ok(:'sent' not like '%104.37%', 'X: the hidden price is not sent');
select tcp_test.ok(:'sent' like '%Supacem 42.5R%' and :'sent' like '%Dzata 42.5R%', 'X: everything the site shows is sent');
select tcp_test.ok(:'pfp5' <> :'ffp5', 'X: the public fingerprint differs from the full one');
-- Confirming: the site's public fingerprint confirms; another release's does not.
select tcp_test.ok(tcp_private.site_shows(:'pfp5', r) and tcp_private.site_shows(:'ffp5', r), 'X: the public (or old full) fingerprint means the site shows it')
  from public.catalogue_releases r where r.release_no = :r5;
select tcp_test.ok(not tcp_private.site_shows(:'pfp5', r) and not tcp_private.site_shows(null, r),
                   'X: no other release, and no answer, counts')
  from public.catalogue_releases r where r.release_no = 1;
select (tcp_private.begin_site_publish()).id as q5 \gset
select tcp_test.ok(tcp_private.observe_site_publish(:q5, jsonb_build_object('served', :'pfp5', 'served_asked_at', now())) = 'live',
                   'X: a release is confirmed by the public fingerprint on the site');
select tcp_test.ok((select current_price from public.products where site_id = 'c2') = 104.37
               and not (select listed from public.products where site_id = 'c1'),
                   'X: ... and its private changes go live in the database');

-- ------------------------------------------------ P. permissions
set request.jwt.claim.sub = :owner;
set role authenticated;
select tcp_test.fails($$select tcp_private.dispatch_inputs(r, 'x', 'publish', null) from public.catalogue_releases r limit 1$$, 'permission denied');
select tcp_test.fails($$select tcp_private.public_release_text(r) from public.catalogue_releases r limit 1$$, 'permission denied');
select tcp_test.fails($$select tcp_private.site_shows('x', r) from public.catalogue_releases r limit 1$$, 'permission denied');
reset role;
select tcp_test.ok(not has_function_privilege('anon', 'public.publish_current_release(text, uuid)', 'execute'),
                   'P: the public cannot publish the current release');
