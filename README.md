# denso-backup-runner

This folder is the contents of the **public** GitHub repo `KIMGITO/denso-backup-runner` (public so Actions
minutes are free). It lives in the main repo until you copy it out (see `docs/TO_FINISH.md`).

It makes the database backups for both databases: every run has a `target` (`live` or `test`). Make two
GitHub Environments in this repo, `live` and `test`, each with its own `SUPABASE_DB_URL`, `SUPABASE_URL`,
`SUPABASE_ANON_KEY`, `APP_STATUS_KEY`, R2 keys, Supabase S3 keys and the variable `BACKUP_BUCKET`
(`denso-db-backups` / `denso-db-backups-test`). Telegram, `CLOUDFLARE_ACCOUNT_ID`, `AGE_RECIPIENTS` and
`DRILL_KEY` can be repository secrets shared by both.

It makes the database backups. It can lock a backup with age public keys but can never open one, and it holds
no private key except `DRILL_KEY`, which only opens backups to check them. Everything is described in
`docs/BACKUP_AND_RESTORE_RUNBOOK.md` in the main repo.

| File | What |
|---|---|
| `.github/workflows/backup.yml` | One workflow, four jobs: `backup`, `files`, `restore-test`, `cleanup`. Started by the Cloudflare Worker `denso-backup-trigger` (`workers/backup-trigger/` in the main repo). One run at a time. |
| `scripts/backup.sh` | Dump, check, compress (zstd), lock (age), upload to R2, read back and compare, record in the app, clean up, tell Telegram |
| `scripts/cleanup.sh` | Delete old backups by the rules in runbook section 3 |
| `scripts/files-copy.sh` | Daily copy of uploaded files from Supabase Storage to R2 (rclone, old versions kept 30 days) |
| `scripts/restore-test.sh` | Weekly: open the newest daily backup, load it, compare every table's rows |
| `sql/backup_reader.sql` | The read-only database login the runner uses |

Never put a secret, a backup or a log containing data in this repo: it is public.
