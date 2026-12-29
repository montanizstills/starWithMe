#!/usr/bin/env bash
# Back up everything students do (SWM-213, SWM-215): ./start.sh --backup
#
#   ./start.sh --backup                    write backups/<UTC timestamp>/
#   ./start.sh --backup --prune            ...then delete all but the newest 7
#   ./start.sh --backup --prune --keep 3   ...then delete all but the newest 3
#
# The stack keeps running. A backup is one folder with three files:
#   canvas.dump     pg_dump (custom format) of the Canvas database
#   uploads.tar.gz  the canvas-files volume: course files and submissions
#   manifest.json   Canvas commit, Postgres version, sizes, sha256 checksums and
#                   row counts; --restore checks all of them
# It is written under a .partial name and renamed only when complete, so a
# folder named like a timestamp is always a whole backup.
#
# .env is never in it, nor are SIS import files (they can hold a password). It does hold student data (names, emails, grades,
# password hashes), so treat it as private and encrypt copies that leave the
# machine. Copying it off the machine is SWM-257.
#
# BACKUP_DIR changes where backups go (default: backups/, gitignored).
set -euo pipefail
cd "$(dirname "$0")/.."
export PROG=backup
# shellcheck source=tools/lib/stack.sh
. tools/lib/stack.sh

BACKUP_DIR=${BACKUP_DIR:-backups}
prune="" keep=7
while [ $# -gt 0 ]; do
  case "$1" in
    --prune) prune=1 ;;
    --keep) keep=${2:-}; shift || true ;;
    *) echo "Usage: ./start.sh --backup [--prune [--keep N]]" >&2; exit 2 ;;
  esac
  shift || true
done
[[ "$keep" =~ ^[1-9][0-9]*$ ]] || { echo "backup: --keep needs a number, 1 or more." >&2; exit 2; }

preflight
running db || die "the database is not running. Start the stack first."

canvas_ref=$(in_web cat /data/.migrated_ref </dev/null 2>/dev/null | tr -d '\r' || true)
[[ "$canvas_ref" =~ ^[0-9a-f]{40}$ ]] || die "Canvas has not finished setting up its database, so there is nothing to back up yet."

umask 077
stamp=$(date -u +%Y%m%dT%H%M%SZ)
epoch=$(date +%s)
out="$BACKUP_DIR/$stamp"
tmp="$BACKUP_DIR/.partial-$stamp"
mkdir -p "$BACKUP_DIR"
[ ! -e "$out" ] || die "$out already exists."
mkdir "$tmp" || die "could not create $tmp."
trap 'rm -rf "$tmp"' EXIT
trap 'exit 130' INT TERM

# The database first, uploads second: every file the dump knows about is then
# already on disk when the uploads are read.
say "Dumping the database"
dc exec -T db pg_dump -U "$PG_USER" -Fc "$PG_DB" </dev/null > "$tmp/canvas.dump" || die "pg_dump failed."

say "Archiving uploads"
# Canvas keeps every SIS import file, and `courses apply` puts the test
# student's password in one. Those files stay out (their rows remain, so only
# the download link of an old import breaks after a restore). Canvas stores
# file 1234567 under 0123/4567/, and a duplicate under the first copy's id.
sis_dirs() {
  psql_db "$PG_DB" -c "select './' || left(p, 4) || '/' || right(p, 4)
    from (select distinct lpad(coalesce(root_attachment_id, id)::text, 8, '0') p from attachments where context_type = 'SisBatch' order by p) s" </dev/null
}
skip=$(sis_dirs) || die "could not list the SIS import files."
# tar exits 1 when a file changes while it is read (a student uploading right
# now). That is fine here; 2 is a real error.
# shellcheck disable=SC2016
in_web sh -c 'tar -C "$1" -czf - -X /dev/stdin . ; rc=$?; [ "$rc" -le 1 ]' sh "$UPLOADS" <<<"$skip" > "$tmp/uploads.tar.gz" \
  || die "archiving the uploads failed."
[ "$(sis_dirs)" = "$skip" ] || die "a course import ran during the backup, so it may hold a password. Run the backup again."

say "Checking the backup and counting rows"
gzip -t "$tmp/uploads.tar.gz" || die "the uploads archive is damaged."
# Counted from the dump itself, not the live database, which may have moved on.
# Also proves that the dump can be read back.
counts='{}'
for t in $COUNT_TABLES; do
  n=$(dc exec -T db pg_restore --data-only --schema public --table "$t" -f - < "$tmp/canvas.dump" \
    | awk '/^COPY /{c=1; seen=1; next} c && $0=="\\."{c=0; next} c{n++} END{if (!seen) exit 1; print n+0}') \
    || die "the dump has no readable table \"$t\"."
  counts=$(jq -c --arg t "$t" --argjson n "$n" '. + {($t): $n}' <<<"$counts")
done

pg_version=$(psql_db "$PG_DB" -c 'show server_version' </dev/null)
# Canvas grants rights to roles of its own, and pg_dump leaves roles out. Names
# only: the restore makes them without a login or password.
roles=$(psql_db "$PG_DB" -c "select coalesce(json_agg(rolname order by rolname), '[]') from pg_roles where rolname !~ '^pg_' and rolname <> '$PG_USER'" </dev/null)
jq -n --argjson roles "$roles" --arg at "$stamp" --argjson epoch "$epoch" --arg ref "$canvas_ref" --arg pg "$pg_version" \
  --argjson counts "$counts" \
  --argjson db_bytes "$(bytes "$tmp/canvas.dump")" --arg db_sha "$(sha256 "$tmp/canvas.dump")" \
  --argjson up_bytes "$(bytes "$tmp/uploads.tar.gz")" --arg up_sha "$(sha256 "$tmp/uploads.tar.gz")" \
  '{format: 1, created_at: $at, created_epoch: $epoch, canvas_ref: $ref, postgres_version: $pg, roles: $roles,
    files: {"canvas.dump": {bytes: $db_bytes, sha256: $db_sha},
            "uploads.tar.gz": {bytes: $up_bytes, sha256: $up_sha}},
    counts: $counts}' > "$tmp/manifest.json" || die "could not write the manifest."

mv "$tmp" "$out" || die "could not move the finished backup into place."
trap - EXIT
say "Backup written: $out ($(du -sh "$out" | cut -f1 | tr -d ' '))"
jq -r '.counts | to_entries | map("\(.key) \(.value)") | "   Rows: " + join(", ")' "$out/manifest.json"

if [ -n "$prune" ]; then
  total=$(list_backups | wc -l)
  if [ "$total" -gt "$keep" ]; then
    list_backups | head -n $((total - keep)) | while IFS= read -r d; do
      rm -rf "$d"
      say "Pruned $d"
    done
  fi
fi
