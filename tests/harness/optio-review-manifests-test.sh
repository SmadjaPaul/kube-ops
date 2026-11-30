#!/usr/bin/env bash
# PLT-676 : manifestes dormants de l'option B (k8s/optional/factory-review), hors réseau.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
dir="$repo_root/k8s/optional/factory-review"
for tool in kustomize yq jq; do
  command -v "$tool" >/dev/null || { echo "OPTIO_REVIEW_MANIFESTS=BLOCKED reason=${tool}_required"; exit 2; }
done
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fail() { echo "OPTIO_REVIEW_MANIFESTS=FAIL $*" >&2; exit 1; }
cases=0
for list in check-bash-tests.list check-bash-tests-ci.list; do
  grep -qx 'tests/harness/optio-review-manifests-test.sh' "$repo_root/scripts/$list" || fail "reason=not_listed list=$list"
done

kustomize build "$dir" | yq -o=json eval-all '[.]' - >"$tmp/all.json"
has() { jq -e "$1" "$tmp/all.json" >/dev/null || fail "case=$2"; cases=$((cases + 1)); }

# Dormant : aucun ApplicationSet ni Application ne vise ce dossier ; aucun Secret, aucune charge.
if grep -rq 'factory-review' "$repo_root/k8s/bootstrap" "$repo_root/k8s/clusters"; then fail "case=dormant"; fi
cases=$((cases + 1))
has '[.[].kind] | unique == ["CiliumNetworkPolicy", "Namespace", "Role", "RoleBinding", "ServiceAccount"]' kinds
# Pod Security « restricted » sur les deux namespaces.
has '[.[] | select(.kind == "Namespace") | .metadata.labels["pod-security.kubernetes.io/enforce"]] == ["restricted", "restricted"]' psa
has '[.[] | select(.kind == "Namespace") | .metadata.name] | sort == ["factory-review", "factory-review-control"]' namespaces
# Comptes de service : aucun jeton monté par défaut.
has '[.[] | select(.kind == "ServiceAccount") | .automountServiceAccountToken] | all(. == false)' sa-no-token
# Runner : droits bornés dans factory-review, aucun sur les Secrets, aucune suppression ni modification.
has '[.[] | select(.kind == "Role")] | length == 1 and .[0].metadata.namespace == "factory-review"' one-role
has '[.[] | select(.kind == "Role") | .rules[] | .resources[]] | index("secrets") == null' no-secrets
has '[.[] | select(.kind == "Role") | .rules[] | .verbs[]] | all(IN("create", "get", "list", "watch"))' verbs
has '[.[] | select(.kind == "Role") | .rules[] | select(.resources | index("pods/log")) | .verbs] == [["get"]]' pods-log
has '[.[] | select(.kind == "RoleBinding") | .subjects] == [[{"kind": "ServiceAccount", "name": "review-runner", "namespace": "factory-review-control"}]]' binding
# Réseau : refus par défaut dans les deux namespaces ; pods de revue vers DNS et Agentgateway seulement.
has '[.[] | select(.kind == "CiliumNetworkPolicy") | select(.spec.endpointSelector == {}) | .metadata.namespace] | sort == ["factory-review", "factory-review-control"]' default-deny
has '[.[] | select(.kind == "CiliumNetworkPolicy" and .metadata.namespace == "factory-review") | .spec.egress[]
      | keys] | all(. == ["toEndpoints", "toPorts"])' review-egress-endpoints-only
has '[.[] | select(.kind == "CiliumNetworkPolicy" and .metadata.namespace == "factory-review") | .spec.egress[]
      | .toEndpoints[].matchLabels["k8s:io.kubernetes.pod.namespace"]] | sort == ["agentgateway", "kube-system"]' review-egress-targets
has '[.[] | select(.kind == "CiliumNetworkPolicy") | .spec.ingress[] | .fromEndpoints[].matchLabels] | all(. == {"factory.review/no-ingress": "true"})' no-ingress

echo "OPTIO_REVIEW_MANIFESTS=PASS cases=$cases"
