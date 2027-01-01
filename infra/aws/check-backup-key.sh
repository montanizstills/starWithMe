#!/usr/bin/env bash
# Prove that the key in Bitwarden opens the staging backup stored in AWS, and
# that nothing in it is damaged (SWM-257). Run it on your Mac:
#
#   bash <(curl -fsSL <raw URL>)                                       downloads the newest copy (mac-login.sh first)
#   bash <(curl -fsSL <raw URL>) ~/Downloads/canvas-backup.tar.age     a copy you downloaded in the browser
#
# The key is not shown or saved, and the opened backup is never written to disk.
# This doesn't prove that Canvas starts from it: ./start.sh --restore-drill does.
set -euo pipefail

NAME=BACKUP_AGE_KEY PROJECT=${PROJECT:-swm-local} KEYCHAIN_ITEM=${KEYCHAIN_ITEM:-swm-bws}
AWS_PROFILE_NAME=${AWS_PROFILE_NAME:-swm} FILE=canvas-backup.tar.age
die() { echo "$*" >&2; exit 1; }
trap 'echo "Stopped by a problem on line $LINENO." >&2' ERR
sha() { if command -v shasum >/dev/null; then shasum -a 256; else sha256sum; fi | cut -d' ' -f1; }

[ $# -le 1 ] || die "Usage: check-backup-key.sh [downloaded file]"
for c in age jq; do
  command -v "$c" >/dev/null && continue
  command -v brew >/dev/null || die "Needs $c, and Homebrew isn't here to install it."
  echo "== Installing $c"; brew install -q "$c" >/dev/null
done
command -v bws >/dev/null || die "Bitwarden's CLI isn't installed. Run: curl -fsSL https://bws.bitwarden.com/install | sh   Then open a new Terminal window."

work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
if [ $# = 1 ]; then
  copy=$1
  [ -f "$copy" ] || die "There is no file $copy."
else
  command -v aws >/dev/null || die "The AWS command line isn't set up. Run mac-login.sh first, or give the file you downloaded in the browser."
  account=$(aws sts get-caller-identity --profile "$AWS_PROFILE_NAME" --query Account --output text 2>/dev/null) ||
    die "Not signed in to AWS, or the login expired. Run mac-login.sh, then this again."
  copy=$work/$FILE
  echo "== Downloading the newest copy"
  aws s3 cp --only-show-errors --profile "$AWS_PROFILE_NAME" "s3://swm-staging-backups-$account/daily/$FILE" "$copy" || die "The download failed."
fi

BWS_ACCESS_TOKEN=${BWS_ACCESS_TOKEN:-$(security find-generic-password -s "$KEYCHAIN_ITEM" -w 2>/dev/null)} ||
  die "No Bitwarden access token in the Keychain ($KEYCHAIN_ITEM)."
export BWS_ACCESS_TOKEN
project=$(bws project list -o json | jq -r --arg n "$PROJECT" '.[] | select(.name == $n) | .id') ||
  die "Bitwarden didn't accept the access token."
[ -n "$project" ] || die "The access token can't see the project $PROJECT."
key=$(bws secret list "$project" -o json | jq -er --arg n "$NAME" '.[] | select(.key == $n) | .value') ||
  die "Could not read $NAME from $PROJECT."

# printf is built into bash, so the key never shows up as a command's argument
unlock() { age -d -i <(printf '%s\n' "$key") "$copy"; }
echo "== Opening it with the key from Bitwarden"
files=$(unlock | tar -tf -) || die "This key does not open the copy, or the copy is damaged."
stamp=$(sed -n 's|^\([0-9]\{8\}T[0-9]\{6\}Z\)/manifest\.json$|\1|p' <<<"$files")
[ -n "$stamp" ] || die "The copy opened, but it doesn't hold a backup."
unlock | tar -xOf - "$stamp/manifest.json" > "$work/manifest.json"

echo "== Checking what is inside"
for f in canvas.dump uploads.tar.gz; do
  want=$(jq -er --arg f "$f" '.files[$f].sha256' "$work/manifest.json") || die "The backup's list of contents has no $f."
  got=$(unlock | tar -xOf - "$stamp/$f" | sha) || die "$f is missing from the copy."
  [ "$got" = "$want" ] || die "$f is damaged: it doesn't match the fingerprint made on the server."
  echo "   $f: intact"
done
unset key
jq -r '.counts | to_entries | map("\(.key) \(.value)") | "   Rows: " + join(", ")' "$work/manifest.json"
echo "== KEY WORKS. Backup $stamp opens and is intact."
echo "Fingerprint: $(sha < "$work/manifest.json")"
[ $# = 0 ] || echo "You can delete $copy now."
