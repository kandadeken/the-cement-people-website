# TCP sales records database (Supabase)

This folder holds The Cement People's sales-records database: customers,
products, invoices, payments and receipts, with an audit log. It follows
**TCP Admin System - Data Model Spec (v3)**, together with ChatGPT's final
review of v3.

> **Status: built and tested, not live.** No Supabase project has been
> created and no real records exist. Everything here has been run against a
> throwaway Postgres database (`run-tests.sh`). Going live is a separate step
> that needs its own approval (see `DEPLOYMENT.md`).

## What's in here

```
supabase/
├─ migrations/
│  ├─ 20261121120000_phase1_commercial_records.sql   the whole database, commented
│  ├─ 20261121180000_desk_phase1.sql                 additions for the Invoice Desk
│  └─ 20261122210000_back_office_home.sql            the Back Office Home figures (one view)
├─ seed.sql            the 17 products on the website today (starting price list)
├─ run-tests.sh        runs every test on a throwaway database
├─ tests/
│  ├─ 01 … 09 *.sql    tests, one subject each (see the table below)
│  ├─ 10_concurrency.sh  things happening at the same moment
│  └─ support/         a Supabase stand-in and test helpers (tests only)
├─ README.md           this file
└─ DEPLOYMENT.md       how it goes live, backups and recovery
```

## The tables

| Table | What it holds |
| --- | --- |
| `customers` | Everyone TCP sells to. Code (TCP-C-0001), phone in +233 form, name. Phone or name required; phone numbers may be shared |
| `customer_code_aliases` | Old codes kept after two records of the same person are merged |
| `products` | The price list as it is live: what invoices use. `listed` = on the website, `price_visible` = price shown, plus availability, display order, photo and size tag. Changes only when a release is confirmed live (catalogue pull request 2); until then, never |
| `categories` | Price list categories: order, the note under each tab, the tab photo, listed |
| `invoices` | Drafts (no number) and issued invoices (TCP-INV-0001). Billed-to customer and deliver-to site kept separate |
| `invoice_lines` | Product, delivery and discount lines. Name, unit and price copied at the time; quantities may have decimals |
| `payments` | Receipts (TCP-RCT-0001): payments, corrections and refunds. Never edited or deleted |
| `audit_log` | Every change, who made it, and the values before and after. Cannot be edited or deleted |
| `staff` | Staff logins and their role (owner, sales, finance) |
| `product_drafts`, `category_drafts` | Changes waiting to be published, one row per field, each with the edit that set it |
| `catalogue_draft_edits` | Every draft edit for good: from what, to what, why, who, when (the view `price_draft_edits` shows the price edits). Never edited or deleted |
| `price_changes` | Price changes that went live, one per product per release (filled from catalogue pull request 2). Never edited or deleted |
| `catalogue_releases` | Every catalogue release exactly as published, with its sha256 fingerprint and the draft edits it includes. Never changed or deleted. Release 1 is the starting catalogue |
| `site_publish_requests` | One request per release: queued, superseded, building, unresolved (published but not yet confirmed), live or failed. Since the preview test (7 Dec 2026) each also keeps its build reference, the GitHub run, what the site served and when, and whether it was flagged or restored. The first design's request is kept as "retired" |
| `tcp_private.site_publish_settings` | Preview test (7 Dec 2026): one row saying where releases publish. Its checks allow only the preview site (`kandadeken.github.io`), never thecementpeople.com; also the 30-minute confirmation limit and the two test switches |
| `site_live` | The release the website shows |
| `site_notice`, `site_notice_changes` | The emergency notice and every change to it |
| `backup_events` | Backups made, verified and restore-tested, with their evidence. Never edited or deleted |
| `money_accounts` | R1: places money sits (depot cash box, MTN MoMo wallet, old bank account, later the new business account): kind, last 4 digits only, status (not yet active, active, closed), opening date and balance. One active account per kind for now. Changed only by the owner's account functions; never deleted |
| `payment_accounts` | R1: the account each payment, correction and refund went into, written by the database in the same step as the receipt. Never changed |
| `expense_categories` | R1: the allowed expense types (the 8 agreed on 1 Dec 2026; "Other" needs a note). The owner can add more; none is changed or removed |
| `money_movements` | R1: money in or out that is not a customer receipt: expenses, transfers between accounts (two legs, never income), owner money in or out, and reversals. Never edited or deleted |

Totals, balances and statuses are never stored. They are calculated by the
`invoice_summary` view every time, so they can't go out of step with the
payments. Statuses are draft, unpaid, part paid, paid, overdue and cancelled.

## How a sale works

1. `create_customer` (or find an existing one with `customers_with_phone` /
   `find_customer_by_code`). Details are corrected with `update_customer`;
   the code never changes.
2. `create_draft_invoice`, then `add_invoice_line` for each product, the agreed
   delivery charge and any discount. Drafts can be changed freely.
3. `issue_invoice`: the invoice gets its permanent number and is locked.
   Invoices of GH₵0 or less are refused.
4. `record_payment` for each payment (part payments allowed, overpayments
   refused).
5. Mistakes are fixed without rewriting history:
   - wrong payment recorded: `correct_payment` (undoes it in full), then record
     the right one
   - money given back: `refund_payment` (partial allowed, never more than paid)
   - wrong invoice: `cancel_invoice` with a reason (only once no money is held
     against it), then issue a replacement

Since R1 every receipt belongs to a money account, and `account_position(day)`
gives each account's book balance: its opening balance plus the plain sum of
every signed row counted for it up to that day. An opening balance is a count
taken the morning of the opening date, so receipts dated earlier (and
corrections of them) stay linked but do not count; a refund always counts.
A receipt goes to the account of its kind that was in use on its date, so
one entered late after a wallet was replaced lands in the old wallet.
On a changeover day the whole day goes to the new account, so the procedure
is: close the old account and activate the new one before that day's first
receipt.
Expenses, transfers and owner money are recorded with `record_expense`,
`record_transfer` and `record_owner_money`, and undone with `reverse_movement`.

## Who can do what

| Action | Owner | Sales | Finance | Logged in, not staff | Public |
| --- | :-: | :-: | :-: | :-: | :-: |
| Read customers, invoices, payments | ✓ | ✓ | ✓ | – | – |
| Add and edit customers, prepare and issue invoices | ✓ | ✓ | – | – | – |
| Record payments | ✓ | ✓ | ✓ | – | – |
| Corrections and refunds | ✓ | – | ✓ | – | – |
| Cancel invoices, merge customers, change prices | ✓ | – | – | – | – |
| Read the audit log and staff list | ✓ | – | – | – | – |
| Issue a credit note | ✓ | – | ✓ | – | – |
| Cancel a credit note | ✓ | – | – | – | – |
| Add notes to an invoice; read and search notes | ✓ | ✓ | ✓ | – | – |
| Catalogue: draft changes, publish and bring back releases, price history | ✓ | – | – | – | – |
| Site notice; switching credit notes on or off | ✓ | – | – | – | – |
| Record a backup event from the screen; read backup status on Home | ✓ | – | – | – | – |
| See money accounts and book balances (Money tab) | ✓ | – | ✓ | – | – |
| Record an expense or a transfer between accounts; reverse one | ✓ | – | ✓ | – | – |
| Record or reverse owner money in or out | ✓ | – | – | – | – |
| Add, activate or close a money account; set its opening balance; add an expense category | ✓ | – | – | – | – |
| Add staff, change a role, switch staff off | owner only, outside the app (see below) | – | – | – | – |
| Read the public price list (`public_catalogue`) and the site notice | ✓ | ✓ | ✓ | ✓ | ✓ |

The money rows (R1) were approved by Daniel on 7 Dec 2026: owner money and
its reversal are the owner's alone, so finance can never undo a movement it
could not have made.

The credit-note rows were approved by Daniel on 6 Dec 2026 (Checkpoint 8):
sales can flag a billing mistake for the owner or finance to handle, and only
the owner reverses an issued credit note.

These rules sit inside the database (row-level security and checks at the top
of each function), so they hold whatever app or screen is used. For now Daniel
is the only staff member, as owner.

Two safeguards sit on the tables themselves, so they hold even for a change
made straight in the database (Checkpoint 8):

- An invoice that still holds money, or has an active credit note, cannot be
  cancelled. Refund or correct the money, or cancel the credit note, first.
- Anything a new migration creates (table, sequence, function) gives nothing
  to the public or to signed-in users until the migration grants it. Every new
  table must switch on row-level security and grant exactly what it needs;
  database test 42 fails otherwise.

### Changing staff (written procedure)

There is no screen for staff yet, so staff changes are made by the owner in
the Supabase SQL editor. The audit log records the change itself but cannot
say who made it or why, so each change follows these steps:

1. Write a line in the "Staff changes" log first (kept by Daniel, not in this
   public repository): the date, who is making the change, whose access
   changes, what changes (added, new role, switched off) and why.
2. Make the change in the SQL editor: add a row to `public.staff`, change its
   `role`, or set `active = false`. Staff are never deleted, only switched off.
3. Check it: the person signs in (or is refused) as expected, and the audit
   log shows the change.

## The tests

Run them from the top folder of the repository:

```bash
bash supabase/run-tests.sh
```

They also run automatically on GitHub for every pull request that changes this
folder (`.github/workflows/database-tests.yml`).

| File | What it proves |
| --- | --- |
| `01_customers_and_numbering` | Phone numbers in any Ghana format match; phone or name required; shared phones allowed; codes have no gaps, even after a refused attempt; customers can't be deleted |
| `02_invoices_and_frozen_prices` | Drafts have no number; product name, unit and price copied onto the line; 2.5 tons works; totals right; empty drafts can't be issued; repricing a product leaves issued invoices untouched; issued invoices and their lines can't be edited or deleted, even with full database rights |
| `03_payments_corrections_refunds` | Part payments; overpayments and zero or negative payments refused; corrections undo the whole payment, once only, with a reason and their own receipt number; several partial refunds allowed but never more than paid; no correcting after a refund; receipts can't be edited or deleted; receipt numbers gapless |
| `04_cancellation` | Can't cancel while money is held; a reason is needed; cancelling never creates a refund; cancelled invoices keep their number and are final; replacement gets the next number |
| `05_permissions` | The public sees only the listed catalogue (hidden prices blank); a logged-in stranger and a switched-off staff member see and do nothing; no direct writes to tables; sales and finance limited to their actions |
| `06_audit_log` | Price changes, issuing, payments and corrections logged with who and before/after values; the log can't be edited, deleted or emptied, even with full database rights; a refused action leaves no trace |
| `07_merge_customers` | Invoices move to the kept record unchanged; old codes kept as aliases and still work, through chains of merges; merged records can't be reused; owner only |
| `09_status_and_precision` | Unpaid, part paid, overdue and paid worked out correctly; overdue list; exact money on large and awkward amounts (1,234.567 tons); prices and payments rounded to the pesewa |
| `11_customer_updates_and_zero_invoices` | Customer details corrected with before/after in the audit log; codes never change; merged records locked; finance and strangers can't edit; zero or negative invoices refused without using up a number |
| `13_issue_versus_line_race` | Issuing an invoice while a line is being removed or added at the same moment (timing made certain, both orders): no line slips in or out mid-issue |
| `14_desk_phase1_additions` | Issued invoices keep the "billed to" name and phone as they were at issue, even after the customer is renamed; who issued is recorded; a draft saves in one step and a repeated save with the same request id makes no second draft; a repeated payment, refund or correction with the same request id is recorded once, and a different request reusing an id is refused; each receipt keeps the balance after it; the invoice and receipt documents and the invoice list; only staff can read them |
| `15_request_id_races` | Two identical payment, refund, new-draft or new-customer requests arriving at the same moment are recorded once, and both get the answer (the second waits for the first instead of failing) |
| `16_customer_requests_and_access` | A retried new customer (even one with no phone) is added once, and a reused id for a different customer is refused, with codes still gapless; `my_staff()` answers for active staff and refuses anyone else; once access is removed, plain reads come back empty while every action and document refuses (why the desk checks `my_staff()` when a read is empty) |
| `17_back_office_home` | The Home figures (owed, unpaid, part paid, overdue, open drafts) for invoices in every status, read as signed-in sales, owner and finance; every count equals what the Invoices list shows under that filter and "owed" equals the list's balances; zeros for someone who is not staff or was removed; the public cannot read it |
| `28_catalogue` | Catalogue pull request 1: release 1 is the starting catalogue with a fingerprint that recomputes; live values can't be written even with full rights; drafts checked (a price needs a reason, sensible amounts, known fields); every edit kept, three edits then publish; replays and reused ids; bulk changes all or nothing, to the pesewa; categories; sales and finance look only; strangers and the public refused (the public runs only the notice); a release waits, changes nothing live, and records the drafts it includes by edit id; invoices keep the live price; a waiting release is replaced by a newer one, one in flight is never touched; releases and requests can't be bent; bring back; history; the notice (ended notices show nothing); backup warnings for each state; no function can start or confirm a release |
| `29_catalogue_races` | Two Publish presses at once; an edit made during Publish waits and lands in the next release; two edits to one price; a bulk change and a single edit together; one request sent twice |
| `30_catalogue_existing_unchanged` | Every invoice, receipt, credit note, balance, Home figure and row is the same after the catalogue migration and after drafts and a release; the prepared removal puts everything back, definitions and permissions included; the removal refuses once a release has gone live |
| `31_tcp_test_catch_up` | The one-off tcp-test catch-up script (`one-off/20261130_tcp_test_catch_up.sql`): on a database like tcp-test today it brings the price list to exactly the website's (19 products), leaves issued invoices alone, refuses a second run and refuses anywhere else; after it, the catalogue migration's release 1 equals the website, 20 mm rods first |
| `32_backups` | The `tcp_backup` role, signed in as itself: exactly its attributes and one membership, no password; sees every row (row-level security included) while `pg_read_all_data` alone does not; every write and create refused even in a read-write transaction; runs only `record_backup_run`, `backup_figures` and `release_fingerprint`; every rule of `record_backup_run`; Home's backup and Free-plan warnings; the frozen moment and the locks a migration must wait for |
| `33_roles_file` | `supabase/roles.sql` is identical to the migration's roles block, can run twice, and covers every role the migrations create |
| `34_backup_scripts` | `backup/make-copy.sh` and `backup/check-copy.sh` end to end: a copy restores and passes every check with no secrets or phone numbers copied; a super-admin login stops it; a write during the copy is in neither the copy nor its figures; password hashes are never copied (only counted); an ended snapshot, a migration during the copy, an unknown role or an administrator account all stop it; damaged copies (missing, empty or changed files; a login removed or changed; an identity unlinked; a staff role altered) never pass |
| `35_backups_removal` | The prepared removal of the backups migration puts the structure, functions and rights back exactly |
| `36_service_role_hardening` | Supabase's `service_role` has no right at all on any TCP table, view or sequence, and none on tables a future migration creates; signed in as it, emptying, reading or deleting invoices, payments, lines, customers or staff is refused; every TCP table has a guard against emptying that stops even the owner (a restore's replica mode still passes); nobody else's rights moved; the prepared removal works |
| `42_c8_cancel_guard_and_defaults` | Checkpoint 8: an invoice holding money or with an active credit note can't be cancelled even by a change made straight in the database, and can be once refunded or the credit note cancelled; drafts can still be discarded; a new table, sequence or function in either TCP schema gives nothing to the public or signed-in users; every table in public has row security, tcp_private gives them nothing, no TCP table or view can be written by them, every view except the public price list runs as the person asking, and the public runs only the site notice; the prepared removal and re-applying |
| `43_r1_money_accounts` | R1: the starting accounts and the 8 categories; the design's worked day exactly (cash box 1,200, MTN wallet 5,000, receipts 5,500 as entered and 5,000 after corrections, the transfer in neither); a correction of 500 lowers the balance by exactly 500; the opening-balance cutover case by case; closed and not-yet-active accounts take nothing, one active account per kind, an old bank receipt can still be corrected; transfers, expenses (Other needs a note), owner money, backdating within the account's dates, below zero allowed and flagged; movements never edited, reversals once, with a reason, a transfer whole; repeated requests; every permission refusal; nothing reachable directly; a wallet replaced: a receipt entered late goes to (and counts in) the wallet in use on the day it was paid, one from before any opening goes to the wallet opened next, a refund comes from today's wallet |
| `44_r1_existing_removal_races` | R1: applying it changes no invoice, receipt, Home figure or backup check figure, links every past receipt to the account of its method and opens each account on its earliest receipt with GH₵0; the prepared removal changes nothing either and puts R0's rules back, and refuses (changing nothing) while a reference is live on two accounts of one kind or any money movement exists; at the same moment, two transfers from one account both land, a repeated expense or transfer request is recorded once, two reversals of one entry: one wins, one MoMo reference on two invoices: one wins |
| `45_preview_publish` | Preview test: the settings can only name the preview; without the token nothing is sent; a release goes building, then live only once the site serves its exact fingerprint (prices, price changes, drafts and the live record change in that one step); a failed build fails only once a site read asked after the build finished shows the old release; a clearly refused start fails, an unclear one (5xx, timeout, no answer) pauses instead; a successful run whose site check is lost goes unresolved, is flagged after 30 minutes, pauses every further publish, and is confirmed later when the site shows it; a restore decides nothing while pending, ignores reads asked before its run finished, and fails the request only when a later read shows the old release; refused or never-started restores can be retried, a failed one with the site showing the new release confirms it; the test switches; every permission refusal |
| `46_preview_publish_removal` | The prepared removal of the preview test puts everything back exactly, and refuses once any release has been sent to the preview |
| `47_live_publish_target` | Live publishing target (built, off): the setting names exactly the preview or the live site (with a publisher name); each target reads only its own key; only a live request carries the publisher name; live requests are labelled `tcp-live-publish-<id>`; "Publish the current release" (owner) makes a release with exactly the live catalogue, leaves drafts waiting, and changes no price when confirmed; only the public copy is ever sent (no unlisted product or category, no hidden price) and its fingerprint confirms; replays and refusals |
| `48_live_publish_target_removal` | The prepared removal of the live target puts the preview-only setting back exactly, and refuses while the setting names the live site |
| `10_concurrency` | 20 invoices issued at the same moment get 0001 to 0020 with no gaps or repeats; two payments, two refunds or two corrections racing each other can never overpay or double up |

The race tests were themselves checked: with the payment lock removed,
`10_concurrency` fails (both racing payments go through); with the invoice
lock in the line guard removed, `13_issue_versus_line_race` fails (a line is
removed from an invoice mid-issue). So a pass means the locks work.

## Limits worth knowing

- **Refused attempts are not in the audit log.** When Postgres refuses an
  action it undoes that whole step, including any log entry. Supabase's own
  API logs record failed requests; the audit log records everything that
  actually changed.
- **thecementpeople.com doesn't read from here yet.** Since the preview test
  (7 Dec 2026) a published release goes to the noindex preview site
  `kandadeken.github.io` only: every 20 seconds a scheduled job sends the
  release itself to the preview's GitHub build, and confirms it from the
  preview's `release.json` before any live price changes. Publishing to
  thecementpeople.com is a separate, later step.
- **The TCP Back Office** (`/back-office/`, 22 Nov 2026) is built on these
  functions: Home figures, every draft and invoice with search and filters,
  the invoice form (the phase 1 Invoice Desk) and the read-only invoice view
  with its PDF. Payments and receipts on screen are phase 2. Setup steps are
  in `DEPLOYMENT.md`.
- **The Back Office's screen tests use a stand-in for Supabase's API**
  (`tests/test_back_office.py`); the database rules themselves are tested
  here on real Postgres, and end to end on `tcp-test` from a phone.
