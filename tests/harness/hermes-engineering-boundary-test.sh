#!/usr/bin/env bash
# PLT-746 : frontière d'identité, de projet Argo et de réseau de Hermes Engineering (hors réseau).
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
grep -qx 'tests/harness/hermes-engineering-boundary-test.sh' "$repo_root/scripts/check-bash-tests.list" ||
  { echo "HERMES_ENGINEERING_BOUNDARY=FAIL reason=not_listed" >&2; exit 1; }

PYTHONDONTWRITEBYTECODE=1 python3 "$repo_root/tests/harness/test_hermes_engineering_boundary.py" ||
  { echo "HERMES_ENGINEERING_BOUNDARY=FAIL" >&2; exit 1; }
echo "HERMES_ENGINEERING_BOUNDARY=PASS"
