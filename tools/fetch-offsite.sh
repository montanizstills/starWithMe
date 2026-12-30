#!/usr/bin/env bash
# Get an off-VM backup back, ready to restore (SWM-257):
#
#   ./start.sh --fetch-offsite --list   the copies in the bucket, newest first
#   ./start.sh --fetch-offsite          download and decrypt the newest one
#   ./start.sh --fetch-offsite 3        ...or number 3 of the list
#
# It asks for the private encryption key (Bitwarden, "SWM / staging backup key",
# the line that starts with AGE-SECRET-KEY-1). The key is not shown and not
# saved. A tool can pipe the key in instead (the whole age-keygen output is fine):
#
#   BWS_ACCESS_TOKEN=... bws secret get <id> | jq -r .value | ./start.sh --fetch-offsite
#
# The backup lands in backups/<timestamp>/, for --restore or
# --restore-drill. It needs the BACKUP_* values in .env, not a running stack.
set -euo pipefail
cd "$(dirname "$0")/.."
export PROG=fetch-offsite
# shellcheck source=tools/lib/stack.sh
. tools/lib/stack.sh
# shellcheck source=tools/lib/offsite.sh
. tools/lib/offsite.sh

list="" n=1
case "${1:-}" in
  "") ;;
  --list) list=1 ;;
  *) n=$1 ;;
esac
[[ $# -le 1 && "$n" =~ ^[1-9][0-9]*$ ]] || { echo "Usage: ./start.sh --fetch-offsite [--list | <number from the list>]" >&2; exit 2; }
command -v jq >/dev/null || die "jq is not installed."
docker info >/dev/null 2>&1 || die "Docker is not running."
[ -n "$S3_BUCKET" ] || die "BACKUP_S3_BUCKET is not set in .env. See infra/aws/README.md."

copies=$(offsite_list) || die "could not list the copies in the bucket."
[ -n "$copies" ] || die "there are no copies in the bucket."
if [ -n "$list" ]; then
  i=0
  while read -r epoch set size _; do
    i=$((i + 1))
    printf '%3d  %s  %-6s  %s bytes\n' "$i" "$(jq -rn --argjson t "$epoch" '$t | strftime("%Y-%m-%d %H:%M UTC")')" "$set" "$size"
  done <<<"$copies"
  exit 0
fi
command -v age >/dev/null || die "age is not installed (sudo apt-get install age, or brew install age)."
read -r _ set _ version <<<"$(sed -n "${n}p" <<<"$copies")"
[ -n "$version" ] || die "there is no copy number $n. See --list."

BACKUP_DIR=${BACKUP_DIR:-backups}
umask 077
mkdir -p "$BACKUP_DIR"
work=$(mktemp -d "$(cd "$BACKUP_DIR" && pwd)/.fetch-XXXXXX")
trap 'rm -rf "$work"' EXIT
trap 'exit 130' INT TERM

say "Downloading copy $n ($set)"
aws_s3 "$work" s3api get-object --bucket "$S3_BUCKET" --key "$set/$OFFSITE_FILE" --version-id "$version" "/work/$OFFSITE_FILE" >/dev/null \
  || die "the download failed."

if [ -t 0 ]; then
  printf 'Private key from Bitwarden (AGE-SECRET-KEY-1..., not shown): ' >&2
  IFS= read -rs key || true
  echo >&2
else
  key=$(grep -m1 '^AGE-SECRET-KEY-1') || true
fi
[[ "$key" == AGE-SECRET-KEY-1* ]] || die "that is not a private age key. Nothing was unpacked."
mkdir "$work/out"
# printf is built into bash, so the key never shows up as a command's argument
age -d -i <(printf '%s\n' "$key") -o "$work/backup.tar" "$work/$OFFSITE_FILE" || die "this key does not open the copy, or the copy is damaged."
unset key
tar -C "$work/out" -xf "$work/backup.tar" || die "the copy could not be unpacked."

stamp=$(ls "$work/out")
[[ "$stamp" =~ ^[0-9]{8}T[0-9]{6}Z$ ]] && [ -f "$work/out/$stamp/manifest.json" ] || die "the copy does not hold a backup."
dest="$BACKUP_DIR/$stamp"
[ ! -e "$dest" ] || die "$dest is already here."
mv "$work/out/$stamp" "$dest"
say "Ready: $dest"
echo "   Test it without touching the real stack: ./start.sh --restore-drill $dest"
echo "   Restore it: ./start.sh --restore $dest"
echo "   It holds student data. Delete it when you are done: rm -r $dest"
