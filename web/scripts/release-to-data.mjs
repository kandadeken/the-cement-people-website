/* ===========================================================================
   release-to-data.mjs - writes the website's price list from one release
   ---------------------------------------------------------------------------
   Catalogue publishing (preview test first; "TCP Catalogue Test Publish -
   Proposal", agreed with ChatGPT on 7 Dec 2026). A release is the frozen
   catalogue the owner published in the Back Office (catalogue_releases on
   Supabase). The build of a release must show exactly that release, so this
   script turns it into the three files the site and its tests read:

     web/src/data/products.json     the products, in the release's order
     web/src/data/categories.json   each tab's note and banner photo
     tests/baseline/products.json   the tests' reference copy (its "products"
                                    list only; everything else is kept)

   The catalogue rows and the estimator are both built from products.json,
   so they always show the same prices. tests/baseline is written from the
   same release on purpose: for a release build the release itself is the
   approved price list, and the whole test suite then checks the built site
   against it.

   Run:
       node scripts/release-to-data.mjs <release.json>
   where release.json is {"release_no": N, "fingerprint": "...",
   "catalogue": {...}} as release_for_build() returns it.

   It refuses (exit code 1, nothing written) rather than build something the
   site can't show correctly:
     - a listed product whose price is hidden, or that is not "available"
       (the website has no way to show either yet);
     - a listed product whose category is missing or not listed;
     - a missing or non-positive price, name, unit or id; duplicate ids;
     - two categories using one banner key with different photos.
   Products or categories that are not listed are simply left out.

   Uses only Node's built-in features.
   =========================================================================== */
import { readFileSync, writeFileSync } from "node:fs";
import { fileURLToPath } from "node:url";

const here = (p) => fileURLToPath(new URL(p, import.meta.url));
const file = process.argv[2];
if (!file) {
  console.error("Usage: node scripts/release-to-data.mjs <release.json>");
  process.exit(1);
}
const release = JSON.parse(readFileSync(file, "utf8"));
const cat = release && release.catalogue;
const problems = [];
if (!Number.isInteger(release.release_no) || release.release_no < 1) problems.push("the release has no release number");
if (!/^[0-9a-f]{64}$/.test(release.fingerprint || "")) problems.push("the release has no fingerprint");
if (!cat || !Array.isArray(cat.products) || !Array.isArray(cat.categories)) problems.push("the release has no catalogue");
if (problems.length) {
  console.error("Release refused:\n  - " + problems.join("\n  - "));
  process.exit(1);
}

// ---- Categories: listed ones, their notes and banner photos ----------------
const listedCats = new Map(cat.categories.filter((c) => c.listed).map((c) => [c.name, c]));
const banners = {};
const tabs = {};
for (const c of cat.categories.filter((c) => c.listed)) {
  const entry = {};
  if (c.banner) {
    const { key, src, srcset, w, h } = c.banner;
    if (!key || !src) problems.push(`category "${c.name}" has a banner without a key or photo`);
    const photo = { src, srcset, w, h };
    if (banners[key] && JSON.stringify(banners[key]) !== JSON.stringify(photo)) {
      problems.push(`banner "${key}" is used with two different photos`);
    }
    banners[key] = photo;
    entry.banner = key;
  }
  if (c.note) entry.note = c.note;
  if (Object.keys(entry).length) tabs[c.name] = entry;
}

// ---- Products: listed ones, in the release's order -------------------------
const ids = new Set();
const products = [];
for (const p of cat.products) {
  if (!p.listed) continue;
  const who = `product "${p.site_id || p.name}"`;
  if (!listedCats.has(p.category)) problems.push(`${who} is in category "${p.category}", which is missing or not listed`);
  if (!p.show_price) problems.push(`${who} has its price hidden, which the website can't show yet`);
  if (p.availability !== "available") problems.push(`${who} is "${p.availability}", which the website can't show yet`);
  for (const f of ["site_id", "name", "unit", "category"]) {
    if (typeof p[f] !== "string" || !p[f].trim()) problems.push(`${who} has no ${f}`);
  }
  const price = Number(p.price);
  if (!(price > 0)) problems.push(`${who} has an invalid price: ${p.price}`);
  if (ids.has(p.site_id)) problems.push(`${who} appears twice`);
  ids.add(p.site_id);
  // The same fields, in the same order, as products.json has always used.
  const row = { id: p.site_id, category: p.category, name: p.name, unit: p.unit, price };
  if (p.image) {
    row.image = p.image;
    if (p.image_alt) row.imageAlt = p.image_alt;
  }
  if (p.size) row.size = p.size;
  products.push(row);
}
if (!products.length) problems.push("the release lists no products");
if (problems.length) {
  console.error(`Release ${release.release_no} refused, nothing written:\n  - ` + problems.join("\n  - "));
  process.exit(1);
}

// ---- Write the three files ---------------------------------------------------
const json = (v) => JSON.stringify(v, null, 2) + "\n";
writeFileSync(here("../src/data/products.json"), json(products));

const catFile = JSON.parse(readFileSync(here("../src/data/categories.json"), "utf8"));
writeFileSync(here("../src/data/categories.json"), json({ _about: catFile._about, banners, categories: tabs }));

const basePath = here("../../tests/baseline/products.json");
const base = JSON.parse(readFileSync(basePath, "utf8"));
base.products = products.map(({ id, category, name, unit, price }) => ({ id, category, name, unit, price }));
writeFileSync(basePath, json(base));

console.log(`Release ${release.release_no} (${release.fingerprint.slice(0, 12)}…): ${products.length} products written.`);
