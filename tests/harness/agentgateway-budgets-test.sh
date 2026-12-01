#!/usr/bin/env bash
# PLT-607 : contrat des budgets en dollars de la passerelle Agentgateway.
#
#   bash tests/harness/agentgateway-budgets-test.sh
#
# Plafond PAYG validé par Paul (PLT-607) : 10 EUR TTC par mois. Conversion prudente en USD hors
# taxes : 10 / 1,20 (TVA) / 1,03 (frais de change) x 1,05 (EUR/USD bas) = 8,49 USD.
#
# Agentgateway v1.6.0 n'a que des fenêtres fixes alignées sur l'epoch Unix (`24h` = jour UTC,
# `7d` = jeudi 00:00 UTC) : aucune fenêtre au mois calendaire. Un mois de 31 jours à Paris
# (744 h) touche au plus ceil(744 h / fenêtre) + 1 fenêtres. Borne nominale d'une clé :
# min sur ses budgets USD `Block` de (fenêtres touchées x montant). Elle ignore les requêtes en
# vol au moment du déclenchement (débit après la réponse) : ce n'est pas un plafond strict, la
# limite de la Console Anthropic l'est.
#
# Le test refuse :
#   - aucun modèle payant ou aucune clé qui en autorise un (le contrat ne vérifierait rien). Un
#     modèle est gratuit seulement si son fournisseur est `custom` ET son URL de base un hôte
#     d'abonnement listé (MiniMax Token Plan) ; tout autre alias, Anthropic compris, est payant ;
#   - une clé qui autorise un modèle payant sans budget USD `Block`. Une clé sans `allowedModels`
#     autorise tout, un motif (`*`, `code/*`) compte s'il couvre un modèle payant ;
#   - une fenêtre de budget USD dont la durée n'est pas reconnue (formes admises : `24h`, `7d`,
#     `604800s`, `7d0h`) ;
#   - un budget USD `Block` de plus de 24 h sur une clé partagée, c'est-à-dire qui autorise aussi un
#     autre modèle et dont le nom ne finit pas par `-frontier` : son déclenchement bloquerait la
#     factory plus d'un jour UTC. Une clé `*-frontier` (PLT-607) ne sert qu'aux tâches qui demandent
#     le modèle payé, son blocage ne touche qu'elles ;
#   - une somme des bornes nominales supérieure à 8,49 USD.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$repo_root"

gateway="k8s/applications/platform/agentgateway/resources.yaml"
[[ -f "$gateway" ]] || { echo "missing $gateway" >&2; exit 1; }
command -v yq >/dev/null || { echo "yq is required" >&2; exit 1; }
command -v jq >/dev/null || { echo "jq is required" >&2; exit 1; }

ceiling_usd="8.49"
month_hours=744

work="$(mktemp -d "${TMPDIR:-/tmp}/agentgateway-budgets.XXXXXX")"
trap 'rm -rf "$work"' EXIT

yq -o=json eval-all '[select(.kind == "ConfigMap" and .metadata.name == "agentgateway-config")
  | .data["config.yaml"]]' "$gateway" | jq -r '.[0]' >"$work/config.yaml"
yq -o=json '.llm.policies.apiKey.keys' "$work/config.yaml" >"$work/keys.json"
# Modèles payés à l'usage : tout alias, sauf un fournisseur `custom` dont l'URL de base est un hôte
# d'abonnement de la liste ci-dessous (MiniMax Token Plan). Un fournisseur intégré (anthropic, openai,
# ...) ou un `custom` pointé vers un autre hôte (Anthropic compris) est donc payant d'office.
subscription_hosts='["api.minimax.io"]'
yq -o=json '.llm.models' "$work/config.yaml" | jq --argjson subs "$subscription_hosts" '
  [ .[] | select(
      ((.provider | type) == "object" and (.provider | has("custom"))
       and ((first((.params.baseUrl // "") | capture("^https://(?<h>[^/:]+)(:443)?(/|$)") | .h) // "")
            as $h | ($subs | index($h)) != null)) | not)
    | .name ]' >"$work/paid.json"

jq -r \
  --slurpfile paidset "$work/paid.json" \
  --argjson ceiling "$ceiling_usd" \
  --argjson month "$month_hours" '
  # Durée Agentgateway : une suite de <entier><unité>, unités d h m s ms ("24h", "7d", "604800s",
  # "7d0h"). Toute autre forme rend null : le test échoue au lieu de deviner.
  def hours:
    if type != "string" then null
    else [scan("([0-9]+)(ms|d|h|m|s)")] as $p
      | if ($p | length) == 0 or ($p | map(.[0] + .[1]) | join("")) != . then null
        else [$p[] | (.[0] | tonumber) * ({"d": 24, "h": 1, "m": (1 / 60), "s": (1 / 3600),
                                            "ms": (1 / 3600000)}[.[1]])] | add end end;
  def ceil_: if . == floor then . else floor + 1 end;
  # Motif de allowedModels (glob `*`) vers une expression régulière ancrée.
  def glob_re: "^" + (gsub("(?<c>[.+?^${}()|\\[\\]\\\\])"; "\\\(.c)") | gsub("\\*"; ".*")) + "$";
  def allows($m): (.allowedModels // null) as $a
    | if $a == null then true else any($a[]; . as $g | $m | test($g | glob_re)) end;
  ($paidset[0]) as $paid_models
  | ($paid_models | join(",")) as $paid
  | [ .[] | select(. as $k | any($paid_models[]; . as $m | $k | allows($m)))
    | . as $k
    | [ (.budgets // [])[] | select(.limit.unit == "USD" and .onBudgetExceeded == "Block") ] as $usd
    | { name: ($k.metadata.name // "?"),
        shared: ((($k.metadata.name // "") | endswith("-frontier") | not)
                 and (($k.allowedModels // null) == null
                      or ($k.allowedModels | any(. as $g | ($paid_models | index($g)) == null)))),
        usd: [ $usd[] | { name, amount: .limit.amount, rolling: .window.rolling,
                          hours: (.window.rolling | hours) } ] }
    | . + { bound: ([ .usd[] | select(.hours != null)
                      | (($month / .hours) | ceil_ + 1) * .amount ] | min) } ] as $keys
  | ( if ($paid_models | length) == 0 then "FAIL reason=no_paid_model" else empty end ),
    ( if ($keys | length) == 0 then "FAIL reason=no_paid_key models=\($paid)" else empty end ),
    ( $keys[] | select(.usd | length == 0) | "FAIL reason=no_usd_block_budget key=\(.name)" ),
    ( $keys[] | .name as $n | .usd[] | select(.hours == null)
      | "FAIL reason=unrecognized_window key=\($n) budget=\(.name) rolling=\(.rolling)" ),
    ( $keys[] | select(.shared) | .name as $n | .usd[] | select(.hours != null and .hours > 24)
      | "FAIL reason=shared_key_window_over_24h key=\($n) budget=\(.name) hours=\(.hours)" ),
    ( ([ $keys[] | .bound // 0 ] | add // 0) as $total
      | if $total > $ceiling
        then "FAIL reason=nominal_month_over_ceiling total_usd=\($total) ceiling_usd=\($ceiling)"
        else "OK nominal_month_usd=\($total) ceiling_usd=\($ceiling) keys=\([ $keys[] | .name ] | join(","))"
        end )
' "$work/keys.json" >"$work/result.txt"

cat "$work/result.txt"
if grep -q '^FAIL' "$work/result.txt"; then
  echo "agentgateway budgets contract: FAIL" >&2
  exit 1
fi
echo "agentgateway budgets contract: PASS"
