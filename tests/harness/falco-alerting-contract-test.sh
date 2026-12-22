#!/usr/bin/env bash
# PLT-1030 : chaine Falco -> falcosidekick -> Alertmanager -> receiver du telephone, lue dans le
# rendu reel des deux charts.
#   - falcosidekick vise le Service Alertmanager rendu, en API v2, a partir de critical ;
#   - la route FalcoCritical existe, avant la route generale, et reste sous la duree des alertes ;
#   - les regles locales sont montees dans un dossier que Falco lit, trois au plus, et les
#     runners ARC sont exclus.
# Outils : kustomize, helm, yq, jq. FALCO_BIN=<chemin> et FALCO_RULES=<falco_rules.yaml> ajoutent la
# validation par le binaire Falco ; sans eux elle est annoncee NOT_TESTED, jamais PASS.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$repo_root"
# shellcheck source=scripts/lib/render-cache.sh
source scripts/lib/render-cache.sh

fail() {
  echo "FALCO_ALERTING=FAIL $*" >&2
  exit 1
}

work="$(mktemp -d "${TMPDIR:-/tmp}/falco-alerting.XXXXXX")"
trap 'rm -rf "$work"' EXIT

falco="$(render_root k8s/infrastructure/security/falco)" || fail "rendu falco impossible"
monitoring="$(render_root k8s/infrastructure/monitoring/prometheus-stack)" || fail "rendu monitoring impossible"

# Sortie falcosidekick. Le Secret rendu par le chart ne contient ici que de la configuration.
yq -o=json -I=0 'select(.kind == "Secret" and .metadata.name == "falco-falcosidekick") | .data' "$falco" |
  jq 'with_entries(select(.key | startswith("ALERTMANAGER_")) | .value |= @base64d)' >"$work/out.json"
get() { jq -r --arg key "ALERTMANAGER_$1" '.[$key] // ""' "$work/out.json"; }

service="$(yq -o=json -I=0 'select(.kind == "Service")' "$monitoring" |
  jq -rs '[.[] | select(.spec.selector["app.kubernetes.io/name"] == "alertmanager" and .spec.clusterIP != "None")
    | "http://\(.metadata.name).\(.metadata.namespace).svc.cluster.local:\(.spec.ports[] | select(.name == "http-web") | .port)"] | join(" ")')"
[[ -n "$service" && "$(get HOSTPORT)" == "$service" ]] ||
  fail "falcosidekick vise '$(get HOSTPORT)', Service rendu '$service'"
[[ "$(get ENDPOINT)" == /api/v2/alerts ]] || fail "endpoint '$(get ENDPOINT)' : l'API v1 n'existe plus"
[[ "$(get MINIMUMPRIORITY)" == critical ]] || fail "priorite minimale '$(get MINIMUMPRIORITY)'"
[[ ",$(get EXTRALABELS)," == *,alertname:FalcoCritical,* ]] || fail "label alertname absent"
runbook="$(get EXTRAANNOTATIONS)"
[[ "$runbook" == *alert-runbooks.md#falcocritical ]] || fail "runbook_url '$runbook'"
grep -q '^### FalcoCritical$' docs/operations/alert-runbooks.md || fail "runbook FalcoCritical absent"

# Route Alertmanager.
yq -o=json -I=0 'select(.kind == "Secret") | select(.data["alertmanager.yaml"]) | .data' "$monitoring" |
  jq -r '.["alertmanager.yaml"] | @base64d' | yq -o=json '.' >"$work/am.json"
jq -e '
  .route.routes as $r
  | ([$r[] | (.matchers // []) | any(test("FalcoCritical"))] | index(true)) as $falco
  | ([$r[] | (.matchers // []) == ["severity = critical"]] | index(true)) as $general
  | $falco != null and $general != null and $falco < $general
    and $r[$falco].receiver == $r[$general].receiver
    and ($r[$falco].group_by | sort) == ["alertname", "k8s_ns_name", "rule"]
    and $r[$falco].group_interval == "1h"' "$work/am.json" >/dev/null ||
  fail "route FalcoCritical absente, mal placee ou mal groupee"
# Une alerte doit vivre plus longtemps que group_interval (1 h), sinon un evenement arrive entre deux
# envois serait deja resolu au suivant.
(($(get EXPIRESAFTER) > 3600)) || fail "expireafter $(get EXPIRESAFTER) s <= group_interval"

# Regles locales : montees la ou Falco les lit.
yq -o=json -I=0 'select(.kind == "ConfigMap" and .metadata.name == "falco-rules") | .data' "$falco" |
  jq -r '.["homelab_rules.yaml"] // ""' >"$work/homelab_rules.yaml"
[[ -s "$work/homelab_rules.yaml" ]] || fail "regles locales absentes du rendu"
yq -o=json -I=0 'select(.kind == "DaemonSet" and .metadata.name == "falco") | .spec.template.spec' "$falco" |
  jq -e '([.volumes[] | select(.configMap.name == "falco-rules") | .name][0]) as $v
    | any(.containers[] | select(.name == "falco") | .volumeMounts[]; .name == $v and .mountPath == "/etc/falco/rules.d")' \
    >/dev/null || fail "ConfigMap falco-rules non montee dans /etc/falco/rules.d"
yq -o=json -I=0 'select(.kind == "ConfigMap" and .metadata.name == "falco") | .data' "$falco" |
  jq -r '.["falco.yaml"]' | yq -o=json '.rules_files' | jq -e 'index("/etc/falco/rules.d") != null' >/dev/null ||
  fail "Falco ne lit pas /etc/falco/rules.d"

yq -o=json '.' "$work/homelab_rules.yaml" >"$work/rules.json"
jq -e '[.[] | select(.rule)] | length >= 1 and length <= 3
  and all(.[]; .priority == "CRITICAL" and (.condition | test("and not arc_runner\\s*$")))' "$work/rules.json" >/dev/null ||
  fail "regles locales : 1 a 3, CRITICAL, chacune avec l'exclusion arc_runner"
jq -e '[.[] | select(.macro == "known_drop_and_execute_activities" or .macro == "known_memfd_execution_processes")
  | select(.condition | test("arc_runner"))] | length == 2' "$work/rules.json" >/dev/null ||
  fail "exclusion des runners ARC absente des regles amont"

if [[ -n "${FALCO_BIN:-}" && -n "${FALCO_RULES:-}" ]]; then
  cat >"$work/falco.yaml" <<YAML
engine: {kind: nodriver}
rules_files: []
json_output: true
load_plugins: [container]
plugins:
  - name: container
    library_path: ${FALCO_CONTAINER_PLUGIN:-/usr/share/falco/plugins/libcontainer.so}
YAML
  validate() {
    "$FALCO_BIN" -c "$work/falco.yaml" -V "$FALCO_RULES" -V "$1" 2>/dev/null |
      jq -e '.falco_load_results | length == 2 and all(.[]; .successful and (.warnings | length) == 0)' >/dev/null
  }
  validate "$work/homelab_rules.yaml" || fail "regles locales refusees par le binaire Falco"
  # Cas negatif : une priorite inconnue doit etre refusee par la meme commande.
  sed 's/priority: CRITICAL/priority: HIGH/' "$work/homelab_rules.yaml" >"$work/bad.yaml"
  if validate "$work/bad.yaml"; then fail "self-test : une regle invalide a ete acceptee"; fi
  echo "FALCO_RULES_VALIDATE=PASS"
else
  echo "FALCO_RULES_VALIDATE=NOT_TESTED reason=FALCO_BIN_or_FALCO_RULES_unset"
fi

echo "FALCO_ALERTING=PASS"
