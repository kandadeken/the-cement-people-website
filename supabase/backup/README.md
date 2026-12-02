# TCP backups: the scripts

These scripts carry out "TCP Backup Routine (v1.4)". They only ever **read**
tcp-test (or, later, production) as the `tcp_backup` role, which can read
everything and write nothing except its own backup records. Restores only
ever go into a **throwaway local** Supabase.

| File | What it does |
| --- | --- |
| `make-copy.sh` | Makes one copy from one frozen moment: `schema.sql`, `data.sql`, `logins.sql` (staff logins: no passwords, tokens or phone numbers; never a super admin), `manifest.json` (check figures, sizes, fingerprints). Refuses to run as anyone but `tcp_backup`, if a role outside `supabase/roles.sql` exists, or if a migration finishes while it runs |
| `check-copy.sh` | Restores a copy into an empty database and checks it against its manifest |
| `signin-test.sh` | On the restored copy: each active staff member signs in with an emailed code (local test mailbox) and gets their own role; strangers are refused |
| `run-scheduled.sh` | One scheduled run: `make` (copy, encrypt, restore, check, sign in) then `record` (writes "created" and "verified" in the Back Office) |
| `lib-local-supabase.sh` | Starts and stops a throwaway local Supabase |
| `acceptance.sh` | The whole routine on two local Supabase projects; run by the "Backup acceptance" GitHub workflow on every pull request that touches `supabase/` |
| `tcp-backups-workflow.example.yml` | The scheduled job, for the private `tcp-backups` repository (copied there only when Daniel approves) |
| `recent-copy.sh` | For a run started by Supabase's scheduler: `skip` if an encrypted copy was stored since a given time, else `go` |

**Two triggers.** GitHub's own timer (13:17 and 02:17) never started the job
on 1-2 December, so Supabase's scheduler also starts it, at 13:45 and 02:45,
through GitHub's "Run workflow" API (migration `20261202170000`, function
`tcp_private.start_backup_run`). It needs a GitHub fine-grained token that can
only work with Actions in `tcp-backups` (at most a year's expiry), stored by
Daniel in tcp-test's Vault as `tcp_backup_dispatch_token`.

Each start is followed in `tcp_private.backup_start_log` (append-only, kept
apart from `backup_events`): **asked** (`sent` = queued only, `no_token`,
`no_net`), then **github_answer** (`accepted` = HTTP 204, `rejected`,
`no_answer`), then **run_seen** (`run_started`, `no_run`, `no_answer`). A
checker reads GitHub's answers 5 to 35 minutes after each start. Each start
passes its own reference (`start_ref`, "tcp-test-<log id>") to the job, which
puts it in the run's name, so only that start's own run counts as
`run_started`. Home warns as soon as the newest start went wrong; after
`run_started`, the job's own "created" and "verified" records say whether the
copy was made and checked, and if no checked copy is recorded within an hour
(and none in the 3 hours before the start), Home warns too. So a run that
GitHub cancelled while it waited in its queue (a newer start replaces a
waiting one), that failed, or that never finished cannot disappear silently.

A run from Supabase skips itself only if an encrypted copy was **stored** in
the last 3 hours (`recent-copy.sh`, reading every page of the list), so a
failed or skipped run never counts and a failed backup is always retried.

## How it is tested

- **Database tests 32 to 34** (`bash supabase/run-tests.sh`): the role's
  rights, signed in as the real role (reads everything, writes nothing, runs
  only its three functions), every rule of `record_backup_run`, the Home
  warnings, the frozen moment, `roles.sql` staying in step, and the scripts
  end to end, including damaged copies, a copy made while someone writes, a
  migration during a copy and an unknown role.
- **Backup acceptance workflow**: the same scripts on real local Supabase,
  with real sign-in and encryption.

## Restoring for real (the drill, or a disaster)

1. Create a new Supabase project (for the drill: pause tcp-test first; the
   Free plan allows two active projects; see the checklist in the routine).
2. Take the copy from Google Drive and decrypt it with a key:
   `age -d -i paper.key data.sql.gz.age | gunzip > data.sql` (and the other
   two files). Check the fingerprints: `sha256sum *.sql` against `manifest.json`.
3. Restore, with the new project's **session pooler** address as postgres:
   ```
   COPY_DIR=<folder> TARGET_DB_URL=<address> bash supabase/backup/check-copy.sh
   ```
   It restores and checks in one go, and stops if the project isn't empty.
4. Record the migration history so future migrations apply:
   `supabase migration repair --status applied <each version>` (the versions
   are the file names in `supabase/migrations`, up to the manifest's
   `latest_migration`).
5. Re-enter the settings from DEPLOYMENT.md (site address, allowed sign-in
   links, email sending, secrets), and turn off public sign-ups.
6. Each staff member signs in with a new email code. Issue a test invoice and
   record a payment.
