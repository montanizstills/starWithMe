#!/usr/bin/env bash
# Who can sign in to StarWithMe's AWS account, and what they may do (SWM-311).
# Run it in AWS CloudShell, signed in as your everyday admin login (not root):
#
#   bash <(curl -fsSL <raw URL>) check                                           is access as written down? fails if not
#   bash <(curl -fsSL <raw URL>) list
#   bash <(curl -fsSL <raw URL>) groups [--dry-run]                              make the groups in groups.json
#   bash <(curl -fsSL <raw URL>) add jane.doe --group swm-developers [--dry-run]
#   bash <(curl -fsSL <raw URL>) remove jane.doe [--group <name>] [--dry-run]
#
# It only downloads infra/aws/access/ and runs it with the sign-in you already
# have; no key is made or stored. REF=<branch> uses another branch.
set -euo pipefail

RAW=https://raw.githubusercontent.com/montanizstills/starWithMe/${REF:-dev}/infra/aws/access
case "${1:-}" in
  check) shift; script=check.py ;;
  groups) shift; script=groups.py ;;
  list|add|remove) script=people.py ;;
  *) echo "Usage: access.sh check | list | groups | add <first.last> --group <name> | remove <first.last>  [--dry-run]" >&2; exit 2 ;;
esac

python3 -c 'import boto3' 2>/dev/null || { echo "Run this in AWS CloudShell, which has the AWS SDK for Python." >&2; exit 1; }
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
for f in identity_center.py groups.py people.py check.py groups.json; do
  curl -fsSL "$RAW/$f" -o "$tmp/$f" || { echo "Could not download $f from ${REF:-dev}." >&2; exit 1; }
done
python3 "$tmp/$script" "$@"
