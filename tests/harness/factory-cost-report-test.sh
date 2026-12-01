#!/usr/bin/env bash
# PLT-637 : test hors réseau de scripts/factory-cost-report.sh (liste locale).
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
script="$root/scripts/factory-cost-report.sh"
fixture="$root/tests/fixtures/factory-cost-report/tasks.json"
fail() { echo "FACTORY_COST_REPORT=FAIL $*" >&2; exit 1; }
command -v jq >/dev/null || { echo "FACTORY_COST_REPORT=BLOCKED reason=jq_required"; exit 2; }
out="$(bash "$script" --input "$fixture" --hours 1000000)" || fail "reason=rc"
has() { grep -Fq -- "$1" <<<"$out" || fail "reason=missing needle=$1"; }
has "| claude-code | 3 | 1 | inconnu | inconnu | inconnu | \$8 | inconnu | inconnu | \$8 |"
has "| pi | 2 | 1 | 165 | 1000 | inconnu | \$0 | 165 | inconnu | \$0 |"
has "| claude-code | \$8 | \$4 | 50 % | 2 |"
has "| conflit de PR | 1 | \$3 | 37.5 % |"
has "| vérification annulée | 1 | \$1 | 12.5 % |"
has "Dépense réelle (facture du fournisseur) : inconnue"
# Une liste vide ne casse pas le rapport.
echo '[]' >"${TMPDIR:-/tmp}/fcr-empty.$$"
bash "$script" --input "${TMPDIR:-/tmp}/fcr-empty.$$" >/dev/null || fail "reason=empty"
rm -f "${TMPDIR:-/tmp}/fcr-empty.$$"
# Usage : option inconnue = code 2 ; jeton absent hors --input = code 2.
rc=0; bash "$script" --nope >/dev/null 2>&1 || rc=$?; [[ "$rc" == 2 ]] || fail "reason=usage rc=$rc"
rc=0; env -u OPTIO_API_TOKEN bash "$script" >/dev/null 2>&1 || rc=$?; [[ "$rc" == 2 ]] || fail "reason=token rc=$rc"
echo "FACTORY_COST_REPORT=PASS cases=9"
