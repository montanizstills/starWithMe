#!/usr/bin/env bash
# SWM-224 against a real Canvas: delete a course and add it again, refuse to
# delete courses made by hand, and bring every course back in line with git
# after an older database dump is restored. deploy-test runs this in CI.
#
# It replaces the stack's database with a dump it takes itself, so it only runs
# on a throwaway stack: CI, or THROWAWAY_STACK=1 when you know it is one.
# Needs the stack up, the example course applied, and CANVAS_API_TOKEN and
# TEST_STUDENT_PASSWORD in .env (tools/apply-example-course.sh does all that).
set -euo pipefail
cd "$(dirname "$0")/../.."

[ "${CI:-}" = true ] || [ "${THROWAWAY_STACK:-}" = 1 ] || {
  echo "This replaces the stack's database. Set THROWAWAY_STACK=1 only if you can lose it." >&2; exit 2; }

export CANVAS_URL=http://localhost:3000
COURSE=courses/example-playwright-browser-use
SIS="$(basename "$COURSE")"
courses=tools/courses/courses
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

step() { echo; echo "== $*"; }
fail() { echo "FAIL: $*"; exit 1; }
sql() { docker compose exec -T db psql -U canvas -d canvas_development -Atc "$1"; }
is() { # what, wanted, got
  [ "$2" = "$3" ] || fail "$1: wanted '$2', got '$3'"
  echo "PASS: $1: $3"
}
copies() { sql "select count(*) from courses where sis_source_id='$1' and workflow_state<>'deleted'"; }
summary() { jq -c "$1" "$2"; }
# Makes a course by hand through the API and prints its id. The token goes to
# curl on stdin, never on its command line.
by_hand() { # name [sis id]; Canvas answers 400 to an empty SIS id, so leave it out
  sed -n 's/^CANVAS_API_TOKEN=\(.*\)/header = "Authorization: Bearer \1"/p' .env |
    curl -fsS -K - "$CANVAS_URL/api/v1/accounts/1/courses" \
      --data-urlencode "course[name]=$1" ${2:+--data-urlencode "course[sis_course_id]=$2"} | jq -r .id
}
refused() { # folder name, course id
  local rc=0
  $courses delete "$1" --target local --yes || rc=$?
  is "delete $1 exit code" 4 "$rc"
  is "course $2 still there" 1 "$(sql "select count(*) from courses where id=$2 and workflow_state<>'deleted'")"
}

step "Inject, delete, inject again: one copy"
$courses apply "$COURSE" --target local > "$work/r.json"
is "copies after inject" 1 "$(copies "$SIS")"
$courses delete "$COURSE" --target local --yes
is "copies after delete" 0 "$(copies "$SIS")"
$courses apply "$COURSE" --target local > "$work/r.json"
summary '{course_id, changes, summary}' "$work/r.json"
is "copies after inject again" 1 "$(copies "$SIS")"
is "it is published" available "$(sql "select workflow_state from courses where sis_source_id='$SIS'")"
$courses apply "$COURSE" --target local > "$work/r.json"
is "changes on one more apply" 0 "$(jq '.changes | length' "$work/r.json")"

step "Delete refuses courses made by hand"
id="$(by_hand hand-made-no-sis)"  # assigned first, so a failed request stops the script
refused hand-made-no-sis "$id"
id="$(by_hand hand-made-with-sis hand-made-with-sis)"
refused hand-made-with-sis "$id"

step "Take a database dump, then move git and Canvas on"
docker compose exec -T db pg_dump -U canvas -Fc canvas_development > "$work/old.dump"
mkdir "$work/courses"
cp -R "$COURSE" tools/courses/tests/fixtures/mini-course "$work/courses/"
first="$(find "$work/courses/$SIS" -maxdepth 1 -name '001-*.md')"
printf '\nAdded after the dump was taken.\n' >> "$first"
$courses apply --all "$work/courses" --target local > "$work/r.json"
summary '[.courses[] | {course, changes: (.changes | length)}]' "$work/r.json"
new_text="select count(*) from wiki_pages p join courses c on c.id=p.context_id and p.context_type='Course' where c.sis_source_id='$SIS' and p.body like '%Added after the dump was taken%'"
is "edited lesson is in Canvas" 1 "$(sql "$new_text")"

step "Restore the older dump"
docker compose stop web jobs
docker compose exec -T db dropdb -U canvas --force canvas_development
docker compose exec -T db createdb -U canvas canvas_development
docker compose exec -T db pg_restore -U canvas -d canvas_development --exit-on-error < "$work/old.dump"
docker compose exec -T redis redis-cli flushall
docker compose up -d
for _ in $(seq 1 60); do
  [ "$(curl -s -o /dev/null -m 10 -w '%{http_code}' "$CANVAS_URL/health_check" || true)" = 200 ] && break
  sleep 5
done
is "edited lesson is gone" 0 "$(sql "$new_text")"
is "mini-course is gone" 0 "$(copies mini-course)"

step "courses apply --all brings every course up to date"
$courses apply --all "$work/courses" --target local > "$work/r.json"
summary '[.courses[] | {course, summary}]' "$work/r.json"
is "edited lesson is back" 1 "$(sql "$new_text")"
is "mini-course copies" 1 "$(copies mini-course)"
is "example course copies" 1 "$(copies "$SIS")"
$courses apply --all "$work/courses" --target local > "$work/r.json"
is "changes on a second --all" 0 "$(jq '[.courses[].changes[]] | length' "$work/r.json")"
echo; echo "All checks passed"
