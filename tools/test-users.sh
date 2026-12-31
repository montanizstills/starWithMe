#!/usr/bin/env bash
# Make test users at each subscription tier, in one line (SWM-344; Test users runbook,
# Confluence page 11534337).
#
#   tools/test-users.sh list                 the tiers in test-users/tiers.yml
#   tools/test-users.sh all   [count]        count users (default 1) for every tier
#   tools/test-users.sh <tier> [count]       just that tier, e.g. course 3
#
# Works on the local stack and on the staging VM (it picks the cloud compose
# files when .env has WEB_BIND). Canvas must be up and the tier's courses
# applied. Logins are test-<tier>-<NN>. Every tier user shares one password,
# TEST_TIER_PASSWORD in .env; the first run adds a random one. It is never
# printed. Copy it with: sed -n 's/^TEST_TIER_PASSWORD=//p' .env
#
# Safe to run again: it resets passwords and enrolments to what the tier says.
# Exit codes: 0 done; 1 bad arguments or tier; 2 not ready (no .env, Canvas
# down, a course missing).
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2
PROG=test-users
# shellcheck source=tools/lib/stack.sh
. tools/lib/stack.sh

TIERS=test-users/tiers.yml
[ -f "$TIERS" ] || die "no $TIERS here."

tier_names() { sed -n '/^tiers:/,$ s/^  \([a-z0-9-]*\):$/\1/p' "$TIERS"; }

tier=${1:-}; count=${2:-1}
case "$tier" in
  ""|-h|--help|help) sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;;
  list) tier_names; exit 0 ;;
esac
[[ "$count" =~ ^[0-9]+$ ]] && [ "$count" -ge 1 ] && [ "$count" -le 50 ] || { echo "$PROG: count must be 1 to 50" >&2; exit 1; }
if [ "$tier" != all ] && ! grep -qx -- "$tier" < <(tier_names); then
  echo "$PROG: no tier '$tier'. Tiers: $(tier_names | tr '\n' ' ')" >&2; exit 1
fi

[ -f .env ] || { echo "$PROG: no .env in $(pwd)." >&2; exit 2; }
if [ -z "${COMPOSE_FILE:-}" ] && [ -n "$(env_get WEB_BIND)" ]; then
  export COMPOSE_FILE=docker-compose.yml:docker-compose.cloud.yml
fi
running web || { echo "$PROG: Canvas is not running." >&2; exit 2; }

if [ -z "$(env_get TEST_TIER_PASSWORD)" ]; then
  (umask 077; printf 'TEST_TIER_PASSWORD=%s\n' "$(openssl rand -hex 16)" >> .env)
  echo "== Added a random TEST_TIER_PASSWORD to .env (not shown)"
fi

TEST_TIER_PASSWORD=$(env_get TEST_TIER_PASSWORD) TIERS_YAML=$(cat "$TIERS") TIER=$tier COUNT=$count
export TEST_TIER_PASSWORD TIERS_YAML TIER COUNT
umask 077
err=$(mktemp); trap 'rm -f "$err"' EXIT
out=$(dc exec -T -e TEST_TIER_PASSWORD -e TIERS_YAML -e TIER -e COUNT web \
  bundle exec rails runner "$(cat tools/test-users.rb)" 2>"$err")
rc=$?
rows=$(sed -n 's/^ROW=//p' <<<"$out")
if [ "$rc" != 0 ] || [ -z "$rows" ]; then
  echo "$PROG: Canvas refused (exit $rc):" >&2
  grep -v '^[[:space:]]*from \|Spring preloader' "$err" | grep -vF -f <(printf "%s\n" "$TEST_TIER_PASSWORD") | head -20 >&2
  exit 2
fi
printf '%-28s %-16s %-6s %-10s %s\n' LOGIN TIER NEW ENROLMENT "AVATAR_MIN (not enforced yet, SWM-265)"
jq -r '[.login, .tier, (if .made then "yes" else "no" end), (if (.courses|length)==0 then "none" else .enrollment end), .avatar_minutes] | @tsv' <<<"$rows" \
  | awk -F'\t' '{printf "%-28s %-16s %-6s %-10s %s\n", $1, $2, $3, $4, $5}'
echo "== Password for all of them: TEST_TIER_PASSWORD in .env (not shown)"
