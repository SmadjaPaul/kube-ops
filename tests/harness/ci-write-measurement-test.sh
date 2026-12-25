#!/usr/bin/env bash
# PLT-935 : contrat du rapport de mesure des écritures CI
# (scripts/ci-write-measurement.sh).
#
# Le rapport doit : une ligne par workload avec la valeur mesurée, le total
# comparé aux bases de 134 et 290 Go/jour, les OOM et les évictions de la
# fenêtre, et la source (Prometheus). Sans accès à Prometheus, le script doit
# échouer et ne rien inventer.
#
# Hors ligne : fixture Prometheus et faux wrapper de lecture, aucune écriture
# dans le dépôt, aucun port fixe.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$repo_root"

script='scripts/ci-write-measurement.sh'
fail() {
  echo "CI_WRITE_MEASUREMENT=FAIL $*" >&2
  exit 1
}

[[ -f "$script" ]] || fail "reason=missing_script file=$script"
command -v jq >/dev/null || fail "reason=jq_required"

work="$(mktemp -d "${TMPDIR:-/tmp}/ci-write-measurement-test.XXXXXX")"
trap 'rm -rf "$work"' EXIT

cat >"$work/fixture.json" <<'JSON'
{
  "writes": {"status":"success","data":{"resultType":"vector","result":[
    {"metric":{"workload":"homelab-infra-ci"},"value":[1734600000,"13400000000"]},
    {"metric":{"workload":"website"},"value":[1734600000,"2000000000"]},
    {"metric":{"workload":"agent-harness"},"value":[1734600000,"1000000000"]},
    {"metric":{"workload":"kube-ops-pr"},"value":[1734600000,"500000000"]},
    {"metric":{"workload":"kube-ops"},"value":[1734600000,"1500000000"]}
  ]}},
  "writes_namespace": {"status":"success","data":{"resultType":"vector","result":[
    {"metric":{"namespace":"arc-runners"},"value":[1734600000,"20000000000"]},
    {"metric":{"namespace":"arc-runners-website"},"value":[1734600000,"2000000000"]},
    {"metric":{"namespace":"arc-runners-agent-harness"},"value":[1734600000,"1000000000"]},
    {"metric":{"namespace":"arc-runners-kube-ops-pr"},"value":[1734600000,"500000000"]},
    {"metric":{"namespace":"arc-runners-kube-ops"},"value":[1734600000,"1500000000"]}
  ]}},
  "writes_container": {"status":"success","data":{"resultType":"vector","result":[
    {"metric":{"workload":"homelab-infra-ci"},"value":[1734600000,"900000000000"]},
    {"metric":{"workload":"website"},"value":[1734600000,"5550000000"]}
  ]}},
  "oom": {"status":"success","data":{"resultType":"vector","result":[
    {"metric":{"workload":"website"},"value":[1734600000,"1"]}
  ]}},
  "evictions": {"status":"success","data":{"resultType":"vector","result":[
    {"metric":{"workload":"kube-ops-pr"},"value":[1734600000,"2"]}
  ]}}
}
JSON

report="$work/report.md"
bash "$script" --input "$work/fixture.json" --sortie "$report" >/dev/null 2>"$work/err" ||
  fail "reason=script_failed detail=$(tr -d '\n' <"$work/err" | cut -c1-200)"
[[ -s "$report" ]] || fail "reason=empty_report"

# Une ligne par workload, avec la valeur mesurée, les OOM et les évictions.
grep -qF '| homelab-infra-ci | `homelab-infra-ci-arc` | `arc-runners` | 13,40 | 900,00 | 0 | 0 |' "$report" ||
  fail "reason=row_homelab-infra-ci"
grep -qF '| website | `website-ci-arc` | `arc-runners-website` | 2,00 | 5,55 | 1 | 0 |' "$report" ||
  fail "reason=row_website"
grep -qF '| agent-harness | `agent-harness-ci-arc` | `arc-runners-agent-harness` | 1,00 | aucune série | 0 | 0 |' "$report" ||
  fail "reason=row_agent-harness"
grep -qF '| kube-ops-pr | `kube-ops-pr-ci-arc` | `arc-runners-kube-ops-pr` | 0,50 | aucune série | 0 | 2 |' "$report" ||
  fail "reason=row_kube-ops-pr"
grep -qF '| kube-ops | `kube-ops-ci-arc` | `arc-runners-kube-ops` | 1,50 | aucune série | 0 | 0 |' "$report" ||
  fail "reason=row_kube-ops"

# Le total et les bases : Longhorn seul, les 900 Go de la couche conteneur n'y
# entrent pas.
grep -qF '18,40 Go/jour' "$report" || fail "reason=missing_total"
grep -qF '134 Go/jour' "$report" || fail "reason=missing_reference"
grep -qF '290 Go/jour' "$report" || fail "reason=missing_ceiling"

# Les requêtes du rapport portent l'attribution par workload : sans elle, la
# mesure par workload n'existe pas et les valeurs ne sont pas par workload.
queries="$(awk '/^## Requêtes/{inside=1} inside && /^```/{fence++; next} inside && fence==1 {print}' "$report")"
[[ "$(printf '%s\n' "$queries" | wc -l)" -eq 5 ]] || fail "reason=query_count"
grep -qF 'container_fs_writes_bytes_total' <<<"$queries" ||
  fail "reason=query_missing_writes"
grep -qF 'kube_pod_container_status_terminated_reason' <<<"$queries" ||
  fail "reason=query_missing_oom"
grep -qF 'kube_pod_status_reason' <<<"$queries" ||
  fail "reason=query_missing_evictions"
grep -q 'sum by (workload) (label_replace' <<<"$queries" ||
  fail "reason=no_workload_attribution"
[[ "$(printf '%s\n' "$queries" | grep -c 'sum_over_time((sum by .*longhorn_volume_write_throughput.*)\[1d:30s\]) \* 30$')" -eq 2 ]] ||
  fail "reason=longhorn_query_shape"
grep -q 'count by (workload) (label_replace' <<<"$queries" ||
  fail "reason=no_workload_attribution_events"
grep -qF 'pod=~"(homelab-infra-ci-arc|website-ci-arc|agent-harness-ci-arc|kube-ops-pr-ci-arc|kube-ops-ci-arc)-.+' <<<"$queries" ||
  fail "reason=query_missing_scale_sets"
# Les deux formes de scale set sont attribuées : `homelab-infra-ci-arc` se
# termine aussi par `-ci-arc` comme chaîne, une seule forme ne l'attribuerait
# jamais.
grep -qF '^(homelab-infra-ci)-arc-.+$' <<<"$queries" ||
  fail "reason=no_arc_scale_set_attribution"
grep -qF '^(website|agent-harness|kube-ops-pr|kube-ops)-ci-arc-.+$' <<<"$queries" ||
  fail "reason=no_ci_arc_scale_set_attribution"
# Aucune requête vide : une requête sans sélecteur ne renvoie rien.
if grep -qE '\([[:space:]]*\)' <<<"$queries"; then
  fail "reason=empty_query"
fi

# L'attribution par workload tient dans son namespace ; les namespaces
# mesurés peuvent écrire davantage, des scale sets non mesurés y logent
# (homelab-iac-pilot-arc dans arc-runners, agent-harness-agents-arc dans
# arc-runners-agent-harness).
grep -qF 'Attribution par workload : établie.' "$report" ||
  fail "reason=attribution_unestablished detail=$(grep -o 'Attribution par workload : [^.]*' "$report" | head -1)"

# Aucun workload attribué alors que les namespaces écrivent : l'attribution
# n'est pas établie (le nom du pod ne porte pas le scale set).
cat >"$work/no-attribution.json" <<'JSON'
{
  "writes": {"status":"success","data":{"resultType":"vector","result":[]}},
  "writes_namespace": {"status":"success","data":{"resultType":"vector","result":[
    {"metric":{"namespace":"arc-runners"},"value":[1734600000,"20000000000"]}
  ]}},
  "writes_container": {"status":"success","data":{"resultType":"vector","result":[]}},
  "oom": {"status":"success","data":{"resultType":"vector","result":[]}},
  "evictions": {"status":"success","data":{"resultType":"vector","result":[]}}
}
JSON
bash "$script" --input "$work/no-attribution.json" --sortie "$work/no-attribution.md" >/dev/null 2>&1 ||
  fail "reason=no_attribution_script_failed"
grep -qF 'Attribution par workload : non établie.' "$work/no-attribution.md" ||
  fail "reason=missing_unestablished_attribution"

# Un workload qui écrit plus que son namespace : l'attribution est fausse.
cat >"$work/over.json" <<'JSON'
{
  "writes": {"status":"success","data":{"resultType":"vector","result":[
    {"metric":{"workload":"website"},"value":[1734600000,"5000000000"]}
  ]}},
  "writes_namespace": {"status":"success","data":{"resultType":"vector","result":[
    {"metric":{"namespace":"arc-runners-website"},"value":[1734600000,"2000000000"]}
  ]}},
  "writes_container": {"status":"success","data":{"resultType":"vector","result":[]}},
  "oom": {"status":"success","data":{"resultType":"vector","result":[]}},
  "evictions": {"status":"success","data":{"resultType":"vector","result":[]}}
}
JSON
bash "$script" --input "$work/over.json" --sortie "$work/over.md" >/dev/null 2>&1 ||
  fail "reason=over_script_failed"
grep -qF 'Attribution par workload : non établie.' "$work/over.md" ||
  fail "reason=missing_false_attribution"

# La source : Prometheus, jamais l'hôte.
grep -q 'Prometheus' "$report" || fail "reason=missing_source"
grep -qiE 'smartctl|iostat|zpool|nvme ' "$report" && fail "reason=host_measurement"

# La mesure ne doit pas dépendre d'un outil de mesure physique de l'hôte.
if grep -Eqi 'smartctl|iostat|zpool|dmesg' "$script"; then
  fail "reason=host_measurement_in_script"
fi

# Un workload sans série est annoncé, pas remplacé par un zéro.
cat >"$work/partial.json" <<'JSON'
{
  "writes": {"status":"success","data":{"resultType":"vector","result":[
    {"metric":{"workload":"website"},"value":[1734600000,"2000000000"]}
  ]}},
  "writes_namespace": {"status":"success","data":{"resultType":"vector","result":[
    {"metric":{"namespace":"arc-runners-website"},"value":[1734600000,"2000000000"]}
  ]}},
  "writes_container": {"status":"success","data":{"resultType":"vector","result":[]}},
  "oom": {"status":"success","data":{"resultType":"vector","result":[]}},
  "evictions": {"status":"success","data":{"resultType":"vector","result":[]}}
}
JSON
bash "$script" --input "$work/partial.json" --sortie "$work/partial.md" >/dev/null 2>&1 ||
  fail "reason=partial_script_failed"
grep -qF '| agent-harness | `agent-harness-ci-arc` | `arc-runners-agent-harness` | aucune série |' "$work/partial.md" ||
  fail "reason=missing_no_series"
grep -qF '| homelab-infra-ci | `homelab-infra-ci-arc` | `arc-runners` | sans volume (RAM) |' "$work/partial.md" ||
  fail "reason=infra_ram_row"

# Total partiel : il ne conclut pas « sous » une base pour les cinq workloads.
grep -qF 'Total CI Longhorn partiel (1/4 workloads avec série) : 2,00 Go/jour' "$work/partial.md" ||
  fail "reason=partial_total_not_flagged"
grep -qF '| Plafond, total CI | 290 Go/jour | total : 2,00 | -99,3 % | sous le plafond pour 1/4 workloads, non conclusif (les autres sans série) |' \
  "$work/partial.md" || fail "reason=partial_verdict_conclusive"
grep -qF 'Total CI Longhorn (5 workloads)' "$work/partial.md" && fail "reason=partial_total_claims_five"

# website sans volume (dossiers en RAM) : les quatre autres suffisent à un total
# complet et à un verdict ; un workload à volume sans série le rend partiel.
jq '.writes.data.result |= map(select(.metric.workload != "website"))' "$work/fixture.json" >"$work/ram.json"
bash "$script" --input "$work/ram.json" --sortie "$work/ram.md" >/dev/null 2>&1 || fail "reason=ram_script_failed"
grep -qF '| website | `website-ci-arc` | `arc-runners-website` | sans volume (RAM) | 5,55 | 1 | 0 |' "$work/ram.md" ||
  fail "reason=ram_row"
grep -qF 'Total CI Longhorn (5 workloads) : 16,40 Go/jour' "$work/ram.md" || fail "reason=ram_total_partial"
grep -qF '| Référence, par workload | 134 Go/jour | homelab-infra-ci : 13,40 | -90,0 % | sous la référence |' "$work/ram.md" || fail "reason=ram_verdict"
jq '.writes.data.result |= map(select(.metric.workload != "kube-ops"))' "$work/ram.json" >"$work/ram-gap.json"
bash "$script" --input "$work/ram-gap.json" --sortie "$work/ram-gap.md" >/dev/null 2>&1 || fail "reason=ram_gap_script_failed"
grep -qF 'Total CI Longhorn partiel (3/4 workloads avec série)' "$work/ram-gap.md" || fail "reason=ram_gap_not_partial"

# Référence par workload, plafond sur le total. Valeurs en Go/jour.
bases() { # bases <nom> <homelab-infra-ci> <agent-harness> <kube-ops-pr>
  jq --arg a "$2" --arg b "$3" --arg c "$4" '.writes.data.result |= map(
      {"homelab-infra-ci": $a, "agent-harness": $b, "kube-ops-pr": $c}[.metric.workload] as $go
      | if $go then .value[1] = $go + "000000000" else .value[1] = "0" end)' \
    "$work/fixture.json" >"$work/$1.json"
  bash "$script" --input "$work/$1.json" --sortie "$work/$1.md" >/dev/null 2>&1 || fail "reason=bases_script_failed case=$1"
}
# Une CI seule à 150 Go : nommée ; total 160, sous le plafond.
bases one 5 150 5
grep -qF '| agent-harness : 150,00 | +11,9 % | au-dessus de la référence : agent-harness (150,00) |' "$work/one.md" ||
  fail "reason=reference_does_not_name_workload"
grep -qF '| total : 160,00 | -44,8 % | sous le plafond |' "$work/one.md" || fail "reason=ceiling_one"
# Deux CI à 100 Go : rien. Trois : le plafond seul.
bases two 100 100 0
grep -qF '| -25,4 % | sous la référence |' "$work/two.md" || fail "reason=reference_on_total"
grep -qF '| total : 200,00 | -31,0 % | sous le plafond |' "$work/two.md" || fail "reason=ceiling_two"
bases three 100 100 100
grep -qF '| -25,4 % | sous la référence |' "$work/three.md" || fail "reason=reference_on_total_three"
grep -qF '| total : 300,00 | +3,4 % | au-dessus du plafond |' "$work/three.md" || fail "reason=ceiling_not_on_total"
# Deux CI au-dessus : les deux sont nommées.
bases both 140 150 0
grep -qF 'au-dessus de la référence : homelab-infra-ci (140,00), agent-harness (150,00) |' "$work/both.md" ||
  fail "reason=reference_names_one_of_two"

# Aucune série : aucun total chiffré ni verdict.
cat >"$work/empty.json" <<'JSON'
{
  "writes": {"status":"success","data":{"resultType":"vector","result":[]}},
  "writes_namespace": {"status":"success","data":{"resultType":"vector","result":[]}},
  "writes_container": {"status":"success","data":{"resultType":"vector","result":[]}},
  "oom": {"status":"success","data":{"resultType":"vector","result":[]}},
  "evictions": {"status":"success","data":{"resultType":"vector","result":[]}}
}
JSON
bash "$script" --input "$work/empty.json" --sortie "$work/empty.md" >/dev/null 2>&1 ||
  fail "reason=empty_script_failed"
grep -qF "**Total CI Longhorn : non mesuré** (aucun des 5 workloads n'a de série sur la fenêtre)" "$work/empty.md" ||
  fail "reason=empty_total_not_unmeasured"
grep -qF '| Référence, par workload | 134 Go/jour | aucun workload : 0,00 | -100,0 % | non mesuré (aucune série) |' "$work/empty.md" ||
  fail "reason=empty_verdict_conclusive"
grep -qF 'sous la référence' "$work/empty.md" && fail "reason=empty_claims_below"

# Une réponse locale en erreur échoue (code 3), elle n'est pas une absence de série.
jq '.writes = {"status":"error","errorType":"bad_data","error":"parse error"}' "$work/fixture.json" \
  >"$work/error.json"
set +e
bash "$script" --input "$work/error.json" --sortie "$work/error.md" >/dev/null 2>&1
rc=$?
set -e
[[ "$rc" -eq 3 ]] || fail "reason=input_error_accepted rc=$rc"
[[ -s "$work/error.md" ]] && fail "reason=report_written_from_error"

# Un namespace sans série est annoncé, pas remplacé par 0,00 Go/jour.
grep -qF '| `arc-runners` | aucune série |' "$work/partial.md" ||
  fail "reason=namespace_missing_no_series"
grep -qF '| `arc-runners-website` | 2,00 |' "$work/partial.md" ||
  fail "reason=namespace_row_website"
grep -qF '| `arc-runners` | 0,00 |' "$work/partial.md" && fail "reason=namespace_absent_as_zero"
# Un workload mesuré dont le namespace n'a aucune série : attribution non établie.
cat >"$work/ns-missing.json" <<'JSON'
{
  "writes": {"status":"success","data":{"resultType":"vector","result":[
    {"metric":{"workload":"website"},"value":[1734600000,"2000000000"]}
  ]}},
  "writes_namespace": {"status":"success","data":{"resultType":"vector","result":[]}},
  "writes_container": {"status":"success","data":{"resultType":"vector","result":[]}},
  "oom": {"status":"success","data":{"resultType":"vector","result":[]}},
  "evictions": {"status":"success","data":{"resultType":"vector","result":[]}}
}
JSON
bash "$script" --input "$work/ns-missing.json" --sortie "$work/ns-missing.md" >/dev/null 2>&1 ||
  fail "reason=ns_missing_script_failed"
grep -qF 'Attribution par workload : non établie.' "$work/ns-missing.md" ||
  fail "reason=ns_missing_attribution_established"

# Fenêtre de 7 jours : increase compte les 7 jours, le rapport divise par 7
# avant d'afficher des Go/jour et de comparer aux bases d'un jour.
bash "$script" --days 7 --input "$work/fixture.json" --sortie "$work/week.md" >/dev/null 2>&1 ||
  fail "reason=week_script_failed"
grep -qF '| homelab-infra-ci | `homelab-infra-ci-arc` | `arc-runners` | 1,91 | 128,57 | 0 | 0 |' "$work/week.md" ||
  fail "reason=week_row_not_per_day"
grep -qF 'Total CI Longhorn (5 workloads) : 2,63 Go/jour** (18,40 Go sur la fenêtre)' "$work/week.md" ||
  fail "reason=week_total_not_per_day"
grep -qF '| `arc-runners` | 2,86 |' "$work/week.md" || fail "reason=week_namespace_not_per_day"
grep -qF '| Référence, par workload | 134 Go/jour | homelab-infra-ci : 1,91 | -98,6 % | sous la référence |' "$work/week.md" ||
  fail "reason=week_reference_not_per_day"

# Provenance : un fichier --input n'est jamais présenté comme une lecture du
# cluster (une fixture ne vaut pas preuve RUNTIME).
grep -qF 'Source : fichier local `fixture.json`' "$report" || fail "reason=input_provenance_missing"
grep -qF 'via le proxy de lecture' "$report" && fail "reason=input_claims_cluster_read"
grep -qF 'les valeurs viennent des métriques du cluster' "$report" &&
  fail "reason=input_claims_cluster_metrics"

# Lecture du cluster (faux wrapper qui répond) : la source annoncée est
# Prometheus via kubectl-ro.
cat >"$work/ok-kubectl-ro.sh" <<'SH'
#!/usr/bin/env bash
cat <<'JSON'
{"status":"success","data":{"resultType":"vector","result":[
  {"metric":{"workload":"website","namespace":"arc-runners-website"},"value":[1734600000,"1000000000"]}
]}}
JSON
SH
chmod +x "$work/ok-kubectl-ro.sh"
KUBECTL_RO_SCRIPT="$work/ok-kubectl-ro.sh" bash "$script" --sortie "$work/live.md" >/dev/null 2>"$work/err-live" ||
  fail "reason=live_script_failed detail=$(tr -d '\n' <"$work/err-live" | cut -c1-200)"
grep -qF 'via le proxy de lecture `scripts/kubectl-ro.sh`' "$work/live.md" ||
  fail "reason=live_provenance_missing"
grep -qF 'fichier local' "$work/live.md" && fail "reason=live_claims_file"

# Sans accès à Prometheus, le script échoue et n'invente aucune valeur.
cat >"$work/fake-kubectl-ro.sh" <<'SH'
#!/usr/bin/env bash
echo "fake: no cluster" >&2
exit 1
SH
chmod +x "$work/fake-kubectl-ro.sh"
set +e
KUBECTL_RO_SCRIPT="$work/fake-kubectl-ro.sh" bash "$script" --sortie "$work/never.md" \
  >/dev/null 2>"$work/err2"
rc=$?
set -e
[[ "$rc" -eq 2 ]] || fail "reason=unexpected_exit_code rc=$rc"
grep -q 'Prometheus inaccessible' "$work/err2" || fail "reason=missing_reason detail=$(tr -d '\n' <"$work/err2" | cut -c1-200)"
[[ -s "$work/never.md" ]] && fail "reason=report_written_without_access"

# Un usage invalide est refusé.
set +e
bash "$script" --days 0 >/dev/null 2>&1
rc=$?
set -e
[[ "$rc" -eq 1 ]] || fail "reason=usage_not_rejected rc=$rc"

echo 'CI_WRITE_MEASUREMENT=PASS (rapport rendu, bases, OOM, evictions, echec sans acces)'
