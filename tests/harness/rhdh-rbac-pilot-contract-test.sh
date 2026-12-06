#!/usr/bin/env bash
# PLT-731: vérifie que le pilote RBAC est complet mais reste hors de l'état Argo actif.
# Ce test ne modélise pas les décisions d'autorisation et ne constitue pas une preuve runtime.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$repo_root"

fixture="tests/fixtures/rhdh-access"
rbac_plugin="oci://quay.io/rhdh/backstage-community-plugin-rbac@sha256:491b1a30c1825d76a8b23fb84ec819c699ec184c64d0d30e6bbbf710d5d469b3"
values="k8s/applications/platform/rhdh-poc/values.yaml"
kustomization="k8s/applications/platform/rhdh-poc/kustomization.yaml"
doc="docs/platform/rhdh-access-qualification.md"

command -v yq >/dev/null 2>&1 || { echo 'RHDH_RBAC_PILOT=BLOCKED missing_tool=yq' >&2; exit 2; }
command -v python3 >/dev/null 2>&1 || { echo 'RHDH_RBAC_PILOT=BLOCKED missing_tool=python3' >&2; exit 2; }

tmp="$(mktemp -d "${TMPDIR:-/tmp}/rhdh-rbac-pilot.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
yq -o=json '.' "$fixture/rbac-pilot-values.yaml" >"$tmp/pilot.json"
yq -o=json '.' "$fixture/rbac-pilot-configmap.yaml" >"$tmp/configmap.json"
yq -o=json '.' "$values" >"$tmp/active-values.json"

python3 -I - "$tmp/pilot.json" "$tmp/configmap.json" "$tmp/active-values.json" "$repo_root" "$rbac_plugin" <<'PY'
import csv, io, json, sys
from pathlib import Path

pilot = json.loads(Path(sys.argv[1]).read_text())
configmap = json.loads(Path(sys.argv[2]).read_text())
active_values = json.loads(Path(sys.argv[3]).read_text())
active_app = active_values.get("appConfig", {})
root = Path(sys.argv[4])
rbac_plugin = sys.argv[5]
errors = []

def check(condition, message):
    if not condition:
        errors.append(message)

plugins = pilot.get("dynamicPlugins", {}).get("plugins", [])
rbac = [p for p in plugins if p.get("package") == rbac_plugin]
check(len(rbac) == 1 and rbac[0].get("enabled") is False, "plugin RBAC doit être unique et désactivé")
permission = pilot.get("appConfig", {}).get("permission", {})
check(permission.get("enabled") is False, "framework de permissions doit rester désactivé")
check(permission.get("rbac", {}).get("admin", {}).get("users") == [{"name": "user:default/smadjapaul"}], "pilote admin non borné au propriétaire canonique")
check(permission.get("rbac", {}).get("pluginsWithPermission") == ["catalog", "permission"], "surface de permissions inattendue")
check(permission.get("rbac", {}).get("policies-csv-file") == "/opt/app-root/src/rbac-pilot/rbac-policy.csv", "chemin de policy CSV inattendu")

meta = configmap.get("metadata", {})
check(configmap.get("kind") == "ConfigMap" and meta.get("name") == "rhdh-poc-rbac-pilot" and meta.get("namespace") == "rhdh-poc", "ConfigMap pilote invalide")
policy_text = (configmap.get("data") or {}).get("rbac-policy.csv", "")
rows = [tuple(cell.strip() for cell in row) for row in csv.reader(io.StringIO(policy_text)) if row and row[0].strip() and not row[0].lstrip().startswith("#")]
expected = {
    ("p", "role:default/rhdh-admin", "catalog.entity.read", "read", "allow"),
    ("p", "role:default/rhdh-family", "catalog.entity.read", "read", "allow"),
    ("p", "role:default/rhdh-sre", "catalog.entity.read", "read", "allow"),
    ("g", "user:default/smadjapaul", "role:default/rhdh-admin"),
    ("g", "group:default/family", "role:default/rhdh-family"),
    ("g", "group:default/rhdh-sre", "role:default/rhdh-sre"),
}
check(len(rows) == len(expected) and set(rows) == expected, "policy: privilèges autres que lecture ou sujets inattendus")
check(not active_app.get("permission"), "un bloc permission apparaît dans la configuration RHDH active")
check(not any(p.get("package") == rbac_plugin for p in (active_values.get("dynamicPlugins") or {}).get("plugins", [])), "plugin RBAC référencé dans la configuration active")

ks = (root / "k8s/applications/platform/rhdh-poc/kustomization.yaml").read_text()
check("rbac-pilot-configmap.yaml" not in ks and "rbac-pilot" not in ks, "configuration pilote référencée par le Kustomize actif")
doc = (root / "docs/platform/rhdh-access-qualification.md").read_text()
check("PLT-731" in doc and "rollback" in doc.lower(), "qualification existante sans statut/rollback PLT-731")

if errors:
    for error in errors:
        print(f"FAIL {error}", file=sys.stderr)
    print("RHDH_RBAC_PILOT=FAIL", file=sys.stderr)
    sys.exit(1)
print("PASS pilote RHDH RBAC complet mais inerte; politiques lecture seule")
print("RHDH_RBAC_PILOT=PASS mode=inactive evidence=STATIC")
PY
