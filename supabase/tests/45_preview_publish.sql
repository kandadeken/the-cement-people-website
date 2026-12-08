-- Catalogue publishing, preview test (20261207190000). Design: "TCP Catalogue
-- Test Publish - Proposal", 7 December 2026. The steps are driven directly
-- here (no network in the test database): begin = what the scheduler does
-- before asking GitHub; observe = what one check concludes from GitHub's
-- and the site's answers.
--   S. Settings name the preview only; nothing starts without a key; one
--      release in flight at a time.
--   A. Run A: Dzata 42.5R GH₵110 -> 111. Seen on the site -> confirmed in one
--      step: products, price_changes, site_live, drafts, request "live";
--      a new invoice uses 111; issued invoices keep theirs; nothing else
--      changes.
--   B. Run B: a build that fails while the site shows the previous release
--      -> "failed", nothing live changes; GitHub refusing the start ->
--      "failed"; publishing carries on afterwards.
--   C. Run C: built, not confirmed -> "unresolved"; while unresolved nothing
--      else starts; past 30 minutes -> flagged, still unresolved (never
--      "failed" on a guess); the site then seen showing it -> confirmed.
--      C2: flagged, the owner restores: while the restore is pending
--      nothing is decided (even the site showing either release); after
--      the restore run finished, a read asked before it finished does not
--      count; one asked after it, showing the previous release -> "failed",
--      publishing resumes.
--      C3: a refused restore, or one that never starts, can be tried again;
--      a restore that failed while the site shows release N -> confirmed.
--   U. Unclear answers: GitHub's answer to a start is sorted into accepted,
--      refused (4xx) or unclear (5xx, timeout, none); unclear -> paused
--      ("unresolved"), never failed; a failed build only fails the request
--      once a site read asked after the build finished shows the previous
--      release.
--   P. Permissions and the test switches.
\set QUIET on
\set owner   '''11111111-1111-1111-1111-111111111111'''
\set sales   '''22222222-2222-2222-2222-222222222222'''
\set finance '''33333333-3333-3333-3333-333333333333'''

select id as dzata from public.products where site_id = 'c3' \gset
select id as supa from public.products where site_id = 'c2' \gset
select cr.fingerprint as fp1 from public.site_live l join public.catalogue_releases cr on cr.id = l.release_id \gset
create temp table others_before as
  select site_id, current_price, name, unit, listed from public.products where site_id <> 'c3';
grant all on others_before to authenticated;

-- ------------------------------------------------ S. settings and starting
select tcp_test.fails($$update tcp_private.site_publish_settings set site_url = 'https://thecementpeople.com'$$, 'violates check');
select tcp_test.fails($$update tcp_private.site_publish_settings set repo = 'kandadeken/the-cement-people-website'$$, 'violates check');
select tcp_test.fails($$update tcp_private.site_publish_settings set target = 'live'$$, 'violates check');
select tcp_test.ok(tcp_private.start_site_publish() = 'no_token', 'S: without the key nothing starts');
select tcp_test.ok((tcp_private.begin_site_publish()).id is null, 'S: nothing queued, nothing begins');

-- The owner drafts Dzata 110 -> 111 and publishes release 2.
set request.jwt.claim.sub = :owner;
set role authenticated;
select public.draft_product_change(:dzata, 'price', '111', 'Test publish (preview only)', gen_random_uuid()) \gset
select (public.publish_release('Test: Dzata 111', gen_random_uuid())) ->> 'release_no' as r2 \gset
reset role;
select tcp_test.ok(:r2 = 2, 'A: release 2 published');
select fingerprint as fp2 from public.catalogue_releases where release_no = 2 \gset
select tcp_test.ok((select current_price from public.products where id = :dzata) = 110, 'A: still 110 while queued');

-- ------------------------------------------------ A. run A: success
select (q).id as q2, (q).request_ref as ref2 from (select tcp_private.begin_site_publish() q) x \gset
select tcp_test.ok(:'ref2' = 'tcp-test-publish-' || :q2, 'A: the request gets its reference for the run''s name');
select tcp_test.ok((select status from public.site_publish_requests where id = :q2) = 'building', 'A: building');
select tcp_test.ok((tcp_private.begin_site_publish()).id is null, 'S: one in flight: nothing else begins');
-- GitHub accepted, the run is going, the site still shows release 1.
select tcp_test.ok(tcp_private.observe_site_publish(:q2, jsonb_build_object('dispatch', 'accepted', 'run', 'in_progress', 'run_id', 9001,
                   'run_url', 'https://github.com/run/9001', 'served', :'fp1', 'served_asked_at', now())) = 'building',
                   'A: running, site shows release 1: still building');
select tcp_test.ok((select current_price from public.products where id = :dzata) = 110, 'A: nothing live yet');
-- Finished; then the site shows release 2.
select tcp_test.ok(tcp_private.observe_site_publish(:q2, jsonb_build_object('run', 'success', 'run_done_at', now(),
                   'served', :'fp1', 'served_asked_at', now() - interval '1 minute')) = 'unresolved',
                   'A: built, not yet seen on the site: unresolved');
select tcp_test.ok(tcp_private.observe_site_publish(:q2, jsonb_build_object('served', :'fp2', 'served_asked_at', now())) = 'live',
                   'A: the site shows release 2: live');
select tcp_test.ok((select current_price from public.products where id = :dzata) = 111, 'A: Dzata is 111 for invoices');
select tcp_test.ok((select count(*) from public.price_changes) = 1
               and (select old_price::text || '->' || new_price::text from public.price_changes) = '110.00->111.00',
                   'A: one price change recorded, 110 -> 111');
select tcp_test.ok((select from_edit_id from public.price_changes) is not null, 'A: ... linked to the draft edit');
select tcp_test.ok((select cr.release_no from public.site_live l join public.catalogue_releases cr on cr.id = l.release_id) = 2,
                   'A: site_live is release 2');
select tcp_test.ok((select count(*) from public.product_drafts) = 0, 'A: the published draft is no longer waiting');
select tcp_test.ok((select status from public.site_publish_requests where id = :q2) = 'live'
               and (select confirmed_at from public.site_publish_requests where id = :q2) is not null, 'A: request live, confirmed');
select tcp_test.ok(not exists (select site_id, current_price, name, unit, listed from public.products where site_id <> 'c3'
                               except select * from others_before), 'A: every other product unchanged');
-- Invoices: a new one uses 111.
set request.jwt.claim.sub = :sales;
set role authenticated;
select (public.create_customer('0244445555', 'Publish test')).id as cust \gset
select public.save_draft_invoice(null, :cust, null, null, null, null, null,
  format('[{"kind":"product","product_id":%s,"quantity":10}]', :dzata)::jsonb) as inv \gset
reset role;
select tcp_test.ok((select unit_price from public.invoice_lines where invoice_id = :inv) = 111, 'A: a new invoice uses 111');

-- ------------------------------------------------ B. run B: a failed build
set request.jwt.claim.sub = :owner;
set role authenticated;
select public.set_publish_test(true) \gset
select public.draft_product_change(:supa, 'price', '101', 'Test: failure run', gen_random_uuid()) \gset
select (public.publish_release('Test: build fails', gen_random_uuid())) ->> 'release_no' as r3 \gset
reset role;
select (q).id as q3, (q).test_failure as tf3 from (select tcp_private.begin_site_publish() q) x \gset
select tcp_test.ok(:'tf3' = 'checks', 'B: the build carries the failure switch');
select tcp_test.ok((select next_test_failure from tcp_private.site_publish_settings) is null, 'B: the switch is used once');
select tcp_test.ok(tcp_private.observe_site_publish(:q3, jsonb_build_object('dispatch', 'accepted', 'run', 'failure', 'run_id', 9002,
                   'run_url', 'https://github.com/run/9002', 'run_done_at', now(),
                   'served', :'fp2', 'served_asked_at', now() - interval '1 minute')) = 'unresolved',
                   'U: build failed, but the site read was asked before it finished: unresolved');
select tcp_test.ok(tcp_private.observe_site_publish(:q3, jsonb_build_object('served', :'fp2', 'served_asked_at', now() + interval '1 minute'),
                   now() + interval '2 minutes') = 'failed',
                   'B: build failed, a read asked after it finished shows release 2: failed');
select tcp_test.ok((select current_price from public.products where id = :supa) = 100, 'B: Supacem 42.5R still 100');
select tcp_test.ok((select cr.release_no from public.site_live l join public.catalogue_releases cr on cr.id = l.release_id) = 2,
                   'B: site_live still release 2');
select tcp_test.ok((select count(*) from public.price_changes) = 1, 'B: no price change recorded');
select tcp_test.ok((select count(*) from public.product_drafts where product_id = :supa) = 1, 'B: the draft is still waiting');
-- A build that failed but the site is not yet seen: unresolved, not failed.
set request.jwt.claim.sub = :owner;
set role authenticated;
select (public.publish_release('Test: again', gen_random_uuid())) ->> 'release_no' as r4 \gset
reset role;
select (tcp_private.begin_site_publish()).id as q4 \gset
select tcp_test.ok(tcp_private.observe_site_publish(:q4, jsonb_build_object('dispatch', 'accepted', 'run', 'failure', 'run_id', 9003,
                   'run_done_at', now())) = 'unresolved',
                   'B: failed build, site not read: unresolved (not failed on a guess)');
select tcp_test.ok(tcp_private.observe_site_publish(:q4, jsonb_build_object('served', :'fp2', 'served_asked_at', now() + interval '1 minute')) = 'failed',
                   'B: then a fresh read shows release 2: failed');
-- GitHub refusing the start.
set request.jwt.claim.sub = :owner;
set role authenticated;
select (public.publish_release('Test: refused', gen_random_uuid())) ->> 'release_no' as r5 \gset
reset role;
select (tcp_private.begin_site_publish()).id as q5 \gset
select tcp_test.ok(tcp_private.observe_site_publish(:q5, jsonb_build_object('dispatch', 'rejected')) = 'failed',
                   'B: GitHub refused the start: failed, nothing published');

-- ------------------------------------------------ U. unclear answers
select tcp_test.ok(tcp_private.dispatch_verdict(204) = 'accepted', 'U: 204 is accepted');
select tcp_test.ok(tcp_private.dispatch_verdict(c) = 'rejected', format('U: %s is a refusal', c)) from unnest(array[401, 403, 404, 422, 429]) c;
select tcp_test.ok(tcp_private.dispatch_verdict(c) = 'uncertain', format('U: %s is unclear', coalesce(c::text, 'no status')))
  from unnest(array[408, 500, 502, 503, 504, null]) c;
set request.jwt.claim.sub = :owner;
set role authenticated;
select (public.publish_release('Test: unclear start', gen_random_uuid())) ->> 'release_no' as r5b \gset
reset role;
select (tcp_private.begin_site_publish()).id as q5b \gset
select tcp_test.ok(tcp_private.observe_site_publish(:q5b, jsonb_build_object('dispatch', 'uncertain')) = 'unresolved',
                   'U: an unclear answer to the start: unresolved, not failed');
select tcp_test.ok((select check_note from public.site_publish_requests where id = :q5b) like '%unclear%paused%', 'U: ... with the reason');
select tcp_test.ok((tcp_private.begin_site_publish()).id is null, 'U: ... and publishing is paused');
select tcp_test.ok(tcp_private.observe_site_publish(:q5b, jsonb_build_object('served', :'fp2', 'served_asked_at', now())) = 'unresolved',
                   'U: no run seen, site shows the previous release: still unresolved');
select tcp_test.ok(tcp_private.observe_site_publish(:q5b, jsonb_build_object('run', 'failure', 'run_id', 9005, 'run_done_at', now(),
                   'served', :'fp2', 'served_asked_at', now() + interval '1 minute')) = 'failed',
                   'U: the run is found, it failed, and a fresh read shows the previous release: failed');

-- ------------------------------------------------ C. run C: not confirmed
set request.jwt.claim.sub = :owner;
set role authenticated;
select (public.publish_release('Test: unconfirmed', gen_random_uuid())) ->> 'release_no' as r6 \gset
reset role;
select fingerprint as fp6 from public.catalogue_releases where release_no = :r6 \gset
select (tcp_private.begin_site_publish()).id as q6 \gset
select tcp_test.ok(tcp_private.observe_site_publish(:q6, jsonb_build_object('dispatch', 'accepted', 'run', 'success', 'run_id', 9006,
                   'run_done_at', now())) = 'unresolved',
                   'C: built and published, not confirmed: unresolved');
-- Paused: a newer release waits.
set request.jwt.claim.sub = :owner;
set role authenticated;
select (public.publish_release('Test: waits behind', gen_random_uuid())) ->> 'release_no' as r7 \gset
reset role;
select tcp_test.ok((tcp_private.begin_site_publish()).id is null, 'C: while unresolved, nothing else begins');
-- Past the time limit: flagged, still unresolved, still paused.
select tcp_test.ok(tcp_private.observe_site_publish(:q6, '{}', now() + interval '31 minutes') = 'unresolved',
                   'C: past 30 minutes: still unresolved');
select tcp_test.ok((select flagged_at from public.site_publish_requests where id = :q6) is not null
               and (select check_note from public.site_publish_requests where id = :q6) like '%Publishing is paused%',
                   'C: flagged, with the reason');
select tcp_test.ok((tcp_private.begin_site_publish()).id is null, 'C: still paused');
select tcp_test.ok((select current_price from public.products where id = :supa) = 100, 'C: nothing live changed');
-- The site is then read and shows release 6: confirmed (reconciled).
select tcp_test.ok(tcp_private.observe_site_publish(:q6, jsonb_build_object('served', :'fp6', 'served_asked_at', now() + interval '39 minutes'),
                   now() + interval '40 minutes') = 'live',
                   'C: the site seen showing it: confirmed');
select tcp_test.ok((select current_price from public.products where id = :supa) = 101, 'C: live prices follow release 6');
select tcp_test.ok((tcp_private.begin_site_publish()).id is not null, 'C: the pause lifts: release 7 begins');

-- C2: flagged, then the previous release restored and seen again.
select id as q7 from public.site_publish_requests where status = 'building' \gset
select fingerprint as fp7 from public.catalogue_releases where release_no = :r7 \gset
select tcp_test.ok(tcp_private.observe_site_publish(:q7, jsonb_build_object('dispatch', 'accepted', 'run', 'success', 'run_id', 9007,
                   'run_done_at', now()), now() + interval '31 minutes') = 'unresolved',
                   'C2: flagged');
set request.jwt.claim.sub = :sales;
set role authenticated;
select tcp_test.fails('select public.restore_published_site()', 'the sales role cannot');
reset role;
set request.jwt.claim.sub = :owner;
set role authenticated;
select tcp_test.fails('select public.restore_published_site()', 'not connected');
reset role;
-- (No key in the test database: the restore's start is marked directly, as
-- restore_published_site marks it.)
update public.site_publish_requests
   set restore_attempts = 1, restore_ref = request_ref || '-restore-1', restore_requested_at = now() + interval '32 minutes'
 where id = :q7;
select tcp_test.ok(tcp_private.observe_site_publish(:q7, jsonb_build_object('served', :'fp7', 'served_asked_at', now() + interval '33 minutes'),
                   now() + interval '34 minutes') = 'unresolved',
                   'C2: restore pending: the site showing release 7 does not confirm it');
select tcp_test.ok(tcp_private.observe_site_publish(:q7, jsonb_build_object('restore_dispatch', 'accepted', 'restore_run', 'in_progress',
                   'restore_run_id', 9107, 'served', :'fp6', 'served_asked_at', now() + interval '35 minutes'),
                   now() + interval '36 minutes') = 'unresolved',
                   'C2: restore still running: the site showing release 6 does not fail it');
select tcp_test.ok(tcp_private.observe_site_publish(:q7, jsonb_build_object('restore_run', 'success', 'restore_done_at', now() + interval '40 minutes',
                   'served', :'fp6', 'served_asked_at', now() + interval '39 minutes'), now() + interval '41 minutes') = 'unresolved',
                   'C2: restore finished, but that read was asked before it finished: still unresolved');
select tcp_test.ok((select current_price from public.products where id = :supa) = 101
               and (select status from public.site_publish_requests where id = :q7) = 'unresolved', 'C2: nothing decided yet');
select tcp_test.ok(tcp_private.observe_site_publish(:q7, jsonb_build_object('served', :'fp6', 'served_asked_at', now() + interval '42 minutes'),
                   now() + interval '43 minutes') = 'failed',
                   'C2: a read asked after the restore finished shows release 6: failed');
select tcp_test.ok((select cr.release_no from public.site_live l join public.catalogue_releases cr on cr.id = l.release_id) = :r6,
                   'C2: site_live stays release 6');
select tcp_test.ok(not exists (select 1 from public.site_publish_requests where status in ('building', 'unresolved')),
                   'C2: nothing in flight: publishing resumes');

-- C3: restores that are refused, never start, or fail.
set request.jwt.claim.sub = :owner;
set role authenticated;
select public.draft_product_change(:supa, 'price', '102', 'Test: restore cases', gen_random_uuid()) \gset
select (public.publish_release('Test: restore cases', gen_random_uuid())) ->> 'release_no' as r8 \gset
reset role;
select fingerprint as fp8 from public.catalogue_releases where release_no = :r8 \gset
select (tcp_private.begin_site_publish()).id as q8 \gset
select tcp_test.ok(tcp_private.observe_site_publish(:q8, jsonb_build_object('dispatch', 'accepted', 'run', 'success', 'run_id', 9008,
                   'run_done_at', now()), now() + interval '31 minutes') = 'unresolved', 'C3: flagged');
update public.site_publish_requests
   set restore_attempts = 1, restore_ref = request_ref || '-restore-1', restore_requested_at = now() + interval '32 minutes'
 where id = :q8;
select tcp_test.ok(tcp_private.observe_site_publish(:q8, jsonb_build_object('restore_dispatch', 'rejected'), now() + interval '33 minutes') = 'unresolved', 'C3: GitHub refused the restore: still paused, the owner can try again');
select tcp_test.ok((select restore_requested_at from public.site_publish_requests where id = :q8) is null, 'C3: GitHub refused the restore: still paused, the owner can try again (restore flag)');
update public.site_publish_requests
   set restore_attempts = 2, restore_ref = request_ref || '-restore-2', restore_requested_at = now() + interval '34 minutes',
       restore_dispatch_result = null
 where id = :q8;
select tcp_test.ok(tcp_private.observe_site_publish(:q8, jsonb_build_object('restore_dispatch', 'uncertain'), now() + interval '50 minutes') = 'unresolved', 'C3: an unclear answer to the restore: waiting for its run');
select tcp_test.ok((select restore_requested_at from public.site_publish_requests where id = :q8) is not null, 'C3: an unclear answer to the restore: waiting for its run (restore flag)');
select tcp_test.ok(tcp_private.observe_site_publish(:q8, '{}', now() + interval '70 minutes') = 'unresolved', 'C3: no restore run within 30 minutes: still paused, the owner can try again');
select tcp_test.ok((select restore_requested_at from public.site_publish_requests where id = :q8) is null, 'C3: no restore run within 30 minutes: still paused, the owner can try again (restore flag)');
update public.site_publish_requests
   set restore_attempts = 3, restore_ref = request_ref || '-restore-3', restore_requested_at = now() + interval '71 minutes',
       restore_dispatch_result = null
 where id = :q8;
select tcp_test.ok(tcp_private.observe_site_publish(:q8, jsonb_build_object('restore_dispatch', 'accepted', 'restore_run', 'failure',
                   'restore_run_id', 9108, 'restore_done_at', now() + interval '75 minutes',
                   'served', :'fp8', 'served_asked_at', now() + interval '76 minutes'), now() + interval '77 minutes') = 'live',
                   'C3: the restore failed and a fresh read shows release 8: confirmed');
select tcp_test.ok((select cr.release_no from public.site_live l join public.catalogue_releases cr on cr.id = l.release_id) = :r8,
                   'C3: site_live is release 8');

-- ------------------------------------------------ P. permissions and switches
set request.jwt.claim.sub = :sales;
set role authenticated;
select tcp_test.ok((public.site_publish_state() ->> 'target') = 'preview', 'P: staff can see publishing (preview)');
select tcp_test.fails('select public.set_publish_test(true)', 'the sales role cannot');
reset role;
set request.jwt.claim.sub = :finance;
set role authenticated;
select tcp_test.fails('select public.set_publish_test(false, 10)', 'the finance role cannot');
select tcp_test.fails('select public.restore_published_site()', 'the finance role cannot');
select tcp_test.fails($$select tcp_private.observe_site_publish(1, '{}')$$, 'permission denied');
select tcp_test.fails('select * from tcp_private.site_publish_settings', 'permission denied');
reset role;
set request.jwt.claim.sub = :owner;
set role authenticated;
select tcp_test.ok((public.set_publish_test(false, 15) ->> 'hold_site_checks_until') is not null, 'P: the owner can hold the site checks');
select tcp_test.ok((public.set_publish_test(false, 0) ->> 'hold_site_checks_until') is null, 'P: ... and release them');
select tcp_test.fails('select public.set_publish_test(false, 999)', '0 to 360 minutes');
reset role;
select tcp_test.ok(not has_function_privilege('anon', f, 'execute'), format('P: the public cannot run %s', f))
  from unnest(array['public.site_publish_state()', 'public.set_publish_test(boolean, integer)', 'public.restore_published_site()']) f;
-- Live values still change only inside the confirmation step.
select tcp_test.fails(format('update public.products set current_price = 1 where id = %s', :dzata), 'confirmed live');

