#!/usr/bin/env bash
# Quick-tier check for tools/test-users.sh. No Canvas: a fake `docker` plays
# the running stack, logs its command lines and environment, and answers the
# way tools/test-users.rb does. deploy-test.yml runs the real thing.
#
#   tests/local/test-users.test.sh
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL + 1)); echo "  FAIL $1"; }
t() { local name=$1; shift; if "$@"; then ok "$name"; else bad "$name"; fi; }

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin" "$work/repo/tools/lib" "$work/repo/test-users"
cp "$ROOT/tools/test-users.sh" "$ROOT/tools/test-users.rb" "$work/repo/tools/"
cp "$ROOT/tools/lib/stack.sh" "$work/repo/tools/lib/"
cp "$ROOT/test-users/tiers.yml" "$work/repo/test-users/"
cat > "$work/bin/docker" <<'FAKE_DOCKER'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE/argv.log"
printf '%s\n' "${COMPOSE_FILE:-}" > "$FAKE/compose_file"
[ "$1" = compose ] || exit 1
case "$2" in
  ps) [ -f "$FAKE/running" ] && echo abc123; exit 0 ;;
  exec) ;;
  *) exit 1 ;;
esac
printf '%s' "$TEST_TIER_PASSWORD" > "$FAKE/seen_pw"
printf '%s' "$TIERS_YAML" > "$FAKE/seen_yaml"
for i in $(seq 1 "$COUNT"); do
  printf 'ROW={"login":"test-%s-%02d","tier":"%s","made":true,"courses":["c"],"enrollment":"active","avatar_minutes":30}\n' "$TIER" "$i" "$TIER"
done
FAKE_DOCKER
chmod +x "$work/bin/docker"
export PATH="$work/bin:$PATH" FAKE="$work"
cd "$work/repo" || exit 1
run() { rc=0; out=$(tools/test-users.sh "$@" 2>&1) || rc=$?; }

echo "test-users.sh"
run list
t "list prints the tiers" grep -qx course <<<"$out"
t "list works without .env or Canvas" [ "$rc" = 0 ]
run nosuch
t "unknown tier is refused (exit 1)" [ "$rc" = 1 ]
run course 0
t "count 0 is refused" [ "$rc" = 1 ]
run course 2
t "no .env: not ready (exit 2)" [ "$rc" = 2 ]
printf 'POSTGRES_PASSWORD=x\n' > .env
run course 2
t "Canvas down: not ready (exit 2)" [ "$rc" = 2 ]
touch "$work/running"
run avatar 3
t "makes users (exit 0)" [ "$rc" = 0 ]
t "adds TEST_TIER_PASSWORD to .env" grep -q '^TEST_TIER_PASSWORD=.\{32\}$' .env
pw=$(sed -n 's/^TEST_TIER_PASSWORD=//p' .env)
t "Canvas got that password" [ "$(cat "$work/seen_pw")" = "$pw" ]
t "Canvas got the tiers file" grep -q '^tiers:' "$work/seen_yaml"
t "lists 3 users" [ "$(grep -c '^test-avatar-0[1-3] ' <<<"$out")" = 3 ]
t "password never printed" bash -c '! grep -qF "$1" <<<"$2"' _ "$pw" "$out"
t "password never on a command line" bash -c '! grep -qF "$1" "$2"' _ "$pw" "$work/argv.log"
run course 1
t "second run keeps the same password" [ "$(sed -n 's/^TEST_TIER_PASSWORD=//p' .env)" = "$pw" ]
t "only one TEST_TIER_PASSWORD line" [ "$(grep -c '^TEST_TIER_PASSWORD=' .env)" = 1 ]
printf 'WEB_BIND=100.64.0.1\n' >> .env
run course 1
t "staging .env uses the cloud compose files" grep -q docker-compose.cloud.yml "$work/compose_file"
t "tiers file names every tier the runbook lists" bash -c 'for x in visitor course avatar topup out-of-minutes expired; do grep -q "^  $x:$" test-users/tiers.yml || exit 1; done'

echo "$PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
