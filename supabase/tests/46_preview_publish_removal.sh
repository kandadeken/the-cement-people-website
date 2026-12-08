#!/usr/bin/env bash
# =============================================================================
# Catalogue publishing, preview test (20261207190000): the prepared removal.
#   1. Before any publish has started, the removal takes away the schedule's
#      functions, the settings and the added columns, and the migration can
#      be applied again afterwards.
#   2. Once a publish has started, the removal refuses and changes nothing.
# =============================================================================
set -euo pipefail
DB="${TCP_TEST_DB:?run this through run-tests.sh}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MIGRATION="$HERE/migrations/20261207190000_preview_publish.sql"
REMOVE="$HERE/rollback/20261207190000_preview_publish_remove.sql"
PSQL=(psql -X -q -t -A -v ON_ERROR_STOP=1 --no-psqlrc -d "$DB")
fail() { echo "TEST FAILED: $1"; exit 1; }
q() { "${PSQL[@]}" -c "$1"; }
fns() { q "select count(*) from pg_proc where proname in ('site_publish_state', 'observe_site_publish', 'begin_site_publish', 'confirm_site_publish')"; }

# ---------------------------------------------- 1. removal, then again
[ "$(fns)" = "4" ] || fail "1: the migration's functions should be there"
"${PSQL[@]}" -f "$REMOVE" >/dev/null
[ "$(fns)" = "0" ] || fail "1: the removal should drop the functions"
[ "$(q "select count(*) from pg_class where relname = 'site_publish_settings'")" = "0" ] || fail "1: the settings table should go"
[ "$(q "select count(*) from information_schema.columns where table_name = 'site_publish_requests' and column_name = 'request_ref'")" = "0" ] \
  || fail "1: the added columns should go"
"${PSQL[@]}" --single-transaction -f "$MIGRATION" >/dev/null || fail "1: the migration should apply again"
[ "$(fns)" = "4" ] || fail "1: the functions should be back"

# ---------------------------------------------- 2. refused once a publish started
"${PSQL[@]}" -c "set request.jwt.claim.sub = '11111111-1111-1111-1111-111111111111'; set role authenticated;
  select public.draft_product_change((select id from public.products where site_id = 'c3'), 'price', '111', 'x', gen_random_uuid());
  select public.publish_release('Test', gen_random_uuid());" >/dev/null
q "select tcp_private.begin_site_publish();" >/dev/null
if out=$("${PSQL[@]}" -f "$REMOVE" 2>&1); then fail "2: the removal should refuse once a publish started"; fi
echo "$out" | grep -q "a publish has already been started" || fail "2: the removal should say why: $out"
[ "$(fns)" = "4" ] || fail "2: a refused removal must change nothing"
echo "ok"
