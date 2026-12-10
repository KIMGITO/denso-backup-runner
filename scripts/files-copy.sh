#!/usr/bin/env bash
# Daily copy of uploaded files (logos, product pictures, staff photos, business files, website media)
# from Supabase Storage to R2. Uses rclone with --backup-dir, so a replaced or deleted file moves to
# files/archive/DATE/ instead of vanishing; cleanup removes those after 30 days.
#
# Needs: SUPABASE_S3_ENDPOINT, SUPABASE_S3_KEY_ID, SUPABASE_S3_SECRET, SUPABASE_S3_REGION (Supabase
# Storage S3 access keys: Project Settings > Storage > S3 Connection), and the R2 settings.

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$DIR/lib.sh"
trap 'trap - ERR; STEP="${STEP}"; tell ring "Files copy FAILED: at step ${STEP}. ${RUN_URL}"; record "$(jq -nc --arg s "$STEP" --arg u "$RUN_URL" "{kind:\"files\", status:\"failed\", step:\$s, run_url:\$u}")"; exit 1' ERR

: "${SUPABASE_S3_ENDPOINT:?}" "${SUPABASE_S3_KEY_ID:?}" "${SUPABASE_S3_SECRET:?}" "${SUPABASE_S3_REGION:?}"
export RCLONE_CONFIG_SRC_TYPE=s3 RCLONE_CONFIG_SRC_PROVIDER=Other RCLONE_CONFIG_SRC_ACCESS_KEY_ID="$SUPABASE_S3_KEY_ID" \
  RCLONE_CONFIG_SRC_SECRET_ACCESS_KEY="$SUPABASE_S3_SECRET" RCLONE_CONFIG_SRC_ENDPOINT="$SUPABASE_S3_ENDPOINT" \
  RCLONE_CONFIG_SRC_REGION="$SUPABASE_S3_REGION"
export RCLONE_CONFIG_DST_TYPE=s3 RCLONE_CONFIG_DST_PROVIDER=Cloudflare RCLONE_CONFIG_DST_ACCESS_KEY_ID="$R2_ACCESS_KEY_ID" \
  RCLONE_CONFIG_DST_SECRET_ACCESS_KEY="$R2_SECRET_ACCESS_KEY" \
  RCLONE_CONFIG_DST_ENDPOINT="https://${CLOUDFLARE_ACCOUNT_ID}.r2.cloudflarestorage.com" RCLONE_CONFIG_DST_NO_CHECK_BUCKET=true

step "list buckets"
BUCKETS="$(rclone lsd SRC: | awk '{print $NF}')"
[ -n "$BUCKETS" ] || { echo "no storage buckets found" >&2; exit 1; }
TODAY="$(date -u +%Y-%m-%d)"
NEW=0; CHANGED=0; DELETED=0
for b in $BUCKETS; do
  step "copy $b"
  LOG="$(mktemp)"
  rclone sync "SRC:$b" "DST:$BUCKET/files/current/$b" --backup-dir "DST:$BUCKET/files/archive/$TODAY/$b" \
    --checksum --transfers 8 --log-file "$LOG" --log-level INFO --stats 0
  NEW=$(( NEW + $(grep -c ': Copied (new)' "$LOG" || true) ))
  CHANGED=$(( CHANGED + $(grep -c ': Copied (replaced existing)' "$LOG" || true) ))
  DELETED=$(( DELETED + $(grep -c ': Deleted' "$LOG" || true) ))
  rm -f "$LOG"
done
tell silent "Files copy OK: $NEW new, $CHANGED changed, $DELETED deleted."
record "$(jq -nc --arg u "$RUN_URL" --arg m "$NEW new, $CHANGED changed, $DELETED deleted" '{kind:"files", status:"ok", message:$m, run_url:$u}')"
