#!/usr/bin/env bash
# PLT-666 : comportement de l'alerte VeleroBackupWithoutPodVolumes (promtool).
# Un backup Completed sans aucun PodVolumeBackup doit tirer ; un backup avec
# ses PodVolumeBackup termines, un Schedule sans volume ou un backup hors de
# la fenetre ne doivent pas tirer.
#
# Forme reelle des series (Velero 1.18.2) : le compteur du serveur existe
# avant le backup (N-1 puis N) ; celui du node-agent est NE A 1 par
# l'observation elle-meme et n'augmente plus : increase() y vaut toujours 0.
# La fixture expose cette forme ('_xN 1xM'), pas un compteur preexistant a 0.
#
# Outils : yq, promtool (PROMTOOL=<chemin> pour surcharger).
# Sans promtool : BLOCKED (code 2), jamais un succes silencieux.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
promtool="${PROMTOOL:-promtool}"
for tool in "$promtool" yq; do
  command -v "$tool" >/dev/null 2>&1 || {
    echo "VELERO_BACKUP_WITHOUT_POD_VOLUMES_PROMTOOL=BLOCKED missing_tool=$tool" >&2
    exit 2
  }
done

work="$(mktemp -d "${TMPDIR:-/tmp}/velero-pvb-promtool.XXXXXX")"
trap 'rm -rf "$work"' EXIT

yq 'select(.metadata.name == "velero-backup-volume-alerts") | .spec | del(.groups[].rules[].annotations)' \
  "$repo_root/k8s/infrastructure/controllers/velero/prometheusrule.yaml" >"$work/velero.rules.yaml"

# Le compteur du serveur monte a 5 min, celui du node-agent aussi : l'alerte a
# `for: 15m`, elle tire a partir de 20 min apres le backup.
cat >"$work/velero.test.yaml" <<'YAML'
rule_files:
  - velero.rules.yaml
evaluation_interval: 5m
tests:
  # Backup reussi sans aucun PodVolumeBackup : l'alerte tire.
  - name: backup-sans-podvolumebackup
    interval: 5m
    input_series:
      - series: 'velero_backup_success_total{namespace="velero",schedule="velero-daily-home-assistant",pod="velero-0"}'
        values: '1 2x30'
    alert_rule_test:
      - eval_time: 10m
        alertname: VeleroBackupWithoutPodVolumes
        exp_alerts: []
      - eval_time: 30m
        alertname: VeleroBackupWithoutPodVolumes
        exp_alerts:
          - exp_labels: {schedule: velero-daily-home-assistant, severity: warning, automation: human}
  # Meme backup, avec un PodVolumeBackup termine (serie nee a 1 par
  # l'observation, forme reelle du node-agent) : aucune alerte.
  - name: backup-avec-podvolumebackup
    interval: 5m
    input_series:
      - series: 'velero_backup_success_total{namespace="velero",schedule="velero-daily-home-assistant",pod="velero-0"}'
        values: '1x26 2x20'
      - series: 'podVolume_pod_volume_operation_latency_seconds_count{namespace="velero",node="talos-1",pod="node-agent-abc",backupName="velero/velero-daily-home-assistant-20251201020000",pod_volume_backup="pvb-1",operation="op-1"}'
        values: '_x26 1x14'
    alert_rule_test:
      - eval_time: 3h
        alertname: VeleroBackupWithoutPodVolumes
        exp_alerts: []
  # PodVolumeBackup termine avant la fenetre : le backup suivant, lui sans
  # PodVolumeBackup, doit quand meme tirer.
  - name: pvb-avant-fenetre
    interval: 5m
    input_series:
      - series: 'velero_backup_success_total{namespace="velero",schedule="velero-daily-romm",pod="velero-0"}'
        values: '1x26 2x20'
      - series: 'podVolume_pod_volume_operation_latency_seconds_count{namespace="velero",node="talos-1",pod="node-agent-abc",backupName="velero/velero-daily-romm-20251201000000",pod_volume_backup="pvb-2",operation="op-2"}'
        values: '1x40'
    alert_rule_test:
      - eval_time: 3h
        alertname: VeleroBackupWithoutPodVolumes
        exp_alerts:
          - exp_labels: {schedule: velero-daily-romm, severity: warning, automation: human}
  # Schedule sans volume : exclu, meme sans PodVolumeBackup.
  - name: schedule-sans-volume
    interval: 5m
    input_series:
      - series: 'velero_backup_success_total{namespace="velero",schedule="velero-daily-databases",pod="velero-0"}'
        values: '0 1x30'
      - series: 'velero_backup_success_total{namespace="velero",schedule="velero-daily-auth",pod="velero-0"}'
        values: '0 1x30'
    alert_rule_test:
      - eval_time: 30m
        alertname: VeleroBackupWithoutPodVolumes
        exp_alerts: []
  # Backup reussi hors de la fenetre d'une heure : aucune alerte.
  - name: backup-hors-fenetre
    interval: 5m
    input_series:
      - series: 'velero_backup_success_total{namespace="velero",schedule="velero-daily-romm",pod="velero-0"}'
        values: '0 1x30'
    alert_rule_test:
      - eval_time: 3h
        alertname: VeleroBackupWithoutPodVolumes
        exp_alerts: []
YAML

(cd "$work" && "$promtool" test rules velero.test.yaml) || {
  echo "VELERO_BACKUP_WITHOUT_POD_VOLUMES_PROMTOOL=FAIL" >&2
  exit 1
}

# Cas negatif : une regle qui ne tire plus doit faire echouer le meme test.
yq -i '.groups[].rules[] | select(.alert == "VeleroBackupWithoutPodVolumes") | .expr = "vector(1) == 0"' \
  "$work/velero.rules.yaml"
if (cd "$work" && "$promtool" test rules velero.test.yaml) >"$work/negative.log" 2>&1; then
  echo "VELERO_BACKUP_WITHOUT_POD_VOLUMES_PROMTOOL=FAIL self-test : une regle muette a ete acceptee" >&2
  exit 1
fi

echo "VELERO_BACKUP_WITHOUT_POD_VOLUMES_PROMTOOL=PASS"
