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
#   - sur une route MCP de Rakazo, toute cible non declaree plus bas ($mine) : la route plateforme ne sert aucun
#     service personnel, la route personnelle aucun outil de plateforme (D-2026-12-23-05) ;
#   - une route MCP inconnue : une nouvelle route s'ajoute ici apres relecture ;
#   - l'identite d'un agent de Rakazo sur la route d'un autre agent, ou d'un autre domaine.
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
  # Routes of the other agents, each with its own identity. The only other routes are those of $mine, by exact name.
  ["paul-claude-code", "paul-hermes", "optio", "claude-cloud", "engineering"] as $others
  # Routes of Rakazo: OAuth client and admitted upstreams. An upstream belongs to one domain only.
  | ["ha", "http://10.0.20.60:8123/api/mcp/assist"] as $ha
  | {"paul-agent": {client: "mcp-paul-agent", targets: [$ha,
       ["sf", "http://sparkyfitness-server.wellness.svc.cluster.local:3010/mcp"],
       ["pl", "http://paperless-mcp.paperless.svc.cluster.local:3000/mcp"],
       ["bookorbit", "http://bookorbit-mcp.media.svc.cluster.local:8000/mcp"],
       ["calendar", "http://calendar-mcp.mcp-gateway.svc.cluster.local:3000/mcp"],
       ["romm", "http://romm-mcp.romm.svc.cluster.local:8000/mcp"],
       ["immich", "http://immich-mcp.immich.svc.cluster.local:3000/mcp"],
       ["mail", "http://mail-mcp.mcp-gateway.svc.cluster.local:8000/mcp"],
       ["sure", "https://sure.smadja.dev/mcp"]]},
     "plateforme-rakazo": {client: "mcp-plateforme-rakazo", targets: [
       ["linear", "https://mcp.linear.app/mcp/readonly"], ["linearwrite", "https://mcp.linear.app/mcp"],
       ["argo", "http://argocd-mcp.agent-observers.svc.cluster.local:3000/mcp"],
       ["github", "https://api.githubcopilot.com/mcp/"],
       ["ghactions", "https://api.githubcopilot.com/mcp/x/actions/readonly"],
       ["optio", "http://optio-api.optio.svc.cluster.local:4000/api/mcp"],
       ["rhdh", "http://rhdh-poc-developer-hub.rhdh-poc.svc.cluster.local:7007/api/mcp-actions/v1"],
       ["graf", "http://grafana-mcp.agent-observers.svc.cluster.local:8000/mcp"]]}} as $mine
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
    check(($rakazo[0].budgets | map(del(.name))) == [{limit: {unit: "Tokens", amount: 10000000},
        window: {rolling: "24h"}, onBudgetExceeded: "Block"}];
      "the rakazo key must have one blocking budget of 10,000,000 tokens per rolling 24 h"),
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
    check($mcp[0] | has("mcp") | not; "MCP targets must be declared on a named route"),
    ( $mcp[0] | .. | objects | select(has("backends")) | . as $r | .name as $route
    | if ($others | index($route)) != null then
        select(tostring | test("mcp-paul-agent|rakazo"; "i"))
        | "the MCP route \($route) must not admit the identity of a Rakazo agent"
      elif ($mine | has($route)) then
        check($r.policies.mcpAuthentication.audiences == [$mine[$route].client];
          "the MCP route \($route) must admit the client \($mine[$route].client) only"),
        ( .backends[] | if .mcp.targets then .mcp.targets[] else . end
        | [.name, .mcp.host] as $target
        | select($mine[$route].targets | index([$target]) == null)
        | "the MCP route \($route) serves \(.name // "another backend"): not declared for this route" )
      else "the MCP route \($route) is unknown: declare it in this test" end )
' >"$work/errors.txt"

if [[ -s "$work/errors.txt" ]]; then
  echo "agentgateway personal/rakazo contract: FAIL" >&2
  sed 's/^/  - /' "$work/errors.txt" >&2
  exit 1
fi
echo "agentgateway personal/rakazo contract: PASS (Claude then MiniMax, rakazo key only, quota and budget errors only)"
