#!/usr/bin/env bash
# PLT-1057: who may enter Rakazo, and in which organization. Refuses open signups with an empty
# allowlist (password registration would open to anyone), an Authentik binding other than the
# family and authentik-admins groups, a shared enrollment organization, and a model key other than
# the family one in the API or the worker, and the « Maison » directory (PLT-1112) anywhere but in the API. Read-only, no cluster access. Self-test: unsafe copies must be refused.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
for tool in yq kustomize python3; do
  command -v "$tool" >/dev/null || { echo "RAKAZO_ACCESS_CONTRACT=BLOCKED missing $tool"; exit 2; }
done
rendered=$(mktemp)
trap 'rm -f "$rendered"' EXIT
kustomize build "$root/k8s/applications/ai/rakazo" | yq -o=json -I=0 '.' >"$rendered"

python3 - "$root/k8s/infrastructure/auth/authentik/extra/blueprints" "$rendered" <<'PY'
import copy, glob, json, os, sys, yaml

class Loader(yaml.SafeLoader):
    pass

def tag(loader, suffix, node):
    if isinstance(node, yaml.SequenceNode):
        return ["!" + suffix, loader.construct_sequence(node, deep=True)]
    if isinstance(node, yaml.MappingNode):
        return ["!" + suffix, loader.construct_mapping(node, deep=True)]
    return ["!" + suffix, loader.construct_scalar(node)]

Loader.add_multi_constructor("!", tag)
ALLOWED = {"authentik-admins", "family"}
ENROLL = "AUTH_ENROLLMENT_ORGANIZATION_ID"
CATALOG = {"name": "INTEGRATIONS_CATALOG_URL", "value": "https://mcp.smadja.dev/"}

entries = []
for path in sorted(glob.glob(os.path.join(sys.argv[1], "*.yaml"))):
    with open(path, encoding="utf-8") as f:
        for document in yaml.load_all(f, Loader=Loader):
            entries += (document or {}).get("entries", [])
with open(sys.argv[2], encoding="utf-8") as f:
    objects = [json.loads(line) for line in f if line.strip()]

def config(objs):
    return next(o for o in objs if o["kind"] == "ConfigMap" and o["metadata"]["name"] == "rakazo-config")["data"]

def container(objs, name):
    return next(o for o in objs if o["kind"] == "Deployment" and o["metadata"]["name"] == name)["spec"]["template"]["spec"]["containers"][0]

def api(objs):
    return container(objs, "rakazo-api")

def violations(es, objs):
    found = []
    apps = {e.get("id") for e in es if e.get("model") == "authentik_core.application"
            and (e.get("identifiers") or {}).get("slug") == "rakazo"}
    if not apps:
        return ["no Rakazo application in the blueprints"]
    groups = []
    for e in es:
        if e.get("model") != "authentik_policies.policybinding" or e.get("state") == "absent":
            continue
        ident = e.get("identifiers") or {}
        target = ident.get("target")
        by_key = isinstance(target, list) and target[0] == "!KeyOf" and target[1] in apps
        by_find = isinstance(target, list) and target[0] == "!Find" and "rakazo" in json.dumps(target[1])
        if not (by_key or by_find):
            continue
        attrs = e.get("attrs") or {}
        if any(k in ident or k in attrs for k in ("user", "policy")) or attrs.get("negate"):
            found.append("Rakazo binding is not a plain group binding")
        group = ident.get("group") or attrs.get("group")
        name = group[1][1][1] if isinstance(group, list) and group[0] == "!Find" else None
        if name not in ALLOWED:
            found.append(f"Rakazo binding to another group: {name or group}")
        groups.append(name)
    if "authentik-admins" not in groups:
        found.append("authentik-admins is no longer bound to Rakazo")

    data = config(objs)
    allowlist = [item.strip() for item in data.get("SIGNUP_ALLOWLIST", "").split(",") if item.strip()]
    # Upstream reads an unset SIGNUPS_ENABLED as open.
    if data.get("SIGNUPS_ENABLED", "").strip().lower() not in ("false", "0") and not allowlist:
        found.append("signups open with an empty SIGNUP_ALLOWLIST")
    if ENROLL in json.dumps(objs):
        found.append(f"{ENROLL} gives new accounts one shared organization")
    # One source for the signup settings: an env entry or a Secret key would override the ConfigMap.
    for name in ("SIGNUPS_ENABLED", "SIGNUP_ALLOWLIST"):
        others = [o for o in objs if not (o["kind"] == "ConfigMap" and o["metadata"]["name"] == "rakazo-config")]
        if name in json.dumps(others):
            found.append(f"{name} set outside rakazo-config")
    # An account without a connection of its own runs on the instance key.
    for name in ("rakazo-api", "rakazo-worker"):
        workload = next(o for o in objs if o["kind"] == "Deployment" and o["metadata"]["name"] == name)
        pod = json.dumps(workload["spec"])
        if '"rakazo-llm-famille"' not in pod or '"rakazo-llm"' in pod:
            found.append(f"{name} must hold the family model key only")
    # The API alone reads the fixed directory; in the worker it would replace the public one for the bots.
    if CATALOG not in api(objs).get("env", []) or json.dumps(objs).count(CATALOG["name"]) != 1:
        found.append(f"{CATALOG['name']} must be set once, in rakazo-api")
    return found

errors = violations(entries, objects)
if errors:
    sys.exit("RAKAZO_ACCESS_CONTRACT=FAIL " + "; ".join(errors))

def refused(label, mutate):
    es, objs = copy.deepcopy(entries), copy.deepcopy(objects)
    mutate(es, objs)
    if not violations(es, objs):
        sys.exit(f"RAKAZO_ACCESS_CONTRACT=FAIL self-test accepted: {label}")

def bind(group):
    return lambda es, objs: es.append({
        "model": "authentik_policies.policybinding",
        "identifiers": {"target": ["!KeyOf", "rakazo_application"],
                        "group": ["!Find", ["authentik_core.group", ["name", group]]]}})

for value in ("", " , "):
    refused(f"allowlist {value!r}", lambda es, objs: config(objs).update(SIGNUP_ALLOWLIST=value))
refused("allowlist removed", lambda es, objs: config(objs).pop("SIGNUP_ALLOWLIST"))
for group in ("friends", "professional"):
    refused(f"group {group}", bind(group))
refused("shared organization in the ConfigMap", lambda es, objs: config(objs).update({ENROLL: "org"}))
refused("shared organization in a workload", lambda es, objs: objs.append(
    {"kind": "Deployment", "metadata": {"name": "x"}, "env": [{"name": ENROLL, "value": "org"}]}))
refused("owner model key in the API", lambda es, objs: next(
    o for o in objs if o["kind"] == "Deployment" and o["metadata"]["name"] == "rakazo-api"
)["spec"]["template"]["spec"]["containers"][0]["envFrom"].append({"secretRef": {"name": "rakazo-llm"}}))
refused("allowlist override", lambda es, objs: objs.append(
    {"kind": "Deployment", "metadata": {"name": "x"}, "env": [{"name": "SIGNUP_ALLOWLIST", "value": ""}]}))
refused("directory in the worker", lambda es, objs: container(objs, "rakazo-worker")["env"].append(dict(CATALOG)))
refused("directory in the shared ConfigMap", lambda es, objs: config(objs).update({CATALOG["name"]: CATALOG["value"]}))
refused("directory removed from the API", lambda es, objs: api(objs)["env"].remove(CATALOG))
print("RAKAZO_ACCESS_CONTRACT=PASS STATIC")
PY
