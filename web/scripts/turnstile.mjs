/* ===========================================================================
   turnstile.mjs - one deploy of thecementpeople.com at a time, in order
   ---------------------------------------------------------------------------
   Live price publishing (plan of 8 Dec 2026, and ChatGPT's review the same
   day). GitHub's "concurrency" setting keeps only ONE waiting run per group:
   a newer run cancels the one already waiting. That must never happen to a
   price publish or a restore. So publish-live.yml has no concurrency group
   (every request is kept), and before deploying, each workflow waits here
   until every EARLIER run it must not overtake has finished:
     publish-live.yml  waits for earlier publish-live runs and earlier
                       Astro publishing runs;
     astro-publish.yml waits for earlier publish-live runs (its own runs are
                       already one at a time through its group, and a newer
                       code change replacing an older waiting one is fine:
                       the newer code is what should go live).
   "Earlier" = created before this run (by GitHub's clock; ties by run id).
   A run that has finished, in any way, no longer holds anyone up.

   Run (the workflow lists the runs with the GitHub CLI and pipes them in):
       node scripts/turnstile.mjs <this run id> <this run's created_at> < runs.json
   runs.json = a JSON array of runs as GitHub's API returns them
   ({id, status, created_at, name, html_url}).
   Exit code 0 = nothing earlier is still going: deploy now.
             3 = wait: earlier runs still going (listed).
   Uses only Node's built-in features.
   =========================================================================== */
import { readFileSync } from "node:fs";

const [ownId, ownCreated] = process.argv.slice(2);
if (!ownId || !ownCreated) {
  console.error("Usage: node scripts/turnstile.mjs <run id> <created_at> < runs.json");
  process.exit(2);
}
const runs = JSON.parse(readFileSync(0, "utf8"));
const FINISHED = new Set(["completed"]);
const mine = Number(ownId), myTime = Date.parse(ownCreated);

const ahead = runs.filter((r) => {
  if (Number(r.id) === mine || FINISHED.has(r.status)) return false;
  const t = Date.parse(r.created_at);
  return t < myTime || (t === myTime && Number(r.id) < mine);
});

if (ahead.length === 0) {
  console.log("Nothing earlier is still going: deploying now.");
  process.exit(0);
}
for (const r of ahead) console.log(`Waiting for ${r.name || "run"} ${r.id} (${r.status}, started ${r.created_at}) ${r.html_url || ""}`);
process.exit(3);
