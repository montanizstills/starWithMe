#!/usr/bin/env bash
# Prove that a backup can be restored, and time it (SWM-213, SWM-217):
#
#   ./start.sh --restore-drill                    the newest backup in backups/
#   ./start.sh --restore-drill backups/<stamp>    a given one
#   ./start.sh --restore-drill --keep             leave the copy running
#
# Restores into a separate stack (project swm-drill, own volumes, localhost
# port 3100) and never touches the real one. Checks row counts, health, the
# smoke tests and the admin's login, prints the times for the "Disaster
# recovery runbook" page, then deletes the copy. Use --keep to look around in
# an old backup, for example to copy back something that was deleted.
#
# It runs a second Canvas next to the real one, so it needs about 3 GB of free
# memory. DRILL_PORT, DRILL_DB_PORT and DRILL_HEYGEN_PORT change its
# ports (3100, 5442, 8180).
set -euo pipefail
cd "$(dirname "$0")/.."
export PROG=restore-drill
# shellcheck source=tools/lib/stack.sh
. tools/lib/stack.sh

BACKUP_DIR=${BACKUP_DIR:-backups}
src="" keep="" restore_args=()
for arg in "$@"; do
  case "$arg" in
    --keep) keep=1 ;;
    --no-smoke) restore_args=(--no-smoke) ;;
    -*) echo "Usage: ./start.sh --restore-drill [backup folder] [--keep]" >&2; exit 2 ;;
    *) src=$arg ;;
  esac
done
[ -n "$src" ] || src=$(list_backups | tail -1)
[ -n "$src" ] || die "no backup in $BACKUP_DIR/. Make one with ./start.sh --backup."

preflight
# Same image as the real stack, if that is here (staging deploys pick a tag)
web_id=$(dc ps -a -q web 2>/dev/null | head -1)
if [ -n "$web_id" ]; then
  CANVAS_IMAGE=$(docker inspect --format '{{.Config.Image}}' "$web_id")
  export CANVAS_IMAGE
fi

export COMPOSE_PROJECT_NAME=swm-drill
export COMPOSE_FILE="docker-compose.yml:docker-compose.drill.yml"
export CANVAS_URL="http://localhost:${DRILL_PORT:-3100}" SMOKE_TARGET=local
STATUS_LOG=$(mktemp); export STATUS_LOG
remove="COMPOSE_PROJECT_NAME=swm-drill docker compose down -v"
if [ -n "$(docker volume ls -q --filter label=com.docker.compose.project=swm-drill)" ]; then
  die "an earlier drill stack is still here (from --keep?). Remove it with: $remove"
fi
finish() {
  rm -f "$STATUS_LOG"
  if [ -z "$keep" ]; then dc down -v </dev/null >/dev/null 2>&1 || echo "Could not remove the drill stack. Run: $remove" >&2; fi
}
trap finish EXIT
trap 'exit 130' INT TERM

say "Restore drill with $src into the throwaway stack swm-drill"
tools/restore.sh "$src" ${restore_args[@]+"${restore_args[@]}"}

# The login form answers 302 to the right password. The password goes to curl
# through a pipe, never on its command line.
if [ ${#restore_args[@]} = 0 ]; then
  jar=$(mktemp)
  auth=$(curl -s -m 60 -c "$jar" "$CANVAS_URL/login/canvas" | sed -n 's/.*name="authenticity_token" value="\([^"]*\)".*/\1/p' | head -1)
  code=$(curl -s -m 60 -o /dev/null -w '%{http_code}' -b "$jar" "$CANVAS_URL/login/canvas" \
    --data-urlencode "authenticity_token=$auth" \
    --data-urlencode "pseudonym_session[unique_id]=$(env_get CANVAS_ADMIN_EMAIL)" \
    --data-urlencode "pseudonym_session[password]@"<(printf %s "$(env_get CANVAS_ADMIN_PASSWORD)") || true)
  rm -f "$jar"
  [ "$code" = 302 ] || die "the admin could not log in (HTTP $code). Was the password changed after this backup?"
  say "The admin can log in with the password in .env"
fi

say "DRILL PASSED on $(date -u +%F). Add the two times above to the drill log on the Disaster recovery runbook page."
if [ -n "$keep" ]; then echo "The copy is at $CANVAS_URL. Remove it with: $remove"; fi
