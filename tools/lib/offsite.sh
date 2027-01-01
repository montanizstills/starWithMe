# shellcheck shell=bash disable=SC2034
# The off-VM copies of the backups: a private S3 bucket (SWM-218, SWM-257).
# Sourced after lib/stack.sh by tools/backup-offsite.sh, fetch-offsite.sh
# and check-offsite.sh. The bucket is infra/aws/backup-storage.yml.
#
# Settings, from .env (names in .env.example): BACKUP_S3_BUCKET,
# BACKUP_S3_REGION, BACKUP_AWS_ACCESS_KEY_ID, BACKUP_AWS_SECRET_ACCESS_KEY and
# BACKUP_AGE_RECIPIENT (the public half of the encryption key).

# Pinned; has an ARM build for the staging VM
AWS_IMAGE=${AWS_IMAGE:-amazon/aws-cli:2.44.9}
OFFSITE_FILE=canvas-backup.tar.age
OFFSITE_MAX_HOURS=26
S3_BUCKET=$(env_get BACKUP_S3_BUCKET)

# aws_s3 <local folder or ""> <aws arguments...>. The folder is /work inside.
# The keys go in through the environment, never on a command line. BACKUP_S3_ENDPOINT
# points the tests at a stand-in for S3.
aws_s3() {
  local mount=(); [ -z "$1" ] || mount=(-v "$1:/work")
  shift
  AWS_ACCESS_KEY_ID=$(env_get BACKUP_AWS_ACCESS_KEY_ID) \
  AWS_SECRET_ACCESS_KEY=$(env_get BACKUP_AWS_SECRET_ACCESS_KEY) \
  AWS_ENDPOINT_URL=${BACKUP_S3_ENDPOINT:-} \
    docker run --rm --network host --user "$(id -u):$(id -g)" -e HOME=/tmp \
      -e AWS_ACCESS_KEY_ID -e AWS_SECRET_ACCESS_KEY ${BACKUP_S3_ENDPOINT:+-e AWS_ENDPOINT_URL} \
      -e AWS_DEFAULT_REGION="$(region=$(env_get BACKUP_S3_REGION); echo "${region:-us-east-2}")" \
      -e AWS_EC2_METADATA_DISABLED=true ${mount[@]+"${mount[@]}"} "$AWS_IMAGE" "$@" </dev/null
}

# Every copy, newest first: <epoch> <daily|weekly> <bytes> <version id>
offsite_list() {
  local json
  json=$(aws_s3 "" s3api list-object-versions --bucket "$S3_BUCKET" --output json) || return 1
  [ -n "$json" ] || json='{}' # an empty bucket
  jq -r --arg f "$OFFSITE_FILE" '[.Versions[]? | select(.Key == ("daily/" + $f, "weekly/" + $f))
      | {t: (.LastModified | sub("\\.[0-9]+"; "") | sub("\\+00:00$"; "Z") | fromdate), s: (.Key | split("/")[0]), Size, VersionId}]
    | sort_by(-.t, .s) | .[] | "\(.t) \(.s) \(.Size) \(.VersionId)"' <<<"$json"
}

# When the newest copy in a set was made, in epoch seconds; "none" if there isn't one
offsite_newest() { # offsite_newest <daily|weekly>
  local list newest
  list=$(offsite_list) || return 1
  newest=$(awk -v s="$1" '$2 == s {print $1; exit}' <<<"$list")
  echo "${newest:-none}"
}

# Seconds since an epoch time. The tests set OFFSITE_NOW to fake the age.
offsite_since() { echo $((${OFFSITE_NOW:-$(date +%s)} - $1)); }

# Seconds since the newest copy in a set; "none" if there isn't one
offsite_age() { # offsite_age <daily|weekly>
  local newest
  newest=$(offsite_newest "$1") || return 1
  if [ "$newest" = none ]; then echo none; else offsite_since "$newest"; fi
}

# 1798791480 -> 2027-01-01 03:18 EST (08:18 UTC). The server's clock is UTC, the
# team is on Eastern time. GNU date takes -d @N, macOS -r N.
offsite_when() {
  local utc
  utc=$(date -u -d "@$1" +%H:%M 2>/dev/null || date -u -r "$1" +%H:%M)
  echo "$(TZ=America/New_York date -d "@$1" '+%Y-%m-%d %H:%M %Z' 2>/dev/null || TZ=America/New_York date -r "$1" '+%Y-%m-%d %H:%M %Z') ($utc UTC)"
}
