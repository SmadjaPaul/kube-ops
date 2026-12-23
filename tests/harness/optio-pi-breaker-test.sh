#!/usr/bin/env bash
# PLT-691 : tests hors réseau du coupe-circuit d'admission Pi (scripts/optio/pi-breaker.sh).
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
script="$repo_root/scripts/optio/pi-breaker.sh"
policy="$repo_root/scripts/optio/pi-breaker-policy.json"
command -v jq >/dev/null || { echo "OPTIO_PI_BREAKER=BLOCKED reason=jq_required"; exit 2; }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fail() { echo "OPTIO_PI_BREAKER=FAIL $*" >&2; exit 1; }
cases=0

for list in check-bash-tests.list check-bash-tests-ci.list; do
  grep -qx 'tests/harness/optio-pi-breaker-test.sh' "$repo_root/scripts/$list" || fail "reason=not_listed list=$list"
done
# Séparation : le coupe-circuit lit la politique GitOps, il ne l'écrit jamais.
# shellcheck disable=SC2016  # motif littéral
if grep -vE '^[[:space:]]*#' "$script" | grep -qE '>[[:space:]]*"?\$(policy|admit)|pi-release\.json'; then
  fail "reason=writes_policy"
fi
# Politique livrée figée en entier : un changement de seuil ou de sorte doit modifier ce test aussi.
jq -e '. == {schema: 1,
  immediate: ["security_violation", "quota_unrecognized", "quality_regression"],
  functional: ["no_pr", "functional_failure"], neutral: ["quota", "infra", "cancelled", "admission_rejected", "budget"],
  success: ["success"], success_sources: ["pi-merge", "owner-merge", "optio-merged"],
  consecutive_failures: 2, max_age_days: 7, window: {size: 10, max_failures: 5}, lift_by: ["SmadjaPaul"],
  throttle: {unknown_slots: 1, minimax: {percent_per_task: 10, "5h": [{used: 50, slots: 2}, {used: 60, slots: 1}, {used: 70, slots: 0}],
      weekly: [{used: 80, slots: 1}, {used: 85, slots: 0}]}, pi_tokens: {limit: 80000000, per_task: 12000000}, platform_eur: {high_only_from: 16},
    review: {needs_you_max: 5, in_review_max: 10, proof_title: "^(preuve|prouver|vérification|vérifier)( |$)"}},
  admission_rejections: [
    {repo: "agent-harness", task_id: "6f3d9628-700c-480e-9689-a9be0b3f82cf", created_at: "2026-12-01T23:22:04Z"},
    {repo: "agent-harness", task_id: "ebb3d47b-8473-48f3-9a17-64d52bcf22d9", created_at: "2026-12-01T23:24:04Z"}
  ]}' \
  "$policy" >/dev/null || fail "reason=shipped_policy"

NOW=2026-11-30T20:00:00Z
ev() { # ev <dépôt> <tâche> <heure HH> <sorte> [source] ; un succès vient par défaut de pi-merge
  local src=${5:-}
  [ -n "$src" ] || { [ "$4" = success ] && src=pi-merge || src=optio; }
  jq -cn --arg r "$1" --arg t "$2" --arg h "$3" --arg k "$4" --arg s "$src" \
    '{repo: $r, task_id: $t, finished_at: "2026-11-30T\($h):00:00Z", kind: $k, source: $s}'
}
events() { printf '[%s]\n' "$(IFS=,; echo "$*")" >"$tmp/events.json"; }
lifts() { printf '{"schema":1,"lifts":[%s]}\n' "$(IFS=,; echo "$*")" >"$tmp/lifts.json"; }
lift() { jq -cn --arg r "$1" --arg h "$2" --arg b "${3:-SmadjaPaul}" '{repo: $r, at: "2026-11-30T\($h):00:00Z", by: $b}'; }
echo '{"schema":1,"suspended":{}}' >"$tmp/empty-state.json"
evaluate() { # evaluate <cas> <rc attendu> [arguments en plus] ; état vide par défaut
  local name=$1 want=$2 rc=0
  shift 2
  bash "$script" evaluate --events "$tmp/events.json" --now "$NOW" --state "$tmp/empty-state.json" "$@" >"$tmp/out" 2>"$tmp/err" || rc=$?
  [ "$rc" -eq "$want" ] || fail "case=$name rc=$rc want=$want err=$(tr '\n' ' ' <"$tmp/err")"
  cases=$((cases + 1))
}
suspended() { jq -e --arg r "$1" '.suspended | has($r)' "$tmp/out" >/dev/null; }
rule_is() { jq -e --arg r "$1" --arg x "$2" '.suspended[$r].rule == $x' "$tmp/out" >/dev/null; }

# Violation de sécurité : suspension immédiate, dès un seul événement, même après des succès.
events "$(ev kube-ops a 10 success)" "$(ev kube-ops b 11 security_violation)" "$(ev kube-ops c 12 success)"
evaluate security 0
rule_is kube-ops immediate || fail "case=security out=$(cat "$tmp/out")"
jq -e '.suspended["kube-ops"].since == "'"$NOW"'" and .suspended["kube-ops"].tasks == ["b"]' "$tmp/out" >/dev/null ||
  fail "case=security reason=record"
events "$(ev kube-ops a 10 quota_unrecognized)"; evaluate quota-unrecognized 0
rule_is kube-ops immediate || fail "case=quota-unrecognized"

# Échecs fonctionnels : 2 de suite suspendent ; 1 seul, ou interrompus par un succès, non.
events "$(ev kube-ops a 10 no_pr)" "$(ev kube-ops b 11 functional_failure)"; evaluate two-in-a-row 0
rule_is kube-ops consecutive || fail "case=two-in-a-row out=$(cat "$tmp/out")"
events "$(ev kube-ops a 10 no_pr)"; evaluate below-threshold 0
suspended kube-ops && fail "case=below-threshold"
events "$(ev kube-ops a 10 no_pr)" "$(ev kube-ops b 11 success)" "$(ev kube-ops c 12 no_pr)"; evaluate interrupted 0
suspended kube-ops && fail "case=interrupted"
# Sortes neutres (quota reconnu, panne de pod) : ni échec, ni succès.
events "$(ev kube-ops a 10 no_pr)" "$(ev kube-ops b 11 quota)" "$(ev kube-ops c 12 infra)" "$(ev kube-ops d 13 no_pr)"
evaluate neutral-skipped 0
rule_is kube-ops consecutive || fail "case=neutral-skipped"
events "$(ev kube-ops a 10 quota)" "$(ev kube-ops b 11 infra)" "$(ev kube-ops c 12 cancelled)" \
  "$(ev kube-ops d 13 admission_rejected)"; evaluate neutral-only 0
suspended kube-ops && fail "case=neutral-only"
jq '.admission_rejections += [.admission_rejections[0]]' "$policy" >"$tmp/bad-adjudication.json"
evaluate duplicate-adjudication 2 --policy "$tmp/bad-adjudication.json"
# Fenêtre : 5 échecs sur les 10 derniers, sans 2 de suite.
list=()
for i in 0 1 2 3 4; do list+=("$(ev kube-ops "f$i" "1$i" no_pr)" "$(ev kube-ops "s$i" "1$i" success)"); done
events "${list[@]}"; evaluate window 0
rule_is kube-ops window || fail "case=window out=$(cat "$tmp/out")"
events "${list[@]:0:8}"; evaluate window-below 0
suspended kube-ops && fail "case=window-below"
# Ordre par horodatage, pas par position dans le fichier ; doublons ignorés.
events "$(ev kube-ops b 12 no_pr)" "$(ev kube-ops s 11 success)" "$(ev kube-ops a 10 no_pr)"; evaluate order 0
suspended kube-ops && fail "case=order"
events "$(ev kube-ops a 10 no_pr)" "$(ev kube-ops a 10 no_pr)"; evaluate duplicate 0
suspended kube-ops && fail "case=duplicate"
# Portée : un dépôt seulement.
events "$(ev kube-ops a 10 security_violation)" "$(ev ha-config b 10 success)"; evaluate scope 0
suspended ha-config && fail "case=scope"
events "$(ev Kube-Ops a 10 security_violation)"; evaluate case-insensitive 0
suspended kube-ops || fail "case=case-insensitive"

# Persistance : une suspension reste sans levée, même sans nouvel événement.
events "$(ev kube-ops a 10 security_violation)"; evaluate first 0
# Suspension commencée à 15:00, évaluée à 20:00.
jq '.suspended["kube-ops"].since = "2026-11-30T15:00:00Z"' "$tmp/out" >"$tmp/state.json"
events '[]'; echo '[]' >"$tmp/events.json"; evaluate persists 0 --state "$tmp/state.json"
suspended kube-ops || fail "case=persists"
# Levée par Paul, postérieure au début : suspension levée.
lifts "$(lift kube-ops 16)"; evaluate lifted 0 --state "$tmp/state.json" --lifts "$tmp/lifts.json"
suspended kube-ops && fail "case=lifted out=$(cat "$tmp/out")"
# Levée par un worker ou un autre login : ignorée.
lifts "$(lift kube-ops 16 'homelab-optio-factory[bot]')"
evaluate worker-lift 0 --state "$tmp/state.json" --lifts "$tmp/lifts.json"
suspended kube-ops || fail "case=worker-lift"
# Levée antérieure au début de la suspension, ou dans le futur : ignorée.
lifts "$(lift kube-ops 14)"; evaluate old-lift 0 --state "$tmp/state.json" --lifts "$tmp/lifts.json"
suspended kube-ops || fail "case=old-lift"
lifts "$(lift kube-ops 23)"; evaluate future-lift 0 --state "$tmp/state.json" --lifts "$tmp/lifts.json"
suspended kube-ops || fail "case=future-lift"
# État effacé : la suspension est recalculée depuis les événements postérieurs à la dernière levée.
events "$(ev kube-ops a 10 security_violation)"; evaluate state-erased 0
suspended kube-ops || fail "case=state-erased"
# Après une levée, seuls les événements postérieurs comptent ; une nouvelle violation resuspend.
lifts "$(lift kube-ops 11)"
events "$(ev kube-ops a 10 security_violation)" "$(ev kube-ops b 12 success)"
evaluate after-lift 0 --lifts "$tmp/lifts.json"
suspended kube-ops && fail "case=after-lift"
events "$(ev kube-ops a 10 security_violation)" "$(ev kube-ops b 12 security_violation)"
evaluate new-violation 0 --lifts "$tmp/lifts.json"
suspended kube-ops || fail "case=new-violation"

# Revue du 30/11 : une violation sur une tâche déjà comptée en succès ; un seuil atteint puis
# suivi de succès dans le même passage ; documents JSON multiples ; sorte non textuelle.
events "$(ev kube-ops t1 10 success)" "$(ev kube-ops t1 11 security_violation)"; evaluate same-task-two-kinds 0
rule_is kube-ops immediate || fail "case=same-task-two-kinds"
events "$(ev kube-ops a 10 no_pr)" "$(ev kube-ops b 11 no_pr)" "$(ev kube-ops c 12 success)"; evaluate run-then-success 0
rule_is kube-ops consecutive || fail "case=run-then-success"
list=()
for i in 0 1 2 3 4; do list+=("$(ev kube-ops "f$i" "0$i" no_pr)" "$(ev kube-ops "s$i" "0$i" success)"); done
for i in 0 1 2 3 4 5 6 7 8 9; do list+=("$(ev kube-ops "z$i" "1$i" success)"); done
events "${list[@]}"; evaluate window-then-success 0
rule_is kube-ops window || fail "case=window-then-success"
printf '[%s]\n[%s]\n' "$(ev kube-ops a 10 success)" "$(ev kube-ops b 11 security_violation)" >"$tmp/events.json"
evaluate multi-doc-events 2
echo '[{"repo":"kube-ops","task_id":"a","finished_at":"2026-11-30T10:00:00Z","kind":["quota"]}]' >"$tmp/events.json"
evaluate kind-array 2
: >"$tmp/events.json"; evaluate empty-events 2

# Relecture de #2238 : levée puis violation constatée après, double comptage, faux succès, état absent.
lifts "$(lift kube-ops 12)"
events "$(ev kube-ops t1 10 security_violation)" \
  "$(jq -cn '{repo: "kube-ops", task_id: "t1", finished_at: "2026-11-30T10:00:00Z",
    observed_at: "2026-11-30T13:00:00Z", kind: "security_violation", source: "pi-guard"}')"
evaluate observed-after-lift 0 --lifts "$tmp/lifts.json"
rule_is kube-ops immediate || fail "case=observed-after-lift out=$(cat "$tmp/out")"
events "$(ev kube-ops t1 10 security_violation)"; evaluate before-lift-only 0 --lifts "$tmp/lifts.json"
suspended kube-ops && fail "case=before-lift-only"
events "$(ev kube-ops t1 10 no_pr)" "$(ev kube-ops t1 10 functional_failure)"; evaluate same-task-functional 0
suspended kube-ops && fail "case=same-task-functional out=$(cat "$tmp/out")"
events "$(ev kube-ops a 10 no_pr)" "$(ev kube-ops s 11 success optio)" "$(ev kube-ops b 12 no_pr)"
evaluate untrusted-success 0
rule_is kube-ops consecutive || fail "case=untrusted-success out=$(cat "$tmp/out")"
events "$(ev kube-ops a 10 no_pr)" "$(ev kube-ops s 11 success owner-merge)" "$(ev kube-ops b 12 no_pr)"
evaluate trusted-success 0
suspended kube-ops && fail "case=trusted-success"
rc=0; bash "$script" evaluate --events "$tmp/events.json" --now "$NOW" >/dev/null 2>&1 || rc=$?
[ "$rc" -eq 2 ] || fail "case=evaluate-no-state rc=$rc"; cases=$((cases + 1))
echo '[{"repo":"kube-ops","task_id":"a","finished_at":"2026-11-30T10:00:00Z","observed_at":"hier","kind":"success","source":"pi-merge"}]' \
  >"$tmp/events.json"
evaluate bad-observed 2

# Relecture de #2244 : une sorte tardive ne redate pas la tâche ; source textuelle ; constat avant la fin.
events "$(ev kube-ops a 10 no_pr)" "$(ev kube-ops b 11 no_pr)" "$(ev kube-ops s 12 success)" \
  "$(ev kube-ops a 13 functional_failure)"
evaluate late-failure-new-run 0
rule_is kube-ops consecutive || fail "case=late-failure-new-run out=$(cat "$tmp/out")"
echo '[{"repo":"kube-ops","task_id":"a","finished_at":"2026-11-30T10:00:00Z","kind":"success","source":["pi-merge"]}]' \
  >"$tmp/events.json"
evaluate source-array 2
echo '[{"repo":"kube-ops","task_id":"a","finished_at":"2026-11-30T10:00:00Z","kind":"no_pr"}]' >"$tmp/events.json"
evaluate source-missing 2
echo '[{"repo":"kube-ops","task_id":"a","finished_at":"2026-11-30T10:00:00Z","observed_at":"2026-11-30T09:00:00Z","kind":"no_pr","source":"optio"}]' \
  >"$tmp/events.json"
evaluate observed-before-finish 2

# Relecture 2 de #2244 : une reprise sous le même task_id (autre finished_at) est une nouvelle exécution.
events "$(ev kube-ops t1 10 no_pr)" "$(ev kube-ops t1 11 no_pr)"; evaluate rerun-same-task 0
rule_is kube-ops consecutive || fail "case=rerun-same-task out=$(cat "$tmp/out")"
events "$(ev kube-ops t1 10 no_pr)" "$(ev kube-ops t1 10 no_pr)"; evaluate same-run-twice 0
suspended kube-ops && fail "case=same-run-twice"

# Relecture 3 : ancres jq (un saut de ligne final n'est pas accepté), caractères de contrôle refusés,
# succès de la même exécution qu'un échec écarté.
jq -n '[{repo: "kube-ops\n", task_id: "a", finished_at: "2026-11-30T10:00:00Z", kind: "security_violation", source: "x"}]' \
  >"$tmp/events.json"
evaluate repo-trailing-newline 2
jq -n '[{repo: "kube-ops", task_id: "a", finished_at: "2026-11-30T10:00:00Z\n", kind: "no_pr", source: "x"}]' >"$tmp/events.json"
evaluate time-trailing-newline 2
jq -n '[{repo: "kube-ops", task_id: "a\u0001", finished_at: "2026-11-30T10:00:00Z", kind: "no_pr", source: "x"}]' >"$tmp/events.json"
evaluate task-control-char 2
jq -n '{schema: 1, suspended: {"kube-ops\n": {since: "2026-11-30T10:00:00Z", rule: "immediate"}}}' >"$tmp/state.json"
echo '["kube-ops"]' >"$tmp/admit.json"
rc=0; out=$(bash "$script" filter --admit "$tmp/admit.json" --state "$tmp/state.json" 2>/dev/null) || rc=$?
if [ "$rc" -ne 2 ] || [ "$out" != '[]' ]; then fail "case=state-trailing-newline rc=$rc out=$out"; fi
cases=$((cases + 1))
events "$(ev kube-ops a 10 no_pr)" "$(ev kube-ops a 10 success)" "$(ev kube-ops b 11 no_pr)"
evaluate success-same-run-as-failure 0
rule_is kube-ops consecutive || fail "case=success-same-run-as-failure out=$(cat "$tmp/out")"
events "$(ev kube-ops a 10 no_pr)" "$(ev kube-ops s 10 success)" "$(ev kube-ops b 11 no_pr)"
evaluate success-other-task 0
suspended kube-ops && fail "case=success-other-task"

# Échec fermé : entrée illisible ou inconnue, code 2 et aucun état.
events "$(ev kube-ops a 10 weird_kind)"; evaluate unknown-kind 2
[ -s "$tmp/out" ] && fail "case=unknown-kind reason=state_written"
printf '{' >"$tmp/events.json"; evaluate bad-events 2
echo '[{"repo":"kube-ops","task_id":"a","finished_at":"2026-11-30 10:00","kind":"success"}]' >"$tmp/events.json"
evaluate bad-time 2
echo '[]' >"$tmp/events.json"
printf '{' >"$tmp/state.json"; evaluate bad-state 2 --state "$tmp/state.json"
printf '{' >"$tmp/lifts.json"; evaluate bad-lifts 2 --lifts "$tmp/lifts.json"
evaluate missing-state-file 2 --state "$tmp/absent.json"
jq '.functional += ["success"]' "$policy" >"$tmp/policy.json"; evaluate overlapping-policy 2 --policy "$tmp/policy.json"
# PLT-958 : borne d'âge (max_age_days = 7). Deux échecs d'une tâche du 20/11 ne suspendent plus le 30/11
# (cas terraform-provider-aiostreams du 21/12 : tâches du 28/11) ; un échec ancien ne prolonge pas une série récente ;
# une sorte immédiate ancienne suspend toujours.
old() { jq -cn --arg r "$1" --arg t "$2" --arg k "$3" '{repo: $r, task_id: $t, finished_at: "2026-11-20T10:00:00Z", kind: $k, source: "optio"}'; }
events "$(old aiostreams o1 no_pr)" "$(old aiostreams o2 functional_failure)"
evaluate old-consecutive 0
suspended aiostreams && fail "case=old-consecutive out=$(cat "$tmp/out")"
events "$(old aiostreams o1 no_pr)" "$(ev aiostreams r1 10 no_pr)"
evaluate old-plus-recent 0
suspended aiostreams && fail "case=old-plus-recent out=$(cat "$tmp/out")"
events "$(old aiostreams o1 no_pr)" "$(ev aiostreams r1 10 no_pr)" "$(ev aiostreams r2 11 no_pr)"
evaluate recent-consecutive 0
rule_is aiostreams consecutive || fail "case=recent-consecutive out=$(cat "$tmp/out")"
jq -e '.suspended.aiostreams.tasks == ["r1", "r2"]' "$tmp/out" >/dev/null || fail "case=recent-consecutive-tasks out=$(cat "$tmp/out")"
events "$(old aiostreams o1 security_violation)"
evaluate old-immediate 0
rule_is aiostreams immediate || fail "case=old-immediate out=$(cat "$tmp/out")"
jq 'del(.max_age_days)' "$policy" >"$tmp/policy.json"
events "$(old aiostreams o1 no_pr)" "$(old aiostreams o2 no_pr)"
evaluate no-age-bound 0 --policy "$tmp/policy.json"
rule_is aiostreams consecutive || fail "case=no-age-bound out=$(cat "$tmp/out")"
jq '.max_age_days = 0' "$policy" >"$tmp/policy.json"; evaluate zero-age 2 --policy "$tmp/policy.json"
jq '.max_age_days = "7"' "$policy" >"$tmp/policy.json"; evaluate string-age 2 --policy "$tmp/policy.json"
jq '.consecutive_failures = 0' "$policy" >"$tmp/policy.json"; evaluate zero-threshold 2 --policy "$tmp/policy.json"
rc=0; bash "$script" evaluate --events "$tmp/events.json" --now 'demain' --state "$tmp/empty-state.json" >/dev/null 2>&1 || rc=$?
[ "$rc" -eq 2 ] || fail "case=bad-now rc=$rc"; cases=$((cases + 1))

# filter : n'ôte que des dépôts, n'en ajoute jamais ; état illisible : aucun dépôt.
echo '["kube-ops","ha-config"]' >"$tmp/admit.json"
echo '{"schema":1,"suspended":{"kube-ops":{"since":"2026-11-30T10:00:00Z","rule":"immediate"},"website":{"since":"2026-11-30T10:00:00Z"}}}' \
  >"$tmp/state.json"
out=$(bash "$script" filter --admit "$tmp/admit.json" --state "$tmp/state.json")
[ "$out" = '["ha-config"]' ] || fail "case=filter out=$out"; cases=$((cases + 1))
# Sans état : aucun dépôt admis (un état perdu ne vaut jamais « aucune suspension »).
rc=0; out=$(bash "$script" filter --admit "$tmp/admit.json" 2>/dev/null) || rc=$?
[ "$rc" -eq 2 ] && [ "$out" = '[]' ] || fail "case=filter-no-state rc=$rc out=$out"; cases=$((cases + 1))
printf '{"schema":1,"suspended":{}}\n{"schema":1,"suspended":{"kube-ops":{"since":"2026-11-30T10:00:00Z"}}}\n' \
  >"$tmp/state.json"
rc=0; out=$(bash "$script" filter --admit "$tmp/admit.json" --state "$tmp/state.json" 2>/dev/null) || rc=$?
[ "$rc" -eq 2 ] && [ "$out" = '[]' ] || fail "case=filter-multi-doc rc=$rc out=$out"; cases=$((cases + 1))
printf '{' >"$tmp/state.json"
rc=0; out=$(bash "$script" filter --admit "$tmp/admit.json" --state "$tmp/state.json" 2>/dev/null) || rc=$?
[ "$rc" -eq 2 ] && [ "$out" = '[]' ] || fail "case=filter-bad-state rc=$rc out=$out"; cases=$((cases + 1))

# throttle (PLT-993) : seuils livrés, plafonds, entrées refusées. Les cas câblés sont dans optio-dispatch-test.sh.
throttle() { # <nom> <signaux modifiés> <condition jq> [politique]
  jq -n '{slots: 3, busy: {passerelle: 0, pi: 0}, pi_tokens: 0, platform_eur: null, needs_you: 0, in_review: 0,
    minimax: {windows: [{w: "5h", status: 1, used: 10}, {w: "weekly", status: 1, used: 10}]}} | '"$2" >"$tmp/signals.json"
  rc=0
  bash "$script" throttle --signals "$tmp/signals.json" --policy "${4:-$policy}" >"$tmp/out" 2>/dev/null || rc=$?
  if [ "$3" = refused ]; then [ "$rc" -eq 2 ] && [ ! -s "$tmp/out" ] || fail "case=$1 rc=$rc"
  else jq -e "$3" "$tmp/out" >/dev/null || fail "case=$1 rc=$rc out=$(cat "$tmp/out")"; fi
  cases=$((cases + 1))
}
throttle free '.' '.caps == {} and .high_only == null and .hold_dev == null and (.lines | length) == 5'
throttle tier-49 '.minimax.windows[0].used = 49.9' '.caps == {}'
throttle tier-59 '.minimax.windows[0].used = 59.9' '.caps.passerelle.cap == 2'
throttle tier-60 '.minimax.windows[0].used = 60' '.caps.passerelle.cap == 1'
# Réserve de factory-review : plus aucun lancement dès 70 % (5 h seule) ou 85 % (semaine seule).
throttle reserve-5h-below '.minimax.windows[0].used = 69.9' '.caps.passerelle.cap == 1'
throttle reserve-5h '.minimax.windows[0].used = 70' '.caps.passerelle.cap == 0 and (.caps.passerelle.reason | startswith("quota MiniMax 5h à 70 %"))'
throttle reserve-weekly-below '.minimax.windows[1].used = 84.9' '.caps.passerelle.cap == 1'
throttle reserve-weekly '.minimax.windows[1].used = 85' '.caps.passerelle.cap == 0 and (.caps.passerelle.reason | startswith("quota MiniMax weekly à 85 %"))'
# Au lancement seulement : l'usage lu plus 10 % par tâche permise (trois places) reste à 80 % au plus. Une tâche
# plus lourde, ou lancée plus tôt et encore en vol, peut dépasser.
for used in $(seq 0 100); do
  throttle "reserve-$used" ".minimax.windows[0].used = $used" "(.caps.passerelle.cap // 3) as \$n | \$n == 0 or $used + \$n * 10 <= 80"
done
throttle in-flight '.minimax.windows[0].used = 69 | .busy.passerelle = 3' '.caps.passerelle.cap == 0'
throttle unlimited '.minimax.windows |= map({w, status: 3})' '.caps == {}'
throttle exhausted '.minimax.windows[1] = {w: "weekly", status: 2, end: 1797811200000}' \
  '.caps.passerelle.cap == 0 and (.caps.passerelle.reason | startswith("quota MiniMax weekly épuisé jusqu'"'"'à 2026-12-21T00:00:00Z"))'
throttle no-minimax '.minimax = null' '.caps.passerelle.cap == 1'
throttle tokens-44 '.pi_tokens = 44000000' '.caps == {}'
throttle tokens-60 '.pi_tokens = 60000000 | .busy.pi = 1' '.caps == {pi: .caps.pi} and .caps.pi.cap == 0'
throttle tokens-null '.pi_tokens = null' '.caps.pi.cap == 1'
throttle bad-window '.minimax.windows |= .[0:1]' refused
throttle bad-count '.needs_you = -1' refused
throttle missing-key 'del(.pi_tokens)' refused
jq 'del(.throttle)' "$policy" >"$tmp/policy.json"; throttle no-policy '.' refused "$tmp/policy.json"
jq '.throttle.review.proof_title = ""' "$policy" >"$tmp/policy.json"; throttle open-title '.' refused "$tmp/policy.json"
jq '.throttle.minimax.percent_per_task = 0' "$policy" >"$tmp/policy.json"; throttle zero-cost '.' refused "$tmp/policy.json"
# Le plafond de jetons de la politique est celui que la passerelle applique à la clé optio-pi.
gateway="$(awk '/name: optio-pi-daily-tokens/ {f = 1} f && /amount:/ {print $2; exit}' "$repo_root/k8s/applications/platform/agentgateway/resources.yaml")"
[ "$gateway" = "$(jq '.throttle.pi_tokens.limit' "$policy")" ] || fail "case=gateway-budget gateway=$gateway"; cases=$((cases + 1))

echo "OPTIO_PI_BREAKER=PASS cases=$cases"
