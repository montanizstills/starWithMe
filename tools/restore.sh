#!/usr/bin/env bash
# Rebuild a working stack from a backup (SWM-213, SWM-216):
#
#   ./start.sh --restore backups/<timestamp>           on an empty stack
#   ./start.sh --restore backups/<timestamp> --force   replace existing data
#
# Needs only this repo, .env and the backup folder. It checks the checksums and
# the Canvas commit before touching anything, loads the database beside the
# current one, compares row counts, and only then swaps it in. So a bad backup
# leaves the current data as it was. Then it starts the stack, waits for
# Canvas and runs the smoke tests (--no-smoke skips those).
#
# --force also asks you to type "restore" at a terminal: the current database
# and uploads are deleted for good.
#
# Logins come back as they were when the backup was made. If a password was
# changed after that, the old one works again.
#
# Exit codes: 0 restored; 1 failed (says what); 2 wrong usage; 3 refused
# because there is data already.
set -euo pipefail
cd "$(dirname "$0")/.."
export PROG=restore
# shellcheck source=tools/lib/stack.sh
. tools/lib/stack.sh

src="" force="" smoke=1
for arg in "$@"; do
  case "$arg" in
    --force) force=1 ;;
    --no-smoke) smoke="" ;;
    -*) src=""; break ;;
    *) src=${arg%/} ;;
  esac
done
[ -n "$src" ] || { echo "Usage: ./start.sh --restore <backup folder> [--force] [--no-smoke]" >&2; exit 2; }
started=$(date +%s)
NEW_DB=canvas_restoring

# --- Checks that touch nothing ---
command -v jq >/dev/null || die "jq is not installed."
m="$src/manifest.json"
[ -f "$m" ] || die "$src is not a complete backup: it has no manifest.json."
[ "$(jq -r .format "$m" 2>/dev/null)" = 1 ] || die "$m is not a manifest this version can read."
for f in canvas.dump uploads.tar.gz; do
  [ -f "$src/$f" ] || die "$src/$f is missing."
  [ "$(sha256 "$src/$f")" = "$(jq -r --arg f "$f" '.files[$f].sha256' "$m")" ] \
    || die "$src/$f does not match its checksum. The backup is damaged; nothing was changed."
done
say "Checksums match ($src)"

ref=$(jq -r .canvas_ref "$m")
[[ "$ref" =~ ^[0-9a-f]{40}$ ]] || die "the manifest has no valid Canvas commit."
wrong_ref() {
  die "the backup is from Canvas ${ref:0:7}, but $1 is ${2:0:7}. Nothing was changed.
Restore into the same Canvas first, then upgrade (SWM-29): check out a commit whose Dockerfile
pins CANVAS_REF=$ref, or set CANVAS_IMAGE to the canvas-<ref> image for it."
}
pinned=$(sed -n 's/^ARG CANVAS_REF=//p' Dockerfile)
[ "$ref" = "$pinned" ] || wrong_ref "this checkout" "$pinned"

preflight
say "Getting the Canvas image (the first time this pulls or builds it)"
image_ref=$(in_image cat REVISION </dev/null | tr -d '\r') || die "could not run the Canvas image."
[ "$ref" = "$image_ref" ] || wrong_ref "the image" "$image_ref"

dc up -d --wait db </dev/null || die "the database did not start."
backup_pg=$(jq -r .postgres_version "$m"); here_pg=$(psql_db postgres -c 'show server_version' </dev/null)
[ "${here_pg%%.*}" -ge "${backup_pg%%.*}" ] || die "the backup is from Postgres $backup_pg; this stack runs $here_pg, which is older."

# --- Is there anything to lose? ---
tables=$(psql_db "$PG_DB" -c "select count(*) from pg_tables where schemaname not in ('pg_catalog','information_schema')" </dev/null)
uploads=$(in_image find "$UPLOADS" -type f </dev/null | wc -l | tr -d ' ')
if [ "$tables" != 0 ] || [ "$uploads" != 0 ]; then
  project=$(dc config --format json | jq -r .name)
  if [ -z "$force" ]; then
    echo "restore: the \"$project\" stack already has data ($tables tables, $uploads uploaded files). Nothing was changed." >&2
    echo "To delete that data and restore over it, run this again with --force." >&2
    exit 3
  fi
  [ -t 0 ] || { echo "restore: --force needs a person at a terminal to confirm. Nothing was changed." >&2; exit 3; }
  echo
  echo "This DELETES the database and uploads of the \"$project\" stack ($tables tables, $uploads uploaded files)"
  echo "and replaces them with the backup from $(jq -r .created_at "$m"). It cannot be undone."
  printf 'Type "restore" to go on: '
  read -r answer || answer=""
  [ "$answer" = restore ] || { echo "Not confirmed. Nothing was changed." >&2; exit 3; }
fi

# --- Load next to the current data ---
cleanup() {
  psql_db postgres -c "drop database if exists $NEW_DB with (force)" </dev/null >/dev/null 2>&1 || true
  in_image rm -rf "$UPLOADS/.restoring" </dev/null >/dev/null 2>&1 || true
}
trap cleanup EXIT
trap 'exit 130' INT TERM

say "Loading the database"
psql_db postgres -c "drop database if exists $NEW_DB with (force)" -c "create database $NEW_DB template template0" </dev/null 2>/dev/null \
  || die "could not create a database to restore into."
for role in $(jq -r '.roles[]' "$m"); do
  psql_db postgres -v role="$role" <<'SQL' || die "could not create the database role $role. The current data was not changed."
select format('create role %I nologin', :'role') where not exists (select from pg_roles where rolname = :'role') \gexec
SQL
done
dc exec -T db pg_restore -U "$PG_USER" -d "$NEW_DB" --no-owner --exit-on-error < "$src/canvas.dump" \
  || die "pg_restore failed. The current data was not changed."
for t in $COUNT_TABLES; do
  want=$(jq -r --arg t "$t" '.counts[$t]' "$m")
  got=$(psql_db "$NEW_DB" -c "select count(*) from public.$t" </dev/null)
  [ "$got" = "$want" ] || die "$t has $got rows, the manifest says $want. The current data was not changed."
done
say "Row counts match the manifest"
# Jobs that were running when the backup was made are locked by a worker that
# no longer exists. Unlock them, or they (and jobs queued behind them) never run.
psql_db "$NEW_DB" -c "update delayed_jobs set locked_by = null, locked_at = null where locked_by is not null and locked_by <> 'on hold'" \
  -c "analyze" </dev/null || die "could not prepare the restored database. The current data was not changed."

say "Unpacking uploads"
# shellcheck disable=SC2016
in_image sh -c 'cd "$1" && rm -rf .restoring && mkdir .restoring && tar -C .restoring -xzf -' sh "$UPLOADS" < "$src/uploads.tar.gz" \
  || die "unpacking the uploads failed. The current data was not changed."

# --- Swap ---
say "Swapping the restored data in"
dc stop web jobs </dev/null >/dev/null 2>&1 || die "could not stop Canvas. The current data was not changed."
psql_db postgres -c "drop database if exists $PG_DB with (force)" -c "alter database $NEW_DB rename to $PG_DB" </dev/null \
  || die "could not swap the database in. Run the same command again."
# Uploads, then the first-run flags (canvas-data), so web neither seeds nor
# migrates the restored database
# shellcheck disable=SC2016
in_image sh -c 'set -e; cd "$1"
  find . -mindepth 1 -maxdepth 1 ! -name .restoring -exec rm -rf {} +
  find .restoring -mindepth 1 -maxdepth 1 -exec mv {} . \;
  rmdir .restoring
  touch /data/.db_setup_complete
  echo "$2" > /data/.migrated_ref' sh "$UPLOADS" "$ref" </dev/null \
  || die "the database is restored but the uploads are not. Run the same command again."
trap - EXIT
# Redis may still cache the old data
dc rm -sfv redis </dev/null >/dev/null 2>&1 || true

# --- Start and check ---
if on_staging; then
  bind=$(env_get WEB_BIND)
  export CANVAS_URL="${CANVAS_URL:-http://${bind:-127.0.0.1}:3000}" SMOKE_TARGET=staging
else
  export CANVAS_URL="${CANVAS_URL:-http://localhost:3000}"
fi
say "Starting Canvas"
dc up -d </dev/null || die "the data is restored, but the stack did not start."
until [ "$(curl -s -o /dev/null -m 10 -w '%{http_code}' "$CANVAS_URL/health_check" || true)" = 200 ]; do
  running web || die "the data is restored, but web stopped. See: docker compose logs web"
  [ $(($(date +%s) - started)) -lt 7200 ] || die "the data is restored, but Canvas is not up after 2 hours. See: docker compose logs web"
  sleep 3
done
say "Canvas is up at $CANVAS_URL"
up_after=$(($(date +%s) - started))
if [ -n "$smoke" ]; then
  tests/local/smoke.sh runtime || die "the data is restored and Canvas is up, but a smoke test failed (see above)."
fi

age=$((started - $(jq -r .created_epoch "$m")))
echo
say "Restored $src"
echo "   Time to recover: $(duration "$up_after") until Canvas answered, $(duration $(($(date +%s) - started))) with checks"
echo "   Backup age: $(duration "$age"). Anything students did in that time is not in it."
echo "   Logins are as they were at the backup. Course content newer than that comes back from git with: tools/courses/courses apply --all --target ${SMOKE_TARGET:-local}"
