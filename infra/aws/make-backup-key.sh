#!/usr/bin/env bash
# Make the key pair that locks the staging backups, and save the private half in
# Bitwarden Secrets Manager (SWM-304). Run it on your Mac, once:
#
#   bash <(curl -fsSL <raw URL>)
#
# Prints only the public half. Refuses to run twice, because a second key would
# not open the backups made with the first. Bitwarden's CLI takes a value only as
# an argument, so other programs on this Mac could see it for a moment.
set -euo pipefail

NAME=BACKUP_AGE_KEY PROJECT=${PROJECT:-swm-local} KEYCHAIN_ITEM=${KEYCHAIN_ITEM:-swm-bws}
die() { echo "$*" >&2; exit 1; }
trap 'echo "Stopped by a problem on line $LINENO." >&2' ERR

for c in age-keygen jq; do
  command -v "$c" >/dev/null && continue
  command -v brew >/dev/null || die "Needs $c, and Homebrew isn't here to install it."
  echo "== Installing $c"; brew install -q "${c%-keygen}" >/dev/null
done
command -v bws >/dev/null || die "Bitwarden's CLI isn't installed. Run: curl -fsSL https://bws.bitwarden.com/install | sh   Then open a new Terminal window."
BWS_ACCESS_TOKEN=${BWS_ACCESS_TOKEN:-$(security find-generic-password -s "$KEYCHAIN_ITEM" -w 2>/dev/null)} ||
  die "No Bitwarden access token in the Keychain ($KEYCHAIN_ITEM)."
export BWS_ACCESS_TOKEN

project=$(bws project list -o json | jq -r --arg n "$PROJECT" '.[] | select(.name == $n) | .id') ||
  die "Bitwarden didn't accept the access token."
[ -n "$project" ] || die "The access token can't see the project $PROJECT."
existing=$(bws secret list "$project" -o json | jq --arg n "$NAME" '[.[] | select(.key == $n)] | length') ||
  die "Could not read the secrets in $PROJECT. Nothing was made."
[ "$existing" = 0 ] || die "$NAME is already in $PROJECT. Nothing was changed."

# The classic kind of key. Since 1.4, age makes post-quantum ones by default,
# which the age on the VM (Ubuntu 24.04) can't lock with. Before 1.3 there is no -pq.
private=$( (age-keygen -pq=false 2>/dev/null || age-keygen 2>/dev/null) | grep '^AGE-SECRET-KEY-1') ||
  die "age-keygen did not make a key this script knows. Nothing was saved."
public=$(printf '%s\n' "$private" | age-keygen -y)
id=$(bws secret create "$NAME" "$private" "$project" --note "Opens the staging backups. Public half: $public" -o json | jq -er .id) ||
  die "Bitwarden did not save the key, so don't use it. Does the machine account have 'Can read, write' on $PROJECT?"
unset private

# What counts is that the saved copy works, so read it back
saved=$(bws secret get "$id" -o json | jq -r .value | age-keygen -y) || saved=""
[ "$saved" = "$public" ] || die "The copy in Bitwarden doesn't match. Delete $NAME there and run this again."

echo "== Saved in Bitwarden as $NAME (project $PROJECT), and read back to check it."
echo "== Now keep one copy outside Bitwarden, such as on paper. Without it, losing Bitwarden loses every backup."
echo "Public half, safe to share: $public"
