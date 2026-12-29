# shellcheck shell=bash disable=SC2034
# Shared by tools/backup.sh, tools/restore.sh and tools/restore-drill.sh
# (SWM-213). Source it from the repo root. Works with macOS's bash 3.2.

PG_USER=canvas
PG_DB=canvas_development
UPLOADS=/canvas/tmp/files
# Row counts recorded in a backup and compared after a restore
COUNT_TABLES="users pseudonyms courses enrollments submissions quiz_submissions attachments"

dc() { docker compose "$@"; }
say() { echo "== $*"; }
die() { echo "$PROG: $*" >&2; exit 1; }
env_get() { sed -n "s/^$1=//p" .env 2>/dev/null | tail -1; }

preflight() {
  command -v jq >/dev/null || die "jq is not installed."
  docker info >/dev/null 2>&1 || die "Docker is not running."
  [ -f .env ] || die "no .env in $(pwd). Get its values from the password manager (names are in .env.example)."
  # The staging VM (WEB_BIND in .env) runs the stack with the cloud override
  if [ -z "${COMPOSE_FILE:-}" ] && [ -n "$(env_get WEB_BIND)" ]; then
    export COMPOSE_FILE=docker-compose.yml:docker-compose.cloud.yml
  fi
  dc config -q || die "the compose files or .env are not valid (see above)."
}

on_staging() { [[ "${COMPOSE_FILE:-}" == *docker-compose.cloud.yml* ]]; }

running() { [ -n "$(dc ps "$1" --status running -q 2>/dev/null)" ]; }

# Run a command in the running web container, or in a one-off one if web is
# down. Neither starts Canvas.
in_web() {
  if running web; then
    dc exec -T web "$@"
  else
    dc run --rm --no-deps -T --entrypoint "$1" web "${@:2}"
  fi
}

# One-off container from the image the stack will use, even if web is running
in_image() { dc run --rm --no-deps -T --entrypoint "$1" web "${@:2}"; }

psql_db() { dc exec -T db psql -X -q -v ON_ERROR_STOP=1 -U "$PG_USER" -d "$1" -tA "${@:2}"; }

sha256() {
  if command -v sha256sum >/dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1
}
bytes() { wc -c < "$1" | tr -d ' '; }

# 3725 -> 1h 2m 5s
duration() {
  local s=$1 out=""
  [ "$s" -ge 3600 ] && out="$((s / 3600))h "
  [ "$s" -ge 60 ] && out="$out$((s % 3600 / 60))m "
  echo "$out$((s % 60))s"
}

# Finished backups, oldest first. Names are UTC timestamps, so they sort by age.
list_backups() {
  local d
  for d in "$BACKUP_DIR"/[0-9]*T[0-9]*Z; do
    if [ -f "$d/manifest.json" ]; then echo "$d"; fi
  done
}
