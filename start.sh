#!/usr/bin/env bash

set -e

usage() {
  cat << EOF
Usage: ./start.sh [OPTION]

Options:
  --local       Run Canvas locally via Docker Compose (Postgres, Redis, web, heygen-service),
                then add the example course once Canvas is up
  --codespace   Install Canvas inside a GitHub Codespace and start the Rails server
  --test        Run the local smoke tests against the running stack
  --status      Show each service's health and footprint (CPU, memory, disk, jobs)
  --backup [--prune [--keep N]]
                Save the database and uploads to backups/<UTC timestamp>/ while the
                stack runs. --prune then deletes all but the newest N (default 7)
  --restore <backup folder> [--force]
                Rebuild the stack from a backup. --force replaces existing data,
                after you confirm
  --restore-drill [backup folder] [--keep]
                Restore the newest (or given) backup into a throwaway stack, check
                it and time it. The real stack is not touched
  --stage-check <VM public IP> [ref]
                Prove staging from this machine: smoke tests on the VM over SSH,
                then an outside port check (only 22 may answer). IP is masked.
  -h, --help    Show this help message

Examples:
  ./start.sh --local
  ./start.sh --codespace
  ./start.sh --test
  ./start.sh --status
  ./start.sh --backup
  ./start.sh --restore backups/20261228T060000Z
  ./start.sh --stage-check 203.0.113.10
EOF
}

if [ $# -eq 0 ]; then
  usage
  exit 0
fi

case "$1" in
  --local)
    # Add the example course once Canvas is up, without holding up the logs (SWM-207)
    tools/apply-example-course.sh &
    trap 'kill $! 2>/dev/null' EXIT
    docker compose up
    ;;
  --codespace)
    bash ./codespace-install.sh 2>&1 | tee log.txt
    cd "${WORKSPACE:-/workspaces/starWithMe}/canvas-lms"
    bundle exec rails server
    ;;
  --test)
    exec tests/local/smoke.sh "${@:2}"
    ;;
  --status)
    exec tests/local/status.sh
    ;;
  --backup|--restore|--restore-drill)
    # SWM-213: tools/backup.sh, tools/restore.sh, tools/restore-drill.sh
    exec "tools/${1#--}.sh" "${@:2}"
    ;;
  --stage-check)
    # SWM-10: the staging proof from SWM-38 (infra/oci/staging-proof.sh)
    exec infra/oci/staging-proof.sh "${@:2}"
    ;;
  -h|--help)
    usage
    exit 0
    ;;
  *)
    echo "Unknown option: $1"
    echo ""
    usage
    exit 1
    ;;
esac
