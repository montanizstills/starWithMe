#!/usr/bin/env bash
# Quick-tier check of the encrypted off-VM backup (SWM-257): the real commands,
# the real AWS CLI and the real bucket template, against a stand-in for S3
# (tests/infra/fake_aws.py) and a stand-in Canvas. No AWS account, no money.
#
#   VENV=<venv with tests/infra/requirements.txt> tests/local/offsite-backup.test.sh
#
# Works in a copy of the repo; it never touches the stack you use. deploy-test.yml
# covers backup and restore with the real Canvas (SWM-213).
set -uo pipefail
VENV=$(cd "${VENV:?a venv with tests/infra/requirements.txt}" && pwd)
command -v age >/dev/null || { echo "needs age"; exit 2; }
PROJECT=swm-offsitetest WEB_PORT=3290 DB_PORT=5590 HEYGEN_PORT=8290
export DRILL_PORT=3291 DRILL_DB_PORT=5591 DRILL_HEYGEN_PORT=8291
AWS_PORT=5690 fake=""
also_finish() { [ -z "$fake" ] || kill "$fake" 2>/dev/null; }
# shellcheck source=tests/local/stand-in-stack.sh
. "$(dirname "$0")/stand-in-stack.sh"

(umask 077; exec "$VENV/bin/python" "$ROOT/tests/infra/fake_aws.py" "$AWS_PORT" "$work" > "$work/fake_aws.log" 2>&1) & fake=$!
export BACKUP_S3_ENDPOINT=http://127.0.0.1:$AWS_PORT
STATUS_LOG="$work/status.log"; export STATUS_LOG
status() { run ./start.sh --status; }

docker compose up -d --wait > "$work/out" 2>&1 || { cat "$work/out"; exit 1; }
sql "create table users(id serial primary key, name text); insert into users(name) values ('Ana Student');
  create table pseudonyms(id int); create table courses(id int); create table enrollments(id int);
  create table submissions(id int); create table quiz_submissions(id int); create table delayed_jobs(id int, locked_by text, locked_at timestamp, run_at timestamp);
  create table failed_jobs(id int); create table attachments(id bigint, context_type text, root_attachment_id bigint);"
docker compose exec -T web sh -c 'printf essay-text > /canvas/tmp/files/essay.txt' </dev/null
for _ in $(seq 60); do { [ -f "$work/aws.env" ] || ! kill -0 "$fake" 2>/dev/null; } && break; sleep 0.5; done
[ -f "$work/aws.env" ] || { echo "the stand-in for AWS did not start:"; tail -20 "$work/fake_aws.log"; exit 1; }
bucket="" key_id="" key_secret=""
# shellcheck disable=SC1091
. "$work/aws.env"
age-keygen -o "$work/age.key" 2>/dev/null; public=$(age-keygen -y "$work/age.key"); private=$(grep AGE-SECRET-KEY "$work/age.key")

echo "before it is set up"
run ./start.sh --backup-offsite
t "--backup-offsite says what is missing" bash -c "[ $rc = 1 ] && grep -q 'BACKUP_S3_BUCKET is not set' '$work/out'"
t "and makes no backup" [ ! -e backups ]
status
t "--status is still OK on a machine that doesn't need it" bash -c "[ $rc = 0 ] && grep -q 'only staging needs it' '$work/out'"

echo "setup on the VM"
# sudo and systemctl are recorded, not run
mkdir "$work/bin" "$work/units"
# shellcheck disable=SC2016
printf '#!/bin/sh\n[ "$1" = systemctl ] && { echo "$*" >> %s/systemctl.log; exit 0; }\nexec "$@"\n' "$work" > "$work/bin/sudo"
printf '#!/bin/sh\nexit 0\n' > "$work/bin/systemctl"; chmod +x "$work/bin/"*
setup() { # setup <secret key> <args...>
  local typed=$1; shift
  printf '%s\n%s\n' "$key_id" "$typed" | PATH="$work/bin:$PATH" STAGING_DIR="$repo" UNITS="$work/units" infra/oci/setup-offsite-backup.sh "$@" > "$work/out" 2>&1; rc=$?
}
printf 'LAST_LINE=kept' >> .env
before=$(md5sum < .env)
setup "$key_secret" "$bucket" "$private"
t "refuses the private encryption key" bash -c "[ $rc = 1 ] && grep -q 'PRIVATE key' '$work/out'"
setup "not a key" "$bucket" "$public"
t "refuses a bad AWS key and leaves .env alone" bash -c "[ $rc = 1 ] && [ '$before' = \"\$(md5sum < .env)\" ]"
setup "$(printf 'A%.0s' {1..40})" "$bucket" "$public"
t "a key AWS rejects: no timer is started" bash -c "[ $rc = 1 ] && grep -q 'the timer was not started' '$work/out' && [ ! -e '$work/systemctl.log' ]"
setup "$key_secret" "$bucket" "$public"
t "with the right key: backs up, then starts the timer" bash -c "[ $rc = 0 ] && grep -q 'Off-VM backup done' '$work/out' && grep -q 'enable --now swm-backup.timer' '$work/systemctl.log'"
t ".env is private, has each setting once, and kept the rest" bash -c "[ \$(stat -c %a .env) = 600 ] && [ \$(grep -c ^BACKUP_ .env) = 4 ] && grep -qx LAST_LINE=kept .env"
t "the units are valid systemd files" bash -c "! grep -q @ '$work/units/swm-backup.timer' && ! grep -qE '@(USER|DIR)@' '$work/units/swm-backup.service' && systemd-analyze verify '$work/units/swm-backup.timer' '$work/units/swm-backup.service' && systemd-analyze calendar '*-*-* 08:17:00 UTC' >/dev/null"
{ cat "$work/out"; printf '%s\n' "$key_secret" > "$work/secrets"; } > "$work/setup.out"
t "the AWS key is never printed" bash -c "! grep -qFf '$work/secrets' '$work/setup.out'"

echo "what is in the bucket"
aws() { # as the VM's user
  AWS_ACCESS_KEY_ID=$key_id AWS_SECRET_ACCESS_KEY=$key_secret docker run --rm --network host -v "$work:/work" --user "$(id -u):$(id -g)" -e HOME=/tmp \
    -e AWS_ACCESS_KEY_ID -e AWS_SECRET_ACCESS_KEY -e AWS_ENDPOINT_URL="$BACKUP_S3_ENDPOINT" -e AWS_DEFAULT_REGION=us-east-2 amazon/aws-cli:2.44.9 "$@"
}
run ./start.sh --fetch-offsite --list
t "the first run makes a daily and a weekly copy" [ "$(awk '{print $5}' "$work/out" | sort | tr '\n' ' ')" = "daily weekly " ]
run aws s3 cp "s3://$bucket/daily/canvas-backup.tar.age" /work/copy.age
t "the copy is encrypted: no name or upload in it" bash -c "head -c 21 '$work/copy.age' | grep -q age-encryption.org && ! grep -qaE 'Ana Student|essay-text|manifest' '$work/copy.age'"

echo "the VM's user can add and read, nothing else"
denied() { run aws "$@"; [ "$rc" != 0 ] && grep -qiE 'AccessDenied|not authorized|Forbidden' "$work/out"; }
version=$("$VENV/bin/python" -c 'import sys; print(sys.stdin.read().split()[3])' < <(aws s3api list-object-versions --bucket "$bucket" --query 'Versions[0].[Key,Size,ETag,VersionId]' --output text))
t "can't delete a copy" denied s3api delete-object --bucket "$bucket" --key daily/canvas-backup.tar.age
t "can't delete an old version" denied s3api delete-object --bucket "$bucket" --key daily/canvas-backup.tar.age --version-id "$version"
t "can't change what the bucket keeps" denied s3api put-bucket-versioning --bucket "$bucket" --versioning-configuration Status=Suspended
t "can't write outside daily/ and weekly/" denied s3api put-object --bucket "$bucket" --key other.txt
t "can't look around the account" denied iam list-users

echo "the next nights"
sql "insert into users(name) values ('Ben')"
sleep 1; run ./start.sh --backup-offsite
t "the same week: a new daily copy, no new weekly one" bash -c "[ $rc = 0 ] && grep -q 'the daily copy' '$work/out' && ! grep -q 'the weekly copy' '$work/out'"
sleep 1; OFFSITE_NOW=$(($(date +%s) + 7 * 86400)) run ./start.sh --backup-offsite
t "a week later: a weekly copy too" bash -c "[ $rc = 0 ] && grep -q 'the weekly copy' '$work/out'"
run ./start.sh --fetch-offsite --list
t "older copies are still there (3 daily, 2 weekly)" [ "$(awk '{print $5}' "$work/out" | sort | uniq -c | tr -s ' \n' ' ')" = " 3 daily 2 weekly " ]
t "only the newest 2 stay on this machine" [ "$(ls -d backups/nightly/2*Z | wc -l)" = 2 ]
t "nothing unencrypted or half-done is left behind" [ -z "$(find backups/nightly -name '.upload-*' -o -name '.partial-*')" ]

echo "a late backup: a warning in --status, a failure only in --check-offsite"
check() { run ./start.sh --check-offsite; }
warned() { [ "$rc" = 0 ] && grep -q '^WARNING: ' "$work/out" && grep -q '^Overall: OK, 1 warning: Off-VM backup' "$work/out" && grep -q "$1" "$work/out"; }
status
clock='[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2} E[SD]T [(][0-9]{2}:[0-9]{2} UTC[)]'
t "--status shows the newest copy's time and age" bash -c "[ $rc = 0 ] && grep -qE 'Newest copy: $clock, 0h 0m old' '$work/out' && grep -q '^Overall: OK$' '$work/out'"
check
t "--check-offsite passes on a fresh copy" [ "$rc" = 0 ]
late=$(($(date +%s) + 27 * 3600))
OFFSITE_NOW=$late status
t "27 hours old: --status warns and stays OK" warned '27 hours old'
OFFSITE_NOW=$late check
t "27 hours old: --check-offsite fails" bash -c "[ $rc = 1 ] && grep -qE '27 hours old .*made $clock' '$work/out'"
t "the time is on a 24-hour clock, in Eastern time and UTC, winter and summer" bash -c ". tools/lib/stack.sh; . tools/lib/offsite.sh
  [ \"\$(offsite_when 1798791480)\" = '2027-01-01 03:18 EST (08:18 UTC)' ] && [ \"\$(offsite_when 1814476680)\" = '2027-07-01 17:18 EDT (21:18 UTC)' ]"
BACKUP_S3_ENDPOINT=http://127.0.0.1:1 AWS_MAX_ATTEMPTS=1 status
t "S3 can't be reached: --status warns and stays OK" warned 'their age is unknown'
BACKUP_S3_ENDPOINT=http://127.0.0.1:1 AWS_MAX_ATTEMPTS=1 check
t "S3 can't be reached: --check-offsite fails" [ "$rc" = 1 ]

echo "getting it back"
fetch() { printf '%s\n' "$1" | ./start.sh --fetch-offsite "${@:2}" > "$work/out" 2>&1; rc=$?; }
age-keygen -o "$work/other.key" 2>/dev/null
fetch "$(grep AGE-SECRET-KEY "$work/other.key")"
t "another key can't open it" bash -c "[ $rc = 1 ] && grep -q 'does not open the copy' '$work/out' && ! ls -d backups/2*Z 2>/dev/null"
fetch "$private" 99
t "a number that isn't in the list is refused" bash -c "[ $rc = 1 ] && grep -q 'no copy number 99' '$work/out'"
fetch "$private" 5
first=$(ls -d backups/2*Z 2>/dev/null | head -1)
t "the oldest copy comes back, from before Ben" bash -c "[ $rc = 0 ] && [ \"\$(jq .counts.users '$first/manifest.json')\" = 1 ]"
fetch "$(cat "$work/age.key")"  # the whole key file, as a tool would pipe it in
newest=$(ls -d backups/2*Z | tail -1)
t "the newest copy comes back, with Ben" bash -c "[ $rc = 0 ] && [ \"\$(jq .counts.users '$newest/manifest.json')\" = 2 ]"
t "the private key is not printed or saved" bash -c "! grep -qF '$private' '$work/out' && ! grep -rqF '$private' ."
run ./start.sh --restore-drill "$newest" --no-smoke
t "a restore drill from the S3 copy passes" bash -c "[ $rc = 0 ] && grep -q 'DRILL PASSED' '$work/out'"
docker compose down -v >/dev/null 2>&1
run ./start.sh --restore "$newest" --no-smoke
t "an empty machine is restored from it" bash -c "[ $rc = 0 ]"
t "the students and their upload are back" [ "$(sql "select string_agg(name, '|' order by id) from users"):$(files)" = "Ana Student|Ben:essay-text" ]

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
