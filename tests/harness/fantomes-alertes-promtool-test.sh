#!/usr/bin/env bash
# PRD-237 : FantomesMuet sonne quand une tâche planifiée ne passe plus, même si le pod répond encore
# (la jauge garde alors son dernier instant), et quand la mesure manque. Sinon elle se tait.
# Hors ligne : promtool (PROMTOOL ou PATH) et yq.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
rules="$repo_root/k8s/applications/catalog/fantomes/mesures.yaml"
promtool="${PROMTOOL:-$(command -v promtool || true)}"
fail() { echo "FANTOMES_ALERTES_PROMTOOL=FAIL $*" >&2; exit 1; }
[[ -n $promtool ]] || { echo "FANTOMES_ALERTES_PROMTOOL=BLOCKED promtool absent" >&2; exit 2; }

work="$(mktemp -d "${TMPDIR:-/tmp}/fantomes-alertes.XXXXXX")"
trap 'rm -rf "$work"' EXIT

# Sans les annotations : le test ne juge que les séries et les labels.
yq 'select(.kind == "PrometheusRule") | .spec | del(.groups[].rules[].annotations)' "$rules" >"$work/rules.yaml"

# promtool part de l'instant 0 : « 0+60x3000 » suit l'horloge, « 0x3000 » reste figée.
# cas NOM INSTANT FIGEE : la tâche FIGEE ne passe plus, les autres suivent l'horloge.
cas() {
  local nom=$1 instant=$2 figee=$3 t valeurs
  printf '  - name: %s\n    interval: 1m\n    input_series:\n' "$nom"
  for t in envoi releve relances; do
    valeurs='0+60x3000'; [[ $t != "$figee" ]] || valeurs='0x3000'
    printf "      - series: 'fantomes_derniere_passe_secondes{namespace=\"fantomes\", tache=\"%s\"}'\n        values: '%s'\n" "$t" "$valeurs"
  done
  printf '    alert_rule_test:\n      - alertname: FantomesMuet\n        eval_time: %s\n' "$instant"
  if [[ -z $figee ]]; then echo '        exp_alerts: []'; return; fi
  printf '        exp_alerts:\n          - exp_labels: {namespace: fantomes, tache: %s, severity: warning, automation: investigate}\n' "$figee"
}

{
  printf 'rule_files: [rules.yaml]\nevaluation_interval: 1m\ntests:\n'
  cas tout-tourne 49h ''
  cas envoi-fige 2h envoi
  cas releve-figee 2h releve
  cas relances-figees 49h relances
  cat <<'YAML'
  - name: aucune-mesure
    interval: 1m
    input_series: []
    alert_rule_test:
      - alertname: FantomesMuet
        eval_time: 31m
        exp_alerts:
          - exp_labels: {namespace: fantomes, severity: warning, automation: investigate}
YAML
} >"$work/test.yaml"

(cd "$work" && "$promtool" test rules test.yaml) || fail "FantomesMuet ne tire pas comme attendu"
echo "FANTOMES_ALERTES_PROMTOOL=PASS"
