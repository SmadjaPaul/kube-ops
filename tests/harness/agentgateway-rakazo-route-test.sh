#!/usr/bin/env bash
# PLT-985 : contrat de l'alias `personal/rakazo` (Claude, puis MiniMax si le quota ou le budget est epuise).
#
#   bash tests/harness/agentgateway-rakazo-route-test.sh
#
# Le contrat refuse :
#   - une cle `rakazo` qui admet un autre alias, un alias admis par une autre cle, un budget absent ;
#   - une cible du repli visible des clients, un ordre autre que Claude puis MiniMax ;
#   - une bascule sur une erreur d'authentification ou une requete invalide ;
#   - une politique commune qui lit le corps des reponses : elle retiendrait le flux de toutes les cles ;
#   - toute cible MCP hors de la liste relue de l'agent personnel, quel que soit le nom de la route. Seules
#     les routes des autres agents, listees plus bas, y echappent ; une nouvelle s'y ajoute apres relecture.
# La bascule elle-meme s'essaie avec scripts/agentgateway-failover-drill.sh.
#
# Statique : aucun reseau, aucune ecriture dans le depot.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."

gateway="k8s/applications/platform/agentgateway/resources.yaml"
mcp="${MCP_CONFIG:-k8s/applications/platform/mcp-gateway/config.yaml}"
work="$(mktemp -d "${TMPDIR:-/tmp}/agentgateway-rakazo.XXXXXX")"
trap 'rm -rf "$work"' EXIT

yq 'select(.kind == "ConfigMap" and .metadata.name == "agentgateway-config") | .data["config.yaml"]' "$gateway" \
  | yq -o=json '.' >"$work/config.json"
yq -o=json 'explode(.)' "$mcp" >"$work/mcp.json"

jq -rn --slurpfile config "$work/config.json" --slurpfile mcp "$work/mcp.json" '
  def check($ok; $msg): if $ok then empty else $msg end;
  # Routes of the other agents, each with its own identity. The only other route is paul-agent, held to the allowlist.
  ["paul-claude-code", "paul-hermes", "optio", "claude-cloud", "engineering"] as $others
  # Upstreams of the personal agent (D-2026-12-23-05): no platform upstream.
  | [["ha", "http://10.0.20.60:8123/api/mcp/assist"],
     ["sf", "http://sparkyfitness-server.wellness.svc.cluster.local:3010/mcp"],
     ["pl", "http://paperless-mcp.paperless.svc.cluster.local:3000/mcp"],
     ["bookorbit", "http://bookorbit-mcp.media.svc.cluster.local:8000/mcp"],
     ["calendar", "http://calendar-mcp.mcp-gateway.svc.cluster.local:3000/mcp"],
     ["romm", "http://romm-mcp.romm.svc.cluster.local:8000/mcp"],
     ["immich", "http://immich-mcp.immich.svc.cluster.local:3000/mcp"]] as $personal
  | $config[0] as $c | $c.llm as $llm
  | $llm.policies.apiKey.keys as $keys
  | [$keys[] | select(.metadata.name == "rakazo")] as $rakazo
  | ([$llm.virtualModels[]? | select(.name == "personal/rakazo")][0].routing.failover.targets // []) as $targets
  | ([$llm.models[] | select(.name == "personal/rakazo-claude")][0] // {}) as $claude
  | ([$llm.models[] | select(.name == "personal/rakazo-minimax")][0] // {}) as $minimax
  | "response.code == 400 && string(response.body).matches(\"You have reached your specified (workspace )?API usage limits|credit balance is too low\")" as $spent
  | ([$c.policies[]? | select(.name.name == "rakazo-retry")][0].policy.retry // {}) as $retry
  | check(($rakazo | length) == 1 and $rakazo[0].allowedModels == ["personal/rakazo"];
      "the rakazo key must exist once and admit personal/rakazo only"),
    check(($rakazo[0].budgets | map(del(.name))) == [{limit: {unit: "Tokens", amount: 5000000},
        window: {rolling: "24h"}, onBudgetExceeded: "Block"}];
      "the rakazo key must have one blocking budget of 5,000,000 tokens per rolling 24 h"),
    check([$keys[] | select((.allowedModels // []) | any(startswith("personal/rakazo"))) | .metadata.name] == ["rakazo"];
      "personal/rakazo must be admitted by the rakazo key only"),
    check(($targets | sort_by(.priority) | map(.model)) == ["personal/rakazo-claude", "personal/rakazo-minimax"]
        and ($targets | map(.priority) | unique | length) == 2;
      "personal/rakazo must try Claude first, then MiniMax"),
    check($claude.visibility == "internal" and $minimax.visibility == "internal"; "both targets must stay internal"),
    check($claude.provider == "anthropic" and $claude.params.apiKey == "${ANTHROPIC_UPSTREAM_API_KEY:-}";
      "the first target must reuse the existing Anthropic credential"),
    check($minimax.params.apiKey == "$MINIMAX_API_KEY" and $minimax.params.baseUrl == "https://api.minimax.io/v1";
      "the second target must reuse the existing MiniMax credential"),
    check((($claude.health.unhealthyExpression // "") | gsub("\\s+"; " ") | sub(" $"; ""))
        == "response.code == 429 || response.code == 402 || (\($spent))";
      "only 429, 402 and the two budget messages may evict Claude"),
    check(($retry.codes | sort) == [400, 402, 429] and ($retry | has("condition") | not)
        and $retry.precondition == "apiKey.name == \"rakazo\"";
      "the retry must use the codes 429, 402 and 400 only, for the rakazo key only"),
    check([$c.policies[]? | tostring | select(contains("response.body"))] == [];
      "a shared policy must not read the response body: it would hold back the streams of every key"),
    ( if ($targets | any(.model == "personal/rakazo-minimax")) then
        check($mcp[0] | has("mcp") | not; "MCP targets must be declared on a named route"),
        ( $mcp[0] | .. | objects | select(has("backends")) | .name as $route
        | if ($others | index($route)) != null then
            select(tostring | test("mcp-paul-agent|rakazo"; "i"))
            | "the MCP route \($route) must not admit the identity of the personal agent"
          elif $route != "paul-agent" then
            "the MCP route \($route) is not reviewed: only paul-agent may serve the personal services here"
          else
            .backends[] | if .mcp.targets then .mcp.targets[] else . end
            | select([.name, .mcp.host] as $t | $personal | index([$t]) == null)
            | "the MCP route \($route) serves \(.name // "another backend"): only the reviewed personal services are admitted"
          end )
      else empty end )
' >"$work/errors.txt"

if [[ -s "$work/errors.txt" ]]; then
  echo "agentgateway personal/rakazo contract: FAIL" >&2
  sed 's/^/  - /' "$work/errors.txt" >&2
  exit 1
fi
echo "agentgateway personal/rakazo contract: PASS (Claude then MiniMax, rakazo key only, quota and budget errors only)"
