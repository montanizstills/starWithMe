#!/usr/bin/env bash
# Quick-tier check of infra/aws/make-backup-key.sh: real age, and a stand-in for
# Bitwarden's CLI that keeps secrets in a file.
set -uo pipefail
script=$(cd "$(dirname "$0")/../.." && pwd)/infra/aws/make-backup-key.sh
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
mkdir "$work/bin"; export STORE="$work/store.json" READONLY="" BROKEN=""
cat > "$work/bin/bws" <<'FAKE'
#!/usr/bin/env bash
[ "$BWS_ACCESS_TOKEN" = good ] || { echo "bad token" >&2; exit 1; }
case "$1 $2" in
  "project list") echo '[{"id":"p1","name":"swm-local"},{"id":"p2","name":"other"}]' ;;
  "secret list") [ "$3" = p1 ] && cat "$STORE" ;;
  "secret create")
    [ -z "$READONLY" ] || { echo "404 Not Found" >&2; exit 1; }
    v=$4; [ -z "$BROKEN" ] || v=${v%????}
    jq -n --arg k "$3" --arg v "$v" --arg p "$5" '[{id:"s1",key:$k,value:$v,project:$p}]' > "$STORE"
    jq '.[0]' "$STORE" ;;
  "secret get") jq --arg i "$3" '.[] | select(.id == $i)' "$STORE" ;;
esac
FAKE
printf '#!/bin/sh\necho good\n' > "$work/bin/security"; chmod +x "$work/bin/"*
export PATH="$work/bin:$PATH"

# The newest age makes a kind of key that the VM can't use, unless it is told not to
real=$(command -v age-keygen)
cat > "$work/bin/age-keygen" <<FAKE
#!/bin/sh
case "\$*" in
  "") if [ -n "\$NEW_AGE" ]; then echo AGE-SECRET-KEY-PQ-1XXC4XS9; else "$real" -pq=false 2>/dev/null || "$real"; fi ;;
  -pq=false) [ -n "\$NEW_AGE" ] || exit 2; [ "\$NEW_AGE" != odd ] || { echo AGE-SECRET-KEY-X-1ABC; exit; }; "$real" -pq=false 2>/dev/null || "$real" ;;
  *) exec "$real" "\$@" ;;
esac
FAKE
chmod +x "$work/bin/age-keygen"; export NEW_AGE=""

pass=0 fail=0
t() { local what=$1; shift; if "$@"; then pass=$((pass+1)); echo "  ok    $what"; else fail=$((fail+1)); echo "  FAIL  $what"; sed 's/^/        /' "$work/out"; fi; }
run() { bash "$script" > "$work/out" 2>&1; rc=$?; }
count() { jq length "$STORE"; }

echo '[]' > "$STORE"; READONLY=1 run
t "says so when the machine account can't write" bash -c "[ $rc = 1 ] && grep -q 'Can read, write' '$work/out'"
BWS_ACCESS_TOKEN=bad run
t "stops when the token is refused" bash -c "[ $rc = 1 ] && grep -q \"didn't accept\" '$work/out'"
BROKEN=1 run
t "notices a saved copy that doesn't match" bash -c "[ $rc = 1 ] && grep -q \"doesn't match\" '$work/out'"

echo '[]' > "$STORE"; NEW_AGE=odd run
t "says so when it doesn't know the kind of key" bash -c "[ $rc = 1 ] && grep -q 'Nothing was saved' '$work/out'"
t "and saves nothing" [ "$(count)" = 0 ]
NEW_AGE=1 run
t "makes a classic key with the newest age" bash -c "[ $rc = 0 ] && jq -r '.[0].value' '$STORE' | grep -q '^AGE-SECRET-KEY-1'"

echo '[]' > "$STORE"; run
public=$(sed -n 's/^Public half, safe to share: //p' "$work/out")
t "saves the key" [ "$rc" = 0 ]
t "in the right project and name" [ "$(jq -r '.[0] | .key + " " + .project' "$STORE")" = "BACKUP_AGE_KEY p1" ]
t "prints the public half of what was saved" [ "$(jq -r '.[0].value' "$STORE" | age-keygen -y)" = "$public" ]
t "never prints the private half" bash -c "! grep -q AGE-SECRET-KEY '$work/out'"
echo hello | age -r "$public" > "$work/locked"
t "the saved key opens a file locked with it" [ "$(age -d -i <(jq -r '.[0].value' "$STORE") "$work/locked")" = hello ]
before=$(md5sum < "$STORE"); run
t "refuses to replace a key" bash -c "[ $rc = 1 ] && grep -q 'already in' '$work/out'"
t "and leaves it alone" [ "$before" = "$(md5sum < "$STORE")" ]
t "one key in the end" [ "$(count)" = 1 ]

echo; echo "$pass passed, $fail failed"; [ "$fail" = 0 ]
