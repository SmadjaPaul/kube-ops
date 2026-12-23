#!/usr/bin/env bash
# PLT-985: every CiliumNetworkPolicy of the rendered application syncs in a wave before the
# rakazo-migrate Job. Read-only, no cluster access. Self-test: a copy without one annotation is refused.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
for tool in yq jq kustomize; do
  command -v "$tool" >/dev/null || { echo "RAKAZO_SYNC_ORDER=BLOCKED missing $tool"; exit 2; }
done

# order_ok OBJECTS_JSON -> the five policies exist and each has a wave below the migration Job.
order_ok() {
  jq -e '
    def wave: .metadata.annotations["argocd.argoproj.io/sync-wave"] // "0" | tonumber;
    (map(select(.kind == "Job" and .metadata.name == "rakazo-migrate"))) as $jobs
    | map(select(.kind == "CiliumNetworkPolicy")) as $policies
    | ($jobs | length) == 1
    and ($policies | map(.metadata.name) | sort)
      == ["rakazo-api", "rakazo-baseline", "rakazo-jobs", "rakazo-web", "rakazo-worker"]
    and all($policies[]; wave < ($jobs[0] | wave))
  ' <<<"$1" >/dev/null
}

objects=$(kustomize build "$root/k8s/applications/ai/rakazo" | yq -o=json -I=0 '.' | jq -sc .)
order_ok "$objects" || { echo "RAKAZO_SYNC_ORDER=FAIL a network policy does not sync before rakazo-migrate"; exit 1; }
for name in rakazo-api rakazo-baseline rakazo-jobs rakazo-web rakazo-worker; do
  mutated=$(jq -c --arg name "$name" \
    'map(if .kind == "CiliumNetworkPolicy" and .metadata.name == $name then del(.metadata.annotations) else . end)' \
    <<<"$objects")
  if order_ok "$mutated"; then
    echo "RAKAZO_SYNC_ORDER=FAIL self-test: accepted $name without its wave"
    exit 1
  fi
done
# PLT-988: the OIDC issuer resolves to the internal Gateway; the API keeps that egress and the server behind it.
jq -e '[.[] | select(.kind == "CiliumNetworkPolicy" and .metadata.name == "rakazo-api").spec.egress[]]
  | any(.[]; any(.toCIDRSet[]?; .cidr == "10.0.20.192/32") and any(.toPorts[].ports[]; .port == "443"))
    and any(.[]; any(.toEndpoints[]?; .matchLabels["app.kubernetes.io/name"] == "authentik") and any(.toPorts[].ports[]; .port == "9000"))' \
  <<<"$objects" >/dev/null || { echo "RAKAZO_SYNC_ORDER=FAIL rakazo-api lost its egress to the OIDC issuer"; exit 1; }
echo "RAKAZO_SYNC_ORDER=PASS"
