#!/usr/bin/env bash
# Précontrôle de sauvegarde Velero du jour pour fleet-mysql-fast (PLT-606).
# Lecture seule : aucune mutation (ni suppression de fichier, ni changement
# d'image, ni suppression de pod). Tout passe par le wrapper de lecture
# scripts/kubectl-ro.sh (scripts/lib/kube-read.sh), jamais en direct.
#
# Usage : bash scripts/fleet-mysql-backup-precheck.sh [--cluster homelab|oracle-a1] [--date AAAA-MM-JJ]
#
# Le Backup requis pour fleet-mysql-fast est celui du Schedule Velero qui couvre le
# namespace fleet (k8s/infrastructure/controllers/velero/schedules/daily-fleet.yaml),
# namespace du StatefulSet fleet-mysql-fast (PVC data-fleet-mysql-fast-0,
# k8s/optional/fleet/mysql.yaml). La journée est celle de l'horloge Velero (UTC) :
# le Schedule part à 02:35 UTC.
# Verdict : PRECHECK=PASS si le Backup du jour existe et est Completed, FAIL sinon
# (absent ou autre état), BLOCKED si la lecture du cluster est impossible.
# Codes de sortie : 0 PASS, 1 FAIL, 2 BLOCKED.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=/dev/null
source "$ROOT/scripts/lib/kube-read.sh"

VELERO_NS=velero
FLEET_NS=fleet
FLEET_PVC=data-fleet-mysql-fast-0

usage() {
  cat <<'USAGE'
Usage : bash scripts/fleet-mysql-backup-precheck.sh [--cluster homelab|oracle-a1] [--date AAAA-MM-JJ]
Précontrôle en lecture seule : le Backup Velero du jour qui couvre fleet-mysql-fast est-il
Completed ? Aucune mutation (ni fichier, ni image, ni pod).
USAGE
}

cluster=""
day=""
while [ $# -gt 0 ]; do
  case "$1" in
    --cluster)
      [ $# -ge 2 ] || { echo "option --cluster sans valeur" >&2; exit 2; }
      cluster="$2"
      shift 2
      ;;
    --date)
      [ $# -ge 2 ] || { echo "option --date sans valeur" >&2; exit 2; }
      day="$2"
      shift 2
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      echo "option inconnue : $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if [ -z "$cluster" ]; then
  cluster="${KUBECTL_RO_CLUSTER:-homelab}"
fi
case "$cluster" in
  homelab | oracle-a1) ;;
  *) echo "cluster inconnu : $cluster (homelab|oracle-a1)" >&2; exit 2 ;;
esac
export KUBECTL_RO_CLUSTER="$cluster"

[ -n "$day" ] || day="$(date -u +%Y-%m-%d)"
case "$day" in
  [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) ;;
  *) echo "date invalide : $day (AAAA-MM-JJ)" >&2; exit 2 ;;
esac

work="$(mktemp -d "${TMPDIR:-/tmp}/fleet-mysql-backup-precheck.XXXXXX")"
trap 'rm -rf "$work"' EXIT
kro_session_begin "$work"

blocked() { # $1 = raison
  printf 'FLEET_MYSQL_BACKUP_REASON=blocked_%s\nPRECHECK=BLOCKED\n' "$1"
  exit 2
}

# Schedule(s) Velero couvrant le namespace fleet (lecture seule).
if ! kro get schedules.velero.io -n "$VELERO_NS" -o json >"$work/schedules.json" 2>"$work/schedules.err"; then
  blocked "lecture_schedules"
fi

schedules="$(jq -c --arg ns "$FLEET_NS" '
  [ .items[]?
    | select((.spec.template.includedNamespaces // []) | (length == 0 or any(. == $ns or . == "*")))
    | select(((.spec.template.excludedNamespaces // []) | any(. == $ns)) | not)
    | .metadata.name ]' "$work/schedules.json")"

printf 'FLEET_MYSQL_BACKUP_DATE=%s\nFLEET_MYSQL_BACKUP_NAMESPACE=%s\nFLEET_MYSQL_PVC=%s\n' \
  "$day" "$FLEET_NS" "$FLEET_PVC"

if [ "$schedules" = "[]" ]; then
  echo "FLEET_MYSQL_BACKUP_SCHEDULE=none"
  echo "FLEET_MYSQL_BACKUP=absent"
  echo "FLEET_MYSQL_BACKUP_REASON=no_schedule"
  echo "PRECHECK=FAIL"
  exit 1
fi
echo "FLEET_MYSQL_BACKUP_SCHEDULE=$(jq -r 'join(",")' <<<"$schedules")"

# Backups produits par ces Schedules (sélecteur de label, filtrage refait en jq).
backup_files=()
for sched in $(jq -r '.[]' <<<"$schedules"); do
  file="$work/backups-$sched.json"
  if ! kro get backups.velero.io -n "$VELERO_NS" -l "velero.io/schedule-name=$sched" -o json >"$file" 2>"$work/backups-$sched.err"; then
    blocked "lecture_backups"
  fi
  backup_files+=("$file")
done
backups="$(jq -s '{items: (map(.items // []) | add // [])}' "${backup_files[@]}")"

selected="$(jq -c --argjson scheds "$schedules" --arg d "$day" '
  [ .items[]?
    | select((.metadata.labels["velero.io/schedule-name"] // "") as $s | ($scheds | index($s)) != null)
    | select(((.status.startTimestamp // "") | startswith($d))
             or ((.status.completionTimestamp // "") | startswith($d))) ] as $cand
  | {today: ($cand | sort_by(.status.completionTimestamp // .status.startTimestamp // "") | last // null),
     previous: ([.items[]?
        | select((.metadata.labels["velero.io/schedule-name"] // "") as $s | ($scheds | index($s)) != null)]
        | sort_by(.status.completionTimestamp // .status.startTimestamp // "") | last // null)}' <<<"$backups")"

name="$(jq -r '.today.metadata.name // ""' <<<"$selected")"
phase="$(jq -r '.today.status.phase // ""' <<<"$selected")"
completed_at="$(jq -r '.today.status.completionTimestamp // .today.status.startTimestamp // ""' <<<"$selected")"
last_name="$(jq -r '.previous.metadata.name // ""' <<<"$selected")"
last_phase="$(jq -r '.previous.status.phase // ""' <<<"$selected")"
last_completed_at="$(jq -r '.previous.status.completionTimestamp // .previous.status.startTimestamp // ""' <<<"$selected")"

if [ -z "$name" ]; then
  printf 'FLEET_MYSQL_BACKUP=absent\nFLEET_MYSQL_BACKUP_REASON=backup_absent\n'
  printf 'FLEET_MYSQL_LAST_BACKUP=%s\nFLEET_MYSQL_LAST_BACKUP_PHASE=%s\nFLEET_MYSQL_LAST_BACKUP_COMPLETED_AT=%s\n' \
    "$last_name" "$last_phase" "$last_completed_at"
  echo "PRECHECK=FAIL"
  exit 1
fi

# Preuve complémentaire (non décisive) : le PVC de fleet-mysql-fast est-il dans ce Backup ?
# Velero porte le nom du PVC en ANNOTATION velero.io/pvc-name et le namespace
# dans spec.pod.namespace (relevé du 2026-12-01, PLT-600) ; les labels
# historiques restent acceptés en repli.
pvc_backup="unknown"
if kro get podvolumebackups.velero.io -n "$VELERO_NS" -l "velero.io/backup-name=$name" -o json \
  >"$work/podvolumebackups.json" 2>"$work/podvolumebackups.err"; then
  pvc_backup="$(jq -r --arg pvc "$FLEET_PVC" --arg ns "$FLEET_NS" '
    [ .items[]?
      | select((.metadata.annotations["velero.io/pvc-name"]
                // .metadata.labels["velero.io/pvc-name"] // "") == $pvc)
      | select((.spec.pod.namespace
                // .metadata.labels["velero.io/pvc-namespace"] // "") == $ns) ] as $m
    | if ($m | length) == 0 then "absent"
      elif any($m[]; ((.status.phase // "") == "Completed")) then "Completed"
      else "incomplete" end' "$work/podvolumebackups.json")"
fi

printf 'FLEET_MYSQL_BACKUP=%s\nFLEET_MYSQL_BACKUP_PHASE=%s\nFLEET_MYSQL_BACKUP_COMPLETED_AT=%s\nFLEET_MYSQL_PVC_BACKUP=%s\n' \
  "$name" "$phase" "$completed_at" "$pvc_backup"

if [ "$phase" != "Completed" ]; then
  echo "FLEET_MYSQL_BACKUP_REASON=backup_not_completed"
  echo "PRECHECK=FAIL"
  exit 1
fi

echo "FLEET_MYSQL_BACKUP_REASON=ok"
echo "PRECHECK=PASS"
