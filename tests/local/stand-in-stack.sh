# shellcheck shell=bash disable=SC2034
# A throwaway stack for the quick-tier backup tests (SWM-213, SWM-257): a copy
# of the repo with real Postgres, Redis and volumes, and a tiny stand-in for the
# Canvas image. Source it after setting PROJECT, WEB_PORT, DB_PORT, HEYGEN_PORT
# and the DRILL_* ports. It leaves you in the copy and cleans up on exit; put
# more cleanup in a function called also_finish.
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL + 1)); echo "  FAIL $1"; sed 's/^/       | /' "$work/out" | tail -15; }
t() { local name=$1; shift; if "$@"; then ok "$name"; else bad "$name"; fi; }

for c in docker jq script curl; do command -v "$c" >/dev/null || { echo "needs $c"; exit 2; }; done
work=$(mktemp -d); touch "$work/out"
repo="$work/repo"
unset COMPOSE_FILE CANVAS_IMAGE
export COMPOSE_PROJECT_NAME=$PROJECT COMPOSE_FILE=docker-compose.yml:test.yml
export CANVAS_URL=http://localhost:$WEB_PORT
IMAGE=$PROJECT-canvas:test
finish() {
  if declare -F also_finish >/dev/null; then also_finish; fi
  cd "$repo" 2>/dev/null && {
    docker compose down -v >/dev/null 2>&1
    COMPOSE_PROJECT_NAME=swm-drill COMPOSE_FILE=docker-compose.yml:docker-compose.drill.yml docker compose down -v >/dev/null 2>&1
  }
  docker rmi -f "$IMAGE" >/dev/null 2>&1
  rm -rf "$work"
}
trap finish EXIT
if [ -n "$(docker volume ls -q --filter label=com.docker.compose.project=swm-drill)" ]; then
  echo "A swm-drill stack is already here; remove it first (see tools/restore-drill.sh)."; trap - EXIT; rm -rf "$work"; exit 2
fi

# --- A copy of the repo, a stand-in Canvas image and throwaway secrets ---
mkdir -p "$repo/tests/local" "$work/stub"
cp "$ROOT/tests/local/status.sh" "$repo/tests/local/"
cp -R "$ROOT/start.sh" "$ROOT/Dockerfile" "$ROOT/tools" "$ROOT/infra" "$ROOT"/docker-compose*.yml "$repo/"
ref=$(sed -n 's/^ARG CANVAS_REF=//p' "$repo/Dockerfile")
secret() { od -An -N16 -tx1 /dev/urandom | tr -d ' \n'; }
{ echo "POSTGRES_PASSWORD=$(secret)"; echo "CANVAS_ADMIN_EMAIL=t@example.test"; echo "CANVAS_ADMIN_PASSWORD=$(secret)"
  echo "CANVAS_API_TOKEN=$(secret)"; echo "CANVAS_IMAGE=$IMAGE"; echo "DB_HOST_PORT=$DB_PORT"
  # heygen-service keeps no data, so any small image can stand in for it here
  echo "HEYGEN_IMAGE=redis:7-alpine"; echo "HEYGEN_HOST_PORT=$HEYGEN_PORT"; } > "$repo/.env"
printf 'services:\n  web:\n    ports: !override ["127.0.0.1:%s:3000"]\n' "$WEB_PORT" > "$repo/test.yml"
cat > "$work/stub/entrypoint.sh" <<'STUB'
#!/bin/sh
[ "$1" = jobs ] && exec sleep 100000
[ -f /data/.db_setup_complete ] || { touch /data/.db_setup_complete; cat /canvas/REVISION > /data/.migrated_ref; echo seeded > /data/seeded; }
while true; do printf 'HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n' | nc -l -p 3000 >/dev/null; done
STUB
cat > "$work/stub/Dockerfile" <<STUB
FROM postgres:16-alpine
WORKDIR /canvas
RUN mkdir -p tmp/files && echo $ref > REVISION
COPY --chmod=755 entrypoint.sh /entrypoint.sh
STOPSIGNAL SIGKILL
ENTRYPOINT ["/entrypoint.sh"]
STUB
docker build -q -t "$IMAGE" "$work/stub" >/dev/null || { echo "could not build the stand-in image"; exit 2; }
cd "$repo" || exit 2

run() { "$@" > "$work/out" 2>&1 </dev/null; rc=$?; }
says() { grep -qF -- "$1" "$work/out"; }
sql() { docker compose exec -T db psql -X -qtA -U canvas -d canvas_development -c "$1" </dev/null; }
files() { docker compose exec -T web sh -c 'cd /canvas/tmp/files && find . -type f | sort | while IFS= read -r f; do cat "$f"; done' </dev/null; }
