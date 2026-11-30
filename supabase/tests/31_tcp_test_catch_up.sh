#!/usr/bin/env bash
# =============================================================================
# The tcp-test catch-up script (supabase/one-off/20261130_tcp_test_catch_up.sql)
#   1. On a database like tcp-test today (every migration before the
#      catalogue, the price list from before PR #46, a paid invoice), it
#      brings the products to exactly the website's products.json: 19
#      products, same names, units and prices. The invoice is unchanged.
#   2. Run a second time, it refuses and changes nothing.
#   3. The catalogue migration then makes release 1 equal to the website,
#      in the website's order, 20 mm rods first, with their size tags.
#   4. On any other database (the current seed, as production would start;
#      or with the catalogue already applied) it refuses, changing nothing.
# =============================================================================
set -euo pipefail
DB="${TCP_TEST_DB:?run this through run-tests.sh}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
PC="20261128120000"
T="${DB}_catch_up"
PSQL=(psql -X -q -t -A -v ON_ERROR_STOP=1 --no-psqlrc)
fail() { echo "TEST FAILED: $1"; exit 1; }
q() { "${PSQL[@]}" -d "$T" -c "$1"; }
CATCH="$HERE/one-off/20261130_tcp_test_catch_up.sql"
build() {  # $1 = seed file
  dropdb --if-exists "$T" >/dev/null 2>&1 || true; createdb "$T"
  "${PSQL[@]}" -d "$T" -f "$HERE/tests/support/supabase_stub.sql" >/dev/null
  for m in "$HERE"/migrations/*.sql; do [[ "$(basename "$m")" < "$PC" ]] && "${PSQL[@]}" -d "$T" -f "$m" >/dev/null; done
  "${PSQL[@]}" -d "$T" -f "$1" >/dev/null
  "${PSQL[@]}" -d "$T" -f "$HERE/tests/support/test_helpers.sql" >/dev/null
}
trap 'dropdb --if-exists "$T" >/dev/null 2>&1 || true' EXIT
# The website's price list, as "site_id|name|unit|price" lines, in its order.
WEB=$(python3 -c "
import json
for p in json.load(open('$ROOT/web/src/data/products.json')):
    print(f\"{p['id']}|{p['name']}|{p['unit']}|{float(p['price']):.2f}\")")

# ---------------------------------------------- 1. tcp-test as it is today
build "$HERE/tests/support/seed_tcp_test_before_46.sql"
OWNER="11111111-1111-1111-1111-111111111111"
"${PSQL[@]}" -d "$T" -c "set request.jwt.claim.sub = '$OWNER'; set role authenticated;" \
  -c "select public.create_customer('0241234567', 'Ama');" \
  -c "select public.save_draft_invoice(null, 1, null, null, null, null, null, '[{\"kind\":\"product\",\"product_id\":2,\"quantity\":10}]'::jsonb);" \
  -c "select public.issue_invoice(1);" -c "select (public.record_payment(1, 500, 'cash')).id;" >/dev/null
doc() { "${PSQL[@]}" -d "$T" -c "set request.jwt.claim.sub = '$OWNER'; set role authenticated;" \
        -c "select public.invoice_document(1)::text || (select public.receipt_document(1))::text;"; }
BEFORE=$(doc)
"${PSQL[@]}" -d "$T" -f "$CATCH" >/dev/null || fail "the catch-up script failed on a tcp-test-like database"
[ "$(q "select count(*) from public.products")" = "19" ] || fail "expected 19 products"
DBP=$(q "select site_id || '|' || name || '|' || unit || '|' || current_price from public.products order by site_id")
[ "$DBP" = "$(echo "$WEB" | sort)" ] || fail "the products differ from the website's price list: $(diff <(echo "$DBP") <(echo "$WEB" | sort) | head -4 | tr '\n' ' ')"
[ "$(doc)" = "$BEFORE" ] \
  || fail "the issued invoice or its payment changed"

# ---------------------------------------------- 2. a second run refuses
if "${PSQL[@]}" -d "$T" -f "$CATCH" >/dev/null 2>&1; then fail "a second run was allowed"; fi
[ "$(q "select count(*) from public.products")" = "19" ] || fail "the refused second run changed something"

# ---------------------------------------------- 3. then the catalogue migration
"${PSQL[@]}" -d "$T" -f "$HERE/migrations/${PC}_catalogue_pr1.sql" >/dev/null
REL=$(q "select string_agg((x ->> 'site_id') || '|' || (x ->> 'name') || '|' || (x ->> 'unit') || '|' || (x ->> 'price'), E'\n' order by n)
          from public.catalogue_releases r, jsonb_array_elements(r.catalogue -> 'products') with ordinality t(x, n) where r.release_no = 1")
[ "$REL" = "$WEB" ] || fail "release 1 differs from the website (order or values): $(diff <(echo "$REL") <(echo "$WEB") | head -4 | tr '\n' ' ')"
[ "$(q "select string_agg(x ->> 'size', ',' order by n) from public.catalogue_releases r,
         jsonb_array_elements(r.catalogue -> 'products') with ordinality t(x, n) where r.release_no = 1 and x ->> 'site_id' in ('i7', 'j7')")" \
  = "20 mm,20 mm" ] || fail "the 20 mm rods have no size tag"
if "${PSQL[@]}" -d "$T" -f "$CATCH" >/dev/null 2>&1; then fail "it ran with the catalogue applied"; fi

# ---------------------------------------------- 4. anywhere else it refuses
build "$HERE/tests/support/seed_before_catalogue.sql"
BEFORE=$(q "select string_agg(site_id || '=' || current_price, ',' order by id) from public.products")
if "${PSQL[@]}" -d "$T" -f "$CATCH" >/dev/null 2>&1; then fail "it ran on a database that already has the new price list"; fi
[ "$(q "select string_agg(site_id || '=' || current_price, ',' order by id) from public.products")" = "$BEFORE" ] || fail "the refusal changed prices"

echo "tcp-test catch-up checked"
