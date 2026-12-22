#!/usr/bin/env bash
# PLT-1030 : une coupure breve des webhooks Kyverno reste un warning ; une coupure qui dure
# ou se repete donne une seule alerte critical.
# Outils : yq, promtool (PROMTOOL=<chemin> pour surcharger).
# Sans promtool : BLOCKED (code 2), jamais un succes silencieux.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
promtool="${PROMTOOL:-promtool}"
for tool in "$promtool" yq; do
  command -v "$tool" >/dev/null 2>&1 || {
    echo "KYVERNO_FAIL_OPEN_PROMTOOL=BLOCKED missing_tool=$tool" >&2
    exit 2
  }
done

fail() {
  echo "KYVERNO_FAIL_OPEN_PROMTOOL=FAIL $*" >&2
  exit 1
}

work="$(mktemp -d "${TMPDIR:-/tmp}/kyverno-promtool.XXXXXX")"
trap 'rm -rf "$work"' EXIT

yq 'select(.kind == "PrometheusRule" and .metadata.name == "kyverno-admission") | .spec | del(.groups[].rules[].annotations)' \
  "$repo_root/k8s/infrastructure/security/monitoring.yaml" >"$work/kyverno.rules.yaml"

cat >"$work/kyverno.test.yaml" <<'YAML'
rule_files:
  - kyverno.rules.yaml
evaluation_interval: 1m
tests:
  # Redemarrage d'un pod : quelques appels en echec en une minute.
  - name: coupure-breve
    interval: 1m
    input_series:
      - series: 'apiserver_admission_webhook_fail_open_count{name="vpol.validate.kyverno.svc-a"}'
        values: '0x10 4x80'
    alert_rule_test:
      - eval_time: 18m
        alertname: KyvernoWebhookFailOpen
        exp_alerts:
          - exp_labels: {name: vpol.validate.kyverno.svc-a, severity: warning, automation: investigate}
      - {eval_time: 18m, alertname: KyvernoWebhookFailOpenSustained, exp_alerts: []}
      - {eval_time: 36m, alertname: KyvernoWebhookFailOpenSustained, exp_alerts: []}
      - {eval_time: 80m, alertname: KyvernoWebhookFailOpenSustained, exp_alerts: []}
  # Cinq minutes continues : toujours pas de notification, a aucun instant.
  - name: coupure-cinq-minutes
    interval: 1m
    input_series:
      - series: 'apiserver_admission_webhook_fail_open_count{name="vpol.validate.kyverno.svc-a"}'
        values: '0x10 1+1x4 5x80'
    alert_rule_test:
      - {eval_time: 28m, alertname: KyvernoWebhookFailOpenSustained, exp_alerts: []}
      - {eval_time: 34m, alertname: KyvernoWebhookFailOpenSustained, exp_alerts: []}
      - {eval_time: 40m, alertname: KyvernoWebhookFailOpenSustained, exp_alerts: []}
  # Deux coupures breves separees de 40 min : deux incidents, pas une coupure durable.
  - name: coupures-isolees
    interval: 1m
    input_series:
      - series: 'apiserver_admission_webhook_fail_open_count{name="vpol.validate.kyverno.svc-a"}'
        values: '0x10 2x39 4x60'
    alert_rule_test:
      - {eval_time: 36m, alertname: KyvernoWebhookFailOpenSustained, exp_alerts: []}
      - {eval_time: 64m, alertname: KyvernoWebhookFailOpenSustained, exp_alerts: []}
      - {eval_time: 90m, alertname: KyvernoWebhookFailOpenSustained, exp_alerts: []}
  # Panne continue, deux webhooks : une seule alerte, puis retour au calme.
  - name: coupure-continue
    interval: 1m
    input_series:
      - series: 'apiserver_admission_webhook_fail_open_count{name="vpol.validate.kyverno.svc-a"}'
        values: '0x10 1+1x19 20x60'
      - series: 'apiserver_admission_webhook_fail_open_count{name="vpol.validate.kyverno.svc-b"}'
        values: '0x10 1+1x19 20x60'
    alert_rule_test:
      - {eval_time: 30m, alertname: KyvernoWebhookFailOpenSustained, exp_alerts: []}
      - eval_time: 38m
        alertname: KyvernoWebhookFailOpenSustained
        exp_alerts:
          - exp_labels: {severity: critical, automation: investigate}
      - {eval_time: 60m, alertname: KyvernoWebhookFailOpenSustained, exp_alerts: []}
  # Coupures breves repetees toutes les 10 min, chaque fois sur un autre webhook.
  - name: coupures-repetees
    interval: 1m
    input_series:
      - series: 'apiserver_admission_webhook_fail_open_count{name="vpol.validate.kyverno.svc-a"}'
        values: '0x10 1x19 2x60'
      - series: 'apiserver_admission_webhook_fail_open_count{name="gpol.validate.kyverno.svc-b"}'
        values: '0x20 1x19 2x50'
    alert_rule_test:
      - eval_time: 40m
        alertname: KyvernoWebhookFailOpenSustained
        exp_alerts:
          - exp_labels: {severity: critical, automation: investigate}
  # Un webhook d'un autre produit ne compte pas.
  - name: autre-webhook
    interval: 1m
    input_series:
      - series: 'apiserver_admission_webhook_fail_open_count{name="webhook.cert-manager.io"}'
        values: '0+1x90'
    alert_rule_test:
      - {eval_time: 60m, alertname: KyvernoWebhookFailOpenSustained, exp_alerts: []}
YAML

(cd "$work" && "$promtool" test rules kyverno.test.yaml) || fail "les regles ne se comportent pas comme attendu"

# Cas negatif : sans duree d'attente, une coupure breve notifierait. Le test doit le refuser.
yq -i '(.groups[].rules[] | select(.alert == "KyvernoWebhookFailOpenSustained")).for = "1m"' "$work/kyverno.rules.yaml"
if (cd "$work" && "$promtool" test rules kyverno.test.yaml) >"$work/negative.log" 2>&1; then
  fail "self-test : une regle qui notifie une coupure breve a ete acceptee"
fi

echo "KYVERNO_FAIL_OPEN_PROMTOOL=PASS"
