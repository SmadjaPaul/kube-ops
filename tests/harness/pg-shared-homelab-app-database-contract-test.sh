#!/usr/bin/env bash
# PRD-150 : contrat de la chaine de nomination du mot de passe de role sur pg-shared-homelab.
#
# Une base applicative du cluster partage porte le MEME nom de Secret partout : le role gere de
# cluster.yaml (managed.roles[].passwordSecret.name), la source generee (Password + ExternalSecret,
# namespace databases, target.name), la liste blanche du Role eso-k8s-databases-reader
# (resourceNames) et le Job d'isolation pg-shared-homelab-<db>-isolation (secretKeyRef). Une faute
# de frappe casse CNPG (role sans mot de passe) ou la copie de l'application, en silence : ce
# controle porte sur l'arbre reel, la ou eso-generated-secrets-contract-test.sh porte sur le gabarit.
#
# Lecture seule : aucun acces cluster, aucun appel reseau, aucune valeur de secret lue (noms, kinds
# et policies seulement). Les fixtures vivent en mktemp, rien n'est ecrit dans le depot, aucun port
# fixe. Un test qui ne s'auto-controle pas ne prouve rien : chaque fixture negative doit etre
# refusee, pour son propre code.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$repo_root"
bundle=k8s/infrastructure/database/pg-shared-homelab

for tool in yq python3; do
  command -v "$tool" >/dev/null || { echo "ERROR: $tool is required" >&2; exit 1; }
done

tmp="$(mktemp -d "${TMPDIR:-/tmp}/pg-shared-app-db.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

# Les bases applicatives du cluster partage : une par application, une PR par base.
# Une base ajoutee sans cette ligne ne serait pas prouvee par ce contrat.
expected_apps=(optio miniflux orilue freelance headwind rakazo postmill postmillinngest highwater resume)

# ---------------------------------------------------------------------------------------------
# Analyseur : lit des documents JSON (un objet Kubernetes par ligne), imprime
# "VIOLATION <code> <ns>/<Kind>/<nom> <detail>", ecrit la liste des bases dans le fichier argv[2]
# et sort 1 quand il y a une violation.
# ---------------------------------------------------------------------------------------------
cat >"$tmp/analyze.py" <<'PYEOF'
import json, sys

TARGET, SENTINEL, READER = "pg-shared-homelab", "eso-k8s-sentinel-none", "eso-k8s-databases-reader"
docs = []
for line in open(sys.argv[1], encoding="utf-8"):
    line = line.strip()
    if line:
        doc = json.loads(line).get("doc")
        if isinstance(doc, dict) and doc.get("kind"):
            docs.append(doc)
out = []


def bad(code, doc, detail):
    md = doc.get("metadata") or {}
    out.append("VIOLATION %s %s/%s/%s %s" % (code, md.get("namespace", ""), doc.get("kind", ""), md.get("name", ""), detail))


def ns(doc):
    return (doc.get("metadata") or {}).get("namespace", "")


def of(kind, namespace=None):
    return [d for d in docs if d.get("kind") == kind and (namespace is None or ns(d) == namespace)]


def admits(policy, labels):
    """La regle ouvre 5432 de TARGET a un pod du namespace databases qui porte ces etiquettes."""
    spec = policy.get("spec") or {}
    if (spec.get("endpointSelector") or {}).get("matchLabels") != {"cnpg.io/cluster": TARGET}:
        return False
    for rule in spec.get("ingress") or []:
        ports = [str(p.get("port")) for t in rule.get("toPorts") or [] for p in t.get("ports") or []]
        for source in rule.get("fromEndpoints") or []:
            wanted = dict(source.get("matchLabels") or {})
            space = wanted.pop("k8s:io.kubernetes.pod.namespace", "databases")
            if "5432" in ports and set(source) == {"matchLabels"} and wanted and space == "databases" \
                    and all(labels.get(k) == v for k, v in wanted.items()):
                return True
    return False


roles = {}
for cluster in of("Cluster"):
    if (cluster.get("metadata") or {}).get("name") == TARGET:
        for role in ((cluster.get("spec") or {}).get("managed") or {}).get("roles") or []:
            roles[role.get("name")] = ((role.get("passwordSecret") or {}).get("name"))
sources = {}
for es in of("ExternalSecret", "databases"):
    target = ((es.get("spec") or {}).get("target") or {}).get("name") or (es.get("metadata") or {}).get("name")
    sources.setdefault(target, es)
generators = set((d.get("metadata") or {}).get("name") for d in of("Password", "databases"))
reader = next((r for r in of("Role", "databases") if (r.get("metadata") or {}).get("name") == READER), None)
allowed = set()
for rule in ((reader or {}).get("rules") or []):
    allowed.update(rule.get("resourceNames") or [])
jobs = {(j.get("metadata") or {}).get("name"): j for j in of("Job", "databases")}

apps = []
for database in of("Database"):
    spec = database.get("spec") or {}
    cluster = spec.get("cluster")
    if not str(database.get("apiVersion", "")).startswith("postgresql.cnpg.io/"):
        continue
    if (cluster.get("name") if isinstance(cluster, dict) else cluster) != TARGET:
        continue
    db = spec.get("name") or (database.get("metadata") or {}).get("name")
    apps.append(db)
    secret = roles.get(db)
    if not secret:
        bad("db-without-managed-role", database, "no managed role %s in the cluster %s" % (db, TARGET))
        continue
    if spec.get("owner") != db:
        bad("db-owner-mismatch", database, "owner must be the role %s" % db)
    source = sources.get(secret)
    if not source:
        bad("source-missing", database, "no generated source named %s in namespace databases" % secret)
        continue
    sspec = source.get("spec") or {}
    if sspec.get("refreshPolicy") != "CreatedOnce":
        bad("source-refresh-policy", source, "refreshPolicy must be CreatedOnce")
    if (sspec.get("target") or {}).get("creationPolicy") != "Orphan":
        bad("source-creation-policy", source, "creationPolicy must be Orphan")
    if not ((source.get("metadata") or {}).get("annotations") or {}).get("kube-ops.io/secret-class"):
        bad("source-without-class", source, "annotation kube-ops.io/secret-class is required")
    if (((sspec.get("target") or {}).get("template") or {}).get("data") or {}).get("username") != db:
        bad("source-username", source, "template username must be %s" % db)
    if secret not in generators:
        bad("password-generator-missing", source, "no Password generator named %s" % secret)
    refs = [((i.get("sourceRef") or {}).get("generatorRef") or {}) for i in (sspec.get("dataFrom") or [])]
    if not any(ref.get("name") == secret for ref in refs):
        bad("source-generator-ref", source, "generatorRef must point to the Password %s" % secret)
    if secret not in allowed:
        bad("reader-name-missing", reader or database, "resourceNames of the Role %s must list %s" % (READER, secret))
    if SENTINEL not in allowed:
        bad("reader-sentinel-missing", reader or database, "resourceNames must keep the sentinel %s" % SENTINEL)
    job = jobs.get("pg-shared-homelab-%s-isolation" % db)
    if not job:
        bad("isolation-job-missing", database, "no Job pg-shared-homelab-%s-isolation" % db)
        continue
    read = set()
    containers = (((job.get("spec") or {}).get("template") or {}).get("spec") or {}).get("containers") or []
    for container in containers:
        for env in container.get("env") or []:
            ref = (env.get("valueFrom") or {}).get("secretKeyRef") or {}
            read.add((ref.get("name"), ref.get("key")))
    for key in ("username", "password"):
        if (secret, key) not in read:
            bad("isolation-job-secret-mismatch", job, "the Job must read the key %s of the Secret %s" % (key, secret))
    # Le default deny du cluster jette les paquets d'un Job non admis : la base resterait ouverte a PUBLIC.
    labels = ((((job.get("spec") or {}).get("template") or {}).get("metadata") or {}).get("labels")) or {}
    if not any(admits(policy, labels) for policy in of("CiliumNetworkPolicy", "databases")):
        bad("isolation-job-not-admitted", job, "no CiliumNetworkPolicy admits the pod labels of this Job on port 5432 of %s" % TARGET)

with open(sys.argv[2], "w", encoding="utf-8") as fh:
    for app in sorted(set(apps)):
        fh.write("%s\n" % app)
for line in sorted(set(out)):
    print(line)
sys.exit(1 if out else 0)
PYEOF

# bundle_jsonl <dir> <out> : un objet JSON par document YAML du dossier (les .tmpl sont ignores).
bundle_jsonl() {
  local dir="$1" out="$2" file
  : >"$out"
  for file in "$dir"/*.yaml "$dir"/*.yml; do
    [ -f "$file" ] || continue
    if grep -qE '\{\{-|\.Values|include |toYaml' "$file"; then
      echo "ERROR: $file is a Helm template: not checkable here" >&2
      return 1
    fi
    yq -o=json -I=0 'select(. != null) | {"file": filename, "doc": .}' "$file" >>"$out" ||
      { echo "ERROR: cannot parse $file as YAML" >&2; return 1; }
  done
}

# analyze <dir> : remplit $tmp/violations.txt et $tmp/apps.txt, rend 0 (conforme), 1 (violation)
# ou 2 (illisible).
analyze() {
  local dir="$1" rc=0
  bundle_jsonl "$dir" "$tmp/bundle.jsonl" || return 2
  python3 -I "$tmp/analyze.py" "$tmp/bundle.jsonl" "$tmp/apps.txt" >"$tmp/violations.txt" 2>&1 || rc=$?
  [ "$rc" -le 1 ] || return 2
  return "$rc"
}

# expect_refused <code> <sed-expression> : la variante rompue doit etre refusee pour ce code.
expect_refused() {
  local code="$1" expression="$2" rc=0
  local variant="$tmp/bad-$code"
  mkdir -p "$variant"
  cp "$fx/bundle.yaml" "$variant/bundle.yaml"
  sed -i.bak "$expression" "$variant/bundle.yaml"
  rm "$variant/bundle.yaml.bak"
  analyze "$variant" || rc=$?
  if [ "$rc" != 1 ] || ! grep -q "VIOLATION $code " "$tmp/violations.txt"; then
    echo "SELF-TEST FAIL: the variant $code was not refused for the right reason:" >&2
    cat "$tmp/violations.txt" >&2
    exit 1
  fi
}

# ---------------------------------------------------------------------------------------------
# Fixtures : un bundle conforme, puis une variante rompue par code de violation.
# ---------------------------------------------------------------------------------------------
fx="$tmp/good"
mkdir -p "$fx"
cat >"$fx/bundle.yaml" <<'YAMLEOF'
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata: {name: pg-shared-homelab, namespace: databases}
spec:
  managed:
    roles:
      - {name: probe, ensure: present, login: true, superuser: false, createdb: false, createrole: false, passwordSecret: {name: pg-probe}}
---
apiVersion: generators.external-secrets.io/v1alpha1
kind: Password
metadata: {name: pg-probe, namespace: databases}
spec: {length: 48, digits: 10, symbols: 0, allowRepeat: true}
---
apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata: {name: pg-probe, namespace: databases, annotations: {kube-ops.io/secret-class: T1}}
spec:
  refreshPolicy: CreatedOnce
  target:
    name: pg-probe
    creationPolicy: Orphan
    template:
      engineVersion: v2
      data: {username: probe, password: "{{ .password }}"}
  dataFrom:
    - sourceRef:
        generatorRef: {apiVersion: generators.external-secrets.io/v1alpha1, kind: Password, name: pg-probe}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: {name: eso-k8s-databases-reader, namespace: databases}
rules:
  - apiGroups: [""]
    resources: [secrets]
    verbs: [get]
    resourceNames: [eso-k8s-sentinel-none, pg-probe]
---
apiVersion: postgresql.cnpg.io/v1
kind: Database
metadata: {name: probe, namespace: databases}
spec: {name: probe, owner: probe, cluster: {name: pg-shared-homelab}}
---
apiVersion: batch/v1
kind: Job
metadata: {name: pg-shared-homelab-probe-isolation, namespace: databases, annotations: {argocd.argoproj.io/hook: PostSync}}
spec:
  template:
    metadata: {labels: {app.kubernetes.io/name: pg-shared-homelab-probe-isolation}}
    spec:
      containers:
        - name: isolate
          env:
            - {name: PGUSER, valueFrom: {secretKeyRef: {name: pg-probe, key: username}}}
            - {name: PGPASSWORD, valueFrom: {secretKeyRef: {name: pg-probe, key: password}}}
---
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata: {name: pg-shared-homelab-probe, namespace: databases}
spec:
  endpointSelector: {matchLabels: {cnpg.io/cluster: pg-shared-homelab}}
  ingress:
    - fromEndpoints:
        - matchLabels: {k8s:io.kubernetes.pod.namespace: probe}
        - matchLabels: {app.kubernetes.io/name: pg-shared-homelab-probe-isolation}
      toPorts:
        - ports: [{protocol: TCP, port: "5432"}]
YAMLEOF

# Le bundle conforme est accepte.
if ! analyze "$fx"; then
  echo "SELF-TEST FAIL: the compliant fixture was refused:" >&2
  cat "$tmp/violations.txt" >&2
  exit 1
fi

# Une variante rompue est refusee, pour son propre code.
expect_refused "source-missing" 's/passwordSecret: {name: pg-probe}/passwordSecret: {name: pg-other}/'
expect_refused "reader-name-missing" 's/resourceNames: \[eso-k8s-sentinel-none, pg-probe\]/resourceNames: [eso-k8s-sentinel-none]/'
expect_refused "source-without-class" 's/, annotations: {kube-ops.io\/secret-class: T1}//'
expect_refused "isolation-job-secret-mismatch" 's/{name: pg-probe, key: username}/{name: pg-other, key: username}/'
expect_refused "isolation-job-not-admitted" '/- matchLabels: {app.kubernetes.io\/name: pg-shared-homelab-probe-isolation}/d'

# ---------------------------------------------------------------------------------------------
# Arbre reel : le bundle de pg-shared-homelab.
# ---------------------------------------------------------------------------------------------
if ! analyze "$bundle"; then
  cat "$tmp/violations.txt" >&2
  echo "PG_SHARED_HOMELAB_APP_DATABASE=FAIL" >&2
  exit 1
fi

for app in "${expected_apps[@]}"; do
  grep -qx "$app" "$tmp/apps.txt" ||
    { echo "PG_SHARED_HOMELAB_APP_DATABASE=FAIL reason=base_absente base=$app" >&2; exit 1; }
done
while IFS= read -r app; do
  [ -n "$app" ] || continue
  expected=0
  for expected_app in "${expected_apps[@]}"; do
    [ "$expected_app" = "$app" ] && expected=1
  done
  [ "$expected" = 1 ] ||
    { echo "PG_SHARED_HOMELAB_APP_DATABASE=FAIL reason=base_non_attendue base=$app" >&2; exit 1; }
done <"$tmp/apps.txt"

if command -v shellcheck >/dev/null; then
  shellcheck -s bash "$0" || { echo "PG_SHARED_HOMELAB_APP_DATABASE=FAIL reason=shellcheck" >&2; exit 1; }
fi

echo "PG_SHARED_HOMELAB_APP_DATABASE=PASS (self-test ok, ${#expected_apps[@]} bases: ${expected_apps[*]})"
