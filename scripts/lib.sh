#!/usr/bin/env bash
# Shared pieces for the backup runner scripts. Sourced, never run.
# Settings come from the environment (GitHub secrets). See ../README.md.

set -euo pipefail

TARGET="${BACKUP_TARGET:-live}"
case "$TARGET" in live|test) ;; *) echo "BACKUP_TARGET must be live or test" >&2; exit 1 ;; esac
if [ "$TARGET" = test ]; then BUCKET="${BACKUP_BUCKET:-denso-db-backups-test}"; else BUCKET="${BACKUP_BUCKET:-denso-db-backups}"; fi
# Every Telegram message names the database, so a test failure is never mistaken for live.
LABEL="[LIVE]"; [ "$TARGET" = test ] && LABEL="[TEST]"
RUN_URL="${GITHUB_SERVER_URL:-https://github.com}/${GITHUB_REPOSITORY:-local/local}/actions/runs/${GITHUB_RUN_ID:-0}"
NOW_UTC="$(date -u +%Y-%m-%d\ %H:%M)"

say() { echo "==> $*" >&2; }

# The step the script is on, so a failure message can say where it stopped.
STEP="starting"
step() { STEP="$1"; say "$1"; }

# aws CLI against R2.
r2() {
  AWS_ACCESS_KEY_ID="$R2_ACCESS_KEY_ID" AWS_SECRET_ACCESS_KEY="$R2_SECRET_ACCESS_KEY" \
  AWS_DEFAULT_REGION=auto AWS_REQUEST_CHECKSUM_CALCULATION=when_required \
  AWS_RESPONSE_CHECKSUM_VALIDATION=when_required AWS_PAGER="" \
    aws --endpoint-url "https://${CLOUDFLARE_ACCOUNT_ID}.r2.cloudflarestorage.com" "$@"
}

# Telegram. $1 = ring|silent, $2 = text. Never fails the job.
tell() {
  [ -n "${TELEGRAM_BOT_TOKEN:-}" ] && [ -n "${TELEGRAM_CHAT_ID:-}" ] || { say "Telegram not set up; message: $2"; return 0; }
  local silent=false
  [ "$1" = silent ] && silent=true
  curl -sS --max-time 20 "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage" \
    --data-urlencode "chat_id=${TELEGRAM_CHAT_ID}" --data-urlencode "text=${LABEL} $2" \
    --data-urlencode "disable_notification=${silent}" >/dev/null || say "Telegram did not answer."
}

# Record one run in the app (Platform Console > Backups). $1 = JSON. Never fails the job.
record() {
  [ -n "${SUPABASE_URL:-}" ] && [ -n "${SUPABASE_ANON_KEY:-}" ] && [ -n "${APP_STATUS_KEY:-}" ] || { say "App status not set up."; return 0; }
  local body
  body="$(jq -nc --arg k "$APP_STATUS_KEY" --arg t "$TARGET" --argjson r "$1" '{p_key:$k, p_run:($r + {target:$t})}')"
  curl -sS --max-time 20 -X POST "${SUPABASE_URL%/}/rest/v1/rpc/record_backup_run" \
    -H "apikey: $SUPABASE_ANON_KEY" -H "Authorization: Bearer $SUPABASE_ANON_KEY" \
    -H 'Content-Type: application/json' -d "$body" >/dev/null || say "The app did not answer."
}

# "3 h 20 min ago" for a UTC time stamp like 2026-12-03T07:07:00Z.
ago() {
  local t="$1" s
  s=$(( $(date -u +%s) - $(date -u -d "$t" +%s) ))
  if [ "$s" -lt 5400 ]; then echo "$(( s / 60 )) min ago"; else echo "$(( s / 3600 )) h ago"; fi
}

# The newest verified backup's name and time: "NAME<TAB>TIME", or empty.
last_good() {
  local key
  key="$(r2 s3api list-objects-v2 --bucket "$BUCKET" --prefix db/hourly/ --query 'Contents[?ends_with(Key, `.json`)].Key' \
    --output text 2>/dev/null | tr '\t' '\n' | grep -v '^None$' | sort | tail -1 || true)"
  [ -n "$key" ] || return 0
  r2 s3 cp --only-show-errors "s3://$BUCKET/$key" - 2>/dev/null | jq -r 'select(.verified==true) | [.name, .taken_at] | @tsv' || true
}

# Used by every script: on failure say where, ring Telegram, record it. $1 = what was being done.
fail_handler() {
  local code=$?
  trap - ERR
  local last="no verified backup found"
  local lg; lg="$(last_good 2>/dev/null || true)"
  if [ -n "$lg" ]; then last="$(cut -f2 <<<"$lg" | sed 's/T/ /; s/:..Z$/ UTC/') ($(ago "$(cut -f2 <<<"$lg")"))"; fi
  tell ring "$1 FAILED $NOW_UTC UTC at step ${STEP}. Last good backup: ${last}. Run: ${RUN_URL}"
  record "$(jq -nc --arg kind "$2" --arg step "$STEP" --arg url "$RUN_URL" \
    '{kind:$kind, status:"failed", step:$step, run_url:$url}')"
  exit "$code"
}
