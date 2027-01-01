#!/usr/bin/env bash
# PLT-1030 : chaine Falco -> falcosidekick -> Alertmanager -> receiver du telephone, lue dans le
# rendu reel des deux charts.
#   - falcosidekick vise le Service Alertmanager rendu, en API v2, a partir de critical ;
#   - la route FalcoCritical existe, avant la route generale, et reste sous la duree des alertes ;
#   - son receiver envoie une alerte par message, avec la regle, le namespace et le pod seulement ;
#   - la NetworkPolicy de falcosidekick suit les labels et les ports rendus ;
#   - les regles locales sont montees dans un dossier que Falco lit : trois critical au plus, et une
#     NOTICE qui gardent dans Loki l'activite connue des conteneurs et des runners.
# Outils : kustomize, helm, yq, jq. FALCO_BIN=<chemin> et FALCO_RULES=<falco_rules.yaml> ajoutent la
# validation par le binaire Falco et le declenchement de chaque regle sur une capture rejouee
# (tests/harness/falco-capture.py) ; sans eux ils sont annonces NOT_TESTED, jamais PASS.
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
  | ([$r[] | .matchers == ["alertname = FalcoCritical"]] | index(true)) as $falco
  | ([$r[] | .matchers == ["alertname = FalcoCritical", "rule = \"Drop and execute new binary in container\"", "k8s_ns_name = \"\""]] | index(true)) as $muet
  | ([$r[] | (.matchers // []) == ["severity = critical"]] | index(true)) as $general
  | ([$r[] | select((.matchers // []) | any(test("FalcoCritical")))] | length) == 2
    and $muet != null and $muet < $falco and $r[$muet].receiver == "null"
    and $falco != null and $general != null and $falco < $general
    and $r[$falco].receiver == "ntfy-falco"
    and ($r[$falco].group_by | sort) == ["alertname", "k8s_ns_name", "k8s_pod_name", "rule"]
    and $r[$falco].group_interval == "1h"' "$work/am.json" >/dev/null ||
  fail "route FalcoCritical absente, mal placee ou mal groupee"
# Receiver : meme fichier d'URL que la route generale, une alerte par message, et aucun autre champ
# d'evenement que la regle, le namespace et le pod.
jq -e '
  def hook(n): [.receivers[] | select(.name == n) | .webhook_configs[]];
  hook("ntfy-falco") as $f | hook("ntfy-critical") as $c
  | ($f | length) == 1 and ($c | length) == 1 and $f[0].url_file == $c[0].url_file
    and $f[0].max_alerts == 1 and $f[0].send_resolved == false
    and ([$f[0].payload | .. | strings | scan("(?:Labels|Annotations|CommonLabels|CommonAnnotations|GroupLabels)[.a-z0-9_]*")] | unique)
      == ["Labels.alertname", "Labels.k8s_ns_name", "Labels.k8s_pod_name", "Labels.rule", "Labels.severity"]' \
  "$work/am.json" >/dev/null || fail "receiver ntfy-falco : URL, taille ou contenu inattendu"
# PLT-1188 : avec expireafter, falcosidekick envoie endsAt sans startsAt et Alertmanager recopie
# endsAt dans startsAt (alerte datee du futur). La duree de vie vient donc de resolve_timeout, qui
# depasse group_interval (1 h) : sinon un evenement entre deux envois serait deja resolu au suivant.
[[ "$(get EXPIRESAFTER)" =~ ^0?$ ]] || fail "expireafter '$(get EXPIRESAFTER)' : startsAt serait dans le futur"
jq -e '.global.resolve_timeout == "2h"' "$work/am.json" >/dev/null ||
  fail "resolve_timeout '$(jq -r '.global.resolve_timeout' "$work/am.json")' : 2h attendu"

# NetworkPolicy : elle selectionne le pod falcosidekick rendu, n'admet que les pods Falco rendus sur
# le port rendu, et laisse sortir vers le port du pod Alertmanager et le DNS, rien d'autre.
labels() { yq -o=json -I=0 "select(.kind == \"$1\" and .metadata.name == \"$2\") | .spec.template.metadata.labels" "$falco"; }
port="$(yq -o=json -I=0 'select(.kind == "Deployment" and .metadata.name == "falco-falcosidekick") | .spec.template.spec.containers[0].ports' "$falco" |
  jq -r '.[] | select(.name == "http") | .containerPort')"
yq -o=json -I=0 'select(.kind == "CiliumNetworkPolicy" and .metadata.name == "falcosidekick")' "$falco" |
  jq -e --argjson target "$(labels Deployment falco-falcosidekick)" --argjson source "$(labels DaemonSet falco)" --arg port "$port" '
    def ports: [.toPorts[].ports[] | "\(.port)/\(.protocol)"];
    def peer(k): [.[k][].matchLabels] | if length == 1 then .[0] else error("un seul pair attendu") end;
    def within($l): with_entries(select(.key | startswith("k8s:") | not)) | to_entries | length > 0 and all(.[]; $l[.key] == .value);
    .metadata.namespace == "falco"
    and (.spec.endpointSelector.matchLabels | within($target) and (within($source) | not))
    and (.spec.ingress | length == 1 and (.[0] | keys == ["fromEndpoints", "toPorts"]
      and (peer("fromEndpoints") | within($source)) and ports == [$port + "/TCP"]))
    and (.spec.egress | length == 2
      and (.[0] | peer("toEndpoints") == {"k8s:io.kubernetes.pod.namespace": "monitoring", "app.kubernetes.io/name": "alertmanager"} and ports == ["9093/TCP"])
      and (.[1] | peer("toEndpoints")["k8s:k8s-app"] == "kube-dns" and ports == ["53/UDP", "53/TCP"]))' >/dev/null ||
  fail "NetworkPolicy falcosidekick absente ou differente du rendu"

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
# Les runners sortent de la regle amont « Drop and execute » : leurs evenements restent en NOTICE.
runner_rule="Drop and execute new binary in runner container"
# rule_matching first : une regle CRITICAL placee apres la NOTICE des runners ne partirait pas chez eux.
jq -e --arg rule "$runner_rule" '[.[] | select(.rule)] | (map(.rule) | index($rule)) as $notice
  | $notice != null and ([to_entries[] | select(.value.priority == "CRITICAL") | .key] | all(. < $notice))' \
  "$work/rules.json" >/dev/null || fail "runners : la regle NOTICE doit venir apres toutes les regles CRITICAL"
# L'exclusion couvre ces seuls namespaces, et aucun autre.
jq -e '[.[] | select(.macro == "known_drop_and_execute_activities") | .condition]
  == ["(k8s.ns.name startswith \"arc-runners\" or k8s.ns.name = \"optio\")"]' \
  "$work/rules.json" >/dev/null || fail "runners : contenu de la macro d'exclusion inattendu"
jq -e --arg rule "$runner_rule" 'any(.[]; .rule == $rule and .priority == "NOTICE"
    and (.condition | gsub("\\s+"; " ") | sub(" $"; ""))
      == "spawned_process and container and proc.is_exe_upper_layer=true and known_drop_and_execute_activities")' \
  "$work/rules.json" >/dev/null || fail "runners : aucune regle NOTICE ne garde les evenements « Drop and execute »"
jq -e --arg rule "$runner_rule" '[.[] | select(.rule)] | ([.[] | select(.priority == "CRITICAL")] | length >= 1 and length <= 3)
  and ([.[] | select(.priority != "CRITICAL") | [.rule, .priority]]
    == [["Known container stream on network socket", "NOTICE"], [$rule, "NOTICE"]])' \
  "$work/rules.json" >/dev/null || fail "regles locales : 1 a 3 CRITICAL, et les deux NOTICE"

if [[ -n "${FALCO_BIN:-}" && -n "${FALCO_RULES:-}" ]]; then
  cat >"$work/falco.yaml" <<YAML
engine: {kind: nodriver}
rules_files: []
json_output: true
stdout_output: {enabled: true}
load_plugins: [container]
append_output: $(yq -o=json -I=0 'select(.kind == "ConfigMap" and .metadata.name == "falco") | .data["falco.yaml"]' "$falco" | jq -r '.' | yq -o=json -I=0 '.append_output')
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

  # Declenchement : Falco rejoue une capture d'un seul appel systeme et applique toutes les regles,
  # amont comprises. fired <cas> <namespace> affiche « priorite|regle » ; rien si aucune regle ne part.
  # Arguments 3 et suivants : fichier de regles (vide = regles locales), options de la capture.
  fired() {
    python3 -I tests/harness/falco-capture.py "$1" "$work/$1.scap" "$2" "${@:4}"
    "$FALCO_BIN" -c "$work/falco.yaml" -o engine.kind=replay -o "engine.replay.capture_file=$work/$1.scap" \
      -o "rules_files[]=$FALCO_RULES" -o "rules_files[]=${3:-$work/homelab_rules.yaml}" 2>/dev/null |
      jq -rR --arg ns "$2" 'fromjson? | select(.rule) | "\(.priority)|\(.rule)|\(.output_fields["k8s.ns.name"] == $ns)"'
  }
  expect() {
    local got
    got="$(fired "$1" "$2" "${4:-}")" || fail "Falco ne rejoue pas la capture $1"
    [[ "$got" == "$3" ]] || fail "declenchement $1 ($2) : obtenu '$got', attendu '$3'"
  }
  stdout_rule="Redirect STDOUT/STDIN to Network Connection in Container"
  for ns in demo arc-runners-essai; do
    expect stdout-socket "$ns" "Critical|$stdout_rule|true"
    expect token-read "$ns" "Critical|Service account token read by command line tool|true"
    expect miner "$ns" "Critical|Cryptocurrency miner in container|true"
  done
  expect other-fd-socket demo ""
  # Regle amont « Drop and execute » : critical partout ; NOTICE dans les runners.
  expect new-binary demo "Critical|Drop and execute new binary in container|true"
  expect new-binary optio-autre "Critical|Drop and execute new binary in container|true"
  expect new-binary optio "Notice|$runner_rule|true"
  expect new-binary arc-runners-essai "Notice|$runner_rule|true"
  # Un mineur hors image reste critical chez les runners.
  for ns in optio arc-runners-essai; do
    expect miner-upper-layer "$ns" "Critical|Cryptocurrency miner in container|true"
  done

  # Activite connue : NOTICE pour le cas mesure, critical des qu'un seul element change.
  # stream <priorite attendue> <cas> <namespace> <options de falco-capture.py...>
  stream() {
    local want="$1" case="$2" ns="$3" rule="$stdout_rule" got
    shift 3
    [[ "$want" == Critical ]] || rule="Known container stream on network socket"
    got="$(fired "$case" "$ns" "" "$@")" || fail "Falco ne rejoue pas la capture $case"
    [[ "$got" == "$want|$rule|true" ]] || fail "flux $ns $* : obtenu '$got', attendu '$want|$rule'"
  }
  ha=(home-assistant --container home-assistant --exe /bin/busybox --parent python3)
  stream Notice raw-socket "${ha[@]}" --process ping
  stream Critical stdout-socket "${ha[@]}" --process ping
  stream Critical raw-socket "${ha[@]}" --process sh
  stream Critical raw-socket "${ha[@]}" --process ping --exe /tmp/ping
  stream Critical raw-socket "${ha[@]}" --process ping --parent bash
  stream Critical raw-socket "${ha[@]}" --process ping --container matter-server
  stream Critical stdout-socket home-assistant --container home-assistant --parent python3

  lh=(longhorn-system --container instance-manager --parent longhorn-instan)
  stream Notice stdout-socket "${lh[@]}" --process longhorn --server 10.244.0.9:10500
  stream Notice stdout-socket "${lh[@]}" --process longhorn-instan --server 10.244.0.9:8501
  stream Critical stdout-socket "${lh[@]}" --process bash --server 10.244.0.9:10500
  stream Critical stdout-socket "${lh[@]}" --process longhorn --server 10.244.0.9:4444
  stream Critical stdout-socket "${lh[@]}" --process longhorn --server 192.0.2.10:10500

  romm=(romm --container romm --parent bash)
  stream Notice stdout-socket "${romm[@]}" --client 127.0.0.1 --server 127.0.0.1:6379
  stream Notice stdout-socket "${romm[@]}" --client 10.244.0.5 --server 10.244.0.5:5000
  stream Critical stdout-socket "${romm[@]}" --server 192.0.2.10:6379
  stream Critical stdout-socket "${romm[@]}" --server 10.244.0.9:6379
  stream Critical stdout-socket "${romm[@]}" --client 127.0.0.1 --server 127.0.0.1:4444

  rhdh=(rhdh-poc --container wait-for-db --parent timeout)
  stream Notice stdout-socket "${rhdh[@]}" --server 10.96.3.4:5432
  stream Notice stdout-socket "${rhdh[@]}" --server 10.244.0.9:5432
  stream Critical stdout-socket "${rhdh[@]}" --server 192.0.2.10:5432
  stream Critical stdout-socket "${rhdh[@]}" --server 10.96.3.4:4444
  stream Critical stdout-socket "${rhdh[@]}" --parent bash --server 10.96.3.4:5432

  # Cas negatif : sans les regles locales, la meme capture ne donne pas d'evenement critical.
  echo '[]' >"$work/none.yaml"
  expect stdout-socket demo "Notice|$stdout_rule|true" "$work/none.yaml"
  falco_run="FALCO_RULES_VALIDATE=PASS FALCO_RULES_FIRE=PASS"
else
  falco_run="FALCO_RULES_VALIDATE=NOT_TESTED FALCO_RULES_FIRE=NOT_TESTED reason=FALCO_BIN_or_FALCO_RULES_unset"
fi

echo "FALCO_ALERTING=PASS STATIC; $falco_run"
