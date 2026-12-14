#!/usr/bin/env bash
# PLT-750 : contrat de la reconnaissance d'un quota épuisé.
#
# Le module jq partagé (scripts/optio/quota.jq) porte la seule reconnaissance d'un
# quota épuisé : la cause du fournisseur dans la tête du message (avant « Agent
# stderr »), la cause du runner Pi ancrée (tête du message ou dernière ligne non
# vide). Le dispatch lit le module une fois, à la lecture des données, et transmet
# le verdict (quotaFailure) au sélecteur ; le sélecteur seul, avec le format
# d'entrée historique, le recalcule avec le même module.
#
# Ce test vérifie que les deux entrées concordent sur les fixtures synthétiques :
# le module donne le verdict attendu ; le sélecteur seul reconnaît la même cause ;
# le champ transmis par le dispatch vaut le verdict du module ; un sélecteur
# téléchargé seul trouve son module à côté de lui, et refuse de décider sans lui.
#
# Lecture seule, aucun accès cluster, aucun appel réseau. Autonome : mktemp,
# aucune écriture dans le dépôt.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
script="$repo_root/scripts/optio/select-actions.sh"
dispatch="$repo_root/scripts/optio/dispatch.sh"
module="$repo_root/scripts/optio/quota.jq"
fixture="$repo_root/tests/fixtures/optio-quota/cases.json"

command -v jq >/dev/null || { echo "OPTIO_QUOTA_VERDICT=BLOCKED reason=jq_required"; exit 2; }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

fail() {
  echo "OPTIO_QUOTA_VERDICT=FAIL $*" >&2
  exit 1
}

[[ -r "$module" ]] || fail "reason=missing_module path=$module"
[[ -r "$script" ]] || fail "reason=missing_script path=$script"
[[ -r "$fixture" ]] || fail "reason=missing_fixture path=$fixture"

# Le test doit tourner dans la porte locale canonique et dans la porte de la CI.
grep -qx 'tests/harness/optio-quota-verdict-test.sh' "$repo_root/scripts/check-bash-tests.list" ||
  fail "reason=not_listed file=scripts/check-bash-tests.list"
grep -qx 'tests/harness/optio-quota-verdict-test.sh' "$repo_root/scripts/check-bash-tests-ci.list" ||
  fail "reason=not_listed_ci file=scripts/check-bash-tests-ci.list"

# Le dispatch lit le même module : le verdict transmis vient de la même source.
grep -q 'scripts/optio/quota.jq' "$dispatch" || fail "reason=module_not_used_by_dispatch"

# Aucun appel réseau : le sélecteur décide, il ne lit ni Linear ni GitHub.
source_text=$(cat -- "$script") || fail "reason=script_read_failed"
forbidden_call=0
while IFS= read -r source_line; do
  [[ "$source_line" =~ ^[[:space:]]*# ]] && continue
  if [[ "$source_line" =~ (^|[^[:alnum:]_])(curl|wget|nc|ncat|ssh|scp)([^[:alnum:]_]|$)|https?:// ]]; then
    forbidden_call=1
    break
  fi
done <<<"$source_text"
if ((forbidden_call)); then
  fail "reason=network_call_detected"
fi

# jq 1.6 lève une erreur « capture requires a match » quand l'entrée ne correspond
# pas à l'expression régulière ; jq 1.7 renvoie un résultat vide. Le shim rejoue
# jq 1.6 : le verdict ne doit pas dépendre de la version de jq installée.
real_jq="$(command -v jq)"
jq16_bin="$tmp/jq16"
mkdir -p "$jq16_bin"
cat >"$jq16_bin/jq" <<SHIM
#!/usr/bin/env bash
set -euo pipefail
override='def capture(\$re): ([match(\$re)] | if length == 0 then error("capture requires a match") else .[0] | {captures: .captures, namedCaptures: (.captures | map({key: .name, value: .string}) | from_entries)} end); '
args=("\$@")
main=0
for arg in "\${args[@]}"; do
  if [ "\$arg" = "--slurpfile" ]; then main=1; fi
done
if ((main)); then
  last=\$((\${#args[@]} - 1))
  args[\$last]="\$override\${args[\$last]}"
fi
exec "$real_jq" "\${args[@]}"
SHIM
chmod +x "$jq16_bin/jq"

module_lib="$(cat "$module")"

# Le verdict du module, sur le message d'origine d'une tâche. jq lit une entrée
# nulle (-n) : la boucle de lecture des fixtures garde son propre stdin.
verdict_of() {
  jq -rn --arg m "$1" "$module_lib"'$m | quota_recognized'
}

# Les entrées du sélecteur : un ticket dont les deux tâches finies sans PR
# portent le message donné. Un échec de quota ne compte pas comme une tentative
# (le ticket est repris) ; un échec ordinaire compte (le budget est atteint).
inputs_of() { # <message> <verdict transmis ou vide>
  local message=$1 transmitted=$2
  mkdir -p "$tmp/inputs"
  jq -n '{data: {issues: {nodes: [{identifier: "PLT-950", title: "Tâche PLT-950",
        description: "Faire.\n\nDépôt: kube-ops\n", priority: 2,
        createdAt: "2026-01-20T00:00:00.000Z", url: "https://linear.app/boule/issue/PLT-950",
        labels: {nodes: []}, assignee: null, relations: {nodes: []}}]}}}' \
    >"$tmp/inputs/linear.json"
  jq -n --arg m "$message" --argjson t "${transmitted:-null}" '[
    {name: "[PLT-950] Tâche PLT-950", state: "failed", agentType: "pi", errorMessage: $m}
      + (if $t == null then {} else {quotaFailure: $t} end),
    {name: "[PLT-950] Tâche PLT-950 (tentative 2)", state: "failed", agentType: "pi",
      errorMessage: $m} + (if $t == null then {} else {quotaFailure: $t} end)]' \
    >"$tmp/inputs/work.json"
}

# La décision du sélecteur : nombre de tâches créées, puis les motifs d'écart.
decision_of() { # <jq> <message> <verdict transmis ou vide>
  local jqbin=$1 message=$2 transmitted=$3 rc=0
  inputs_of "$message" "$transmitted"
  PATH="$(dirname "$jqbin"):$PATH" bash "$script" --linear "$tmp/inputs/linear.json" \
    --work "$tmp/inputs/work.json" --slots 10 >"$tmp/inputs/out.json" 2>"$tmp/inputs/err" \
    </dev/null || rc=$?
  ((rc == 0)) || fail "reason=selector_failed rc=$rc detail=$(tr '\n' ' ' <"$tmp/inputs/err")"
  jq -r '[(.create_tasks | length), (.skipped | map(.reason) | join(";"))] | join("|")' \
    "$tmp/inputs/out.json"
}

cases=0
while IFS= read -r case; do
  name="$(jq -r '.name' <<<"$case")"
  message="$(jq -r '.message' <<<"$case")"
  want="$(jq -r '.verdict' <<<"$case")"
  got="$(verdict_of "$message")"
  [[ "$got" == "$want" ]] || fail "reason=module_verdict case=$name want=$want got=$got"
  if [ "$want" = "true" ]; then
    expected="1|"
  else
    expected="0|tentatives épuisées : 2 tâches finies sans PR"
  fi
  # La CLI autonome, avec le format d'entrée historique : même cause que le module.
  got="$(decision_of "$real_jq" "$message" "")"
  [[ "$got" == "$expected" ]] || fail "reason=selector_verdict case=$name want=$expected got=$got"
  # jq 1.6 : même verdict, même décision.
  got="$(decision_of "$jq16_bin/jq" "$message" "")"
  [[ "$got" == "$expected" ]] || fail "reason=selector_verdict_jq16 case=$name want=$expected got=$got"
  # Le champ transmis par le dispatch vaut le verdict du module : même décision.
  got="$(decision_of "$real_jq" "$message" "$want")"
  [[ "$got" == "$expected" ]] || fail "reason=transmitted_verdict case=$name want=$expected got=$got"
  cases=$((cases + 1))
done < <(jq -c '.cases[]' "$fixture")

# Un sélecteur téléchargé seul trouve son module à côté de lui.
alone="$tmp/alone"
mkdir -p "$alone"
cp "$script" "$alone/select-actions.sh"
cp "$module" "$alone/quota.jq"
inputs_of "Pi run aborted: quota_exhausted: gateway token allowance" ""
rc=0
bash "$alone/select-actions.sh" --linear "$tmp/inputs/linear.json" \
  --work "$tmp/inputs/work.json" --slots 10 >"$tmp/alone/out.json" 2>"$tmp/alone/err" \
  </dev/null || rc=$?
((rc == 0)) || fail "reason=selector_alone_failed detail=$(tr '\n' ' ' <"$tmp/alone/err")"
got="$(jq -r '[(.create_tasks | length), (.skipped | length)] | join("|")' "$tmp/alone/out.json")"
[[ "$got" == "1|0" ]] || fail "reason=selector_alone got=$got"

# Sans le module, le sélecteur refuse au lieu de décider sans verdict.
alone_missing="$tmp/alone-missing"
mkdir -p "$alone_missing"
cp "$script" "$alone_missing/select-actions.sh"
rc=0
bash "$alone_missing/select-actions.sh" --linear "$tmp/inputs/linear.json" \
  --work "$tmp/inputs/work.json" --slots 10 >/dev/null 2>"$alone_missing/err" </dev/null || rc=$?
[[ "$rc" == "2" ]] || fail "reason=missing_module_rc rc=$rc"
grep -q "shared quota module is missing" "$alone_missing/err" ||
  fail "reason=missing_module_message err=$(tr '\n' ' ' <"$alone_missing/err")"

if command -v shellcheck >/dev/null; then
  shellcheck -s bash "$script" "$0" || fail "reason=shellcheck_failed"
fi

echo "OPTIO_QUOTA_VERDICT=PASS cases=$cases"
