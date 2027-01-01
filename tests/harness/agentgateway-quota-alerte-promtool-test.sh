#!/usr/bin/env bash
# PLT-1115 : IaPersonneQuotaEleve sonne a 80 % du plafond d'une personne, pour elle seule, et jamais pour une cle de
# service. Hors ligne : promtool (PROMTOOL ou PATH) et yq.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
rules="$repo_root/k8s/infrastructure/monitoring/prometheus-stack/agentgateway-usage-rules.yaml"
promtool="${PROMTOOL:-$(command -v promtool || true)}"
fail() { echo "QUOTA_ALERTE_PROMTOOL=FAIL $*" >&2; exit 1; }
[[ -n $promtool ]] || { echo "QUOTA_ALERTE_PROMTOOL=BLOCKED promtool absent" >&2; exit 2; }

work="$(mktemp -d "${TMPDIR:-/tmp}/quota-alerte.XXXXXX")"
trap 'rm -rf "$work"' EXIT

# Les personnes livrees sont remplacees par deux fictives, au plafond de 200 000. Sans annotations : series et labels seuls.
yq '.spec | del(.groups[].rules[].annotations)
  | .groups[0].rules = ([.groups[0].rules[] | select(.record != "api_key:agentgateway_personne_plafond:jetons")]
    | [.[0], {"record": "api_key:agentgateway_personne_plafond:jetons", "expr": "vector(200000)", "labels": {"api_key": "p-aaaaaaaaaaaa"}},
       {"record": "api_key:agentgateway_personne_plafond:jetons", "expr": "vector(200000)", "labels": {"api_key": "p-bbbbbbbbbbbb"}}] + .[1:])' \
  "$rules" >"$work/rules.yaml"

# Par pas de 5 min, 288 pas par jour : 600 = 172 800 jetons (86 %), 500 = 144 000 (72 %). Entree et sortie s'ajoutent.
cat >"$work/test.yaml" <<'YAML'
rule_files: [rules.yaml]
evaluation_interval: 5m
tests:
  - interval: 5m
    input_series:
      - {series: 'agentgateway_gen_ai_client_token_usage_sum{api_key="p-aaaaaaaaaaaa", gen_ai_token_type="input"}', values: '0+500x600'}
      - {series: 'agentgateway_gen_ai_client_token_usage_sum{api_key="p-aaaaaaaaaaaa", gen_ai_token_type="output"}', values: '0+100x600'}
      - {series: 'agentgateway_gen_ai_client_token_usage_sum{api_key="p-bbbbbbbbbbbb", gen_ai_token_type="input"}', values: '0+500x600'}
      - {series: 'agentgateway_gen_ai_client_token_usage_sum{api_key="postmill", gen_ai_token_type="input"}', values: '0+9000x600'}
    alert_rule_test:
      - alertname: IaPersonneQuotaEleve
        eval_time: 12h
        exp_alerts: []
      - alertname: IaPersonneQuotaEleve
        eval_time: 30h
        exp_alerts:
          - exp_labels: {api_key: p-aaaaaaaaaaaa, severity: warning, automation: human}
YAML

(cd "$work" && "$promtool" test rules test.yaml) || fail "IaPersonneQuotaEleve ne tire pas comme attendu"
echo "QUOTA_ALERTE_PROMTOOL=PASS"
