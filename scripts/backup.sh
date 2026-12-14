#!/usr/bin/env bash
# One database backup: dump, check, compress, lock, upload, read back, record, clean up, tell Telegram.
# Steps match docs/BACKUP_AND_RESTORE_RUNBOOK.md section 2 of the main repo.
#
# Needs: SUPABASE_DB_URL (session pooler, login backup_reader), AGE_RECIPIENTS (public keys, one per line),
# R2_ACCESS_KEY_ID, R2_SECRET_ACCESS_KEY, CLOUDFLARE_ACCOUNT_ID, and optionally the Telegram and app settings.
# Tools: pg_dump 17, zstd, age, aws, jq.

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$DIR/lib.sh"
trap 'fail_handler "Backup" backup' ERR

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
STAMP="$(date -u +%Y-%m-%d-%H%MZ)"
NAME="isms-db-backup-$STAMP"
TAKEN_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
DAILY=false
[ "$(date -u +%H)" = 00 ] && DAILY=true
[ "${FORCE_DAILY:-false}" = true ] && DAILY=true

: "${SUPABASE_DB_URL:?}" "${AGE_RECIPIENTS:?}" "${R2_ACCESS_KEY_ID:?}" "${R2_SECRET_ACCESS_KEY:?}" "${CLOUDFLARE_ACCOUNT_ID:?}"

# --- Dump: one snapshot. pg_dump runs the schema and the data in a single transaction. ---------------
step "dump"
PG_EXCLUDE=(--exclude-schema='pg_*' --exclude-schema=information_schema
            --exclude-schema=_realtime --exclude-schema=supabase_functions
            --exclude-schema=extensions --exclude-schema=graphql --exclude-schema=graphql_public
            --exclude-schema=pgsodium --exclude-schema=pgsodium_masks
            --exclude-schema=net --exclude-schema=pgbouncer --exclude-schema=realtime)
# Roles and their settings (no password hashes: the backup_reader login cannot read them, and
# restore-project sets fresh ones).
pg_dumpall --dbname="$SUPABASE_DB_URL" --roles-only --no-role-passwords > "$WORK/roles.sql" 2>"$WORK/roles.err" \
  || { cat "$WORK/roles.err" >&2; : > "$WORK/roles.sql"; say "roles dump not allowed for this login; continuing without roles.sql"; }
# Everything else: schema, data, grants, policies, triggers, in one go. COPY format so rows can be counted.
# Left out to stay inside Supabase Free's 5 GB a month of outbound data (the two were 11 of 15 MB on
# 2026-12-14): the scheduler's own run log always, and the SQL text of old migrations except in the
# daily copy. The migration versions and names are always kept (added below); the text is also in git.
PG_SKIP=(--exclude-table-data=cron.job_run_details)
[ "$DAILY" = true ] || PG_SKIP+=(--exclude-table-data=supabase_migrations.schema_migrations)
pg_dump --dbname="$SUPABASE_DB_URL" --no-owner --quote-all-identifiers "${PG_EXCLUDE[@]}" "${PG_SKIP[@]}" \
  --file="$WORK/database.sql"
# Scheduled jobs live in cron.job (the cron schema is owned by the extension, so dump its rows by hand).
psql "$SUPABASE_DB_URL" -v ON_ERROR_STOP=1 -X -q -At -c \
  "select coalesce(jsonb_agg(to_jsonb(j)), '[]') from cron.job j" > "$WORK/cron-jobs.json" 2>/dev/null \
  || echo '[]' > "$WORK/cron-jobs.json"

# --- Check -------------------------------------------------------------------------------------
step "check"
CHECK_FAIL=""
grep -q 'PostgreSQL database dump complete' <(tail -c 4000 "$WORK/database.sql") \
  || CHECK_FAIL="database.sql does not end with pg_dump's 'dump complete' line (cut short)"
for t in businesses transactions products customers employees; do
  grep -q "^COPY \"public\".\"$t\" " "$WORK/database.sql" || CHECK_FAIL="${CHECK_FAIL:+$CHECK_FAIL; }table public.$t is missing"
done
RAW_SIZE="$(stat -c %s "$WORK/database.sql")"
# Size without the migration text, so an hourly and a daily copy can be compared with each other.
DATA_SIZE="$(LC_ALL=C awk '
  /^COPY "supabase_migrations"\."schema_migrations" / { skip = 1 }
  !skip { n += length($0) + 1 }
  skip && /^\\\.$/ { skip = 0 }
  END { printf "%d", n }' "$WORK/database.sql")"
LAST_SIZE=0
LG="$(last_good || true)"
if [ -n "$LG" ]; then
  LAST_SIZE="$(r2 s3 cp --only-show-errors "s3://$BUCKET/db/hourly/$(cut -f1 <<<"$LG").json" - | jq -r '.data_size // 0')"
fi
if [ "$LAST_SIZE" -gt 100000 ] && [ "$DATA_SIZE" -lt $(( LAST_SIZE / 2 )) ]; then
  CHECK_FAIL="${CHECK_FAIL:+$CHECK_FAIL; }dump is $DATA_SIZE bytes, under half of the last one ($LAST_SIZE)"
fi
if [ -n "$CHECK_FAIL" ]; then
  LAST_TEXT="none"
  [ -n "$LG" ] && LAST_TEXT="$(cut -f2 <<<"$LG" | sed 's/T/ /; s/:..Z$/ UTC/')"
  tell ring "Backup check FAILED: $CHECK_FAIL. This copy was not kept. Last good backup: $LAST_TEXT. Run: $RUN_URL"
  record "$(jq -nc --arg r "$CHECK_FAIL" --arg url "$RUN_URL" '{kind:"backup", status:"check_failed", step:"check", message:$r, run_url:$url}')"
  trap - ERR
  exit 1
fi

if [ "$DAILY" != true ]; then
  {
    echo 'COPY "supabase_migrations"."schema_migrations" ("version", "name") FROM stdin;'
    psql "$SUPABASE_DB_URL" -v ON_ERROR_STOP=1 -X -q -c \
      'copy (select version, name from supabase_migrations.schema_migrations order by version) to stdout'
    echo '\.'
  } >> "$WORK/database.sql"
fi

# Row counts per table, read from the COPY blocks.
awk '
  /^COPY "[^"]+"\."[^"]+" / { split($2, p, "."); gsub(/"/, "", p[1]); gsub(/"/, "", p[2]); tbl = p[1] "." p[2]; n = 0; inblk = 1; next }
  inblk && /^\\\.$/ { print tbl "\t" n; inblk = 0; next }
  inblk { n++ }
' "$WORK/database.sql" > "$WORK/row-counts.tsv"
TABLES="$(wc -l < "$WORK/row-counts.tsv")"
ROWS="$(awk -F'\t' '{s+=$2} END {print s+0}' "$WORK/row-counts.tsv")"
LATEST_MIGRATION="$(psql "$SUPABASE_DB_URL" -X -q -At -c 'select max(version) from supabase_migrations.schema_migrations' 2>/dev/null || echo unknown)"

# --- Compress and lock -------------------------------------------------------------------------
step "compress and lock"
printf '%s\n' "$AGE_RECIPIENTS" | grep -E '^age1' > "$WORK/recipients.txt"
[ -s "$WORK/recipients.txt" ] || { echo "AGE_RECIPIENTS has no age1... public keys" >&2; exit 1; }
jq -nc --arg name "$NAME" --arg at "$TAKEN_AT" --arg mig "$LATEST_MIGRATION" --arg commit "${APP_CODE_COMMIT:-unknown}" \
  --argjson tables "$TABLES" --argjson rows "$ROWS" --argjson raw "$RAW_SIZE" --argjson data "$DATA_SIZE" \
  '{name:$name, taken_at:$at, latest_migration:$mig, code_commit:$commit, tables:$tables, rows:$rows, raw_size:$raw, data_size:$data}' > "$WORK/manifest.json"
mkdir -p "$WORK/out"
tar -C "$WORK" -cf - roles.sql database.sql cron-jobs.json row-counts.tsv manifest.json \
  | zstd -q -10 -T0 \
  | age -R "$WORK/recipients.txt" -o "$WORK/out/$NAME.tar.zst.age"
SIZE="$(stat -c %s "$WORK/out/$NAME.tar.zst.age")"
SUM="$(sha256sum "$WORK/out/$NAME.tar.zst.age" | cut -d' ' -f1)"
echo "$SUM  $NAME.tar.zst.age" > "$WORK/out/$NAME.sha256"

# --- Upload, read back, compare ----------------------------------------------------------------
step "upload"
r2 s3 cp --only-show-errors "$WORK/out/$NAME.tar.zst.age" "s3://$BUCKET/db/hourly/$NAME.tar.zst.age"
r2 s3 cp --only-show-errors "$WORK/out/$NAME.sha256" "s3://$BUCKET/db/hourly/$NAME.sha256"
step "read back"
r2 s3 cp --only-show-errors "s3://$BUCKET/db/hourly/$NAME.tar.zst.age" "$WORK/readback.age"
[ "$(sha256sum "$WORK/readback.age" | cut -d' ' -f1)" = "$SUM" ] || { echo "checksum of the stored file does not match" >&2; exit 1; }

# The summary is written last: a backup without its .json is not verified, and cleanup ignores it.
jq -c --arg sum "$SUM" --argjson size "$SIZE" --arg url "$RUN_URL" \
  '. + {verified:true, sha256:$sum, size:$size, run_url:$url}' "$WORK/manifest.json" > "$WORK/out/$NAME.json"
r2 s3 cp --only-show-errors "$WORK/out/$NAME.json" "s3://$BUCKET/db/hourly/$NAME.json"

if [ "$DAILY" = true ]; then
  step "daily copy"
  for ext in tar.zst.age sha256 json; do
    r2 s3 cp --only-show-errors "s3://$BUCKET/db/hourly/$NAME.$ext" "s3://$BUCKET/db/daily/$NAME.$ext"
  done
fi

step "record"
record "$(jq -nc --arg name "$NAME" --arg at "$TAKEN_AT" --arg url "$RUN_URL" --arg mig "$LATEST_MIGRATION" \
  --arg commit "${APP_CODE_COMMIT:-unknown}" --arg sum "$SUM" --argjson size "$SIZE" --argjson tables "$TABLES" \
  --argjson rows "$ROWS" --argjson daily "$DAILY" \
  '{kind:"backup", status:"ok", name:$name, taken_at:$at, size_bytes:$size, sha256:$sum, verified:true, daily:$daily,
    tables:$tables, rows:$rows, latest_migration:$mig, code_commit:$commit, run_url:$url}')"

# --- Clean up, then tell Telegram --------------------------------------------------------------
step "cleanup"
if ! "$DIR/cleanup.sh"; then
  trap - ERR
  tell ring "Backup cleanup FAILED: see the run. Nothing was deleted. $RUN_URL"
  record "$(jq -nc --arg url "$RUN_URL" '{kind:"cleanup", status:"failed", step:"cleanup", run_url:$url}')"
fi

step "tell Telegram"
USED="$(r2 s3api list-objects-v2 --bucket "$BUCKET" --query 'sum(Contents[].Size)' --output text 2>/dev/null || echo 0)"
[[ "$USED" =~ ^[0-9]+$ ]] || USED=0
PCT="$(awk -v u="$USED" 'BEGIN { printf "%.1f", u / 10737418240 * 100 }')"
HOURLY="$(r2 s3api list-objects-v2 --bucket "$BUCKET" --prefix db/hourly/ --query 'length(Contents[?ends_with(Key, `.json`)])' --output text 2>/dev/null || echo '?')"
DAILYN="$(r2 s3api list-objects-v2 --bucket "$BUCKET" --prefix db/daily/ --query 'length(Contents[?ends_with(Key, `.json`)])' --output text 2>/dev/null || echo '?')"
tell silent "Backup OK ${NOW_UTC} UTC. $(numfmt --to=iec "$SIZE"), verified. ${HOURLY} hourly + ${DAILYN} daily kept. R2 use ${PCT}% of 10 GB."
if awk -v u="$USED" 'BEGIN { exit !(u / 10737418240 >= 0.7) }'; then
  tell ring "Backup storage at ${PCT}% of 10 GB."
fi
say "Done: $NAME"
