#!/usr/bin/env bash
# Quick-tier check for ./start.sh --backup, --restore and --restore-drill
# (SWM-213). Real Postgres, Redis and volumes, with a tiny stand-in for the
# Canvas image, so it needs Docker but takes about a minute. deploy-test.yml
# runs the same commands against the real Canvas.
#
#   tests/local/backup-restore.test.sh
#
# Works in a copy of the repo with its own project (swm-brtest), ports and
# volumes; it never touches the stack you use.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL + 1)); echo "  FAIL $1"; sed 's/^/       | /' "$work/out" | tail -15; }
t() { local name=$1; shift; if "$@"; then ok "$name"; else bad "$name"; fi; }

for c in docker jq script curl; do command -v "$c" >/dev/null || { echo "needs $c"; exit 2; }; done
work=$(mktemp -d); touch "$work/out"
repo="$work/repo"
unset COMPOSE_FILE CANVAS_IMAGE
export COMPOSE_PROJECT_NAME=swm-brtest COMPOSE_FILE=docker-compose.yml:test.yml
export CANVAS_URL=http://localhost:3190 DRILL_PORT=3191 DRILL_DB_PORT=5491 DRILL_HEYGEN_PORT=8191
IMAGE=swm-canvas-stub:test
finish() {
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
cp -R "$ROOT/start.sh" "$ROOT/Dockerfile" "$ROOT/tools" "$ROOT"/docker-compose*.yml "$repo/"
ref=$(sed -n 's/^ARG CANVAS_REF=//p' "$repo/Dockerfile")
secret() { od -An -N16 -tx1 /dev/urandom | tr -d ' \n'; }
{ echo "POSTGRES_PASSWORD=$(secret)"; echo "CANVAS_ADMIN_EMAIL=t@example.test"; echo "CANVAS_ADMIN_PASSWORD=$(secret)"
  echo "CANVAS_API_TOKEN=$(secret)"; echo "CANVAS_IMAGE=$IMAGE"; echo "DB_HOST_PORT=5490"
  # heygen-service keeps no data, so any small image can stand in for it here
  echo "HEYGEN_IMAGE=redis:7-alpine"; echo "HEYGEN_HOST_PORT=8190"; } > "$repo/.env"
printf 'services:\n  web:\n    ports: !override ["127.0.0.1:3190:3000"]\n' > "$repo/test.yml"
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
confirm() { # confirm <typed answer> <command>: the command at a real terminal
  printf '%s\n' "$1" | script -qec "$2" /dev/null > "$work/out" 2>&1; rc=$?
}

run docker compose up -d --wait
t "test stack starts" [ "$rc" = 0 ]
sql "create extension pg_trgm; create role canvas_readonly_user;
  create table users(id serial primary key, name text); grant select on users to canvas_readonly_user;
  create table pseudonyms(id int); create table courses(id int); create table enrollments(id int);
  create table submissions(id int); create table quiz_submissions(id int, score int); create table attachments(id bigint, context_type text, root_attachment_id bigint);
  insert into attachments values (1, 'Assignment', null), (1234567, 'SisBatch', null), (1234568, 'SisBatch', 1234567);
  create table delayed_jobs(id int, locked_by text, locked_at timestamp);
  insert into users(name) values ('Ana'), (E'two\nlines \\\\. and\ttab'), ('Zoë');
  insert into quiz_submissions values (1, 100);
  insert into delayed_jobs values (1, 'dead-worker:1', now()), (2, 'on hold', now()), (3, null, null);"
docker compose exec -T web sh -c 'mkdir -p /canvas/tmp/files/0001 && printf essay > "/canvas/tmp/files/0001/my essay.txt" && printf dot > /canvas/tmp/files/.hidden' </dev/null
# What `courses apply` leaves behind: an import file with a password from .env
sed -n 's/^CANVAS_ADMIN_PASSWORD=//p' .env | docker compose exec -T web sh -c 'mkdir -p /canvas/tmp/files/0123/4567 && cat > /canvas/tmp/files/0123/4567/users.csv'

echo "backup"
run ./start.sh --backup
t "exits 0" [ "$rc" = 0 ]
b=$(ls -d backups/2*Z | tail -1); m="$b/manifest.json"
t "one folder: dump, uploads, manifest" [ "$(ls "$b" | tr '\n' ' ')" = "canvas.dump manifest.json uploads.tar.gz " ]
t "manifest has the Canvas commit and Postgres version" jq -e --arg r "$ref" '.canvas_ref == $r and (.postgres_version | startswith("16."))' "$m" -r
t "manifest counts rows, odd text included" [ "$(jq -c '[.counts.users, .counts.quiz_submissions, .counts.courses]' "$m")" = "[3,1,0]" ]
t "manifest sizes match" [ "$(jq '.files["canvas.dump"].bytes' "$m")" = "$(wc -c < "$b/canvas.dump" | tr -d ' ')" ]
t "backup is private (0700)" [ "$(stat -c %a "$b" 2>/dev/null || stat -f %Lp "$b")" = 700 ]
t "the stack kept running" [ "$(docker compose ps web --status running -q | wc -l)" = 1 ]
sed -n 's/^\(POSTGRES_PASSWORD\|CANVAS_ADMIN_PASSWORD\|CANVAS_API_TOKEN\)=//p' .env > "$work/secrets"
{ docker compose exec -T db pg_restore -f - < "$b/canvas.dump"; gzip -dc "$b/uploads.tar.gz"; cat "$m" "$work/out"; } > "$work/plain"
t "SIS import files are left out" bash -c "! tar -tzf '$b/uploads.tar.gz' | grep -q 0123/4567"
t "no .env value in the backup or the output" bash -c "[ \$(wc -l < '$work/secrets') = 3 ] && ! grep -qaFf '$work/secrets' '$work/plain'"

echo "backup: failures and pruning"
sql "alter table attachments rename to attachments_x"
run ./start.sh --backup
t "a failed backup exits non-zero and says why" bash -c "[ $rc != 0 ] && grep -q 'attachments' '$work/out'"
t "and leaves nothing behind" [ "$(ls -A backups | wc -l)" = 1 ]
sql "alter table attachments_x rename to attachments"
mkdir -p backups/20200101T000000Z backups/20200102T000000Z backups/my-notes
echo '{}' | tee backups/20200101T000000Z/manifest.json > backups/20200102T000000Z/manifest.json
sleep 1; run ./start.sh --backup --prune --keep 2
t "--prune --keep 2 keeps the newest 2 and other folders" bash -c "[ $rc = 0 ] && [ \$(ls -d backups/2*Z | wc -l) = 2 ] && [ -d '$b' ] && [ -d backups/my-notes ]"
run ./start.sh --backup --prune --keep 0
t "--keep 0 is refused" [ "$rc" = 2 ]

echo "restore: refuses before touching anything"
sql "insert into users(name) values ('Newer')"
run ./start.sh --restore "$b" --no-smoke
t "data without --force: exits 3" [ "$rc" = 3 ]
run ./start.sh --restore "$b" --no-smoke --force
t "--force without a terminal: exits 3" [ "$rc" = 3 ]
confirm no "./start.sh --restore $b --no-smoke --force"
t "--force, not confirmed: exits 3" [ "$rc" = 3 ]
cp -R "$b" "$work/broken"; printf x >> "$work/broken/canvas.dump"
run ./start.sh --restore "$work/broken" --no-smoke --force
t "damaged file: fails on the checksum" bash -c "[ $rc = 1 ] && grep -q 'does not match its checksum' '$work/out'"
cp -R "$b" "$work/oldref"; jq '.canvas_ref = ("a" * 40)' "$m" > "$work/oldref/manifest.json"
run ./start.sh --restore "$work/oldref" --no-smoke --force
t "other Canvas commit: stops and explains" bash -c "[ $rc = 1 ] && grep -q 'then upgrade' '$work/out'"
cp -R "$b" "$work/miscount"; jq '.counts.users = 9' "$m" > "$work/miscount/manifest.json"
confirm restore "./start.sh --restore $work/miscount --no-smoke --force"
t "row counts off: fails before the swap" bash -c "[ $rc != 0 ] && grep -q 'manifest says 9' '$work/out'"
t "current data is still there after all of these" [ "$(sql 'select count(*) from users')" = 4 ]
t "no half-restored database left" [ "$(sql "select count(*) from pg_database where datname = 'canvas_restoring'")" = 0 ]

echo "restore drill"
run ./start.sh --restore-drill "$b" --no-smoke
t "passes and prints the times" bash -c "[ $rc = 0 ] && grep -q 'DRILL PASSED' '$work/out' && grep -q 'Time to recover' '$work/out'"
t "real stack not touched" [ "$(sql 'select count(*) from users')" = 4 ]
t "drill stack removed" [ -z "$(docker volume ls -q --filter label=com.docker.compose.project=swm-drill)" ]

echo "restore over existing data"
docker compose exec -T web sh -c 'echo newer > /canvas/tmp/files/newer.txt' </dev/null
confirm restore "./start.sh --restore $b --no-smoke --force"
t "confirmed at a terminal: exits 0" [ "$rc" = 0 ]
t "newer rows and files are gone" [ "$(sql 'select count(*) from users'):$(files)" = "3:dotessay" ]

echo "restore on an empty machine"
docker compose down -v >/dev/null 2>&1
run ./start.sh --restore "$b" --no-smoke
t "exits 0 without --force" [ "$rc" = 0 ]
t "text survives exactly" [ "$(sql "select string_agg(name, '|' order by id) from users" | md5sum)" = "$(printf 'Ana|two\nlines \\. and\ttab|Zoë\n' | md5sum)" ]
t "Canvas's read-only role keeps its rights" [ "$(sql "select has_table_privilege('canvas_readonly_user', 'users', 'select')")" = t ]
t "quiz score survives" [ "$(sql 'select score from quiz_submissions')" = 100 ]
t "uploads survive" [ "$(files)" = dotessay ]
t "Canvas did not seed the restored database" docker compose exec -T web test ! -e /data/seeded
t "jobs of the dead worker are unlocked, held ones stay" [ "$(sql "select string_agg(coalesce(locked_by,'-'), ',' order by id) from delayed_jobs")" = "-,on hold,-" ]

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
