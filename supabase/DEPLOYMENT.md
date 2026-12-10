# Going live, backups and recovery

This is the plan for moving the tested database onto a real Supabase project.
**None of it happens until Daniel (with ChatGPT) approves it.** Each numbered
step is a separate go-ahead.

## Test project (in place since 21 November 2026)

Before the real project, a **free test project** checks the database on real
Supabase. It only ever holds made-up records.

| | |
| --- | --- |
| Project | `tcp-test`, in the organisation "TCP Org" (Free plan) |
| Address | `https://cdwnytycinqhgqzbkaro.supabase.co` |
| Region | Central EU (Frankfurt), the nearest Supabase region to Ghana |
| Linked to | this repository, branch `main`, through Supabase's GitHub integration |
| Preview branches | off (a Pro-plan feature; not needed) |

> **Important: merging into `main` now changes the test database.** Supabase
> applies any new file in `supabase/migrations/` to `tcp-test` when it reaches
> `main`. So database pull requests are reviewed knowing that merging them
> deploys them to the test project. That is harmless for made-up records, and
> it is also how we prove the deployment route works.
>
> Whether the **real** project is linked the same way, or deployed by hand
> with the command-line tool (step 3), is a separate decision for go-live,
> because there a merge would change live business records.

The starting price list (`seed.sql`) is not loaded by the link on its own;
it is added to the test project separately after the first deployment.

## TCP Back Office on the test project

**Since the Back Office (22 Nov 2026):** the staff app lives at
`thecementpeople.com/back-office/`; the old `/invoice-desk/` address only
forwards there, keeping everything after `?` and `#`, so older sign-in emails
still work. After the Back Office is merged, Daniel changes once:

- Authentication → URL Configuration: **Site URL** →
  `https://thecementpeople.com/back-office/`, and add the same address under
  **Redirect URLs**. Keep the `/invoice-desk/` entry for about a week, then
  remove it.
- Phone bookmarks or home-screen shortcuts → the new address.

**An invitation that is not opened within the hour** (22 Nov 2026): email
links last about an hour. An invited person who has not opened the link stays
"unconfirmed", and with sign-ups off Supabase then refuses them a sign-in
email ("Signups not allowed"). Fix: send a new invitation (Authentication →
Users → the user → "Send invitation" again, opened within the hour), or on the
test project mark the login confirmed in the SQL editor:
`update auth.users set email_confirmed_at = now() where id = '<user id>' and email_confirmed_at is null;`

The steps below were written for the Invoice Desk (phase 1); read
"Back Office" and `/back-office/` for "desk" and `/invoice-desk/`.

The desk at `thecementpeople.com/invoice-desk/` talks to the database
directly from the phone, using the **anon (public) key** and the signed-in
staff member's login. The database's own rules decide what each person can
do; the service-role key is never used by the desk and never goes in the
repository or the browser.

Daniel does these once, in this order, before testing on his phone:

1. **Where the sign-in link leads.** Authentication → URL Configuration:
   set **Site URL** to `https://thecementpeople.com/invoice-desk/` and add the
   same address under **Redirect URLs**. The email's link then brings staff
   back to the desk, signed in.
2. **Close public sign-ups.** Authentication → Sign In / Providers → turn off
   "Allow new users to sign up". The desk only signs in people who already
   exist (`shouldCreateUser: false`), and this makes sure of it.
3. **Daniel's login.** Authentication → Users → "Invite user" with Daniel's
   email. Then in the SQL editor, add his staff row as owner:
   `insert into staff (user_id, full_name, role) select id, 'Daniel', 'owner' from auth.users where email = '<his email>';`
4. **Connect the website build.** GitHub → repository → Settings → Secrets and
   variables → Actions → **Variables** (not secrets; these two are public by
   design): `TCP_SUPABASE_URL` = the project address above, and
   `TCP_SUPABASE_ANON_KEY` = the project's anon / publishable key. The next
   site build picks them up. Without them the desk page says "Not connected".

**About the email.** Since 3 June 2026, new free-plan Supabase projects can't
edit their sign-in email unless they use their own email sending (custom
SMTP), so the email `tcp-test` sends has a **link but no 6-digit code**. The
desk therefore signs in through the link. Code sign-in is still built
into the desk but hidden (see `TCP_EMAIL_CODE` below). Before
anyone other than Daniel uses the desk, TCP should send its own email (for
example Brevo or Resend, from an address at thecementpeople.com, which needs
a few DNS records). That unlocks the template, so the code can be added
(`{{ .Token }}`), and lifts Supabase's very low limit on emails from its
built-in sender. Once the template has the code, set the repository variable
`TCP_EMAIL_CODE` to `true`: the desk then shows the code box (it stays hidden
until then, because today's email has no code in it). On Android, a link can open in a different browser from the
one the desk was started in; the code avoids that.

Until the real project exists, the desk points at `tcp-test`, so anything
made on it is test data, numbered from TCP-INV-0001.

## 1. Create the Supabase project

- Plan: **Free**, like tcp-test (Daniel's decision, 30 November 2026): the
  site should pay for itself before TCP pays for Pro. The Free plan makes **no
  backups** and pauses a project after a week without use, so TCP's own backup
  routine (below) is its only protection. Move to Pro (about $25 a month: daily
  backups kept 7 days, 8 GB, no pausing) when any trigger in "When to move to
  Pro" below is met.
- Region: the closest one Supabase offers to Ghana, chosen when creating the
  project.
- Owner account: the TCP Google Workspace account
  (DanielOkraku@thecementpeople.com), so the business, not a personal account,
  owns it.
- Turn on multi-factor sign-in for that Supabase account.

## 2. Keys: what goes where

Supabase gives two kinds of key:

| Key | Safe in website code? | Used for |
| --- | --- | --- |
| `anon` (public) key | Yes | The website reading `public_catalogue`; staff signing in |
| `service_role` key | **Never** | The Edge Function that publishes releases (catalogue pull request 2) |

The `service_role` key skips every permission rule. It lives only in Supabase's
own secret settings for the Edge Function, never in GitHub, never in the
website, never in a chat.

## 3. Apply the database

There are two ways. **Route A is the preferred one**, because it is repeatable
and records in Supabase which migrations have been applied. Route B is the
fallback if the command-line tool can't be used.

Whichever route is used, first run `bash supabase/run-tests.sh` on the exact
commit being deployed and confirm all tests pass.

### Route A: Supabase command-line tool (CLI)

Run from the top folder of the repository, on a computer with the Supabase CLI
installed (`npm install -g supabase`, or `npx supabase ...` each time):

1. `supabase init`, once. This creates `supabase/config.toml`, the CLI's
   project settings file. It deliberately isn't in the repository yet: it is
   created at go-live and committed in the go-live pull request. Keep the
   existing `migrations/` and `seed.sql`, which are already where the CLI
   expects them.
2. `supabase login` (opens the browser), then
   `supabase link --project-ref <project ref>`. The project ref is in the
   project's dashboard address. It asks for the database password set when the
   project was created; that password is never written into any file.
3. `supabase db push --dry-run` lists what would be applied: exactly the one
   migration file. Check it, then run `supabase db push` for real.
4. Load the starting price list once:
   `supabase db push --include-seed` (or paste `seed.sql` into the SQL editor).
5. `supabase migration list` should show the migration as applied both locally
   and remotely.

Later changes follow the same path: a new file in `migrations/`, tested here,
reviewed in a pull request, then `supabase db push`.

### Route B: SQL editor (fallback)

1. In the Supabase dashboard, SQL editor, paste the whole migration file and
   run it once. It runs as one unit: if anything fails, nothing is applied.
2. Paste `seed.sql` and run it once.
3. Because Supabase didn't record this migration, run Route A's
   `supabase migration repair --status applied 20261121120000` before any later
   CLI use, so the CLI doesn't try to apply it a second time.

### Check (both routes)

- `select count(*) from public.public_catalogue` returns 17.
- `select release_no from public.catalogue_releases` returns 1: the starting
  catalogue, which is what the website shows (`public.site_live`).

## 4. Make Daniel the owner

1. In Supabase: Authentication > Users > **Invite user** with Daniel's email.
   Turn **off** public sign-ups (Authentication > Providers > Email > "Allow new
   users to sign up"), so staff only join by invitation.
2. After Daniel accepts, in the SQL editor:
   ```sql
   insert into public.staff (user_id, full_name, role)
   select id, 'Daniel Okraku', 'owner' from auth.users where email = '<Daniel''s email>';
   ```
   This is the only time the staff table is written by hand. Later staff are
   added the same way with role `sales` or `finance`.

## 5. Test with realistic transactions (before any real customer)

As agreed with ChatGPT, the system is exercised with realistic but made-up
sales first: part payments, a correction, a refund, a cancellation, a merge, a
price change. Then those test records are cleared by recreating the project
from step 3 (records can't be deleted, by design), and real use begins.

## 6. Prices to the website

Designed in "TCP Catalogue and Publishing Design (v1.3)". Catalogue pull
request 1 (28 Nov 2026) keeps products, categories, drafts and numbered
releases in the database; a published release waits, queued, and changes
nothing a customer or an invoice sees. Pull request 2 adds the publishing
step: a scheduled Edge Function starts the GitHub build of one named release
with a fine-grained GitHub token (Actions write only, stored as an Edge
Function secret), the build reads exactly that release, and the database
confirms it from the live site's `release.json` before any live price
changes. Its set-up steps will be written here with pull request 2.

### Preview test publishing (7 December 2026)

Before thecementpeople.com, prices publish to the noindex preview site
`kandadeken.github.io` only (migration `20261207190000_preview_publish.sql`).
The design changed from the Edge Function above: the database's scheduled job
`tcp-site-publish` (pg_cron, every 20 seconds since 8 Dec 2026; every 2 minutes before) does the work itself with
pg_net, and sends the release's exact text in the build request, so nothing
new is readable from outside.

1. Daniel creates a fine-grained GitHub token: repository access
   `kandadeken/kandadeken.github.io` only, permission Actions read and write,
   nothing else. He stores it in tcp-test's Vault (SQL editor):
   `select vault.create_secret('<token>', 'tcp_preview_dispatch_token');`
   Claude never sees it. Without it, nothing is sent and the Back Office says
   publishing is not connected.
2. Merge order: this website pull request first (the preview's workflow uses
   `web/scripts/release-to-data.mjs` from main), then the preview repository's
   workflows.
3. In the preview repository: Settings → Pages → Source → "GitHub Actions".
   The workflow deploys with GitHub Pages' own deployment, which fails the
   run if Pages fails (a push made with a workflow's token would not start a
   branch-based Pages build).
4. The job sends a release to the workflow; the workflow checks the
   fingerprint, builds, runs every website test, and deploys. The job then
   reads `https://kandadeken.github.io/release.json` (a fresh address every
   time, so never a cached copy); only when it shows the release's
   fingerprint does the release go live in the database.
5. An unclear answer from GitHub to a start (a 5xx, a timeout, no answer) is
   not a refusal: the release goes "unresolved" and publishing pauses until
   the run or the site is checked. A failed build only fails the release once
   a site read asked after the build finished shows the previous release.
6. If the release isn't confirmed within 30 minutes, it stays "unresolved", is
   flagged on Home and the Website tab, and no other release is sent until it
   is confirmed or the owner presses "Restore the previous release". A restore
   is decided by its own run: nothing is confirmed or failed while it is
   pending; once it has finished, a site read asked after it decides. A
   refused restore, or one that never starts within 30 minutes, can be tried
   again.

Test switches (owner, SQL editor or the function `set_publish_test`):
`select set_publish_test(true);` makes the next build fail at its checks;
`select set_publish_test(false, 40);` stops the database reading the site for
40 minutes, to imitate a lost confirmation (up to 360; 0 ends it).

Faster publishing (8 Dec 2026, migration
`20261208150000_faster_publish_checks.sql`): the job runs every 20 seconds,
and a price-only publish runs the price checks (`test_catalogue.py`,
`test_seo.py`) instead of the whole website suite, whenever the website code
it builds from has already passed the whole suite on GitHub (otherwise it
runs the whole suite). The Back Office says "Queued. You can leave this
page" and shows one of Live, Still checking or Needs attention. Undo the
schedule with `supabase/rollback/20261208150000_faster_publish_checks_remove.sql`.

### Live price publishing to thecementpeople.com (built 8 Dec 2026, OFF)

Plan: "TCP Live Price Publishing - Plan" (8 Dec 2026), agreed with ChatGPT and
Daniel. Migration `20261208170000_live_publish_target.sql`, workflow
`.github/workflows/publish-live.yml`, changes to `astro-publish.yml`. Live
publishing is switched on only once the Back Office runs on the production
database, so the website and new invoices share one set of approved prices.

What keeps it off until then (all three are needed to publish live):
- no database holds `tcp_live_dispatch_token` (tcp-test never will);
- every database's setting row names the preview;
- the repository variable `TCP_LIVE_PUBLISHING` is not `"true"`.

What leaves the database (ChatGPT's review, 10 Dec 2026): the website
repositories are public and GitHub prints a run's inputs in its public log, so
a build request (preview or live) carries only a public copy of the release:
listed categories, listed products in them, and a price only when it is on
show. Its fingerprint is taken of that copy (`tcp_private.public_fingerprint`),
and that is what `release.json` shows and the database confirms. Releases sent
before this change carried the full catalogue; tcp-test's had nothing private
(all 19 products listed, every price on show).

What keeps old prices off the live site once it is on:
- each live deploy records what it deployed on the branch `live-release`
  (the three data files and `release.json`; only public things);
- "Astro publishing" builds code changes on main with those files, and before
  deploying waits for earlier price publishes, then stops if
  `thecementpeople.com/release.json` shows a different release than its build
  (`web/scripts/turnstile.mjs`, `web/scripts/live-guard.mjs`; tests in
  `tests/test_live_publish_scripts.py`, including a code merge that arrives
  while a price publish is waiting);
- `publish-live.yml` has no concurrency group (GitHub keeps only one waiting
  run per group and would drop a waiting publish or restore); it waits its
  turn with the same script, and stops if main changed since its build.
- Waiting (`web/scripts/wait-turn.sh`) never takes a failed or unreadable
  answer from GitHub as "nothing is running": it asks again, then stops the
  deploy after 40 minutes.
- Recording (`web/scripts/record-live.sh`) fetches `live-release` as it is
  just before recording (an earlier publish may have recorded while this one
  waited), and retries if the push is refused. Tested with two publishes in a
  row from copies made before either recorded.

Switch-on, each a separate approval:
1. The production Supabase project exists, the Back Office runs on it, and
   its catalogue release 1 matches the live site price by price.
2. Daniel creates a fine-grained GitHub token: repository
   `kandadeken/the-cement-people-website` only, Actions read and write.
   Stored in production's Vault only:
   `select vault.create_secret('<token>', 'tcp_live_dispatch_token');`
3. Daniel picks a publisher name (8-64 lowercase letters, digits, dashes) and
   sets it in the repository variable `TCP_LIVE_PUBLISHER`, then sets
   `TCP_LIVE_PUBLISHING` to `true`.
4. In production's SQL editor:
   `update tcp_private.site_publish_settings set target = 'live', repo = 'kandadeken/the-cement-people-website', workflow = 'publish-live.yml', site_url = 'https://thecementpeople.com', publisher = '<the same name>' where id = 1;`
5. Proof: the owner presses "Publish the current release again" (Website
   tab). It is live only when `thecementpeople.com/release.json` shows it,
   and every price stays the same.

Switching it off again: set `TCP_LIVE_PUBLISHING` to anything but `true`
(builds refuse at once), or delete the token. Removing the database part,
while the setting names the preview:
`supabase/rollback/20261208170000_live_publish_target_remove.sql`.

Removing it, before any release has been sent: run
`supabase/rollback/20261207190000_preview_publish_remove.sql` (test 46 checks
it, and it refuses once a release has been sent).

Removing pull request 1, should it ever be needed before any release has
gone live: run `supabase/rollback/20261128120000_catalogue_pr1_remove.sql`
in the SQL editor (test 30 checks it puts everything back).

## 7. Overdue reminders

A second scheduled Edge Function, once a day, reads `overdue_invoices` and
emails Daniel the list (free; uses the TCP Workspace email). Customer reminders
by WhatsApp are a later decision, as they cost money.

## Backups and recovery

The full design is "TCP Backup Routine (v1.4)". In short:

| What | How |
| --- | --- |
| Copies | Twice a day (13:00 and 02:00 Accra time), by a GitHub Actions job in the **private** repository `tcp-backups`, using the scripts in `supabase/backup/` (see its README). Each copy is taken from one frozen moment, compressed, encrypted to two keys only Daniel holds, and kept for 90 days |
| Checks | Every copy is restored into a throwaway local Supabase and checked: every figure, staff logins with their roles, and a real sign-in with an emailed code |
| Records | The job records "created" and "verified" in the Back Office itself (Website tab, Backups). Nobody can type those by hand |
| Off-site | Once a week Daniel saves the latest verified copy to the TCP Google Drive, in its own dated folder, and records it in the Back Office |
| Restore drill | Every three months, into a temporary Supabase project, from a Google Drive copy decrypted with the **paper** key, ending with a real sign-in, an invoice and a payment. Recorded in the Back Office |
| Warnings | Home warns when a copy or check fails or is more than a day old, the off-site copy is over 8 days old, the drill over 95 days, the database over 350 MB, stored copies over 350 MB, or copies used over 2 GB of bandwidth in 30 days |
| Point-in-time recovery | Needs Pro plus about $100 a month: not now |
| The design itself | Always rebuildable from this repository: the migrations recreate every table, rule and permission; `supabase/roles.sql` recreates TCP's own database role |

**Setting it up (each step only with Daniel's approval):**

1. The migration `20261130120000_backups_pr1.sql` creates the `tcp_backup`
   role **without a password** (merging deploys it to tcp-test).
2. Daniel sets its password in the SQL editor:
   `alter role tcp_backup password '<a long random password>';`
   and keeps it only in the password manager and in the private repository's
   secret `TCP_TEST_BACKUP_DB_URL` (the **session pooler** address from
   Connect, port 5432, with the user written `tcp_backup.<project-ref>`).
3. Daniel makes the two age keys (`age-keygen`), prints the paper key twice
   and keeps the copies in two places, and puts the two **public** halves in
   the repository variable `AGE_RECIPIENTS`.
4. Copy `supabase/backup/tcp-backups-workflow.example.yml` to
   `tcp-backups/.github/workflows/backup.yml`, run it once by hand, and check
   the Back Office shows "created" and "verified".
5. Run it against tcp-test for a week; then the first restore drill, before
   production holds real records.

**If the backup password leaks:** someone could read the data but not change
it. Change it (step 2 again) and update the secret.

**If the everyday computer is lost:** the paper key opens every copy. Make a
new everyday key and replace its public half in `AGE_RECIPIENTS`.

### When to move to Pro

Reconsider Pro when any of these is true: the database passes 350 MB; Supabase's
usage page shows over 3 GB of bandwidth in a month; the site's monthly income
comfortably covers $25; losing half a day of orders would cost TCP more than
$25 a month. Moving is a plan change in the dashboard; the routine keeps running.

## Rollback

Until real records exist, rollback is simply deleting the Supabase project.
After that, changes to the database are made only by new migration files,
tested here first, never by editing live tables by hand.
