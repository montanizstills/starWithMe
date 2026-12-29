#!/usr/bin/env bash
# Run the Canvas API tests, a Postman collection (SWM-190).
#
#   tools/postman/run.sh local      # the stack ./start.sh --local runs
#   tools/postman/run.sh staging    # CANVAS_URL and both tokens from the environment
#   tools/postman/run.sh ci         # what deploy-test runs; same as local
#
# Runs postman/canvas-api.postman_collection.json with Newman, Postman's
# open-source runner: no Postman login, no paid plan. Exits non-zero when any
# check fails. The JUnit report is postman/results/junit.xml.
#
# Tokens (never printed, never on a command line):
#   CANVAS_API_TOKEN         the site admin's. Locally from .env, where
#                            tools/apply-example-course.sh puts it.
#   TEST_STUDENT_API_TOKEN   the test student's. Locally this script makes it
#                            and keeps it in .env.
#
# Exit codes: 0 all checks passed; 1 a check failed; 2 not ready to run.
# Runs on macOS's bash 3.2 too.
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 2

NEWMAN_VERSION=6.2.3
STUDENT_LOGIN=ex-pw-101-student   # courses/example-playwright-browser-use/course.yml
stop() { echo "postman: $*" >&2; exit 2; }
from_env_file() { sed -n "s/^$1=//p" .env | tail -1; }

target="${1:-}"
case "$target" in
  local|ci|staging) ;;
  *) echo "usage: tools/postman/run.sh <local|staging>" >&2; exit 2 ;;
esac
command -v jq >/dev/null || stop "jq is not installed."
command -v npx >/dev/null || stop "Node.js is not installed (https://nodejs.org)."

if [ "$target" = staging ]; then
  for name in CANVAS_URL CANVAS_API_TOKEN TEST_STUDENT_API_TOKEN; do
    [ -n "${!name:-}" ] || stop "set $name for staging first."
  done
  url="$CANVAS_URL" admin_token="$CANVAS_API_TOKEN" student_token="$TEST_STUDENT_API_TOKEN"
else
  url=http://localhost:3000
  [ -f .env ] || stop "no .env here. Start the stack first: ./start.sh --local"
fi
url="${url%/}"

[ "$(curl -s -o /dev/null -m 15 -w '%{http_code}' "$url/health_check")" = 200 ] \
  || stop "Canvas is not answering at $url."

if [ "$target" != staging ]; then
  admin_token="$(from_env_file CANVAS_API_TOKEN)"
  [ -n "$admin_token" ] || stop "no CANVAS_API_TOKEN in .env. Run tools/apply-example-course.sh first."

  # Make the student's token when there is none, or Canvas no longer takes it
  student_token="$(from_env_file TEST_STUDENT_API_TOKEN)"
  code=none
  if [ -n "$student_token" ]; then
    code="$(printf 'header = "Authorization: Bearer %s"\n' "$student_token" \
      | curl -s -o /dev/null -m 60 -w '%{http_code}' -K - "$url/api/v1/users/self")"
  fi
  if [ "$code" != 200 ]; then
    echo "postman: making an API token for the test student (written to .env, not shown)."
    student_token="$(docker compose exec -T -e TOKEN_PURPOSE="starWithMe Postman tests" \
      -e TOKEN_LOGIN="$STUDENT_LOGIN" web bundle exec rails runner "$(cat tools/canvas-token.rb)" \
      2>/dev/null </dev/null | sed -n 's/^TOKEN=//p' | tail -1)"
    [ -n "$student_token" ] || stop "could not make a token for $STUDENT_LOGIN. Is the example course applied? Run tools/apply-example-course.sh."
    tmp="$(mktemp .env.postman.XXXXXX)" || stop "could not write next to .env."
    { grep -v '^TEST_STUDENT_API_TOKEN=' .env; printf 'TEST_STUDENT_API_TOKEN=%s\n' "$student_token"; } > "$tmp" \
      && mv "$tmp" .env || { rm -f "$tmp"; stop "could not update .env."; }
  fi
fi

# The committed environment plus the real values, in a private temp folder.
# jq reads the values from its environment, so no command line shows them.
umask 077
work="$(mktemp -d)" || stop "could not make a temp folder."
trap 'rm -rf "$work"' EXIT
BASE_URL="$url" ADMIN_TOKEN="$admin_token" STUDENT_TOKEN="$student_token" jq '
  {baseUrl: env.BASE_URL, adminToken: env.ADMIN_TOKEN, studentToken: env.STUDENT_TOKEN} as $v
  | .values |= map(.value = $v[.key])' \
  "postman/environments/$target.postman_environment.json" > "$work/environment.json" \
  || stop "could not read postman/environments/$target.postman_environment.json."
unset CANVAS_API_TOKEN TEST_STUDENT_API_TOKEN

rm -rf postman/results
npx --yes "newman@$NEWMAN_VERSION" run postman/canvas-api.postman_collection.json \
  --environment "$work/environment.json" --timeout-request 60000 \
  --reporters cli,junit --reporter-junit-export postman/results/junit.xml
rc=$?
[ -f postman/results/junit.xml ] || stop "Newman did not run (exit $rc)."
echo "Report: postman/results/junit.xml"
[ "$rc" = 0 ] || exit 1
