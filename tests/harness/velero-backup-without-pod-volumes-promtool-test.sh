#!/usr/bin/env bash
# PLT-666 : comportement de l'alerte VeleroBackupWithoutPodVolumes (promtool).
# Un backup Completed sans aucun PodVolumeBackup doit tirer ; un backup avec
# ses PodVolumeBackup termines, un Schedule sans volume ou un backup hors de
# la fenetre ne doivent pas tirer. Un redemarrage du node-agent ne doit ni tirer
# a tort, ni cacher une vraie panne (PLT-995).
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
  # Vikunja relance le 30/12 (PLT-1110) : sans PodVolumeBackup, il sonne comme son voisin.
  - name: vikunja-actif
    interval: 5m
    input_series:
      - series: 'velero_backup_success_total{namespace="velero",schedule="velero-daily-vikunja",pod="velero-0"}'
        values: '1 2x30'
      - series: 'velero_backup_success_total{namespace="velero",schedule="velero-daily-karakeep",pod="velero-0"}'
        values: '1 2x30'
    alert_rule_test:
      - eval_time: 30m
        alertname: VeleroBackupWithoutPodVolumes
        exp_alerts:
          - exp_labels: {schedule: velero-daily-karakeep, severity: warning, automation: human}
          - exp_labels: {schedule: velero-daily-vikunja, severity: warning, automation: human}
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
  # PLT-995 : cas a la minute ; le backup reussit a 600 min. Chaque cas est evalue
  # au debut et a la fin de la fenetre d'alerte (1 h apres le backup).
  # Le node-agent redemarre avant le backup : trois anciennes series disparaissent,
  # une seule nait. Leur nombre baisse, le backup est bon : aucune alerte.
  - name: redemarrage-avant-backup
    interval: 1m
    input_series:
      - series: 'velero_backup_success_total{namespace="velero",schedule="velero-daily-romm",pod="velero-0"}'
        values: '5x599 6x200'
      - series: 'podVolume_pod_volume_operation_latency_seconds_count{namespace="velero",node="talos-1",pod="node-agent-a",backupName="velero/velero-daily-romm-20261221020000",pod_volume_backup="velero-daily-romm-20261221020000-a",operation="op-a"}'
        values: '1x560'
      - series: 'podVolume_pod_volume_operation_latency_seconds_count{namespace="velero",node="talos-1",pod="node-agent-a",backupName="velero/velero-daily-romm-20261221020000",pod_volume_backup="velero-daily-romm-20261221020000-b",operation="op-b"}'
        values: '1x560'
      - series: 'podVolume_pod_volume_operation_latency_seconds_count{namespace="velero",node="talos-1",pod="node-agent-a",backupName="velero/velero-daily-romm-20261221020000",pod_volume_backup="velero-daily-romm-20261221020000-c",operation="op-c"}'
        values: '1x560'
      - series: 'podVolume_pod_volume_operation_latency_seconds_count{namespace="velero",node="talos-1",pod="node-agent-b",backupName="velero/velero-daily-romm-20261222020000",pod_volume_backup="velero-daily-romm-20261222020000-d",operation="op-d"}'
        values: '_x595 1x200'
    alert_rule_test:
      - eval_time: 625m
        alertname: VeleroBackupWithoutPodVolumes
        exp_alerts: []
      - eval_time: 655m
        alertname: VeleroBackupWithoutPodVolumes
        exp_alerts: []
  # Le node-agent redemarre 5 min apres le backup : la serie neuve a deja disparu
  # quand l'alerte est evaluee. Aucune alerte.
  - name: redemarrage-apres-backup
    interval: 1m
    input_series:
      - series: 'velero_backup_success_total{namespace="velero",schedule="velero-daily-romm",pod="velero-0"}'
        values: '5x599 6x200'
      - series: 'podVolume_pod_volume_operation_latency_seconds_count{namespace="velero",node="talos-1",pod="node-agent-a",backupName="velero/velero-daily-romm-20261221020000",pod_volume_backup="velero-daily-romm-20261221020000-a",operation="op-a"}'
        values: '1x604'
      - series: 'podVolume_pod_volume_operation_latency_seconds_count{namespace="velero",node="talos-1",pod="node-agent-a",backupName="velero/velero-daily-romm-20261222020000",pod_volume_backup="velero-daily-romm-20261222020000-b",operation="op-b"}'
        values: '_x595 1x9'
    alert_rule_test:
      - eval_time: 625m
        alertname: VeleroBackupWithoutPodVolumes
        exp_alerts: []
      - eval_time: 655m
        alertname: VeleroBackupWithoutPodVolumes
        exp_alerts: []
  # Redemarrage et vraie panne la meme nuit (aucun PodVolumeBackup) : alerte.
  - name: redemarrage-et-panne
    interval: 1m
    input_series:
      - series: 'velero_backup_success_total{namespace="velero",schedule="velero-daily-romm",pod="velero-0"}'
        values: '5x599 6x200'
      - series: 'podVolume_pod_volume_operation_latency_seconds_count{namespace="velero",node="talos-1",pod="node-agent-a",backupName="velero/velero-daily-romm-20261221020000",pod_volume_backup="velero-daily-romm-20261221020000-a",operation="op-a"}'
        values: '1x560'
    alert_rule_test:
      - eval_time: 625m
        alertname: VeleroBackupWithoutPodVolumes
        exp_alerts:
          - exp_labels: {schedule: velero-daily-romm, severity: warning, automation: human}
      - eval_time: 655m
        alertname: VeleroBackupWithoutPodVolumes
        exp_alerts:
          - exp_labels: {schedule: velero-daily-romm, severity: warning, automation: human}
  # Trou de collecte 2 h avant l'evaluation, sans redemarrage : les anciennes series
  # reapparaissent, elles ne sont pas neuves. Vraie panne : alerte.
  - name: panne-et-trou-de-collecte
    interval: 1m
    input_series:
      - series: 'velero_backup_success_total{namespace="velero",schedule="velero-daily-romm",pod="velero-0"}'
        values: '5x599 6x200'
      - series: 'podVolume_pod_volume_operation_latency_seconds_count{namespace="velero",node="talos-1",pod="node-agent-a",backupName="velero/velero-daily-romm-20261221020000",pod_volume_backup="velero-daily-romm-20261221020000-a",operation="op-a"}'
        values: '1x470 _x90 1x240'
    alert_rule_test:
      - eval_time: 625m
        alertname: VeleroBackupWithoutPodVolumes
        exp_alerts:
          - exp_labels: {schedule: velero-daily-romm, severity: warning, automation: human}
      - eval_time: 655m
        alertname: VeleroBackupWithoutPodVolumes
        exp_alerts:
          - exp_labels: {schedule: velero-daily-romm, severity: warning, automation: human}
  # Le serveur Velero redemarre avant le backup, son compteur repart de 0.
  # romm a son PodVolumeBackup, sure n en a aucun : seul sure alerte.
  - name: compteur-serveur-remis-a-zero
    interval: 1m
    input_series:
      - series: 'velero_backup_success_total{namespace="velero",schedule="velero-daily-romm",pod="velero-0"}'
        values: '5x560 0x38 1x200'
      - series: 'velero_backup_success_total{namespace="velero",schedule="velero-daily-sure",pod="velero-0"}'
        values: '5x560 0x38 1x200'
      - series: 'podVolume_pod_volume_operation_latency_seconds_count{namespace="velero",node="talos-1",pod="node-agent-a",backupName="velero/velero-daily-romm-20261222020000",pod_volume_backup="velero-daily-romm-20261222020000-a",operation="op-a"}'
        values: '_x595 1x200'
    alert_rule_test:
      - eval_time: 625m
        alertname: VeleroBackupWithoutPodVolumes
        exp_alerts:
          - exp_labels: {schedule: velero-daily-sure, severity: warning, automation: human}
      - eval_time: 655m
        alertname: VeleroBackupWithoutPodVolumes
        exp_alerts:
          - exp_labels: {schedule: velero-daily-sure, severity: warning, automation: human}
  # Premiere sauvegarde d'un Schedule : compteur ne a 0, aucune serie anterieure.
  # romm a son PodVolumeBackup, sure n en a aucun : seul sure alerte.
  - name: nouveau-planning
    interval: 1m
    input_series:
      - series: 'velero_backup_success_total{namespace="velero",schedule="velero-daily-romm",pod="velero-0"}'
        values: '_x560 0x39 1x200'
      - series: 'velero_backup_success_total{namespace="velero",schedule="velero-daily-sure",pod="velero-0"}'
        values: '_x560 0x39 1x200'
      - series: 'podVolume_pod_volume_operation_latency_seconds_count{namespace="velero",node="talos-1",pod="node-agent-a",backupName="velero/velero-daily-romm-20261222020000",pod_volume_backup="velero-daily-romm-20261222020000-a",operation="op-a"}'
        values: '_x595 1x200'
    alert_rule_test:
      - eval_time: 625m
        alertname: VeleroBackupWithoutPodVolumes
        exp_alerts:
          - exp_labels: {schedule: velero-daily-sure, severity: warning, automation: human}
      - eval_time: 655m
        alertname: VeleroBackupWithoutPodVolumes
        exp_alerts:
          - exp_labels: {schedule: velero-daily-sure, severity: warning, automation: human}
  # Deux backups reussis en 2 h. romm : le second est sans PodVolumeBackup, le premier
  # ne doit pas le couvrir. sure : les deux en ont. Seul romm alerte.
  - name: deux-backups-proches
    interval: 1m
    input_series:
      - series: 'velero_backup_success_total{namespace="velero",schedule="velero-daily-romm",pod="velero-0"}'
        values: '5x519 6x79 7x200'
      - series: 'velero_backup_success_total{namespace="velero",schedule="velero-daily-sure",pod="velero-0"}'
        values: '5x519 6x79 7x200'
      - series: 'podVolume_pod_volume_operation_latency_seconds_count{namespace="velero",node="talos-1",pod="node-agent-a",backupName="velero/velero-daily-romm-20261222003800",pod_volume_backup="velero-daily-romm-20261222003800-a",operation="op-a"}'
        values: '_x518 1x250'
      - series: 'podVolume_pod_volume_operation_latency_seconds_count{namespace="velero",node="talos-1",pod="node-agent-a",backupName="velero/velero-daily-sure-20261222003800",pod_volume_backup="velero-daily-sure-20261222003800-a",operation="op-a"}'
        values: '_x518 1x250'
      - series: 'podVolume_pod_volume_operation_latency_seconds_count{namespace="velero",node="talos-1",pod="node-agent-a",backupName="velero/velero-daily-sure-20261222020000",pod_volume_backup="velero-daily-sure-20261222020000-b",operation="op-b"}'
        values: '_x595 1x200'
    alert_rule_test:
      - eval_time: 625m
        alertname: VeleroBackupWithoutPodVolumes
        exp_alerts:
          - exp_labels: {schedule: velero-daily-romm, severity: warning, automation: human}
      - eval_time: 655m
        alertname: VeleroBackupWithoutPodVolumes
        exp_alerts:
          - exp_labels: {schedule: velero-daily-romm, severity: warning, automation: human}
  # Deux backups proches : deux volumes copies par le premier, aucun par le
  # second. On compte des backups, pas des volumes : alerte.
  - name: deux-volumes-puis-aucun
    interval: 1m
    input_series:
      - series: 'velero_backup_success_total{namespace="velero",schedule="velero-daily-romm",pod="velero-0"}'
        values: '5x569 6x29 7x200'
      - series: 'podVolume_pod_volume_operation_latency_seconds_count{namespace="velero",node="talos-1",pod="node-agent-a",backupName="velero/velero-daily-romm-20261222013000",pod_volume_backup="velero-daily-romm-20261222013000-a",operation="op-a"}'
        values: '_x568 1x230'
      - series: 'podVolume_pod_volume_operation_latency_seconds_count{namespace="velero",node="talos-1",pod="node-agent-a",backupName="velero/velero-daily-romm-20261222013000",pod_volume_backup="velero-daily-romm-20261222013000-b",operation="op-b"}'
        values: '_x569 1x230'
    alert_rule_test:
      - eval_time: 625m
        alertname: VeleroBackupWithoutPodVolumes
        exp_alerts:
          - exp_labels: {schedule: velero-daily-romm, severity: warning, automation: human}
      - eval_time: 655m
        alertname: VeleroBackupWithoutPodVolumes
        exp_alerts:
          - exp_labels: {schedule: velero-daily-romm, severity: warning, automation: human}
  # Backup de plus de 2 h : le premier volume est ancien, le dernier est neuf. Aucune alerte.
  - name: backup-long
    interval: 1m
    input_series:
      - series: 'velero_backup_success_total{namespace="velero",schedule="velero-daily-immich",pod="velero-0"}'
        values: '5x599 6x200'
      - series: 'podVolume_pod_volume_operation_latency_seconds_count{namespace="velero",node="talos-1",pod="node-agent-a",backupName="velero/velero-daily-immich-20261221232000",pod_volume_backup="velero-daily-immich-20261221232000-a",operation="op-a"}'
        values: '_x440 1x300'
      - series: 'podVolume_pod_volume_operation_latency_seconds_count{namespace="velero",node="talos-1",pod="node-agent-a",backupName="velero/velero-daily-immich-20261221232000",pod_volume_backup="velero-daily-immich-20261221232000-b",operation="op-b"}'
        values: '_x598 1x200'
    alert_rule_test:
      - eval_time: 625m
        alertname: VeleroBackupWithoutPodVolumes
        exp_alerts: []
      - eval_time: 655m
        alertname: VeleroBackupWithoutPodVolumes
        exp_alerts: []
YAML

(cd "$work" && "$promtool" test rules velero.test.yaml) || {
  echo "VELERO_BACKUP_WITHOUT_POD_VOLUMES_PROMTOOL=FAIL" >&2
  exit 1
}

# Mutations : chaque regle degradee doit faire echouer le cas qui la vise.
rule="$work/velero.rules.yaml"
cp "$rule" "$work/good.yaml"
good="$(yq '.groups[].rules[] | select(.alert == "VeleroBackupWithoutPodVolumes") | .expr' "$rule")"
pvb='podVolume_pod_volume_operation_latency_seconds_count'
# shellcheck disable=SC2016 # $1 est le groupe capture de label_replace
by_schedule() { printf 'count by (schedule) (label_replace(%s, "schedule", "$1", "backupName", "velero/(.+)-[0-9]{14}"))' "$1"; }
left="${good%%unless on (schedule)*}"

mutate() { # <nom> <cas qui doit echouer> <expression>
  if [[ $3 == "$good" ]]; then
    echo "VELERO_BACKUP_WITHOUT_POD_VOLUMES_PROMTOOL=FAIL mutation sans effet : $1" >&2
    exit 1
  fi
  cp "$work/good.yaml" "$rule"
  MUTATED="$3" yq -i '(.groups[].rules[] | select(.alert == "VeleroBackupWithoutPodVolumes") | .expr) = strenv(MUTATED)' "$rule"
  "$promtool" check rules "$rule" >/dev/null || {
    echo "VELERO_BACKUP_WITHOUT_POD_VOLUMES_PROMTOOL=FAIL mutation invalide : $1" >&2
    exit 1
  }
  if (cd "$work" && "$promtool" test rules --run "^$2\$" velero.test.yaml) >"$work/negative.log" 2>&1; then
    echo "VELERO_BACKUP_WITHOUT_POD_VOLUMES_PROMTOOL=FAIL mutation acceptee : $1 ($2)" >&2
    exit 1
  fi
}

mutate "regle muette" backup-sans-podvolumebackup 'vector(1) == 0'
mutate "nombre de series au lieu des series" redemarrage-avant-backup \
  "$left unless on (schedule) ($(by_schedule "$pvb") - ($(by_schedule "$pvb offset 2h") or $(by_schedule "$pvb") * 0)) > 0"
instant="$left unless on (schedule) $(by_schedule "$pvb unless on (backupName, pod_volume_backup) $pvb offset 2h")"
mutate "series neuves lues a un instant" redemarrage-apres-backup "$instant"
mutate "series anciennes lues a un instant" panne-et-trou-de-collecte "$instant"
mutate "anciennes series non retirees" redemarrage-et-panne "${good/\[6h\] offset 2h/[1m] offset 30d}"
mutate "volumes comptes au lieu des backups" deux-volumes-puis-aucun "${good/(schedule, backupName)/(schedule, backupName, pod_volume_backup)}"
mutate "backups non comptes" deux-backups-proches "${good/>= on (schedule)*/> 0)}"

echo "VELERO_BACKUP_WITHOUT_POD_VOLUMES_PROMTOOL=PASS"
