#!/usr/bin/env bash
# Quick-tier check of infra/aws/check-backup-key.sh and mac-login.sh: real age and
# tar, with stand-ins for Bitwarden's and AWS's command lines.
set -uo pipefail
dir=$(cd "$(dirname "$0")/../.." && pwd)/infra/aws
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
mkdir "$work/bin" "$work/tmp"; export W="$work" TMPDIR="$work/tmp" SIGNED_IN=1 V1=""
cat > "$work/bin/bws" <<'FAKE'
#!/usr/bin/env bash
[ "$BWS_ACCESS_TOKEN" = good ] || { echo "bad token" >&2; exit 1; }
case "$1 $2" in
  "project list") echo '[{"id":"p1","name":"swm-local"}]' ;;
  "secret list") jq -n --rawfile v "$W/key" '[{key:"OTHER",value:"x"},{key:"BACKUP_AGE_KEY",value:($v|rtrimstr("\n"))}]' ;;
esac
FAKE
cat > "$work/bin/aws" <<'FAKE'
#!/usr/bin/env bash
echo "$*" >> "$W/aws.log"
case "$1 $2" in
  "--version ") [ -z "$V1" ] && echo aws-cli/2.44.9 || echo aws-cli/1.40.0 ;;
  "sts get-caller-identity") [ -n "$SIGNED_IN" ] || exit 255; [[ "$*" == *Arn* ]] && echo arn:aws:sts::123456789012:assumed-role/x/ann.lee || echo 123456789012 ;;
  "s3 cp") cp "$W/good.age" "${@: -1}" ;;
esac
FAKE
printf '#!/bin/sh\necho good\n' > "$work/bin/security"; chmod +x "$work/bin/"*
export PATH="$work/bin:$PATH"

pass=0 fail=0
t() { local what=$1; shift; if "$@"; then pass=$((pass+1)); echo "  ok    $what"; else fail=$((fail+1)); echo "  FAIL  $what"; sed 's/^/        /' "$work/out"; fi; }
run() { bash "$dir/$1" "${@:2}" > "$work/out" 2>&1; rc=$?; }
said() { [ "$rc" = "$1" ] && grep -q "$2" "$work/out"; }

age-keygen 2>/dev/null | grep '^AGE-SECRET' > "$work/key"
s=20261231T211525Z; b="$work/$s"; mkdir "$b"; echo db > "$b/canvas.dump"; echo up > "$b/uploads.tar.gz"
h() { sha256sum "$b/$1" | cut -d' ' -f1; }
jq -n --arg d "$(h canvas.dump)" --arg u "$(h uploads.tar.gz)" \
  '{format:1,files:{"canvas.dump":{sha256:$d},"uploads.tar.gz":{sha256:$u}},counts:{users:2}}' > "$b/manifest.json"
lock() { tar -C "$work" -cf - "$1" | age -r "$(age-keygen -y "$work/key")" -o "$work/$2.age"; }
lock "$s" good

run check-backup-key.sh
t "downloads the copy and opens it" said 0 "KEY WORKS. Backup $s"
t "from the account's own bucket" grep -q "s3://swm-staging-backups-123456789012/daily/canvas-backup.tar.age" "$work/aws.log"
t "prints the server's fingerprint" grep -q "Fingerprint: $(h manifest.json)" "$work/out"
t "never prints the key" bash -c "! grep -q AGE-SECRET-KEY '$work/out'"
t "leaves nothing behind" [ -z "$(ls "$work/tmp")" ]
rm "$work/aws.log"; run check-backup-key.sh "$work/good.age"
t "opens a file from the browser" said 0 "KEY WORKS"
t "without using AWS" [ ! -e "$work/aws.log" ]
SIGNED_IN="" run check-backup-key.sh
t "says so when the AWS login expired" said 1 "Run mac-login.sh"

echo changed > "$b/canvas.dump"; lock "$s" damaged; run check-backup-key.sh "$work/damaged.age"
t "notices damaged contents" said 1 "canvas.dump is damaged"
lock key odd; run check-backup-key.sh "$work/odd.age"
t "notices a file that isn't a backup" said 1 "doesn't hold a backup"
age-keygen 2>/dev/null | grep '^AGE-SECRET' > "$work/key"; run check-backup-key.sh "$work/good.age"
t "notices the wrong key" said 1 "does not open the copy"

run mac-login.sh 12345
t "login needs an account number" said 1 "Usage"
V1=1 run mac-login.sh 123456789012
t "login needs version 2" said 1 "version 2"
run mac-login.sh 123456789012
t "login ends signed in" said 0 "Signed in as ann.lee"
t "login saves no key" bash -c "! grep -qi 'access_key' '$work/aws.log'"

echo; echo "$pass passed, $fail failed"; [ "$fail" = 0 ]
