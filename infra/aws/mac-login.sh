#!/usr/bin/env bash
# Sign the AWS command line in on your Mac, as yourself, through the same page
# as the browser (SWM-306). Run it again when a command says the login expired:
#
#   bash <(curl -fsSL <raw URL>) <12-digit account number>
#
# Makes the profile "swm" and opens the browser, where you sign in and allow it.
# No permanent key is made: the login ends by itself after some hours.
set -euo pipefail

PROFILE=swm START_URL=https://starwithme.awsapps.com/start ROLE=${ROLE:-AdministratorAccess} REGION=us-east-2
die() { echo "$*" >&2; exit 1; }
trap 'echo "Stopped by a problem on line $LINENO." >&2' ERR

[[ $# = 1 && "$1" =~ ^[0-9]{12}$ ]] || die "Usage: mac-login.sh <12-digit account number>"
if ! command -v aws >/dev/null; then
  command -v brew >/dev/null || die "Needs the AWS command line, and Homebrew isn't here to install it."
  echo "== Installing the AWS command line (a few minutes)"; brew install -q awscli >/dev/null
fi
[[ "$(aws --version 2>&1)" == aws-cli/2* ]] || die "Needs version 2 of the AWS command line. Run: brew install awscli"

set_() { aws configure set "$1" "$2" --profile "$PROFILE"; }
set_ sso_start_url "$START_URL"; set_ sso_region "$REGION"
set_ sso_account_id "$1"; set_ sso_role_name "$ROLE"
set_ region "$REGION"; set_ output json

echo "== Your browser opens now. Sign in, then click Allow."
aws sso login --profile "$PROFILE" || die "The sign-in did not finish. Run this again."
who=$(aws sts get-caller-identity --profile "$PROFILE" --query Arn --output text) || die "Signed in, but AWS gives no access to account $1 as $ROLE."
echo "== Signed in as ${who##*/} ($ROLE). Add --profile $PROFILE to aws commands."
