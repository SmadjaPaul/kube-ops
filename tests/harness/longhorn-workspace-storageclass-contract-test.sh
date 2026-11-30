#!/usr/bin/env bash
# PLT-478 : la StorageClass longhorn-workspace reste rendue apres le retrait de la Factory
# Mastra. Reprend le controle de stockage de l'ancien test mastra-sandbox-tmp : les volumes
# sont conserves (Retain), sur le tier bulk, avec une replique.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
storage_class="$repo_root/k8s/infrastructure/storage/longhorn/workspace-storageclass.yaml"
reclaim_policy="$(yq -r '.reclaimPolicy' "$storage_class")"
disk_selector="$(yq -r '.parameters.diskSelector' "$storage_class")"
replicas="$(yq -r '.parameters.numberOfReplicas' "$storage_class")"

[[ "$reclaim_policy" == "Retain" && "$disk_selector" == "bulk" && "$replicas" == "1" ]] || {
  echo "ASSERTION_FAILED longhorn-workspace must retain volumes on the bulk tier with one replica (reclaim=${reclaim_policy} disk=${disk_selector} replicas=${replicas})" >&2
  exit 1
}
echo "LONGHORN_WORKSPACE_STORAGECLASS_CONTRACT=PASS reclaim=${reclaim_policy} disk=${disk_selector} replicas=${replicas}"
