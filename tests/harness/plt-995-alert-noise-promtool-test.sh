#!/usr/bin/env bash
# PLT-995 : deux regles bruyantes. Chacune doit encore sonner sur un vrai cas :
# un nouveau maximum d'orphelins Argo CD, et des quotas CPU hors runners CI
# au-dessus de 1,5 fois le CPU du cluster.
# KubeJobNotCompleted : les Jobs permanents optio/optio-wf-* sont muets, leurs voisins sonnent.
# Outils : yq, promtool (PROMTOOL=<chemin> pour surcharger).
# Sans promtool : BLOCKED (code 2), jamais un succes silencieux.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
promtool="${PROMTOOL:-promtool}"
for tool in "$promtool" yq; do
  command -v "$tool" >/dev/null 2>&1 || {
    echo "PLT995_ALERT_NOISE_PROMTOOL=BLOCKED missing_tool=$tool" >&2
    exit 2
  }
done

# La regle du chart doit rester coupee, sinon les deux sonnent sous le meme nom.
disabled="$(yq '.defaultRules.disabled.KubeCPUQuotaOvercommit' "$repo_root/k8s/infrastructure/monitoring/prometheus-stack/values.yaml")"
[ "$disabled" = true ] || {
  echo "PLT995_ALERT_NOISE_PROMTOOL=FAIL KubeCPUQuotaOvercommit du chart non coupee ($disabled)" >&2
  exit 1
}

work="$(mktemp -d "${TMPDIR:-/tmp}/plt995-promtool.XXXXXX")"
trap 'rm -rf "$work"' EXIT

monitoring="$repo_root/k8s/infrastructure/monitoring"
yq 'select(.metadata.name == "argocd-orphan-monitoring" and .kind == "PrometheusRule") | .spec | del(.groups[].rules[].annotations)' \
  "$monitoring/scrape-targets/argocd-monitoring.yaml" >"$work/argocd.rules.yaml"
yq '.spec | .groups[].rules |= map(select(.alert == "KubeCPUQuotaOvercommit")) | del(.groups[].rules[].annotations)' \
  "$monitoring/prometheus-stack/quota-rules.yaml" >"$work/quota.rules.yaml"
yq '.spec | .groups[].rules |= map(select(.alert == "KubeJobNotCompleted")) | del(.groups[].rules[].annotations)' \
  "$monitoring/prometheus-stack/batch-pdb-rules.yaml" >"$work/job.rules.yaml"

# Orphelins : une journee d'oscillation 57-59, puis un nouveau maximum a 30 h.
cat >"$work/test.yaml" <<'YAML'
rule_files:
  - argocd.rules.yaml
  - quota.rules.yaml
  - job.rules.yaml
evaluation_interval: 5m
tests:
  # Retour au maximum deja vu : pas d'alerte.
  - {name: retour-au-maximum, interval: 5m, input_series: [{series: 'argocd_app_orphaned_resources_count{project="apps",name="a"}', values: '59x11 57x11 59x11'}], alert_rule_test: [{eval_time: 2h30m, alertname: ArgoCDOrphanedResourcesGrowing, exp_alerts: []}]}
  # Au-dessus du maximum des 24 h, sous celui des 7 jours : pas d'alerte.
  - {name: sous-le-maximum-de-7-jours, interval: 5m, input_series: [{series: 'argocd_app_orphaned_resources_count{project="apps",name="a"}', values: '65x11 57x348 63x24'}], alert_rule_test: [{eval_time: 30h45m, alertname: ArgoCDOrphanedResourcesGrowing, exp_alerts: []}]}
  - name: orphelins
    interval: 5m
    input_series:
      - series: 'argocd_app_orphaned_resources_count{project="apps",name="a"}'
        values: '57+0x2 59+0x2 57+0x2 59+0x2 57x348 63x24'
    alert_rule_test:
      - {eval_time: 29h, alertname: ArgoCDOrphanedResourcesGrowing, exp_alerts: []}
      - eval_time: 30h45m
        alertname: ArgoCDOrphanedResourcesGrowing
        exp_alerts:
          - exp_labels: {project: apps, severity: warning, automation: investigate, root_cause_layer: argocd_ownership}
  # 10 CPU : des quotas de runners enormes ne comptent pas.
  - name: quotas-runners
    interval: 1m
    input_series:
      - series: 'kube_node_status_allocatable{job="kube-state-metrics",resource="cpu",node="n"}'
        values: '10x20'
      - series: 'kube_resourcequota{job="kube-state-metrics",namespace="optio",resourcequota="q",resource="requests.cpu",type="hard"}'
        values: '12x20'
      - series: 'kube_resourcequota{job="kube-state-metrics",namespace="arc-runners-x",resourcequota="q",resource="requests.cpu",type="hard"}'
        values: '20x20'
    alert_rule_test:
      - {eval_time: 15m, alertname: KubeCPUQuotaOvercommit, exp_alerts: []}
  - name: quotas-applications
    interval: 1m
    input_series:
      - series: 'kube_node_status_allocatable{job="kube-state-metrics",resource="cpu",node="n"}'
        values: '10x20'
      - series: 'kube_resourcequota{job="kube-state-metrics",namespace="optio",resourcequota="q",resource="requests.cpu",type="hard"}'
        values: '16x20'
    alert_rule_test:
      - eval_time: 15m
        alertname: KubeCPUQuotaOvercommit
        exp_alerts:
          - exp_labels: {severity: warning, automation: investigate}
  # Job actif depuis 13 h : seul le motif optio-wf-<24 hex>-<n> du namespace optio est muet.
  - name: jobs-bloques
    interval: 1m
    input_series:
      - series: 'kube_job_status_start_time{job="kube-state-metrics",namespace="optio",job_name="optio-wf-fe2b2f0443abf399da324e56-0"}'
        values: '0x800'
      - series: 'kube_job_status_active{job="kube-state-metrics",namespace="optio",job_name="optio-wf-fe2b2f0443abf399da324e56-0"}'
        values: '1x800'
      - series: 'kube_job_status_start_time{job="kube-state-metrics",namespace="optio",job_name="optio-wf-fe2b2f0443abf399da324e56-bloque"}'
        values: '0x800'
      - series: 'kube_job_status_active{job="kube-state-metrics",namespace="optio",job_name="optio-wf-fe2b2f0443abf399da324e56-bloque"}'
        values: '1x800'
      - series: 'kube_job_status_start_time{job="kube-state-metrics",namespace="optio",job_name="optio-secret-sync-29969655"}'
        values: '0x800'
      - series: 'kube_job_status_active{job="kube-state-metrics",namespace="optio",job_name="optio-secret-sync-29969655"}'
        values: '1x800'
      - series: 'kube_job_status_start_time{job="kube-state-metrics",namespace="apps",job_name="optio-wf-fe2b2f0443abf399da324e56-0"}'
        values: '0x800'
      - series: 'kube_job_status_active{job="kube-state-metrics",namespace="apps",job_name="optio-wf-fe2b2f0443abf399da324e56-0"}'
        values: '1x800'
    alert_rule_test:
      - eval_time: 13h
        alertname: KubeJobNotCompleted
        exp_alerts:
          - exp_labels: {namespace: optio, job_name: optio-wf-fe2b2f0443abf399da324e56-bloque, severity: warning, automation: investigate}
          - exp_labels: {namespace: optio, job_name: optio-secret-sync-29969655, severity: warning, automation: investigate}
          - exp_labels: {namespace: apps, job_name: optio-wf-fe2b2f0443abf399da324e56-0, severity: warning, automation: investigate}
YAML

"$promtool" test rules "$work/test.yaml"
echo "PLT995_ALERT_NOISE_PROMTOOL=PASS"
