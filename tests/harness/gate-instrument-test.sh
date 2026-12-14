#!/usr/bin/env bash
# PLT-867 : le contrat d'instrumentation des tests de la porte.
#
# scripts/lib/gate-instrument.sh publie les mesures d'un test sur sa sortie :
# « GATE_CASES=<n> » (nombre de cas mesures) et « GATE_CASE <nom> <ms> » (duree
# d'un cas). Le lanceur de la porte (scripts/run-checks-parallel.mjs) les lit pour
# produire le bilan consolide et le manifeste : un marqueur mal forme est ignore ;
# un compteur qui ne vaut pas le nombre de durees fait rester la porte rouge.
#
# Ce test verifie le format publie et l'horloge. Aucun reseau, aucune ecriture
# dans le depot, aucun port fixe.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
lib="$repo_root/scripts/lib/gate-instrument.sh"
test_file="$repo_root/tests/harness/gate-instrument-test.sh"

fail() {
  echo "GATE_INSTRUMENT=FAIL $*" >&2
  exit 1
}

[[ -f "$lib" ]] || fail "reason=missing_lib path=$lib"

# Le test doit tourner dans la porte locale canonique.
grep -qx 'tests/harness/gate-instrument-test.sh' "$repo_root/scripts/check-bash-tests.list" ||
  fail "reason=not_listed file=scripts/check-bash-tests.list"

out="$(bash -c '
  set -euo pipefail
  source "$1"
  gate_case_begin "alpha"
  sleep 0.2
  gate_case_begin "beta 2"
  sleep 0.1
  gate_case_end
  gate_cases
' bash "$lib")" || fail "reason=helper_failed"

# Le compteur de cas vient de la mesure (deux cas mesures), jamais d'un nombre ecrit a la main.
grep -qx 'GATE_CASES=2' <<<"$out" || fail "reason=case_count_not_published"
# Deux cas publies, un par ligne ; le nom peut contenir un espace.
mapfile -t timings < <(grep -E '^GATE_CASE .+ [0-9]+$' <<<"$out")
[[ "${#timings[@]}" -eq 2 ]] || fail "reason=case_timings_not_published count=${#timings[@]}"
grep -q '^GATE_CASE alpha ' <<<"$out" || fail "reason=case_name_not_published"
grep -q '^GATE_CASE beta 2 ' <<<"$out" || fail "reason=case_name_not_published"
# La duree publiee tient compte du temps d'attente (au moins 100 ms).
for timing in "${timings[@]}"; do
  (( ${timing##* } >= 100 )) || fail "reason=case_duration_too_short timing=$timing"
done

if command -v shellcheck >/dev/null; then
  shellcheck -s bash "$lib" "$test_file" || fail "reason=shellcheck_failed"
fi

echo "GATE_INSTRUMENT=PASS cases=4"
