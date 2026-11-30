#!/usr/bin/env bash
# PLT-624 : contrat de la liste CI des tests bash (scripts/check-bash-tests-ci.list).
#
# La CI de la PR (check `v1-contract`) joue `npm run check`, qui passe la liste CI a
# `scripts/run-checks-parallel.mjs`. Ce controle refuse une liste CI qui joue :
#   - un test qui n'existe pas dans le depot (la CI echouerait sur un fichier absent) ;
#   - un test que la porte locale (`scripts/check-bash-tests.list`) ne joue pas : absent de
#     la porte locale, il n'est jamais rejoue en local et ne peut pas porter une preuve ;
#   - une liste vide (une porte vide n'est pas verte).
# Il verifie aussi que `package.json` branche la liste CI sur `check` : une liste orpheline
# ne serait jamais jouee, et la porte serait verte sans elle.
#
# Usage : bash scripts/check-bash-tests-ci-contract.sh [liste-ci] [liste-locale]
#   (defauts : scripts/check-bash-tests-ci.list et scripts/check-bash-tests.list)
# Lecture seule : aucun secret, aucun acces cluster, aucune ecriture dans le depot.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

fail() {
  echo "CHECK_BASH_TESTS_CI=FAIL $*" >&2
  exit 1
}

resolve() { # <chemin> : absolu tel quel, relatif a la racine du depot
  case "$1" in
    /*) printf '%s\n' "$1" ;;
    *) printf '%s\n' "$repo_root/$1" ;;
  esac
}

ci_list="$(resolve "${1:-$repo_root/scripts/check-bash-tests-ci.list}")"
local_list="$(resolve "${2:-$repo_root/scripts/check-bash-tests.list}")"
package="$repo_root/package.json"

[[ -f "$ci_list" ]] || fail "reason=missing_ci_list path=$ci_list"
[[ -f "$local_list" ]] || fail "reason=missing_local_list path=$local_list"
[[ -f "$package" ]] || fail "reason=missing_package_json path=package.json"

# La liste CI doit etre branchee sur `check`, sinon elle n'est jamais jouee.
command -v node >/dev/null 2>&1 || fail "reason=node_required"
check_cmd="$(node -p "JSON.parse(require('fs').readFileSync(process.argv[1],'utf8')).scripts.check" "$package")" ||
  fail "reason=unreadable_check_script file=package.json"
grep -q -- '--bash-list scripts/check-bash-tests-ci.list' <<<"$check_cmd" ||
  fail "reason=ci_list_not_used_by_check file=package.json"

# Meme lecture que le lanceur : ligne vide ou commentaire ignores.
mapfile -t entries < <(sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' "$ci_list" | grep -v '^#' | grep -v '^$')
[[ "${#entries[@]}" -gt 0 ]] || fail "reason=empty_ci_list path=$ci_list"

for entry in "${entries[@]}"; do
  [[ -f "$repo_root/$entry" ]] || fail "reason=entry_not_a_file entry=$entry"
  grep -qxF "$entry" "$local_list" || fail "reason=entry_not_in_local_list entry=$entry"
done

echo "CHECK_BASH_TESTS_CI=PASS entries=${#entries[@]}"
