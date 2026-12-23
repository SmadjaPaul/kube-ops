#!/usr/bin/env bash
# PLT-1058 : tests hors réseau de scripts/optio/next-ticket.py.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
grep -qx 'tests/harness/optio-next-ticket-test.sh' "$repo_root/scripts/check-bash-tests.list" ||
  { echo "OPTIO_NEXT_TICKET=FAIL reason=not_listed" >&2; exit 1; }
command -v jq >/dev/null || { echo "OPTIO_NEXT_TICKET=BLOCKED reason=jq_required"; exit 2; }

PYTHONDONTWRITEBYTECODE=1 python3 "$repo_root/tests/harness/optio-next-ticket-test.py" ||
  { echo "OPTIO_NEXT_TICKET=FAIL" >&2; exit 1; }
echo "OPTIO_NEXT_TICKET=PASS"
