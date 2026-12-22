#!/usr/bin/env bash
# PLT-935 : contrat du tableau de bord et des règles qui mesurent les écritures
# des runners CI, les OOM et les évictions, depuis Prometheus.
#
# Le contrat porte sur ce qui peut être faux sans que personne ne le voie :
#   - la mesure ne doit pas dépendre d'une mesure physique de l'hôte ;
#   - les cinq workloads doivent être ceux des scale sets ARC déclarés en Git ;
#   - les bases de 134 et 290 Go/jour (PLT-885) doivent rester affichées ;
#   - les six séries lues par le tableau doivent exister comme règles.
#
# Statique : aucun accès cluster, aucun secret, aucune écriture dans le dépôt.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$repo_root"

dashboard='k8s/infrastructure/monitoring/prometheus-stack/grafana-ci-writes.yaml'
rules='k8s/infrastructure/monitoring/prometheus-stack/ci-writes-rules.yaml'
kustomization='k8s/infrastructure/monitoring/prometheus-stack/kustomization.yaml'
prom_values='k8s/infrastructure/monitoring/prometheus-stack/values.yaml'
arc_root='k8s/optional'

fail() {
  echo "CI_WRITES_DASHBOARD=FAIL $*" >&2
  exit 1
}

for file in "$dashboard" "$rules" "$kustomization"; do
  [[ -f "$file" ]] || fail "reason=missing_file file=$file"
done
command -v yq >/dev/null || fail "reason=yq_required"
command -v jq >/dev/null || fail "reason=jq_required"

json="$(mktemp)"
rules_json="$(mktemp)"
relabel_json="$(mktemp)"
trap 'rm -f "$json" "$rules_json" "$relabel_json"' EXIT

yq -r '.data["ci-writes.json"]' "$dashboard" >"$json"
yq -o=json eval-all '[select(.kind == "PrometheusRule")]' "$rules" >"$rules_json"

# --- Le tableau de bord ----------------------------------------------------
jq -e '
  .uid == "ci-writes-stability" and
  .title == "CI Writes & Stability" and
  (.description | type == "string" and length > 0) and
  .editable == false and
  (.tags | type == "array" and length >= 2 and length <= 4) and
  (.tags | all(. as $tag | ["platform","infrastructure","kubernetes","observability","factory","data-platform","storage","network","security","advanced"] | index($tag) != null)) and
  (.panels | type == "array" and length > 0) and
  (([.panels[].id] | length) == ([.panels[].id] | unique | length)) and
  ([.panels[] | select(.type != "text") | .fieldConfig.defaults.unit] | all(. != null and length > 0)) and
  ([.panels[] | select(.type == "timeseries") | .targets[]] | all(has("legendFormat"))) and
  ([.panels[] | select(.type == "timeseries") | .options.legend] | all(. != null))
' "$json" >/dev/null || fail "reason=dashboard_shape"

# Les bases de PLT-885 doivent être affichées, en octets.
for base in 134000000000 290000000000; do
  jq -e --arg base "$base" '[.panels[].targets[]?.expr | select(contains($base))] | length > 0' \
    "$json" >/dev/null || fail "reason=missing_baseline base=$base"
done

# Les six séries mesurées doivent être lues par le tableau.
for metric in 'kubeops:ci_longhorn_writes_bytes:1d' 'kubeops:ci_longhorn_writes_bytes_namespace:1d' \
  'kubeops:ci_container_writes_bytes:1d' 'kubeops:ci_container_writes_bytes_namespace:1d' \
  'kubeops:ci_oom_kills:1d' 'kubeops:ci_evictions:1d'; do
  jq -e --arg metric "$metric" '[.panels[].targets[]?.expr | select(contains($metric))] | length > 0' \
    "$json" >/dev/null || fail "reason=missing_series metric=$metric"
done

# --- Les règles Prometheus -------------------------------------------------
jq -e '
  (length == 1) and
  (.[0].metadata.name == "ci-writes") and
  (.[0].metadata.namespace == "monitoring") and
  (.[0].metadata.labels.release == "kube-prometheus-stack")
' "$rules_json" >/dev/null || fail "reason=rule_resource"

for record in 'kubeops:ci_longhorn_writes_bytes:1d' 'kubeops:ci_longhorn_writes_bytes_namespace:1d' \
  'kubeops:ci_container_writes_bytes:1d' 'kubeops:ci_container_writes_bytes_namespace:1d' \
  'kubeops:ci_oom_kills:1d' 'kubeops:ci_evictions:1d'; do
  jq -e --arg record "$record" \
    '[.[0].spec.groups[].rules[] | select(.record == $record)] | length == 1' \
    "$rules_json" >/dev/null || fail "reason=missing_record record=$record"
done

for alert in CIRunnerWritesAboveReference CIRunnerWritesAboveCeiling CIRunnerWritesUnattributed \
  CIRunnerContainerWritesAboveReference CIRunnerContainerWritesAboveCeiling \
  CIRunnerOOMKilled CIRunnerEvicted; do
  jq -e --arg alert "$alert" \
    '[.[0].spec.groups[].rules[] | select(.alert == $alert) | .labels.severity] | length == 1' \
    "$rules_json" >/dev/null || fail "reason=missing_alert alert=$alert"
done

# Les octets non attribués alertent directement : un garde sur l'existence d'une
# série du workload masquerait un renommage partiel.
jq -e '[.[0].spec.groups[].rules[] | select(.alert == "CIRunnerWritesUnattributed") | .expr]
  | length == 1 and (.[0] | contains("scale_set!~") and contains("pod!~")
      and contains("homelab-infra-ci-tf-plugin-cache") and (contains("unless") | not))' \
  "$rules_json" >/dev/null || fail "reason=unattributed_alert_shape"

# Les bases de PLT-885 dans les expressions d'alerte.
for base in 134000000000 290000000000; do
  jq -e --arg base "$base" \
    '[.[0].spec.groups[].rules[] | select(.alert != null) | .expr] | any(contains($base))' \
    "$rules_json" >/dev/null || fail "reason=alert_without_baseline base=$base"
done

# Les bases viennent de la métrique Longhorn : les alertes de référence et de
# plafond et les panneaux la lisent. La couche conteneur garde ses deux alertes
# distinctes, aux mêmes valeurs. La référence vaut par CI, le plafond au total.
jq -e '[.[0].spec.groups[].rules[] | select(.alert // "" | contains("Above")) | {(.alert): .expr}] | add == {
    CIRunnerWritesAboveReference: "kubeops:ci_longhorn_writes_bytes:1d > 134000000000",
    CIRunnerWritesAboveCeiling: "sum(kubeops:ci_longhorn_writes_bytes:1d) > 290000000000",
    CIRunnerContainerWritesAboveReference: "kubeops:ci_container_writes_bytes:1d > 134000000000",
    CIRunnerContainerWritesAboveCeiling: "sum(kubeops:ci_container_writes_bytes:1d) > 290000000000"
  }' "$rules_json" >/dev/null || fail "reason=baseline_on_wrong_metric file=$rules"
jq -e '[.[0].spec.groups[].rules[] | select(.alert // "" | endswith("AboveReference"))
    | [.annotations.summary, .annotations.description]]
  | length == 2 and all(.[]; all(contains("{{ $labels.workload }}")))' \
  "$rules_json" >/dev/null || fail "reason=reference_without_workload_name"
# Chaque panneau qui porte une base lit la bonne portée : par CI pour 134, la
# somme pour 290, jamais la couche conteneur.
jq -e '
  def reads($base): [.panels[] | select(any(.targets[]?.expr; contains($base)))
    | [.targets[].expr | select(startswith("vector(") | not)]];
  (reads("134000000000") | length == 2 and all(.[]; length == 1 and all(
      contains("kubeops:ci_longhorn_writes_bytes:1d") and (contains("sum(") | not)))) and
  (reads("290000000000") | length == 2 and all(.[]; length == 1 and all(
      startswith("sum(kubeops:ci_longhorn_writes_bytes:1d)"))))
' "$json" >/dev/null || fail "reason=baseline_on_wrong_scope file=$dashboard"

# Le facteur 30 des volumes vaut l'intervalle du groupe qui relève la jauge, et
# le pas de collecte de Longhorn.
jq -e '[.[0].spec.groups[] | select(any(.rules[]; .record == "kubeops:ci_longhorn_write_bytes:rate")) | .interval]
  == ["30s"]' "$rules_json" >/dev/null || fail "reason=sampling_interval"
jq -e '[.[0].spec.groups[].rules[].expr | select(contains("sum_over_time(")) | contains("[1d]) * 30")]
  | length == 3 and all' "$rules_json" >/dev/null || fail "reason=sampling_factor"
[[ "$(yq -r '.metrics.serviceMonitor.interval' k8s/infrastructure/storage/longhorn/values.yaml)" == 30s ]] ||
  fail "reason=longhorn_scrape_interval"

# Les quatre familles de métriques mesurées (Longhorn, cAdvisor et
# kube-state-metrics).
for family in longhorn_volume_write_throughput container_fs_writes_bytes_total \
  kube_pod_container_status_terminated_reason kube_pod_status_reason; do
  jq -e --arg family "$family" \
    '[.[0].spec.groups[].rules[] | select(.record != null) | .expr] | any(contains($family))' \
    "$rules_json" >/dev/null || fail "reason=missing_metric_family family=$family"
done

# PLT-1000 : la collecte garde, dans arc-runners*, les deux séries lues ci-dessus et rien d'autre
# de kube_pod_* ; les autres namespaces ne changent pas.
yq -o=json '."kube-state-metrics".prometheus.monitor.metricRelabelings // ."kube-state-metrics".prometheus.monitor.http.metricRelabelings' \
  "$prom_values" >"$relabel_json"
python3 -I - "$repo_root/tests/lib" "$relabel_json" <<'PY' || fail "reason=scrape_relabeling file=$prom_values"
import json, sys
sys.path.insert(0, sys.argv[1])
from metric_relabel import relabel

rules = json.load(open(sys.argv[2]))
OOM, POD = "kube_pod_container_status_terminated_reason", "kube_pod_status_reason"
cases = [  # métrique, namespace, raison, gardée
    (OOM, "arc-runners", "OOMKilled", True),
    (OOM, "arc-runners-kube-ops-pr", "OOMKilled", True),
    (OOM, "arc-runners", "Completed", False),
    (POD, "arc-runners-website", "Evicted", True),
    (POD, "arc-runners", "NodeLost", False),
    ("kube_pod_info", "arc-runners", "", False),
    ("kube_pod_info", "media", "", True),
    (OOM, "media", "Error", True),
    ("kube_job_failed", "arc-runners", "", True),
]
bad = []
for name, namespace, reason, kept in cases:
    series = {"__name__": name, "namespace": namespace, "reason": reason, "pod": "p"}
    if relabel(rules, series) != (series if kept else None):
        bad.append(f"{name} {namespace} {reason}")
print("\n".join(bad))
sys.exit(bool(bad))
PY

# Les deux formes de scale set doivent être attribuées : le scale set
# `homelab-infra-ci-arc` se termine aussi par `-ci-arc` comme chaîne, une
# seule forme ne l'attribuerait jamais et son workload resterait sans série.
jq -e '
  [.[0].spec.groups[].rules[]
    | select(.record != null and (.expr | contains("\"workload\""))) | .expr]
  | length == 4 and all(
      (contains("^(homelab-infra-ci)-arc-.+$") and
       contains("^(website|agent-harness|kube-ops-pr|kube-ops)-ci-arc-.+$")) or
      (contains("^(homelab-infra-ci)-arc$") and
       contains("^(website|agent-harness|kube-ops-pr|kube-ops)-ci-arc$"))
    )
' "$rules_json" >/dev/null || fail "reason=missing_scale_set_attribution"

# --- La correspondance workload -> scale set -> namespace ------------------
# Les écritures sont attribuées par workload : la mesure ne vaut que si les
# scale sets mesurés sont bien ceux des Applications ARC du dépôt.
workloads=(homelab-infra-ci website agent-harness kube-ops-pr kube-ops)
scale_sets=(homelab-infra-ci-arc website-ci-arc agent-harness-ci-arc kube-ops-pr-ci-arc kube-ops-ci-arc)
namespaces=(arc-runners arc-runners-website arc-runners-agent-harness arc-runners-kube-ops-pr arc-runners-kube-ops)

for i in "${!workloads[@]}"; do
  workload="${workloads[$i]}"
  scale_set="${scale_sets[$i]}"
  namespace="${namespaces[$i]}"
  owner=''
  for file in "$arc_root"/github-actions-arc-*/runner-application*.yaml; do
    [[ -f "$file" ]] || continue
    if grep -q "releaseName: $scale_set$" "$file"; then
      owner="$file"
      break
    fi
  done
  [[ -n "$owner" ]] || fail "reason=scale_set_absent workload=$workload scale_set=$scale_set"
  grep -q "namespace: $namespace$" "$owner" ||
    fail "reason=namespace_mismatch workload=$workload namespace=$namespace file=$owner"
  grep -q "$scale_set" "$rules" || fail "reason=scale_set_not_queried workload=$workload"
  # Le script déclare sans volume exactement les workloads sans PVC de runner :
  # sinon une série absente passerait pour attendue, ou l'inverse.
  declared=no
  grep -Eq "^NO_VOLUME_WORKLOADS=\((.* )?$workload( .*)?\)$" scripts/ci-write-measurement.sh && declared=yes
  actual=yes
  grep -q 'storageClassName: longhorn' "$owner" && actual=no
  [[ "$declared" == "$actual" ]] ||
    fail "reason=no_volume_mismatch workload=$workload declared=$declared actual=$actual"
done

# Le rapport versionné et les bases sont annoncés dans le tableau.
jq -e '.panels[] | select(.type == "text") | .options.content |
  test("ci-write-measurement.sh") and test("134 Go/jour") and test("290 Go/jour")' \
  "$json" >/dev/null || fail "reason=text_panel_content"

# --- L'enregistrement dans le Kustomize ------------------------------------
grep -q 'grafana-ci-writes.yaml' "$kustomization" || fail "reason=dashboard_not_registered"
grep -q 'ci-writes-rules.yaml' "$kustomization" || fail "reason=rules_not_registered"

# --- Aucune mesure physique de l'hôte -------------------------------------
if grep -Eqi 'smartctl|nvme |iostat|zpool|dmesg|ethtool' "$rules" "$dashboard"; then
  fail "reason=host_measurement"
fi

echo 'CI_WRITES_DASHBOARD=PASS (5 workloads, bases 134/290 Go/jour, series OOM et evictions)'
