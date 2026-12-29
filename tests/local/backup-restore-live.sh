#!/usr/bin/env bash
# CI only (deploy-test.yml, SWM-213): the backup, the restore drill and a
# restore onto an empty machine, against the real Canvas. It DELETES the
# stack's volumes, so it refuses to run outside CI.
# Needs the example course applied (apply-first.json) and the student test done.
set -euo pipefail
cd "$(dirname "$0")/../.."
[ "${CI:-}" = true ] || { echo "This wipes the stack's data. It only runs in CI."; exit 2; }
fail() { echo "FAIL: $*"; exit 1; }
course=tools/courses/tests/fixtures/mini-course
[ -d courses/example-playwright-browser-use ] && course=courses/example-playwright-browser-use

echo "::group::Backup"
# An upload with known content, as a student submission would leave
docker compose exec -T web sh -c 'mkdir -p tmp/files/9999/0001 && echo swm-213-upload > tmp/files/9999/0001/essay.txt' </dev/null
./start.sh --backup
b=$(ls -d backups/2*Z | tail -1)
jq . "$b/manifest.json"
jq -e '.counts | .users >= 2 and .courses >= 1 and .enrollments >= 1 and .quiz_submissions >= 1' "$b/manifest.json" >/dev/null \
  || fail "the backup has no student, course or quiz result"
echo "::endgroup::"

echo "::group::No secrets in the backup"
umask 077; scratch=$(mktemp -d); trap 'rm -rf "$scratch"' EXIT
sed -n 's/^[A-Z_]*\(PASSWORD\|TOKEN\)=//p' .env > "$scratch/secrets"
[ "$(wc -l < "$scratch/secrets")" -ge 4 ] || fail "expected at least 4 secrets in .env to look for"
# leaks <dir>: files that hold a secret, zips opened (SIS imports are zips)
leaks() {
  grep -rlaFf "$scratch/secrets" "$1" || true
  find "$1" -type f -name '*.zip' | while IFS= read -r z; do
    if unzip -p "$z" 2>/dev/null | grep -caFf "$scratch/secrets" >/dev/null; then echo "$z"; fi
  done
}
mkdir "$scratch/live" "$scratch/backup"
docker compose exec -T web tar -C tmp/files -cf - . </dev/null | tar -C "$scratch/live" -xf -
tar -C "$scratch/backup" -xzf "$b/uploads.tar.gz"
docker compose exec -T db pg_restore -f - < "$b/canvas.dump" > "$scratch/backup/dump.sql"
cp "$b/manifest.json" "$scratch/backup/"
# The live uploads do hold the test student's password (the SIS import file),
# which shows that this search finds one when it is there
live=$(leaks "$scratch/live" | wc -l)
[ "$live" -ge 1 ] || fail "expected the SIS import file in the live uploads; is this check still looking in the right place?"
found=$(leaks "$scratch/backup" | sed "s|$scratch/||")
[ -z "$found" ] || fail "a secret is in the backup: $found"
echo "PASS: $live live file(s) hold a secret, none of them are in the backup"
rm -rf "$scratch"
echo "::endgroup::"

echo "::group::Restore drill, next to the running stack"
before=$(docker compose ps -q | sort)
./start.sh --restore-drill
[ "$(docker compose ps -q | sort)" = "$before" ] || fail "the drill changed the real stack"
echo "::endgroup::"

echo "::group::Restore onto an empty machine"
docker compose down -v
./start.sh --restore "$b"
[ "$(docker compose exec -T web cat tmp/files/9999/0001/essay.txt </dev/null)" = swm-213-upload ] || fail "the upload did not survive"
echo "::endgroup::"

echo "::group::The course and the test student survived"
CANVAS_API_TOKEN=$(sed -n 's/^CANVAS_API_TOKEN=//p' .env); TEST_STUDENT_PASSWORD=$(sed -n 's/^TEST_STUDENT_PASSWORD=//p' .env)
export CANVAS_API_TOKEN TEST_STUDENT_PASSWORD
tools/courses/.venv/bin/python tools/courses/tests/live_check.py "$course" apply-first.json
tools/courses/courses apply "$course" --target local > apply-restored.json
jq -e '.changes == []' apply-restored.json >/dev/null || fail "the restored course differs from git: $(jq -c .changes apply-restored.json)"
echo "PASS: applying the course again makes 0 changes"
echo "::endgroup::"
echo "Backup, drill and restore passed."
