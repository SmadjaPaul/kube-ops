#!/usr/bin/env bash
set -euo pipefail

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
if rg -n 'AWS_ACCESS_KEY_ID: [A-Za-z0-9+/=]{16,}|AWS_SECRET_ACCESS_KEY: [A-Za-z0-9+/=]{16,}' "$credentials" >/dev/null; then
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
if rg -n 'recurring-backup-patch|volumeClaimTemplates|kind: StatefulSet' "$redis_dir/kustomization.yaml" >/dev/null; then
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

for file in \
  "$repo_root/k8s/applications/platform/agentgateway/resources.yaml" \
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
if rg -n 'atlantis-servicemonitor|atlantis-observability|atlantis-pilot' \
  "$repo_root/k8s/infrastructure/monitoring/prometheus-stack/kustomization.yaml" \
  "$repo_root/k8s/applications/media/aiostreams/networkpolicy.yaml" \
  "$repo_root/k8s/applications/media/polyfin/networkpolicy.yaml" >/dev/null; then
  echo 'LONGHORN_OFFSITE_PVC_CONTRACT=FAIL: obsolete Atlantis reference reintroduced' >&2
  exit 1
fi

# PLT-264: opt-in selection must match docs/operations/backup-coverage-classes.tsv.
python3 "$repo_root/scripts/backup-offsite-contract.py"

# PRD-231 : application d'OKE seul : pas de Longhorn, mais une classe gardée exige l'archive WAL de CNPG.
fixture="$(mktemp -d)"
trap 'rm -rf "$fixture"' EXIT
oke_case() { # <attendu> <classe> <mutation yq> [descripteur homelab]
  local want="$1" class="$2" mutation="$3" got=PASS app="$fixture/k8s/applications/tools/coffre"
  rm -rf "${fixture:?}/"*
  mkdir -p "$fixture/scripts" "$fixture/docs/operations" "$app/database"
  cp "$repo_root/scripts/backup-offsite-contract.py" "$fixture/scripts/"
  touch "$app/argocd-app.oracle-a1.yaml"
  [[ -z "${4:-}" ]] || touch "$app/$4"
  [[ -z "$class" ]] || printf 'coffre\tcoffre-db-1\t%s\tfixture\n' "$class" >"$fixture/docs/operations/backup-coverage-classes.tsv"
  touch "$fixture/docs/operations/backup-coverage-classes.tsv"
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

# PLT-1074 : à deux instances -1 et -2 (CNPG réutilise le premier numéro libre), à une seule -2.
python3 - "$repo_root/scripts/backup-offsite-contract.py" <<'PY'
import runpy, sys
serials = runpy.run_path(sys.argv[1])['cnpg_serials']
for n, want in ((2, [1, 2]), (1, [2])):
    got = list(serials('wellness', 'sparkyfitness-db', n))
    assert got == want, f'sparkyfitness-db, {n} instance(s): {got}, expected {want}'
PY

printf '%s\n' 'LONGHORN_OFFSITE_PVC_CONTRACT=PASS'
