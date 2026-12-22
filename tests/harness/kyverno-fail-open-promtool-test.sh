#!/usr/bin/env bash
# PLT-1030 : une coupure breve des webhooks Kyverno reste un warning ; une coupure qui dure
# ou se repete donne une alerte critical ; trois episodes brefs en 2 h aussi, deux jamais.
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
  # Quatre coupures breves espacees de 17 a 24 min : critical des la fin de la troisieme, une seule
  # alerte, puis retour au calme quand il reste moins de trois episodes dans les 2 h.
  - name: quatre-episodes-espaces
    interval: 1m
    input_series:
      - series: 'apiserver_admission_webhook_fail_open_count{name="vpol.validate.kyverno.svc-a"}'
        values: '0x9 1x23 2x16 3x20 4x160'
    alert_rule_test:
      - {eval_time: 48m, alertname: KyvernoWebhookFailOpenRepeated, exp_alerts: []}
      - eval_time: 60m
        alertname: KyvernoWebhookFailOpenRepeated
        exp_alerts:
          - exp_labels: {severity: critical, automation: investigate}
      - {eval_time: 60m, alertname: KyvernoWebhookFailOpenSustained, exp_alerts: []}
      - eval_time: 120m
        alertname: KyvernoWebhookFailOpenRepeated
        exp_alerts:
          - exp_labels: {severity: critical, automation: investigate}
      - {eval_time: 190m, alertname: KyvernoWebhookFailOpenRepeated, exp_alerts: []}
  # Deux episodes en 2 h, meme avec plusieurs echecs rapproches dans chacun : silence.
  - name: deux-episodes
    interval: 1m
    input_series:
      - series: 'apiserver_admission_webhook_fail_open_count{name="vpol.validate.kyverno.svc-a"}'
        values: '0x9 1 1 2 2 3x20 4 4 5x100'
    alert_rule_test:
      - {eval_time: 25m, alertname: KyvernoWebhookFailOpenRepeated, exp_alerts: []}
      - {eval_time: 45m, alertname: KyvernoWebhookFailOpenRepeated, exp_alerts: []}
      - {eval_time: 90m, alertname: KyvernoWebhookFailOpenRepeated, exp_alerts: []}
  # La serie n'existe pas avant le premier echec : elle apparait deja a 1. Le premier episode compte.
  - name: serie-absente-avant-le-premier-echec
    interval: 1m
    input_series:
      - series: 'apiserver_admission_webhook_fail_open_count{name="vpol.validate.kyverno.svc-a"}'
        values: '_x10 1x19 2x19 3x80'
    alert_rule_test:
      - eval_time: 17m
        alertname: KyvernoWebhookFailOpen
        exp_alerts:
          - exp_labels: {name: vpol.validate.kyverno.svc-a, severity: warning, automation: investigate}
      - {eval_time: 40m, alertname: KyvernoWebhookFailOpenRepeated, exp_alerts: []}
      - eval_time: 60m
        alertname: KyvernoWebhookFailOpenRepeated
        exp_alerts:
          - exp_labels: {severity: critical, automation: investigate}
  # Meme depart, deux episodes seulement : silence.
  - name: serie-absente-deux-episodes
    interval: 1m
    input_series:
      - series: 'apiserver_admission_webhook_fail_open_count{name="vpol.validate.kyverno.svc-a"}'
        values: '_x10 1x19 2x100'
    alert_rule_test:
      - {eval_time: 45m, alertname: KyvernoWebhookFailOpenRepeated, exp_alerts: []}
      - {eval_time: 90m, alertname: KyvernoWebhookFailOpenRepeated, exp_alerts: []}
  # L'API redemarre entre les coupures : le compteur disparait, puis revient a 1.
  - name: api-redemarree-entre-les-coupures
    interval: 1m
    input_series:
      - series: 'apiserver_admission_webhook_fail_open_count{name="vpol.validate.kyverno.svc-a"}'
        values: '_x10 1x12 _x8 1x12 _x8 1x60'
    alert_rule_test:
      - {eval_time: 40m, alertname: KyvernoWebhookFailOpenRepeated, exp_alerts: []}
      - eval_time: 70m
        alertname: KyvernoWebhookFailOpenRepeated
        exp_alerts:
          - exp_labels: {severity: critical, automation: investigate}
  # Trois webhooks differents, chacun en echec pour la premiere fois.
  - name: trois-webhooks-neufs
    interval: 1m
    input_series:
      - series: 'apiserver_admission_webhook_fail_open_count{name="vpol.validate.kyverno.svc-a"}'
        values: '_x10 1x100'
      - series: 'apiserver_admission_webhook_fail_open_count{name="gpol.validate.kyverno.svc-b"}'
        values: '_x30 1x80'
      - series: 'apiserver_admission_webhook_fail_open_count{name="mpol.mutate.kyverno.svc-c"}'
        values: '_x50 1x60'
    alert_rule_test:
      - {eval_time: 48m, alertname: KyvernoWebhookFailOpenRepeated, exp_alerts: []}
      - eval_time: 65m
        alertname: KyvernoWebhookFailOpenRepeated
        exp_alerts:
          - exp_labels: {severity: critical, automation: investigate}
  # Trois episodes sur plus de 2 h : jamais trois dans la fenetre, silence.
  - name: trois-episodes-etales
    interval: 1m
    input_series:
      - series: 'apiserver_admission_webhook_fail_open_count{name="vpol.validate.kyverno.svc-a"}'
        values: '0x9 1x69 2x69 3x60'
    alert_rule_test:
      - {eval_time: 100m, alertname: KyvernoWebhookFailOpenRepeated, exp_alerts: []}
      - {eval_time: 158m, alertname: KyvernoWebhookFailOpenRepeated, exp_alerts: []}
  # Compteur deja a 4, puis remise a zero ou absence sans nouvel echec : jamais de critical.
  # (Les premieres minutes sont celles de l'apparition de la serie.)
  - name: remise-a-zero-stable
    interval: 1m
    input_series:
      - series: 'apiserver_admission_webhook_fail_open_count{name="vpol.validate.kyverno.svc-a"}'
        values: '4x20 0x130'
    alert_rule_test:
      - {eval_time: 26m, alertname: KyvernoWebhookFailOpenSustained, exp_alerts: []}
      - {eval_time: 26m, alertname: KyvernoWebhookFailOpenRepeated, exp_alerts: []}
      - {eval_time: 35m, alertname: KyvernoWebhookFailOpenSustained, exp_alerts: []}
      - {eval_time: 35m, alertname: KyvernoWebhookFailOpenRepeated, exp_alerts: []}
      - {eval_time: 50m, alertname: KyvernoWebhookFailOpenSustained, exp_alerts: []}
      - {eval_time: 50m, alertname: KyvernoWebhookFailOpenRepeated, exp_alerts: []}
      - {eval_time: 65m, alertname: KyvernoWebhookFailOpenSustained, exp_alerts: []}
      - {eval_time: 65m, alertname: KyvernoWebhookFailOpenRepeated, exp_alerts: []}
      - {eval_time: 80m, alertname: KyvernoWebhookFailOpenSustained, exp_alerts: []}
      - {eval_time: 80m, alertname: KyvernoWebhookFailOpenRepeated, exp_alerts: []}
      - {eval_time: 95m, alertname: KyvernoWebhookFailOpenSustained, exp_alerts: []}
      - {eval_time: 95m, alertname: KyvernoWebhookFailOpenRepeated, exp_alerts: []}
      - {eval_time: 110m, alertname: KyvernoWebhookFailOpenSustained, exp_alerts: []}
      - {eval_time: 110m, alertname: KyvernoWebhookFailOpenRepeated, exp_alerts: []}
      - {eval_time: 125m, alertname: KyvernoWebhookFailOpenSustained, exp_alerts: []}
      - {eval_time: 125m, alertname: KyvernoWebhookFailOpenRepeated, exp_alerts: []}
      - {eval_time: 140m, alertname: KyvernoWebhookFailOpenSustained, exp_alerts: []}
      - {eval_time: 140m, alertname: KyvernoWebhookFailOpenRepeated, exp_alerts: []}
  - name: absences-de-3-min-puis-zero
    interval: 1m
    input_series:
      - series: 'apiserver_admission_webhook_fail_open_count{name="vpol.validate.kyverno.svc-a"}'
        values: '4x20 _x3 0x20 _x3 0x20 _x3 0x20 _x3 0x60'
    alert_rule_test:
      - {eval_time: 26m, alertname: KyvernoWebhookFailOpenSustained, exp_alerts: []}
      - {eval_time: 26m, alertname: KyvernoWebhookFailOpenRepeated, exp_alerts: []}
      - {eval_time: 35m, alertname: KyvernoWebhookFailOpenSustained, exp_alerts: []}
      - {eval_time: 35m, alertname: KyvernoWebhookFailOpenRepeated, exp_alerts: []}
      - {eval_time: 50m, alertname: KyvernoWebhookFailOpenSustained, exp_alerts: []}
      - {eval_time: 50m, alertname: KyvernoWebhookFailOpenRepeated, exp_alerts: []}
      - {eval_time: 65m, alertname: KyvernoWebhookFailOpenSustained, exp_alerts: []}
      - {eval_time: 65m, alertname: KyvernoWebhookFailOpenRepeated, exp_alerts: []}
      - {eval_time: 80m, alertname: KyvernoWebhookFailOpenSustained, exp_alerts: []}
      - {eval_time: 80m, alertname: KyvernoWebhookFailOpenRepeated, exp_alerts: []}
      - {eval_time: 95m, alertname: KyvernoWebhookFailOpenSustained, exp_alerts: []}
      - {eval_time: 95m, alertname: KyvernoWebhookFailOpenRepeated, exp_alerts: []}
      - {eval_time: 110m, alertname: KyvernoWebhookFailOpenSustained, exp_alerts: []}
      - {eval_time: 110m, alertname: KyvernoWebhookFailOpenRepeated, exp_alerts: []}
      - {eval_time: 125m, alertname: KyvernoWebhookFailOpenSustained, exp_alerts: []}
      - {eval_time: 125m, alertname: KyvernoWebhookFailOpenRepeated, exp_alerts: []}
      - {eval_time: 140m, alertname: KyvernoWebhookFailOpenSustained, exp_alerts: []}
      - {eval_time: 140m, alertname: KyvernoWebhookFailOpenRepeated, exp_alerts: []}
  - name: absences-de-8-min-puis-zero
    interval: 1m
    input_series:
      - series: 'apiserver_admission_webhook_fail_open_count{name="vpol.validate.kyverno.svc-a"}'
        values: '4x20 _x8 0x20 _x8 0x20 _x8 0x20 _x8 0x60'
    alert_rule_test:
      - {eval_time: 26m, alertname: KyvernoWebhookFailOpenSustained, exp_alerts: []}
      - {eval_time: 26m, alertname: KyvernoWebhookFailOpenRepeated, exp_alerts: []}
      - {eval_time: 35m, alertname: KyvernoWebhookFailOpenSustained, exp_alerts: []}
      - {eval_time: 35m, alertname: KyvernoWebhookFailOpenRepeated, exp_alerts: []}
      - {eval_time: 50m, alertname: KyvernoWebhookFailOpenSustained, exp_alerts: []}
      - {eval_time: 50m, alertname: KyvernoWebhookFailOpenRepeated, exp_alerts: []}
      - {eval_time: 65m, alertname: KyvernoWebhookFailOpenSustained, exp_alerts: []}
      - {eval_time: 65m, alertname: KyvernoWebhookFailOpenRepeated, exp_alerts: []}
      - {eval_time: 80m, alertname: KyvernoWebhookFailOpenSustained, exp_alerts: []}
      - {eval_time: 80m, alertname: KyvernoWebhookFailOpenRepeated, exp_alerts: []}
      - {eval_time: 95m, alertname: KyvernoWebhookFailOpenSustained, exp_alerts: []}
      - {eval_time: 95m, alertname: KyvernoWebhookFailOpenRepeated, exp_alerts: []}
      - {eval_time: 110m, alertname: KyvernoWebhookFailOpenSustained, exp_alerts: []}
      - {eval_time: 110m, alertname: KyvernoWebhookFailOpenRepeated, exp_alerts: []}
      - {eval_time: 125m, alertname: KyvernoWebhookFailOpenSustained, exp_alerts: []}
      - {eval_time: 125m, alertname: KyvernoWebhookFailOpenRepeated, exp_alerts: []}
      - {eval_time: 140m, alertname: KyvernoWebhookFailOpenSustained, exp_alerts: []}
      - {eval_time: 140m, alertname: KyvernoWebhookFailOpenRepeated, exp_alerts: []}
  - name: absence-definitive
    interval: 1m
    input_series:
      - series: 'apiserver_admission_webhook_fail_open_count{name="vpol.validate.kyverno.svc-a"}'
        values: '4x20 _x130'
    alert_rule_test:
      - {eval_time: 26m, alertname: KyvernoWebhookFailOpenSustained, exp_alerts: []}
      - {eval_time: 26m, alertname: KyvernoWebhookFailOpenRepeated, exp_alerts: []}
      - {eval_time: 35m, alertname: KyvernoWebhookFailOpenSustained, exp_alerts: []}
      - {eval_time: 35m, alertname: KyvernoWebhookFailOpenRepeated, exp_alerts: []}
      - {eval_time: 50m, alertname: KyvernoWebhookFailOpenSustained, exp_alerts: []}
      - {eval_time: 50m, alertname: KyvernoWebhookFailOpenRepeated, exp_alerts: []}
      - {eval_time: 65m, alertname: KyvernoWebhookFailOpenSustained, exp_alerts: []}
      - {eval_time: 65m, alertname: KyvernoWebhookFailOpenRepeated, exp_alerts: []}
      - {eval_time: 80m, alertname: KyvernoWebhookFailOpenSustained, exp_alerts: []}
      - {eval_time: 80m, alertname: KyvernoWebhookFailOpenRepeated, exp_alerts: []}
      - {eval_time: 95m, alertname: KyvernoWebhookFailOpenSustained, exp_alerts: []}
      - {eval_time: 95m, alertname: KyvernoWebhookFailOpenRepeated, exp_alerts: []}
      - {eval_time: 110m, alertname: KyvernoWebhookFailOpenSustained, exp_alerts: []}
      - {eval_time: 110m, alertname: KyvernoWebhookFailOpenRepeated, exp_alerts: []}
      - {eval_time: 125m, alertname: KyvernoWebhookFailOpenSustained, exp_alerts: []}
      - {eval_time: 125m, alertname: KyvernoWebhookFailOpenRepeated, exp_alerts: []}
      - {eval_time: 140m, alertname: KyvernoWebhookFailOpenSustained, exp_alerts: []}
      - {eval_time: 140m, alertname: KyvernoWebhookFailOpenRepeated, exp_alerts: []}
  # Un webhook d'un autre produit ne compte pas.
  - name: autre-webhook
    interval: 1m
    input_series:
      - series: 'apiserver_admission_webhook_fail_open_count{name="webhook.cert-manager.io"}'
        values: '0+1x90'
    alert_rule_test:
      - {eval_time: 60m, alertname: KyvernoWebhookFailOpenSustained, exp_alerts: []}
      - {eval_time: 60m, alertname: KyvernoWebhookFailOpenRepeated, exp_alerts: []}
YAML

(cd "$work" && "$promtool" test rules kyverno.test.yaml) || fail "les regles ne se comportent pas comme attendu"

# Cas negatifs : sans duree d'attente une coupure breve notifierait, et a partir de deux episodes le
# seuil serait trop bas. Le test doit refuser les deux.
refuse() {
  yq "$1" "$work/kyverno.rules.yaml" >"$work/bad.rules.yaml"
  sed 's/kyverno.rules.yaml/bad.rules.yaml/' "$work/kyverno.test.yaml" >"$work/bad.test.yaml"
  if (cd "$work" && "$promtool" test rules bad.test.yaml) >"$work/negative.log" 2>&1; then
    fail "self-test : $2"
  fi
  grep -q "$3" "$work/negative.log" || fail "self-test : refus pour une autre raison ($2)"
}
refuse '(.groups[].rules[] | select(.alert == "KyvernoWebhookFailOpenSustained")).for = "1m"' \
  "une regle qui notifie une coupure breve a ete acceptee" KyvernoWebhookFailOpenSustained
refuse '(.groups[].rules[] | select(.alert == "KyvernoWebhookFailOpenRepeated")).expr |= sub(">= 3", ">= 2")' \
  "une regle qui notifie deux episodes a ete acceptee" KyvernoWebhookFailOpenRepeated
# Sans la partie « serie neuve », le premier episode serait perdu dans les deux alertes.
refuse '(.groups[].rules[] | select(.alert == "KyvernoWebhookFailOpenRepeated")).expr |= sub("offset 5m", "offset 0m")' \
  "une regle qui ignore les series neuves a ete acceptee" KyvernoWebhookFailOpenRepeated
refuse '(.groups[].rules[] | select(.alert == "KyvernoWebhookFailOpen")).expr |= sub("offset 15m", "offset 0m")' \
  "un warning qui ignore les series neuves a ete accepte" 'KyvernoWebhookFailOpen,'

echo "KYVERNO_FAIL_OPEN_PROMTOOL=PASS"
