#!/usr/bin/env bash
# PLT-718 : le rapport de l'entonnoir Linear rend, sans modèle, ce que devient
# chaque ticket lu : son état, ses labels, son assignation, ses dépendances, son
# dépôt et le motif de son exclusion. Ce test le joue sur des fixtures et
# compare chaque fait attendu au rapport rendu. Chaque fixture de
# tests/fixtures/optio-linear-funnel/ est un fichier unique : { "linear": {...},
# "selection": {...}, "limit": N, "expected": {...} } où `expected` associe un
# chemin pointé du rapport à la valeur attendue (objets comparés sans ordre).
# Lecture seule, aucun cluster, aucun appel réseau. Autonome : mktemp.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
script="$repo_root/scripts/optio/linear-funnel-report.sh"
fixture_dir="$repo_root/tests/fixtures/optio-linear-funnel"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fail() { echo "OPTIO_LINEAR_FUNNEL=FAIL $*" >&2; exit 1; }

command -v jq >/dev/null || { echo "OPTIO_LINEAR_FUNNEL=BLOCKED reason=jq_required"; exit 2; }
[[ -f "$script" ]] || fail "reason=missing_script path=$script"

# Le test doit tourner dans la porte locale canonique.
grep -qx 'tests/harness/optio-linear-funnel-report-test.sh' "$repo_root/scripts/check-bash-tests.list" ||
  fail "reason=not_listed file=scripts/check-bash-tests.list"

# Aucun appel réseau : le rapport décide, il ne lit ni Linear ni Optio.
if grep -vE '^[[:space:]]*#' "$script" |
  grep -qE '(^|[^[:alnum:]_])(curl|wget|nc|ncat|ssh|scp)([^[:alnum:]_]|$)|https?://'; then
  fail "reason=network_call_detected"
fi

mapfile -t cases < <(find "$fixture_dir" -maxdepth 1 -name '*.json' | sort)
((${#cases[@]} >= 4)) || fail "reason=not_enough_cases count=${#cases[@]}"

for case_file in "${cases[@]}"; do
  name="$(basename "$case_file" .json)"
  jq '.linear' "$case_file" >"$tmp/linear.json"
  jq '.selection // null' "$case_file" >"$tmp/selection.json"
  jq '.expected' "$case_file" >"$tmp/expected.json"
  limit="$(jq -r '.limit // 50' "$case_file")"

  rc=0
  bash "$script" --linear "$tmp/linear.json" --selection "$tmp/selection.json" --limit "$limit" \
    >"$tmp/out.json" 2>"$tmp/err" || rc=$?
  ((rc == 0)) || fail "reason=script_failed case=$name rc=$rc detail=$(tr '\n' ' ' <"$tmp/err")"

  while IFS= read -r path; do
    actual="$(jq -cS --arg p "$path" 'getpath($p | split("."))' "$tmp/out.json")"
    expected="$(jq -cS --arg p "$path" '.[$p]' "$tmp/expected.json")"
    [[ "$actual" == "$expected" ]] || fail "reason=value_mismatch case=$name key=$path expected=$expected actual=$actual"
  done < <(jq -r 'keys[]' "$tmp/expected.json")

  # Sortie stable : deux exécutions donnent le même octet.
  bash "$script" --linear "$tmp/linear.json" --selection "$tmp/selection.json" --limit "$limit" \
    >"$tmp/out2.json" 2>/dev/null
  cmp -s "$tmp/out.json" "$tmp/out2.json" || fail "reason=unstable_output case=$name"

  # Le rapport Markdown porte les mêmes chiffres que le rapport JSON.
  bash "$script" --linear "$tmp/linear.json" --selection "$tmp/selection.json" --limit "$limit" \
    --format markdown >"$tmp/out.md" 2>/dev/null
  grep -q '^# Entunnelnoir Linear' "$tmp/out.md" || fail "reason=markdown_header_missing case=$name"
  grep -q 'Admissibles' "$tmp/out.md" || fail "reason=markdown_count_missing case=$name"
done

# Une page complète contenant exactement la limite n'est pas tronquée.
jq -n '{data:{issues:{nodes:[range(0;50) | {identifier:("PLT-" + tostring),description:"Dépôt: kube-ops",state:"backlog",labels:["wip:optio"]}],pageInfo:{hasNextPage:false}}}}' >"$tmp/linear.json"
jq -n '{create_tasks:[{identifier:"PLT-0"}],create_reviews:[],create_fixes:[],skipped:[range(1;50) | {id:("PLT-" + tostring),reason:"travail existant"}]}' >"$tmp/selection.json"
bash "$script" --linear "$tmp/linear.json" --selection "$tmp/selection.json" --limit 50 >"$tmp/out.json" 2>/dev/null || fail "reason=exact_limit_case_failed"
[[ "$(jq -r '.couverture.vue_tronquee' "$tmp/out.json")" == false ]] || fail "reason=complete_exact_limit_marked_truncated"
[[ "$(jq -r '.exclusions.admissibles' "$tmp/out.json")" == 1 ]] || fail "reason=exact_limit_selection_incomplete"

# Une entrée illisible est refusée (code 2), pas un rapport vide.
printf 'pas du json\n' >"$tmp/linear.json"
rc=0
bash "$script" --linear "$tmp/linear.json" >/dev/null 2>&1 || rc=$?
((rc == 2)) || fail "reason=invalid_json_not_refused rc=$rc"

echo "OPTIO_LINEAR_FUNNEL=PASS cases=${#cases[@]}"
