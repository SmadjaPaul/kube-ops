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

# Dormant : aucun fichier du dépôt, hors ce dossier, la doc et les tests, ne référence son chemin
# (ApplicationSet, Application, kustomization, extraPaths…). Seule exception : l'exclusion de ses
# namespaces dans la politique clusterwide, qui ne cite que les noms.
refs=$(cd "$repo_root" && grep -rIn --exclude-dir=.git --exclude-dir=node_modules -e 'factory-review' . |
  grep -vE '^\./(k8s/optional/factory-review/|docs/|tests/|scripts/optio/review-|website/docs/)' |
  grep -vE '^\./k8s/infrastructure/network/policies/clusterwide/allow-cluster-essentials\.yaml:[0-9]+:( *- factory-review(-control)?$| *#)' || true)
[ -z "$refs" ] || fail "case=dormant refs=$(printf '%s' "$refs" | tr '\n' ' ')"
cases=$((cases + 1))
# Auto-test : une référence ajoutée ailleurs (kustomization d'une autre app) est détectée.
mkdir -p "$tmp/fake/k8s/applications/x"
printf 'resources:\n  - ../../../optional/factory-review\n' >"$tmp/fake/k8s/applications/x/kustomization.yaml"
if ! (cd "$tmp/fake" && grep -rIq -e 'factory-review' .); then fail "case=dormant-self-test"; fi
cases=$((cases + 1))
# Politique clusterwide : les deux namespaces exclus de clusterwide-dns-kubeapi (10.0.0.0/8, API, DNS « * »).
cw="$repo_root/k8s/infrastructure/network/policies/clusterwide/allow-cluster-essentials.yaml"
for ns in factory-review factory-review-control; do
  yq -e "select(.metadata.name == \"clusterwide-dns-kubeapi\") | .spec.endpointSelector.matchExpressions[]
    | select(.key == \"k8s:io.kubernetes.pod.namespace\" and .operator == \"NotIn\") | .values[] | select(. == \"$ns\")" \
    "$cw" >/dev/null 2>&1 || fail "case=clusterwide-exclusion ns=$ns"
  cases=$((cases + 1))
done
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
# DNS limité aux noms utiles : jamais « * ».
has '[.[] | select(.kind == "CiliumNetworkPolicy") | .spec.egress[] | .toPorts[]? | .rules.dns[]? | .matchPattern] | all(. == null)' dns-no-pattern
has '[.[] | select(.kind == "CiliumNetworkPolicy" and .metadata.namespace == "factory-review") | .spec.egress[] | .toPorts[]? | .rules.dns[]? | .matchName] == ["agentgateway.agentgateway.svc.cluster.local"]' review-dns
has '[.[] | select(.kind == "CiliumNetworkPolicy" and .metadata.namespace == "factory-review-control") | .spec.egress[] | .toPorts[]? | .rules.dns[]? | .matchName] | sort == ["api.github.com", "codeload.github.com", "github.com"]' runner-dns

echo "OPTIO_REVIEW_MANIFESTS=PASS cases=$cases"
