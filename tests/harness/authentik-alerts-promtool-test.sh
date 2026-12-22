#!/usr/bin/env bash
# Alertes Authentik (monitoring/prometheus-stack/authentik-rules.yaml) évaluées par promtool,
# et règles du chart désactivées. Outils : yq, promtool (PROMTOOL=<chemin> pour surcharger).
# Sans promtool : BLOCKED (code 2), jamais un succès silencieux.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
promtool="${PROMTOOL:-promtool}"
for tool in "$promtool" yq; do
  command -v "$tool" >/dev/null 2>&1 || {
    echo "AUTHENTIK_ALERTS_PROMTOOL=BLOCKED missing_tool=$tool" >&2
    exit 2
  }
done

fail() {
  echo "AUTHENTIK_ALERTS_PROMTOOL=FAIL $*" >&2
  exit 1
}

work="$(mktemp -d "${TMPDIR:-/tmp}/authentik-promtool.XXXXXX")"
trap 'rm -rf "$work"' EXIT

root="$repo_root/k8s/infrastructure/monitoring/prometheus-stack"
yq -e '.resources[] | select(. == "authentik-rules.yaml")' "$root/kustomization.yaml" >/dev/null ||
  fail "authentik-rules.yaml absent du kustomization"
[[ "$(yq '.prometheus.rules.enabled' "$repo_root/k8s/infrastructure/auth/authentik/values.yaml")" == false ]] ||
  fail "les règles du chart doublent celles du dépôt"
yq '.spec | del(.groups[].rules[].annotations)' "$root/authentik-rules.yaml" >"$work/rules.yaml"

cat >"$work/test.yaml" <<'YAML'
rule_files: [rules.yaml]
evaluation_interval: 1m
tests:
  - name: worker-perdu-puis-revenu
    interval: 1m
    input_series:
      - {series: 'authentik_tasks_workers{pod="a",version="v"}', values: '1x10 0x30 1x20'}
    alert_rule_test:
      - {eval_time: 15m, alertname: NoWorkersConnected, exp_alerts: []}
      - eval_time: 25m
        alertname: NoWorkersConnected
        exp_alerts: [{exp_labels: {severity: critical, automation: investigate}}]
      - {eval_time: 45m, alertname: NoWorkersConnected, exp_alerts: []}
  - name: un-outpost-sur-deux-perdu
    interval: 1m
    input_series:
      - {series: 'authentik_outposts_connected{outpost="perdu",uid="u1",pid="1"}', values: '0x60'}
      - {series: 'authentik_outposts_connected{outpost="sain",uid="u2",pid="1"}', values: '0x60'}
      - {series: 'authentik_outposts_connected{outpost="sain",uid="u2",pid="2"}', values: '1x60'}
      - {series: 'authentik_outposts_connected{outpost="ignore",uid="specific.x",pid="1"}', values: '0x60'}
    alert_rule_test:
      - {eval_time: 20m, alertname: DisconnectedOutposts, exp_alerts: []}
      - eval_time: 35m
        alertname: DisconnectedOutposts
        exp_alerts: [{exp_labels: {outpost: perdu, severity: critical, automation: investigate}}]
  # Une erreur toutes les 10 min pendant 3 h, puis guérison à 180 min.
  - name: echec-repete-puis-gueri
    interval: 10m
    input_series:
      - {series: 'authentik_tasks_errors_total{actor_name="t",queue_name="q",pod="a"}', values: '0+1x18 18x30'}
    alert_rule_test:
      - eval_time: 2h
        alertname: FailedSystemTasks
        exp_alerts: &sonne [{exp_labels: {actor_name: t, severity: warning, automation: investigate}}]
      - {eval_time: 3h, alertname: FailedSystemTasks, exp_alerts: *sonne}
      - {eval_time: 3h40m, alertname: FailedSystemTasks, exp_alerts: []}
      - {eval_time: 5h, alertname: FailedSystemTasks, exp_alerts: []}
  # Une tâche horaire toujours en échec sonne, même avec une heure entre deux erreurs.
  - name: tache-horaire-en-echec
    interval: 1m
    input_series:
      - {series: 'authentik_tasks_errors_total{actor_name="t",queue_name="q",pod="a"}', values: '0x59 1x59 2x59 3x59'}
    alert_rule_test:
      - {eval_time: 65m, alertname: FailedSystemTasks, exp_alerts: []}
      - eval_time: 125m
        alertname: FailedSystemTasks
        exp_alerts: *sonne
      - eval_time: 185m
        alertname: FailedSystemTasks
        exp_alerts: *sonne
  # Une rafale unique ne sonne jamais.
  - name: rafale-isolee
    interval: 1m
    input_series:
      - {series: 'authentik_tasks_errors_total{actor_name="t",queue_name="q",pod="a"}', values: '0x59 3x240'}
    alert_rule_test:
      - {eval_time: 65m, alertname: FailedSystemTasks, exp_alerts: []}
      - {eval_time: 95m, alertname: FailedSystemTasks, exp_alerts: []}
      - {eval_time: 3h, alertname: FailedSystemTasks, exp_alerts: []}
YAML
(cd "$work" && "$promtool" test rules test.yaml) || fail "une alerte ne se comporte pas comme attendu"

# Cas négatif : sans la condition récente, l'alerte dure après la guérison et le test échoue.
yq -i '(.groups[].rules[] | select(.alert == "FailedSystemTasks")).expr =
  "sum by (actor_name) (increase(authentik_tasks_errors_total[2h])) > 0"' "$work/rules.yaml"
if (cd "$work" && "$promtool" test rules test.yaml) >"$work/negative.log" 2>&1; then
  fail "self-test : l'alerte sans condition récente a été acceptée"
fi

echo "AUTHENTIK_ALERTS_PROMTOOL=PASS"
