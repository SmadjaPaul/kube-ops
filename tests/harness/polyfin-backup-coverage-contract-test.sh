#!/usr/bin/env bash
# PLT-602: ruling on the backup coverage of media/polyfin-data.
#
# The PVC holds USEFUL data (Polyfin server configuration; users and watch
# state live in the CNPG cluster polyfin-db). The contract of the repository
# (".agents/skills/backup-restore": Longhorn is not backup) requires one
# application-level offsite copy: a daily Velero/Kopia FS backup to the R2
# BackupStorageLocation. The Longhorn offsite recurring job stays as the
# safety net of the whole volume, it is not credited as the contract copy.
#
# The file-system backup is driven by the Schedule
# (defaultVolumesToFsBackup: true), not by a Pod opt-in annotation, and the
# Schedule must cover the pod of the application (label + namespace) that
# mounts the PVC. PLT-264: the only Velero annotation excludes the volume
# `cache` (PVC polyfin-cache, mounted on /data/cache).
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
sched_dir="$ROOT/k8s/infrastructure/controllers/velero/schedules"
schedule="$sched_dir/daily-polyfin.yaml"
deployment="$ROOT/k8s/applications/media/polyfin/deployment.yaml"
pvc="$ROOT/k8s/applications/media/polyfin/pvc.yaml"
classes="$ROOT/docs/operations/backup-coverage-classes.tsv"
coverage="$ROOT/docs/operations/backup-coverage-static.md"

fail() {
  echo "POLYFIN_BACKUP_COVERAGE=FAIL $1" >&2
  exit 1
}

check() { # check <what> <got> <want>
  if [[ "$2" != "$3" ]]; then
    fail "$1: got=$2 want=$3"
  fi
}

# 1. The daily Velero Schedule exists and is wired into the schedules root.
if [[ ! -f "$schedule" ]]; then
  fail "k8s/infrastructure/controllers/velero/schedules/daily-polyfin.yaml is missing"
fi
if ! grep -Fxq '  - daily-polyfin.yaml' "$sched_dir/kustomization.yaml"; then
  fail "daily-polyfin.yaml is not listed in schedules/kustomization.yaml"
fi
check "apiVersion" "$(yq -r '.apiVersion' "$schedule")" "velero.io/v1"
check "kind" "$(yq -r '.kind' "$schedule")" "Schedule"
check "name" "$(yq -r '.metadata.name' "$schedule")" "velero-daily-polyfin"
check "namespace" "$(yq -r '.metadata.namespace' "$schedule")" "velero"
check "backup-tier label" "$(yq -r '.metadata.labels["backup-tier"]' "$schedule")" "daily"
check "backup-app label" "$(yq -r '.metadata.labels["backup-app"]' "$schedule")" "polyfin"

# 2. Selection: the media namespace, the Polyfin pods only.
check "includedNamespaces" "$(yq -r '.spec.template.includedNamespaces | join(",")' "$schedule")" "media"
check "pod selector" \
  "$(yq -r '.spec.template.orLabelSelectors[0].matchLabels["app.kubernetes.io/name"]' "$schedule")" "polyfin"
check "excludedResources" \
  "$(yq -r '.spec.template.excludedResources | sort | join(",")' "$schedule")" \
  "events,storageclasses.storage.k8s.io"

# 3. Offsite contract: Kopia FS backup to R2, no CSI snapshot, 14-day TTL.
# repo-contract-velero-fs-backup: defaultVolumesToFsBackup: true satisfies the
# policy, no kube-ops.io/fs-backup-opt-out annotation is needed.
check "defaultVolumesToFsBackup" "$(yq -r '.spec.template.defaultVolumesToFsBackup' "$schedule")" "true"
check "snapshotVolumes" "$(yq -r '.spec.template.snapshotVolumes' "$schedule")" "false"
check "storageLocation" "$(yq -r '.spec.template.storageLocation' "$schedule")" "r2"
check "ttl" "$(yq -r '.spec.template.ttl' "$schedule")" "336h"
optout="$(yq -r '.metadata.annotations["kube-ops.io/fs-backup-opt-out"] // ""' "$schedule")"
if [[ -n "$optout" ]]; then
  fail "the Schedule fs-backs the volumes by default: the fs-backup-opt-out annotation must be absent ($optout)"
fi

# 4. The Pod mounts the covered PVC and carries no Velero opt-in annotation:
# the file-system backup is driven by the Schedule. The scratch emptyDir travels with the backup and stays
# bounded; the ConfigMap volume is never copied by Velero.
pod_optin="$(yq -r '.spec.template.metadata.annotations["backup.velero.io/backup-volumes"] // ""' "$deployment")"
if [[ -n "$pod_optin" ]]; then
  fail "the Pod must not carry backup.velero.io/backup-volumes: the FS backup is driven by the Schedule ($pod_optin)"
fi
check "pod label" "$(yq -r '.spec.template.metadata.labels["app.kubernetes.io/name"]' "$deployment")" "polyfin"
check "PVC volumes in the pod" \
  "$(yq -r '[.spec.template.spec.volumes[] | select(.persistentVolumeClaim) | .name + "=" + .persistentVolumeClaim.claimName] | join(",")' "$deployment")" \
  "data=polyfin-data,cache=polyfin-cache"
# PLT-264: the rebuildable cache is never backed up (Velero nor Longhorn).
check "cache mount path" \
  "$(yq -r '[.spec.template.spec.containers[].volumeMounts[] | select(.name == "cache") | .mountPath] | join(",")' "$deployment")" \
  "/data/cache"
check "Velero excluded volumes" \
  "$(yq -r '.spec.template.metadata.annotations["backup.velero.io/backup-volumes-excludes"]' "$deployment")" "cache"
# Without the source label Longhorn ignores the PVC group labels and the
# volume falls back into the `default` backup group.
check "cache longhorn source label" \
  "$(yq -r 'select(.metadata.name == "polyfin-cache") | .metadata.labels["recurring-job.longhorn.io/source"]' "$pvc")" "enabled"
check "cache Longhorn group" \
  "$(yq -r 'select(.metadata.name == "polyfin-cache") | .metadata.labels["recurring-job-group.longhorn.io/no-backup"]' "$pvc")" "enabled"
check "scratch emptyDir volumes" \
  "$(yq -r '[.spec.template.spec.volumes[] | select(.emptyDir)] | length' "$deployment")" "1"
check "scratch emptyDir size limit" \
  "$(yq -r '.spec.template.spec.volumes[] | select(.emptyDir) | .emptyDir.sizeLimit' "$deployment")" "1Gi"
check "configMap volumes" \
  "$(yq -r '[.spec.template.spec.volumes[] | select(.configMap)] | length' "$deployment")" "1"

# 5. The Longhorn offsite recurring job stays the safety net of the volume.
check "longhorn source label" \
  "$(yq -r 'select(.metadata.name == "polyfin-data") | .metadata.labels["recurring-job.longhorn.io/source"]' "$pvc")" "enabled"
check "longhorn job label" \
  "$(yq -r 'select(.metadata.name == "polyfin-data") | .metadata.labels["recurring-job.longhorn.io/persistent-offsite-backup"]' "$pvc")" "enabled"

# 6. The class and the coverage table agree with the ruling.
# grep -P (PCRE) does not exist on macOS: the tab is written as is by printf and
# the pattern stays an ERE (POSIX), so the test runs on Linux and macOS.
tab=$(printf '\t')
class_line="$(grep -E "^media${tab}polyfin-data${tab}" "$classes" || true)"
if [[ -z "$class_line" ]]; then
  fail "media/polyfin-data is missing from docs/operations/backup-coverage-classes.tsv"
fi
check "data class" "$(cut -f3 <<<"$class_line")" "USEFUL"
if ! grep -F '| media | polyfin-data |' "$coverage" | grep -Fq 'velero-daily-polyfin'; then
  fail "the coverage table does not credit velero-daily-polyfin for media/polyfin-data"
fi

# 7. A render error is copied into the table: it must carry no local path.
python3 - "$ROOT" <<'PY' || fail "a render error keeps a local path in the coverage table"
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location('cov', sys.argv[1] + '/scripts/backup-coverage-static.py')
cov = importlib.util.module_from_spec(spec)
spec.loader.exec_module(cov)
_, _, err = cov.run(['sh', '-c', 'echo "open $HOME/Library/x $PWD/k8s/y" >&2; exit 1'])
sys.exit(err != 'open ~/Library/x k8s/y\n')
PY

echo 'POLYFIN_BACKUP_COVERAGE=PASS'
