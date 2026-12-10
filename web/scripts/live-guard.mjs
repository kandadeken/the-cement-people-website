/* ===========================================================================
   live-guard.mjs - stops a deploy that would change the live prices by mistake
   ---------------------------------------------------------------------------
   Live price publishing ("TCP Live Price Publishing - Plan", 8 Dec 2026, and
   ChatGPT's review the same day). Two workflows deploy thecementpeople.com:
     publish-live.yml  a price release from the production database, which
                       afterwards records what it deployed on the branch
                       "live-release" (data files + release.json);
     astro-publish.yml a website code change, built with the prices recorded
                       on "live-release".
   Release 7 on the preview showed the site can serve a new release before
   GitHub has finished recording it. If that recording ever failed, the
   branch would hold the PREVIOUS prices, and a code deploy would put them
   back. So, just before a code deploy, this compares:
     recorded  the release.json the code build was made with (from
               "live-release"), or "none" when that branch does not exist;
     served    https://thecementpeople.com/release.json, read now.
   and says whether the deploy may go ahead:
     none + site has no release.json   go ahead (live publishing never used:
                                       the site is built from the code's own
                                       price file, as before)
     X + site shows X                  go ahead (same prices)
     anything else                     STOP, saying what differs
   It also stops when the site cannot be read, rather than guess.

   Run:
       node scripts/live-guard.mjs <recorded release.json | none> <served URL or file>
   Exit code 0 = go ahead, 1 = stop. Uses only Node's built-in features.
   =========================================================================== */
import { readFileSync, existsSync } from "node:fs";

const [recordedArg, servedArg] = process.argv.slice(2);
if (!recordedArg || !servedArg) {
  console.error("Usage: node scripts/live-guard.mjs <recorded release.json | none> <served URL or file>");
  process.exit(2);
}

// The fingerprint in a release.json text, or a reason it has none.
function fingerprintOf(text, where) {
  let data;
  try { data = JSON.parse(text); } catch { throw new Error(`${where} is not valid JSON`); }
  if (!/^[0-9a-f]{64}$/.test(data.fingerprint || "")) throw new Error(`${where} has no fingerprint`);
  return { fingerprint: data.fingerprint, release: data.release_no };
}

// What the site serves: {missing: true} for a 404, else its fingerprint.
// A fresh address every time, so no cache answers for the site.
async function served(arg) {
  if (!/^https?:\/\//.test(arg)) {
    if (!existsSync(arg)) return { missing: true };
    return fingerprintOf(readFileSync(arg, "utf8"), arg);
  }
  const url = `${arg}${arg.includes("?") ? "&" : "?"}guard=${Date.now()}`;
  const res = await fetch(url, { headers: { "Cache-Control": "no-cache" } });
  if (res.status === 404) return { missing: true };
  if (!res.ok) throw new Error(`the site answered ${res.status} for ${arg}`);
  return fingerprintOf(await res.text(), arg);
}

try {
  const recorded = recordedArg === "none" ? null : fingerprintOf(readFileSync(recordedArg, "utf8"), recordedArg);
  const site = await served(servedArg);
  if (!recorded && site.missing) {
    console.log("Go ahead: live price publishing has not been used (no recorded release, none on the site).");
    process.exit(0);
  }
  if (recorded && !site.missing && recorded.fingerprint === site.fingerprint) {
    console.log(`Go ahead: the site shows release ${site.release}, the release this build was made with.`);
    process.exit(0);
  }
  const was = recorded ? `release ${recorded.release} (${recorded.fingerprint.slice(0, 12)}…)` : "no recorded release";
  const now = site.missing ? "no release.json" : `release ${site.release} (${site.fingerprint.slice(0, 12)}…)`;
  console.error(`::error::STOP: this build was made with ${was}, but the site shows ${now}. ` +
    "Deploying it could change the live prices. Nothing was deployed. If a price publish has just finished, " +
    "run this workflow again; otherwise check the last publish-live.yml run.");
  process.exit(1);
} catch (err) {
  console.error(`::error::STOP: could not check the live release (${err.message}). Nothing was deployed.`);
  process.exit(1);
}
