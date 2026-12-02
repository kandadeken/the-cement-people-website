#!/usr/bin/env bash
# =============================================================================
# Should a backup run started by Supabase's scheduler skip itself?
#
# Reads GitHub's list of this repository's stored artifacts on stdin: one or
# more pages of "GET /repos/{owner}/{repo}/actions/artifacts" as
# "gh api --paginate" prints them (every page is read, not just the first
# 100 artifacts), and prints:
#   skip  if an encrypted copy (an artifact named tcp-test-...) that has not
#         expired was stored at or after SINCE (the first argument, an ISO
#         time such as 2026-12-03T00:45:00Z);
#   go    otherwise.
#
# Why artifacts, not "successful runs": an artifact is only stored after a
# copy was made, encrypted, restored and checked (make-copy, check-copy and the
# sign-in test all passed). A run that skipped itself, or failed, or was some
# other workflow, stores none, so it can never count as a good copy, and a
# failed backup is always retried by the next start.
#
# Used by the backup job in tcp-backups (see tcp-backups-workflow.example.yml).
# Tested by supabase/tests/41_backup_second_trigger.sh.
# =============================================================================
set -euo pipefail
SINCE="${1:?usage: recent-copy.sh SINCE < artifacts.json}"
n=$(jq -s --arg since "$SINCE" '[.[].artifacts[]? | select((.name | startswith("tcp-test-")) and (.expired | not)
                                     and .created_at >= $since)] | length')
if [ "$n" -gt 0 ]; then echo skip; else echo go; fi
