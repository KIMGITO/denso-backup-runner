#!/usr/bin/env bash
# Delete old backups by the rules in docs/BACKUP_AND_RESTORE_RUNBOOK.md section 3.
# A backup is deleted only when ALL are true: verified, older than its limit (10 h hourly, 7 days daily),
# at least 3 newer verified backups exist, and it is not pinned (the app lists pinned backups).
# Uploads that never finished are removed after 24 h. Old copies of replaced files go after 30 days.
# R2 lifecycle rules are NOT used: they would keep deleting if backups stopped.

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$DIR/lib.sh"

list_keys() { # PREFIX -> "key<TAB>size" lines
  r2 s3api list-objects-v2 --bucket "$BUCKET" --prefix "$1" --query 'Contents[].[Key,Size]' --output text 2>/dev/null \
    | grep -v '^None' || true
}
delete_backup() { # TIER NAME
  local ext
  for ext in tar.zst.age sha256 json; do r2 s3 rm --only-show-errors "s3://$BUCKET/db/$1/$2.$ext" || true; done
  say "Deleted $1/$2"
}
epoch_of() { # NAME like isms-db-backup-2026-12-03-0807Z
  local s="${1#isms-db-backup-}"
  date -u -d "${s:0:10} ${s:11:2}:${s:13:2}" +%s
}

# Pinned backups (safety copies before a restore) come from the app. If the app cannot be asked,
# stop: deleting without knowing what is pinned is the one mistake cleanup must not make.
PINS="$(curl -fsS --max-time 20 -X POST "${SUPABASE_URL%/}/rest/v1/rpc/backup_pinned_names" \
  -H "apikey: $SUPABASE_ANON_KEY" -H "Authorization: Bearer $SUPABASE_ANON_KEY" -H 'Content-Type: application/json' \
  -d "$(jq -nc --arg k "${APP_STATUS_KEY:-}" '{p_key:$k}')" | jq -r '.[]?')" \
  || { echo "cannot read the pinned list from the app; nothing deleted" >&2; exit 1; }
NOW="$(date -u +%s)"

prune_tier() { # TIER MAX_AGE_SECONDS
  local tier="$1" max="$2" names n i=0 newer_verified=0
  # Verified = has a .json. Newest first.
  names="$(list_keys "db/$tier/" | cut -f1 | grep '\.json$' | sed "s#^db/$tier/##; s#\.json\$##" | sort -r)"
  for n in $names; do
    if [ $(( NOW - $(epoch_of "$n") )) -gt "$max" ] && [ "$newer_verified" -ge 3 ] && ! grep -qx "$n" <<<"$PINS"; then
      delete_backup "$tier" "$n"
    fi
    newer_verified=$(( newer_verified + 1 ))
  done
}
prune_tier hourly $(( 10 * 3600 ))
prune_tier daily $(( 7 * 86400 ))

# Unfinished uploads: a data file with no .json, older than 24 h, and not pinned.
for tier in hourly daily; do
  list_keys "db/$tier/" | cut -f1 | grep -v '\.json$' | sed "s#^db/$tier/##; s#\.\(tar\.zst\.age\|sha256\)\$##" | sort -u | while read -r n; do
    [ -n "$n" ] || continue
    r2 s3api head-object --bucket "$BUCKET" --key "db/$tier/$n.json" >/dev/null 2>&1 && continue
    if [ $(( NOW - $(epoch_of "$n") )) -gt 86400 ] && ! grep -qx "$n" <<<"$PINS"; then delete_backup "$tier" "$n"; fi
  done
done

# Half-uploaded big files.
r2 s3api list-multipart-uploads --bucket "$BUCKET" --query 'Uploads[].[Key,UploadId,Initiated]' --output text 2>/dev/null \
  | grep -v '^None' | while read -r key id started; do
      [ -n "${id:-}" ] || continue
      if [ $(( NOW - $(date -u -d "$started" +%s) )) -gt 86400 ]; then
        r2 s3api abort-multipart-upload --bucket "$BUCKET" --key "$key" --upload-id "$id" || true
      fi
    done || true  # grep finds nothing when there are no half uploads: not a failure

# Replaced or deleted uploaded files are kept 30 days in files/archive/YYYY-MM-DD/.
cutoff="$(date -u -d '-30 days' +%Y-%m-%d)"
r2 s3api list-objects-v2 --bucket "$BUCKET" --prefix files/archive/ --delimiter / --query 'CommonPrefixes[].Prefix' --output text 2>/dev/null \
  | tr '\t' '\n' | grep -v '^None$' | while read -r p; do
      d="$(basename "$p")"
      [[ "$d" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || continue
      [[ "$d" < "$cutoff" ]] && r2 s3 rm --only-show-errors --recursive "s3://$BUCKET/$p" && say "Deleted files archive $d"
    done || true
say "Cleanup done."
