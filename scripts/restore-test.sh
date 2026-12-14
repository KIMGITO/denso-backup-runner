#!/usr/bin/env bash
# Weekly restore test: take the newest daily backup, open it with the drill key (a key that can only
# open backups, never the owner's), load it into a throw-away Postgres and check every table's row count.
#
# Needs: DRILL_KEY (the private key of the drill key pair), R2 settings, Docker.

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$DIR/lib.sh"
trap 'trap - ERR; tell ring "Restore test FAILED $NOW_UTC UTC at step ${STEP}. ${RUN_URL}"; record "$(jq -nc --arg s "$STEP" --arg u "$RUN_URL" "{kind:\"restore_test\", status:\"failed\", step:\$s, run_url:\$u}")"; docker rm -f restore-test >/dev/null 2>&1 || true; exit 1' ERR

: "${DRILL_KEY:?}"
IMAGE="${RESTORE_PG_IMAGE:-supabase/postgres:17.6.1.066}"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"; docker rm -f restore-test >/dev/null 2>&1 || true' EXIT

step "find newest daily backup"
KEY="$(r2 s3api list-objects-v2 --bucket "$BUCKET" --prefix db/daily/ --query 'Contents[?ends_with(Key, `.tar.zst.age`)].Key' --output text \
  | tr '\t' '\n' | grep -v '^None$' | sort | tail -1)"
[ -n "$KEY" ] || { echo "no daily backup yet" >&2; exit 1; }
NAME="$(basename "$KEY" .tar.zst.age)"

step "download and open"
r2 s3 cp --only-show-errors "s3://$BUCKET/$KEY" "$WORK/b.age"
r2 s3 cp --only-show-errors "s3://$BUCKET/db/daily/$NAME.sha256" "$WORK/b.sha256"
[ "$(sha256sum "$WORK/b.age" | cut -d' ' -f1)" = "$(cut -d' ' -f1 "$WORK/b.sha256")" ] || { echo "checksum mismatch" >&2; exit 1; }
printf '%s\n' "$DRILL_KEY" > "$WORK/drill.key"
mkdir "$WORK/open"
age -d -i "$WORK/drill.key" "$WORK/b.age" | zstd -d -q | tar -x -C "$WORK/open"
rm -f "$WORK/drill.key"

step "start database"
# No network and no scheduler: the copy must never run live's scheduled jobs.
docker run -d --name restore-test --network none -e POSTGRES_PASSWORD=drill "$IMAGE" \
  postgres -D /etc/postgresql -c cron.launch_active_jobs=off >/dev/null
# Ask over TCP: while the image is still setting itself up it answers on the socket only.
for _ in $(seq 1 90); do docker exec restore-test pg_isready -h 127.0.0.1 -U postgres -q && break; sleep 2; done
docker exec restore-test pg_isready -h 127.0.0.1 -U postgres -q
# supabase_admin is the superuser of this image; postgres may not switch triggers off.
PSQL=(docker exec -i -e PGPASSWORD=drill restore-test psql -h 127.0.0.1 -U supabase_admin -X -q -v ON_ERROR_STOP=0)

step "load"
# The image brings older, empty auth tables that would block the backup's own.
"${PSQL[@]}" -d postgres -c 'drop schema if exists auth cascade' -c 'drop schema if exists storage cascade' </dev/null >/dev/null 2>&1
[ -s "$WORK/open/roles.sql" ] && "${PSQL[@]}" -d postgres < "$WORK/open/roles.sql" >/dev/null 2>&1 || true
# Triggers must not fire while loading rows.
{ echo "SET session_replication_role = replica;"; cat "$WORK/open/database.sql"; } | "${PSQL[@]}" -d postgres >/dev/null 2>"$WORK/load.err" || true
ERRORS="$(grep -c '^ERROR' "$WORK/load.err" || true)"

step "compare row counts"
BAD=0; N=0
while IFS=$'\t' read -r tbl want; do
  [ -n "$tbl" ] || continue
  schema="${tbl%%.*}"; table="${tbl#*.}"
  got="$("${PSQL[@]}" -d postgres -At -c "select count(*) from \"$schema\".\"$table\"" </dev/null 2>/dev/null || echo missing)"
  N=$(( N + 1 ))
  if [ "$got" != "$want" ]; then BAD=$(( BAD + 1 )); echo "MISMATCH $tbl: backup $want, restored $got" >&2; fi
done < "$WORK/open/row-counts.tsv"
WANT="$(grep -c . "$WORK/open/row-counts.tsv")"
echo "Load errors: $ERRORS. Tables: $N. Mismatches: $BAD." >&2
[ "$N" -gt 0 ] && [ "$N" -eq "$WANT" ] || { echo "only $N of $WANT tables were compared" >&2; grep '^ERROR' "$WORK/load.err" | cut -c1-200 | head -20 >&2; exit 1; }
[ "$BAD" -eq 0 ] || { echo "row counts do not match" >&2; exit 1; }

tell silent "Restore test OK: $N tables, every row count matches ($NAME)."
record "$(jq -nc --arg u "$RUN_URL" --arg m "$N tables match ($NAME)" '{kind:"restore_test", status:"ok", message:$m, run_url:$u}')"
