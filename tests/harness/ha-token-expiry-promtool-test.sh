#!/usr/bin/env bash
# PRD-137 : l'echeance du jeton long-lived de l'utilisateur Home Assistant
# `reconciler` (21/02/2027, registre des jetons Maison) doit etre prevenue 30
# jours avant, soit a partir du 22/01/2027. promtool evalue la regle : muette
# avant le seuil, active a partir du seuil, et toujours active apres (l'alerte
# ne s'eteint que lorsque la date du registre change dans Git).
#
# Outils : yq, promtool (PROMTOOL=<chemin> pour surcharger).
# Sans promtool : BLOCKED (code 2), jamais un succes silencieux.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
promtool="${PROMTOOL:-promtool}"
for tool in "$promtool" yq; do
  command -v "$tool" >/dev/null 2>&1 || {
    echo "HA_TOKEN_EXPIRY_PROMTOOL=BLOCKED missing_tool=$tool" >&2
    exit 2
  }
done

fail() {
  echo "HA_TOKEN_EXPIRY_PROMTOOL=FAIL $*" >&2
  exit 1
}

work="$(mktemp -d "${TMPDIR:-/tmp}/ha-token-expiry-promtool.XXXXXX")"
trap 'rm -rf "$work"' EXIT

root_rel="k8s/infrastructure/monitoring/prometheus-stack"
rule_rel="$root_rel/home-assistant-token-rules.yaml"

# Sans cette ligne dans le kustomization, la regle est dans Git mais Argo ne la
# deploie pas et Prometheus ne l'evalue jamais (PLT-630).
grep -q 'home-assistant-token-rules.yaml' "$repo_root/$root_rel/kustomization.yaml" ||
  fail "la regle n'est pas une resource du root prometheus-stack"

[[ -f "$repo_root/$rule_rel" ]] || fail "regle absente : $rule_rel"

# Les annotations sont retirees : promtool compare aussi les annotations de
# l'alerte, or le test n'en attend aucune.
yq 'select(.metadata.name == "home-assistant-token-expiry") | .spec | del(.groups[].rules[].annotations)' \
  "$repo_root/$rule_rel" >"$work/ha-token.rules.yaml"

count="$(yq '[.groups[].rules[]] | length' "$work/ha-token.rules.yaml")"
[[ "$count" == "1" ]] || fail "attendue 1 regle rendue, trouve $count"

# L'horloge de promtool test rules part de `start_timestamp` (2027-01-01) : le
# seuil (2027-01-22) est le 21e jour, l'echeance (2027-02-21) le 51e jour.
# time() vaut alors 1800576000 au seuil et 1803168000 a l'echeance, les deux
# instants que la regle compare.
cat >"$work/ha-token.test.yaml" <<'YAML'
rule_files:
  - ha-token.rules.yaml
evaluation_interval: 1d
tests:
  - name: avant-le-seuil
    interval: 1d
    start_timestamp: "2027-01-01T00:00:00Z"
    alert_rule_test:
      - eval_time: 20d
        alertname: HaReconcilerTokenExpiring
        exp_alerts: []
  - name: a-partir-du-seuil
    interval: 1d
    start_timestamp: "2027-01-01T00:00:00Z"
    alert_rule_test:
      - eval_time: 21d
        alertname: HaReconcilerTokenExpiring
        exp_alerts:
          - exp_labels:
              severity: warning
              automation: runbook:ha-token-rotate
      - eval_time: 51d
        alertname: HaReconcilerTokenExpiring
        exp_alerts:
          - exp_labels:
              severity: warning
              automation: runbook:ha-token-rotate
      - eval_time: 81d
        alertname: HaReconcilerTokenExpiring
        exp_alerts:
          - exp_labels:
              severity: warning
              automation: runbook:ha-token-rotate
YAML

(cd "$work" && "$promtool" test rules ha-token.test.yaml) || fail "la regle ne tire pas comme attendu"

# Cas negatif : une regle qui ne s'arme plus doit faire echouer le meme test.
# vector(0) > 0 ne garde aucun element : l'alerte ne tire jamais.
yq -i '.groups[0].rules[0].expr = "vector(0) > 0"' "$work/ha-token.rules.yaml"
if (cd "$work" && "$promtool" test rules ha-token.test.yaml) >"$work/negative.log" 2>&1; then
  fail "self-test : une regle muette a ete acceptee"
fi

echo "HA_TOKEN_EXPIRY_PROMTOOL=PASS"
