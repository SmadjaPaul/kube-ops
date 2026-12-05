#!/usr/bin/env bash
# PLT-739 : contrat de la route MiniMax-M4 de la passerelle Agentgateway.
#
#   bash tests/harness/agentgateway-m4-route-test.sh
#
# MiniMax-M4 (sorti le 03/12) est ajoute comme route explicite de la passerelle, en
# complement de `text/strong` (MiniMax-M3) et `text/fast` (MiniMax-M3.1-Flash). Le
# contrat refuse :
#
#   - une route M4 absente, dupliquee, ou routee sous un autre alias que celui declare ici ;
#   - une route M4 qui ne parle pas les deux protocoles des clients existants :
#     `completions` (OpenAI) et `messages` (Anthropic, chemin `/anthropic/v1/messages`) ;
#   - une route M4 qui n utilise pas le credential de l abonnement existant
#     (`$MINIMAX_API_KEY`, Doppler `APP_MINIMAX_TOKEN_PLAN_API_KEY`) : aucune nouvelle cle,
#     aucun achat, aucun PAYG, et aucune autre variable de credential citee par les modeles ;
#   - une route M4 admise par une autre cle que celle d Optio : ni Pi (suspendu), ni les
#     autres consommateurs, et aucun changement de modele par defaut (le dispatch et les
#     autres clients ne citent pas le nouvel alias) ;
#   - un deplacement des alias existants : `text/strong` reste MiniMax-M3, `text/fast`
#     reste MiniMax-M3.1-Flash, `code/frontier` reste claude-opus-5-5 ;
#   - une valeur de secret litterale : la cle d un modele est une reference
#     d environnement ;
#   - un catalogue FinOps sans le tarif publie de MiniMax-M4, sans sa source https ni sa
#     date de consultation.
#
# Statique : aucun reseau, aucune ecriture dans le depot, aucun port fixe.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$repo_root"

gateway="k8s/applications/platform/agentgateway/resources.yaml"
catalog="k8s/applications/platform/agentgateway/cost-catalog.yaml"
alias_name="text/strongest"
model_name="MiniMax-M4"
# Les clients qui consomment un alias de la passerelle : aucun ne doit citer le nouvel
# alias tant que la decision de routage n est pas prise (PLT-739).
consumers=(
  scripts/optio/dispatch.sh
  scripts/optio/role-envelope.mjs
  k8s/applications/ai/gpt-researcher/config.json
  k8s/bootstrap/argocd-root/personal-hindsight-application.yaml
  k8s/bootstrap/argocd-root/personal-librechat-application.yaml
)

for f in "$gateway" "$catalog"; do
  [[ -f "$f" ]] || { echo "missing $f" >&2; exit 1; }
done
command -v yq >/dev/null || { echo "yq is required" >&2; exit 1; }
command -v jq >/dev/null || { echo "jq is required" >&2; exit 1; }

work="$(mktemp -d "${TMPDIR:-/tmp}/agentgateway-m4-route.XXXXXX")"
trap 'rm -rf "$work"' EXIT

# 1. La configuration de la passerelle : les modeles routes et les cles qui les admettent.
yq -o=json eval-all '[select(.kind == "ConfigMap" and .metadata.name == "agentgateway-config")
  | .data["config.yaml"]]' "$gateway" >"$work/gateway.json"
jq -r '.[0]' "$work/gateway.json" >"$work/config.yaml"
yq -o=json '.llm.models' "$work/config.yaml" >"$work/models.json"
yq -o=json '.llm.policies.apiKey.keys' "$work/config.yaml" >"$work/keys.json"

# 2. Le catalogue FinOps.
yq -o=json '.catalog' "$catalog" >"$work/catalog.json"

jq -rn \
  --arg alias "$alias_name" \
  --arg model "$model_name" \
  --slurpfile models "$work/models.json" \
  --slurpfile keys "$work/keys.json" \
  --slurpfile catalog "$work/catalog.json" '
  def check($cond; $msg): if $cond then $msg else empty end;
  # Le nom de la variable citee par une cle de modele : jamais une valeur.
  def envvar:
    (try (. | capture("^\\$(?<v>[A-Z_][A-Z0-9_]*)$") | .v) catch null)
    // (try (. | capture("^\\$\\{(?<v>[A-Z_][A-Z0-9_]*):-\\}$") | .v) catch null);

  ($models[0]) as $models
  | ($keys[0]) as $keys
  | ($catalog[0]) as $cat
  | [ $models[] | select(.name == $alias) ] as $routed
  | [ $keys[] | select(((.allowedModels // []) | index($alias)) != null) ] as $admitted
  | [ $cat[] | select(.model == $model) ] as $tariff

  # 1. Une route M4, et elle seule.
  | [ check(($routed | length) != 1;
            "the alias \($alias) is not declared exactly once in the model list"),
      check(([ $models[] | select(.params.model == $model) | .name ] | sort) != [$alias];
            "the model \($model) is routed by another alias than \($alias)") ] +
  # 2. Les deux protocoles des clients existants, sur la meme base que les autres
  #    alias MiniMax.
  [ check(([ $routed[0].provider.custom.formats[]? | .type ] | sort) != ["completions", "messages"];
          "the alias \($alias) does not serve both the completions and the messages formats"),
    check(([ $routed[0].provider.custom.formats[]? | select(.type == "messages") | .path ] | sort) != ["/anthropic/v1/messages"];
          "the alias \($alias) does not use the Anthropic messages path of the other MiniMax routes"),
    check(($routed[0].params.baseUrl // "") != "https://api.minimax.io/v1";
          "the alias \($alias) does not use the MiniMax international base URL") ] +
  # 3. Le credential de l abonnement existant, par reference d environnement.
  [ check(($routed[0].params.apiKey // "") != "$MINIMAX_API_KEY";
          "the alias \($alias) does not reuse the existing MiniMax subscription credential"),
    check(([ $models[] | .params.apiKey | envvar ] | unique | sort) != ["ANTHROPIC_UPSTREAM_API_KEY", "MINIMAX_API_KEY"];
          "the models cite a credential variable other than the existing ones"),
    check(([ $models[] | .params.apiKey | select(test("^\\$") | not) ] | length) != 0;
          "a model carries a literal credential instead of an environment reference") ] +
  # 4. Une seule cle admet la route : celle d Optio, qui garde ses deux budgets.
  [ check(($admitted | length) != 1;
          "the alias \($alias) is admitted by \(($admitted | length)) keys, not by one"),
    check((($admitted[0] // {}).metadata.name // "") != "optio";
          "the alias \($alias) is not admitted by the optio key"),
    check(([ (($admitted[0] // {}).allowedModels // [])[] | select(. == "text/fast" or . == "text/strong" or . == "code/frontier") ] | length) != 3;
          "the optio key no longer admits the aliases it admitted before (text/fast, text/strong, code/frontier)"),
    check(([ (($admitted[0] // {}).budgets // [])[]?.name ] | sort) != ["optio-daily-tokens", "optio-daily-usd"];
          "the optio key does not keep exactly its token and USD budgets (a MiniMax model is not billed per token)") ] +
  # 5. Les alias existants ne bougent pas.
  [ check(([ $models[] | select(.name == "text/strong") | .params.model ] | sort) != ["MiniMax-M3"];
          "the alias text/strong no longer points at MiniMax-M3"),
    check(([ $models[] | select(.name == "text/fast") | .params.model ] | sort) != ["MiniMax-M3.1-Flash"];
          "the alias text/fast no longer points at MiniMax-M3.1-Flash"),
    check(([ $models[] | select(.name == "code/frontier") | .params.model ] | sort) != ["claude-opus-5-5"];
          "the alias code/frontier no longer points at claude-opus-5-5") ] +
  # 6. Le catalogue FinOps porte le tarif publie de MiniMax-M4.
  [ check(($tariff | length) != 1;
          "the catalogue has no tariff for the model \($model)"),
    check(($tariff[0].usd_per_million_tokens.input // "") != "0.80";
          "the input rate of \($model) is not the published 0.80 USD/M"),
    check(($tariff[0].usd_per_million_tokens.output // "") != "3.10";
          "the output rate of \($model) is not the published 3.10 USD/M"),
    check(($tariff[0].usd_per_million_tokens.cache_read // "") != "0.05";
          "the cache read rate of \($model) is not the published 0.05 USD/M"),
    check((($tariff[0].aliases // []) | index($alias)) == null;
          "the tariff of \($model) does not declare the alias \($alias)"),
    check((($tariff[0].source.url // "") | test("^https://")) | not;
          "the tariff of \($model) has no https source"),
    check((($tariff[0].source.retrieved // "") | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}$")) | not;
          "the tariff of \($model) has no retrieval date") ]
  |sort | unique | .[]
' >"$work/errors.txt"

# 7. Aucun changement de modele par defaut : les clients qui consomment un alias ne
#    citent pas le nouvel alias.
for consumer in "${consumers[@]}"; do
  [[ -f "$consumer" ]] || { echo "missing $consumer" >&2; exit 1; }
  if grep -qF "$alias_name" "$consumer"; then
    echo "the consumer $consumer cites the alias $alias_name: the default model of a consumer changed" >>"$work/errors.txt"
  fi
done

if [[ -s "$work/errors.txt" ]]; then
  echo "agentgateway M4 route contract: FAIL" >&2
  sed 's/^/  - /' "$work/errors.txt" >&2
  exit 1
fi

echo "agentgateway M4 route contract: PASS (route $alias_name -> $model_name, existing subscription credential, no default moved)"
