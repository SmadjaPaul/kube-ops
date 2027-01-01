#!/usr/bin/env bash
# PLT-985: /api/v1/plugin-submissions is an upstream public route that this instance does not need.
# The rendered application must hold exactly two HTTPRoutes, one on Gateway internal and one on Gateway
# external (no Cloudflare Access, D-2026-12-25-03). In both, the first rule has no backend and stops that path,
# non-normalized forms included. The external route alone also stops pages shared by link (PLT-1146). Only the Gateways and the node reach the web Pod, on its port only.
# Read-only, no cluster access. Self-test: unsafe copies must be refused.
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

# rules_ok ROUTE_JSON SHARED_BLOCKED -> exactly two rules: the block without backend, then the catch-all to web.
# SHARED_BLOCKED (true or false): whether pages shared by link must be stopped or must pass.
rules_ok() {
  jq -e --argjson shared "$2" '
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
               "/.well-known/oauth-authorization-server",
               "/page/a", "/api/v1/pages/a/app.webmanifest"); . as $p | $m | blocks($p) | not)
      and all(("/api/v1/pages/shared/abc", "/api/v1/pages/shared/abc/images/1",
             "/api/v1/pages/%73hared/abc", "/api/v1/pages/shar%65d/abc/images/1");
              . as $p | ($m | blocks($p)) == $shared))
  ' <<<"$1" >/dev/null
}

# active_ok ROUTES_JSON -> the internal and the external route, nothing else, each with the expected rules.
active_ok() {
  jq -e 'length == 2 and all(.[]; .kind == "HTTPRoute" and .spec.hostnames == ["ai.smadja.dev"])
    and (map({(.metadata.name): .spec.parentRefs}) | add) == {
      "rakazo": [{"name": "internal", "namespace": "gateway"}],
      "rakazo-external": [{"name": "external", "namespace": "gateway"}]}' <<<"$1" >/dev/null || return 1
  rules_ok "$(jq -c '.[0]' <<<"$1")" false && rules_ok "$(jq -c '.[1]' <<<"$1")" true
}

# ingress_ok POLICIES_JSON -> the web Pod accepts the Gateways and the node on 5173, and no policy adds a source.
ingress_ok() {
  jq -e 'all(.[]; .kind == "CiliumNetworkPolicy" and (has("specs") | not))
    and (map(select(.metadata.name == "rakazo-web")) | length == 1
      and .[0].spec.endpointSelector == {"matchLabels": {"app": "rakazo-web"}}
      and .[0].spec.ingress == [{"fromEntities": ["host", "remote-node", "ingress"],
        "toPorts": [{"ports": [{"protocol": "TCP", "port": "5173"}]}]}])
    and all(.[] | select(.metadata.name != "rakazo-web" and (.spec.ingress // []) != [] and .spec.ingress != [{}]);
      .spec.endpointSelector.matchLabels.app as $a | $a != null and $a != "rakazo-web")' <<<"$1" >/dev/null
}

rendered=$(kustomize build "$app")
active=$(routes <<<"$rendered" | jq -c 'sort_by(.metadata.name)')
policies=$(yq -o=json -I=0 'select(.kind == "*NetworkPolicy")' <<<"$rendered" | jq -sc .)
active_ok "$active" || fail "the rendered routes must be one internal and one external, each blocking the path"
ingress_ok "$policies" || fail "the web Pod must accept the Gateways and the node only, on its port only"

web='[{"name": "rakazo-web", "port": 5173}]'
mutations=(
  'del(.[0].spec.rules[0])'
  'del(.[0].spec.rules[0].matches[1])'
  'del(.[0].spec.rules[0].matches[2])'
  '.[0].spec.rules[0].matches[0].method = "GET"'
  ".[0].spec.rules[0].backendRefs = $web"
  ".[0].spec.rules += [{\"matches\": [{\"path\": {\"type\": \"Exact\", \"value\": \"/api/v1/plugin-submissions\"}}], \"backendRefs\": $web}]"
  'del(.[1].spec.rules[0])'
  'del(.[1].spec.rules[0].matches[1])'
  'del(.[1].spec.rules[0].matches[2])'
  'del(.[1].spec.rules[0].matches[3])'
  'del(.[1].spec.rules[0].matches[4])'
  '.[1].spec.rules[0].matches[0].method = "GET"'
  ".[1].spec.rules[0].backendRefs = $web"
  '.[0].spec.parentRefs[0].name = "external"'
  '.[1].spec.parentRefs[0].name = "internal"'
  '.[1].spec.hostnames += ["x.smadja.dev"]'
  'del(.[0])'
  'del(.[1])'
  '. + .'
)
for mutation in "${mutations[@]}"; do
  if active_ok "$(jq -c "$mutation" <<<"$active")"; then fail "self-test: accepted $mutation"; fi
done
web_policy='(.[] | select(.metadata.name == "rakazo-web"))'
policy_mutations=(
  "$web_policy.spec.ingress[0].fromEntities += [\"world\"]"
  "$web_policy.spec.ingress[0].toPorts[0].ports[0].port = \"3100\""
  "del($web_policy.spec.ingress[0].toPorts)"
  "$web_policy.spec.ingress += [{\"fromEntities\": [\"cluster\"]}]"
  '(.[] | select(.metadata.name == "rakazo-baseline")).spec.ingress = [{"fromEntities": ["cluster"]}]'
  'del(.[] | select(.metadata.name == "rakazo-web"))'
)
for mutation in "${policy_mutations[@]}"; do
  if ingress_ok "$(jq -c "$mutation" <<<"$policies")"; then fail "self-test: accepted $mutation"; fi
done
echo "RAKAZO_ROUTE_CONTRACT=PASS"
