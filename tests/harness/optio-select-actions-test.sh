#!/usr/bin/env bash
# PLT-522 : le script scripts/optio/select-actions.sh applique les étapes 2 à 7
# de docs/operations/optio-intake.md de façon déterministe. Ce test le joue sur
# des fixtures et compare la sortie à la sortie attendue.
#
# Chaque fixture de tests/fixtures/optio-select/ est un fichier unique :
#   { "slots": 10, "linear": {...}, "work": {...}, "expected": {...} }
# `linear` et `work` sont les deux entrées du script ; `expected` est la sortie
# attendue (mêmes clés que la sortie réelle). Le test écrit les deux entrées
# dans un dossier temporaire et appelle le script avec sa vraie ligne de
# commande, jamais avec un format propriétaire.
#
# Lecture seule, aucun accès cluster, aucun appel réseau. Autonome : mktemp,
# aucune écriture dans le dépôt.
#
# Chaque cas est rejoué deux fois : avec le jq de la machine, puis avec un jq
# qui se comporte comme jq 1.6. Les deux exécutions doivent rendre la même
# sortie, sinon le script dépend de la version de jq installée.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
script="$repo_root/scripts/optio/select-actions.sh"
test_file="$repo_root/tests/harness/optio-select-actions-test.sh"
fixture_dir="$repo_root/tests/fixtures/optio-select"
bash_list="$repo_root/scripts/check-bash-tests.list"

command -v jq >/dev/null || { echo "OPTIO_SELECT_ACTIONS=BLOCKED reason=jq_required"; exit 2; }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# jq 1.6 lève une erreur « capture requires a match » quand l'entrée ne
# correspond pas à l'expression régulière ; jq 1.7 (et 1.8) renvoient un
# résultat vide. Ce shim rejoue le comportement de jq 1.6 : le script doit
# rendre la même décision avec les deux versions, sinon il s'arrête sur le
# premier travail sans PR.
real_jq="$(command -v jq)"
jq16_bin="$tmp/jq16"
mkdir -p "$jq16_bin"
cat >"$jq16_bin/jq" <<SHIM
#!/usr/bin/env bash
# Émulateur de jq 1.6 : capture/1 échoue quand l'entrée ne correspond pas et
# expose les captures nommées sous .namedCaptures.
set -euo pipefail
override='def capture(\$re): ([match(\$re)] | if length == 0 then error("capture requires a match") else .[0] | {captures: .captures, namedCaptures: (.captures | map({key: .name, value: .string}) | from_entries)} end); '
args=("\$@")
main=0
for arg in "\${args[@]}"; do
  if [ "\$arg" = "--slurpfile" ]; then
    main=1
  fi
done
if ((main)); then
  last=\$((\${#args[@]} - 1))
  args[\$last]="\$override\${args[\$last]}"
fi
exec "$real_jq" "\${args[@]}"
SHIM
chmod +x "$jq16_bin/jq"

fail() {
  echo "OPTIO_SELECT_ACTIONS=FAIL $*" >&2
  exit 1
}

[[ -f "$script" ]] || fail "reason=missing_script path=$script"

# Le test doit tourner dans la porte locale canonique.
grep -qx 'tests/harness/optio-select-actions-test.sh' "$bash_list" ||
  fail "reason=not_listed file=scripts/check-bash-tests.list"

# Aucun appel réseau : le script décide, il ne lit ni Linear ni GitHub.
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

mapfile -t cases < <(find "$fixture_dir" -maxdepth 1 -name '*.json' | sort)
((${#cases[@]} >= 8)) || fail "reason=not_enough_cases count=${#cases[@]}"

run_case() {
  local case_file=$1
  local name
  name="$(basename "$case_file" .json)"
  local case_dir="$tmp/$name"
  mkdir -p "$case_dir"
  local slots
  slots="$(jq -r '.slots // 10' "$case_file")"
  jq '.linear' "$case_file" >"$case_dir/linear.json"
  jq '.work' "$case_file" >"$case_dir/work.json"
  jq '.expected' "$case_file" >"$case_dir/expected-raw.json"

  local rc=0
  bash "$script" --linear "$case_dir/linear.json" --work "$case_dir/work.json" \
    --slots "$slots" >"$case_dir/out.json" 2>"$case_dir/err" || rc=$?
  ((rc == 0)) || fail "reason=script_failed case=$name rc=$rc detail=$(tr '\n' ' ' <"$case_dir/err")"

  # La sortie n'expose que les quatre clés du contrat.
  jq -e 'keys == ["create_tasks", "skipped"]' \
    "$case_dir/out.json" >/dev/null ||
    fail "reason=unexpected_output_keys case=$name"

  # Comparaison des fichiers : jq -S neutralise la mise en forme, l'ordre des
  # tableaux reste comparé (c'est lui qui porte le tri explicite).
  jq -S . "$case_dir/expected-raw.json" >"$case_dir/expected.json"
  jq -S . "$case_dir/out.json" >"$case_dir/actual.json"
  if ! diff -u "$case_dir/expected.json" "$case_dir/actual.json" >"$case_dir/diff" 2>&1; then
    cat "$case_dir/diff" >&2
    fail "reason=output_mismatch case=$name"
  fi

  # Sortie stable : deux exécutions donnent le même octet.
  rc=0
  bash "$script" --linear "$case_dir/linear.json" --work "$case_dir/work.json" \
    --slots "$slots" >"$case_dir/out2.json" 2>/dev/null || rc=$?
  ((rc == 0)) || fail "reason=script_failed_on_second_run case=$name rc=$rc"
  cmp -s "$case_dir/out.json" "$case_dir/out2.json" || fail "reason=unstable_output case=$name"

  # jq 1.6 : même décision, même sortie. Sans garde-fou, capture() sur une URL
  # sans numéro de PR arrête le script entier.
  rc=0
  PATH="$jq16_bin:$PATH" bash "$script" --linear "$case_dir/linear.json" \
    --work "$case_dir/work.json" --slots "$slots" \
    >"$case_dir/out-jq16.json" 2>"$case_dir/err-jq16" || rc=$?
  ((rc == 0)) || fail "reason=script_failed_under_jq16 case=$name rc=$rc detail=$(tr '\n' ' ' <"$case_dir/err-jq16")"
  jq -S . "$case_dir/out-jq16.json" >"$case_dir/actual-jq16.json"
  if ! diff -u "$case_dir/expected.json" "$case_dir/actual-jq16.json" >"$case_dir/diff-jq16" 2>&1; then
    cat "$case_dir/diff-jq16" >&2
    fail "reason=output_mismatch_under_jq16 case=$name"
  fi

  echo "  case $name: PASS"
}

for case_file in "${cases[@]}"; do
  run_case "$case_file"
done

# Le nombre de places par défaut est 8 : 7 travaux en cours laissent une place,
# 8 travaux en cours n'en laissent aucune.
default_places() {
  local active=$1
  local expected=$2
  local case_dir="$tmp/default-$active"
  mkdir -p "$case_dir"
  jq -n '{
    data: { issues: { nodes: [ {
      identifier: "PLT-900", title: "Reprise du graphique de latence",
      description: "Reprise du graphique de latence.\n\nDépôt: kube-ops\n",
      priority: 1, createdAt: "2026-01-01T00:00:00.000Z",
      url: "https://linear.app/boule/issue/PLT-900",
      labels: { nodes: [ { name: "wip:optio" } ] },
      assignee: null, relations: { nodes: [] }
    } ] } }
  }' >"$case_dir/linear.json"
  jq -n --argjson n "$active" '{
    works: [ range(0; $n) as $i | {
      name: ("[PLT-" + (100 + $i | tostring) + "] travail"),
      state: "running"
    } ]
  }' >"$case_dir/work.json"
  local rc=0
  bash "$script" --linear "$case_dir/linear.json" --work "$case_dir/work.json" \
    >"$case_dir/out.json" 2>"$case_dir/err" || rc=$?
  ((rc == 0)) || fail "reason=script_failed case=default-places rc=$rc"
  jq -e --argjson n "$expected" '.create_tasks | length == $n' "$case_dir/out.json" >/dev/null ||
    fail "reason=unexpected_default_places active=$active expected_tasks=$expected"
}

default_places 7 1
default_places 8 0

# PLT-651 : seule une tâche « running » sans activité depuis 3 h rend sa place, jamais son
# âge ; au plus 2 places rendues, quel que soit le nombre de tâches figées.
stale_places() { # <nom> <programme jq des travaux> <places> <tickets attendus>
  local case_dir="$tmp/stale-$1"
  mkdir -p "$case_dir"
  jq -n '{data: {issues: {nodes: [{
    identifier: "PLT-900", title: "Reprise du graphique de latence",
    description: "Reprise du graphique de latence.\n\nDépôt: kube-ops\n",
    priority: 1, createdAt: "2026-01-01T00:00:00.000Z",
    url: "https://linear.app/boule/issue/PLT-900",
    labels: {nodes: [{name: "wip:optio"}]},
    assignee: null, relations: {nodes: []}
  }]}}}' >"$case_dir/linear.json"
  jq -n 'def ago($s): now - $s | floor | todate;
    def w($state; $extra): {name: "[PLT-800] travail", state: $state, startedAt: ago(172800)} + $extra;
    {works: ('"$2"')}' >"$case_dir/work.json"
  local rc=0
  bash "$script" --linear "$case_dir/linear.json" --work "$case_dir/work.json" \
    --slots "$3" >"$case_dir/out.json" 2>"$case_dir/err" || rc=$?
  ((rc == 0)) || fail "reason=script_failed case=stale-$1 rc=$rc detail=$(tr '\n' ' ' <"$case_dir/err")"
  jq -e --argjson n "$4" '(.create_tasks | length) == $n' "$case_dir/out.json" >/dev/null ||
    fail "reason=unexpected_stale_places case=$1 expected_tasks=$4 out=$(cat "$case_dir/out.json")"
}

stale_places idle '[w("running"; {lastActivityAt: ago(14400)})]' 1 1
stale_places alive '[w("running"; {lastActivityAt: ago(600)})]' 1 0
stale_places none '[w("running"; {})]' 1 0
stale_places queued '[w("queued"; {lastActivityAt: ago(90000)})]' 1 0
stale_places pending '[w("pending"; {lastActivityAt: ago(90000)})]' 1 0
stale_places local '[w("running"; {lastActivityAt: ago(90000), runTarget: "local"})]' 1 0
stale_places cap-two '[range(2) | w("running"; {lastActivityAt: ago(14400)})]' 1 1
stale_places cap-three '[range(3) | w("running"; {lastActivityAt: ago(14400)})]' 1 0
stale_places cap-many '[range(40) | w("running"; {lastActivityAt: ago(14400)})]' 3 0

# Dix passages de suite : chaque tâche créée se fige avant le passage suivant. Le total des
# tâches actives s'arrête à places + 2, il ne croît pas de 3 par cohorte.
passes="$tmp/stale-passes"
mkdir -p "$passes"
echo '{"works":[]}' >"$passes/work.json"
for pass in $(seq 1 10); do
  jq -n --argjson p "$pass" '{data: {issues: {nodes: [range(5) | "PLT-\($p * 10 + .)" as $id
    | {identifier: $id, title: "Travail", description: "Dépôt: kube-ops\n", priority: 1,
       createdAt: "2026-01-01T00:00:00.000Z", url: ("https://linear.app/boule/issue/" + $id),
       labels: {nodes: [{name: "wip:optio"}]}, assignee: null, relations: {nodes: []}}]}}}' >"$passes/linear.json"
  bash "$script" --linear "$passes/linear.json" --work "$passes/work.json" --slots 3 >"$passes/out.json" ||
    fail "reason=script_failed case=stale-passes pass=$pass"
  jq --slurpfile out "$passes/out.json" '.works += [$out[0].create_tasks[]
    | {name: .name, state: "running", lastActivityAt: (now - 14400 | floor | todate)}]' \
    "$passes/work.json" >"$passes/work.tmp"
  mv "$passes/work.tmp" "$passes/work.json"
done
jq -e '.works | length == 5' "$passes/work.json" >/dev/null ||
  fail "reason=unbounded_active_tasks total=$(jq '.works | length' "$passes/work.json")"

# PLT-915 : jamais plus d'actions que de places libres. Une PR verte ouverte ne réserve
# aucune place (ni revue ni correction) : les places libres vont toutes aux tickets.
open_pr_case() { # <places> <créations attendues>
  local case_dir="$tmp/open-pr-$1"
  mkdir -p "$case_dir"
  jq -n '{data: {issues: {nodes: [range(1; 5) | {identifier: "PLT-\(300 + .)", title: "Travail \(.)",
    description: "Texte.\n\nDépôt: kube-ops\n", priority: 3, createdAt: "2026-01-01T00:00:00.000Z",
    url: "https://linear.app/boule/issue/PLT-\(300 + .)/travail", labels: {nodes: [{name: "wip:optio"}]},
    assignee: null, relations: {nodes: []}}]}}}' >"$case_dir/linear.json"
  jq -n '{works: [
    {name: "[PLT-1] travail", state: "pr_opened", repoUrl: "", prNumber: 42,
     prUrl: "https://github.com/SmadjaPaul/kube-ops/pull/42", prChecksStatus: "passing", headSha8: "bbbb2222"},
    {name: "[PLT-2] travail", state: "running", repoUrl: ""}]}' >"$case_dir/work.json"
  bash "$script" --linear "$case_dir/linear.json" --work "$case_dir/work.json" --slots "$1" \
    >"$case_dir/out.json" || fail "reason=script_failed case=open-pr-$1"
  jq -e --argjson n "$2" 'keys == ["create_tasks", "skipped"] and (.create_tasks | length) == $n' \
    "$case_dir/out.json" >/dev/null ||
    fail "reason=actions_exceed_free_slots case=open-pr-$1 out=$(cat "$case_dir/out.json")"
}
open_pr_case 0 0
open_pr_case 1 0
open_pr_case 2 1
open_pr_case 3 2
open_pr_case 9 4

# PLT-680 / PLT-603 : deux erreurs de quota restent hors du compte de tentatives.
pi_echo() { # <dernière ligne de stderr> <tickets attendus> [préfixe du message]
  local case_dir="$tmp/pi-echo-$2"
  local prefix=${3:-"Pi run aborted"}
  mkdir -p "$case_dir"
  jq -n '{data: {issues: {nodes: [{identifier: "PLT-900", title: "Travail", description: "Dépôt: kube-ops\n",
    priority: 1, createdAt: "2026-01-01T00:00:00.000Z", url: "https://linear.app/boule/issue/PLT-900",
    labels: {nodes: [{name: "wip:optio"}]}, assignee: null, relations: {nodes: []}}]}}}' >"$case_dir/linear.json"
  jq -n --arg m "$prefix

Agent stderr (last 8 KB):
${1}" '{works: [range(2) | {name: "[PLT-900] Travail", state: "failed", agentType: "pi", errorMessage: $m}]}' \
    >"$case_dir/work.json"
  bash "$script" --linear "$case_dir/linear.json" --work "$case_dir/work.json" >"$case_dir/out.json" ||
    fail "reason=script_failed case=pi-echo-$2"
  jq -e --argjson n "$2" '(.create_tasks | length) == $n' "$case_dir/out.json" >/dev/null ||
    fail "reason=unexpected_pi_quota case=pi-echo-$2 out=$(cat "$case_dir/out.json")"
}
pi_echo 'error: test failed' 0
pi_echo '{"event":"pi_runner_error","message":"rate_limited: gateway 429 (usage limit)"}' 1
pi_echo 'error: test failed' 1 "You've hit your weekly limit · resets Dec 6, 5am (UTC)"
# Même règle que dispatch.sh et triage.py : error_max_turns cité après « Agent stderr » ne dépense pas le budget.
pi_echo 'grep error_max_turns' 1 "You've hit your weekly limit · resets Dec 6, 5am (UTC)"

# PLT-603, assoupli : une tâche Pi finie sur error_max_turns repart une fois à neuf ;
# après deux, plus aucune tentative.
pi_turns="$tmp/pi-turns"
mkdir -p "$pi_turns"
jq -n '{data: {issues: {nodes: [{identifier: "PLT-900", title: "Travail", description: "Dépôt: kube-ops\n",
  priority: 1, createdAt: "2026-01-01T00:00:00.000Z", url: "https://linear.app/boule/issue/PLT-900",
  labels: {nodes: [{name: "wip:optio"}]}, assignee: null, relations: {nodes: []}}]}}}' >"$pi_turns/linear.json"
jq -n '{works: [{name: "[PLT-900] Travail", state: "failed", agentType: "pi",
  errorMessage: "max_turns: Pi turn limit reached (150) (error_max_turns)"}]}' >"$pi_turns/work.json"
bash "$script" --linear "$pi_turns/linear.json" --work "$pi_turns/work.json" >"$pi_turns/out.json" ||
  fail "reason=script_failed case=pi-turns"
jq -e '(.create_tasks | length) == 1' "$pi_turns/out.json" >/dev/null ||
  fail "reason=no_second_try_after_turn_cap out=$(cat "$pi_turns/out.json")"
jq -n '{works: [range(2) | {name: "[PLT-900] Travail", state: "failed", agentType: "pi",
  errorMessage: "max_turns: Pi turn limit reached (150) (error_max_turns)"}]}' >"$pi_turns/work.json"
bash "$script" --linear "$pi_turns/linear.json" --work "$pi_turns/work.json" >"$pi_turns/out.json" ||
  fail "reason=script_failed case=pi-turns-2"
jq -e '(.create_tasks | length) == 0 and (.skipped | length) == 1' "$pi_turns/out.json" >/dev/null ||
  fail "reason=relaunched_after_turn_cap out=$(cat "$pi_turns/out.json")"
# D-2026-12-17-01 : la relance sur place (/retry) a consommé l'unique relance, pas de tentative 2.
jq -n '{works: [{name: "[PLT-900] Travail", state: "failed", agentType: "pi", turnStops: 2,
  errorMessage: "max_turns: Pi turn limit reached (150) (error_max_turns)"}]}' >"$pi_turns/work.json"
bash "$script" --linear "$pi_turns/linear.json" --work "$pi_turns/work.json" >"$pi_turns/out.json" ||
  fail "reason=script_failed case=pi-turns-retried"
jq -e '(.create_tasks | length) == 0 and (.skipped[0].reason | test("error_max_turns"))' "$pi_turns/out.json" >/dev/null ||
  fail "reason=second_relaunch_after_retry out=$(cat "$pi_turns/out.json")"

# --repos limite les tickets aux dépôts configurés dans Optio.
# D-2026-12-17-01, tranche suivante (PLT-642) : le budget de tours se compte par tranche. La tranche livrée ne
# compte pas ; au second arrêt de la tranche en cours, aucune tâche neuve.
next_turns="$tmp/next-turns"
mkdir -p "$next_turns"
jq -n '{data: {issues: {nodes: [{identifier: "PLT-900", title: "Reprise", description: "Dépôt: kube-ops",
  priority: 2, labels: {nodes: [{name: "wip:optio"}]},
  nextTranche: ["https://github.com/SmadjaPaul/kube-ops/pull/1"]}]}}}' >"$next_turns/linear.json"
# nom | arrêts de la tranche livrée | arrêts de la tranche suivante (- : pas de tâche) | tâches attendues
for variant in "delivered-only|0|-|1" "delivered-had-stops|2|-|1" "first-stop|0|1|1" "second-stop|0|2|0"; do
  IFS='|' read -r label first second want <<<"$variant"
  jq -n --argjson first "$first" --arg second "$second" '{works: ([{name: "[PLT-900] Reprise", state: "completed",
      hadPr: true, turnStops: $first, errorMessage: (if $first > 0 then "(error_max_turns)" else "" end)}]
    + if $second == "-" then [] else [{name: "[PLT-900] Reprise (tranche 2)", state: "failed", agentType: "pi",
      turnStops: ($second | tonumber), errorMessage: "(error_max_turns)"}] end)}' >"$next_turns/work.json"
  bash "$script" --linear "$next_turns/linear.json" --work "$next_turns/work.json" >"$next_turns/out.json" ||
    fail "reason=script_failed case=next-turns-$label"
  jq -e --argjson want "$want" '(.create_tasks | length) == $want' "$next_turns/out.json" >/dev/null ||
    fail "reason=next_tranche_turn_budget case=$label out=$(cat "$next_turns/out.json")"
done

jq -n '{data: {issues: {nodes: [
  {identifier: "PLT-950", title: "Site", description: "Dépôt: website\n", priority: 1},
  {identifier: "PLT-951", title: "Atlas", description: "Dépôt: Atlas\n", priority: 1}
]}}}' >"$tmp/repos-linear.json"
printf '%s\n' '{"works":[]}' >"$tmp/repos-work.json"
bash "$script" --linear "$tmp/repos-linear.json" --work "$tmp/repos-work.json" \
  --repos "kube-ops,atlas" >"$tmp/repos-out.json"
jq -e '(.create_tasks | map(.identifier)) == ["PLT-951"]
  and .skipped == [{id: "PLT-950", reason: "dépôt non configuré dans Optio : website",
                    rule: "dépôt non admis", motif: "website"}]' \
  "$tmp/repos-out.json" >/dev/null ||
  fail "reason=unexpected_configured_repos out=$(cat "$tmp/repos-out.json")"

# PLT-542 : un rejet par zone porte sa règle et son terme (jamais un extrait du
# ticket) ; un rejet sans règle publiable (assigné) n'en porte pas. Seul un apply sur
# Proxmox ou Talos écarte un ticket (décision de Paul, 30/11) : les autres mots passent.
jq -n '{data: {issues: {nodes: [
  {identifier: "PLT-970", title: "Nœuds", description: "Lancer tofu apply sur la racine Proxmox\nDépôt: homelab-infra\n", priority: 1},
  {identifier: "PLT-971", title: "Apply Talos", description: "Dépôt: homelab-infra\n", priority: 1},
  {identifier: "PLT-973", title: "Garde de secrets", description: "Décision, AGENTS.md, UniFi, .github/workflows, doc Talos\nDépôt: kube-ops\n", priority: 1},
  {identifier: "PLT-972", title: "Pris", description: "Dépôt: kube-ops\n", priority: 1, assignee: {name: "Paul"}}
]}}}' >"$tmp/zone-linear.json"
bash "$script" --linear "$tmp/zone-linear.json" --work "$tmp/repos-work.json" >"$tmp/zone-out.json"
jq -e '[.create_tasks[].identifier] == ["PLT-973"]
  and .skipped == [
    {id: "PLT-970", reason: "zone interdite citée : apply Proxmox ou Talos", rule: "zone interdite", motif: "apply Proxmox ou Talos"},
    {id: "PLT-971", reason: "zone interdite citée : apply Proxmox ou Talos", rule: "zone interdite", motif: "apply Proxmox ou Talos"},
    {id: "PLT-972", reason: "assigné"}]' \
  "$tmp/zone-out.json" >/dev/null ||
  fail "reason=unexpected_zone_rejections out=$(cat "$tmp/zone-out.json")"

# PLT-639 : PLT-442 cite Proxmox, des épinglages de version et une adresse dont le slug contient
# « plan-apply-plan » : il passe. Chaque formulation d'un apply sur Proxmox ou Talos reste écartée.
jq -n '{data: {issues: {nodes: [
  {identifier: "PLT-990", title: "CI ARC : scale set kube-ops sans jeton pour les jobs hébergés, et branchement de drift.py --local", description: "Dérive supplémentaire node@26.14.0, python@3.15.3, talosctl@1.14.7, terraform@1.17.3 : reprendre artifact existant, pas de branche doublon.\n#975 Proxmox STATIC vert mais plan ARC SKIPPED, ne pas merger sans plan VM101 non destructif.\nporteur du besoin « runner à identité minimale » des tickets ARC <issue id=\"ee488fb9\" label=\"PLT-294\" href=\"https://linear.app/boule/issue/PLT-294/arc-stripe-profil-dauth-jeton-doppler-dedie-admission-plan-apply-plan\" /> et <issue id=\"8fd3dc03\" label=\"PLT-295\" href=\"https://linear.app/boule/issue/PLT-295/arc-google-cloud-build-identite-gcp-pour-arc-wif-admission-plan-plan\" />.\nDépôt: kube-ops\n", priority: 2},
  {identifier: "PLT-960", title: "Hôte", description: "tofu apply sur https://pve.proxmox.lan:8006\nDépôt: kube-ops\n", priority: 1},
  {identifier: "PLT-961", title: "Hôte", description: "Lancer terraform apply sur https://talos-node-3.lan\nDépôt: kube-ops\n", priority: 1},
  {identifier: "PLT-962", title: "Hôte", description: "tofu apply https://talos.lan/x\nDépôt: kube-ops\n", priority: 1},
  {identifier: "PLT-963", title: "Jeton", description: "talos@1.9 apply\nDépôt: kube-ops\n", priority: 1},
  {identifier: "PLT-964", title: "Jeton", description: "tofu apply talos@1.9.0 node\nDépôt: kube-ops\n", priority: 1},
  {identifier: "PLT-991", title: "Talos : mise à jour du nœud 3", description: "Appliquer la config machine\nDépôt: kube-ops\n", priority: 1},
  {identifier: "PLT-992", title: "Config", description: "talosctl apply-config --insecure -n 10.0.0.5\nDépôt: kube-ops\n", priority: 1},
  {identifier: "PLT-993", title: "Racine", description: "Lancer tofu apply sur la racine, puis redémarrer le contrôleur sur le cluster Proxmox\nDépôt: kube-ops\n", priority: 1},
  {identifier: "PLT-994", title: "Cluster", description: "Proxmox : lancer tofu\napply\nDépôt: kube-ops\n", priority: 1},
  {identifier: "PLT-995", title: "Outil", description: "Proxmox avec tofu.\nDépôt: kube-ops\n", priority: 1},
  {identifier: "PLT-996", title: "Outil", description: "Proxmox (tofu)\nDépôt: kube-ops\n", priority: 1},
  {identifier: "PLT-997", title: "Outil", description: "Talos puis terraform\nDépôt: kube-ops\n", priority: 1},
  {identifier: "PLT-998", title: "Ressource", description: "talos_machine_configuration_apply\nDépôt: kube-ops\n", priority: 1},
  {identifier: "PLT-999", title: "Forme", description: "Proxmox : applies, applied, applique, appliqué\nDépôt: kube-ops\n", priority: 1},
  {identifier: "PLT-989", title: "Ticket sain", description: "Talos sans autre mot\nDépôt: kube-ops\n", priority: 1}
]}}}' >"$tmp/zone2-linear.json"
bash "$script" --linear "$tmp/zone2-linear.json" --work "$tmp/repos-work.json" >"$tmp/zone2-out.json"
jq -e '([.create_tasks[].identifier] | sort) == ["PLT-989", "PLT-990"]
  and ([.skipped[] | select(.rule == "zone interdite") | .id] | sort)
      == ["PLT-960", "PLT-961", "PLT-962", "PLT-963", "PLT-964", "PLT-991", "PLT-992", "PLT-993", "PLT-994", "PLT-995", "PLT-996", "PLT-997", "PLT-998", "PLT-999"]' \
  "$tmp/zone2-out.json" >/dev/null ||
  fail "reason=unexpected_zone_pinning out=$(cat "$tmp/zone2-out.json")"

# Un long ticket qui ne correspond qu'à un motif ne fait pas échouer le passage.
jq -n '{data: {issues: {nodes: [
  {identifier: "PLT-980", title: "Long", description: (("Texte de ticket sans rapport. " * 4000) + "\nDépôt: kube-ops\n"), priority: 1},
  {identifier: "PLT-981", title: "Long Talos", description: (("Talos et rien. " * 4000) + "\nDépôt: kube-ops\n"), priority: 2}
]}}}' >"$tmp/long-linear.json"
bash "$script" --linear "$tmp/long-linear.json" --work "$tmp/repos-work.json" >"$tmp/long-out.json" ||
  fail "reason=long_ticket_breaks_selection"
jq -e '[.create_tasks[].identifier] == ["PLT-980", "PLT-981"]' "$tmp/long-out.json" >/dev/null ||
  fail "reason=long_ticket_rejected out=$(jq -c .skipped "$tmp/long-out.json")"

# Usage : sortie 2 sur une entrée absente, illisible ou invalide.
printf '%s\n' '{"works":[]}' >"$tmp/empty-work.json"
printf '%s\n' 'pas du json' >"$tmp/broken.json"
expect_rc() {
  local want=$1
  shift
  local rc=0
  bash "$script" "$@" >/dev/null 2>&1 || rc=$?
  ((rc == want)) || fail "reason=unexpected_rc want=$want got=$rc args=$*"
}
expect_rc 2 --work "$tmp/empty-work.json"
expect_rc 2 --linear "$tmp/absent.json" --work "$tmp/empty-work.json"
expect_rc 2 --linear "$tmp/broken.json" --work "$tmp/empty-work.json"
expect_rc 2 --linear "$tmp/empty-work.json" --work "$tmp/broken.json"
expect_rc 2 --linear "$tmp/empty-work.json" --work "$tmp/empty-work.json" --slots abc
expect_rc 2 --linear "$tmp/empty-work.json" --work "$tmp/empty-work.json" --slots -1
expect_rc 2 --linear "$tmp/empty-work.json" --work "$tmp/empty-work.json" --unknown-flag

if command -v shellcheck >/dev/null; then
  shellcheck -s bash "$script" "$test_file" || fail "reason=shellcheck_failed"
fi

echo "OPTIO_SELECT_ACTIONS=PASS cases=${#cases[@]}"
