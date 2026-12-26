#!/usr/bin/env bash
# PLT-339 (MANDAT 30): the clusterwide audit baseline `clusterwide-dns-kubeapi` opens 10.0.0.0/8 and
# kube-apiserver to every endpoint it selects. Optio agent pods (namespace optio) must never inherit
# it. This test fails if the namespace optio is no longer excluded from its endpointSelector.
# Read-only, no cluster access. Self-test: a copy without the exclusion must be refused.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
policy="$root/k8s/infrastructure/network/policies/clusterwide/allow-cluster-essentials.yaml"
command -v yq >/dev/null || { echo "OPTIO_CLUSTERWIDE_EXCLUSION=BLOCKED missing yq"; exit 2; }

excluded() { # excluded FILE NAMESPACE -> 0 when namespace is excluded by a NotIn expression
  local namespace=$2
  export namespace
  yq -e '
    select(.kind == "CiliumClusterwideNetworkPolicy" and .metadata.name == "clusterwide-dns-kubeapi")
    | .spec.endpointSelector.matchExpressions[]
    | select(.key == "k8s:io.kubernetes.pod.namespace" and .operator == "NotIn")
    | .values[] | select(. == strenv(namespace))' "$1" >/dev/null 2>&1
}

tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
yq 'del(.spec.endpointSelector.matchExpressions[] | select(.key == "k8s:io.kubernetes.pod.namespace"))' "$policy" > "$tmp/neg.yaml"
# PLT-806: Miniflux integrations may target private addresses, so it must not inherit 10.0.0.0/8.
# PLT-645: agent application namespaces must not reach the administration LAN through this baseline.
for namespace in optio pg-shared-restore-drill cnpg-restore-drill vaultwarden-restore-drill miniflux \
  open-connector librechat agentgateway hindsight-personal agent-observers \
  rakazo rakazo-sandboxes postmill-restore-drill restore-atelier-video; do
  if excluded "$tmp/neg.yaml" "$namespace"; then
    echo "OPTIO_CLUSTERWIDE_EXCLUSION=FAIL self-test: a policy without the exclusion was accepted"; exit 1
  fi
  if ! excluded "$policy" "$namespace"; then
    echo "OPTIO_CLUSTERWIDE_EXCLUSION=FAIL namespace $namespace is not excluded from clusterwide-dns-kubeapi ($policy)"; exit 1
  fi
done
# PLT-1088: the drill copy is not monitored (same rule as the other restore drills).
regex=$(yq '.spec.podMetricsEndpoints[0].relabelings[] | select(.action == "drop") | .regex' \
  "$root/k8s/infrastructure/monitoring/scrape-targets/cnpg-podmonitor.yaml")
if ! grep -qxE "$regex" <<<postmill-restore-drill; then
  echo "OPTIO_CLUSTERWIDE_EXCLUSION=FAIL postmill-restore-drill is scraped by cnpg-instances"; exit 1
fi
drill_policy="$root/k8s/applications/platform/pg-shared-restore-drill/networkpolicy.yaml"
if ! yq -e '.spec.egress[].toPorts[]? | select(.rules.dns[]?.matchPattern == "*")' "$drill_policy" >/dev/null; then
  echo "OPTIO_CLUSTERWIDE_EXCLUSION=FAIL restore drill lacks DNS proxy for FQDN rules"; exit 1
fi
# PLT-806: once excluded, miniflux-app is the whole egress of Miniflux. It must stay minimal: no entity
# (kube-apiserver, cluster, world) and no CIDR other than the internal Gateway VIP and public HTTPS
# with every private range excepted.
miniflux_policy="$root/k8s/applications/catalog/miniflux/networkpolicy.yaml"
minimal() { # minimal FILE -> 0 when the egress adds back neither the API, nor the LAN
  [ "$(yq '[.spec.egress[] | select(has("toEntities") or has("toCIDR") or has("toServices") or has("toNodes"))] | length' "$1")" = 0 ] &&
  [ "$(yq -o=json -I=0 '[.spec.egress[].toCIDRSet[]?.cidr] | sort' "$1")" = '["0.0.0.0/0","10.0.20.192/32"]' ] &&
  [ "$(yq '[.spec.egress[].toCIDRSet[]? | select(.cidr == "0.0.0.0/0") | .except[] | select(. == "10.0.0.0/8" or . == "172.16.0.0/12" or . == "192.168.0.0/16")] | length' "$1")" = 3 ]
}
for mutation in '.spec.egress += [{"toEntities": ["kube-apiserver"]}]' \
  '.spec.egress += [{"toCIDRSet": [{"cidr": "10.0.0.0/8"}]}]' \
  'del(.spec.egress[].toCIDRSet[]?.except)'; do
  yq "$mutation" "$miniflux_policy" > "$tmp/miniflux.yaml"
  if minimal "$tmp/miniflux.yaml"; then
    echo "OPTIO_CLUSTERWIDE_EXCLUSION=FAIL self-test: a widened miniflux policy was accepted ($mutation)"; exit 1
  fi
done
if ! minimal "$miniflux_policy"; then
  echo "OPTIO_CLUSTERWIDE_EXCLUSION=FAIL miniflux egress is not minimal ($miniflux_policy)"; exit 1
fi
# PLT-645: once excluded, each own policy must keep what its flows need and add nothing back:
# - a policy with toFQDNs carries the DNS proxy rule, else the names are never resolved to identities;
# - the only CIDR is the internal Gateway VIP on 443 (LibreChat OIDC);
# - the only entity is kube-apiserver on 6443 (CNPG), and no toNodes or toServices;
# - every toEndpoints selector names its namespace in matchLabels ([] and [{}] are refused);
# - a Kubernetes NetworkPolicy carries no egress at all: policies are additive, it would widen the rest.
own_egress_ok() { # own_egress_ok FILE -> 0 when every network policy of FILE respects the above
  yq -o=json eval-all '[select(.kind == "CiliumNetworkPolicy" or .kind == "NetworkPolicy")]' "$1" | jq -e '
    all(.[] | select(.kind == "NetworkPolicy"); (.spec.egress // []) == [])
    and ([.[] | select(.kind == "CiliumNetworkPolicy")] | length > 0 and all(.[];
      (.spec.egress // []) as $e
      | ((any($e[]; has("toFQDNs")) | not)
          or any($e[].toPorts[]?; any(.rules.dns[]?; .matchPattern == "*")))
      and all($e[];
        (has("toNodes") or has("toServices") or has("toRequires") | not)
        and ((has("toCIDR") or has("toCIDRSet") | not)
          or (.toCIDRSet == [{"cidr": "10.0.20.192/32"}] and (has("toCIDR") | not)
              and [.toPorts[]?.ports[].port] == ["443"]))
        and ((has("toEntities") | not)
          or (.toEntities == ["kube-apiserver"] and [.toPorts[]?.ports[].port] == ["6443"]))
        and ((has("toEndpoints") | not)
          or ((.toEndpoints | length) > 0
              and all(.toEndpoints[]; .matchLabels["k8s:io.kubernetes.pod.namespace"] // "" | length > 0)))
        and (has("toEndpoints") or has("toFQDNs") or has("toEntities") or has("toCIDRSet")))))' >/dev/null
}
own_policies=(
  "$root/k8s/applications/platform/open-connector/resources.yaml"
  "$root/k8s/applications/platform/agentgateway/resources.yaml"
  "$root/k8s/optional/personal-ai-2026/librechat/networkpolicy.yaml"
  "$root/k8s/optional/personal-ai-2026/hindsight/networkpolicy.yaml"
)
for own in "${own_policies[@]}"; do
  if ! own_egress_ok "$own"; then
    echo "OPTIO_CLUSTERWIDE_EXCLUSION=FAIL own egress policy is incomplete or widened ($own)"; exit 1
  fi
done
hindsight_policy="${own_policies[3]}"
for mutation in 'del(.spec.egress[]?.toPorts[]?.rules)' \
  '(select(.metadata.name == "hindsight-db-apiserver") | .spec.egress[0]) |= del(.toPorts)' \
  '(select(.metadata.name == "hindsight-personal") | .spec.egress) += [{"toCIDR": ["10.0.0.0/8"]}]' \
  '(select(.metadata.name == "hindsight-personal") | .spec.egress) += [{"toEndpoints": []}]' \
  '(select(.metadata.name == "hindsight-personal") | .spec.egress) += [{"toEndpoints": [{}]}]'; do
  yq "$mutation" "$hindsight_policy" > "$tmp/own.yaml"
  if own_egress_ok "$tmp/own.yaml"; then
    echo "OPTIO_CLUSTERWIDE_EXCLUSION=FAIL self-test: a broken own policy was accepted ($mutation)"; exit 1
  fi
done
{ cat "$hindsight_policy"
  printf -- '---\napiVersion: networking.k8s.io/v1\nkind: NetworkPolicy\nmetadata: {name: open}\nspec: {podSelector: {}, egress: [{}]}\n'
} > "$tmp/own.yaml"
if own_egress_ok "$tmp/own.yaml"; then
  echo "OPTIO_CLUSTERWIDE_EXCLUSION=FAIL self-test: a NetworkPolicy with egress was accepted"; exit 1
fi
if [ "$(yq -o=json -I=0 'select(.metadata.name == "hindsight-db-apiserver") | .spec.egress[].toEntities' "$hindsight_policy")" != '["kube-apiserver"]' ]; then
  echo "OPTIO_CLUSTERWIDE_EXCLUSION=FAIL hindsight-db lacks the Kubernetes API egress ($hindsight_policy)"; exit 1
fi
# PLT-645: the observer MCP servers reach DNS and their one application, never a Gateway VIP, a CIDR,
# an entity or a name, but for the one Grafana Cloud host of grafana-mcp. Every pod of agent-observers must
# keep its own egress rules.
observer_egress() { # observer_egress FILE -> sorted "namespace/app:ports" of the CiliumNetworkPolicy egress
  yq -o=json eval-all '[select(.kind == "CiliumNetworkPolicy") | .spec.egress[]]' "$1" | jq -r '
    [.[] | if keys == ["toEndpoints", "toPorts"] and (.toEndpoints | length) == 1 then
        (.toEndpoints[0].matchLabels) as $l
        | $l["k8s:io.kubernetes.pod.namespace"] + "/" + ($l["app.kubernetes.io/name"] // $l["k8s:k8s-app"] // "*")
          + ":" + ([.toPorts[].ports[].port] | unique | join(","))
      elif keys == ["toFQDNs", "toPorts"] and (.toFQDNs | length) == 1 and (.toFQDNs[0] | keys) == ["matchName"] then
        "fqdn/" + .toFQDNs[0].matchName + ":" + ([.toPorts[].ports[].port] | unique | join(","))
      else "WIDENED" end] | sort | join(" ")'
}
controllers="$root/k8s/infrastructure/controllers"
argocd_policy="$controllers/argocd-mcp/ciliumnetworkpolicy.yaml"
yq '.spec.egress += [{"toCIDRSet": [{"cidr": "10.0.20.192/32"}]}]' "$argocd_policy" > "$tmp/observer.yaml"
[[ "$(observer_egress "$tmp/observer.yaml")" == *WIDENED* ]] || {
  echo "OPTIO_CLUSTERWIDE_EXCLUSION=FAIL self-test: a Gateway VIP rule was accepted for argocd-mcp"; exit 1; }
yq '(.spec.egress[]? | select(has("toFQDNs")) | .toFQDNs) = [{"matchPattern": "*.grafana.net"}]' "$controllers/grafana-mcp/networkpolicy.yaml" > "$tmp/observer.yaml"
[[ "$(observer_egress "$tmp/observer.yaml")" == *WIDENED* ]] || {
  echo "OPTIO_CLUSTERWIDE_EXCLUSION=FAIL self-test: a wildcard name was accepted for grafana-mcp"; exit 1; }
while read -r file expected; do
  actual=$(observer_egress "$controllers/$file")
  [ "$actual" = "$expected" ] || {
    echo "OPTIO_CLUSTERWIDE_EXCLUSION=FAIL observer egress changed ($file): $actual"; exit 1; }
done <<'EOF'
argocd-mcp/ciliumnetworkpolicy.yaml argocd/argocd-server:8080 kube-system/kube-dns:53
grafana-mcp/networkpolicy.yaml fqdn/smadja.grafana.net:443 kube-system/kube-dns:53
EOF
echo "OPTIO_CLUSTERWIDE_EXCLUSION=PASS"
