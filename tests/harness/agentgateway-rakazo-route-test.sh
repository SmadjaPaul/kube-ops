#!/usr/bin/env bash
# PLT-985 : contrat de l'alias `personal/rakazo` (Claude, puis MiniMax si le quota ou le budget est epuise).
#
#   bash tests/harness/agentgateway-rakazo-route-test.sh
#
# Le contrat refuse :
#   - une cle `rakazo` qui admet un autre alias, un alias admis par une autre cle, un budget absent ;
#   - une cible du repli visible des clients, un ordre autre que Claude puis MiniMax ;
#   - une bascule sur une erreur d'authentification ou une requete invalide ;
#   - une route MCP `paul-agent` qui sert les courriels, les finances ou la sante tant que le repli
#     MiniMax existe. Paperless est refuse aussi : il peut porter des documents de ces trois domaines.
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
  $config[0] as $c | $c.llm as $llm
  | $llm.policies.apiKey.keys as $keys
  | [$keys[] | select(.metadata.name == "rakazo")] as $rakazo
  | ([$llm.virtualModels[]? | select(.name == "personal/rakazo")][0].routing.failover.targets // []) as $targets
  | ([$llm.models[] | select(.name == "personal/rakazo-claude")][0] // {}) as $claude
  | ([$llm.models[] | select(.name == "personal/rakazo-minimax")][0] // {}) as $minimax
  | "response.code == 400 && string(response.body).matches(\"You have reached your specified (workspace )?API usage limits|credit balance is too low\")" as $spent
  | ([$c.policies[]? | select(.name.name == "rakazo-retry")][0].policy.retry // {}) as $retry
  | check(($rakazo | length) == 1 and $rakazo[0].allowedModels == ["personal/rakazo"];
      "the rakazo key must exist once and admit personal/rakazo only"),
    check($rakazo[0].budgets[0].limit.unit == "Tokens" and $rakazo[0].budgets[0].onBudgetExceeded == "Block";
      "the rakazo key must have a blocking token budget"),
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
    check(($retry.codes | sort) == [402, 429] and $retry.condition == $spent
        and $retry.precondition == "apiKey.name == \"rakazo\"";
      "the retry must follow the eviction conditions, for the rakazo key only"),
    ( if ($targets | any(.model == "personal/rakazo-minimax")) then
        $mcp[0].binds[].listeners[].routes[] | select(.name == "paul-agent") | .backends[].mcp.targets[]
        | select("\(.name) \(.mcp.host)" | test("mail|imap|sure|invoice|bank|sparky|wellness|health|paperless"; "i"))
        | "the MCP route paul-agent serves \(.name) while a MiniMax fallback exists"
      else empty end )
' >"$work/errors.txt"

if [[ -s "$work/errors.txt" ]]; then
  echo "agentgateway personal/rakazo contract: FAIL" >&2
  sed 's/^/  - /' "$work/errors.txt" >&2
  exit 1
fi
echo "agentgateway personal/rakazo contract: PASS (Claude then MiniMax, rakazo key only, quota and budget errors only)"
