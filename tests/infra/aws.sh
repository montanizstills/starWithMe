#!/usr/bin/env bash
# Quick-tier check of the AWS setup code, no AWS account needed (SWM-257,
# SWM-278): valid CloudFormation, the rules in test_aws_templates.py, and
# people's logins against a stand-in for AWS in test_aws_access.py (SWM-311).
# Needs tests/infra/requirements.txt; VENV points at their bin folder.
set -euo pipefail
cd "$(dirname "$0")/../.."
bin=${VENV:+$VENV/bin/}
"${bin}cfn-lint" --regions us-east-1 us-east-2 -t infra/aws/*.yml
echo "cfn-lint: OK"
"${bin}python" -m pytest -q tests/infra/test_aws_templates.py tests/infra/test_aws_access.py
