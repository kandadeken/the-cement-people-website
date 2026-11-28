#!/usr/bin/env bash
# =============================================================================
# The catalogue at the same moment (Catalogue and Publishing Design v1.3,
# sections 4, 5 and 11). The timing is made certain: the first call is held
# open for 2 seconds before it is saved; the second is sent meanwhile.
#   A. Two owners press Publish together: they get consecutive release
#      numbers, the later one waits behind the earlier, and the earlier
#      (still only queued) is superseded by it (design case A).
#   B. A draft edit made while Publish is being saved waits for it, and then
#      lands as a draft for the NEXT release: it is neither lost nor slipped
#      into the release being made.
#   C. Two edits to the same price at once: both are recorded, one after the
#      other, and the draft is the later one.
#   D. A bulk change and a single edit to the same product at once: one
#      waits for the other; the history shows both, in order.
#   E. The same request sent twice at once: one draft edit, not two.
# =============================================================================
set -euo pipefail
DB="${TCP_TEST_DB:?run this through run-tests.sh}"
OWNER="11111111-1111-1111-1111-111111111111"
as() { echo "set request.jwt.claim.sub = '$1'; set role authenticated;"; }
q() { psql -X -q -t -A -v ON_ERROR_STOP=1 -d "$DB" -c "$1"; }
run() { psql -X -q -t -A -v ON_ERROR_STOP=1 -d "$DB" -c "$(as "$OWNER")" -c "$1"; }
held() { psql -X -q -t -A -v ON_ERROR_STOP=1 -d "$DB" -c "$(as "$OWNER")" -c "begin; $1; select pg_sleep(2); commit;" >/dev/null; }
fail() { echo "TEST FAILED: $1"; exit 1; }
draft() { echo "select public.draft_product_change($1, 'price', '$2', '$3', gen_random_uuid())"; }

# ---------------------------------------------- A. two Publish presses
run "$(draft 1 78 'A')" >/dev/null
held "select public.publish_release('First', gen_random_uuid())" & first=$!
sleep 0.7
run "select public.publish_release('Second', gen_random_uuid());" >/dev/null || fail "A: the second Publish failed"
wait $first || fail "A: the first Publish failed"
[ "$(q "select string_agg(r.release_no || ':' || q.status || ':' || r.note, ' ' order by r.release_no)
          from public.site_publish_requests q join public.catalogue_releases r on r.id = q.release_id")" \
  = "2:superseded:First 3:queued:Second" ] || fail "A: expected 2 superseded by 3"

# ---------------------------------------------- B. an edit during Publish
run "$(draft 2 100 'B before')" >/dev/null
held "select public.publish_release('Third', gen_random_uuid())" & first=$!
sleep 0.7
run "$(draft 2 105 'B during')" >/dev/null || fail "B: the edit failed"
wait $first || fail "B: Publish failed"
[ "$(q "select x ->> 'price' from public.catalogue_releases r, jsonb_array_elements(r.catalogue -> 'products') x
         where r.release_no = 4 and x ->> 'site_id' = 'c2'")" = "100.00" ] || fail "B: the release took the edit made after Publish"
[ "$(q "select value from public.product_drafts where product_id = 2 and field = 'price'")" = "105.00" ] \
  || fail "B: the later edit is not waiting as a draft"
INCL=$(q "select (e ->> 'edit_id') from public.catalogue_releases r, jsonb_array_elements(r.included_edits) e
           where r.release_no = 4 and (e ->> 'id')::int = 2 and e ->> 'field' = 'price'")
NOW=$(q "select edit_id from public.product_drafts where product_id = 2 and field = 'price'")
[ "$INCL" != "$NOW" ] || fail "B: the draft still carries the released edit id"

# ---------------------------------------------- C. two edits to one price
held "$(draft 3 111 'C first')" & first=$!
sleep 0.7
run "$(draft 3 112 'C second')" >/dev/null || fail "C: the second edit failed"
wait $first || fail "C: the first edit failed"
[ "$(q "select string_agg(old_price || '>' || new_price, ' ' order by id) from public.price_draft_edits where product_id = 3")" \
  = "110.00>111.00 111.00>112.00" ] || fail "C: the two edits are not both recorded in order"
[ "$(q "select value from public.product_drafts where product_id = 3 and field = 'price'")" = "112.00" ] || fail "C: wrong draft kept"

# ---------------------------------------------- D. bulk and single together
held "select public.draft_bulk_price_change(array[4, 5], 'amount', 10, 'D bulk', gen_random_uuid())" & first=$!
sleep 0.7
run "$(draft 4 200 'D single')" >/dev/null || fail "D: the single edit failed"
wait $first || fail "D: the bulk change failed"
[ "$(q "select string_agg(old_price || '>' || new_price, ' ' order by id) from public.price_draft_edits where product_id = 4")" \
  = "120.00>130.00 130.00>200.00" ] || fail "D: the history is not bulk then single"

# ---------------------------------------------- E. one request sent twice
REQ="eeeeeeee-0000-0000-0000-000000000001"
held "select public.draft_product_change(6, 'price', '80', 'E', '$REQ')" & first=$!
sleep 0.7
run "select public.draft_product_change(6, 'price', '80', 'E', '$REQ');" >/dev/null || fail "E: the repeat failed"
wait $first || fail "E: the first failed"
[ "$(q "select count(*) from public.catalogue_draft_edits where request_id = '$REQ'")" = "1" ] || fail "E: the request made two edits"

echo "catalogue races: all passed"
