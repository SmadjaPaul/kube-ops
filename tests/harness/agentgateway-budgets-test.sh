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
#   - une clé qui autorise `code/frontier` (seul modèle payé à l'usage) sans budget USD `Block` ;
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

paid_model="code/frontier"
ceiling_usd="8.49"
month_hours=744

work="$(mktemp -d "${TMPDIR:-/tmp}/agentgateway-budgets.XXXXXX")"
trap 'rm -rf "$work"' EXIT

yq -o=json eval-all '[select(.kind == "ConfigMap" and .metadata.name == "agentgateway-config")
  | .data["config.yaml"]]' "$gateway" | jq -r '.[0]' >"$work/config.yaml"
yq -o=json '.llm.policies.apiKey.keys' "$work/config.yaml" >"$work/keys.json"

jq -r \
  --arg paid "$paid_model" \
  --argjson ceiling "$ceiling_usd" \
  --argjson month "$month_hours" '
  def hours:
    capture("^(?<n>[0-9]+)(?<u>[hdm])$") as $c
    | ($c.n | tonumber) * (if $c.u == "d" then 24 elif $c.u == "h" then 1 else 1 / 60 end);
  def ceil_: if . == floor then . else floor + 1 end;
  [ .[] | select((.allowedModels // []) | index($paid))
    | . as $k
    | [ (.budgets // [])[] | select(.limit.unit == "USD" and .onBudgetExceeded == "Block") ] as $usd
    | { name: $k.metadata.name,
        shared: ((($k.metadata.name // "") | endswith("-frontier") | not)
                and (($k.allowedModels | map(select(. != $paid)) | length) > 0)),
        usd: [ $usd[] | { name, amount: .limit.amount, hours: (.window.rolling | hours) } ] }
    | . + { bound: ([ .usd[] | (($month / .hours) | ceil_ + 1) * .amount ] | min) } ] as $keys
  | ( $keys[] | select(.usd | length == 0) | "FAIL reason=no_usd_block_budget key=\(.name)" ),
    ( $keys[] | select(.shared) | .name as $n | .usd[] | select(.hours > 24)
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
