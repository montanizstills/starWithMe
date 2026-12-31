#!/usr/bin/env bash
# Create or update StarWithMe's AWS setup. Run it in AWS CloudShell, signed in
# as your everyday admin login (not root):
#
#   bash <(curl -fsSL <raw URL>) budget  you@example.com [dollars]  monthly budget emails (default $1)
#   bash <(curl -fsSL <raw URL>) backups                            private bucket and user for staging backups (SWM-257)
#   bash <(curl -fsSL <raw URL>) videos  <github subject>           course video storage (SWM-278)
#   bash <(curl -fsSL <raw URL>) check                              what the backup bucket is set to
#
# Safe to re-run: each is a CloudFormation stack, and a second run only applies
# changes. It never makes, reads or prints a key. REF=<branch> uses the
# templates of another branch.
set -euo pipefail

REF=${REF:-dev}
RAW=https://raw.githubusercontent.com/montanizstills/starWithMe/$REF/infra/aws
# Ohio: close to the staging VM in Chicago. Budgets are account-wide and live in us-east-1.
REGION=${BACKUP_REGION:-us-east-2}

usage() { sed -n '5,8s/^# *//p' "${BASH_SOURCE[0]}" 2>/dev/null || true; echo "Usage: deploy.sh budget <email> [dollars] | backups | videos <github subject> | check"; exit 2; }
cmd=${1:-}; shift || true
case "$cmd" in budget|backups|videos|check) ;; *) usage ;; esac

command -v aws >/dev/null || { echo "Run this in AWS CloudShell." >&2; exit 1; }
who=$(aws sts get-caller-identity --query Arn --output text) || { echo "Not signed in to AWS." >&2; exit 1; }
if [[ "$who" == *:root ]]; then
  echo "You are signed in as the root user. Sign in with your everyday admin login instead." >&2; exit 1
fi

tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
stack() { # stack <region> <stack name> <template> [parameter overrides...]
  local region=$1 name=$2 template=$3; shift 3
  curl -fsSL "$RAW/$template" -o "$tmp/$template" || { echo "Could not download $template from $REF." >&2; exit 1; }
  local params=(); [ $# = 0 ] || params=(--parameter-overrides "$@")
  echo "== Creating or updating $name in $region"
  aws cloudformation deploy --region "$region" --stack-name "$name" --template-file "$tmp/$template" \
    --capabilities CAPABILITY_NAMED_IAM --no-fail-on-empty-changeset ${params[@]+"${params[@]}"}
  aws cloudformation describe-stacks --region "$region" --stack-name "$name" \
    --query 'Stacks[0].Outputs[].[OutputKey,OutputValue]' --output table
}

case "$cmd" in
  budget)
    [ -n "${1:-}" ] || usage
    stack us-east-1 swm-budget budget.yml "Email=$1" "MonthlyDollars=${2:-1}"
    echo "Emails go out at 50% spent and when the month is heading over 100%. It warns; it does not stop spending."
    ;;
  backups)
    stack "$REGION" swm-staging-backups backup-storage.yml
    ;;
  videos)
    [ -n "${1:-}" ] || usage
    stack "$REGION" swm-course-videos course-videos.yml "GitHubSubject=$1"
    ;;
  check)
    bucket=$(aws cloudformation describe-stacks --region "$REGION" --stack-name swm-staging-backups \
      --query "Stacks[0].Outputs[?OutputKey=='BucketName'].OutputValue" --output text)
    echo "== Public access (all four must be true)"
    aws s3api get-public-access-block --region "$REGION" --bucket "$bucket" --output json
    echo "== Versions kept (daily 6 older + current, weekly 3 older + current)"
    aws s3api get-bucket-versioning --region "$REGION" --bucket "$bucket" --output json
    aws s3api get-bucket-lifecycle-configuration --region "$REGION" --bucket "$bucket" --output json
    ;;
esac
