#!/usr/bin/env bash
# Turn on the nightly off-VM backup (SWM-257). Run ON the staging VM, after
# infra/aws/deploy.sh backups made the bucket (steps: infra/aws/README.md):
#
#   bash <(curl -fsSL <raw URL>) <bucket name> <age public key>   set up, back up once, start the timer
#   bash <(curl -fsSL <raw URL>) off                              stop the timer (copies and settings stay)
#
# It asks for the AWS access key at hidden prompts and saves it in .env (mode
# 600). The private age key never belongs on this VM. The timer only starts
# after one real backup has reached the bucket. Safe to re-run.
set -euo pipefail

DIR="${STAGING_DIR:-$HOME/starWithMe}"
UNITS=${UNITS:-/etc/systemd/system}
die() { echo "$*" >&2; exit 1; }

if [ "${1:-}" = off ]; then
  sudo systemctl disable --now swm-backup.timer
  echo "== The nightly backup is off."
  exit 0
fi

bucket=${1:-} recipient=${2:-}
[[ "$bucket" =~ ^[a-z0-9][a-z0-9.-]{2,62}$ ]] && [ -n "$recipient" ] || die "Usage: setup-offsite-backup.sh <bucket name> <age public key> | off"
[[ "$recipient" != AGE-SECRET-KEY* ]] || die "That is the PRIVATE key. Keep it in Bitwarden only, and make a new pair, because this one is now in your shell history."
[[ "$recipient" =~ ^age1[a-z0-9]+$ ]] || die "The public key starts with age1."
cd "$DIR" 2>/dev/null || die "No $DIR. Run setup-staging-env.sh first."
[ -f .env ] || die "No .env in $DIR. Run setup-staging-env.sh first."
[ -x tools/backup-offsite.sh ] || die "This checkout is too old. Run first: staging.sh deploy dev"

for c in age jq; do
  command -v "$c" >/dev/null || { echo "== Installing $c"; sudo apt-get install -y -qq "$c" >/dev/null; }
done

read -rp "AWS access key ID: " key_id
read -rsp "AWS secret access key (not shown): " secret; echo
[[ "$key_id" =~ ^[A-Z0-9]{16,128}$ ]] || die "That doesn't look like an access key ID. Nothing was changed."
[[ "$secret" =~ ^[A-Za-z0-9/+=]{30,}$ ]] || die "That doesn't look like a secret access key. Nothing was changed."

echo "== Saving the settings in .env"
umask 077
new=$(mktemp "$DIR/.env.rotate.XXXXXX"); trap 'rm -f "$new"' EXIT
grep -vE '^BACKUP_(S3_BUCKET|AGE_RECIPIENT|AWS_ACCESS_KEY_ID|AWS_SECRET_ACCESS_KEY)=' .env > "$new" || true
# A last line without a newline would swallow the next setting
[ -z "$(tail -c1 "$new")" ] || echo >> "$new"
{
  echo "BACKUP_S3_BUCKET=$bucket"
  echo "BACKUP_AGE_RECIPIENT=$recipient"
  echo "BACKUP_AWS_ACCESS_KEY_ID=$key_id"
  echo "BACKUP_AWS_SECRET_ACCESS_KEY=$secret"
} >> "$new"
unset secret
mv "$new" .env

echo "== First backup, right now"
./start.sh --backup-offsite || die "The first backup failed, so the timer was not started. Fix the problem above and run this again."

echo "== Starting the nightly timer"
for u in swm-backup.service swm-backup.timer; do
  sed -e "s|@USER@|$(id -un)|g" -e "s|@DIR@|$DIR|g" "infra/oci/systemd/$u" | sudo tee "$UNITS/$u" >/dev/null
done
sudo systemctl daemon-reload
sudo systemctl enable --now swm-backup.timer
systemctl list-timers swm-backup.timer --no-pager || true
echo
echo "== Done. ./start.sh --status shows the age of the newest copy; the log is: journalctl -u swm-backup"
