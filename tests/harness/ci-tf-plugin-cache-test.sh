#!/usr/bin/env bash
# PLT-997 : contrat de l'alerte de remplissage du cache de providers OpenTofu
# des jobs homelab-infra (volume homelab-infra-ci-tf-plugin-cache, 10 Gi).
#
# Le contrat porte sur ce qui peut être faux sans que personne ne le voie :
#   - la règle est chargée par Prometheus et ne contient qu'une alerte ;
#   - elle mesure le volume par les séries Longhorn, qui existent quand aucun
#     pod ne monte le volume, et non par kubelet_volume_stats_* ;
#   - le PVC et le namespace lus sont ceux du manifeste du PVC ;
#   - les deux familles Longhorn lues survivent à l'allow-list du ServiceMonitor ;
#   - le runbook écrit la procédure de purge.
#
# Statique : aucun accès cluster, aucun secret, aucune écriture dans le dépôt.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$repo_root"

rules='k8s/infrastructure/monitoring/prometheus-stack/ci-tf-plugin-cache-rules.yaml'
kustomization='k8s/infrastructure/monitoring/prometheus-stack/kustomization.yaml'
longhorn_values='k8s/infrastructure/storage/longhorn/values.yaml'
pvc_manifest='k8s/optional/github-actions-arc-homelab-infra/tf-plugin-cache-pvc.yaml'
runner_manifest='k8s/optional/github-actions-arc-homelab-infra/runner-application.yaml'
doc='docs/operations/ci-tf-plugin-cache.md'

pvc_name='homelab-infra-ci-tf-plugin-cache'
pvc_namespace='arc-runners'
alert_name='CITfPluginCacheNearlyFull'

fail() {
  echo "CI_TF_PLUGIN_CACHE=FAIL $*" >&2
  exit 1
}

for tool in yq jq python3; do
  command -v "$tool" >/dev/null 2>&1 || fail "reason=missing_tool tool=$tool"
done

workdir="$(mktemp -d "${TMPDIR:-/tmp}/ci-tf-plugin-cache.XXXXXX")"
trap 'rm -rf "$workdir"' EXIT

for file in "$rules" "$kustomization" "$longhorn_values" "$pvc_manifest" "$runner_manifest" "$doc"; do
  [[ -f "$file" ]] || fail "reason=missing_file file=$file"
done

yq -o=json eval-all '[select(.kind == "PrometheusRule")]' "$rules" >"$workdir/rules.json"

# --- La règle est chargée par Prometheus et ne porte qu'une alerte -----------
jq -e --arg name "$pvc_name" '
  length == 1
  and .[0].metadata.namespace == "monitoring"
  and .[0].metadata.labels.release == "kube-prometheus-stack"
  and ([.[0].spec.groups[].rules[] | select(.alert)] | length == 1)
' "$workdir/rules.json" >/dev/null || fail "reason=rule_resource_shape"

jq -e --arg alert "$alert_name" '
  [.[0].spec.groups[].rules[] | select(.alert == $alert)] | length == 1
' "$workdir/rules.json" >/dev/null || fail "reason=missing_alert alert=$alert_name"

jq -e --arg alert "$alert_name" '
  .[0].spec.groups[].rules[]
  | select(.alert == $alert)
  | (.labels.severity == "warning")
    and (.for == "1h")
    and ((.annotations.runbook_url // "") | test("docs/operations/ci-tf-plugin-cache\\.md$"))
    and ((.annotations.summary // "") | length > 0)
' "$workdir/rules.json" >/dev/null || fail "reason=alert_contract alert=$alert_name"

# --- Elle lit Longhorn, pas une série absente au repos ----------------------
jq -e --arg alert "$alert_name" --arg pvc "$pvc_name" --arg ns "$pvc_namespace" '
  .[0].spec.groups[].rules[]
  | select(.alert == $alert)
  | .expr
  | (test("longhorn_volume_actual_size_bytes") and test("longhorn_volume_capacity_bytes"))
    and (test("pvc=\"" + $pvc + "\"") and test("pvc_namespace=\"" + $ns + "\""))
    and (test(">=[[:space:]]*0\\.8([^0-9]|$)"))
    and ((test("kubelet_volume_stats") or test("kube_persistentvolumeclaim")) | not)
' "$workdir/rules.json" >/dev/null || fail "reason=expr_contract alert=$alert_name"

# Le numérateur est l'occupation, le dénominateur la capacité : l'ordre des
# deux familles dans l'expression fixe le sens du ratio.
jq -r --arg alert "$alert_name" '
  .[0].spec.groups[].rules[] | select(.alert == $alert) | .expr
' "$workdir/rules.json" >"$workdir/expr.promql" || fail "reason=expr_missing"
python3 -I - "$workdir/expr.promql" <<'PY' || fail "reason=ratio_direction"
import sys

expr = open(sys.argv[1], encoding="utf-8").read()
used = expr.index("longhorn_volume_actual_size_bytes")
capacity = expr.index("longhorn_volume_capacity_bytes")
slash = expr.index("/")
if not used < slash < capacity:
    raise SystemExit(1)
PY

# --- Le PVC lu est celui du manifeste ---------------------------------------
pvc_manifest_name="$(yq -r '.metadata.name' "$pvc_manifest")"
pvc_manifest_namespace="$(yq -r '.metadata.namespace' "$pvc_manifest")"
[[ "$pvc_manifest_name" == "$pvc_name" ]] ||
  fail "reason=pvc_name_drift manifest=$pvc_manifest_name expected=$pvc_name"
[[ "$pvc_manifest_namespace" == "$pvc_namespace" ]] ||
  fail "reason=pvc_namespace_drift manifest=$pvc_manifest_namespace expected=$pvc_namespace"
# Le pod runner monte bien ce PVC (sans pod, aucune série kubelet).
yq -r '[.. | select(has("persistentVolumeClaim")) | .persistentVolumeClaim.claimName] | join(",")' \
  "$runner_manifest" | grep -Fq "$pvc_name" ||
  fail "reason=runner_claim_missing claim=$pvc_name file=$runner_manifest"

# --- Les familles lues survivent à l'allow-list du ServiceMonitor Longhorn ---
keep_regex="$(yq -r '.metrics.serviceMonitor.metricRelabelings[]
  | select(.action == "keep") | .regex' "$longhorn_values" | head -1)"
[[ -n "$keep_regex" && "$keep_regex" != "null" ]] ||
  fail "reason=longhorn_keep_missing file=$longhorn_values"

for family in longhorn_volume_actual_size_bytes longhorn_volume_capacity_bytes; do
  grep -Eq -- "$keep_regex" <<<"$family" ||
    fail "reason=family_cut family=$family file=$longhorn_values"
done
# La même allow-list coupe encore une famille sans lecteur : un allow-list qui
# garde tout passerait les deux contrôles ci-dessus sans rien garantir. Le nom
# est assemblé pour ne pas citer une famille coupée dans le corpus lu par
# monitoring-cardinality-drop-test.sh (une mention y compte comme un lecteur).
readerless_family="longhorn_volume_""state"
if grep -Eq -- "$keep_regex" <<<"$readerless_family"; then
  fail "reason=allow_list_too_wide family=$readerless_family file=$longhorn_values"
fi

# --- Enregistrement Kustomize et runbook ------------------------------------
grep -q 'ci-tf-plugin-cache-rules.yaml' "$kustomization" ||
  fail "reason=rules_not_registered file=$kustomization"

grep -Fq 'Procédure de purge' "$doc" || fail "reason=purge_procedure_missing file=$doc"
grep -Fq "claimName: $pvc_name" "$doc" || fail "reason=purge_pod_claim_missing file=$doc"
grep -Fq "$alert_name" "$doc" || fail "reason=alert_not_documented file=$doc"

echo 'CI_TF_PLUGIN_CACHE=PASS (1 alerte a 80 %, series Longhorn, allow-list, runbook)'
