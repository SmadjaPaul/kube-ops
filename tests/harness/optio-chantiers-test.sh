#!/usr/bin/env bash
# PLT-1058 : ordre des chantiers (sélecteur et triage), hors réseau, données fictives.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
grep -qx 'tests/harness/optio-chantiers-test.sh' "$repo_root/scripts/check-bash-tests.list" ||
  { echo "OPTIO_CHANTIERS=FAIL reason=not_listed" >&2; exit 1; }
command -v jq >/dev/null || { echo "OPTIO_CHANTIERS=BLOCKED reason=jq_required"; exit 2; }

PYTHONDONTWRITEBYTECODE=1 python3 "$repo_root/tests/harness/optio-chantiers-test.py" ||
  { echo "OPTIO_CHANTIERS=FAIL" >&2; exit 1; }
echo "OPTIO_CHANTIERS=PASS"
