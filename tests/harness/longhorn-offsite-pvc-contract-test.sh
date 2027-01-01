#!/usr/bin/env bash
set -euo pipefail

# grep : 0 = trouvé, 1 = rien, 2 et plus = erreur, qui fait échouer le contrôle.
found() {
  local rc=0
  grep "$@" >/dev/null || rc=$?
  [[ $rc -le 1 ]] || { echo "found: grep en erreur (code $rc)" >&2; exit "$rc"; }
  return "$rc"
}
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
longhorn="$repo_root/k8s/infrastructure/storage/longhorn"

values="$longhorn/values.yaml"
credentials="$longhorn/backup-credentials-r2.yaml"
job="$longhorn/recurring-job.yaml"
default_job="$longhorn/recurring-job-default-group.yaml"
immich_pvc="$repo_root/k8s/applications/media/immich/immich-redis/redis-pvc-labels.yaml"

grep -F 'version: 1.13.1' "$longhorn/kustomization.yaml" >/dev/null
grep -Fx '  backupTarget: s3://homelab-backup-longhorn@auto/' "$values" >/dev/null
grep -Fx '  backupTargetCredentialSecret: longhorn-r2-credentials' "$values" >/dev/null
grep -F 'allowRecurringJobWhileVolumeDetached: false' "$values" >/dev/null
# PLT-264: R2 class A operations and rebuildable temporary files.
grep -Fx '  pollInterval: 86400' "$values" >/dev/null
grep -Fx '        backup.velero.io/backup-volumes-excludes: tmp' "$repo_root/k8s/optional/fleet/fleet.yaml" >/dev/null
grep -F 'key: R2_LONGHORN_WRITER_ACCESS_KEY_ID' "$credentials" >/dev/null
grep -F 'key: R2_LONGHORN_WRITER_SECRET_ACCESS_KEY' "$credentials" >/dev/null
if found -E 'AWS_ACCESS_KEY_ID: [A-Za-z0-9+/=]{16,}|AWS_SECRET_ACCESS_KEY: [A-Za-z0-9+/=]{16,}' "$credentials"; then
  echo 'LONGHORN_OFFSITE_PVC_CONTRACT=FAIL: inline Longhorn backup credential found in backup-credentials-r2.yaml' >&2
  exit 1
fi
grep -F 'kind: RecurringJob' "$job" >/dev/null
grep -F 'task: backup' "$job" >/dev/null
grep -F 'retain: 7' "$job" >/dev/null
grep -F 'concurrency: 1' "$job" >/dev/null
# PLT-264: opt-in only. No RecurringJob may select the implicit `default` group.
[[ "$(yq -o=json -I=0 '.spec.groups' "$default_job")" == '["offsite"]' ]]
grep -F 'retain: 7' "$default_job" >/dev/null
for recurring in "$longhorn"/*recurring-job*.yaml; do
  if [[ "$(yq -r '(.spec.groups // []) | contains(["default"])' "$recurring")" != 'false' ]]; then
    echo "LONGHORN_OFFSITE_PVC_CONTRACT=FAIL: $recurring selects the default group" >&2
    exit 1
  fi
done
grep -F 'recurring-job.longhorn.io/source: enabled' "$immich_pvc" >/dev/null
grep -F 'recurring-job-group.longhorn.io/no-backup: enabled' "$immich_pvc" >/dev/null
grep -F 'redis-pvc-labels.yaml' "$repo_root/k8s/applications/media/immich/immich-redis/kustomization.yaml" >/dev/null
# Regressions: the StatefulSet volumeClaimTemplates are immutable after creation.
# Apply recurring backup labels only to the existing standalone PVC.
redis_dir="$repo_root/k8s/applications/media/immich/immich-redis"
if found -E 'recurring-backup-patch|volumeClaimTemplates|kind: StatefulSet' "$redis_dir/kustomization.yaml"; then
  echo 'LONGHORN_OFFSITE_PVC_CONTRACT=FAIL: immich-redis kustomization must not patch the immutable StatefulSet volumeClaimTemplates' >&2
  exit 1
fi
test ! -e "$redis_dir/recurring-backup-patch.yaml"
grep -F 'kind: PersistentVolumeClaim' "$immich_pvc" >/dev/null
grep -F 'name: redis-data-immich-redis-master-0' "$immich_pvc" >/dev/null
grep -F 'namespace: immich' "$immich_pvc" >/dev/null
grep -F 'storageClassName: longhorn-fast' "$immich_pvc" >/dev/null
grep -F 'storageClass: longhorn-fast' "$redis_dir/values.yaml" >/dev/null
grep -F 'size: 1Gi' "$redis_dir/values.yaml" >/dev/null
grep -F 'storage: 1Gi' "$immich_pvc" >/dev/null

# PLT-264 : agentgateway a une copie Velero quotidienne, sa copie Longhorn est hebdomadaire.
agentgateway_file="$repo_root/k8s/applications/platform/agentgateway/resources.yaml"
grep -F 'recurring-job.longhorn.io/source: enabled' "$agentgateway_file" >/dev/null
grep -F 'recurring-job-group.longhorn.io/offsite-weekly: enabled' "$agentgateway_file" >/dev/null
weekly_job="$longhorn/recurring-job-weekly.yaml"
[[ "$(yq -o=json -I=0 '.spec.groups' "$weekly_job")" == '["offsite-weekly"]' ]]
grep -Fx '  cron: "22 3 * * 3"' "$weekly_job" >/dev/null
grep -Fx '  retain: 4' "$weekly_job" >/dev/null

for file in \
  "$repo_root/k8s/applications/business/invoice-ninja/storage.yaml" \
  "$repo_root/k8s/applications/catalog/sure/storage.yaml"; do
  grep -F 'recurring-job.longhorn.io/source: enabled' "$file" >/dev/null
  grep -F 'recurring-job.longhorn.io/persistent-offsite-backup: enabled' "$file" >/dev/null
done

# PLT-210: the retained PVC keeps an explicit, unchanged storage tier, checked as a
# positive assertion on the PVC object itself.
agentgateway_sc="$(yq -r 'select(.kind == "PersistentVolumeClaim" and .metadata.name == "agentgateway-state") | .spec.storageClassName' \
  "$repo_root/k8s/applications/platform/agentgateway/resources.yaml")"
if [[ "$agentgateway_sc" != 'longhorn-fast' ]]; then
  echo "LONGHORN_OFFSITE_PVC_CONTRACT=FAIL: retained PVC storage tier changed (agentgateway-state=$agentgateway_sc)" >&2
  exit 1
fi

# Atlantis (PLT-46; MANDAT 16 of D-2026-11-16-05): the PVC atlantis-pilot-data is deleted for good
# and the retired recovery roots are removed from the Argo root; none may come back.
if grep -Eq 'k8s/poc/atlantis-' "$repo_root/k8s/bootstrap/argocd-root/infrastructure-applicationset.yaml" \
  || test -e "$repo_root/k8s/poc/atlantis-plan-only" || test -e "$repo_root/k8s/poc/atlantis-apps" \
  || test -e "$repo_root/k8s/infrastructure/controllers/velero/schedules/daily-atlantis.yaml"; then
  echo 'LONGHORN_OFFSITE_PVC_CONTRACT=FAIL: retired Atlantis root reintroduced' >&2
  exit 1
fi
if found -E 'atlantis-servicemonitor|atlantis-observability|atlantis-pilot' \
  "$repo_root/k8s/infrastructure/monitoring/prometheus-stack/kustomization.yaml" \
  "$repo_root/k8s/applications/media/aiostreams/networkpolicy.yaml" \
  "$repo_root/k8s/applications/media/polyfin/networkpolicy.yaml"; then
  echo 'LONGHORN_OFFSITE_PVC_CONTRACT=FAIL: obsolete Atlantis reference reintroduced' >&2
  exit 1
fi

# PLT-1099: the class of the Longhorn chart selects no job either.
[[ "$(yq -r '.persistence.recurringJobSelector.enable // false' "$values")" == 'false' ]]

# PLT-264: opt-in selection must match docs/operations/backup-coverage-classes.tsv.
python3 "$repo_root/scripts/backup-offsite-contract.py"

# PRD-231 : application d'OKE seul : pas de Longhorn, mais une classe gardée exige l'archive WAL de CNPG.
fixture="$(mktemp -d)"
trap 'rm -rf "$fixture"' EXIT
oke_case() { # <attendu> <classe> <mutation yq> [descripteur homelab]
  local want="$1" class="$2" mutation="$3" got=PASS app="$fixture/k8s/applications/tools/coffre"
  rm -rf "${fixture:?}/"*
  mkdir -p "$fixture/scripts" "$fixture/docs/operations" "$app/database"
  cp "$repo_root/scripts/backup-offsite-contract.py" "$repo_root/scripts/backup-coverage-static.py" "$fixture/scripts/"
  touch "$app/argocd-app.oracle-a1.yaml"
  [[ -z "${4:-}" ]] || touch "$app/$4"
  [[ -z "$class" ]] || printf 'coffre\tcoffre-db-1\t%s\tfixture\n' "$class" >"$fixture/docs/operations/backup-coverage-classes.tsv"
  touch "$fixture/docs/operations/backup-coverage-classes.tsv"
  # Le contrôle refuse de conclure sans planification ni tâche à lire.
  printf 'apiVersion: velero.io/v1\nkind: Schedule\nmetadata: {name: daily}\nspec: {template: {includedNamespaces: [autre]}}\n' \
    >"$fixture/k8s/schedule.yaml"
  printf 'apiVersion: longhorn.io/v1beta2\nkind: RecurringJob\nmetadata: {name: persistent-offsite-backup-default-group}\nspec: {task: backup, groups: [offsite]}\n' \
    >"$fixture/k8s/job.yaml"
  yq "$mutation" >"$app/database/cluster.yaml" <<'YAML'
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata: {name: coffre-db, namespace: coffre}
spec: {instances: 1, storage: {size: 50Gi}, plugins: [{name: barman-cloud.cloudnative-pg.io, isWALArchiver: true}]}
YAML
  python3 "$fixture/scripts/backup-offsite-contract.py" >/dev/null 2>&1 || got=FAIL
  if [[ "$got" != "$want" ]]; then
    echo "LONGHORN_OFFSITE_PVC_CONTRACT=FAIL: OKE case '$class' '$mutation' '${4:-}': $got, expected $want" >&2
    exit 1
  fi
}
oke_case PASS IRREPLACEABLE .
oke_case FAIL '' .
oke_case FAIL IRREPLACEABLE '.spec.plugins[0].isWALArchiver = false'
oke_case FAIL IRREPLACEABLE 'del(.spec.plugins)'
oke_case FAIL IRREPLACEABLE . argocd-app.yaml
oke_case FAIL IRREPLACEABLE '.spec.inheritedMetadata.labels = {"recurring-job.longhorn.io/source": "enabled", "recurring-job-group.longhorn.io/offsite": "enabled"}'

# Une meme cle cote homelab et cote OKE, ou un fichier du dossier OKE repris sur homelab : echec nomme.
refus() { # <message attendu>
  local out
  out="$(python3 "$fixture/scripts/backup-offsite-contract.py" 2>&1)" && out="PASS $out"
  if [[ "$out" == PASS* || "$out" != *"$1"* ]]; then
    echo "LONGHORN_OFFSITE_PVC_CONTRACT=FAIL: expected '$1', got: $out" >&2
    exit 1
  fi
}
homelab="$fixture/k8s/applications/tools/coffre-homelab"
for namespace in 'namespace: coffre' 'labels: {}'; do
  oke_case PASS IRREPLACEABLE .
  mkdir -p "$homelab"
  touch "$homelab/argocd-app.yaml"
  printf 'apiVersion: v1\nkind: PersistentVolumeClaim\nmetadata: {name: coffre-db-1, %s}\nspec: {accessModes: [ReadWriteOnce]}\n' \
    "$namespace" >"$homelab/pvc.yaml"
  refus 'coffre/coffre-db-1: declared on both homelab and OKE'
done
oke_case PASS IRREPLACEABLE .
mkdir -p "$homelab" "$fixture/k8s/clusters/oracle-a1/coffre"
printf 'resources:\n  - ../../../clusters/oracle-a1/coffre\n' >"$homelab/kustomization.yaml"
refus 'k8s/applications/tools/coffre-homelab/kustomization.yaml: includes ../../../clusters/oracle-a1/coffre'
oke_case PASS IRREPLACEABLE .
mkdir -p "$homelab"
touch "$homelab/argocd-app.yaml"
printf 'resources:\n  - ../coffre/database\n' >"$homelab/kustomization.yml"
refus 'k8s/applications/tools/coffre-homelab/kustomization.yml: includes ../coffre/database'

# PLT-1099 : jamais sauvegardé. Chaque voie de retour, dans Longhorn ou dans Velero, est un échec nommé.
jamais() { # <classe> <mutation du volume et du pod> <mutation du Schedule> <mutation de la StorageClass> <mutation du job>
  rm -rf "${fixture:?}/"*
  mkdir -p "$fixture/scripts" "$fixture/docs/operations" "$fixture/k8s/app"
  cp "$repo_root/scripts/backup-offsite-contract.py" "$repo_root/scripts/backup-coverage-static.py" "$fixture/scripts/"
  printf 'stirling-pdf\tstirling-config\t%s\tfixture\n' "$1" >"$fixture/docs/operations/backup-coverage-classes.tsv"
  printf 'namespace: stirling-pdf\n' >"$fixture/k8s/app/kustomization.yaml"
  yq "$2" >"$fixture/k8s/app/app.yaml" <<'YAML'
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: stirling-config, labels: {}}
spec: {accessModes: [ReadWriteOnce]}
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: stirling-pdf}
spec:
  replicas: 0
  template:
    metadata: {annotations: {backup.velero.io/backup-volumes-excludes: config}}
    spec: {volumes: [{name: config, persistentVolumeClaim: {claimName: stirling-config}}]}
YAML
  yq "$3" >"$fixture/k8s/schedule.yaml" <<'YAML'
apiVersion: velero.io/v1
kind: Schedule
metadata: {name: daily, namespace: velero}
spec: {template: {includedNamespaces: [stirling-pdf], defaultVolumesToFsBackup: true, storageLocation: r2}}
YAML
  yq "$4" >"$fixture/k8s/class.yaml" <<'YAML'
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata: {name: longhorn-bulk-scratch}
provisioner: driver.longhorn.io
parameters: {}
YAML
  yq "$5" >"$fixture/k8s/job.yaml" <<'YAML'
apiVersion: longhorn.io/v1beta2
kind: RecurringJob
metadata: {name: persistent-offsite-backup-default-group, namespace: longhorn-system}
spec: {task: backup, groups: [offsite]}
YAML
}
jamais REBUILDABLE . . . .
python3 "$fixture/scripts/backup-offsite-contract.py" >/dev/null
label='recurring-job.longhorn.io/source": "enabled", "recurring-job-group.longhorn.io/offsite": "enabled'
jamais REBUILDABLE "select(.kind == \"PersistentVolumeClaim\").metadata.labels = {\"$label\"}" . . .
refus 'stirling-pdf/stirling-config: REBUILDABLE but selected for Longhorn backup'
jamais USEFUL "select(.kind == \"PersistentVolumeClaim\").metadata.labels = {\"$label\"}" . . .
refus 'stirling-pdf/stirling-config: USEFUL, but this volume is never backed up'
jamais REBUILDABLE 'del(.spec.template.metadata.annotations)' . . .
refus 'stirling-pdf/stirling-config: rebuildable, but copied by Velero (daily)'
jamais REBUILDABLE 'del(.spec.template.metadata.annotations)' '.spec.paused = true' . .
refus 'stirling-pdf/stirling-config: rebuildable, but copied by Velero (daily)'
jamais REBUILDABLE 'del(.spec.template.spec.volumes)' . . .
refus 'stirling-pdf/stirling-config: no pod of Git mounts it'
jamais REBUILDABLE . 'del(.spec.template.includedNamespaces)' . .
refus 'Schedule/daily: includedNamespaces must name each namespace'
for namespace in optio monitoring trivy-system arc-runners arc-runners-atlas; do
  jamais REBUILDABLE . ".spec.template.includedNamespaces += [\"$namespace\"]" . .
  refus "Schedule/daily: namespace $namespace is never backed up"
done
jamais REBUILDABLE . . '.parameters.recurringJobSelector = "[{\"name\":\"offsite\",\"isGroup\":true}]"' .
refus 'StorageClass/longhorn-bulk-scratch: selects the backup job or group offsite'
jamais REBUILDABLE . . . '.spec.groups += ["default"]'
refus 'RecurringJob: a backup job selects the implicit'
# Labels : le nom de chaque tâche et chaque groupe, pas seulement les deux d'aujourd'hui.
pvc='select(.kind == "PersistentVolumeClaim").metadata.labels'
jamais REBUILDABLE "${pvc}[\"recurring-job.longhorn.io/persistent-offsite-backup-default-group\"] = \"enabled\"" . . .
refus '?/stirling-config: not kept, but labelled for a Longhorn backup'
jamais REBUILDABLE "${pvc}[\"recurring-job-group.longhorn.io/nouveau\"] = \"enabled\"" . . '.spec.groups += ["nouveau"]'
refus '?/stirling-config: not kept, but labelled for a Longhorn backup'
# Velero développe aussi ces motifs ; un Backup versionné copie autant qu'un Schedule.
for motif in 'opti?' 'opt[i]o' 'opt*'; do
  jamais REBUILDABLE . ".spec.template.includedNamespaces = [\"$motif\"]" . .
  refus 'Schedule/daily: includedNamespaces must name each namespace'
done
backup='.kind = "Backup" | .spec = .spec.template'
jamais REBUILDABLE . "$backup | .spec.includedNamespaces = [\"optio\"]" . .
refus 'Backup/daily: namespace optio is never backed up'
jamais REBUILDABLE 'del(.spec.template.metadata.annotations)' "$backup" . .
refus 'stirling-pdf/stirling-config: rebuildable, but copied by Velero (daily)'
# Rien à lire n'est pas une réussite.
jamais REBUILDABLE . . . .
rm "$fixture/k8s/schedule.yaml"
refus 'no Velero Schedule in Git: nothing was checked'
jamais REBUILDABLE . . . '.spec.task = "snapshot"'
refus 'no Longhorn backup RecurringJob in Git: nothing was checked'
# Formes non lues : un réglage de sauvegarde y est refusé.
forme() { # <fichier> <forme attendue> ; contenu sur l'entrée standard
  jamais REBUILDABLE . . . .
  mkdir -p "$(dirname "$fixture/k8s/$1")"
  cat >"$fixture/k8s/$1"
  refus "k8s/$1: "
  refus "($2)"
}
printf 'apiVersion: velero.io/v1\nkind: Schedule\nmetadata: {name: autre}\n' | forme autre.yml .yml
printf 'apiVersion: v1\nkind: List\nitems:\n  - apiVersion: velero.io/v1\n    kind: Schedule\n' | forme liste.yaml List
printf 'kind: Kustomization\npatches:\n  - patch: |-\n      - {op: add, path: /metadata/labels/recurring-job-group.longhorn.io~1offsite, value: enabled}\n' \
  | forme patch/kustomization.yaml Kustomization
printf 'apiVersion: v1\nkind: PersistentVolumeClaim\nmetadata: {name: x, labels: {recurring-job-group.longhorn.io/offsite: enabled}}\n' \
  | forme patch/pvc.yaml 'partial PersistentVolumeClaim'
printf 'persistence:\n  labels: {recurring-job-group.longhorn.io/offsite: enabled}\n' | forme valeurs/values.yaml 'no kind'
printf 'schedules:\n  tout: {schedule: "0 1 * * *"}\n' \
  | forme infrastructure/controllers/velero/values.yaml 'schedules of the Velero chart'

# PLT-1099 : Polyfin et BookOrbit ne sont copiés par rien, bases comprises. Un cas par voie.
media() { # <application> <volume> <base> <mutation du volume, du pod et de la base>
  jamais REBUILDABLE . '.spec.template.orLabelSelectors = [{"matchLabels": {"app": "autre"}}] | .spec.template.includedNamespaces += ["media"]' . .
  # Le contrôle exige les deux applications : celle qui n'est pas en cause reste saine.
  une_app polyfin polyfin-data polyfin-db .
  une_app bookorbit bookorbit-data bookorbit-postgresql "select(.kind == \"Cluster\").spec.inheritedMetadata.labels = {\"recurring-job.longhorn.io/source\": \"enabled\", \"recurring-job-group.longhorn.io/offsite\": \"enabled\"}"
  printf 'media\tbookorbit-postgresql-1\tIRREPLACEABLE\tfixture\n' >>"$fixture/docs/operations/backup-coverage-classes.tsv"
  printf 'media\t%s\tREBUILDABLE\tfixture\n' polyfin-cache polyfin-data polyfin-db-1 bookorbit-data \
    >>"$fixture/docs/operations/backup-coverage-classes.tsv"
  une_app "$@"
}
une_app() {
  mkdir -p "$fixture/k8s/$1"
  printf 'namespace: media\n' >"$fixture/k8s/$1/kustomization.yaml"
  APP="$1" VOLUME="$2" BASE="$3" yq "(.. | select(tag == \"!!str\")) |= envsubst | $4" >"$fixture/k8s/$1/app.yaml" <<'YAML'
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: "${VOLUME}", namespace: media, labels: {}}
spec: {accessModes: [ReadWriteOnce]}
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: polyfin-cache, namespace: media}
spec: {accessModes: [ReadWriteOnce]}
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: "${APP}", namespace: media}
spec:
  template:
    metadata: {labels: {app: "${APP}"}}
    spec: {volumes: [{name: data, persistentVolumeClaim: {claimName: "${VOLUME}"}}, {name: cache, persistentVolumeClaim: {claimName: polyfin-cache}}]}
---
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata: {name: "${BASE}", namespace: media}
spec: {instances: 1, storage: {size: 5Gi}, inheritedMetadata: {labels: {recurring-job-group.longhorn.io/offsite: disabled}}}
YAML
}
ajout() { cat >"$fixture/k8s/ajout.yaml"; } # objet ajouté, sur l'entrée standard
for triplet in 'polyfin polyfin-data polyfin-db'; do
  read -r app volume base <<<"$triplet"
  media "$app" "$volume" "$base" .
  python3 "$fixture/scripts/backup-offsite-contract.py" >/dev/null
  media "$app" "$volume" "$base" "select(.kind == \"PersistentVolumeClaim\").metadata.labels = {\"$label\"}"
  refus "media/$volume: REBUILDABLE but selected for Longhorn backup"
  media "$app" "$volume" "$base" "select(.kind == \"Cluster\").spec.inheritedMetadata.labels = {\"$label\"}"
  refus "media/$base-1: REBUILDABLE but selected for Longhorn backup"
  media "$app" "$volume" "$base" .
  sed -i.bak $'s/\tREBUILDABLE\t/\tUSEFUL\t/' "$fixture/docs/operations/backup-coverage-classes.tsv"
  refus "media/$volume: USEFUL, but this volume is never backed up"
  refus "media/$base-1: USEFUL, but this volume is never backed up"
  # Velero : un Schedule du namespace qui prend le pod de l'application ou celui de la base.
  media "$app" "$volume" "$base" .
  yq -i 'del(.spec.template.orLabelSelectors)' "$fixture/k8s/schedule.yaml"
  refus "media/$volume: rebuildable, but copied by Velero (daily)"
  refus "media/$base-1: rebuildable, but copied by Velero (daily)"
  media "$app" "$volume" "$base" 'select(.kind == "Deployment").spec.template.metadata.annotations["backup.velero.io/backup-volumes"] = "data"'
  yq -i "del(.spec.template.orLabelSelectors) | .spec.template.defaultVolumesToFsBackup = false" "$fixture/k8s/schedule.yaml"
  refus "media/$volume: rebuildable, but copied by Velero (daily)"
  media "$app" "$volume" "$base" 'select(.kind == "Cluster").spec.inheritedMetadata.annotations["backup.velero.io/backup-volumes"] = "pgdata"'
  refus "Cluster/$base: Velero annotation on a database that is never backed up"
  # CNPG : archive WAL, sauvegarde native, planifiée ou ponctuelle, magasin d'objets.
  media "$app" "$volume" "$base" 'select(.kind == "Cluster").spec.plugins = [{"name": "barman-cloud.cloudnative-pg.io", "isWALArchiver": true}]'
  refus "Cluster/$base: WAL archive or backup of a database that is never backed up"
  media "$app" "$volume" "$base" 'select(.kind == "Cluster").spec.backup.barmanObjectStore.destinationPath = "s3://x"'
  refus "Cluster/$base: WAL archive or backup of a database that is never backed up"
  for kind in ScheduledBackup Backup; do
    media "$app" "$volume" "$base" .
    ajout <<<"{apiVersion: postgresql.cnpg.io/v1, kind: $kind, metadata: {name: copie, namespace: media}, spec: {cluster: {name: $base}}}"
    refus "$kind/copie: copies a database that is never backed up"
  done
  media "$app" "$volume" "$base" .
  ajout <<<"{apiVersion: barmancloud.cnpg.io/v1, kind: ObjectStore, metadata: {name: copie, namespace: media}, spec: {configuration: {destinationPath: s3://x/$app}}}"
  refus 'ObjectStore/copie: backup store of an application that is never backed up'
  # Restic, dump et snapshot : une tâche qui lit le volume ou la base.
  media "$app" "$volume" "$base" .
  ajout <<<"{apiVersion: batch/v1, kind: CronJob, metadata: {name: restic, namespace: media}, spec: {jobTemplate: {spec: {template: {spec: {volumes: [{name: d, persistentVolumeClaim: {claimName: $volume}}]}}}}}}"
  refus 'CronJob/restic: reads data that is never backed up'
  media "$app" "$volume" "$base" .
  ajout <<<"{apiVersion: batch/v1, kind: CronJob, metadata: {name: dump, namespace: media}, spec: {jobTemplate: {spec: {template: {spec: {containers: [{name: d, command: [pg_dump, -h, $base-rw]}]}}}}}}"
  refus 'CronJob/dump: reads data that is never backed up'
  # Les tâches des clés des assistants (PLT-1099) : seule la lecture réseau de la base passe ; un nom admis qui copie échoue.
  media "$app" "$volume" "$base" .
  ajout <<<"{apiVersion: batch/v1, kind: CronJob, metadata: {name: polyfin-assistant, namespace: media}, spec: {jobTemplate: {spec: {template: {spec: {containers: [{name: d, env: [{name: PGHOST, value: $base-rw}]}]}}}}}}"
  [[ "$app" != polyfin ]] || python3 "$fixture/scripts/backup-offsite-contract.py" >/dev/null || { echo "tâche des clés refusée" >&2; exit 1; }
  media "$app" "$volume" "$base" .
  ajout <<<"{apiVersion: batch/v1, kind: CronJob, metadata: {name: polyfin-assistant, namespace: media}, spec: {jobTemplate: {spec: {template: {spec: {containers: [{name: d, command: [pg_dump, -h, $base-rw]}]}}}}}}"
  refus 'CronJob/polyfin-assistant: reads data that is never backed up'
  media "$app" "$volume" "$base" .
  ajout <<<"{apiVersion: batch/v1, kind: CronJob, metadata: {name: polyfin-assistant, namespace: media}, spec: {jobTemplate: {spec: {template: {spec: {containers: [{name: d, env: [{name: PGHOST, value: bookorbit-postgresql-rw}]}]}}}}}}"
  refus 'CronJob/polyfin-assistant: reads data that is never backed up'
  media "$app" "$volume" "$base" .
  ajout <<<"{apiVersion: batch/v1, kind: Job, metadata: {name: polyfin-assistant-grants, namespace: media}, spec: {template: {spec: {volumes: [{name: d, persistentVolumeClaim: {claimName: $volume}}]}}}}"
  refus 'Job/polyfin-assistant-grants: reads data that is never backed up'
  media "$app" "$volume" "$base" .
  ajout <<<"{apiVersion: snapshot.storage.k8s.io/v1, kind: VolumeSnapshot, metadata: {name: s, namespace: media}, spec: {source: {persistentVolumeClaimName: $volume}}}"
  refus 'VolumeSnapshot/s: reads data that is never backed up'
  # Patch kustomize qui remet l'archive : forme non lue, donc refusée.
  media "$app" "$volume" "$base" .
  printf 'kind: Kustomization\nnamespace: media\npatches:\n  - patch: |-\n      - {op: add, path: /spec/plugins, value: [{isWALArchiver: true}]}\n' \
    >"$fixture/k8s/$app/kustomization.yaml"
  refus 'database backup of Polyfin or BookOrbit, Kustomization'
done

# BookOrbit (D-2027-01-01-02) : la base est sauvegardée (R2 et Longhorn offsite) ; les fichiers de livres ne le sont jamais.
bo() { # <mutation ajoutée au fichier de l'application> ; état de base de jamais(), RecurringJob et classes BookOrbit
  jamais REBUILDABLE . . . .
  printf 'apiVersion: longhorn.io/v1beta2\nkind: RecurringJob\nmetadata: {name: persistent-offsite-backup-default-group}\nspec: {task: backup, groups: [offsite]}\n' \
    >"$fixture/k8s/job.yaml"
  printf 'media\tbookorbit-data\tREBUILDABLE\tfixture\nmedia\tpolyfin-cache\tREBUILDABLE\tfixture\nmedia\tbookorbit-postgresql-1\tIRREPLACEABLE\tfixture\n' \
    >>"$fixture/docs/operations/backup-coverage-classes.tsv"
  une_app bookorbit bookorbit-data bookorbit-postgresql "select(.kind == \"Cluster\").spec.inheritedMetadata.labels = {\"recurring-job.longhorn.io/source\": \"enabled\", \"recurring-job-group.longhorn.io/offsite\": \"enabled\"}${1:+ | $1}"
}
bo .
ajout <<'YAML'
apiVersion: postgresql.cnpg.io/v1
kind: ScheduledBackup
metadata: {name: bookorbit-postgresql-weekly, namespace: media}
spec: {cluster: {name: bookorbit-postgresql}, method: plugin}
---
apiVersion: barmancloud.cnpg.io/v1
kind: ObjectStore
metadata: {name: bookorbit-r2-store, namespace: media}
spec: {configuration: {destinationPath: s3://homelab-backup-cnpg/bookorbit}}
YAML
python3 "$fixture/scripts/backup-offsite-contract.py" >"$fixture/bo.out" 2>&1 || { cat "$fixture/bo.out" >&2; echo "LONGHORN_OFFSITE_PVC_CONTRACT=FAIL: sauvegarde de la base BookOrbit refusée" >&2; exit 1; }
bo 'select(.kind == "PersistentVolumeClaim" and .metadata.name == "bookorbit-data").metadata.labels = {"recurring-job-group.longhorn.io/offsite": "enabled"}'
refus "media/bookorbit-data: not kept, but labelled for a Longhorn backup"
bo .
ajout <<<"{apiVersion: barmancloud.cnpg.io/v1, kind: ObjectStore, metadata: {name: copie, namespace: media}, spec: {configuration: {destinationPath: s3://x/bookorbit-data}}}"
refus 'ObjectStore/copie: backup store of an application that is never backed up'
bo .
ajout <<<"{apiVersion: batch/v1, kind: CronJob, metadata: {name: restic, namespace: media}, spec: {jobTemplate: {spec: {template: {spec: {volumes: [{name: d, persistentVolumeClaim: {claimName: bookorbit-data}}]}}}}}}"
refus 'CronJob/restic: reads data that is never backed up'
bo .
ajout <<<"{apiVersion: snapshot.storage.k8s.io/v1, kind: VolumeSnapshot, metadata: {name: s, namespace: media}, spec: {source: {persistentVolumeClaimName: bookorbit-data}}}"
refus 'VolumeSnapshot/s: reads data that is never backed up'

# Une erreur de rendu recopiée dans la table de couverture ne porte aucun chemin local.
python3 - "$repo_root" <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location('cov', sys.argv[1] + '/scripts/backup-coverage-static.py')
cov = importlib.util.module_from_spec(spec)
spec.loader.exec_module(cov)
_, _, err = cov.run(['sh', '-c', 'echo "open $HOME/Library/x $PWD/k8s/y" >&2; exit 1'])
sys.exit(err != 'open ~/Library/x k8s/y\n')
PY

# PLT-1074 : à deux instances -1 et -2 (CNPG réutilise le premier numéro libre), à une seule -2.
python3 - "$repo_root/scripts/backup-offsite-contract.py" <<'PY'
import runpy, sys
serials = runpy.run_path(sys.argv[1])['cnpg_serials']
for n, want in ((2, [1, 2]), (1, [2])):
    got = list(serials('wellness', 'sparkyfitness-db', n))
    assert got == want, f'sparkyfitness-db, {n} instance(s): {got}, expected {want}'
PY

printf '%s\n' 'LONGHORN_OFFSITE_PVC_CONTRACT=PASS'
