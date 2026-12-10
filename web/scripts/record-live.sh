#!/usr/bin/env bash
# =============================================================================
# record-live.sh - record on the branch live-release what was just deployed
# -----------------------------------------------------------------------------
# Live price publishing (plan of 8 Dec 2026; ChatGPT's reviews of PR #57).
# Run by publish-live.yml right after a successful deployment. The branch
# holds what thecementpeople.com was built from: the three public data files
# and release.json. "Astro publishing" builds code changes with them.
#
# ChatGPT (10 Dec 2026): a publish checks out the repository before it waits
# its turn; an earlier publish may record in the meantime, and recording on
# that stale copy would fail. So this always FETCHES the branch as it is now,
# records on top of it, and if the push is still refused (someone recorded in
# between) fetches and records again, up to 5 times.
#
# Run (inside a clone of the repository):
#   web/scripts/record-live.sh <record folder> <commit message>
# Exit 0 = recorded; 1 = could not record (the deploy itself already happened;
# the run fails so the database and the code deploy's guard catch it).
# =============================================================================
set -uo pipefail
RECORD="$(cd "$1" && pwd)"; MESSAGE="$2"
git config user.name "TCP live publish"
git config user.email "actions@users.noreply.github.com"

for attempt in 1 2 3 4 5; do
  if git fetch -q origin "+refs/heads/live-release:refs/remotes/origin/live-release" 2>/dev/null; then
    git checkout -q -f -B live-release origin/live-release || exit 1
  else
    # No branch yet: the first live release starts it.
    git checkout -q -f --orphan live-release || exit 1
    git rm -rqf --cached . > /dev/null 2>&1 || true
  fi
  find . -mindepth 1 -maxdepth 1 ! -name .git -exec rm -rf {} +
  cp -a "$RECORD/." .
  git add -A
  if git diff --cached --quiet; then
    echo "live-release already holds exactly this release."
    exit 0
  fi
  git commit -q -m "$MESSAGE" || exit 1
  if git push -q origin live-release 2>/dev/null; then
    echo "Recorded on live-release (attempt $attempt): $MESSAGE"
    exit 0
  fi
  echo "The push was refused (live-release moved); fetching it again."
  sleep 2
done
echo "::error::Could not record the deployment on live-release after 5 attempts."
exit 1
