#!/usr/bin/env bash
# PLT-843: keep the homelab router wired once, narrowly scoped and isolated
# from the additive clusterwide 10.0.0.0/8 allowlist.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
command -v yq >/dev/null || { echo "NETBIRD_HOMELAB_ROUTER=BLOCKED missing yq"; exit 2; }
command -v jq >/dev/null || { echo "NETBIRD_HOMELAB_ROUTER=BLOCKED missing jq"; exit 2; }
base="$root/k8s/clusters/homelab/netbird-router"

# Exactly one Argo source owns the overlay: the homelab infrastructure ApplicationSet.
appset="$root/k8s/bootstrap/argocd-root/infrastructure-applicationset.yaml"
wired=$(grep -rlF 'k8s/clusters/homelab/netbird-router' "$root/k8s/bootstrap" "$root/k8s/clusters" | grep -vF "$base/" || true)
if [[ "$wired" != "$appset" ]] \
  || ! yq -e '.spec.generators[].git.directories[] | select(.path == "k8s/clusters/homelab/netbird-router" and .exclude != true)' "$appset" >/dev/null; then
  echo "NETBIRD_HOMELAB_ROUTER=FAIL router path is not owned by the homelab infrastructure ApplicationSet alone"; exit 1
fi
# The namespace has no clusterwide policy: the local one must be synced before the Pod.
if ! yq -e '.metadata.annotations."argocd.argoproj.io/sync-wave" == "1"' "$base/deployment.yaml" >/dev/null \
  || yq -e '.metadata.annotations."argocd.argoproj.io/sync-wave"' "$base/ciliumnetworkpolicy.yaml" >/dev/null 2>&1; then
  echo "NETBIRD_HOMELAB_ROUTER=FAIL router Pod would not wait for its CiliumNetworkPolicy"; exit 1
fi

# The node IP is never a CIDR destination: Cilium would silently drop it.
project="$root/k8s/bootstrap/argocd-root/infrastructure-project.yaml"
if ! yq -e '.spec.destinations[] | select(.namespace == "netbird" and .server == "https://kubernetes.default.svc")' "$project" >/dev/null; then
  echo "NETBIRD_HOMELAB_ROUTER=FAIL AppProject infrastructure does not allow the netbird namespace"; exit 1
fi

ccnp="$root/k8s/infrastructure/network/policies/clusterwide/allow-cluster-essentials.yaml"
if ! yq -e 'select(.metadata.name == "clusterwide-dns-kubeapi")
  | .spec.endpointSelector.matchExpressions[]
  | select(.key == "k8s:io.kubernetes.pod.namespace" and .operator == "NotIn")
  | .values[] | select(. == "netbird")' "$ccnp" >/dev/null; then
  echo "NETBIRD_HOMELAB_ROUTER=FAIL netbird still inherits the shared 10.0.0.0/8 allowlist"; exit 1
fi

policy="$base/ciliumnetworkpolicy.yaml"
yq -o=json "$policy" | jq -e '
  .kind == "CiliumNetworkPolicy"
  and .metadata.namespace == "netbird"
  and .spec.enableDefaultDeny == {"ingress":true,"egress":true}
  and .spec.endpointSelector.matchLabels == {"app.kubernetes.io/name":"netbird-router"}
  and ([.spec.egress[] | select(has("toCIDRSet")) | .toCIDRSet[].cidr] | sort)
      == ["10.0.20.1/32","10.0.20.192/32","10.0.20.51/32"]
  and ([.spec.egress[] | select(has("toCIDRSet"))
        | {( .toCIDRSet[0].cidr): [.toPorts[].ports[] | (.protocol + "/" + .port)] | sort}] | add)
      == {"10.0.20.1/32":["TCP/443","TCP/53","UDP/53"],
          "10.0.20.51/32":["TCP/8006"],
          "10.0.20.192/32":["TCP/443"]}
  and ([.spec.egress[] | select(has("toCIDR") or has("toServices") or has("toNodes"))] | length) == 0
  and ([.spec.egress[] | select(has("toEntities"))
        | {entities: .toEntities, ports: [.toPorts[].ports[] | (.protocol + "/" + .port)] | sort}])
      == [{"entities":["host"],"ports":["TCP/50000","TCP/6443","TCP/8123"]}]
  and ([.spec.egress[] | select(has("toEndpoints")) | .toEndpoints[].matchLabels
        | select(."k8s:io.kubernetes.pod.namespace" == "kube-system" and ."k8s:k8s-app" == "kube-dns")] | length) == 1
  and ([.spec.egress[] | select(has("toFQDNs")) | .toFQDNs[]
        | .matchName // .matchPattern] | sort)
      == ["*.netbird.io","*.relay.netbird.io","relay.netbird.io"]
  and ([.spec.egress[] | select(has("toFQDNs")) | .toPorts[].ports[]
        | (.protocol + "/" + .port)] | sort)
      == ["TCP/443","UDP/3478","UDP/443","UDP/5555","UDP/80"]
  and all(.spec.egress[] | select(has("toCIDRSet"));
    (.toCIDRSet | length) == 1 and (.toPorts | length) == 1
    and (.toPorts[0].ports | length) > 0)
' >/dev/null || { echo "NETBIRD_HOMELAB_ROUTER=FAIL egress selector is not narrowly scoped"; exit 1; }

if ! yq -e '.spec.data[] | select(.remoteRef.key == "NETBIRD_SETUP_KEY_HOMELAB_ROUTER")' "$base/external-secret.yaml" >/dev/null; then
  echo "NETBIRD_HOMELAB_ROUTER=FAIL ExternalSecret does not reference the promoted key"; exit 1
fi
kyverno="$root/k8s/infrastructure/security/policies/platform-baseline.yaml"
has_policy_semantics() { yq -N "$1" "$kyverno" | grep -Fxq true; }
if ! has_policy_semantics 'select(.metadata.name == "platform-baseline-no-privileged") | .spec.validationActions[0] == "Deny"' \
  || ! has_policy_semantics 'select(.metadata.name == "platform-baseline-no-hostpath-volume") | .spec.validationActions[0] == "Audit"' \
  || ! has_policy_semantics 'select(.metadata.name == "platform-baseline-no-hostpath-volume") | .spec.validations[0].expression | contains("!has(v.hostPath)")'; then
  echo "NETBIRD_HOMELAB_ROUTER=FAIL admission policy semantics changed; re-review hostPath/capability exception"; exit 1
fi
if ! yq -e '.spec.template.spec.automountServiceAccountToken == false
  and .spec.template.spec.hostNetwork == false
  and .spec.template.spec.nodeSelector."kubernetes.io/hostname" == "homeops-01"
  and .spec.template.spec.containers[0].securityContext.allowPrivilegeEscalation == false
  and .spec.template.spec.containers[0].securityContext.readOnlyRootFilesystem == true
  and ([.spec.template.spec.containers[0].volumeMounts[] | select(.mountPath == "/var/lib/netbird")] | length) > 0
  and ([.spec.template.spec.containers[0].volumeMounts[] | select(.mountPath == "/var/run")] | length) > 0
  and .spec.template.spec.containers[0].securityContext.privileged != true
  and (.spec.template.spec.containers[0].image | test("@sha256:"))' "$base/deployment.yaml" >/dev/null; then
  echo "NETBIRD_HOMELAB_ROUTER=FAIL deployment identity or image hardening changed"; exit 1
fi

if ! yq -o=json "$policy" | jq -e '[.spec.egress[] | .toEndpoints[]?.matchExpressions[]?] as $m
  | ($m | length) == 1 and $m[0].operator == "In"
    and ($m[0].values | (index("kube-system") or index("netbird") or index("databases")) | not)
    and all(.spec.egress[] | select(.toEndpoints[0].matchExpressions); (.toPorts[0].ports | length) > 0)' >/dev/null; then
  echo "NETBIRD_HOMELAB_ROUTER=FAIL Gateway backend rule is not an explicit namespace and port list"; exit 1
fi
# PLT-985: ai.smadja.dev through NetBird. The router reaches the Pod behind the route, on its port only.
route="$root/k8s/applications/ai/rakazo/service-route.yaml"
web_ns=$(yq -N 'select(.kind == "Service" and .metadata.name == "rakazo-web") | .metadata.namespace' "$route")
web_app=$(yq -N 'select(.kind == "Service" and .metadata.name == "rakazo-web") | .spec.selector.app' "$route")
web_port=$(yq -N 'select(.kind == "Service" and .metadata.name == "rakazo-web") | .spec.ports[0].port' "$route")
if ! yq -o=json "$policy" | jq -e --arg ns "$web_ns" --arg app "$web_app" --arg port "$web_port" '
  [.spec.egress[] | select(any(.toEndpoints[]?;
      .matchLabels."k8s:io.kubernetes.pod.namespace" == $ns
      or any(.matchExpressions[]?.values[]?; . == $ns)))]
  == [{"toEndpoints":[{"matchLabels":{"k8s:io.kubernetes.pod.namespace":$ns,"app":$app}}],
       "toPorts":[{"ports":[{"port":$port,"protocol":"TCP"}]}]}]' >/dev/null; then
  echo "NETBIRD_HOMELAB_ROUTER=FAIL Rakazo is not reachable on its web Pod and port alone"; exit 1
fi
if ! yq -e '.spec.template.spec.containers[0].securityContext.capabilities.add | join(",") == "NET_ADMIN"' "$base/deployment.yaml" >/dev/null; then
  echo "NETBIRD_HOMELAB_ROUTER=FAIL capabilities are wider than NET_ADMIN"; exit 1
fi

echo "NETBIRD_HOMELAB_ROUTER=PASS"
