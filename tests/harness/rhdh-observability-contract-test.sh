#!/usr/bin/env bash
# RHDH runtime observability contract: its ServiceMonitor must match the installed Prometheus selector.
# Read-only: renders Git manifests locally; no cluster calls or secret access.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$root"

fail() { echo "RHDH_OBSERVABILITY=FAIL $*" >&2; exit 1; }
command -v jq >/dev/null || fail "jq requis"
command -v yq >/dev/null || fail "yq requis"
# shellcheck source=../../scripts/lib/render-cache.sh
source scripts/lib/render-cache.sh

rendered="$(render_root k8s/applications/platform/rhdh-poc)" || fail "rendu kustomize impossible"
docs="$(yq eval-all -o=json -I=0 '.' "$rendered" | jq -s 'map(select(type=="object"))')"

jq -e '
  ([.[] | select(.kind == "ServiceMonitor" and .metadata.name == "rhdh-poc-developer-hub")] | length) == 1
  and ([.[] | select(.kind == "ServiceMonitor" and .metadata.name == "rhdh-poc-developer-hub")][0]
       | .metadata.labels.release == "kube-prometheus-stack")
  and ([.[] | select(.kind == "ServiceMonitor" and .metadata.name == "rhdh-poc-developer-hub")][0]
       | .spec.endpoints | any(.port == "http-metrics" and .path == "/metrics"))
  and ([.[] | select(.kind == "Service" and .metadata.name == "rhdh-poc-developer-hub")][0]
       | any(.spec.ports[]; .name == "http-metrics" and .port == 9464))
' >/dev/null <<<"$docs" || fail "ServiceMonitor non sélectionné ou port /metrics incohérent"

echo "RHDH_OBSERVABILITY=PASS prometheus_selector=release:kube-prometheus-stack"
