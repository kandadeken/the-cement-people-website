#!/usr/bin/env bash
# =============================================================================
# Live price publishing target (20261208170000): the prepared removal.
#   1. While the setting is on the preview and no live request was made, the
#      removal puts the preview-only checks back, drops the publisher column,
#      publish_current_release and dispatch_inputs, and the migration can be
#      applied again afterwards.
#   2. With the setting on the live site, the removal refuses and changes
#      nothing.
# =============================================================================
set -euo pipefail
DB="${TCP_TEST_DB:?run this through run-tests.sh}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MIGRATION="$HERE/migrations/20261208170000_live_publish_target.sql"
REMOVE="$HERE/rollback/20261208170000_live_publish_target_remove.sql"
PSQL=(psql -X -q -t -A -v ON_ERROR_STOP=1 --no-psqlrc -d "$DB")
fail() { echo "TEST FAILED: $1"; exit 1; }
q() { "${PSQL[@]}" -c "$1"; }
fns() { q "select count(*) from pg_proc where proname in ('publish_current_release', 'dispatch_inputs', 'public_catalogue', 'public_release_text', 'public_fingerprint', 'site_shows')"; }
col() { q "select count(*) from information_schema.columns where table_name = 'site_publish_settings' and column_name = 'publisher'"; }
live() { q "update tcp_private.site_publish_settings set target = 'live', repo = 'kandadeken/the-cement-people-website',
  workflow = 'publish-live.yml', site_url = 'https://thecementpeople.com', publisher = 'tcp-production-1'"; }

# ---------------------------------------------- 1. removal, then again
[ "$(fns)" = "6" ] && [ "$(col)" = "1" ] || fail "1: the migration should be there"
"${PSQL[@]}" -f "$REMOVE" >/dev/null
[ "$(fns)" = "0" ] || fail "1: the removal should drop the functions"
[ "$(col)" = "0" ] || fail "1: the publisher column should go"
if q "update tcp_private.site_publish_settings set site_url = 'https://thecementpeople.com'" 2>/dev/null; then
  fail "1: after the removal only the preview may be named"
fi
q "select tcp_private.begin_site_publish()" >/dev/null || fail "1: the restored start should still work"
"${PSQL[@]}" --single-transaction -f "$MIGRATION" >/dev/null || fail "1: the migration should apply again"
[ "$(fns)" = "6" ] && [ "$(col)" = "1" ] || fail "1: the functions and column should be back"

# ---------------------------------------------- 2. refused while live
live
if out=$("${PSQL[@]}" -f "$REMOVE" 2>&1); then fail "2: the removal should refuse while the setting names the live site"; fi
echo "$out" | grep -q "names the live site" || fail "2: the removal should say why: $out"
[ "$(fns)" = "6" ] && [ "$(col)" = "1" ] || fail "2: a refused removal must change nothing"
echo "ok"
