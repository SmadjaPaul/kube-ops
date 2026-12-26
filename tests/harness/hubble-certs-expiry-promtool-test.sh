#!/usr/bin/env bash
# L'alerte d'age des certificats Hubble : muette avant 335 jours, active apres. La serie qu'elle
# lit passe la coupe de kube-state-metrics, et elle seule parmi les kube_secret_created.
#
# Outils : yq, jq, promtool (PROMTOOL=<chemin> pour surcharger).
# Sans promtool : BLOCKED (code 2), jamais un succes silencieux.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
promtool="${PROMTOOL:-promtool}"
for tool in "$promtool" yq jq; do
  command -v "$tool" >/dev/null 2>&1 || {
    echo "HUBBLE_CERTS_PROMTOOL=BLOCKED missing_tool=$tool" >&2
    exit 2
  }
done
fail() {
  echo "HUBBLE_CERTS_PROMTOOL=FAIL $*" >&2
  exit 1
}
work="$(mktemp -d "${TMPDIR:-/tmp}/hubble-certs-promtool.XXXXXX")"
trap 'rm -rf "$work"' EXIT
root="$repo_root/k8s/infrastructure/monitoring/prometheus-stack"

grep -q 'hubble-certs-rules.yaml' "$root/kustomization.yaml" ||
  fail "la regle n'est pas une resource du root prometheus-stack"

# La serie lue existe : ni la liste de refus ni les relabelings ne la jettent.
denied="$(yq -r '."kube-state-metrics".metricDenylist[]' "$root/values.yaml")"
is_denied() {
  local re
  while IFS= read -r re; do
    if grep -qE "^($re)" <<<"$1"; then return 0; fi
  done <<<"$denied"
  return 1
}
if is_denied kube_secret_created; then fail "kube_secret_created est dans la liste de refus"; fi
for metric in kube_secret_info kube_secret_type kube_secret_labels kube_secret_owner; do
  is_denied "$metric" || fail "$metric n'est plus refusee"
done
yq -o=json '."kube-state-metrics".prometheus.monitor.metricRelabelings' "$root/values.yaml" >"$work/relabel.json"
kept() { # LABELS_JSON -> les etiquettes gardees, ou rien si la serie est jetee
  jq -c --argjson s "$1" '
    reduce .[] as $r ($s;
      if . == null then null else
        . as $l | ([($r.sourceLabels // [])[] | $l[.] // ""] | join($r.separator // ";")) as $v
        | ("^(?:" + ($r.regex // "(.*)") + ")$") as $re
        | if $r.action == "drop" then (if ($v | test($re)) then null else $l end)
          elif $r.action == "replace" then (if ($v | test($re)) then $l + {($r.targetLabel): $r.replacement} else $l end)
          elif $r.action == "labeldrop" then ($l | with_entries(select(.key | test($re) | not)))
          else error("action non simulee: " + $r.action) end
      end) | select(. != null)' "$work/relabel.json"
}
want='{"__name__":"kube_secret_created","namespace":"kube-system","secret":"hubble-server-certs"}'
[[ "$(kept "$want")" == "$want" ]] || fail "la serie lue par la regle ne passe pas la coupe"
for other in '"kube-system","secret":"cilium-ca"' '"authentik","secret":"hubble-server-certs"'; do
  [[ -z "$(kept "{\"__name__\":\"kube_secret_created\",\"namespace\":$other}")" ]] ||
    fail "une autre serie kube_secret_created passe : $other"
done

yq 'select(.metadata.name == "hubble-certs-expiry") | .spec | del(.groups[].rules[].annotations)' \
  "$root/hubble-certs-rules.yaml" >"$work/hubble.rules.yaml"
cat >"$work/hubble.test.yaml" <<'YAML'
rule_files:
  - hubble.rules.yaml
evaluation_interval: 5m
tests:
  # L'horloge de promtool part de 0 : la date de creation negative donne l'age du Secret.
  - name: a-334-jours
    interval: 5m
    input_series:
      - series: 'kube_secret_created{namespace="kube-system",secret="hubble-server-certs"}'
        values: '-28857600x24'
    alert_rule_test:
      - eval_time: 2h
        alertname: HubbleCertificatesExpiring
        exp_alerts: []
  - name: a-336-jours
    interval: 5m
    input_series:
      - series: 'kube_secret_created{namespace="kube-system",secret="hubble-server-certs"}'
        values: '-29030400x24'
    alert_rule_test:
      - eval_time: 2h
        alertname: HubbleCertificatesExpiring
        exp_alerts:
          - exp_labels:
              severity: warning
              automation: human
              namespace: kube-system
              secret: hubble-server-certs
YAML
(cd "$work" && "$promtool" test rules hubble.test.yaml) || fail "la regle ne tire pas comme attendu"

# Cas negatif : un seuil au-dela de l'echeance doit faire echouer le meme test.
yq -i '.groups[0].rules[0].expr |= sub("335 \* 86400", "400 * 86400")' "$work/hubble.rules.yaml"
grep -q '400 \* 86400' "$work/hubble.rules.yaml" || fail "self-test : mutation non appliquee"
if (cd "$work" && "$promtool" test rules hubble.test.yaml) >"$work/negative.log" 2>&1; then
  fail "self-test : un seuil trop tardif a ete accepte"
fi
echo "HUBBLE_CERTS_PROMTOOL=PASS"
