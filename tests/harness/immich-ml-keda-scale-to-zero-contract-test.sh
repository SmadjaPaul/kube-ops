#!/usr/bin/env bash
# PLT-594 : contrat du scale-to-zero KEDA d'immich-machine-learning (statique, aucun cluster).
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../.."
app=k8s/applications/media/immich
url=http://immich-machine-learning-keda:8080

fail() {
  echo "IMMICH_ML_KEDA_SCALE_TO_ZERO=FAIL $*" >&2
  exit 1
}

grep -qx 'tests/harness/immich-ml-keda-scale-to-zero-contract-test.sh' scripts/check-bash-tests.list ||
  fail "reason=not_listed"

tmp="$(mktemp -d "${TMPDIR:-/tmp}/immich-ml-keda.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
kustomize build "$app/immich-ml" >"$tmp/ml.yaml"
yq eval-all -o=json '[.]' "$tmp/ml.yaml" >"$tmp/ml.json"
check() { jq -e "$2" "$tmp/ml.json" >/dev/null || fail "reason=$1"; }

check scaledobject '[.[] | select(.kind == "ScaledObject") | .spec
  | select(.scaleTargetRef.name == "immich-machine-learning" and .minReplicaCount == 0 and .maxReplicaCount == 1
    and .cooldownPeriod == 300 and .triggers[0].metadata.interceptorRoute == "immich-machine-learning")] | length == 1'
check interceptorroute '[.[] | select(.kind == "InterceptorRoute") | .spec
  | select(.target.service == "immich-machine-learning" and .target.port == 3003 and .timeouts.readiness == "120s"
    and .rules[0].hosts == ["immich-machine-learning-keda"])] | length == 1'
check alias '[.[] | select(.kind == "Service" and .metadata.name == "immich-machine-learning-keda") | .spec
  | select(.externalName == "keda-add-ons-http-interceptor-proxy.keda.svc.cluster.local")] | length == 1'
check deployment '[.[] | select(.kind == "Deployment") | .spec
  | select(.replicas == null and any(.template.spec.containers[0].env[]; .name == "HF_HOME" and (.value | startswith("/cache/"))))]
  | length == 1'

config="$(yq '.spec.target.template.data["immich-config.yaml"]' "$app/immich-server/immich-config-external-secret.yaml")"
[[ "$(yq '.machineLearning.urls | join(",")' <<<"$config")" == "$url" ]] || fail "reason=config_url"
[[ "$(yq '.machineLearning.availabilityChecks.enabled' <<<"$config")" == false ]] || fail "reason=availability_checks"
env_url="$(yq '.spec.template.spec.containers[0].env[] | select(.name == "IMMICH_MACHINE_LEARNING_URL") | .value' \
  "$app/immich-server/statefulset.yaml")"
[[ "$env_url" == "$url" ]] || fail "reason=server_env_url value=$env_url"
grep -q 'app.kubernetes.io/component: interceptor' \
  k8s/infrastructure/network/policies/applications/media/immich/allow-immich-access.yaml || fail "reason=server_egress"

echo "IMMICH_ML_KEDA_SCALE_TO_ZERO=PASS"
