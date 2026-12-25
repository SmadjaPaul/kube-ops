#!/usr/bin/env bash
# PLT-739 : contrat de la route MiniMax-M4 de la passerelle Agentgateway.
#
#   bash tests/harness/agentgateway-m4-route-test.sh
#
# MiniMax-M4 (sorti le 03/12) est ajoute comme route explicite de la passerelle, en
# complement de `text/fast` (MiniMax-M3.1-Flash). Le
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
#   - (PLT-909) un alias worker `code/strong` hors M4, servi autrement qu en `completions`, ou
#     admis par une autre cle qu `optio-pi` (seul usage de M4 par Pi) ;
#   - (PLT-768) un alias de revue `review/default` absent, hors M4, servi autrement qu en
#     `completions`, avec un repli, ou admis par une autre cle que `review-gate` ; une cle
#     `review-gate` qui admet autre chose que text/strong et review/default, ou dont le budget change ;
#   - (PLT-903) un alias de revue cite par un client autre que la porte de revue (son code et son
#     CronJob), ou absent de la porte : la porte doit demander l alias de revue ;
#   - un deplacement des alias existants : `text/strong` reste MiniMax-M4 (PLT-1101), `text/fast`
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
tenant_registry="k8s/optional/hermes-personal/tenants.json"
alias_name="text/strongest"
personal_alias="personal/default"
review_alias="review/default"
engineering_alias="engineering/default"
chat_alias="chat/strong"
# PLT-909 : alias worker des tickets difficiles, admis par la seule cle optio-pi.
code_alias="code/strong"
model_name="MiniMax-M4"
personal_budget="$(jq -r '.[] | select(.id == "t-6e91c2a8") | .dailyTokenBudget' "$tenant_registry")"
[[ "$personal_budget" =~ ^[0-9]+$ ]] || { echo "Hermes tenant token budget is missing or invalid" >&2; exit 1; }
# Les clients qui consomment un alias de la passerelle : aucun ne doit citer le nouvel
# alias tant que la decision de routage n est pas prise (PLT-739).
# PLT-903 : la porte de revue est le seul client qui cite l alias de revue (MiniMax-M4) :
# son code et son CronJob. Ni l alias Factory ni l alias Personal, jamais.
consumers=(
  scripts/optio/dispatch.sh
  scripts/optio/role-envelope.mjs
  scripts/optio/factory-review-gate.mjs
  k8s/applications/ai/gpt-researcher/config.json
  k8s/bootstrap/argocd-root/personal-hindsight-application.yaml
  k8s/bootstrap/argocd-root/personal-librechat-application.yaml
)
gate_consumers=(
  scripts/optio/factory-review-run.mjs
  k8s/optional/factory-review/gate-cronjob.yaml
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
  --arg personal_alias "$personal_alias" \
  --arg review_alias "$review_alias" \
  --arg engineering_alias "$engineering_alias" \
  --arg chat_alias "$chat_alias" --arg code_alias "$code_alias" \
  --arg model "$model_name" \
  --argjson personal_budget "$personal_budget" \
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
  | [ $models[] | select(.params.model == $model) ] as $routed
  | [ $keys[] | select(((.allowedModels // []) | index($personal_alias)) != null) ] as $personal_admitted
  | [ $cat[] | select(.model == $model) ] as $tariff

  # 1. The existing Factory alias stays; one Personal alias and one review alias are added.
  | [ check(([ $routed[] | .name ] | sort) != ([$alias, $personal_alias, $review_alias, $engineering_alias, $chat_alias, $code_alias, "personal/rakazo-minimax", "personal/famille", "text/research", "text/strong"] | sort);
            "MiniMax-M4 must be exposed only as the Factory, Personal, review, Engineering, chat, code, research and strong aliases, and the fallback target of personal/rakazo"),
      check(([ $keys[] | select(((.allowedModels // []) | index($code_alias)) != null) | .metadata.name ]) != ["optio-pi"];
            "the worker alias \($code_alias) must be admitted only by the optio-pi key"),
      check(([ $routed[] | select(.name == $code_alias) | .provider.custom.formats[]? | .type ]) != ["completions"];
            "the worker alias \($code_alias) does not serve OpenAI completions only"),
      check(([ $keys[] | select(((.allowedModels // []) | index($chat_alias)) != null) | .metadata.name ]) != ["librechat"];
            "the chat alias \($chat_alias) must be admitted only by the librechat key"),
      check(([ $models[] | select(.name == $alias and .params.model == $model) ] | length) != 1;
            "the existing alias \($alias) no longer points at \($model)"),
      check(([ $models[] | select(.name == $personal_alias and .params.model == $model) ] | length) != 1;
            "the Personal alias \($personal_alias) does not point at \($model)") ] +
  # 2. Les deux protocoles des clients existants, sur la meme base que les autres
  #    alias MiniMax.
  [ check(([ $routed[] | select(.name == $alias) | .provider.custom.formats[]? | .type ] | sort) != ["completions", "messages"];
          "the alias \($alias) does not serve both the completions and the messages formats"),
    check(([ $routed[] | select(.name == $personal_alias) | .provider.custom.formats[]? | .type ] | sort) != ["completions"];
          "the Personal alias \($personal_alias) does not serve OpenAI completions for Hermes"),
    check(([ $routed[] | select(.name == $alias) | .provider.custom.formats[]? | select(.type == "messages") | .path ] | sort) != ["/anthropic/v1/messages"];
          "the alias \($alias) does not use the Anthropic messages path of the other MiniMax routes"),
    check(([ $routed[] | select(.name == $alias or .name == $personal_alias) | .params.baseUrl ] | unique) != ["https://api.minimax.io/v1"];
          "the alias \($alias) does not use the MiniMax international base URL") ] +
  # 3. Le credential de l abonnement existant, par reference d environnement.
  [ check(([ $routed[] | select(.name == $alias or .name == $personal_alias) | .params.apiKey ] | unique) != ["$MINIMAX_API_KEY"];
          "the M4 aliases do not reuse the existing MiniMax subscription credential"),
    check(([ $models[] | .params.apiKey | envvar ] | unique | sort) != ["ANTHROPIC_UPSTREAM_API_KEY", "MINIMAX_API_KEY"];
          "the models cite a credential variable other than the existing ones"),
    check(([ $models[] | .params.apiKey | select(test("^\\$") | not) ] | length) != 0;
          "a model carries a literal credential instead of an environment reference") ] +
  # 4. Only Optio admits the Factory alias; only the Personal tenant key admits personal/default.
  [ check(([ $keys[] | select(((.allowedModels // []) | index($alias)) != null) | .metadata.name ] | sort) != ["optio"];
          "the Factory alias \($alias) is no longer admitted only by the optio key"),
    check(([ $keys[] | select(((.allowedModels // []) | index($personal_alias)) != null) | .metadata.name ] | sort) != ["hermes-personal-t-6e91c2a8"];
          "the Personal alias is not restricted to the first tenant key"),
    check((($personal_admitted[0] // {}).metadata.name // "") != "hermes-personal-t-6e91c2a8";
          "the alias \($personal_alias) is not admitted by its dedicated Hermes key"),
    check(([ (($personal_admitted[0] // {}).allowedModels // [])[] ] | sort) != [$personal_alias];
          "the Hermes key admits models beyond personal/default"),
    check(([ (($personal_admitted[0] // {}).budgets // [])[] | select(.name == "hermes-personal-t-6e91c2a8-daily-tokens" and .onBudgetExceeded == "Block" and .window.rolling == "24h" and .limit.unit == "Tokens" and .limit.amount == $personal_budget) ] | length) != 1;
          "the Hermes key budget does not match dailyTokenBudget in the tenant registry"),
    check(([ $keys[] | select(.metadata.name == "optio") | .allowedModels[] ] | sort) != ["text/fast", "text/strong", "text/strongest"];
          "the optio key does not admit exactly text/fast, text/strong and text/strongest (no paid alias)"),
    check(([ $keys[] | select(.metadata.name == "optio") | .budgets[]?.name ] | sort) != ["optio-daily-tokens", "optio-daily-usd"];
          "the optio key does not keep exactly its token and USD budgets (a MiniMax model is not billed per token)") ] +
  # PLT-746: Engineering has a single subscription route, dedicated key and blocking cap.
  [ check([ $models[] | select(.name == $engineering_alias) ] != [{
            name: $engineering_alias, provider: {custom: {formats: [{type: "completions"}]}},
            params: {baseUrl: "https://api.minimax.io/v1", model: $model, apiKey: "$MINIMAX_API_KEY"}}];
          "Engineering alias must be a single subscription route"),
    check(([ $keys[] | select(((.allowedModels // []) | index($engineering_alias)) != null) | .metadata.name ]) != ["hermes-engineering"];
          "Engineering alias must be admitted only by its dedicated key"),
    check(([ $keys[] | select(.metadata.name == "hermes-engineering") | .allowedModels ]) != [[$engineering_alias]];
          "Engineering key must not admit other routes"),
    check(([ $keys[] | select(.metadata.name == "hermes-engineering") | .budgets[] ]) != [{
            name: "hermes-engineering-daily-tokens", limit: {unit: "Tokens", amount: 50000000},
            window: {rolling: "24h"}, onBudgetExceeded: "Block"}];
          "Engineering cap must block at 50M tokens per fixed UTC day") ] +
  # PLT-768: the review alias is one exact route, without any fallback, for the review-gate key only.
  [ check([ $models[] | select(.name == $review_alias) ] != [{
            name: $review_alias, provider: {custom: {formats: [{type: "completions"}]}},
            params: {baseUrl: "https://api.minimax.io/v1", model: $model, apiKey: "$MINIMAX_API_KEY"}}];
          "the review alias \($review_alias) is not the single completions route to \($model), without fallback"),
    check(([ $keys[] | select(((.allowedModels // []) | index($review_alias)) != null) | .metadata.name ]) != ["review-gate"];
          "the review alias is not admitted by the review-gate key only"),
    check(([ $keys[] | select(.metadata.name == "review-gate") | (.allowedModels | sort) ]) != [[$review_alias, "text/strong"]];
          "the review-gate key does not admit exactly text/strong and \($review_alias)"),
    check(([ $keys[] | select(.metadata.name == "review-gate") | .budgets[] ]) != [{
            name: "review-gate-daily-tokens", limit: {unit: "Tokens", amount: 10000000},
            window: {rolling: "24h"}, onBudgetExceeded: "Block"}];
          "the review-gate key budget changed") ] +
  # 5. Les alias existants ne bougent pas.
  [ check(([ $models[] | select(.name == "text/strong") | .params.model ] | sort) != ["MiniMax-M4"];
          "the alias text/strong no longer points at MiniMax-M4"),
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
    check((($tariff[0].aliases // []) | index($review_alias)) == null;
          "the tariff of \($model) does not declare the alias \($review_alias)"),
    check((($tariff[0].source.url // "") | test("^https://")) | not;
          "the tariff of \($model) has no https source"),
    check((($tariff[0].source.retrieved // "") | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}$")) | not;
          "the tariff of \($model) has no retrieval date") ]
  |sort | unique | .[]
' >"$work/errors.txt"

  # 7. The Personal default is used only by the Hermes tenant configuration.
for consumer in "${consumers[@]}"; do
  [[ -f "$consumer" ]] || { echo "missing $consumer" >&2; exit 1; }
  for alias in "$alias_name" "$personal_alias" "$review_alias"; do
    if grep -qF "$alias" "$consumer"; then
      echo "the consumer $consumer cites the alias $alias: the default model of a consumer changed" >>"$work/errors.txt"
    fi
  done
done
# PLT-903 : la porte cite l alias de revue, elle seule, et rien d autre.
for consumer in "${gate_consumers[@]}"; do
  [[ -f "$consumer" ]] || { echo "missing $consumer" >&2; exit 1; }
  for alias in "$alias_name" "$personal_alias"; do
    if grep -qF "$alias" "$consumer"; then
      echo "the gate $consumer cites the alias $alias: only the review alias belongs to the gate" >>"$work/errors.txt"
    fi
  done
  grep -qF "$review_alias" "$consumer" ||
    echo "the gate $consumer does not cite the review alias $review_alias: the gate would not ask for it" >>"$work/errors.txt"
done

if ! grep -qF "$personal_alias" k8s/optional/hermes-personal/applicationset.template.json; then
  echo "the Hermes tenant template does not request $personal_alias" >>"$work/errors.txt"
fi

if [[ -s "$work/errors.txt" ]]; then
  echo "agentgateway M4 route contract: FAIL" >&2
  sed 's/^/  - /' "$work/errors.txt" >&2
  exit 1
fi

echo "agentgateway M4 route contract: PASS ($alias_name + $personal_alias + $review_alias -> $model_name; separate Hermes key/budget; review alias for review-gate only; Factory defaults unchanged)"
