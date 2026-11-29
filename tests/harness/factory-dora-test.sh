#!/usr/bin/env bash
# PLT-578 : tests du collecteur DORA de la factory (k8s/infrastructure/monitoring/factory-dora).
#
# Le collecteur lit trois sources (Linear, Argo CD, Prometheus), produit des evenements
# `factory-event.v1` et expose six indicateurs sur une fenetre glissante de sept jours :
# frequence de deploiement, delai de livraison, taux d'echec des changements, temps de
# retablissement, cout par ticket livre, taux de reussite au premier passage.
#
# Le test est hermetique : aucune requete reseau, aucun acces cluster. Les fixtures de
# tests/fixtures/factory-dora/ sont rejouees par le collecteur (--linear-file,
# --argocd-file, --prometheus-file) et l'instant de la fenetre est fige (--now).
#
# Cas couverts :
#   - les six indicateurs sont calcules sur la fenetre (valeurs attendues) ;
#   - une valeur non observee est absente, jamais zero (N/A) ;
#   - une source hors service ne fabrique pas de valeur (collecte partially down) ;
#   - l'enveloppe des evenements est factory-event.v1, et le depot du ticket est lu ;
#   - la relecture locale ne demande aucun jeton et n'affiche aucune valeur sensible ;
#   - le contrat des manifestes (image figee, securityContext, ressources, port, scrape,
#     ExternalSecret, CiliumNetworkPolicy) ;
#   - le branchement Argo (Application infra-root + agregat monitoring).
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
component="$repo_root/k8s/infrastructure/monitoring/factory-dora"
script="$component/factory_dora.py"
fixture_dir="$repo_root/tests/fixtures/factory-dora"
bash_list="$repo_root/scripts/check-bash-tests.list"
infra_root="$repo_root/k8s/bootstrap/infra-root"
monitoring_root="$repo_root/k8s/infrastructure/monitoring"

command -v python3 >/dev/null || { echo "FACTORY_DORA=BLOCKED reason=python3_required"; exit 2; }
command -v jq >/dev/null || { echo "FACTORY_DORA=BLOCKED reason=jq_required"; exit 2; }
command -v yq >/dev/null || { echo "FACTORY_DORA=BLOCKED reason=yq_required"; exit 2; }

tmp="$(mktemp -d "${TMPDIR:-/tmp}/factory-dora-test.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

fail() {
  echo "FACTORY_DORA=FAIL $*" >&2
  exit 1
}

cases=0
ok() { cases=$((cases + 1)); }

# --- 1. le collecteur existe --------------------------------------------------

[[ -f "$script" ]] || fail "reason=missing_collector path=$script"
[[ -f "$fixture_dir/linear.json" ]] || fail "reason=missing_fixture path=$fixture_dir/linear.json"
[[ -f "$fixture_dir/argocd.json" ]] || fail "reason=missing_fixture path=$fixture_dir/argocd.json"
[[ -f "$fixture_dir/prometheus.json" ]] || fail "reason=missing_fixture path=$fixture_dir/prometheus.json"
[[ -f "$fixture_dir/prometheus-empty.json" ]] || fail "reason=missing_fixture path=$fixture_dir/prometheus-empty.json"
ok

# Le test doit tourner dans la porte locale canonique.
grep -qx 'tests/harness/factory-dora-test.sh' "$bash_list" ||
  fail "reason=not_listed file=scripts/check-bash-tests.list"
ok

# La fixture Argo CD garde la forme de l'API (listes "items") : c'est le contrat du
# chemin vivant, la relecture locale ne doit pas s'en ecarter.
jq -e '
  (.applications | has("items"))
  and (.history | to_entries | all(.value | has("items")))
' "$fixture_dir/argocd.json" >/dev/null || fail "reason=fixture_not_argocd_api_shape"
ok

# Le collecteur ne lit que : aucune mutation Linear, aucune ecriture.
if grep -nE 'mutation[[:space:]]*[({]' "$script"; then
  fail "reason=linear_mutation_detected"
fi
if grep -nE '"(POST|PUT|PATCH|DELETE)"' "$script"; then
  fail "reason=write_method_detected"
fi
ok

# --- 2. les six indicateurs, sur la fenetre glissante -------------------------

run_collector() { # <prometheus fixture> <out> [extra args...]
  local prom_fixture="$1" out="$2"
  shift 2
  python3 "$script" --once --now 2026-11-29T12:00:00Z \
    --linear-file "$fixture_dir/linear.json" \
    --argocd-file "$fixture_dir/argocd.json" \
    --prometheus-file "$fixture_dir/$prom_fixture" "$@" >"$out"
}

metric() { # <exposition> <nom> -> la valeur (vide si la serie est absente)
  awk -v m="$2" '$1 == m { print $2; exit }' "$1"
}

assert_metric() { # <exposition> <nom> <attendu> <tolerance>
  local got
  got="$(metric "$1" "$2")"
  [[ -n "$got" ]] || fail "reason=metric_absent metric=$2 expected=$3"
  awk -v a="$got" -v b="$3" -v t="$4" 'BEGIN { d = a - b; if (d < 0) d = -d; exit (d <= t) ? 0 : 1 }' ||
    fail "reason=metric_mismatch metric=$2 got=$got expected=$3"
  ok
}

assert_absent() { # <exposition> <nom>
  local got
  got="$(metric "$1" "$2")"
  [[ -z "$got" ]] || fail "reason=metric_present metric=$2 value=$got"
  ok
}

run_collector prometheus.json "$tmp/full" || fail "reason=collector_failed"
[[ -s "$tmp/full" ]] || fail "reason=empty_exposition"

# Fenetre figee au 2026-11-29T12:00:00Z, sept jours : 3 deploiements, dont deux pour
# le meme ticket livre (une reprise), 3 tickets livres (PLT-576 ecarte, PLT-574 hors
# fenetre), 1 echec de synchronisation, 2 periodes de sante degradee (1800 s et
# 5400 s), 1.40 USD de cout Optio.
assert_metric "$tmp/full" factory_dora_deployment_frequency_per_day 0.4285714285714286 1e-9
assert_metric "$tmp/full" factory_dora_lead_time_seconds 3600 0.001
assert_metric "$tmp/full" factory_dora_change_failure_rate 0.25 1e-9
assert_metric "$tmp/full" factory_dora_time_to_restore_seconds 3600 0.001
assert_metric "$tmp/full" factory_dora_cost_per_successful_ticket_usd 0.4666666666666667 1e-9
assert_metric "$tmp/full" factory_dora_first_pass_success_rate 0.5 1e-9
assert_metric "$tmp/full" factory_dora_successful_tickets 3 0.001
assert_metric "$tmp/full" factory_dora_deployments 3 0.001
assert_metric "$tmp/full" factory_dora_window_days 7 0.001
assert_metric "$tmp/full" factory_dora_collector_up 1 0.001
ok

# Chaque serie exposee porte son HELP et son TYPE : un dashboard qui lit une serie
# inexistante doit le voir.
for name in factory_dora_deployment_frequency_per_day factory_dora_lead_time_seconds \
  factory_dora_change_failure_rate factory_dora_time_to_restore_seconds \
  factory_dora_cost_per_successful_ticket_usd factory_dora_first_pass_success_rate; do
  grep -q "^# HELP $name " "$tmp/full" || fail "reason=missing_help metric=$name"
  grep -q "^# TYPE $name gauge" "$tmp/full" || fail "reason=missing_type metric=$name"
done
ok

# --- 3. une valeur non observee est absente, jamais zero ---------------------

run_collector prometheus-empty.json "$tmp/empty" || fail "reason=collector_failed"
assert_absent "$tmp/empty" factory_dora_time_to_restore_seconds
assert_absent "$tmp/empty" factory_dora_cost_per_successful_ticket_usd
# Zeros reels : aucun echec de synchronisation dans la fenetre.
assert_metric "$tmp/empty" factory_dora_change_failure_rate 0 1e-9
ok

# --- 4. une source hors service ne fabrique pas de valeur --------------------

python3 "$script" --once --now 2026-11-29T12:00:00Z \
  --linear-file "$fixture_dir/linear.json" \
  --argocd-token "" --argocd-url "" --prometheus-url "" >"$tmp/linear-only" ||
  fail "reason=collector_failed"
assert_metric "$tmp/linear-only" factory_dora_source_up_linear 1 0.001
assert_metric "$tmp/linear-only" factory_dora_source_up_argocd 0 0.001
assert_metric "$tmp/linear-only" factory_dora_source_up_prometheus 0 0.001
assert_absent "$tmp/linear-only" factory_dora_lead_time_seconds
assert_absent "$tmp/linear-only" factory_dora_change_failure_rate
assert_absent "$tmp/linear-only" factory_dora_time_to_restore_seconds
assert_absent "$tmp/linear-only" factory_dora_deployment_frequency_per_day
# Les tickets livres restent comptes : le cout par ticket n'a juste pas de cout observe.
assert_metric "$tmp/linear-only" factory_dora_successful_tickets 3 0.001
ok

# --- 5. une source qui tombe n'etouffe pas les deux autres --------------------

# La lecture Linear echoue (fichier absent) : la collecte doit aboutir quand meme,
# les indicateurs Argo CD et Prometheus doivent rester calcules.
python3 "$script" --once --now 2026-11-29T12:00:00Z \
  --linear-file "$fixture_dir/linear-absent.json" \
  --argocd-file "$fixture_dir/argocd.json" \
  --prometheus-file "$fixture_dir/prometheus.json" >"$tmp/linear-down" 2>"$tmp/linear-down.err" ||
  fail "reason=collector_failed"
assert_metric "$tmp/linear-down" factory_dora_source_up_linear 0 0.001
assert_metric "$tmp/linear-down" factory_dora_source_up_argocd 1 0.001
assert_metric "$tmp/linear-down" factory_dora_source_up_prometheus 1 0.001
assert_metric "$tmp/linear-down" factory_dora_deployment_frequency_per_day 0.4285714285714286 1e-9
assert_metric "$tmp/linear-down" factory_dora_change_failure_rate 0.25 1e-9
# Le cout par ticket a besoin des deux sources (cout et tickets livres) : il disparait.
assert_absent "$tmp/linear-down" factory_dora_cost_per_successful_ticket_usd
ok

# --- 6. les requetes Prometheus : les libelles attestes du depot -------------

cat >"$tmp/queries.py" <<'PY'
import importlib.util, sys

spec = importlib.util.spec_from_file_location("factory_dora", sys.argv[1])
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)

queries = module.prometheus_queries(7)
assert queries["sync_total"] == 'sum(increase(argocd_app_sync_total{project!="previews"}[604800s]))', queries
assert queries["failed_total"] == (
    'sum(increase(argocd_app_sync_total{phase=~"Error|Failed",project!="previews"}[604800s]))'
), queries
assert queries["cost_total"] == "sum(increase(optio_task_cost_usd_sum[604800s]))", queries
assert queries["degraded"] == 'argocd_app_info{health_status="Degraded",project!="previews"}', queries
print("queries=OK")
PY
python3 -I "$tmp/queries.py" "$script" >"$tmp/queries.out" 2>&1 ||
  fail "reason=prometheus_queries_invalid $(tr '\n' ' ' <"$tmp/queries.out")"
grep -q "^queries=OK" "$tmp/queries.out" || fail "reason=prometheus_queries_invalid"
ok

# --- 6. l'enveloppe factory-event.v1 -----------------------------------------

cat >"$tmp/envelope.py" <<'PY'
import importlib.util, json, sys

spec = importlib.util.spec_from_file_location("factory_dora", sys.argv[1])
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)

with open(sys.argv[2], "r", encoding="utf-8") as handle:
    payload = json.load(handle)
issues = payload["data"]["issues"]["nodes"]
events = module.linear_events(issues)
assert events, "no event produced"
for event in events:
    assert event["type"] == "factory-event.v1", event
    assert event["specversion"] == "1.0", event
    assert event["source"] == "linear", event
    assert event["id"], event
    assert event["time"].endswith("Z"), event
    assert event["datacontenttype"] == "application/json", event
    assert module.validate_event(event), event
repositories = {event["data"]["identifier"]: event["data"]["repository"] for event in events}
assert repositories["PLT-578"] == "kube-ops", repositories
assert repositories["PLT-575"] == "factory-platform", repositories
assert repositories["PLT-576"] == "kube-ops", repositories
states = {event["data"]["identifier"]: event["data"]["state"] for event in events}
assert states["PLT-578"] == "completed", states
assert states["PLT-576"] == "canceled", states
print("envelope=OK events=%d" % len(events))
PY
python3 -I "$tmp/envelope.py" "$script" "$fixture_dir/linear.json" >"$tmp/envelope.out" ||
  fail "reason=event_envelope_invalid $(tr '\n' ' ' <"$tmp/envelope.out")"
grep -q "^envelope=OK" "$tmp/envelope.out" || fail "reason=event_envelope_invalid"
ok

# --- 7. aucune valeur sensible dans la sortie --------------------------------

run_collector prometheus.json "$tmp/with-key" --linear-key "fake-linear-key-value" ||
  fail "reason=collector_failed"
grep -q "fake-linear-key-value" "$tmp/with-key" && fail "reason=secret_in_exposition"
grep -q "fake-linear-key-value" "$tmp/full" && fail "reason=secret_in_exposition"
ok

# --- 8. le contrat des manifestes --------------------------------------------

[[ -f "$component/kustomization.yaml" ]] || fail "reason=missing_file path=$component/kustomization.yaml"
for file in deployment.yaml service.yaml servicemonitor.yaml externalsecret.yaml networkpolicy.yaml; do
  [[ -f "$component/$file" ]] || fail "reason=missing_file path=$component/$file"
done
ok

yq -o=json eval-all '[.]' "$component/deployment.yaml" >"$tmp/deployment.json"
jq -e '
  (length == 1) and
  (.[0].kind == "Deployment") and
  (.[0].metadata.namespace == "monitoring") and
  (.[0].spec.template.spec.automountServiceAccountToken == false) and
  (.[0].spec.template.spec.hostNetwork == false) and
  (.[0].spec.template.spec.hostPID == false) and
  (.[0].spec.template.spec.hostIPC == false) and
  (.[0].spec.template.spec.securityContext.runAsNonRoot == true) and
  (.[0].spec.template.spec.securityContext.runAsUser == 65534) and
  (.[0].spec.template.spec.securityContext.runAsGroup == 65534) and
  (.[0].spec.template.spec.containers | length == 1) and
  (.[0].spec.template.spec.containers[0].image | test("@sha256:[0-9a-f]{64}$")) and
  (.[0].spec.template.spec.containers[0].securityContext.readOnlyRootFilesystem == true) and
  (.[0].spec.template.spec.containers[0].securityContext.allowPrivilegeEscalation == false) and
  (.[0].spec.template.spec.containers[0].securityContext.capabilities.drop == ["ALL"]) and
  (.[0].spec.template.spec.containers[0].resources.requests.cpu != null) and
  (.[0].spec.template.spec.containers[0].resources.requests.memory != null) and
  (.[0].spec.template.spec.containers[0].resources.limits.memory != null) and
  (.[0].spec.template.spec.containers[0].ports | any(.name == "metrics" and .containerPort == 9465)) and
  (.[0].spec.template.spec.containers[0].env | any(.name == "LINEAR_API_KEY")) and
  (.[0].spec.template.spec.containers[0].env | any(.name == "ARGOCD_API_TOKEN"))
' "$tmp/deployment.json" >/dev/null || fail "reason=deployment_contract"
ok

yq -o=json eval-all '[.]' "$component/service.yaml" >"$tmp/service.json"
jq -e '
  (length == 1) and
  (.[0].kind == "Service") and
  (.[0].metadata.namespace == "monitoring") and
  (.[0].spec.ports | any(.name == "metrics" and .port == 9465 and .targetPort == "metrics"))
' "$tmp/service.json" >/dev/null || fail "reason=service_contract"
ok

yq -o=json eval-all '[.]' "$component/servicemonitor.yaml" >"$tmp/servicemonitor.json"
jq -e '
  (length == 1) and
  (.[0].kind == "ServiceMonitor") and
  (.[0].metadata.namespace == "monitoring") and
  (.[0].metadata.labels.release == "kube-prometheus-stack") and
  (.[0].spec.namespaceSelector.matchNames == ["monitoring"]) and
  (.[0].spec.selector.matchLabels["app.kubernetes.io/name"] == "factory-dora") and
  (.[0].spec.endpoints | any(.port == "metrics" and .path == "/metrics" and .interval == "60s"))
' "$tmp/servicemonitor.json" >/dev/null || fail "reason=servicemonitor_contract"
ok

yq -o=json eval-all '[.]' "$component/externalsecret.yaml" >"$tmp/externalsecret.json"
jq -e '
  (length == 1) and
  (.[0].kind == "ExternalSecret") and
  (.[0].metadata.namespace == "monitoring") and
  (.[0].spec.refreshInterval == "1h") and
  (.[0].spec.secretStoreRef.name == "doppler-cluster") and
  (.[0].spec.data | any(.secretKey == "LINEAR_API_KEY" and .remoteRef.key == "PROXMOX_UPDATES_LINEAR_API_KEY")) and
  (.[0].spec.data | any(.secretKey == "ARGOCD_API_TOKEN" and .remoteRef.key == "ARGOCD_MCP_API_TOKEN"))
' "$tmp/externalsecret.json" >/dev/null || fail "reason=externalsecret_contract"
ok

yq -o=json eval-all '[.]' "$component/networkpolicy.yaml" >"$tmp/networkpolicy.json"
jq -e '
  (length == 1) and
  (.[0].apiVersion == "cilium.io/v2") and
  (.[0].kind == "CiliumNetworkPolicy") and
  (.[0].metadata.namespace == "monitoring") and
  (.[0].spec.endpointSelector.matchLabels["app.kubernetes.io/name"] == "factory-dora")
' "$tmp/networkpolicy.json" >/dev/null || fail "reason=networkpolicy_contract"

# Le scrape vient du Prometheus du namespace monitoring, sur 9465.
jq -e '
  any(.[0].spec.ingress[]?;
      (any(.fromEndpoints[]?; .matchLabels["k8s:io.kubernetes.pod.namespace"] == "monitoring"))
      and (any(.toPorts[]?; any(.ports[]; .port == "9465"))))
' "$tmp/networkpolicy.json" >/dev/null || fail "reason=networkpolicy_ingress_contract"

# Sorties : Argo CD (8080 du pod), Prometheus (9090), DNS (53), Linear (443).
jq -e '
  any(.[0].spec.egress[]?;
      (any(.toEndpoints[]?;
        .matchLabels["k8s:io.kubernetes.pod.namespace"] == "argocd"
        and .matchLabels["app.kubernetes.io/name"] == "argocd-server"))
      and (any(.toPorts[]?; any(.ports[]; .port == "8080"))))
' "$tmp/networkpolicy.json" >/dev/null || fail "reason=networkpolicy_argocd_contract"

jq -e '
  any(.[0].spec.egress[]?;
      (any(.toEndpoints[]?;
        .matchLabels["k8s:io.kubernetes.pod.namespace"] == "monitoring"
        and .matchLabels["app.kubernetes.io/name"] == "prometheus"))
      and (any(.toPorts[]?; any(.ports[]; .port == "9090"))))
' "$tmp/networkpolicy.json" >/dev/null || fail "reason=networkpolicy_prometheus_contract"

jq -e '
  any(.[0].spec.egress[]?;
      (any(.toEndpoints[]?; .matchLabels["k8s:k8s-app"] == "kube-dns"))
      and (any(.toPorts[]?; any(.ports[]; .port == "53"))))
' "$tmp/networkpolicy.json" >/dev/null || fail "reason=networkpolicy_dns_contract"

jq -e '
  any(.[0].spec.egress[]?;
      (any(.toFQDNs[]?; .matchName == "api.linear.app"))
      and (any(.toPorts[]?; any(.ports[]; .port == "443"))))
' "$tmp/networkpolicy.json" >/dev/null || fail "reason=networkpolicy_linear_contract"
ok

# --- 9. le branchement Argo ---------------------------------------------------

app_file="$infra_root/infra-monitoring-factory-dora.yaml"
[[ -f "$app_file" ]] || fail "reason=missing_file path=$app_file"
yq -o=json eval-all '[.]' "$app_file" >"$tmp/app.json"
jq -e '
  (length == 1) and
  (.[0].kind == "Application") and
  (.[0].metadata.name == "infra-monitoring-factory-dora") and
  (.[0].metadata.namespace == "argocd") and
  (.[0].spec.project == "infrastructure") and
  (.[0].spec.source.path == "k8s/infrastructure/monitoring/factory-dora") and
  (.[0].metadata.annotations["argocd.argoproj.io/sync-wave"] == "10") and
  (.[0].metadata.annotations["argocd.argoproj.io/sync-options"] == "Prune=false")
' "$tmp/app.json" >/dev/null || fail "reason=application_contract"
grep -qx '  - infra-monitoring-factory-dora.yaml' "$infra_root/kustomization.yaml" ||
  fail "reason=application_not_in_infra_root"
grep -qx '  - factory-dora' "$monitoring_root/kustomization.yaml" ||
  fail "reason=component_not_in_monitoring_aggregate"
ok

# --- 10. le depot n'est pas modifie par le test -------------------------------

snapshot_before="$(cd "$repo_root" && git status --porcelain=v1 --untracked-files=all | sort)"
run_collector prometheus.json "$tmp/again" || fail "reason=collector_failed"
snapshot_after="$(cd "$repo_root" && git status --porcelain=v1 --untracked-files=all | sort)"
[[ "$snapshot_after" == "$snapshot_before" ]] || fail "reason=repository_modified_by_test"
ok

if command -v shellcheck >/dev/null; then
  shellcheck -s bash "$repo_root/tests/harness/factory-dora-test.sh" || fail "reason=shellcheck_failed"
fi

echo "FACTORY_DORA=PASS cases=$cases"
