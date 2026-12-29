#!/usr/bin/env bash
# Quick checks on the committed Postman files (SWM-190); no Canvas needed.
#   tests/postman/static.sh
# The collection's checks themselves run in deploy-test, on a real Canvas.
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 2

COLLECTION=postman/canvas-api.postman_collection.json
COURSE=courses/example-playwright-browser-use
failed=0
check() { if [ "$2" = "$3" ]; then echo "PASS: $1"; else echo "FAIL: $1 (expected '$2', got '$3')"; failed=1; fi; }
variable() { jq -r --arg k "$1" '.variable[] | select(.key == $k) | .value' "$COLLECTION"; }

# Postman fills these in on export, so an exported file must not be committed as is
for target in local ci staging; do
  file="postman/environments/$target.postman_environment.json"
  check "$file has the three variables" "adminToken,baseUrl,studentToken" \
    "$(jq -r '[.values[].key] | sort | join(",")' "$file")"
  check "$file has no token values" "" \
    "$(jq -r '.values[] | select(.key != "baseUrl" and (.value // "") != "") | .key' "$file")"
done
check "staging's address is not in the repo" "" \
  "$(jq -r '.values[] | select(.key == "baseUrl") | .value' postman/environments/staging.postman_environment.json)"
# The one literal token is the made-up one that must be refused
check "the collection takes its tokens from variables" "not-a-real-token,{{adminToken}},{{studentToken}}" \
  "$(jq -r '[.. | .bearer? // empty | arrays | .[].value] | unique | join(",")' "$COLLECTION")"
check "every request has a check" "" \
  "$(jq -r '.item[].item[] | select(([.event[]?.script.exec[]] | join("\n") | contains("pm.test(")) | not) | .name' "$COLLECTION")"

# The names the collection looks for are the ones in the course files
check "course" "$(basename "$COURSE")" "$(variable courseSisId)"
check "student login" "$(sed -n 's/^ *login_id: *//p' $COURSE/course.yml)" "$(variable studentLogin)"
check "student SIS id" "$(sed -n 's/^ *- user_id: *//p' $COURSE/course.yml)" "$(variable studentSisId)"
check "quiz title" "$(sed -n 's/^title: *"\(.*\)"$/\1/p' $COURSE/*.quiz.yml)" "$(variable quizTitle)"
check "run.sh uses the same student" "STUDENT_LOGIN=$(variable studentLogin)" \
  "$(grep -o '^STUDENT_LOGIN=[^ ]*' tools/postman/run.sh)"
exit "$failed"
