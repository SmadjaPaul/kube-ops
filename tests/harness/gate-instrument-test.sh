#!/usr/bin/env bash
# PLT-867 : le contrat d'instrumentation des tests de la porte.
#
# scripts/lib/gate-instrument.sh publie « GATE_CASE <nom> <ms> » par cas puis « GATE_CASES=<n> » ;
# scripts/run-checks-parallel.mjs laisse la porte rouge si un compteur ne vaut pas ses durees.
#
# Ce test verifie le format publie, l'horloge et le compteur. Aucun reseau, aucune ecriture.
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
timings=()
while IFS= read -r line; do timings+=("$line"); done < <(grep -E '^GATE_CASE .+ [0-9]+$' <<<"$out")
[[ "${#timings[@]}" -eq 2 ]] || fail "reason=case_timings_not_published count=${#timings[@]}"
grep -q '^GATE_CASE alpha ' <<<"$out" || fail "reason=case_name_not_published"
grep -q '^GATE_CASE beta 2 ' <<<"$out" || fail "reason=case_name_not_published"
# La duree publiee tient compte du temps d'attente (au moins 100 ms), si l'horloge
# a la resolution de la milliseconde. Sans perl ni date %N, l'horloge est a la seconde
# (trois echantillons espaces, tous multiples de 1000) : la borne est alors ignoree.
clock="$(bash -c 'source "$1"; for i in 1 2 3; do gate_now_ms; sleep 0.13; done' bash "$lib")" || fail "reason=helper_failed"
coarse=1
while IFS= read -r ms; do (( ms % 1000 == 0 )) || coarse=0; done <<<"$clock"
if [[ "$coarse" -eq 1 ]]; then
  echo "SKIP: horloge a la seconde (ni perl ni date %N), borne de duree >= 100 ms non verifiee"
else
  for timing in "${timings[@]}"; do
    (( ${timing##* } >= 100 )) || fail "reason=case_duration_too_short timing=$timing"
  done
fi

# Un cas compte des son ouverture : le dernier cas mesure n'est jamais perdu.
open="$(bash -c 'set -euo pipefail; source "$1"; gate_case_begin "ouvert"; gate_cases' bash "$lib")" || fail "reason=helper_failed"
{ grep -qx 'GATE_CASES=1' <<<"$open" && grep -q '^GATE_CASE ouvert ' <<<"$open"; } || fail "reason=open_case_not_counted"

if command -v shellcheck >/dev/null; then
  shellcheck -s bash "$lib" "$test_file" || fail "reason=shellcheck_failed"
fi

echo "GATE_INSTRUMENT=PASS cases=5"
