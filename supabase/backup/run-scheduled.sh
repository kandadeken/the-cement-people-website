#!/usr/bin/env bash
# =============================================================================
# One scheduled backup run (TCP Backup Routine v1.4, section 3), in two parts
# so the encrypted copy is stored BEFORE anything is recorded as "created":
#
#   run-scheduled.sh make
#     1. make-copy.sh: the copy, from one frozen moment, as tcp_backup;
#     2. a throwaway local Supabase is started and check-copy.sh restores
#        the copy into it and checks every figure; signin-test.sh signs in
#        as each active staff member and checks their role;
#     3. the three files are compressed and encrypted to every key in
#        AGE_RECIPIENTS (Daniel's everyday key and his paper key) into
#        OUT_DIR, with manifest.json beside them (counts, sizes and
#        fingerprints only, so it stays readable).
#     Writes STATE_DIR/result.json: what happened, for the "record" part.
#     The workflow then stores OUT_DIR (GitHub keeps it for 90 days).
#
#   run-scheduled.sh record
#     Records in the Back Office, through record_backup_run (the only thing
#     tcp_backup can write): "created" only if the copy was made, encrypted
#     AND stored (UPLOAD_OK=true); "verified" only if every check passed.
#     A failure is recorded as failed, with what went wrong, so Home turns
#     red at once. If even the database can't be reached, nothing can be
#     recorded: GitHub's failure email and Home's "no copy in the last day"
#     cover that case.
#
# Settings (environment):
#   SOURCE_DB_URL     tcp_backup's connection (session pooler), from a secret
#   AGE_RECIPIENTS    the public halves of the two keys, space-separated
#   RUN_ID            e.g. <github run id>-<attempt>-<slot>
#   PROJECT_LABEL     e.g. tcp-test
#   OUT_DIR, STATE_DIR, TARGET_DIR (folders for the copy, the result and the
#                     throwaway target project)
#   EXPECT_MIGRATION  the website repository's latest migration
#   STORED_BYTES      bytes the stored copies already use (from GitHub's API)
#   UPLOAD_OK         "true" when the workflow stored OUT_DIR ("record" only)
#   BACKUP_TEST_BREAK_COPY  "1" in the acceptance test only: damages the copy
#                     before it is checked, to prove a failed check is recorded
# =============================================================================
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
: "${SOURCE_DB_URL:?}" "${RUN_ID:?}" "${STATE_DIR:?}"
PROJECT_LABEL="${PROJECT_LABEL:-unknown}"
mkdir -p "$STATE_DIR"
RESULT="$STATE_DIR/result.json"
note() { echo "[run] $*" >&2; }

result() {  # stage ok error  (writes result.json; details/checks are read from STATE_DIR)
  python3 - "$STATE_DIR" "$1" "$2" "$3" <<'PY'
import json, os, sys
d, stage, ok, err = sys.argv[1], sys.argv[2], sys.argv[3] == "true", sys.argv[4]
r = {"stage": stage, "ok": ok, "error": err}
for name in ("details", "checks"):
    p = os.path.join(d, name + ".json")
    if os.path.exists(p):
        r[name] = json.load(open(p))
json.dump(r, open(os.path.join(d, "result.json"), "w"), sort_keys=True)
PY
}

make() {
  : "${AGE_RECIPIENTS:?}" "${OUT_DIR:?}" "${TARGET_DIR:?}"
  local copy="$STATE_DIR/copy"
  rm -rf "$copy" "$OUT_DIR"; mkdir -p "$OUT_DIR"
  result made false "the run stopped before the copy was made"
  if ! SOURCE_DB_URL="$SOURCE_DB_URL" OUT_DIR="$copy" PROJECT_LABEL="$PROJECT_LABEL" RUN_ID="$RUN_ID" \
       bash "$HERE/make-copy.sh" 2> >(tee "$STATE_DIR/make.log" >&2); then
    result made false "$(grep -m1 'FAILED' "$STATE_DIR/make.log" | sed 's/^\[make-copy\] FAILED: //' | head -c 600)"
    return 1
  fi
  cp "$copy/details.json" "$STATE_DIR/details.json"

  # Encrypt to every key, before anything else: the stored copy is only ever scrambled.
  local args=() r f
  for r in $AGE_RECIPIENTS; do args+=(-r "$r"); done
  [ "${#args[@]}" -ge 4 ] || { result made false "two keys are needed (everyday and paper)"; return 1; }
  for f in schema.sql data.sql logins.sql; do
    gzip -9c "$copy/$f" | age "${args[@]}" -o "$OUT_DIR/$f.gz.age"
    [ -s "$OUT_DIR/$f.gz.age" ] || { result made false "encrypting $f failed"; return 1; }
  done
  cp "$copy/manifest.json" "$OUT_DIR/manifest.json"
  result encrypted true ""

  [ "${BACKUP_TEST_BREAK_COPY:-}" = 1 ] && printf '\n-- damaged on purpose by the acceptance test\n' >> "$copy/data.sql"

  # Restore into a throwaway local Supabase and check everything.
  # shellcheck disable=SC1091
  source "$HERE/lib-local-supabase.sh"
  trap 'stop_project "$TARGET_DIR"' RETURN
  rm -rf "$TARGET_DIR"
  make_project "$TARGET_DIR" "tcp-restore-check" no 553
  start_project "$TARGET_DIR" DST
  local ok=true
  COPY_DIR="$copy" TARGET_DB_URL="$DST_DB" EXPECT_MIGRATION="${EXPECT_MIGRATION:-}" CHECKS_OUT="$STATE_DIR/checks.json" \
    bash "$HERE/check-copy.sh" || ok=false
  if [ "$ok" = true ]; then
    API_URL="$DST_API" ANON_KEY="$DST_ANON" MAILPIT_URL="$DST_MAIL" TARGET_DB_URL="$DST_DB" CHECKS_OUT="$STATE_DIR/checks.json" \
      bash "$HERE/signin-test.sh" || ok=false
  fi
  if [ "$ok" = true ]; then
    result checked true ""
  else
    local failed
    failed=$(python3 -c "import json,sys; print(', '.join(k for k, v in sorted(json.load(open(sys.argv[1]))['checks'].items()) if not v))" \
               "$STATE_DIR/checks.json" 2>/dev/null || echo "the checks did not finish")
    result encrypted false "checks failed: ${failed:-unknown}"
    return 1
  fi
}

record() {
  local B=(psql -X -q -t -A -v ON_ERROR_STOP=1 --no-psqlrc "$SOURCE_DB_URL")
  [ -f "$RESULT" ] || result made false "the run stopped before the copy was made"
  local stage ok err details msha
  stage=$(python3 -c "import json,sys; print(json.load(open(sys.argv[1]))['stage'])" "$RESULT")
  ok=$(python3 -c "import json,sys; print(str(json.load(open(sys.argv[1]))['ok']).lower())" "$RESULT")
  err=$(python3 -c "import json,sys; print(json.load(open(sys.argv[1]))['error'])" "$RESULT")
  if [ "${UPLOAD_OK:-}" != true ] && [ "$stage" != made ]; then
    stage=made ok=false err="the encrypted copy could not be stored on GitHub"
  fi
  # The manifest fingerprint ties the two records together; a failed run without one uses zeros.
  msha=$(python3 -c "import json,sys; print(json.load(open(sys.argv[1])).get('details', {}).get('manifest_sha256', '0'*64))" "$RESULT")
  rec() {  # kind passed details-json
    "${B[@]}" -c "begin read write;" \
      -c "select public.record_backup_run('$1', $2, '$RUN_ID', '$msha', \$j\$$3\$j\$::jsonb);" -c "commit;" >/dev/null
  }
  errjson() { python3 -c "import json,sys; print(json.dumps({'error': sys.argv[1] or 'unknown error'}))" "$1"; }
  if [ "$stage" = made ]; then
    rec created false "$(errjson "$err")"; note "recorded: copy failed ($err)"; return 1
  fi
  details=$(python3 -c "
import json, sys, os
r = json.load(open(sys.argv[1])); d = r['details']
if os.environ.get('STORED_BYTES'): d['stored_copies_bytes'] = int(os.environ['STORED_BYTES'])
print(json.dumps(d))" "$RESULT")
  rec created true "$details"
  if [ "$ok" = true ] && [ "$stage" = checked ]; then
    rec verified true "$(python3 -c "
import json, sys
d = json.loads(sys.argv[1]); d['checks'] = json.load(open(sys.argv[2]))['checks']['checks']
print(json.dumps(d))" "$details" "$RESULT")"
    note "recorded: copy made and verified"
  else
    rec verified false "$(errjson "$err")"; note "recorded: copy made, but the check failed ($err)"; return 1
  fi
}

case "${1:-}" in
  make) make ;;
  record) record ;;
  *) echo "usage: run-scheduled.sh make|record" >&2; exit 2 ;;
esac
