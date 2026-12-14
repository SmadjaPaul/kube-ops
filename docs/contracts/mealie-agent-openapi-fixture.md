# Mealie Agentgateway OpenAPI fixture

**Fixture only.** This reduced OpenAPI 3.1 document is a synthetic preparation for PLT-803. It is not mounted into the deployed MCP gateway, does not call Mealie, contains no household records or token, and proves no effective identity or authorization.

## Native capability checked

The deployed gateway is standalone Agentgateway v1.8.1 (`k8s/applications/platform/mcp-gateway/deployment.yaml`, `agentgateway -f /config/config.yaml`). Agentgateway's standalone configuration supports an OpenAPI target in an MCP backend; `tools/list` exposes the `operationId`s in the spec. The fixture therefore uses a reduced spec as a native Agentgateway input, without a new adapter, CRD, broker, or gateway.

The target config alongside this note binds explicitly to `127.0.0.1:3000` and uses `http://127.0.0.1:9/api`, which intentionally has no service. Loading the schema and listing generated tools did not call that upstream. Only these eight synthetic operations are described: recipe list/search, recipe detail, recipe creation by name, meal plan list/create, shopping list list/create, and shopping item creation. Delete, sharing, administration, URL import/scraping, AI import, arbitrary URL, and upload operations are absent.

The fixture field projections and `additionalProperties: false` describe the intended request/response contract; **they are not an Agentgateway response filter**. Mealie's full live response may contain fields omitted from these schema projections. No private response may be sent to a model until an effective response policy and the PLT-769 identity/refusal gates are proven.

## Source provenance

The route names and request fields were cross-checked against the Mealie v3.28.0 source at tag `v3.28.0`: `mealie/routes/recipe/recipe_crud_routes.py`, `mealie/routes/households/controller_mealplan.py`, `mealie/routes/households/controller_shopping_lists.py`, `mealie/schema/recipe/recipe.py`, `mealie/schema/recipe/recipe_ingredient.py`, `mealie/schema/meal_plan/new_meal.py`, and `mealie/schema/household/group_shopping_list.py`. The exact generated `/openapi.json` for the deployed image was not obtained; operation IDs and full schema compatibility remain **NOT_PROVEN**.

Official Agentgateway references: [OpenAPI targets](https://agentgateway.dev/docs/standalone/latest/integrations/mcp/servers/openapi/), [routing-based MCP configuration](https://agentgateway.dev/docs/standalone/latest/documentation/mcp/configuration-modes/), and [gateway listen address](https://agentgateway.dev/docs/standalone/latest/documentation/configuration/gateways/#choose-a-listen-address). The standalone binary used for the local qualification is pinned to v1.8.1 and was checksum-verified against its upstream release checksum (`90351959e1d9ebf8f78eec915ea15100ef1d90eac2cbae5bb764e55aba5ce945`). `--validate-only` returned `Configuration is valid!`. Then the binary listened at `127.0.0.1:3000`; MCP `initialize` and `tools/list` each returned HTTP 200. The listed tool names were exactly `listRecipes`, `createRecipe`, `getRecipe`, `listMealPlans`, `createMealPlanEntry`, `listShoppingLists`, `createShoppingList`, and `addShoppingListItem`. Startup generated a `config.session.key` in the input YAML, so that generated value was removed and must not be committed. Repeat a live probe only against a temporary copy of this config, then discard it. The process was stopped after this local synthetic probe. The local Docker daemon was unavailable, so no container or Mealie instance was started.

## Evidence boundary

The repository contract test checks the fixture's exact operation set, bounded inputs, exclusions, loopback listener, placeholder host, fixture markers, and the still-inactive production gateway. The local `tools/list` probe is **RUNTIME** evidence for native Agentgateway fixture loading and generated tool names only. It does not prove backend authorization, user isolation, revocation, actual Mealie responses, response filtering, or deployed runtime availability; these remain **NOT_PROVEN**. The deployed Mealie `/openapi.json` was not obtained, so compatibility with its exact generated schema remains **NOT_PROVEN**.
