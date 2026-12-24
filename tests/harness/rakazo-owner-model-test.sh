#!/usr/bin/env bash
# PLT-1057: the owner model connection Job. Read-only, no cluster access. Contract on the rendered
# application (only this Job holds both secrets and the owner model key, narrow network), then the
# script against a local fake server. Self-test: unsafe copies must be refused.
#
#   bash tests/harness/rakazo-owner-model-test.sh
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
app="$root/k8s/applications/ai/rakazo"
for tool in yq jq kustomize node; do
  command -v "$tool" >/dev/null || { echo "RAKAZO_OWNER_MODEL=BLOCKED missing $tool"; exit 2; }
done
fail() {
  echo "RAKAZO_OWNER_MODEL=FAIL $1"
  exit 1
}

objects=$(kustomize build "$app" | yq -o=json -I=0 '.' | jq -sc .)

# contract_ok OBJECTS_JSON
contract_ok() {
  jq -e '
    def pod: .spec.template.spec;
    def secrets: [(pod.volumes // [])[] | .secret.secretName // empty]
      + [(pod.containers + (pod.initContainers // []))[]
         | ((.envFrom // [])[] | .secretRef.name // empty), ((.env // [])[] | .valueFrom.secretKeyRef.name // empty)]
      | unique;
    [.[] | select(.kind == "Job" or .kind == "Deployment")] as $workloads
    # index: exact names. contains() matches substrings (rakazo-llm-famille would count as rakazo-llm).
    | [$workloads[] | select(secrets | index("rakazo-owner") and index("rakazo-llm")) | .metadata.name]
        == ["rakazo-owner-model"]
    and [$workloads[] | select(secrets | index("rakazo-llm")) | .metadata.name] == ["rakazo-owner-model"]
    and [$workloads[] | select(secrets | index("rakazo-owner")) | .metadata.name] == ["rakazo-bootstrap", "rakazo-owner-model"]
    and ([$workloads[] | select(.metadata.name == "rakazo-owner-model")][0]
      | secrets == ["rakazo-llm", "rakazo-owner"]
      and .metadata.annotations["argocd.argoproj.io/hook"] == "PostSync"
      and .spec.backoffLimit == 0 and (.spec.activeDeadlineSeconds | . > 0 and . <= 600)
      and (pod.automountServiceAccountToken == false)
      and all(pod.containers[]; (.envFrom // []) == [] and all((.env // [])[]; .valueFrom.secretKeyRef == null)
        and .command == ["node", "/opt/owner-model/owner-model.mjs"] and (.args // []) == []))
    # Network: this Job reaches the API on 3100 and nothing else; no other policy selects it.
    and ([.[] | select(.kind == "CiliumNetworkPolicy")] as $policies
      | [$policies[] | select(.spec.endpointSelector.matchLabels.app == "rakazo-owner-model") | .spec]
        == [{endpointSelector: {matchLabels: {app: "rakazo-owner-model"}},
             egress: [{toEndpoints: [{matchLabels: {app: "rakazo-api"}}],
                       toPorts: [{ports: [{protocol: "TCP", port: "3100"}]}]}]}]
      and [$policies[] | select([.spec.ingress[]?.fromEndpoints[]?.matchLabels.app] | index("rakazo-owner-model"))
           | .metadata.name] == ["rakazo-api"])
  ' <<<"$1" >/dev/null
}

contract_ok "$objects" || fail "secret, hook or network contract"
mutations=(
  'map(if .kind == "Deployment" and .metadata.name == "rakazo-api" then .spec.template.spec.containers[0].envFrom += [{"secretRef": {"name": "rakazo-llm"}}] else . end)'
  'map(if .kind == "Deployment" and .metadata.name == "rakazo-api" then .spec.template.spec.containers[0].envFrom += [{"secretRef": {"name": "rakazo-owner"}}] else . end)'
  'map(if .kind == "Job" and .metadata.name == "rakazo-owner-model" then .spec.backoffLimit = 3 else . end)'
  'map(if .kind == "CiliumNetworkPolicy" and .metadata.name == "rakazo-owner-model" then .spec.egress += [{"toEntities": ["world"]}] else . end)'
  'map(if .kind == "CiliumNetworkPolicy" and .metadata.name == "rakazo-web" then .spec.ingress += [{"fromEndpoints": [{"matchLabels": {"app": "rakazo-owner-model"}}]}] else . end)'
)
for mutation in "${mutations[@]}"; do
  if contract_ok "$(jq -c "$mutation" <<<"$objects")"; then fail "self-test: accepted $mutation"; fi
done

node "$root/tests/harness/rakazo-owner-model-fake.mjs" "$app/owner-model.mjs" || fail "script against the fake server"
echo "RAKAZO_OWNER_MODEL=PASS"
