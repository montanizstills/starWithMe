#!/usr/bin/env bash
# Is the newest off-VM backup recent? (./start.sh --check-offsite, SWM-257)
#
# Prints one line. Exits 1 when the newest daily copy is older than 26 hours,
# missing, or can't be checked, and when backups are not set up. Kept apart from
# the health checks: a late backup says nothing about whether Canvas works, so
# --status shows this line as a warning and the smoke tests don't fail on it.
# Alerts (SWM-254) can run this on its own.
set -euo pipefail
cd "$(dirname "$0")/.."
export PROG=check-offsite
# shellcheck source=tools/lib/stack.sh
. tools/lib/stack.sh
# shellcheck source=tools/lib/offsite.sh
. tools/lib/offsite.sh

[ -n "$S3_BUCKET" ] || { echo "Not set up. The only copies of this data are on this machine (infra/aws/README.md)."; exit 1; }
newest=$(offsite_newest daily) || { echo "Could not read the copies in S3, so their age is unknown."; exit 1; }
[ "$newest" != none ] || { echo "There is no copy in S3."; exit 1; }
age=$(offsite_since "$newest"); when=$(offsite_when "$newest")
if [ "$age" -gt $((OFFSITE_MAX_HOURS * 3600)) ]; then
  echo "The newest copy is $((age / 3600)) hours old (limit $OFFSITE_MAX_HOURS), made $when. On the VM: journalctl -u swm-backup"; exit 1
fi
echo "Newest copy: $when, $((age / 3600))h $((age % 3600 / 60))m old (limit ${OFFSITE_MAX_HOURS}h)"
