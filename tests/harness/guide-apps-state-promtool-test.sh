#!/usr/bin/env bash
# PLT-1113 : les regles d'etat des applications (monitoring/prometheus-stack/guide-apps-rules.yaml),
# evaluees par promtool sur des series factices. Outils : yq, promtool (PROMTOOL=<chemin>).
# Sans outil : BLOCKED (code 2), jamais un succes silencieux.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
promtool="${PROMTOOL:-promtool}"
for tool in "$promtool" yq; do
  command -v "$tool" >/dev/null 2>&1 || {
    echo "GUIDE_APPS_STATE=BLOCKED missing_tool=$tool" >&2
    exit 2
  }
done

work="$(mktemp -d "${TMPDIR:-/tmp}/guide-apps-state.XXXXXX")"
trap 'rm -rf "$work"' EXIT

root="$repo_root/k8s/infrastructure/monitoring/prometheus-stack"
yq -e '.resources[] | select(. == "guide-apps-rules.yaml")' "$root/kustomization.yaml" >/dev/null || {
  echo "GUIDE_APPS_STATE=FAIL guide-apps-rules.yaml absent du kustomization" >&2
  exit 1
}
yq '.spec' "$root/guide-apps-rules.yaml" >"$work/rules.yaml"

# Chaque application a plusieurs sondes doit etre citee avec leur nombre : sinon une sonde disparue passe inapercue.
counts="$(yq -r '.serviceMonitor.targets[] | select(.name == "guide-*") | .additionalMetricsRelabels.app' \
  "$repo_root/k8s/infrastructure/monitoring/blackbox/values.yaml" | sort | uniq -c)"
expected="$(awk '$1 > 1 {apps[$1] = apps[$1] (apps[$1] ? "|" : "") $2}
  END {for (n in apps) printf "app=~\"%s\",target=~\"guide-.*\"}[11m]))) < %d)\n", apps[n], n}' <<<"$counts" | sort)"
found="$(grep -o 'app=~"[^"]*",target=~"guide-\.\*"}\[11m\]))) < [0-9]*)' "$work/rules.yaml" | sort)"
[[ -n "$expected" && "$found" == "$expected" ]] || {
  echo "GUIDE_APPS_STATE=FAIL nombre de sondes par application : attendu [$expected], trouve [$found]" >&2
  exit 1
}

# Une mesure toutes les 5 minutes, comme les sondes ; `_` = pas de mesure.
cat >"$work/test.yaml" <<'YAML'
rule_files: [rules.yaml]
evaluation_interval: 1m
tests:
  - name: panne-apres-trois-mesures-puis-retour
    interval: 5m
    input_series:
      - {series: 'probe_success{app="a",target="guide-a",pod="p"}', values: '1 1 1 0 0 0 0 1 1'}
    promql_expr_test:
      - {expr: 'guide_app:etat', eval_time: 11m, exp_samples: [{labels: 'guide_app:etat{app="a"}', value: 1}]}
      # une puis deux mesures ratees : pas de panne
      - {expr: 'guide_app:etat', eval_time: 16m, exp_samples: [{labels: 'guide_app:etat{app="a"}', value: 1}]}
      - {expr: 'guide_app:etat', eval_time: 24m, exp_samples: [{labels: 'guide_app:etat{app="a"}', value: 1}]}
      - {expr: 'guide_app:etat', eval_time: 31m, exp_samples: [{labels: 'guide_app:etat{app="a"}', value: 0}]}
      - {expr: 'guide_app:mesure', eval_time: 31m, exp_samples: [{labels: 'guide_app:mesure{app="a"}', value: 1800}]}
      - {expr: 'guide_app:etat', eval_time: 36m, exp_samples: [{labels: 'guide_app:etat{app="a"}', value: 1}]}
      # depuis : derniere evaluation avant le changement
      - {expr: 'guide_app:changement', eval_time: 31m, exp_samples: [{labels: 'guide_app:changement{app="a"}', value: 1500}]}
  - name: sonde-coupee-puis-inconnu
    interval: 5m
    input_series:
      - {series: 'probe_success{app="a",target="guide-a"}', values: '1 1 1 _ _ _ _ _'}
    promql_expr_test:
      - {expr: 'guide_app:etat', eval_time: 19m, exp_samples: [{labels: 'guide_app:etat{app="a"}', value: 1}]}
      - {expr: 'guide_app:etat', eval_time: 25m, exp_samples: [{labels: 'guide_app:etat{app="a"}', value: 2}]}
      - {expr: 'guide_app:mesure', eval_time: 25m, exp_samples: []}
  - name: deux-sondes-une-coupee-ou-en-panne
    interval: 5m
    input_series:
      - {series: 'probe_success{app="rakazo",target="guide-d-api"}', values: '1x12'}
      - {series: 'probe_success{app="rakazo",target="guide-d-web"}', values: '1 1 1 _ _ _ _ _'}
      - {series: 'probe_success{app="matrix",target="guide-e-api"}', values: '1x12'}
      - {series: 'probe_success{app="matrix",target="guide-e-web"}', values: '1 0x12'}
      # une sonde hors du guide ne compte pas
      - {series: 'probe_success{app="x",target="element-web-ui"}', values: '1x12'}
    promql_expr_test:
      - expr: guide_app:etat
        eval_time: 30m
        exp_samples:
          - {labels: 'guide_app:etat{app="matrix"}', value: 0}
          - {labels: 'guide_app:etat{app="rakazo"}', value: 2}
  # Une sonde disparue ne s'oublie pas : toujours inconnu a 90 min et a 5 h.
  - name: sonde-disparue-jamais-marche
    interval: 5m
    input_series:
      - {series: 'probe_success{app="lasuite-drive",target="guide-api"}', values: '1x61'}
      - {series: 'probe_success{app="lasuite-drive",target="guide-web"}', values: '1 1 1 _x58'}
    promql_expr_test:
      - {expr: 'guide_app:etat', eval_time: 90m, exp_samples: [{labels: 'guide_app:etat{app="lasuite-drive"}', value: 2}]}
      - {expr: 'guide_app:etat', eval_time: 5h, exp_samples: [{labels: 'guide_app:etat{app="lasuite-drive"}', value: 2}]}
  - name: aucun-changement-en-24h
    interval: 5m
    input_series:
      - {series: 'probe_success{app="a",target="guide-a"}', values: '1x300'}
    promql_expr_test:
      - {expr: 'guide_app:changement', eval_time: 23h, exp_samples: []}
      - {expr: 'guide_app:changement', eval_time: 25h, exp_samples: [{labels: 'guide_app:changement{app="a"}', value: 0}]}
  - name: en-veille-jamais-en-panne
    interval: 5m
    input_series:
      - {series: 'kube_deployment_spec_replicas{namespace="mealie",deployment="mealie"}', values: '0x6 1x6'}
      - {series: 'probe_success{app="mealie",target="guide-mealie"}', values: '0x6 1x6'}
    promql_expr_test:
      - {expr: 'guide_app:etat', eval_time: 25m, exp_samples: [{labels: 'guide_app:etat{app="mealie"}', value: 3}]}
      - {expr: 'guide_app:etat', eval_time: 40m, exp_samples: [{labels: 'guide_app:etat{app="mealie"}', value: 1}]}
YAML

cd "$work"
"$promtool" test rules test.yaml
echo "GUIDE_APPS_STATE=PASS"
