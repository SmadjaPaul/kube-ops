#!/usr/bin/env bash
# Lot 0 of docs/architecture/secrets-migration-spec.md: static contract of the secrets generated
# inside the cluster (ESO generator, CreatedOnce) and of the stores k8s-auth / k8s-databases.
# Checked on the RENDERED tree (same roots and render cache as scripts/policy-check.sh):
#   1. every ExternalSecret that references a generatorRef has refreshPolicy CreatedOnce;
#   2. every generated source in namespace auth or databases has creationPolicy Orphan and the
#      annotation kube-ops.io/secret-class;
#   3. every Role bound to a ServiceAccount eso-k8s-*-reader: verbs == [get], resources == [secrets],
#      resourceNames not empty, containing the sentinel eso-k8s-sentinel-none, other names matching
#      ^oidc-[a-z0-9-]+$ (auth) or ^pg-[a-z0-9-]+$ (databases); each k8s-* store has such a Role;
#   4. every remoteRef.key read through k8s-auth / k8s-databases is listed in resourceNames of the
#      Role of that store and has a source (ExternalSecret with the same target.name) in the source
#      namespace;
#   5. a generator whose template key looks like a data-encryption key (T6) is refused, unless the
#      source is class T4 AND carries the annotation kube-ops.io/not-data-key with a justification;
#   7. lot 1: the pg-shared-homelab template (app-database.example.tmpl) renders an example that passes
#      both contracts, uses one Secret name everywhere and no hand-made Doppler key (see below);
#   6. self-test: one negative fixture per rule must be refused (with the expected rule code), the
#      positive fixtures accepted. No secret value is read: only names, kinds and policies.
# Fixtures live in mktemp; nothing is written in the repository; no fixed port.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$repo_root"
for t in yq python3 kustomize helm; do
  command -v "$t" >/dev/null || { echo "ERROR: $t is required" >&2; exit 1; }
done
tmp="$(mktemp -d "${TMPDIR:-/tmp}/eso-generated-contract.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

# ---------------------------------------------------------------------------------------------
# Analyzer: reads JSON-lines documents (one Kubernetes object per line), prints
# "VIOLATION <code> <ns>/<Kind>/<name> <detail>" and exits 1 when there is any.
# ---------------------------------------------------------------------------------------------
cat > "$tmp/analyze.py" <<'PYEOF'
import json
import re
import sys

SENTINEL = "eso-k8s-sentinel-none"
STORES = {"k8s-auth": ("auth", "oidc-", r"^oidc-[a-z0-9-]+$"), "k8s-databases": ("databases", "pg-", r"^pg-[a-z0-9-]+$"),
          "k8s-agentgateway": ("agentgateway", "llm-", r"^llm-[a-z0-9-]+$"),
          "k8s-home-assistant": ("home-assistant", "ha-", r"^ha-mcp-token$"),
          "k8s-rhdh-poc": ("rhdh-poc", "rhdh-", r"^rhdh-poc-mcp-token$"),
          "k8s-paperless": ("paperless", "paperless-", r"^paperless-assistant-seed$"),
          "k8s-miniflux": ("miniflux", "miniflux-", r"^miniflux-assistant-seed$"),
          "k8s-wellness": ("wellness", "sparkyfitness-", r"^sparkyfitness-(assistant-seed|orilue-db|db-ca)$"),
          "k8s-trek": ("trek", "trek-", r"^trek-assistant-seed$"),
          "k8s-fantomes": ("fantomes", "fantomes-", r"^fantomes-assistant-seed$"),
          "k8s-mealie": ("mealie", "mealie-", r"^mealie-assistant-seed$"),
          "k8s-immich": ("immich", "immich-", r"^immich-assistant-seed$"),
          "k8s-rustical": ("rustical-pilot", "rustical-", r"^rustical-assistant-seed$"),
          "k8s-vikunja": ("vikunja", "vikunja-", r"^vikunja-(assistant-seed|orilue-db|postgresql-ca)$"),
          "k8s-sure": ("sure", "sure-", r"^sure-assistant-seed$"),
          "k8s-romm": ("romm", "romm-", r"^romm-assistant-seed$"),
          "k8s-karakeep": ("karakeep", "karakeep-", r"^karakeep-assistant-seed$"),
          "k8s-grist": ("grist", "grist-", r"^grist-assistant-seed$"),
          "k8s-pinepods": ("pinepods", "pinepods-", r"^pinepods-assistant-seed$"),
          "k8s-polyfin": ("media", "polyfin-", r"^polyfin-assistant-seed$"),
          "k8s-bookorbit": ("media", "bookorbit-", r"^bookorbit-assistant-seed$")}
# PLT-1181 : les Secrets de CA de CNPG sont tournes par l'operateur, sans generateur ESO.
ROTATED_SOURCES = {"home-assistant": {"ha-mcp-token"}, "wellness": {"sparkyfitness-db-ca"}, "vikunja": {"vikunja-postgresql-ca"}}
GEN_NS = {"auth", "databases", "agentgateway"}
T6 = re.compile(r"ENCRYPT|KEY_BASE|APP_KEY|MASTER_KEY|RESTIC|REPOSITORY_PASSWORD|SECRET_KEY")
READER_SA = re.compile(r"^eso-k8s-[a-z0-9-]+-reader$")


def load(paths):
    docs = {}
    for p in paths:
        with open(p, encoding="utf-8") as fh:
            for line in fh:
                line = line.strip()
                if not line:
                    continue
                d = json.loads(line)
                if isinstance(d, dict) and d.get("kind"):
                    md = d.get("metadata") or {}
                    # kustomize `namespace:` also stamps unknown cluster-scoped CRD kinds: ignore it.
                    ns = "" if d["kind"] == "ClusterSecretStore" else md.get("namespace", "")
                    docs[(d["kind"], ns, md.get("name", ""))] = d
    return docs


def spec(d):
    return d.get("spec") or {}


def refs_generator(es):
    s = spec(es)
    for item in (s.get("dataFrom") or []) + (s.get("data") or []):
        if isinstance(item, dict) and isinstance(item.get("sourceRef"), dict) and "generatorRef" in item["sourceRef"]:
            return True
    return False


def short_lived_token(es):
    """GitHub App installation tokens expire after one hour: CreatedOnce would leave an expired secret.
    Accepted only when every generator is a GithubAccessToken, outside GEN_NS, renewed within 30 minutes.
    ExternalSecret accepts a generatorRef only in data[].sourceRef and dataFrom[].sourceRef: both are read."""
    s = spec(es)
    kinds = {i["sourceRef"]["generatorRef"].get("kind") for i in (s.get("dataFrom") or []) + (s.get("data") or [])
             if isinstance(i, dict) and "generatorRef" in (i.get("sourceRef") or {})}
    m = re.fullmatch(r"([0-9]+)m", str(s.get("refreshInterval", "")))
    return (kinds == {"GithubAccessToken"} and es["metadata"].get("namespace", "") not in GEN_NS
            and s.get("refreshPolicy") == "Periodic" and bool(m) and 0 < int(m.group(1)) <= 30)


def target_name(es):
    return ((spec(es).get("target") or {}).get("name")) or es["metadata"]["name"]


def template_keys(es):
    t = (spec(es).get("target") or {}).get("template") or {}
    return list((t.get("data") or {}).keys())


def main(argv):
    require = "--require-stores" in argv
    paths = [a for a in argv if not a.startswith("--")]
    docs = load(paths)
    out = []

    def bad(code, d, detail):
        md = d.get("metadata") or {}
        out.append("VIOLATION %s %s/%s/%s %s" % (code, md.get("namespace", ""), d.get("kind"), md.get("name", ""), detail))

    ess = [d for (k, _, _), d in docs.items() if k == "ExternalSecret"]

    # Rules 1, 2, 5: generated sources
    for es in ess:
        if not refs_generator(es):
            continue
        s = spec(es)
        ns = es["metadata"].get("namespace", "")
        ann = es["metadata"].get("annotations") or {}
        if short_lived_token(es):
            pass
        elif s.get("refreshPolicy") != "CreatedOnce":
            bad("generator-not-createdonce", es, "refreshPolicy must be CreatedOnce")
        if ns in GEN_NS:
            if (s.get("target") or {}).get("creationPolicy") != "Orphan":
                bad("source-not-orphan", es, "creationPolicy must be Orphan in auth/databases")
            if not ann.get("kube-ops.io/secret-class"):
                bad("source-without-class", es, "annotation kube-ops.io/secret-class is required")
        keys = [k.upper().replace("-", "_") for k in template_keys(es)]
        hit = [k for k in keys if T6.search(k)]
        if hit:
            allowed = ann.get("kube-ops.io/secret-class") == "T4" and str(ann.get("kube-ops.io/not-data-key", "")).strip() != ""
            if not allowed:
                bad("generator-t6-key", es, "key looks like a data-encryption key (T6): generate it with OpenTofu/Doppler, or class T4 + kube-ops.io/not-data-key")

    # Rule 3: Roles of the store readers
    bindings = [d for (k, _, _), d in docs.items() if k in ("RoleBinding", "ClusterRoleBinding")]
    role_names = {}  # (ns, store) -> set(resourceNames)
    sa_to_store = {}
    for st, (ns, _, _) in STORES.items():
        sa_to_store["eso-%s-reader" % st] = st
    for b in bindings:
        subs = [s for s in (b.get("subjects") or []) if s.get("kind") == "ServiceAccount" and READER_SA.match(s.get("name", ""))]
        if not subs:
            continue
        ns = b["metadata"].get("namespace", "")
        ref = b.get("roleRef") or {}
        if b["kind"] != "RoleBinding" or ref.get("kind") != "Role":
            bad("reader-bound-cluster-wide", b, "eso-k8s-*-reader must be bound by a RoleBinding to a Role in the source namespace")
            continue
        role = docs.get(("Role", ns, ref.get("name", "")))
        if role is None:
            bad("reader-role-missing", b, "RoleBinding refers to a missing Role %s" % ref.get("name"))
            continue
        store = sa_to_store.get(subs[0]["name"])
        names = set()
        rules = role.get("rules") or []
        if not rules:
            bad("role-no-rules", role, "no rule")
        has_names = False
        for r in rules:
            if r.get("verbs") != ["get"]:
                bad("role-verbs", role, "verbs must be exactly [get]")
            if r.get("resources") != ["secrets"]:
                bad("role-resources", role, "resources must be exactly [secrets]")
            if r.get("apiGroups") != [""]:
                bad("role-apigroups", role, 'apiGroups must be [""]')
            rn = r.get("resourceNames")
            if not rn:
                bad("role-resourcenames-empty", role, "resourceNames empty or absent: it would grant every Secret of the namespace")
            else:
                has_names = True
                names.update(rn)
        if has_names and SENTINEL not in names:
            bad("role-no-sentinel", role, "resourceNames must contain %s" % SENTINEL)
        pattern = STORES[store][2] if store else None
        for n in sorted(names - {SENTINEL}):
            if pattern is None or not re.match(pattern, n) or ns != STORES[store][0]:
                bad("role-name-not-allowed", role, "resourceName %s does not follow the store convention" % n)
        if store:
            role_names[store] = names
    for st, (ns, _, _) in STORES.items():
        store = docs.get(("ClusterSecretStore", "", st))
        if store is None:
            if require:
                out.append("VIOLATION store-missing //ClusterSecretStore/%s not rendered" % st)
            continue
        kp = (spec(store).get("provider") or {}).get("kubernetes") or {}
        if kp.get("remoteNamespace") != ns:
            bad("store-namespace", store, "remoteNamespace must be %s" % ns)
        if st not in role_names:
            bad("store-without-role", store, "no RoleBinding/Role for ServiceAccount eso-%s-reader in %s" % (st, ns))

    # Rule 4: keys read through the stores
    sources = {ns: set(names) for ns, names in ROTATED_SOURCES.items()}
    for es in ess:
        if refs_generator(es):
            sources.setdefault(es["metadata"].get("namespace", ""), set()).add(target_name(es))
    for es in ess:
        s = spec(es)
        store = (s.get("secretStoreRef") or {}).get("name")
        if store not in STORES:
            continue
        src_ns = STORES[store][0]
        for item in s.get("data") or []:
            key = ((item or {}).get("remoteRef") or {}).get("key")
            if not key:
                continue
            if key not in role_names.get(store, set()):
                bad("key-not-in-role", es, "remoteRef.key %s is not in resourceNames of the %s reader Role" % (key, store))
            if key not in sources.get(src_ns, set()):
                bad("key-without-source", es, "remoteRef.key %s has no generated source (target.name) in namespace %s" % (key, src_ns))

    for line in sorted(set(out)):
        print(line)
    return 1 if out else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
PYEOF

# ---------------------------------------------------------------------------------------------
# Fixtures: a compliant world (both stores, one source and one copy each) and one mutation per rule.
# ---------------------------------------------------------------------------------------------
cat > "$tmp/fixtures.py" <<'PYEOF'
import copy
import json
import os
import sys

out = sys.argv[1]
GEN = {"apiVersion": "generators.external-secrets.io/v1alpha1", "kind": "Password", "name": "x"}


def store(st, ns):
    return {"apiVersion": "external-secrets.io/v1", "kind": "ClusterSecretStore", "metadata": {"name": st},
            "spec": {"provider": {"kubernetes": {"remoteNamespace": ns, "auth": {"serviceAccount": {"name": "eso-%s-reader" % st, "namespace": "external-secrets"}}}}}}


def role(st, ns, names):
    return {"apiVersion": "rbac.authorization.k8s.io/v1", "kind": "Role", "metadata": {"name": "eso-%s-reader" % st, "namespace": ns},
            "rules": [{"apiGroups": [""], "resources": ["secrets"], "verbs": ["get"], "resourceNames": ["eso-k8s-sentinel-none"] + names}]}


def binding(st, ns, kind="RoleBinding", rkind="Role"):
    return {"apiVersion": "rbac.authorization.k8s.io/v1", "kind": kind, "metadata": {"name": "eso-%s-reader" % st, "namespace": ns},
            "roleRef": {"apiGroup": "rbac.authorization.k8s.io", "kind": rkind, "name": "eso-%s-reader" % st},
            "subjects": [{"kind": "ServiceAccount", "name": "eso-%s-reader" % st, "namespace": "external-secrets"}]}


def source(name, ns, klass, key):
    return {"apiVersion": "external-secrets.io/v1", "kind": "ExternalSecret",
            "metadata": {"name": name, "namespace": ns, "annotations": {"kube-ops.io/secret-class": klass}},
            "spec": {"refreshPolicy": "CreatedOnce", "target": {"name": name, "creationPolicy": "Orphan",
                                                                 "template": {"engineVersion": "v2", "data": {key: "{{ .password }}"}}},
                     "dataFrom": [{"sourceRef": {"generatorRef": dict(GEN, name=name)}}]}}


def copy_es(name, ns, st, key):
    return {"apiVersion": "external-secrets.io/v1", "kind": "ExternalSecret", "metadata": {"name": name, "namespace": ns},
            "spec": {"refreshInterval": "1h", "secretStoreRef": {"kind": "ClusterSecretStore", "name": st},
                     "target": {"name": name, "creationPolicy": "Owner"},
                     "data": [{"secretKey": "k", "remoteRef": {"key": key, "property": "P"}}]}}


def world():
    return {
        "store-auth": store("k8s-auth", "auth"), "store-db": store("k8s-databases", "databases"),
        "store-llm": store("k8s-agentgateway", "agentgateway"),
        "role-llm": role("k8s-agentgateway", "agentgateway", ["llm-app"]), "rb-llm": binding("k8s-agentgateway", "agentgateway"),
        "src-llm": source("llm-app", "agentgateway", "T4", "APP_AGENTGATEWAY_KEY"), "copy-llm": copy_es("app-llm", "app", "k8s-agentgateway", "llm-app"),
        "store-ha": store("k8s-home-assistant", "home-assistant"),
        "role-ha": role("k8s-home-assistant", "home-assistant", ["ha-mcp-token"]),
        "rb-ha": binding("k8s-home-assistant", "home-assistant"),
        "copy-ha": copy_es("mcp-gateway-ha", "mcp-gateway", "k8s-home-assistant", "ha-mcp-token"),
        "store-rhdh": store("k8s-rhdh-poc", "rhdh-poc"),
        "role-rhdh": role("k8s-rhdh-poc", "rhdh-poc", ["rhdh-poc-mcp-token"]),
        "rb-rhdh": binding("k8s-rhdh-poc", "rhdh-poc"),
        "src-rhdh": source("rhdh-poc-mcp-token", "rhdh-poc", "T5", "MCP_TOKEN"),
        "copy-rhdh": copy_es("mcp-gateway-rhdh", "mcp-gateway", "k8s-rhdh-poc", "rhdh-poc-mcp-token"),
        "store-paperless": store("k8s-paperless", "paperless"),
        "role-paperless": role("k8s-paperless", "paperless", ["paperless-assistant-seed"]),
        "rb-paperless": binding("k8s-paperless", "paperless"),
        "src-paperless": source("paperless-assistant-seed", "paperless", "T5", "seed"),
        "copy-paperless": copy_es("mcp-gateway-paperless", "mcp-gateway", "k8s-paperless", "paperless-assistant-seed"),
        "store-miniflux": store("k8s-miniflux", "miniflux"),
        "role-miniflux": role("k8s-miniflux", "miniflux", ["miniflux-assistant-seed"]),
        "rb-miniflux": binding("k8s-miniflux", "miniflux"),
        "src-miniflux": source("miniflux-assistant-seed", "miniflux", "T5", "seed"),
        "copy-miniflux": copy_es("mcp-gateway-miniflux", "mcp-gateway", "k8s-miniflux", "miniflux-assistant-seed"),
        "store-wellness": store("k8s-wellness", "wellness"),
        "role-wellness": role("k8s-wellness", "wellness", ["sparkyfitness-assistant-seed"]),
        "rb-wellness": binding("k8s-wellness", "wellness"),
        "src-wellness": source("sparkyfitness-assistant-seed", "wellness", "T5", "seed"),
        "copy-wellness": copy_es("mcp-gateway-wellness", "mcp-gateway", "k8s-wellness", "sparkyfitness-assistant-seed"),
        "store-trek": store("k8s-trek", "trek"),
        "role-trek": role("k8s-trek", "trek", ["trek-assistant-seed"]),
        "rb-trek": binding("k8s-trek", "trek"),
        "src-trek": source("trek-assistant-seed", "trek", "T5", "seed"),
        "copy-trek": copy_es("mcp-gateway-trek", "mcp-gateway", "k8s-trek", "trek-assistant-seed"),
        "store-fantomes": store("k8s-fantomes", "fantomes"),
        "role-fantomes": role("k8s-fantomes", "fantomes", ["fantomes-assistant-seed"]),
        "rb-fantomes": binding("k8s-fantomes", "fantomes"),
        "src-fantomes": source("fantomes-assistant-seed", "fantomes", "T5", "seed"),
        "copy-fantomes": copy_es("mcp-gateway-fantomes", "mcp-gateway", "k8s-fantomes", "fantomes-assistant-seed"),
        "store-mealie": store("k8s-mealie", "mealie"),
        "role-mealie": role("k8s-mealie", "mealie", ["mealie-assistant-seed"]),
        "rb-mealie": binding("k8s-mealie", "mealie"),
        "src-mealie": source("mealie-assistant-seed", "mealie", "T5", "seed"),
        "copy-mealie": copy_es("mcp-gateway-mealie", "mcp-gateway", "k8s-mealie", "mealie-assistant-seed"),
        "store-immich": store("k8s-immich", "immich"),
        "role-immich": role("k8s-immich", "immich", ["immich-assistant-seed"]),
        "rb-immich": binding("k8s-immich", "immich"),
        "src-immich": source("immich-assistant-seed", "immich", "T5", "seed"),
        "copy-immich": copy_es("mcp-gateway-immich", "mcp-gateway", "k8s-immich", "immich-assistant-seed"),
        "store-vikunja": store("k8s-vikunja", "vikunja"),
        "role-vikunja": role("k8s-vikunja", "vikunja", ["vikunja-assistant-seed"]),
        "rb-vikunja": binding("k8s-vikunja", "vikunja"),
        "src-vikunja": source("vikunja-assistant-seed", "vikunja", "T5", "seed"),
        "copy-vikunja": copy_es("mcp-gateway-vikunja", "mcp-gateway", "k8s-vikunja", "vikunja-assistant-seed"),
        "store-rustical": store("k8s-rustical", "rustical-pilot"),
        "role-rustical": role("k8s-rustical", "rustical-pilot", ["rustical-assistant-seed"]),
        "rb-rustical": binding("k8s-rustical", "rustical-pilot"),
        "src-rustical": source("rustical-assistant-seed", "rustical-pilot", "T5", "seed"),
        "copy-rustical": copy_es("mcp-gateway-rustical", "mcp-gateway", "k8s-rustical", "rustical-assistant-seed"),
        "store-sure": store("k8s-sure", "sure"),
        "role-sure": role("k8s-sure", "sure", ["sure-assistant-seed"]),
        "rb-sure": binding("k8s-sure", "sure"),
        "src-sure": source("sure-assistant-seed", "sure", "T5", "seed"),
        "copy-sure": copy_es("mcp-gateway-sure", "mcp-gateway", "k8s-sure", "sure-assistant-seed"),
        "store-romm": store("k8s-romm", "romm"),
        "role-romm": role("k8s-romm", "romm", ["romm-assistant-seed"]),
        "rb-romm": binding("k8s-romm", "romm"),
        "src-romm": source("romm-assistant-seed", "romm", "T5", "seed"),
        "copy-romm": copy_es("mcp-gateway-romm", "mcp-gateway", "k8s-romm", "romm-assistant-seed"),
        "store-karakeep": store("k8s-karakeep", "karakeep"),
        "role-karakeep": role("k8s-karakeep", "karakeep", ["karakeep-assistant-seed"]),
        "rb-karakeep": binding("k8s-karakeep", "karakeep"),
        "src-karakeep": source("karakeep-assistant-seed", "karakeep", "T5", "seed"),
        "copy-karakeep": copy_es("mcp-gateway-karakeep", "mcp-gateway", "k8s-karakeep", "karakeep-assistant-seed"),
        "store-grist": store("k8s-grist", "grist"),
        "role-grist": role("k8s-grist", "grist", ["grist-assistant-seed"]),
        "rb-grist": binding("k8s-grist", "grist"),
        "src-grist": source("grist-assistant-seed", "grist", "T5", "seed"),
        "copy-grist": copy_es("mcp-gateway-grist", "mcp-gateway", "k8s-grist", "grist-assistant-seed"),
        "store-pinepods": store("k8s-pinepods", "pinepods"),
        "role-pinepods": role("k8s-pinepods", "pinepods", ["pinepods-assistant-seed"]),
        "rb-pinepods": binding("k8s-pinepods", "pinepods"),
        "src-pinepods": source("pinepods-assistant-seed", "pinepods", "T5", "seed"),
        "copy-pinepods": copy_es("mcp-gateway-pinepods", "mcp-gateway", "k8s-pinepods", "pinepods-assistant-seed"),
        "store-polyfin": store("k8s-polyfin", "media"),
        "role-polyfin": role("k8s-polyfin", "media", ["polyfin-assistant-seed"]),
        "rb-polyfin": binding("k8s-polyfin", "media"),
        "src-polyfin": source("polyfin-assistant-seed", "media", "T5", "seed"),
        "copy-polyfin": copy_es("mcp-gateway-polyfin", "mcp-gateway", "k8s-polyfin", "polyfin-assistant-seed"),
        "store-bookorbit": store("k8s-bookorbit", "media"),
        "role-bookorbit": role("k8s-bookorbit", "media", ["bookorbit-assistant-seed"]),
        "rb-bookorbit": binding("k8s-bookorbit", "media"),
        "src-bookorbit": source("bookorbit-assistant-seed", "media", "T5", "seed"),
        "copy-bookorbit": copy_es("mcp-gateway-bookorbit", "mcp-gateway", "k8s-bookorbit", "bookorbit-assistant-seed"),
        "role-auth": role("k8s-auth", "auth", ["oidc-app"]), "role-db": role("k8s-databases", "databases", ["pg-app"]),
        "rb-auth": binding("k8s-auth", "auth"), "rb-db": binding("k8s-databases", "databases"),
        "src-auth": source("oidc-app", "auth", "T3", "APP_OIDC_CLIENT_SECRET"),
        "src-db": source("pg-app", "databases", "T1", "password"),
        "copy-auth": copy_es("app-oidc", "app", "k8s-auth", "oidc-app"),
        "copy-db": copy_es("app-db", "app", "k8s-databases", "pg-app"),
        # same shape as grafana-admin-credentials and factory-platform-postgresql-source: outside auth/databases
        "grafana": dict(source("grafana-admin-credentials", "monitoring", "T4", "admin-password"),
                        ),
    }


def _t4(justified):
    d = source("searxng-session", "searxng", "T4", "SEARXNG_SECRET_KEY")
    if justified:
        d["metadata"]["annotations"]["kube-ops.io/not-data-key"] = "session cookie signing only, nothing persisted is encrypted with it"
    return d


fixtures = []  # (name, expected code or None, world)


def add(name, code, fn=None):
    w = world()
    if fn:
        fn(w)
    fixtures.append((name, code, w))


add("good-world", None)
add("good-world-sentinel-only", None, lambda w: (w["role-auth"]["rules"][0].update(resourceNames=["eso-k8s-sentinel-none"]),
                                                  [w.pop(k) for k in ("src-auth", "copy-auth")]))
add("good-t4-with-justification", None, lambda w: w.update(sess=_t4(True)))
add("good-owner-outside-auth-databases", None, lambda w: w["grafana"]["spec"]["target"].update(creationPolicy="Owner"))


add("bad-ha-other-secret", "role-name-not-allowed", lambda w: w["role-ha"]["rules"][0]["resourceNames"].append("home-assistant-secrets"))
add("bad-rhdh-other-secret", "role-name-not-allowed", lambda w: w["role-rhdh"]["rules"][0]["resourceNames"].append("rhdh-poc-session"))
add("bad-paperless-other-secret", "role-name-not-allowed", lambda w: w["role-paperless"]["rules"][0]["resourceNames"].append("paperless-oidc"))
add("bad-miniflux-other-secret", "role-name-not-allowed", lambda w: w["role-miniflux"]["rules"][0]["resourceNames"].append("miniflux-oidc"))
add("bad-wellness-other-secret", "role-name-not-allowed", lambda w: w["role-wellness"]["rules"][0]["resourceNames"].append("sparkyfitness-db-app"))
add("bad-trek-other-secret", "role-name-not-allowed", lambda w: w["role-trek"]["rules"][0]["resourceNames"].append("trek-oidc"))
add("bad-mealie-other-secret", "role-name-not-allowed", lambda w: w["role-mealie"]["rules"][0]["resourceNames"].append("mealie-runtime"))
add("bad-immich-other-secret", "role-name-not-allowed", lambda w: w["role-immich"]["rules"][0]["resourceNames"].append("immich-postgresql-app"))
add("bad-rustical-other-secret", "role-name-not-allowed", lambda w: w["role-rustical"]["rules"][0]["resourceNames"].append("rustical-oidc"))
# rule 1
add("bad-generator-periodic", "generator-not-createdonce", lambda w: w["src-auth"]["spec"].update(refreshPolicy="Periodic"))
add("bad-generator-no-refreshpolicy", "generator-not-createdonce", lambda w: w["grafana"]["spec"].pop("refreshPolicy"))
def _token(interval="20m", namespace="mcp-gateway", kind="GithubAccessToken"):
    return {"apiVersion": "external-secrets.io/v1", "kind": "ExternalSecret",
            "metadata": {"name": "gh-token", "namespace": namespace},
            "spec": {"refreshPolicy": "Periodic", "refreshInterval": interval, "target": {"name": "gh-token", "creationPolicy": "Owner"},
                     "dataFrom": [{"sourceRef": {"generatorRef": {"apiVersion": "generators.external-secrets.io/v1alpha1",
                                                                  "kind": kind, "name": "gh"}}}]}}


# Fixtures declare their expected result in the second argument: None = compliant, a code = refused with that code.
# The exception is narrow: the same object with another generator kind or a slow renewal is still refused.
add("good-github-token-renewed", None, lambda w: w.update(tok=_token()))
add("bad-github-token-slow", "generator-not-createdonce", lambda w: w.update(tok=_token("2h")))
add("bad-password-periodic-short", "generator-not-createdonce", lambda w: w.update(tok=_token(kind="Password")))
# rule 2
add("bad-source-owner", "source-not-orphan", lambda w: w["src-db"]["spec"]["target"].update(creationPolicy="Owner"))
add("bad-source-no-class", "source-without-class", lambda w: w["src-auth"]["metadata"].pop("annotations"))
# rule 3
add("bad-role-empty-resourcenames", "role-resourcenames-empty", lambda w: w["role-auth"]["rules"][0].update(resourceNames=[]))
add("bad-role-no-resourcenames", "role-resourcenames-empty", lambda w: w["role-db"]["rules"][0].pop("resourceNames"))
add("bad-role-no-sentinel", "role-no-sentinel", lambda w: w["role-auth"]["rules"][0].update(resourceNames=["oidc-app"]))
add("bad-role-verb-list", "role-verbs", lambda w: w["role-auth"]["rules"][0].update(verbs=["get", "list"]))
add("bad-role-verb-wildcard", "role-verbs", lambda w: w["role-db"]["rules"][0].update(verbs=["*"]))
add("bad-role-resource-wildcard", "role-resources", lambda w: w["role-auth"]["rules"][0].update(resources=["*"]))
add("bad-role-name-outside-convention", "role-name-not-allowed", lambda w: w["role-auth"]["rules"][0]["resourceNames"].append("authentik-core-secrets"))
add("bad-role-pg-name-in-auth", "role-name-not-allowed", lambda w: w["role-auth"]["rules"][0]["resourceNames"].append("pg-app"))
add("bad-role-second-rule-list", "role-verbs", lambda w: w["role-auth"]["rules"].append(
    {"apiGroups": [""], "resources": ["secrets"], "verbs": ["list"], "resourceNames": ["eso-k8s-sentinel-none"]}))
add("bad-reader-clusterrolebinding", "reader-bound-cluster-wide", lambda w: w.update({"rb-auth": binding("k8s-auth", "auth", "ClusterRoleBinding", "ClusterRole")}))
add("bad-store-without-role", "store-without-role", lambda w: [w.pop("role-db"), w.pop("rb-db"), w.pop("copy-db")])
add("bad-store-wrong-namespace", "store-namespace", lambda w: w["store-db"]["spec"]["provider"]["kubernetes"].update(remoteNamespace="auth"))
# rule 4
add("bad-key-not-in-role", "key-not-in-role", lambda w: w["copy-auth"]["spec"]["data"][0]["remoteRef"].update(key="oidc-other"))
add("bad-key-without-source", "key-without-source", lambda w: w.pop("src-db"))
# rule 5
add("bad-t6-encryption-key", "generator-t6-key", lambda w: w["src-auth"]["spec"]["target"]["template"]["data"].update(SPARKY_API_ENCRYPTION_KEY="x"))
add("bad-t6-key-base", "generator-t6-key", lambda w: w.update(sure=source("sure-secret", "sure", "T4", "SECRET_KEY_BASE")))
add("bad-t6-secret-key-lower", "generator-t6-key", lambda w: w.update(poly=source("polyfin", "polyfin", "T3", "secret-key")))
add("bad-t6-restic", "generator-t6-key", lambda w: w.update(r=source("restic", "backup", "T3", "RESTIC_PASSWORD")))
add("bad-t6-t4-without-justification", "generator-t6-key", lambda w: w.update(sess=_t4(False)))
add("bad-t6-justification-wrong-class", "generator-t6-key", lambda w: w.update(
    sess=dict(_t4(True), metadata={"name": "x", "namespace": "x", "annotations": {"kube-ops.io/secret-class": "T3", "kube-ops.io/not-data-key": "why"}})))

os.makedirs(out, exist_ok=True)
with open(os.path.join(out, "manifest.tsv"), "w") as m:
    for name, code, w in fixtures:
        with open(os.path.join(out, name + ".jsonl"), "w") as fh:
            for d in w.values():
                fh.write(json.dumps(d) + "\n")
        m.write("%s\t%s\n" % (name, code or "-"))
PYEOF

python3 -I "$tmp/fixtures.py" "$tmp/fx"
npass=0 nfail=0
while IFS=$'\t' read -r name code; do
  rc=0
  python3 -I "$tmp/analyze.py" --require-stores "$tmp/fx/$name.jsonl" >"$tmp/res.txt" 2>&1 || rc=$?
  if [ "$code" = "-" ]; then
    if [ "$rc" != 0 ]; then echo "SELF-TEST FAIL: compliant fixture $name refused:" >&2; cat "$tmp/res.txt" >&2; exit 1; fi
    npass=$((npass + 1))
  else
    if [ "$rc" = 0 ]; then echo "SELF-TEST FAIL: negative fixture $name accepted (expected $code)" >&2; exit 1; fi
    if ! grep -q "VIOLATION $code " "$tmp/res.txt"; then echo "SELF-TEST FAIL: fixture $name refused for the wrong reason (expected $code):" >&2; cat "$tmp/res.txt" >&2; exit 1; fi
    nfail=$((nfail + 1))
  fi
done < "$tmp/fx/manifest.tsv"

# ---------------------------------------------------------------------------------------------
# Lot 1: the golden-path template of pg-shared-homelab. The YAML blocks between the markers
# `>>> yaml NAME` and `<<< yaml` are extracted, rendered for an example application (APP=probe,
# APP_NS=probe-ns) and must pass both contracts (analyzer above + the Kyverno rules
# repo-contract-externalsecret-contract and repo-contract-eso-k8s-store-own-namespace). The template
# must not ask for a Doppler key created by hand any more. Negative variants must be refused.
# ---------------------------------------------------------------------------------------------
tmpl=k8s/infrastructure/database/pg-shared-homelab/app-database.example.tmpl
command -v kyverno >/dev/null || { echo "ERROR: kyverno is required" >&2; exit 1; }
[ -f "$tmpl" ] || { echo "TEMPLATE FAIL: $tmpl is missing" >&2; exit 1; }
if grep -nEi 'created by Paul|doppler-cluster|PG_SHARED_HOMELAB_[A-Z_]*PASSWORD' "$tmpl" >&2; then
  echo "TEMPLATE FAIL: $tmpl still asks for a hand-made Doppler key for the role password" >&2; exit 1
fi
render_template() { # render_template OUTDIR [sed-expression]: one file per block, placeholders replaced
  local out="$1" extra="${2:-}"
  mkdir -p "$out"
  awk -v out="$out" '
    /^# >>> yaml [a-z0-9-]+$/ { name = $4; f = out "/" name ".raw"; on = 1; next }
    /^# <<< yaml$/ { on = 0; next }
    on { sub(/^# ?/, ""); print > f }
  ' "$tmpl"
  local n
  for n in cluster-role source reader-role copy database isolation-job; do
    [ -s "$out/$n.raw" ] || { echo "TEMPLATE FAIL: block '$n' missing in $tmpl" >&2; return 1; }
    sed -e 's/APP_NS/probe-ns/g' -e 's/APP/probe/g' ${extra:+-e "$extra"} "$out/$n.raw" > "$out/$n.yaml"
    yq -o=json -I=0 'select(. != null)' "$out/$n.yaml" > "$out/$n.jsonl" || { echo "TEMPLATE FAIL: block '$n' is not valid YAML" >&2; return 1; }
  done
}
template_contracts() { # template_contracts DIR -> 0 when both contracts accept the rendered example
  local d="$1" rc=0
  python3 -I - "$d" <<'PYEOF' > "$d/world.jsonl"
import json, sys
d = sys.argv[1]
for n in ("source", "reader-role", "copy"):
    for line in open("%s/%s.jsonl" % (d, n), encoding="utf-8"):
        if line.strip():
            print(line.strip())
print(json.dumps({"apiVersion": "external-secrets.io/v1", "kind": "ClusterSecretStore", "metadata": {"name": "k8s-databases"},
                  "spec": {"provider": {"kubernetes": {"remoteNamespace": "databases"}}}}))
print(json.dumps({"apiVersion": "rbac.authorization.k8s.io/v1", "kind": "RoleBinding", "metadata": {"name": "eso-k8s-databases-reader", "namespace": "databases"},
                  "roleRef": {"apiGroup": "rbac.authorization.k8s.io", "kind": "Role", "name": "eso-k8s-databases-reader"},
                  "subjects": [{"kind": "ServiceAccount", "name": "eso-k8s-databases-reader", "namespace": "external-secrets"}]}))
PYEOF
  python3 -I "$tmp/analyze.py" "$d/world.jsonl" > "$d/analyze.txt" 2>&1 || { cat "$d/analyze.txt"; rc=1; }
  # Kyverno: both ExternalSecret contracts on the source (form C) and on the copy (form B).
  { cat "$d/source.yaml"; echo '---'; cat "$d/copy.yaml"; } > "$d/es.yaml"
  kyverno apply policy/static/repo-contract.yaml --resource "$d/es.yaml" --remove-color > "$d/kyverno.txt" 2>&1 || true
  grep -E '^policy repo-contract-(externalsecret-contract|eso-k8s-store-own-namespace) -> resource .* failed' "$d/kyverno.txt" >> "$d/analyze.txt" && rc=1
  grep -qE '^pass: [1-9][0-9]*, fail: 0' "$d/kyverno.txt" || { echo "kyverno summary not pass/fail 0:"; grep -E '^pass:' "$d/kyverno.txt"; rc=1; }
  return "$rc"
}
tpl_ok="$tmp/tpl-ok"
render_template "$tpl_ok" || exit 1
if ! template_contracts "$tpl_ok" >"$tmp/tpl-ok.out" 2>&1; then
  cat "$tmp/tpl-ok.out" "$tpl_ok/analyze.txt" >&2
  echo "TEMPLATE FAIL: the rendered example of $tmpl does not pass the contracts" >&2; exit 1
fi
# The role password Secret name is the same everywhere: managed role, generated source, Role allow-list,
# copy key and isolation Job. One typo would break CNPG or the application silently.
names="$(
  { yq -r '.managed.roles[0].passwordSecret.name' "$tpl_ok/cluster-role.yaml"
    yq -r 'select(.kind == "ExternalSecret") | .spec.target.name' "$tpl_ok/source.yaml"
    yq -r '.rules[0].resourceNames[1]' "$tpl_ok/reader-role.yaml"
    yq -r '.spec.data[0].remoteRef.key' "$tpl_ok/copy.yaml"
    yq -r '.spec.template.spec.containers[0].env[] | select(.valueFrom) | .valueFrom.secretKeyRef.name' "$tpl_ok/isolation-job.yaml"
  } | sort -u
)"
[ "$names" = "pg-probe-ns" ] || { echo "TEMPLATE FAIL: the role password Secret name is not the same in every block: $names" >&2; exit 1; }
# Negative variants of the template (they must be refused, each for its own contract).
tpl_bad="$tmp/tpl-bad-key"; render_template "$tpl_bad" 's/key: pg-probe-ns/key: pg-other/' || exit 1
if template_contracts "$tpl_bad" >"$tmp/tpl-bad.out" 2>&1; then echo "SELF-TEST FAIL: the template copy reading another namespace's Secret was accepted" >&2; exit 1; fi
grep -q 'key-not-in-role' "$tpl_bad/analyze.txt" && grep -q 'eso-k8s-store-own-namespace' "$tpl_bad/analyze.txt" \
  || { echo "SELF-TEST FAIL: wrong refusal reason for the cross-namespace template variant:" >&2; cat "$tpl_bad/analyze.txt" >&2; exit 1; }
tpl_bad="$tmp/tpl-bad-orphan"; render_template "$tpl_bad" 's/creationPolicy: Orphan/creationPolicy: Owner/' || exit 1
if template_contracts "$tpl_bad" >"$tmp/tpl-bad.out" 2>&1; then echo "SELF-TEST FAIL: the template source without Orphan was accepted" >&2; exit 1; fi
tpl_bad="$tmp/tpl-bad-interval"; render_template "$tpl_bad" 's/refreshInterval: 1h/refreshInterval: 24h/' || exit 1
if template_contracts "$tpl_bad" >"$tmp/tpl-bad.out" 2>&1; then echo "SELF-TEST FAIL: the template copy with refreshInterval 24h was accepted" >&2; exit 1; fi

# ---------------------------------------------------------------------------------------------
# Real tree: rendered roots (shared render cache, as scripts/policy-check.sh).
# ---------------------------------------------------------------------------------------------
roots=()
while IFS= read -r r; do roots+=("$r"); done < <(awk '/^roots=\(/{f=1;next} f&&/^\)/{exit} f{print $1}' scripts/check-v1-active-contract.sh)
[ "${#roots[@]}" -gt 0 ] || { echo "ERROR: no roots found in scripts/check-v1-active-contract.sh" >&2; exit 1; }
bash scripts/lib/render-cache.sh prerender "${roots[@]}" >/dev/null 2>"$tmp/prerender.err" || { cat "$tmp/prerender.err" >&2; echo "ERROR: render failed" >&2; exit 1; }
: > "$tmp/real.jsonl"
for root in "${roots[@]}"; do
  f="$(bash scripts/lib/render-cache.sh render "$root")" || { echo "ERROR: render failed for $root" >&2; exit 1; }
  yq -o=json -I=0 'select(.kind == "ExternalSecret" or .kind == "ClusterSecretStore" or .kind == "Role" or .kind == "RoleBinding" or .kind == "ClusterRoleBinding")' "$f" >> "$tmp/real.jsonl"
done
if ! python3 -I "$tmp/analyze.py" --require-stores "$tmp/real.jsonl" > "$tmp/real.txt" 2>&1; then
  cat "$tmp/real.txt" >&2
  echo "ESO_GENERATED_SECRETS_CONTRACT=FAIL" >&2
  exit 1
fi
python3 -I - "$tmp/real.jsonl" <<'PYEOF' || { echo "ESO_GENERATED_SECRETS_CONTRACT=FAIL" >&2; exit 1; }
import json, sys  # PLT-769: store conditions are ORed: exactly one, mcp-gateway only, never a preview.
wanted = [{"namespaceSelector": {"matchExpressions": [{"key": "kubernetes.io/metadata.name", "operator": "In", "values": ["mcp-gateway"]},
          {"key": "smadja.dev/preview", "operator": "NotIn", "values": ["true"]}]}}]
for st in ("k8s-home-assistant", "k8s-rhdh-poc", "k8s-paperless"):
    found = [d["spec"].get("conditions") for d in map(json.loads, open(sys.argv[1], encoding="utf-8")) if d["kind"] == "ClusterSecretStore" and d["metadata"]["name"] == st]
    if not found or any(c != wanted for c in found): sys.exit(st + ": the store must be reserved to namespace mcp-gateway")
PYEOF
echo "ESO_GENERATED_SECRETS_CONTRACT=PASS (self-test ok: $npass compliant, $nfail negative fixtures; pg-shared-homelab template ok; ${#roots[@]} rendered roots)"
