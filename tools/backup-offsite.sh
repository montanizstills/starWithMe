#!/usr/bin/env bash
# Back up, encrypt, and store the copy outside this machine (SWM-257):
#
#   ./start.sh --backup-offsite
#
# The nightly timer on staging runs this (infra/oci/setup-offsite-backup.sh).
# It makes a normal --backup in backups/nightly/ (the newest 2 stay on this
# machine), encrypts it with age, and uploads it to S3 as today's daily copy,
# and as a weekly copy too when the last one is a week old. The bucket keeps 7
# daily and 4 weekly copies (infra/aws/backup-storage.yml).
#
# Only the public half of the encryption key is on this machine, so neither it
# nor AWS can open the copies. The private half is in Bitwarden; without it the
# copies are useless. Read one back with ./start.sh --fetch-offsite.
#
# Prints no secrets. Exits 0 only when the copy is confirmed in the bucket.
set -euo pipefail
cd "$(dirname "$0")/.."
export PROG=backup-offsite
# shellcheck source=tools/lib/stack.sh
. tools/lib/stack.sh
# shellcheck source=tools/lib/offsite.sh
. tools/lib/offsite.sh
[ $# = 0 ] || { echo "Usage: ./start.sh --backup-offsite" >&2; exit 2; }

preflight
for name in BACKUP_S3_BUCKET BACKUP_AWS_ACCESS_KEY_ID BACKUP_AWS_SECRET_ACCESS_KEY BACKUP_AGE_RECIPIENT; do
  [ -n "$(env_get "$name")" ] || die "$name is not set in .env. See infra/aws/README.md."
done
command -v age >/dev/null || die "age is not installed (sudo apt-get install age, or brew install age)."
recipient=$(env_get BACKUP_AGE_RECIPIENT)
[[ "$recipient" =~ ^age1[a-z0-9]+$ ]] || die "BACKUP_AGE_RECIPIENT must be the public key, which starts with age1."

export BACKUP_DIR="${BACKUP_DIR:-backups}/nightly"
umask 077
mkdir -p "$BACKUP_DIR"
if command -v flock >/dev/null; then
  exec 9>"$BACKUP_DIR/.lock"
  flock -n 9 || die "another off-VM backup is still running."
fi

tools/backup.sh --prune --keep 2
src=$(list_backups | tail -1)
stamp=$(basename "$src")

work=$(mktemp -d "$(cd "$BACKUP_DIR" && pwd)/.upload-XXXXXX")
trap 'rm -rf "$work"' EXIT
trap 'exit 130' INT TERM
say "Encrypting"
tar -C "$BACKUP_DIR" -cf - "$stamp" | age -r "$recipient" -o "$work/$OFFSITE_FILE" || die "encrypting failed."
size=$(bytes "$work/$OFFSITE_FILE")

upload() { # upload <daily|weekly>
  say "Uploading the $1 copy ($size bytes)"
  aws_s3 "$work" s3 cp --only-show-errors "/work/$OFFSITE_FILE" "s3://$S3_BUCKET/$1/$OFFSITE_FILE" \
    || die "the upload failed. The backup is still on this machine: $src"
  local got
  got=$(aws_s3 "" s3api head-object --bucket "$S3_BUCKET" --key "$1/$OFFSITE_FILE" --query ContentLength --output text) \
    || die "could not check the uploaded copy."
  [ "$got" = "$size" ] || die "the uploaded copy has $got bytes instead of $size."
}
upload daily
# Half a day of slack, so a run that starts a little earlier still counts as a week
week=$(offsite_age weekly) || die "could not list the copies in the bucket."
if [ "$week" = none ] || [ "$week" -ge $((6 * 86400 + 43200)) ]; then upload weekly; fi

say "Off-VM backup done: $stamp"
