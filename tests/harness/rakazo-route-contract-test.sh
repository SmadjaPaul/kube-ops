#!/usr/bin/env bash
# PLT-985: /api/v1/plugin-submissions is an upstream public route that this instance does not need.
# Every Rakazo HTTPRoute (the dormant external one included) must stop that prefix at the Gateway
# with a rule that has no backend, and the active route must stay on the internal Gateway.
# Read-only, no cluster access. Self-test: unsafe copies must be refused.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
app="$root/k8s/applications/ai/rakazo"
for tool in yq jq; do
  command -v "$tool" >/dev/null || { echo "RAKAZO_ROUTE_CONTRACT=BLOCKED missing $tool"; exit 2; }
done
fail() {
  echo "RAKAZO_ROUTE_CONTRACT=FAIL $1"
  exit 1
}

# blocked FILE -> 0 when exactly one rule matches the prefix alone, without backend nor filter.
blocked() {
  local rules
  rules=$(yq -o=json -I=0 'select(.kind == "HTTPRoute") | .spec.rules' "$1")
  jq -se 'length == 1 and ([.[0][] | select(
    .matches == [{"path": {"type": "PathPrefix", "value": "/api/v1/plugin-submissions"}}]
    and (.backendRefs // []) == [] and (.filters // []) == [])] | length == 1)' <<<"$rules" >/dev/null
}
# internal FILE -> 0 when the only parent of the only HTTPRoute is Gateway internal.
internal() {
  [[ $(yq ea '[select(.kind == "HTTPRoute") | .spec.parentRefs[].name] | join(",")' "$1") == internal ]]
}

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
route='select(.kind == "HTTPRoute")'
yq "($route | .spec.rules) |= map(select(has(\"backendRefs\")))" "$app/service-route.yaml" >"$tmp/no-rule.yaml"
yq "($route | .spec.rules[0].backendRefs) = [{\"name\": \"rakazo-web\", \"port\": 5173}]" "$app/service-route.yaml" >"$tmp/backend.yaml"
yq "($route | .spec.rules[0].matches[0].method) = \"GET\"" "$app/service-route.yaml" >"$tmp/method.yaml"
for copy in no-rule backend method; do
  if blocked "$tmp/$copy.yaml"; then fail "self-test: unsafe copy $copy accepted"; fi
done
yq "($route | .spec.parentRefs[0].name) = \"external\"" "$app/service-route.yaml" >"$tmp/external.yaml"
if internal "$tmp/external.yaml"; then fail "self-test: external parent accepted"; fi

for file in service-route.yaml http-route-external.dormant.yaml; do
  blocked "$app/$file" || fail "$file does not block /api/v1/plugin-submissions"
done
internal "$app/service-route.yaml" || fail "the active route must use Gateway internal only"
if yq -e '.resources[] | select(test("route-external"))' "$app/kustomization.yaml" >/dev/null 2>&1; then
  fail "the external route is listed: it needs its own MANDAT and Cloudflare Access first"
fi
echo "RAKAZO_ROUTE_CONTRACT=PASS"
