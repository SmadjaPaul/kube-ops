#!/usr/bin/env bash
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

rendered="$TMP_DIR/qbittorrent-mam.yaml"
kustomize build "$ROOT/k8s/applications/media/qbittorrent-mam" >"$rendered"

# Le Deployment seul, pour lire ses sondes et ses ressources : yq sur le flux
# rendu complet melange les documents, `join` y rendrait une ligne vide par
# document non selectionne.
deployment_doc="$TMP_DIR/qbittorrent-mam-deployment.yaml"
yq -r 'select(.kind == "Deployment" and .metadata.name == "qbittorrent-mam")' "$rendered" >"$deployment_doc"

fail() {
  echo "QBITTORRENT_MAM_CONTRACT=FAIL $*" >&2
  exit 1
}

# quantity_to_bytes : convertit une quantite Kubernetes (512Mi, 4Gi) en octets.
# Compare ainsi une limite memoire a un plancher sans dependre d'un outil externe.
quantity_to_bytes() {
  local quantity=$1 number unit
  [[ "$quantity" =~ ^([0-9]+)(Ki|Mi|Gi|Ti)?$ ]] || {
    echo 0
    return
  }
  number=${BASH_REMATCH[1]}
  unit=${BASH_REMATCH[2]}
  case "$unit" in
    Ki) echo $((number * 1024)) ;;
    Mi) echo $((number * 1024 * 1024)) ;;
    Gi) echo $((number * 1024 * 1024 * 1024)) ;;
    Ti) echo $((number * 1024 * 1024 * 1024 * 1024)) ;;
    *) echo "$number" ;;
  esac
}

grep -Fq 'replicas: 1' "$rendered"
grep -Fq 'storageClassName: longhorn-fast' "$rendered"
grep -Fq 'claimName: media-share' "$rendered"
grep -Fq 'mountPath: /data' "$rendered"
grep -Fq 'qbittorrentofficial/qbittorrent-nox:5.2.4-1@sha256:92bfd78d731e254ba64f62b77b0696add6447a33642ee5feda106a26b285aa7f' "$rendered"
grep -Fq 'python:3.14.5-alpine3.22@sha256:1a5f0303fd8941565b5bbda3fac2345148a9fd8245d575c2971ccefcd77c78f6' "$rendered"
grep -Fq 'type: ClusterIP' "$rendered"
if grep -Eq 'type: (LoadBalancer|NodePort)|kind: (Ingress|HTTPRoute)' "$rendered"; then
  echo 'QBITTORRENT_MAM_CONTRACT=FAIL public service or route found' >&2
  exit 1
fi
grep -Fq 'qbittorrent-mam-webui' "$rendered"
grep -Fq 'STORAGE_CONTRACT=PASS uid=2501 hardlinks=2' "$ROOT/k8s/applications/media/qbittorrent-mam/bootstrap.py"
grep -Fq 'Session\GlobalMaxRatio' "$ROOT/k8s/applications/media/qbittorrent-mam/bootstrap.py"
grep -Fq 'AutoDeleteAddedTorrentFile' "$ROOT/k8s/applications/media/qbittorrent-mam/bootstrap.py"
if grep -Eiq 'myanonamouse\.net|mam_id|dynamicSeedbox|mam-session' "$ROOT/k8s/applications/media/qbittorrent-mam/networkpolicy.yaml"; then
  echo 'QBITTORRENT_MAM_CONTRACT=FAIL MAM access found in qBittorrent policy' >&2
  exit 1
fi
if grep -REiq '/api/v2/torrents/delete|deleteFiles.?=.?true|deleteTorrent' "$ROOT/k8s/applications/media/qbittorrent-mam"; then
  echo 'QBITTORRENT_MAM_CONTRACT=FAIL automatic torrent deletion found' >&2
  exit 1
fi
grep -Fq 'qbittorrent-mam' "$ROOT/k8s/applications/media/bookorbit/networkpolicy.yaml"
grep -Fq 'mountPath: /appdata/plugins/indexers/myanonamouse' "$ROOT/k8s/applications/media/bookorbit/app.yaml"
grep -Fq '          - bookorbit' "$ROOT/k8s/infrastructure/network/policies/applications/media/media/allow-media-access.yaml"
grep -Fq '          - qbittorrent-mam' "$ROOT/k8s/infrastructure/network/policies/applications/media/media/allow-media-access.yaml"

# PRD-153 (homelab-infra#873) : la boucle de redemarrage du 25/11 a trois causes
# candidates ; ce lot traite C1 (sonde de vivacite) et C2 (marge memoire).
# C1 : la sonde doit tolerer la verification d'un gros torrent, donc 10 echecs
# consecutifs au lieu de 3 et 10 s de tolerance au lieu de 5 (~5 min de delai).
# C2 : le conteneur qBittorrent doit disposer de 4Gi de limite (le noeud n'est
# plus contraint) ; la request reste inchangee.
probe_values="$(yq -r '.spec.template.spec.containers[] | select(.name == "qbittorrent") | [.livenessProbe.failureThreshold, .livenessProbe.timeoutSeconds, .resources.limits.memory] | join(",")' "$deployment_doc")"
IFS=',' read -r liveness_failure_threshold liveness_timeout_seconds memory_limit <<<"$probe_values"

[[ "$liveness_failure_threshold" =~ ^[0-9]+$ ]] ||
  fail "livenessProbe.failureThreshold is not a number: $liveness_failure_threshold"
((liveness_failure_threshold >= 10)) ||
  fail "livenessProbe.failureThreshold must be >= 10, got $liveness_failure_threshold"
[[ "$liveness_timeout_seconds" =~ ^[0-9]+$ ]] ||
  fail "livenessProbe.timeoutSeconds is not a number: $liveness_timeout_seconds"
((liveness_timeout_seconds >= 10)) ||
  fail "livenessProbe.timeoutSeconds must be >= 10, got $liveness_timeout_seconds"
[[ "$memory_limit" =~ ^[0-9]+(Ki|Mi|Gi|Ti)?$ ]] ||
  fail "resources.limits.memory is not a quantity: $memory_limit"
memory_limit_bytes="$(quantity_to_bytes "$memory_limit")"
((memory_limit_bytes >= $(quantity_to_bytes 4Gi))) ||
  fail "resources.limits.memory must be >= 4Gi, got $memory_limit"

# La sonde de vivacite s'est adoucie, les deux autres sondes restent en place :
# startupProbe laisse le temps au demarrage, readinessProbe retire le pod du
# routage quand l'interface WebUI ne repond plus.
other_probe_values="$(yq -r '.spec.template.spec.containers[] | select(.name == "qbittorrent") | [.startupProbe.failureThreshold, .readinessProbe.failureThreshold] | join(",")' "$deployment_doc")"
IFS=',' read -r startup_failure_threshold readiness_failure_threshold <<<"$other_probe_values"
[[ "$startup_failure_threshold" =~ ^[0-9]+$ ]] ||
  fail "startupProbe must be preserved, got $startup_failure_threshold"
[[ "$readiness_failure_threshold" =~ ^[0-9]+$ ]] ||
  fail "readinessProbe must be preserved, got $readiness_failure_threshold"

echo 'QBITTORRENT_MAM_CONTRACT=PASS'
