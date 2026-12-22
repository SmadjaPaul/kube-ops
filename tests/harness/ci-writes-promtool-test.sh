#!/usr/bin/env bash
# PLT-935 : comportement des règles d'écritures CI (promtool).
#
# Les bases de 134 et 290 Go/jour viennent des volumes Longhorn. Les alertes
# doivent donc lire cette métrique, pas la couche conteneur (cAdvisor), et ne
# jamais additionner les deux.
#
# Cas couverts : normal, dépassement des deux bases, workload sans volume
# (website, dossiers en RAM), séries absentes, pod court, PVC non attribué, série
# dupliquée, renommage partiel, cache partagé, sortie de fenêtre. Puis sept mutations des règles : chacune doit faire échouer le test.
#
# Outils : yq, python3, promtool (PROMTOOL=<chemin> pour surcharger).
# Sans promtool : BLOCKED (code 2), jamais un succès silencieux.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
promtool="${PROMTOOL:-promtool}"
for tool in "$promtool" yq python3; do
  command -v "$tool" >/dev/null 2>&1 || {
    echo "CI_WRITES_PROMTOOL=BLOCKED missing_tool=$tool" >&2
    exit 2
  }
done

fail() {
  echo "CI_WRITES_PROMTOOL=FAIL $*" >&2
  exit 1
}

work="$(mktemp -d "${TMPDIR:-/tmp}/ci-writes-promtool.XXXXXX")"
trap 'rm -rf "$work"' EXIT

# Le label `automation` (kube-ops#2850) est retiré : prometheus-rule-contract-test.sh
# le vérifie, et ce test reste vrai avec ou sans lui.
yq '.spec | del(.groups[].rules[].annotations) | del(.groups[].rules[].labels.automation)' \
  "$repo_root/k8s/infrastructure/monitoring/prometheus-stack/ci-writes-rules.yaml" >"$work/ci.rules.yaml"

# Un PVC de runner vit quelques minutes puis disparaît (`stale`).
# `100000000x19 stale` : 100 Mo/s relevés 20 fois à 30 s d'écart = 60 Go.
cat >"$work/ci.test.yaml" <<'YAML'
rule_files: [ci.rules.yaml]
# promtool évalue tous les groupes à ce pas et ignore leur `interval` : il doit
# valoir l'`interval: 30s` du groupe Longhorn, vérifié par
# ci-writes-dashboard-test.sh.
evaluation_interval: 30s
tests:
  # Volume sous les bases, réparti sur `work` et `tmp`. La couche conteneur
  # écrit 100 Go : additionnée aux 70 Go Longhorn, elle dépasserait 134 Go.
  - name: normal
    interval: 30s
    input_series:
      - series: 'longhorn_volume_write_throughput{namespace="longhorn-system",volume="pvc-1",pvc_namespace="arc-runners-agent-harness",pvc="agent-harness-ci-arc-runner-aaaaa-work"}'
        values: '100000000x19 stale'
      - series: 'longhorn_volume_write_throughput{namespace="longhorn-system",volume="pvc-2",pvc_namespace="arc-runners-agent-harness",pvc="agent-harness-ci-arc-runner-aaaaa-tmp"}'
        values: '0x9 50000000x3 0x5 stale'
      - series: 'longhorn_volume_write_throughput{namespace="longhorn-system",volume="pvc-3",pvc_namespace="arc-runners",pvc="homelab-infra-ci-arc-runner-bbbbb-tmp"}'
        values: '_x40 50000000x1 stale'
      # Un pilote non mesuré et un volume applicatif : hors du total.
      - series: 'longhorn_volume_write_throughput{namespace="longhorn-system",volume="pvc-4",pvc_namespace="arc-runners",pvc="homelab-iac-pilot-arc-runner-ccccc-tmp"}'
        values: '1000000000x19 stale'
      - series: 'longhorn_volume_write_throughput{namespace="longhorn-system",volume="pvc-5",pvc_namespace="media",pvc="romm-data"}'
        values: '1000000000x400'
      - series: 'container_fs_writes_bytes_total{namespace="arc-runners-agent-harness",pod="agent-harness-ci-arc-runner-aaaaa",container="runner"}'
        values: '0+5000000000x20'
    promql_expr_test:
      - expr: kubeops:ci_longhorn_writes_bytes:1d
        eval_time: 2h
        exp_samples:
          - {labels: 'kubeops:ci_longhorn_writes_bytes:1d{workload="agent-harness"}', value: 66000000000}
          - {labels: 'kubeops:ci_longhorn_writes_bytes:1d{workload="homelab-infra-ci"}', value: 3000000000}
      - expr: kubeops:ci_longhorn_writes_bytes_namespace:1d
        eval_time: 2h
        exp_samples:
          - {labels: 'kubeops:ci_longhorn_writes_bytes_namespace:1d{namespace="arc-runners-agent-harness"}', value: 66000000000}
          - {labels: 'kubeops:ci_longhorn_writes_bytes_namespace:1d{namespace="arc-runners"}', value: 603000000000}
    alert_rule_test:
      - {eval_time: 2h, alertname: CIRunnerWritesAboveReference, exp_alerts: []}
      - {eval_time: 2h, alertname: CIRunnerWritesAboveCeiling, exp_alerts: []}
      - {eval_time: 2h, alertname: CIRunnerContainerWritesAboveReference, exp_alerts: []}
      - {eval_time: 2h, alertname: CIRunnerWritesUnattributed, exp_alerts: []}

  # 180 Go sur deux workloads, aucun au-dessus de 134 Go seul, 1 Go côté
  # conteneur : la forme du 21/12, où l'ancien calcul restait muet.
  - name: depassement-reference
    interval: 30s
    input_series:
      - series: 'longhorn_volume_write_throughput{pvc_namespace="arc-runners-agent-harness",pvc="agent-harness-ci-arc-runner-aaaaa-work"}'
        values: '200000000x19 stale'
      - series: 'longhorn_volume_write_throughput{pvc_namespace="arc-runners",pvc="homelab-infra-ci-arc-runner-bbbbb-tmp"}'
        values: '100000000x19 stale'
      - series: 'container_fs_writes_bytes_total{namespace="arc-runners",pod="homelab-infra-ci-arc-runner-bbbbb",container="runner"}'
        values: '0+50000000x20'
    alert_rule_test:
      - eval_time: 2h
        alertname: CIRunnerWritesAboveReference
        exp_alerts: [{exp_labels: {severity: warning}}]
      - {eval_time: 2h, alertname: CIRunnerWritesAboveCeiling, exp_alerts: []}
      # Les écritures sortent de la fenêtre de 24 h : l'alerte s'éteint.
      - {eval_time: 25h, alertname: CIRunnerWritesAboveReference, exp_alerts: []}

  # 300 Go : les deux bases sont dépassées.
  - name: depassement-plafond
    interval: 30s
    input_series:
      - series: 'longhorn_volume_write_throughput{pvc_namespace="arc-runners-kube-ops-pr",pvc="kube-ops-pr-ci-arc-runner-ddddd-work"}'
        values: '500000000x19 stale'
    alert_rule_test:
      - eval_time: 2h
        alertname: CIRunnerWritesAboveReference
        exp_alerts: [{exp_labels: {severity: warning}}]
      - eval_time: 2h
        alertname: CIRunnerWritesAboveCeiling
        exp_alerts: [{exp_labels: {severity: critical}}]

  # website : dossiers en RAM, aucun volume. 300 Go côté conteneur
  # déclenchent les alertes de cette couche, pas celles des volumes. Pas de série
  # Longhorn, donc pas de zéro inventé ni d'alerte « non attribué ».
  - name: workload-sans-volume
    interval: 30s
    input_series:
      - series: 'container_fs_writes_bytes_total{namespace="arc-runners-website",pod="website-ci-arc-runner-eeeee",container="runner"}'
        values: '0+7500000000x40'
      - series: 'longhorn_volume_write_throughput{pvc_namespace="arc-runners-kube-ops",pvc="kube-ops-ci-arc-runner-fffff-work"}'
        values: '0x19 stale'
    promql_expr_test:
      # Un volume monté qui n'écrit pas est un zéro observé.
      - expr: kubeops:ci_longhorn_writes_bytes:1d
        eval_time: 1h
        exp_samples:
          - {labels: 'kubeops:ci_longhorn_writes_bytes:1d{workload="kube-ops"}', value: 0}
      - expr: count by (workload) (kubeops:ci_container_writes_bytes:1d > 299000000000)
        eval_time: 1h
        exp_samples: [{labels: '{workload="website"}', value: 1}]
    alert_rule_test:
      - {eval_time: 1h, alertname: CIRunnerWritesAboveReference, exp_alerts: []}
      - eval_time: 1h
        alertname: CIRunnerContainerWritesAboveReference
        exp_alerts: [{exp_labels: {severity: warning}}]
      - eval_time: 1h
        alertname: CIRunnerContainerWritesAboveCeiling
        exp_alerts: [{exp_labels: {severity: critical}}]
      - {eval_time: 1h, alertname: CIRunnerWritesUnattributed, exp_alerts: []}

  # Aucune série CI : aucune valeur, aucune alerte.
  - name: series-absentes
    interval: 30s
    input_series:
      - series: 'longhorn_volume_write_throughput{pvc_namespace="media",pvc="romm-data"}'
        values: '1000000000x240'
    promql_expr_test:
      - {expr: 'kubeops:ci_longhorn_writes_bytes:1d', eval_time: 2h, exp_samples: []}
      - {expr: 'kubeops:ci_container_writes_bytes:1d', eval_time: 2h, exp_samples: []}
    alert_rule_test:
      - {eval_time: 2h, alertname: CIRunnerWritesAboveReference, exp_alerts: []}
      - {eval_time: 2h, alertname: CIRunnerWritesUnattributed, exp_alerts: []}

  # Pod de deux minutes : 12 Go. Une moyenne étendue à 24 h en ferait 8 640 Go.
  - name: pod-court
    interval: 30s
    input_series:
      - series: 'longhorn_volume_write_throughput{pvc_namespace="arc-runners-kube-ops",pvc="kube-ops-ci-arc-runner-ggggg-work"}'
        values: '_x60 100000000x3 stale'
    promql_expr_test:
      - expr: kubeops:ci_longhorn_writes_bytes:1d
        eval_time: 2h
        exp_samples:
          - {labels: 'kubeops:ci_longhorn_writes_bytes:1d{workload="kube-ops"}', value: 12000000000}
    alert_rule_test:
      - {eval_time: 2h, alertname: CIRunnerWritesAboveReference, exp_alerts: []}
      - {eval_time: 2h, alertname: CIRunnerWritesAboveCeiling, exp_alerts: []}

  # Convention de nom changée : chaque couche signale son propre trou.
  - name: non-attribue
    interval: 30s
    input_series:
      - series: 'longhorn_volume_write_throughput{pvc_namespace="arc-runners",pvc="renamed-runner-hhhhh-tmp"}'
        values: '100000000x19 stale'
      - series: 'container_fs_writes_bytes_total{namespace="arc-runners-website",pod="renamed-iiiii",container="runner"}'
        values: '0+500000000x20'
    alert_rule_test:
      - eval_time: 2h
        alertname: CIRunnerWritesUnattributed
        exp_alerts:
          - exp_labels: {severity: warning, layer: longhorn, namespace: arc-runners, workload: homelab-infra-ci}
          - exp_labels: {severity: warning, layer: container, namespace: arc-runners-website, workload: website}

  # Renommage partiel : un runner reste attribué, l'autre non. Le total ne
  # compte que le premier, l'alerte doit le dire pour les deux couches.
  - name: renommage-partiel
    interval: 30s
    input_series:
      - series: 'longhorn_volume_write_throughput{volume="v1",pvc_namespace="arc-runners",pvc="homelab-infra-ci-arc-runner-kkkkk-tmp"}'
        values: '10000000x19 stale'
      - series: 'longhorn_volume_write_throughput{volume="v2",pvc_namespace="arc-runners",pvc="renamed-runner-lllll-tmp"}'
        values: '100000000x19 stale'
      - series: 'container_fs_writes_bytes_total{namespace="arc-runners-website",pod="website-ci-arc-runner-mmmmm",container="runner"}'
        values: '0+50000000x20'
      - series: 'container_fs_writes_bytes_total{namespace="arc-runners-website",pod="renamed-nnnnn",container="runner"}'
        values: '0+500000000x20'
    alert_rule_test:
      - eval_time: 2h
        alertname: CIRunnerWritesUnattributed
        exp_alerts:
          - exp_labels: {severity: warning, layer: longhorn, namespace: arc-runners, workload: homelab-infra-ci}
          - exp_labels: {severity: warning, layer: container, namespace: arc-runners-website, workload: website}

  # Le cache OpenTofu partagé écrit 60 Go sans aucun runner attribué : il compte
  # dans son namespace, il n'est ni un workload ni une attribution perdue.
  - name: cache-partage
    interval: 30s
    input_series:
      - series: 'longhorn_volume_write_throughput{volume="v3",pvc_namespace="arc-runners",pvc="homelab-infra-ci-tf-plugin-cache"}'
        values: '100000000x19 stale'
    promql_expr_test:
      - {expr: 'kubeops:ci_longhorn_writes_bytes:1d', eval_time: 2h, exp_samples: []}
      - expr: kubeops:ci_longhorn_writes_bytes_namespace:1d
        eval_time: 2h
        exp_samples:
          - {labels: 'kubeops:ci_longhorn_writes_bytes_namespace:1d{namespace="arc-runners"}', value: 60000000000}
    alert_rule_test:
      - {eval_time: 2h, alertname: CIRunnerWritesUnattributed, exp_alerts: []}

  # Le même volume vu par deux longhorn-manager (reprise) : 80 Go, pas 160.
  - name: serie-dupliquee
    interval: 30s
    input_series:
      - series: 'longhorn_volume_write_throughput{pod="longhorn-manager-a",volume="pvc-9",pvc_namespace="arc-runners",pvc="homelab-infra-ci-arc-runner-jjjjj-tmp"}'
        values: '133333333x19 stale'
      - series: 'longhorn_volume_write_throughput{pod="longhorn-manager-b",volume="pvc-9",pvc_namespace="arc-runners",pvc="homelab-infra-ci-arc-runner-jjjjj-tmp"}'
        values: '133333333x19 stale'
    promql_expr_test:
      - expr: kubeops:ci_longhorn_writes_bytes:1d
        eval_time: 2h
        exp_samples:
          - {labels: 'kubeops:ci_longhorn_writes_bytes:1d{workload="homelab-infra-ci"}', value: 79999999800}
    alert_rule_test:
      - {eval_time: 2h, alertname: CIRunnerWritesAboveReference, exp_alerts: []}
YAML

(cd "$work" && "$promtool" check rules ci.rules.yaml >/dev/null) || fail "reason=invalid_rules"
(cd "$work" && "$promtool" test rules ci.test.yaml) >"$work/out" 2>&1 || {
  cat "$work/out" >&2
  fail "reason=rules_behaviour"
}

# Mutations : le même test doit échouer sur chaque règle fautive.
mkdir "$work/mutant"
cp "$work/ci.test.yaml" "$work/mutant/"
mutate() { # mutate <nom> <texte attendu dans l'échec> (<ancien> <nouveau>)+
  python3 - "$work/ci.rules.yaml" "$work/mutant/ci.rules.yaml" "${@:3}" <<'PY' || fail "reason=mutation_not_applied mutation=$1"
import sys
src, dst, *pairs = sys.argv[1:]
text = open(src).read()
for old, new in zip(pairs[::2], pairs[1::2]):
    if old not in text:
        sys.exit(1)
    text = text.replace(old, new)
open(dst, "w").write(text)
PY
  (cd "$work/mutant" && "$promtool" check rules ci.rules.yaml >/dev/null) ||
    fail "reason=mutant_invalid mutation=$1"
  if (cd "$work/mutant" && "$promtool" test rules ci.test.yaml) >"$work/mutant/out" 2>&1; then
    fail "reason=mutation_survived mutation=$1"
  fi
  grep -qF "$2" "$work/mutant/out" || fail "reason=mutation_failed_elsewhere mutation=$1"
}

total='sum(kubeops:ci_longhorn_writes_bytes:1d) >'
# L'ancien calcul : les bases Longhorn comparées à la couche conteneur.
mutate ancien-calcul-cadvisor depassement-reference "$total" 'sum(kubeops:ci_container_writes_bytes:1d) >'
# Les deux couches additionnées.
mutate couches-additionnees 'name: normal' "$total" \
  '(sum(kubeops:ci_longhorn_writes_bytes:1d) + sum(kubeops:ci_container_writes_bytes:1d)) >'
# Une moyenne étendue à 24 h au lieu d'une somme d'échantillons.
mutate moyenne-24h pod-court 'sum_over_time(' 'avg_over_time(' '[1d]) * 30' '[1d]) * 86400'
# La couche conteneur sans seuil : website pourrait écrire sans limite.
mutate conteneur-sans-seuil CIRunnerContainerWritesAboveCeiling \
  'sum(kubeops:ci_container_writes_bytes:1d) >' 'sum(kubeops:ci_longhorn_writes_bytes:1d) >'
# Un volume vu deux fois compté deux fois.
mutate sans-dedoublonnage 'name: serie-dupliquee' 'max by (volume, pvc_namespace, pvc)' 'sum by (volume, pvc_namespace, pvc)'

# L'ancien garde : une série attribuée suffit à masquer le reste.
mutate garde-unless 'name: renommage-partiel' \
  '"layer", "longhorn", "namespace", ".+")' '"layer", "longhorn", "namespace", ".+") unless on (workload) kubeops:ci_longhorn_writes_bytes:1d'
# Le cache partagé pris pour une attribution perdue.
mutate cache-non-exclu 'name: cache-partage' '|homelab-infra-ci-tf-plugin-cache"' '"'

echo 'CI_WRITES_PROMTOOL=PASS (10 cas, 7 mutations)'
