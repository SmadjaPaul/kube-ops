#!/usr/bin/env bash
# PLT-909 : contrat de la route `code/standard` (DeepSeek V4.1 Flash, abonnement MiniMax).
#
#   bash tests/harness/agentgateway-code-standard-route-test.sh
#
# Le contrat refuse :
#   - une route absente, dupliquee, ou qui ne sert pas `DeepSeek-Flash` (identifiant de l API
#     MiniMax, pas `deepseek-flash` de l API directe DeepSeek) ;
#   - une route hors de l endpoint OpenAI-compatible documente (format `completions` seul,
#     aucun `messages` : la page Anthropic-compatible ne liste pas ce modele), ou qui n a pas
#     le credential et la baseUrl des autres routes MiniMax, ou un secret litteral ;
#   - un alias admis par une autre cle que `optio-pi` (le worker Pi), ou un changement des
#     alias existants de cette cle (text/strong seul avant, plus code/standard) ou de son budget ;
#   - un alias admis sans repli : aucun modele par defaut ne change.
# Le tarif est verifie par agentgateway-cost-catalog-test.sh.
#
# Statique : aucun reseau, aucune ecriture dans le depot.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$repo_root"

gateway="k8s/applications/platform/agentgateway/resources.yaml"
alias_name="code/standard"
command -v yq >/dev/null || { echo "yq is required" >&2; exit 1; }
command -v jq >/dev/null || { echo "jq is required" >&2; exit 1; }
work="$(mktemp -d "${TMPDIR:-/tmp}/agentgateway-code-standard.XXXXXX")"
trap 'rm -rf "$work"' EXIT

yq -o=json eval-all '[select(.kind == "ConfigMap" and .metadata.name == "agentgateway-config")
  | .data["config.yaml"]] | .[0]' "$gateway" | jq -r '.' >"$work/config.yaml"
yq -o=json '.llm' "$work/config.yaml" >"$work/llm.json"

errors=()
fail() { errors+=("$1"); }

[[ "$(jq --arg a "$alias_name" '[.models[] | select(.name == $a)] | length' "$work/llm.json")" == 1 ]] \
  || fail "$alias_name must be routed exactly once"
route="$(jq -c --arg a "$alias_name" '.models[] | select(.name == $a)' "$work/llm.json")"
[[ "$(jq -r '.params.model' <<<"$route")" == "DeepSeek-Flash" ]] || fail "$alias_name must serve DeepSeek-Flash"
[[ "$(jq -r '.params.baseUrl' <<<"$route")" == "https://api.minimax.io/v1" ]] || fail "$alias_name must use the MiniMax base URL"
[[ "$(jq -r '.params.apiKey' <<<"$route")" == '$MINIMAX_API_KEY' ]] || fail "$alias_name must use the existing \$MINIMAX_API_KEY reference"
[[ "$(jq -c '[.provider.custom.formats[].type]' <<<"$route")" == '["completions"]' ]] || fail "$alias_name must serve the completions format only"
[[ "$(jq -r '.provider | has("fallback") or (.custom | has("fallback"))' <<<"$route")" == "false" ]] || fail "$alias_name must have no fallback"

admitted="$(jq -r --arg a "$alias_name" '[.policies.apiKey.keys[] | select(.allowedModels | index($a)) | .metadata.name] | join(",")' "$work/llm.json")"
[[ "$admitted" == "optio-pi" ]] || fail "$alias_name must be admitted by optio-pi only (found: ${admitted:-none})"
[[ "$(jq -c '.policies.apiKey.keys[] | select(.metadata.name == "optio-pi") | .allowedModels' "$work/llm.json")" == '["text/strong","code/standard","code/strong"]' ]] \
  || fail "optio-pi must admit exactly text/strong, code/standard and code/strong"
[[ "$(jq -r '.policies.apiKey.keys[] | select(.metadata.name == "optio-pi") | .budgets[0].limit.amount' "$work/llm.json")" == 80000000 ]] \
  || fail "optio-pi token budget must stay unchanged"
[[ "$(jq -r '.models[] | select(.name == "text/strong") | .params.model' "$work/llm.json")" == MiniMax-M3 ]] || fail "text/strong must stay MiniMax-M3"

if ((${#errors[@]})); then
  echo "agentgateway code/standard route contract: FAIL" >&2
  printf '  - %s\n' "${errors[@]}" >&2
  exit 1
fi
# LibreChat reaches the same model through its own alias: code/standard stays a worker alias.
[[ "$(jq -r '[.policies.apiKey.keys[] | select(.allowedModels | index("chat/fast")) | .metadata.name] | join(",")' "$work/llm.json")" == "librechat" ]] \
  || { echo "agentgateway code/standard route contract: FAIL - chat/fast must be admitted by librechat only" >&2; exit 1; }
echo "agentgateway code/standard route contract: PASS (code/standard -> DeepSeek-Flash, completions, optio-pi only, defaults unchanged)"
