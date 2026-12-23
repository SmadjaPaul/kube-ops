#!/usr/bin/env bash
# PLT-985: /api/v1/plugin-submissions is an upstream public route that this instance does not need.
# The rendered application must hold exactly one HTTPRoute, on Gateway internal, whose first rule has
# no backend and stops that path, non-normalized forms included. The dormant external route must
# carry the same rules. Read-only, no cluster access. Self-test: unsafe copies must be refused.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
app="$root/k8s/applications/ai/rakazo"
for tool in yq jq kustomize; do
  command -v "$tool" >/dev/null || { echo "RAKAZO_ROUTE_CONTRACT=BLOCKED missing $tool"; exit 2; }
done
fail() {
  echo "RAKAZO_ROUTE_CONTRACT=FAIL $1"
  exit 1
}

# routes < YAML -> JSON array of every Gateway API or Ingress route object.
routes() {
  yq -o=json -I=0 'select(.kind == "*Route" or .kind == "Ingress")' | jq -sc .
}

# rules_ok ROUTE_JSON -> exactly two rules: the block without backend, then the catch-all to web.
rules_ok() {
  jq -e '
    def blocks($path): any(.[].path;
      (.type == "PathPrefix" and (.value as $v | $path == $v or ($path | startswith($v + "/"))))
      or (.type == "RegularExpression" and (.value as $v | $path | test("^(?:" + $v + ")$"))));
    .spec.rules as $rules
    | ($rules | length) == 2
    and ($rules[0] | keys) == ["matches"]
    and all($rules[0].matches[]; keys == ["path"])
    and $rules[1] == {"backendRefs": [{"name": "rakazo-web", "port": 5173}]}
    and ($rules[0].matches as $m
      | all(("/api/v1/plugin-submissions", "/api/v1/plugin-submissions/preview",
             "/api/v1/plugin%2Dsubmissions", "/api/%761/plugin-submissions",
             "/api/v1/x/../plugin-submissions", "/api/v1/./plugin-submissions",
             "/api/v1/x/%2e%2E/plugin-submissions", "/api/v1\\plugin-submissions",
             "/api/v1%2Fplugin-submissions", "/api%2Fv1/plugin-submissions",
             "/api//v1/plugin-submissions", "/api/v1//plugin-submissions",
             "/api/v1/plugin-submissions#x"); . as $p | $m | blocks($p))
      and all(("/", "/api/v1/models", "/api/v1/bots/a%20b", "/api/mcp", "/rpc/bots/list",
               "/api/auth/callback/oidc", "/assets/a..b.js",
               "/.well-known/oauth-authorization-server"); . as $p | $m | blocks($p) | not))
  ' <<<"$1" >/dev/null
}

# active_ok ROUTES_JSON -> one single route, on Gateway internal only, with the expected rules.
active_ok() {
  jq -e 'length == 1 and .[0].kind == "HTTPRoute"
    and .[0].spec.parentRefs == [{"name": "internal", "namespace": "gateway"}]
    and .[0].spec.hostnames == ["ai.smadja.dev"]' <<<"$1" >/dev/null || return 1
  rules_ok "$(jq -c '.[0]' <<<"$1")"
}

active=$(kustomize build "$app" | routes)
dormant=$(routes <"$app/http-route-external.dormant.yaml" | jq -c '.[0]')
active_ok "$active" || fail "the rendered route must be single, internal, and block the path"
rules_ok "$dormant" || fail "the dormant external route does not block the path"

web='[{"name": "rakazo-web", "port": 5173}]'
mutations=(
  'del(.[0].spec.rules[0])'
  'del(.[0].spec.rules[0].matches[1])'
  'del(.[0].spec.rules[0].matches[2])'
  '.[0].spec.rules[0].matches[0].method = "GET"'
  ".[0].spec.rules[0].backendRefs = $web"
  ".[0].spec.rules += [{\"matches\": [{\"path\": {\"type\": \"Exact\", \"value\": \"/api/v1/plugin-submissions\"}}], \"backendRefs\": $web}]"
  '.[0].spec.parentRefs[0].name = "external"'
  '. + .'
)
for mutation in "${mutations[@]}"; do
  if active_ok "$(jq -c "$mutation" <<<"$active")"; then fail "self-test: accepted $mutation"; fi
done
echo "RAKAZO_ROUTE_CONTRACT=PASS"
