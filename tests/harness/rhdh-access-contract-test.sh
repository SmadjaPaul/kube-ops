#!/usr/bin/env bash
# PLT-723 : contrat de qualification des identites et du RBAC du portail RHDH 2.1.
#
# Statique uniquement : aucun acces cluster, aucun jeton, aucune emission, aucune activation
# de plugin. Le test lit la source Git (values.yaml de rhdh-poc) et les fixtures de
# qualification, applique le modele d'autorisation documente pour RHDH 2.1, puis verifie :
#   - les decisions positives et negatives attendues sur chaque fixture ;
#   - les mutations qui prouvent que chaque regle porte la decision (filtre lecture seule,
#     liste de plugins, cadre de permissions, catalogue) ;
#   - l'etat Git decrit par la qualification (aucune regression silencieuse) ;
#   - le contrat documentaire (la fiche cite chaque role, cas et hypothese).
# Le modele n'est pas une preuve de runtime : le comportement reel reste NOT_TESTED
# (cf. docs/platform/rhdh-access-qualification.md).
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$repo_root"

values="k8s/applications/platform/rhdh-poc/values.yaml"
smoke="k8s/applications/platform/rhdh-poc/smoke.yaml"
fixture="tests/fixtures/rhdh-access/qualification.json"

command -v yq >/dev/null 2>&1 || { echo 'RHDH_ACCESS_CONTRACT=BLOCKED missing_tool=yq' >&2; exit 2; }
command -v python3 >/dev/null 2>&1 || { echo 'RHDH_ACCESS_CONTRACT=BLOCKED missing_tool=python3' >&2; exit 2; }
[[ -f "$fixture" ]] || { echo "RHDH_ACCESS_CONTRACT=FAIL fixture absente: $fixture" >&2; exit 1; }
[[ -f "$values" ]] || { echo "RHDH_ACCESS_CONTRACT=FAIL values absents: $values" >&2; exit 1; }

work="$(mktemp -d "${TMPDIR:-/tmp}/rhdh-access-contract.XXXXXX")"
trap 'rm -rf "$work"' EXIT

yq -o=json '.appConfig' "$values" >"$work/appconfig.json"

# L'acces direct au backend reste interne : la route ne pointe que sur Gateway/internal et
# la CiliumNetworkPolicy n'ouvre le port 7007 qu'a l'entree interne et au pod de smoke.
grep -Fq 'name: internal' k8s/applications/platform/rhdh-poc/http-route.yaml
if grep -Fq 'name: external' k8s/applications/platform/rhdh-poc/http-route.yaml; then
  echo 'RHDH_ACCESS_CONTRACT=FAIL route externe trouvee pour rhdh-poc' >&2
  exit 1
fi
grep -Fq 'fromEntities: [host, remote-node, ingress]' k8s/applications/platform/rhdh-poc/networkpolicy.yaml

# PLT-731 : le smoke PostSync prouve le refus d'ecriture (403), en dryRun seulement.
grep -Fq '/api/catalog/locations?dryRun=true' "$smoke"
grep -Fq '[ "$c" = 403 ] && ok "S11' "$smoke"
if grep -E '/api/catalog/locations([^?]|\?[^d])' "$smoke"; then
  echo 'RHDH_ACCESS_CONTRACT=FAIL ecriture catalogue sans dryRun dans le smoke' >&2
  exit 1
fi

python3 -I - "$work/appconfig.json" "$repo_root" <<'PY'
import copy, csv, json, sys
from pathlib import Path

app_path, root = Path(sys.argv[1]), Path(sys.argv[2])
app = json.loads(app_path.read_text())
fx = json.loads((root / "tests/fixtures/rhdh-access/qualification.json").read_text())
policy_rows = list(csv.reader((root / "tests/fixtures/rhdh-access/policy.csv").open(newline="")))
errors = []

# Permission requise par surface et operation (RHDH 2.1, con-mcp-server-security-model.adoc :
# chaque outil est verifie par le PermissionEvaluator, DENY => Unauthorized).
REQUIRED_PERMISSION = {
    ("api", "catalog", "read"): "catalog.entity.read", ("api", "catalog", "write"): "catalog.entity.create",
    ("api", "catalog", "delete"): "catalog.entity.delete", ("api", "permission", "write"): "policy.entity.update",
    ("tool", "software-catalog-mcp-extras", "read"): "catalog.entity.read",
    ("tool", "software-catalog-mcp-extras", "write"): "catalog.entity.create",
    ("tool", "software-catalog-mcp-extras", "delete"): "catalog.entity.delete",
    ("tool", "techdocs-mcp-extras", "read"): "catalog.entity.read",
}


def build(app_config, roles):
    backend = app_config.get("backend") or {}
    actions = backend.get("actions") or {}
    external, external_actions = {}, {}
    for entry in (backend.get("auth") or {}).get("externalAccess") or []:
        if entry.get("type") == "static":
            subject = (entry.get("options") or {}).get("subject", "")
            external[subject] = sorted((r or {}).get("plugin") for r in entry.get("accessRestrictions") or [])
            external_actions[subject] = {
                r["plugin"]: (r.get("permissionAttribute") or {}).get("action")
                for r in entry.get("accessRestrictions") or []}
    allow = []
    for rule in (app_config.get("catalog") or {}).get("rules") or []:
        allow.extend(rule.get("allow") or [])
    return {
        "permission_enabled": bool((app_config.get("permission") or {}).get("enabled")),
        "external_access": external,
        "external_actions": external_actions,
        "action_filter_include": (actions.get("filter") or {}).get("include") or [],
        "action_plugin_sources": actions.get("pluginSources") or [],
        "catalog_allow": sorted(set(allow)),
        "role_permissions": roles,
        "group_roles": policy_bindings,
        "sign_in_without_catalog": (((app_config.get("auth") or {}).get("providers") or {}).get("oidc") or {}).get("production", {}).get("signIn", {}).get("resolvers", [{}])[0].get("dangerouslyAllowSignInWithoutUserInCatalog", False),
    }


def load_policy(rows):
    permissions, bindings = {}, {}
    for row in rows:
        if not row or row[0].strip().startswith("#"):
            continue
        if row[0].strip() == "p" and len(row) == 5:
            kind, role, resource, action, effect = [field.strip() for field in row]
            if action == "use" and effect == "allow":
                permissions.setdefault(role, []).append(resource)
            else:
                errors.append(f"regle permission non supportee: {row}")
            continue
        if row[0].strip() == "g" and len(row) == 3:
            _, subject, role = [field.strip() for field in row]
            if subject in bindings:
                errors.append(f"sujet lie a plusieurs roles: {subject}")
            bindings[subject] = role
            continue
        else:
            errors.append(f"ligne declarative invalide: {row}")
            continue
    return permissions, bindings


policy_roles, policy_bindings = load_policy(policy_rows)
for case in fx["cases"]:
    ident = case.get("identity", {})
    if ident.get("kind") == "human":
        if "roles" in ident:
            errors.append(f"{case['id']}: l'identite synthétique ne doit pas inférer un groupe depuis un role")
        if not isinstance(ident.get("groups"), list):
            errors.append(f"{case['id']}: groups doit être une entrée synthétique explicite")


def decide(cfg, case):
    ident, req = case["identity"], case["request"]
    kind, plugin, operation = ident["kind"], req["plugin"], req["operation"]
    if ident.get("credential_state") == "revoked":
        return "deny", "credential_revoked"
    if kind == "technical":
        allowed = cfg["external_access"].get(ident.get("subject", ""))
        if allowed is None:
            return "deny", "unknown_technical_identity"
        if plugin not in allowed:
            return "deny", "plugin_not_in_access_restrictions"
        # Appels directs au plugin seulement : un outil relaye par mcp-actions ne porte pas la restriction.
        actions = cfg["external_actions"].get(ident.get("subject", ""), {}).get(plugin)
        if req.get("surface") == "api" and actions:
            if {"write": "create"}.get(operation, operation) not in actions:
                return "deny", "action_not_in_access_restrictions"
    if kind == "human" and "openid" not in (ident.get("scopes") or []):
        return "deny", "scope_openid_missing"
    if kind == "anonymous" and operation != "read":
        return "deny", "unauthenticated_operation"
    if req.get("surface") == "action":
        include = cfg["action_filter_include"]
        exposed = (not include) or any(
            ((i.get("attributes") or {}).get("readOnly") is (operation == "read")) for i in include)
        if not exposed:
            return "deny", "action_not_exposed_by_filter"
    if req.get("entity_kind") and req["entity_kind"] not in cfg["catalog_allow"]:
        return "deny", "entity_kind_not_allowed"
    if cfg["permission_enabled"]:
        permission = REQUIRED_PERMISSION.get((req.get("surface"), plugin, operation))
        if permission:
            granted = set()
            subjects = ident.get("groups") or ([fx["bindings"]["worker"]] if kind == "technical" else [])
            for subject in subjects:
                role = cfg["group_roles"].get(subject)
                if role:
                    granted.update(cfg["role_permissions"].get(role, []))
            if permission not in granted:
                return "deny", "permission_denied_by_policy"
    return "allow", "granted"


def mutate(cfg, path, value):
    cfg = copy.deepcopy(cfg)
    if path == "permission_enabled":
        cfg["permission_enabled"] = value
    elif path == "action_filter_include":
        cfg["action_filter_include"] = value
    elif path == "catalog_allow":
        cfg["catalog_allow"] = value
    elif path.startswith("external_actions."):
        cfg["external_actions"][path.split(".", 1)[1]] = value
    elif path.startswith("external_access."):
        cfg["external_access"][path.split(".", 1)[1]] = value
    else:
        errors.append(f"chemin de mutation inconnu: {path}")
    return cfg


configs = {"current": build(app, policy_roles), "target": build({**app, "permission": fx["permissionTarget"]}, policy_roles)}
if {role: subject for subject, role in policy_bindings.items()} != fx["bindings"]:
    errors.append(f"liens groupe/sujet→role non coherents: {policy_bindings}")
if sorted(policy_roles) != sorted(fx["roles"]):
    errors.append(f"roles CSV non coherents: {sorted(policy_roles)}")
for role, permissions in fx["roles"].items():
    if sorted(policy_roles.get(role, [])) != sorted(permissions):
        errors.append(f"permissions declaratives incoherentes pour {role}")
if configs["target"]["sign_in_without_catalog"] is not True:
    errors.append("le modele de connexion actuel a change sans requalification")
by_id = {case["id"]: case for case in fx["cases"]}

for case in fx["cases"]:
    decision, reason = decide(configs[case["config"]], case)
    expected = case["expect"]
    if (decision, reason) != (expected["decision"], expected["reason"]):
        errors.append(f"cas {case['id']}: attendu {expected['decision']}/{expected['reason']}, obtenu {decision}/{reason}")

for mutation in fx["mutations"]:
    cfg = mutate(configs[mutation["config"]], mutation["path"], mutation["value"])
    decision, _ = decide(cfg, by_id[mutation["case"]])
    if decision != mutation["expect"]:
        errors.append(f"mutation {mutation['id']} ({mutation['case']}): attendu {mutation['expect']}, obtenu {decision}")

# Etat Git decrit par la qualification : toute evolution silencieuse doit mettre a jour la fiche.
current = configs["current"]
expected_plugins = ["catalog", "mcp-actions", "search", "software-catalog-mcp-extras", "techdocs", "techdocs-mcp-extras"]
if current["external_access"].get("agent-headless") != expected_plugins:
    errors.append(f"liste de plugins de l'identite technique changee: {current['external_access'].get('agent-headless')}")
if current["external_actions"].get("agent-headless") != {plugin: ["read"] for plugin in expected_plugins}:
    errors.append(f"jeton technique non limite a la lecture: {current['external_actions'].get('agent-headless')}")
if sorted(current["action_plugin_sources"]) != sorted(["catalog", "search", "software-catalog-mcp-extras", "techdocs", "techdocs-mcp-extras"]):
    errors.append(f"sources d'actions changees: {current['action_plugin_sources']}")
if current["permission_enabled"]:
    errors.append("le cadre de permissions est configure dans Git : la qualification doit etre revue")

# Synthetic scenario only: the model receives no group claim for this fixture case.
# Neither the OIDC resolver nor the RHDH server is called by this test.
unbound = by_id["target-unbound-ui-visible-model-deny"]
decision, reason = decide(configs["target"], unbound)
if not configs["target"]["sign_in_without_catalog"] or (decision, reason) != ("deny", "permission_denied_by_policy"):
    errors.append(f"le modele ne doit pas accorder l'operation sans groupe synthetique: {decision}/{reason}")
if [i.get("attributes", {}).get("readOnly") for i in current["action_filter_include"]] != [True]:
    errors.append(f"filtre d'actions change: {current['action_filter_include']}")

# Contrat documentaire : la fiche cite les roles, les cas, les hypotheses et les versions.
doc_path = root / "docs/platform/rhdh-access-qualification.md"
if not doc_path.is_file():
    errors.append(f"fiche absente: {doc_path}")
else:
    text = doc_path.read_text()
    wanted = sorted(fx["roles"]) + [c["id"] for c in fx["cases"]] + sorted(fx["hypotheses"])
    wanted += ["PLT-723", "NOT_TESTED", fx["versions"]["rhdh"], fx["versions"]["chart"], fx["versions"]["backstage"]]
    wanted += ["policy.csv", "aucune requête HTTP", "ni RHDH ni Authentik", "dangerouslyAllowSignInWithoutUserInCatalog", "rollback"]
    for token in wanted:
        if token not in text:
            errors.append(f"jeton absent de la fiche: {token}")

for error in errors:
    print(f"RHDH_ACCESS_CONTRACT=FAIL {error}")
if errors:
    sys.exit(1)
print(f"RHDH_ACCESS_CONTRACT=PASS cases={len(fx['cases'])} mutations={len(fx['mutations'])} roles={len(fx['roles'])}")
PY
