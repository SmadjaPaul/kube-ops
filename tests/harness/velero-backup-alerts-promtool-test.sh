#!/usr/bin/env bash
# PLT-622 : comportement des alertes d'anciennete Velero (Velero arrete,
# Schedule retire, echec de validation seul, ordonnanceur bloque).
# Outils : yq, promtool (PROMTOOL=<chemin> pour surcharger).
# Sans promtool : BLOCKED (code 2), jamais un succes silencieux.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
promtool="${PROMTOOL:-promtool}"
for tool in "$promtool" yq; do
  command -v "$tool" >/dev/null 2>&1 || {
    echo "VELERO_BACKUP_ALERTS_PROMTOOL=BLOCKED missing_tool=$tool" >&2
    exit 2
  }
done

work="$(mktemp -d "${TMPDIR:-/tmp}/velero-promtool.XXXXXX")"
trap 'rm -rf "$work"' EXIT

yq 'select(.metadata.name == "velero-backup-alerts") | .spec | del(.groups[].rules[].annotations)' \
  "$repo_root/k8s/infrastructure/controllers/velero/prometheusrule.yaml" >"$work/velero.rules.yaml"

# Pas de 5 min : 72x1 = 6 h, 1200x1 = 100 h. time() part de 0, comme les
# horodatages de succes : l'age d'une serie vaut donc l'instant evalue.
cat >"$work/velero.test.yaml" <<'YAML'
rule_files:
  - velero.rules.yaml
evaluation_interval: 5m
tests:
  # Velero arrete a 6 h : toutes les series disparaissent, aucune fausse alerte.
  - name: velero-arrete
    interval: 5m
    input_series:
      - series: 'velero_backup_attempt_total{namespace="velero",schedule="s",pod="a"}'
        values: '0 1x72 stale'
      - series: 'velero_backup_validation_failure_total{namespace="velero",schedule="s",pod="a"}'
        values: '0x73 stale'
      - series: 'velero_backup_last_successful_timestamp{namespace="velero",schedule="s",pod="a"}'
        values: '0x73 stale'
    alert_rule_test:
      - {eval_time: 7h, alertname: VeleroScheduleNeverSucceeded, exp_alerts: []}
      - {eval_time: 60h, alertname: VeleroScheduleNeverSucceeded, exp_alerts: []}
      - {eval_time: 60h, alertname: VeleroBackupNotRunRecently, exp_alerts: []}
  # Retrait : compteurs supprimes, horodatage reexporte depuis les Backups.
  # Ordonnanceur bloque : le compteur ne bouge plus, l'alerte reste active.
  - name: retrait-et-ordonnanceur-bloque
    interval: 5m
    input_series:
      - series: 'velero_backup_attempt_total{namespace="velero",schedule="retire",pod="a"}'
        values: '0 1x72 stale'
      - series: 'velero_backup_last_successful_timestamp{namespace="velero",schedule="retire",pod="a"}'
        values: '0x1200'
      - series: 'velero_backup_attempt_total{namespace="velero",schedule="bloque",pod="a"}'
        values: '1x1200'
      - series: 'velero_backup_last_successful_timestamp{namespace="velero",schedule="bloque",pod="a"}'
        values: '0x1200'
    alert_rule_test:
      - {eval_time: 47h, alertname: VeleroBackupNotRunRecently, exp_alerts: []}
      - eval_time: 49h
        alertname: VeleroBackupNotRunRecently
        exp_alerts: &bloque
          - exp_labels: {namespace: velero, schedule: bloque, severity: critical, automation: human}
      - {eval_time: 73h, alertname: VeleroBackupNotRunRecently, exp_alerts: *bloque}
      - {eval_time: 99h, alertname: VeleroBackupNotRunRecently, exp_alerts: *bloque}
      - {eval_time: 49h, alertname: VeleroScheduleNeverSucceeded, exp_alerts: []}
  # Echecs de validation seuls (stockage indisponible) : aucun essai compte.
  # "neuf" n'a jamais reussi et garde la serie d'un ancien pod : une seule alerte.
  - name: echec-de-validation-seul
    interval: 5m
    input_series:
      - series: 'velero_backup_attempt_total{namespace="velero",schedule="ancien",pod="a"}'
        values: '0x1200'
      - series: 'velero_backup_validation_failure_total{namespace="velero",schedule="ancien",pod="a"}'
        values: '0+1x1200'
      - series: 'velero_backup_last_successful_timestamp{namespace="velero",schedule="ancien",pod="a"}'
        values: '0x1200'
      - series: 'velero_backup_attempt_total{namespace="velero",schedule="neuf",pod="old"}'
        values: '0x12 stale'
      - series: 'velero_backup_validation_failure_total{namespace="velero",schedule="neuf",pod="old"}'
        values: '0+1x12 stale'
      - series: 'velero_backup_attempt_total{namespace="velero",schedule="neuf",pod="a"}'
        values: '0x1200'
      - series: 'velero_backup_validation_failure_total{namespace="velero",schedule="neuf",pod="a"}'
        values: '0+1x1200'
    alert_rule_test:
      - eval_time: 55h
        alertname: VeleroBackupNotRunRecently
        exp_alerts:
          - exp_labels: {namespace: velero, schedule: ancien, severity: critical, automation: human}
      - eval_time: 3h
        alertname: VeleroScheduleNeverSucceeded
        exp_alerts:
          - exp_labels: {namespace: velero, schedule: neuf, severity: critical, automation: human}
YAML

(cd "$work" && "$promtool" test rules velero.test.yaml) || {
  echo "VELERO_BACKUP_ALERTS_PROMTOOL=FAIL" >&2
  exit 1
}
echo "VELERO_BACKUP_ALERTS_PROMTOOL=PASS"
