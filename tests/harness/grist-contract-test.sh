#!/usr/bin/env bash
# PLT-825 : contrat Grist : tableaux sur les deux Gateways, ancien nom interne seul, sortie bornee, OIDC et cle d'activation sans secret en Git, image
# epinglee, durcissement du pod, PVC sauvegarde hors site, modele sans score. Lecture seule, aucun
# acces cluster, aucune ecriture dans le depot.
set -euo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
app="$repo/k8s/applications/catalog/grist"
bp="$repo/k8s/infrastructure/auth/authentik/extra/blueprints/apps-grist.yaml"
fail() { echo "GRIST_CONTRACT=FAIL $*" >&2; exit 1; }

for f in argocd-app.yaml kustomization.yaml app.yaml app-test.yaml; do
  [[ -f "$app/$f" ]] || fail "reason=missing_file file=$f"
done
[[ -f "$bp" ]] || fail "reason=missing_file file=apps-grist.yaml"

# Descripteur Argo : une Application par app, postMerge notify (donnees : jamais de revert).
for kv in 'name: grist' 'namespace: grist' 'postMerge: notify' 'preview: false'; do
  grep -qx "$kv" "$app/argocd-app.yaml" || fail "reason=descriptor_missing key=$kv"
done
grep -Eq '^[[:space:]]*- grist$' "$repo/k8s/applications/catalog/kustomization.yaml" || fail "reason=not_in_catalog_domain"
grep -qx 'tests/harness/grist-contract-test.sh' "$repo/scripts/check-bash-tests.list" || fail "reason=not_in_local_list"
grep -Fq 'k8s/applications/catalog/grist' "$repo/scripts/affected-tests.conf" || fail "reason=not_in_affected_roots"

# Sauvegarde hors site : un Schedule Velero couvre le namespace grist (FS backup vers R2)
# et le volume est classe (PLT-264) : un volume selectionne hors site sans classe est refuse.
sched="$repo/k8s/infrastructure/controllers/velero/schedules/daily-grist.yaml"
[[ -f "$sched" ]] || fail "reason=missing_file file=daily-grist.yaml"
grep -Fq 'includedNamespaces: [grist]' "$sched" || fail "reason=velero_schedule_namespace"
grep -Fq 'storageLocation: r2' "$sched" || fail "reason=velero_schedule_location"
grep -Fq 'defaultVolumesToFsBackup: true' "$sched" || fail "reason=velero_schedule_fsbackup"
grep -Fq -- '- daily-grist.yaml' "$repo/k8s/infrastructure/controllers/velero/schedules/kustomization.yaml" ||
  fail "reason=velero_schedule_not_rendered"
grep -Fq $'grist\tgrist-data\tIRREPLACEABLE\t' "$repo/docs/operations/backup-coverage-classes.tsv" ||
  fail "reason=missing_data_class"

# Blueprint Authentik : balises !Find/!KeyOf, verification par grep.
for g in 'client_type: confidential' 'grant_types: [authorization_code]' 'client_id: grist' \
  '{url: https://tableaux.smadja.dev/oauth2/callback, matching_mode: strict}' \
  '{url: https://grist.smadja.dev/oauth2/callback, matching_mode: strict}' \
  '[name, "family"]' '[name, "authentik-admins"]'; do
  grep -Fq "$g" "$bp" || fail "reason=blueprint_missing pattern=$g"
done
if grep -Eq 'client_secret' "$bp"; then fail "reason=client_secret_literal"; fi
# PRD-188 : compte agent en lecture : membre de grist-agents seul, sans mot de passe ni e-mail,
# groupe non superuser lie a la seule application Grist.
python3 - "$bp" "$repo/k8s/infrastructure/auth/authentik/extra/blueprints" <<'PY' || fail "reason=agent_account_contract"
import os, sys, yaml
class L(yaml.SafeLoader):
    pass
L.add_multi_constructor("!", lambda l, s, n: ["!" + s, l.construct_sequence(n, deep=True) if isinstance(n, yaml.SequenceNode) else l.construct_scalar(n) if isinstance(n, yaml.ScalarNode) else l.construct_mapping(n, deep=True)])
entries = yaml.load(open(sys.argv[1], encoding="utf-8"), Loader=L)["entries"]
users = [e for e in entries if e.get("model") == "authentik_core.user"]
assert len(users) == 1 and users[0]["identifiers"] == {"username": "agent-freelance"}, "un seul compte attendu : agent-freelance"
u = users[0]
attrs = u["attrs"]
assert u.get("state") == "created", "state: created exige"
assert attrs.get("type") == "internal", "type internal exige"
assert "password" not in attrs and "email" not in attrs, "ni mot de passe ni e-mail dans Git"
assert attrs.get("groups") == [["!KeyOf", "grist_agents"]], "grist-agents doit etre le seul groupe"
group = [e for e in entries if e.get("id") == "grist_agents"][0]
assert group["attrs"].get("is_superuser") is False, "grist-agents non superuser"
# Le groupe n'est lie a aucune autre application, dans aucun blueprint.
for name in os.listdir(sys.argv[2]):
    if not name.endswith(".yaml") or name == "apps-grist.yaml":
        continue
    assert "grist-agents" not in open(os.path.join(sys.argv[2], name), encoding="utf-8").read(), f"grist-agents reference dans {name}"
binds = [e for e in entries if e.get("model") == "authentik_policies.policybinding"
         and e["identifiers"].get("group") == ["!KeyOf", "grist_agents"]]
assert len(binds) == 1 and binds[0]["identifiers"]["target"] == ["!KeyOf", "grist_application"], "liaison unique vers Grist"
PY

python3 - "$app" <<'PY' || exit 1
import pathlib, re, sys, yaml
app = pathlib.Path(sys.argv[1]); problems = []
def check(c, r):
    if not c: problems.append(r)
def load(p): return [d for d in yaml.safe_load_all(p.read_text()) if d]
def kind(ds, k): return [d for d in ds if d.get("kind") == k]
platform = workloads = load(app / "app.yaml")
# Modele de capture : un ConfigMap reconcile par Argo (structure en code, lignes dans Grist).
cms = kind(workloads, "ConfigMap")
check(len(cms) == 1, "reason=one_capture_model")
model_raw = cms[0]["data"]["capture-model.yaml"] if cms else "{}"
model = yaml.safe_load(model_raw)
routes = kind(platform, "HTTPRoute")
# Un nom, une route : seul tableaux est sur `external` ; l'ancien nom n'y va jamais.
check(sorted((r["metadata"]["name"], r["spec"].get("hostnames"), [p.get("name") for p in r["spec"].get("parentRefs", [])]) for r in routes)
      == [("grist", ["grist.smadja.dev"], ["internal"]), ("grist-tableaux", ["tableaux.smadja.dev"], ["internal", "external"])], "reason=routes")
proxy = [{"name": "keda-add-ons-http-interceptor-proxy", "namespace": "keda", "port": 8080}]
rules = {r["metadata"]["name"]: r["spec"]["rules"] for r in routes}
check(rules["grist-tableaux"] == [{"backendRefs": proxy}], "reason=tableaux_backend")
check(rules["grist"] == [
    {"matches": [{"path": {"type": "PathPrefix", "value": v}} for v in ("/api", "/o/docs/api", "/status")], "backendRefs": proxy},
    {"filters": [{"type": "RequestRedirect", "requestRedirect": {"hostname": "tableaux.smadja.dev", "statusCode": 302}}]}], "reason=old_name_rules")
hosts = [h for i in kind(load(app / "interceptorroute.yaml"), "InterceptorRoute") for rule in i["spec"]["rules"] for h in rule["hosts"]]
check(sorted(hosts) == ["grist.smadja.dev", "tableaux.smadja.dev"], "reason=interceptor_hosts")
for s in kind(platform, "Service"): check(s["spec"].get("type", "ClusterIP") == "ClusterIP", "reason=service_type")
policies = kind(platform, "CiliumNetworkPolicy")
check(len(policies) >= 1, "reason=no_cilium_network_policy")
for p in policies: check("0.0.0.0/0" not in yaml.safe_dump(p), "reason=world_open")
app_pol = next(p for p in policies if p["metadata"]["name"] == "grist-app")
check(len(app_pol["spec"].get("egress", [])) > 0, "reason=no_egress")
# Formules Python des utilisateurs : API Kubernetes et reseau prive refuses (sauf la Gateway).
deny = app_pol["spec"].get("egressDeny", [])
check({"toEntities": ["kube-apiserver"]} in deny, "reason=apiserver_not_denied")
check({"toCIDRSet": [{"cidr": "10.0.0.0/8", "except": ["10.0.20.192/32"]}]} in deny, "reason=private_net_not_denied")
https = [{"ports": [{"protocol": "TCP", "port": "443"}]}]
check([(e["toFQDNs"], e.get("toPorts")) for e in app_pol["spec"]["egress"] if "toFQDNs" in e] == [([{"matchName": "auth.smadja.dev"}], https)], "reason=fqdn_egress")
# Sorties vers des pods : DNS, Authentik:9000 et le proxy KEDA:8080 (retour Gateway des controles /admin,
# PLT-1074), rien d'autre.
ep = sorted((tuple(sorted(e["toEndpoints"][0]["matchLabels"].items())), yaml.safe_dump(e.get("toPorts"))) for e in app_pol["spec"]["egress"] if "toEndpoints" in e)
hairpin_rule = ((("app.kubernetes.io/component", "interceptor"), ("app.kubernetes.io/name", "http-add-on"), ("k8s:io.kubernetes.pod.namespace", "keda")), yaml.safe_dump([{"ports": [{"protocol": "TCP", "port": "8080"}]}]))
check(hairpin_rule in ep, "reason=hairpin_egress")
check(len(ep) == 3, "reason=endpoint_egress_count")
deps = kind(workloads, "Deployment")
check(len(deps) == 1, "reason=one_deployment")
for d in deps:
    for c in d["spec"]["template"]["spec"]["containers"]:
        n = f"{d['metadata']['name']}/{c['name']}"; sc = c.get("securityContext", {}); res = c.get("resources", {})
        check("@sha256:" in c["image"], f"reason=image_not_pinned {n}")
        check(sc.get("readOnlyRootFilesystem") is True, f"reason=rootfs_writable {n}")
        check(sc.get("allowPrivilegeEscalation") is False, f"reason=privilege_escalation {n}")
        check(all(k in res.get("requests", {}) and k in res.get("limits", {}) for k in ("cpu", "memory")), f"reason=resources {n}")
        check(c.get("readinessProbe") and (c.get("livenessProbe") or c.get("startupProbe")), f"reason=probes {n}")
g = next(d for d in deps if d["metadata"]["name"] == "grist")
env = {e["name"]: e for e in g["spec"]["template"]["spec"]["containers"][0]["env"]}
check(env.get("APP_HOME_URL", {}).get("value") == "https://tableaux.smadja.dev", "reason=home_url")
check(env.get("GRIST_OIDC_IDP_ISSUER", {}).get("value", "").startswith("https://auth.smadja.dev/"), "reason=oidc_issuer")
check(env.get("GRIST_OIDC_IDP_CLIENT_ID", {}).get("value") == "grist", "reason=oidc_client_id")
sec = env.get("GRIST_OIDC_IDP_CLIENT_SECRET", {})
check("valueFrom" in sec and sec["valueFrom"]["secretKeyRef"]["name"] == "grist-oidc", "reason=oidc_secret_not_from_secret")
check("value" not in sec, "reason=oidc_secret_literal")
check(env.get("GRIST_FORCE_LOGIN", {}).get("value") == "true", "reason=force_login")
# PLT-970 : edition complete, cle facultative (son absence ne bloque pas le pod), MCP sans serveur OAuth.
check(env.get("GRIST_SERVER_EDITION", {}).get("value") == "full", "reason=not_full_edition")
check(env.get("GRIST_ACTIVATION") == {"name": "GRIST_ACTIVATION", "valueFrom": {"secretKeyRef": {
    "name": "grist-activation", "key": "GRIST_ACTIVATION", "optional": True}}}, "reason=activation_not_optional_secret")
check([[(x["secretKey"], x["remoteRef"]["key"]) for x in e["spec"]["data"]] for e in kind(workloads, "ExternalSecret")
       if e["metadata"]["name"] == "grist-activation"] == [[("GRIST_ACTIVATION", "APP_GRIST_ACTIVATION")]], "reason=activation_key")
check(env.get("GRIST_MCP_ENABLED", {}).get("value") == "true", "reason=mcp_disabled")
check(env.get("GRIST_ENABLE_SERVICE_ACCOUNTS", {}).get("value") == "true", "reason=service_accounts_disabled")
check(not {"GRIST_FORCE_ENABLE_ENTERPRISE", "GRIST_ENABLE_OIDC_SERVER", "GRIST_ENABLE_OIDC_DCR"} & set(env), "reason=unexpected_edition_flag")
for n, s in (("GRIST_SESSION_SECRET", "grist-session"), ("GRIST_ADMIN_EMAIL", "grist-oidc")):
    check(env.get(n, {}).get("valueFrom", {}).get("secretKeyRef", {}).get("name") == s, f"reason=not_from_secret {n}")
check([p["metadata"]["name"] for p in kind(workloads, "Password")] == ["grist-session"], "reason=session_not_generated")
pvcs = kind(workloads, "PersistentVolumeClaim")
check(len(pvcs) == 1, "reason=one_pvc")
for p in pvcs:
    check(p["spec"]["storageClassName"] == "longhorn-fast", "reason=storage_class")
    lb = p["metadata"].get("labels", {})
    check(lb.get("recurring-job.longhorn.io/source") == "enabled", "reason=no_longhorn_source")
    check(lb.get("recurring-job.longhorn.io/persistent-offsite-backup") == "enabled", "reason=no_offsite")
tables = model["document"]["tables"]
expected = {"Domaines", "Valeurs", "Objectifs", "Evaluations", "Bilans", "Idees", "Journal"}
check(set(tables) == expected, f"reason=tables {sorted(set(tables) ^ expected)}")
check(tables.get("Evaluations", {}).get("facultatif") is True, "reason=evaluations_not_optional")
for name, t in tables.items():
    check("rows" not in t, f"reason=rows_in_table {name}")
    for col in t["columns"]:
        check(not re.search(r"score|moral|global", col, re.I), f"reason=score_column {name}.{col}")
check(not re.search(r"^\s*rows:", model_raw, re.M), "reason=rows_present")
for _doc in yaml.safe_load_all(open("k8s/applications/catalog/grist/app.yaml")):
    for _k, _v in ((_doc or {}).get("metadata", {}).get("annotations") or {}).items():
        check(isinstance(_v, str), f"reason=annotation_not_string {_doc.get('kind')} {_k}")
d = " ".join(model.get("deferred", []))
check("PRD-165" in d, "reason=prd165_not_deferred")
check("PLT-826" in d, "reason=experiences_not_deferred")
if problems:
    for p in sorted(set(problems)): print(f"GRIST_CONTRACT=FAIL {p}", file=sys.stderr)
    sys.exit(1)
PY

echo 'GRIST_CONTRACT=PASS'
