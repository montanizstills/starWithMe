#!/usr/bin/env bash
# The private courses repo's way into staging (SWM-233), without a VM or GitHub:
#   1. inject-course can be called by another repo, and with check_only no step
#      that touches staging runs.
#   2. set-staging-secrets.sh --courses-repo writes to that repo only, as
#      repository secrets, and leaves the starWithMe environment alone.
# Needs PyYAML: PYTHON=tools/courses/.venv/bin/python tests/infra/courses-repo-staging.sh
set -euo pipefail
cd "$(dirname "$0")/../.."

"${PYTHON:-python3}" - <<'PY'
import re, sys, yaml
wf = yaml.safe_load(open(".github/workflows/inject-course.yml"))
on = wf.get("on", wf.get(True))
call, job = on["workflow_call"], wf["jobs"]["inject"]
errors = []
if not call["inputs"]["tool_ref"].get("required"):
    errors.append("tool_ref must be required, so callers pin the tool")
if any(s.get("required") for s in call["secrets"].values()):
    errors.append("secrets must be optional, or check_only can't run without them")
needs_staging = re.compile(r"secrets\.|\bssh\b|tailscale|\$STAGING_|courses apply|run token", re.I)
guarded = 0
for step in job["steps"]:
    if needs_staging.search(yaml.safe_dump(step)):
        guarded += 1
        if "!inputs.check_only" not in str(step.get("if", "")):
            errors.append(f"step runs in check_only mode: {step.get('name') or step.get('uses')}")
if guarded < 7:
    errors.append(f"expected at least 7 staging steps, found {guarded}")
print("\n".join(f"FAIL: {e}" for e in errors) or f"inject-course: OK ({guarded} staging steps guarded)")
sys.exit(bool(errors))
PY

tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/home/.ssh"
cat > "$tmp/bin/gh" <<'SH'
#!/usr/bin/env bash
echo "gh $*" >> "$LOG"
[ "$1 $2" = "secret set" ] && cat > /dev/null
exit 0
SH
cat > "$tmp/bin/ssh" <<'SH'
#!/usr/bin/env bash
case "$*" in *tailscale*) echo 100.64.0.1 ;; *) cat > /dev/null ;; esac
SH
cat > "$tmp/bin/ssh-keygen" <<'SH'
#!/usr/bin/env bash
while [ $# -gt 1 ]; do [ "$1" = -f ] && echo fake > "$2" && echo fake > "$2.pub"; shift; done
SH
chmod +x "$tmp/bin/"*
run() { LOG="$tmp/log" HOME="$tmp/home" PATH="$tmp/bin:$PATH" infra/oci/set-staging-secrets.sh "$@" < /dev/null > "$tmp/out" 2>&1; }
fail() { echo "FAIL: $1"; cat "$tmp/log"; exit 1; }

: > "$tmp/log"; run ubuntu@192.0.2.1 --courses-repo || { cat "$tmp/out"; exit 1; }
[ "$(grep -c '^gh secret set .*-R montanizstills/starwithme-courses --app actions$' "$tmp/log")" = 4 ] || fail "expected 4 secrets in the courses repo"
! grep -qiE 'starwithme( |/|$)|--env|TEST_STUDENT_PASSWORD' "$tmp/log" || fail "touched starWithMe or set the student password"

: > "$tmp/log"; run ubuntu@192.0.2.1 || { cat "$tmp/out"; exit 1; }
[ "$(grep -c '^gh secret set .*-R montanizstills/starWithMe --env staging$' "$tmp/log")" = 5 ] || fail "expected 5 secrets in the staging environment"
! grep -q 'starwithme-courses' "$tmp/log" || fail "touched the courses repo"

if run ubuntu@192.0.2.1 --typo; then fail "accepted an unknown option"; fi
echo "set-staging-secrets: OK"
