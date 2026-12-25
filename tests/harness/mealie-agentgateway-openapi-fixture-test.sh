#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
fixture="$repo_root/docs/contracts/mealie-agent-openapi-3.1.json"
fixture_config="$repo_root/docs/contracts/mealie-agent-openapi-fixture-config.yaml"
contract="$repo_root/docs/contracts/mealie-agent-openapi-fixture.md"
deployment="$repo_root/k8s/applications/platform/mcp-gateway/deployment.yaml"
production_config="$repo_root/k8s/applications/platform/mcp-gateway/config.yaml"

fail() { echo "MEALIE_AGENTGATEWAY_OPENAPI_FIXTURE=FAIL $*" >&2; exit 1; }
command -v jq >/dev/null || fail "reason=jq_required"

jq -e '
  .openapi == "3.1.0" and
  .info.version == "3.28.0-fixture-only" and
  .servers == [{"url":"/"}] and
  .security == [{"MealieToken":[]}] and
  .components.securitySchemes.MealieToken.in == "header" and
  .components.securitySchemes.MealieToken.name == "Authorization" and
  .["x-fixture-only"] == true and
  .["x-authentication"] == "NOT_PROVEN" and
  .["x-effective-authorization"] == "NOT_PROVEN" and
  .["x-tool-response-filtering"] == "NOT_PROVEN" and
  ([.["x-allowed-operations"][]] | sort) == [
    "addShoppingListItem", "createMealPlanEntry", "createRecipe",
    "createShoppingList", "getRecipe", "listMealPlans",
    "listRecipes", "listShoppingLists"
  ] and
  ([.paths | to_entries[] | .key as $path | .value | keys[] | "\(. | ascii_upcase) \($path)"] | sort) == [
    "GET /households/mealplans",
    "GET /households/shopping/lists",
    "GET /recipes",
    "GET /recipes/{slug}",
    "POST /households/mealplans",
    "POST /households/shopping/items",
    "POST /households/shopping/lists",
    "POST /recipes"
  ] and
  ([.paths[][] | .operationId] | sort) == ([.["x-allowed-operations"][]] | sort) and
  ([.paths | .. | objects | select(has("operationId")) | .operationId] | length) == 8 and
  (.paths["/recipes"].get.parameters[] | select(.name == "perPage") | .schema.maximum) == 20 and
  (.paths["/households/shopping/lists"].get.parameters[] | select(.name == "perPage") | .schema.maximum) == 20 and
  .components.schemas.CreateRecipe.additionalProperties == false and
  .components.schemas.CreateMealPlanEntry.additionalProperties == false and
  .components.schemas.CreateShoppingList.additionalProperties == false and
  .components.schemas.CreateShoppingListItem.additionalProperties == false and
  .components.schemas.RecipeDetails.additionalProperties == false and
  .components.schemas.RecipeDetails.required == ["name", "slug", "ingredients", "instructions"] and
  ([.paths[][] | select(.operationId | test("delete|remove|share|admin|import|scrape|upload|ai"; "i"))] | length) == 0
' "$fixture" >/dev/null || fail "reason=fixture_contract"

grep -Fq 'v1.8.1@sha256:d6298255637ec9712b02287d7eb097dc419dd2093b0946567714b51838b9b695' "$deployment" ||
  fail "reason=deployed_gateway_version_changed"
grep -Fq 'args: ["-f", "/config/config.yaml"]' "$deployment" ||
  fail "reason=deployment_not_standalone_config"
grep -Fq 'bindAddress: 127.0.0.1' "$fixture_config" ||
  fail "reason=fixture_listener_not_loopback_only"
grep -Fq 'port: 3000' "$fixture_config" ||
  fail "reason=fixture_listener_port_missing"
grep -Fq 'openapi:' "$fixture_config" || fail "reason=fixture_config_missing_native_openapi_target"
grep -Fq '127.0.0.1:9/api' "$fixture_config" || fail "reason=fixture_upstream_not_unreachable_loopback"
grep -Fq 'docs/contracts/mealie-agent-openapi-3.1.json' "$fixture_config" ||
  fail "reason=fixture_config_not_reading_reduced_spec"
if grep -Eq '^\s+key:[[:space:]]*[^#[:space:]]' "$fixture_config"; then
  fail "reason=fixture_config_must_not_persist_generated_session_key"
fi
grep -Fq 'NOT_PROVEN' "$contract" || fail "reason=evidence_boundary_missing"
# La fixture reste hors production. La cible Mealie servie est un autre fichier (mealie-openapi.json), sur la
# seule route paul-agent ; ses outils et ses gardes sont fixes par mcp-gateway-contract-test.sh.
if grep -Fq 'mealie-agent-openapi' "$production_config" || grep -Fq 'APP_MEALIE' "$production_config"; then
  fail "reason=fixture_or_application_secret_in_production_gateway"
fi
[[ "$(grep -Ec '^[[:space:]]*- name: mealie[[:space:]]*$' "$production_config")" == 1 ]] ||
  fail "reason=mealie_target_must_be_declared_once"
awk '/^          - name: / { route = $3 } /^[[:space:]]*- name: mealie[[:space:]]*$/ { print route }' "$production_config" |
  grep -Fxq 'paul-agent' || fail "reason=mealie_target_outside_personal_agent_route"
jq -e '
  [.. | objects | to_entries[] | select(.key | test("token|secret|password|api.?key"; "i")) | .value
    | select(type == "string" and length > 0)] | length == 0
' "$fixture" >/dev/null || fail "reason=credential_value_in_fixture"

echo "MEALIE_AGENTGATEWAY_OPENAPI_FIXTURE=PASS (STATIC_CONTRACT; LOCAL_RUNTIME_TOOL_LIST; EFFECTIVE_AUTH_AND_RESPONSE_FILTER_NOT_PROVEN)"
