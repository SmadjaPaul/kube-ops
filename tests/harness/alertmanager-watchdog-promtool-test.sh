#!/usr/bin/env bash
# PLT-584 : la regle Watchdog (dead-man switch) doit etre rendue par le chart et
# toujours tirer. promtool evalue la regle rendue, pas une copie.
#
# Chaine couverte : cette regle (ici) -> route `alertname = Watchdog` vers le
# receiver `healthchecks-watchdog` (tests/harness/d-recovery-contract-test.sh)
# -> check Healthchecks.io (homelab-infra). La reception hors cluster est une
# preuve RUNTIME, hors de ce test.
#
# Outils : kustomize, helm, yq, promtool (PROMTOOL=<chemin> pour surcharger).
# Sans promtool : BLOCKED (code 2), jamais un succes silencieux.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$repo_root"
# shellcheck source=scripts/lib/render-cache.sh
source scripts/lib/render-cache.sh

promtool="${PROMTOOL:-promtool}"
for tool in "$promtool" kustomize helm yq; do
  command -v "$tool" >/dev/null 2>&1 || {
    echo "WATCHDOG_PROMTOOL=BLOCKED missing_tool=$tool" >&2
    exit 2
  }
done

fail() {
  echo "WATCHDOG_PROMTOOL=FAIL $*" >&2
  exit 1
}

work="$(mktemp -d "${TMPDIR:-/tmp}/watchdog-promtool.XXXXXX")"
trap 'rm -rf "$work"' EXIT

rendered="$(render_root k8s/infrastructure/monitoring/prometheus-stack)" || fail "rendu kustomize impossible"

# PLT-992 : toute alerte rendue porte `automation`, aucune recording rule ne le porte (un label
# sur une serie enregistree casse les jointures du chart).
bad="$(yq -o=json -I=0 'select(.kind == "PrometheusRule")' "$rendered" | jq -r '
  .spec.groups[].rules[]
  | if .alert then select(.labels.automation == null) | "alerte sans label : " + .alert
    else select(.labels.automation != null) | "recording rule etiquetee : " + .record end')"
[[ -z "$bad" ]] || fail "$bad"

# PLT-992 : kubeApiserverBurnrate est actif mais absent de additionalRuleGroupLabels. L'exclusion
# ne vaut que si son groupe rendu contient des recording rules et aucune alerte ; un groupe
# renomme ou une alerte ajoutee par une montee du chart fait echouer ce controle.
burnrate="$(yq -o=json -I=0 'select(.kind == "PrometheusRule")' "$rendered" | jq -rs '
  [.[].spec.groups[] | select(.name == "kube-apiserver-burnrate.rules") | .rules[]]
  | "alertes=\([.[] | select(.alert)] | length) recording=\([.[] | select(.record)] | length)"')"
[[ "$burnrate" == "alertes=0 recording="[1-9]* ]] ||
  fail "kube-apiserver-burnrate.rules sans label automation : $burnrate"
echo "AUTOMATION_LABEL_EXCLUSION=PASS kube-apiserver-burnrate.rules $burnrate"

# Toutes les regles rendues nommees Watchdog, sans leurs annotations (texte
# amont, hors contrat).
yq eval-all '
  [select(.kind == "PrometheusRule") | .spec.groups[].rules[] | select(.alert == "Watchdog") | del(.annotations)]
  | {"groups": [{"name": "watchdog", "rules": .}]}
' "$rendered" >"$work/watchdog.rules.yaml"

count="$(yq '.groups[0].rules | length' "$work/watchdog.rules.yaml")"
[[ "$count" == "1" ]] || fail "attendu 1 regle Watchdog rendue, trouve $count"

cat >"$work/watchdog.test.yaml" <<'YAML'
rule_files:
  - watchdog.rules.yaml
evaluation_interval: 1m
tests:
  # Aucune serie en entree : le Watchdog ne depend d'aucune cible.
  - interval: 1m
    alert_rule_test:
      - eval_time: 0m
        alertname: Watchdog
        exp_alerts:
          - exp_labels:
              severity: none
              automation: investigate
      - eval_time: 24h
        alertname: Watchdog
        exp_alerts:
          - exp_labels:
              severity: none
              automation: investigate
    promql_expr_test:
      - expr: ALERTS{alertname="Watchdog"}
        eval_time: 1h
        exp_samples:
          - labels: ALERTS{alertname="Watchdog", alertstate="firing", automation="investigate", severity="none"}
            value: 1
YAML

(cd "$work" && "$promtool" test rules watchdog.test.yaml) || fail "la regle Watchdog ne tire pas comme attendu"

# Cas negatif : une regle qui ne tire plus doit faire echouer le meme test.
yq -i '.groups[0].rules[0].expr = "vector(1) == 0"' "$work/watchdog.rules.yaml"
if (cd "$work" && "$promtool" test rules watchdog.test.yaml) >"$work/negative.log" 2>&1; then
  fail "self-test : une regle Watchdog muette a ete acceptee"
fi

echo "WATCHDOG_PROMTOOL=PASS"

# PLT-622 : appele ici car c'est l'etape CI qui dispose de promtool.
PROMTOOL="$promtool" bash tests/harness/velero-backup-alerts-promtool-test.sh

# PLT-1030 : meme raison pour les alertes de fail-open de Kyverno.
PROMTOOL="$promtool" bash tests/harness/kyverno-fail-open-promtool-test.sh

# PRD-137 : meme raison : le test promtool de l'echeance du jeton Home
# Assistant n'a pas d'autre etape CI ou promtool est installe.
PROMTOOL="$promtool" bash tests/harness/ha-token-expiry-promtool-test.sh

# PLT-666 : meme raison : le test promtool de l'alerte VeleroBackupWithoutPodVolumes
# n'a pas d'autre etape CI ou promtool est installe.
PROMTOOL="$promtool" bash tests/harness/velero-backup-without-pod-volumes-promtool-test.sh

# PLT-1013 : meme raison : le test promtool des alertes du pipeline Orilue n'a
# pas d'autre etape CI ou promtool est installe.
PROMTOOL="$promtool" bash tests/harness/orilue-pipeline-alerts-promtool-test.sh

# Même raison : le test promtool des alertes Authentik n'a pas d'autre étape CI
# où promtool est installé.
PROMTOOL="$promtool" bash tests/harness/authentik-alerts-promtool-test.sh

# PRD-237 : meme raison : le test promtool de FantomesMuet.
PROMTOOL="$promtool" bash tests/harness/fantomes-alertes-promtool-test.sh

# PLT-1115 : meme raison : le test promtool de IaPersonneQuotaEleve.
PROMTOOL="$promtool" bash tests/harness/agentgateway-quota-alerte-promtool-test.sh
