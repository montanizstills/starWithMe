#!/usr/bin/env bash
# Smoke tests for the Local epic: checks every committed feature of the
# containerized Canvas stack. Run from anywhere; needs the stack up for the
# runtime section (./start.sh --local, or docker compose up -d).
#
#   tests/local/smoke.sh            # all sections
#   tests/local/smoke.sh static     # repo + compose only, no containers needed
#   tests/local/smoke.sh image      # built image only (CANVAS_IMAGE, or the local build)
#   tests/local/smoke.sh runtime    # running stack only
#
# SMOKE_TARGET=staging runs the image and runtime sections against the staging
# VM's stack (docker-compose.yml + docker-compose.cloud.yml), with CANVAS_URL
# set to the Tailscale address. infra/oci/staging.sh smoke does this (SWM-38).

set -uo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT" || exit 2

JOB_TIMEOUT="${JOB_TIMEOUT:-60}"
CANVAS_URL="${CANVAS_URL:-http://localhost:3000}"
SMOKE_TARGET="${SMOKE_TARGET:-local}"
case "$SMOKE_TARGET" in
  local) ;;
  staging) export COMPOSE_FILE=docker-compose.yml:docker-compose.cloud.yml ;;
  *) echo "SMOKE_TARGET must be local or staging" >&2; exit 2 ;;
esac
PASS=0
FAIL=0
FAILED=()

pass() { PASS=$((PASS + 1)); printf '  \033[32m✔\033[0m %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); FAILED+=("$1"); printf '  \033[31m✘\033[0m %s\n' "$1"; [ -n "${2:-}" ] && printf '      %s\n' "$2"; }
check() { local name="$1"; shift; if "$@" >/dev/null 2>&1; then pass "$name"; else fail "$name"; fi; }
section() { printf '\n\033[1m%s\033[0m\n' "$1"; }

dc() { docker compose "$@"; }
in_image() { dc run --rm --no-deps -T --entrypoint "$1" web "${@:2}"; }
rails_runner() { dc exec -T web bundle exec rails runner "$1" 2>/dev/null; }

static_tests() {
  section "Static: repo and compose"

  check "HeyGen service extracted (no src/)" test ! -e src
  check "HeyGen service extracted (no pom.xml)" test ! -e pom.xml
  check "compose file is valid" dc config -q

  local services
  services="$(dc config --services 2>/dev/null | sort | tr '\n' ' ')"
  if [ "$services" = "db heygen jobs redis web " ]; then
    pass "compose services are db, heygen, jobs, redis, web"
  else
    fail "compose services are db, heygen, jobs, redis, web" "got: $services"
  fi

  if dc config --format json 2>/dev/null | tr -d ' \n' | grep -q '"command":\["jobs"\]'; then
    pass "jobs service runs entrypoint in jobs mode"
  else
    fail "jobs service runs entrypoint in jobs mode"
  fi

  # Staging override (SWM-222): web publishes only on WEB_BIND, heygen only on
  # the VM itself whatever WEB_BIND is, and nothing on 0.0.0.0
  local cloud
  cloud="$(WEB_BIND=100.64.0.1 dc -f docker-compose.yml -f docker-compose.cloud.yml config --format json 2>/dev/null)"
  if [ "$(jq -c '[.services | to_entries[] | .key as $s | .value.ports[]? | "\($s) \(.host_ip // "0.0.0.0")"] | sort' <<<"$cloud")" = '["heygen 127.0.0.1","web 100.64.0.1"]' ]; then
    pass "cloud override publishes only web (on WEB_BIND) and heygen (on 127.0.0.1)"
  else
    fail "cloud override publishes only web (on WEB_BIND) and heygen (on 127.0.0.1)" "$(jq -c '[.services | to_entries[] | {(.key): [.value.ports[]? | .host_ip // "0.0.0.0"]}]' <<<"$cloud")"
  fi
  if [ "$(jq -r '[.services.web, .services.jobs | .environment.SHOW_PRODUCTION_ERRORS] | join(",")' <<<"$cloud")" = "true,true" ]; then
    pass "cloud override hides error details (SHOW_PRODUCTION_ERRORS)"
  else
    fail "cloud override hides error details (SHOW_PRODUCTION_ERRORS)"
  fi

  # heygen-service (SWM-145): a pulled image, reachable from this machine only.
  # SWM-147: stateless, so no volume and no database settings.
  local heygen
  heygen="$(HEYGEN_API_KEY='' dc -f docker-compose.yml config --format json 2>/dev/null | jq -c .services.heygen)"
  if [ "$(jq -c '[(.image | startswith("ghcr.io/montanizstills/heygen-service")), .build, [.ports[].host_ip]]' <<<"$heygen")" = '[true,null,["127.0.0.1"]]' ]; then
    pass "heygen pulls its image and listens on 127.0.0.1 only"
  else
    fail "heygen pulls its image and listens on 127.0.0.1 only" "$heygen"
  fi
  if [ "$(jq -c '[.volumes, .environment]' <<<"$heygen")" = '[null,{"HEYGEN_API_KEY":""}]' ]; then
    pass "heygen has no volume or database, and its key comes only from .env"
  else
    fail "heygen has no volume or database, and its key comes only from .env"
  fi

  # Prebuilt image (SWM-229): Canvas is compiled at build time, never at start
  check "image compiles Canvas assets at build time" grep -q 'rails canvas:compile_assets' Dockerfile
  check "entrypoint never compiles or installs" sh -c "! grep -Eq 'compile_assets|bundle install|yarn install' entrypoint.sh"
  check "Dockerfile pins Canvas to a full commit SHA" grep -Eq '^ARG CANVAS_REF=[0-9a-f]{40}$' Dockerfile
  check "entrypoint uses a first-run DB flag" grep -q '/data/.db_setup_complete' entrypoint.sh
  check "compose keeps no Canvas code volume" sh -c "! grep -q canvas-src docker-compose.yml"
  if [ "$(jq -c '[.services.web.build, .services.jobs.build]' <<<"$cloud")" = '[null,null]' ]; then
    pass "cloud override pulls the image and never builds"
  else
    fail "cloud override pulls the image and never builds"
  fi

  check ".env is gitignored" git check-ignore -q .env
  check "start.sh --local adds the example course in the background" grep -q '^ *tools/apply-example-course.sh &$' start.sh
  check ".dockerignore keeps .env and .git out of builds" \
    sh -c "grep -qx '.env\*' .dockerignore && grep -qx '!.env.example' .dockerignore && grep -qx '.git' .dockerignore"
  check ".env.example has no secret values" sh -c "! grep -Eq '^(POSTGRES_PASSWORD|CANVAS_ADMIN_PASSWORD|HEYGEN_API_KEY)=.+' .env.example"
  check "compose takes passwords only from env" sh -c "! grep -Eq '(POSTGRES_PASSWORD|ADMIN_PASSWORD): [^\$]' docker-compose.yml"
  check "database.yml password comes from env" grep -q 'password: <%= ENV.fetch("DB_PASSWORD") %>' Dockerfile
  check "start.sh offers --status" grep -q -- '--status)' start.sh
  check "start.sh offers --stage-check (SWM-10)" sh -c "grep -q -- '--stage-check)' start.sh && grep -q 'exec infra/oci/staging-proof.sh' start.sh && test -x infra/oci/staging-proof.sh"
  check "start.sh --stage-check rejects a missing IP" sh -c "./start.sh --stage-check >/dev/null 2>&1; [ \$? = 2 ]"

  # SWM-213: backups hold student data, so they stay out of git and images
  check "backups/ is gitignored" git check-ignore -q backups/20260101T000000Z/canvas.dump
  check "backups/ stays out of the Docker build context" grep -qx backups .dockerignore
  check "start.sh offers --backup, --restore and --restore-drill" \
    sh -c "./start.sh --help | grep -q -- '--backup' && ./start.sh --help | grep -q -- '--restore <' && ./start.sh --help | grep -q -- '--restore-drill'"

  # SWM-39: the outdated Render blueprint is gone (staging is the Oracle VM)
  check "no outdated render.yaml" test ! -e render.yaml
  # SWM-201: only the cloud override hides error details; local keeps them
  local base
  base="$(docker compose -f docker-compose.yml config --format json 2>/dev/null)"
  if [ -n "$base" ] && [ "$(jq -r '[.services.web, .services.jobs | .environment.SHOW_PRODUCTION_ERRORS // "unset"] | join(",")' <<<"$base")" = "unset,unset" ]; then
    pass "local compose keeps detailed error pages (SHOW_PRODUCTION_ERRORS unset)"
  else
    fail "local compose keeps detailed error pages (SHOW_PRODUCTION_ERRORS unset)"
  fi
}

image_tests() {
  section "Image: build dependencies"

  local node_major
  node_major="$(in_image node -p 'process.versions.node.split(".")[0]' 2>/dev/null | tr -d '\r')"
  if [ -n "$node_major" ] && [ "$node_major" -ge 20 ]; then
    pass "Node.js >= 20 (found $node_major)"
  else
    fail "Node.js >= 20" "found: ${node_major:-none}"
  fi

  local missing
  missing="$(in_image dpkg-query -W -f='${Package}\n' \
    zlib1g-dev libldap2-dev libsqlite3-dev libyaml-dev libxmlsec1-dev pkg-config 2>&1 | grep -i 'no packages' || true)"
  if [ -z "$missing" ]; then pass "native gem build libs installed"; else fail "native gem build libs installed" "$missing"; fi

  section "Image: prebuilt Canvas (SWM-229)"

  local pinned rev
  pinned="$(sed -n 's/^ARG CANVAS_REF=//p' Dockerfile)"
  rev="$(in_image cat REVISION 2>/dev/null | tr -d '\r')"
  if [ -n "$pinned" ] && [ "$rev" = "$pinned" ]; then
    pass "image holds the pinned Canvas commit (${pinned:0:7})"
  else
    fail "image holds the pinned Canvas commit" "Dockerfile ${pinned:-none}, image ${rev:-none}"
  fi
  check "gems are installed in the image" in_image bundle check
  check "compiled assets are in the image" in_image sh -c 'ls public/dist/webpack-dev/*.js >/dev/null'
  check "node modules were left out of the image" in_image sh -c '! find /canvas -name node_modules -type d -print -quit | grep -q .'

  # No secrets baked in: no .env files, and no credential-looking variables
  local found
  found="$(in_image sh -c 'find / -xdev \( -name .env -o -name "*.env" -o -name .env.local \) -not -path "/proc/*" 2>/dev/null' | tr -d '\r')"
  if [ -z "$found" ]; then pass "no .env files in the image"; else fail "no .env files in the image" "$found"; fi
  local image
  image="$(dc config --images 2>/dev/null | grep -m1 canvas)"
  found="$(docker image inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$image" 2>/dev/null \
    | grep -iE 'password|secret|token|_key=' || true)"
  if [ -z "$found" ]; then pass "no credentials in the image's environment"; else fail "no credentials in the image's environment" "$found"; fi
  # The build's DB_PASSWORD placeholder is set inline in the build stage only
  if docker image inspect "$image" >/dev/null 2>&1 \
    && ! { docker image inspect "$image"; docker history --no-trunc "$image"; } 2>/dev/null | grep -q DB_PASSWORD; then
    pass "DB_PASSWORD is not in the image's config or history"
  else
    fail "DB_PASSWORD is not in the image's config or history"
  fi
}

runtime_tests() {
  section "Runtime: running stack"

  local svc
  for svc in web jobs db redis heygen; do
    if [ "$(dc ps --status running --services 2>/dev/null | grep -cx "$svc")" = 1 ]; then
      pass "$svc is running"
    else
      fail "$svc is running"
    fi
  done
  check "db is healthy" sh -c "docker compose ps db --format '{{.Health}}' | grep -qx healthy"

  # SWM-145: the container's own healthcheck, and its /health from this machine
  check "heygen is healthy" sh -c "docker compose ps heygen --format '{{.Health}}' | grep -qx healthy"
  local heygen_addr heygen_code
  heygen_addr="$(dc port heygen 8080 2>/dev/null)"
  heygen_code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "http://$heygen_addr/health")"
  if [[ "$heygen_addr" == 127.0.0.1:* ]] && [ "$heygen_code" = 200 ]; then
    pass "heygen answers /health on this machine only ($heygen_addr)"
  else
    fail "heygen answers /health on this machine only" "HTTP $heygen_code at ${heygen_addr:-no published port}"
  fi

  local db_port
  db_port="$(dc port db 5432 2>/dev/null)"
  if [ "$SMOKE_TARGET" = staging ]; then
    # Staging publishes no db or redis port at all (docker-compose.cloud.yml)
    # `docker compose port` prints ":0" (or nothing) for a port with no host binding
    local redis_port
    redis_port="$(dc port redis 6379 2>/dev/null)"
    if [[ ! "$db_port" =~ :[1-9][0-9]*$ ]] && [[ ! "$redis_port" =~ :[1-9][0-9]*$ ]]; then
      pass "db and redis publish no host port (staging)"
    else
      fail "db and redis publish no host port (staging)" "db: ${db_port:-none}, redis: ${redis_port:-none}"
    fi
  elif [[ "$db_port" == 127.0.0.1:* ]] && nc -z 127.0.0.1 "${db_port##*:}" 2>/dev/null; then
    pass "db reachable from host on localhost only ($db_port)"
  else
    fail "db reachable from host on localhost only" "got: ${db_port:-not published}"
  fi

  local pinned rev
  pinned="$(sed -n 's/^ARG CANVAS_REF=//p' Dockerfile)"
  rev="$(dc exec -T web cat /data/.migrated_ref 2>/dev/null | tr -d '\r')"
  if [ -n "$pinned" ] && [ "$rev" = "$pinned" ]; then
    pass "database is set up for the pinned Canvas commit (${pinned:0:7})"
  else
    fail "database is set up for the pinned Canvas commit" "pinned ${pinned:-none}, got ${rev:-none}"
  fi

  check "first-run DB setup flag present" dc exec -T web test -f /data/.db_setup_complete
  check "redis.yml points at the redis service" dc exec -T web grep -q 'redis://redis:6379' config/redis.yml
  for svc in web jobs; do
    check "$svc stores uploads on their own volume" dc exec -T "$svc" sh -c "awk '\$5 == \"/canvas/tmp/files\"' /proc/self/mountinfo | grep -q ."
  done

  local code
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 30 "$CANVAS_URL/login/canvas")"
  if [ "$code" = 200 ]; then pass "web serves /login/canvas (200)"; else fail "web serves /login/canvas (200)" "got HTTP $code"; fi

  # SWM-201: a made-up course id. Staging (SHOW_PRODUCTION_ERRORS=true) must
  # answer with the generic error page; local keeps the detailed one.
  local resp err_code leaks
  resp="$(curl -s -m 60 -w '\n%{http_code}' "$CANVAS_URL/courses/987654321" || true)"
  err_code="${resp##*$'\n'}"; resp="${resp%$'\n'*}"
  leaks="$(grep -ciE 'backtrace|stack trace|application trace|full trace|rails\.root|recordnotfound|\.rb:[0-9]' <<<"$resp" || true)"
  if [ "$SMOKE_TARGET" = staging ]; then
    if [[ "$err_code" =~ ^[45] ]] && [ -n "$resp" ] && [ "$leaks" = 0 ]; then
      pass "unknown course shows the generic error page (HTTP $err_code, 0 trace lines)"
    else
      fail "unknown course shows the generic error page" "HTTP $err_code, ${#resp} bytes, $leaks trace lines"
    fi
  elif [ "${leaks:-0}" -gt 0 ]; then
    pass "unknown course shows the detailed error page locally (HTTP $err_code)"
  else
    fail "unknown course shows the detailed error page locally" "HTTP $err_code, ${#resp} bytes, no trace lines"
  fi

  local status_out
  status_out="$(STATUS_LOG="$(mktemp)" tests/local/status.sh 2>&1)"
  if [ $? -eq 0 ] && grep -q '^Overall: OK' <<<"$status_out"; then
    pass "./start.sh --status reports OK"
  else
    fail "./start.sh --status reports OK" "$(grep '^Overall:' <<<"$status_out")"
  fi
  # SWM-146: heygen's rows in the Services and the footprint (CPU, memory) tables
  if grep -Eq '^heygen +running +healthy' <<<"$status_out" && grep -Eq 'heygen-[0-9]+ +[0-9.]+% .*MiB' <<<"$status_out"; then
    pass "--status lists heygen as healthy, with its CPU and memory"
  else
    fail "--status lists heygen as healthy, with its CPU and memory" "$(grep heygen <<<"$status_out" | head -3)"
  fi

  if dc exec -T jobs bundle plugin list 2>/dev/null | grep -q bundler-multilock; then
    pass "jobs container sees bundler-multilock plugin"
  else
    fail "jobs container sees bundler-multilock plugin"
  fi

  # One Rails boot for the cache check and the job enqueue
  local out job_id
  out="$(rails_runner '
    Rails.cache.write("starwithme-smoke", "ok")
    puts "CACHE=#{Rails.cache.class.name}:#{Rails.cache.read("starwithme-smoke")}"
    Rails.cache.delete("starwithme-smoke")
    job = Delayed::Job.enqueue(Delayed::PerformableMethod.new(Kernel, :sleep, args: [0]))
    puts "JOB=#{job.id}"
  ')"

  if grep -q '^CACHE=ActiveSupport::Cache::RedisCacheStore:ok' <<<"$out"; then
    pass "Rails cache is Redis and round-trips"
  else
    fail "Rails cache is Redis and round-trips" "$(grep '^CACHE=' <<<"$out")"
  fi

  job_id="$(sed -n 's/^JOB=\([0-9]*\).*/\1/p' <<<"$out")"
  if [ -z "$job_id" ]; then
    fail "jobs worker completes an enqueued job" "could not enqueue a job"
    return
  fi

  # Capture logs before grepping: grep -q exiting early would SIGPIPE docker under pipefail
  local waited=0 logs=""
  while :; do
    logs="$(dc logs --no-log-prefix jobs 2>/dev/null)"
    grep -q "Completed .*(id=$job_id)" <<<"$logs" && break
    [ "$waited" -ge "$JOB_TIMEOUT" ] && break
    sleep 2; waited=$((waited + 2))
  done
  if grep -q "Completed .*(id=$job_id)" <<<"$logs"; then
    pass "jobs worker completes an enqueued job (id=$job_id, ${waited}s)"
  else
    fail "jobs worker completes an enqueued job" "job $job_id not completed within ${JOB_TIMEOUT}s"
  fi
}

case "${1:-all}" in
  static) static_tests ;;
  image) image_tests ;;
  runtime) runtime_tests ;;
  all) static_tests; image_tests; runtime_tests ;;
  *) echo "usage: $0 [static|image|runtime|all]"; exit 2 ;;
esac

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
