#!/usr/bin/env bash
# =============================================================================
# wait-turn.sh - wait until every EARLIER publishing run has finished
# -----------------------------------------------------------------------------
# Live price publishing (plan of 8 Dec 2026; ChatGPT's reviews of PR #57).
# Used by publish-live.yml and astro-publish.yml just before they deploy
# thecementpeople.com. It lists the runs of the named workflows with the
# GitHub CLI and asks turnstile.mjs whether anything earlier is still going.
#
# A failed or unreadable answer from GitHub is NEVER taken as "nothing is
# running" (ChatGPT, 10 Dec 2026): that round counts as not clear, it waits
# and asks again. After the last round it stops the deploy (exit 1).
#
# Run:  web/scripts/wait-turn.sh <run id> <run created_at> <workflow file>...
# Needs: GITHUB_REPOSITORY, GH_TOKEN (as in any workflow step).
# Settings for tests: GH (the command used, default "gh"), TURN_ROUNDS
# (default 160), TURN_SLEEP seconds (default 15): 160 x 15 s = 40 minutes.
# Exit 0 = deploy now; 1 = still not clear after the last round.
# =============================================================================
set -uo pipefail
RUN_ID="$1"; CREATED="$2"; shift 2
GH="${GH:-gh}"; ROUNDS="${TURN_ROUNDS:-160}"; PAUSE="${TURN_SLEEP:-15}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT

for round in $(seq 1 "$ROUNDS"); do
  ok=1
  : > "$TMP/list"
  for wf in "$@"; do
    # One list per workflow; any failure (network, rate limit, an answer
    # that is not the expected JSON) makes this round "not clear".
    if ! "$GH" api "repos/$GITHUB_REPOSITORY/actions/workflows/$wf/runs?per_page=50" > "$TMP/$wf.json" 2> "$TMP/err" \
       || ! node -e 'const r=JSON.parse(require("node:fs").readFileSync(process.argv[1],"utf8"));if(!Array.isArray(r.workflow_runs))process.exit(1)' "$TMP/$wf.json" 2>/dev/null; then
      echo "Round $round: could not read the runs of $wf from GitHub ($(head -c 200 "$TMP/err")); not taking that as clear."
      ok=0; break
    fi
    echo "$TMP/$wf.json" >> "$TMP/list"
  done
  if [ "$ok" = 1 ]; then
    node -e 'const f=require("node:fs");const all=f.readFileSync(process.argv[1],"utf8").trim().split("\n").flatMap(p=>JSON.parse(f.readFileSync(p,"utf8")).workflow_runs);f.writeFileSync(process.argv[2],JSON.stringify(all))' "$TMP/list" "$TMP/runs.json"
    if node "$HERE/turnstile.mjs" "$RUN_ID" "$CREATED" < "$TMP/runs.json"; then exit 0; fi
  fi
  [ "$round" -lt "$ROUNDS" ] && sleep "$PAUSE"
done
echo "::error::Earlier publishing runs are still going (or GitHub could not be read) after $ROUNDS checks. Nothing was deployed."
exit 1
