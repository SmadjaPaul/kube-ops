#!/usr/bin/env bash
# Contrat statique de l'identité admin IA (homelab-infra docs/architecture/admin-ia.md) : les trois limites de Paul
# (pas de suppression de données, pas de redémarrage de l'hôte, pas de changement de ses propres droits) tiennent
# dans les droits Kubernetes, le garde-fou d'admission et le jeu de contrôles du renouvellement. Aucun cluster.
# Usage : bash tests/agent-guard/admin-ia-contract-test.sh   (python3 + PyYAML)
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
cd "$ROOT"
exec python3 -I - <<'PY'
import glob, re, sys, yaml

fails = 0
def ok(m): print("ok  ", m)
def ko(m):
    global fails; fails += 1; print("FAIL", m, file=sys.stderr)
def check(m, c): ok(m) if c else ko(m)

D = "k8s/infrastructure/security/admin-ia"
docs = [d for f in glob.glob(D + "/*.yaml") for d in yaml.safe_load_all(open(f)) if d]
role = next(d for d in docs if d["kind"] == "ClusterRole" and d["metadata"]["name"] == "admin-ia-write")

# 1. Aucun delete hors pods, jobs, replicasets.
DELETABLE = {"pods", "jobs", "replicasets"}
bad = [(r["resources"], r["apiGroups"]) for r in role["rules"]
       if ("delete" in r["verbs"] or "deletecollection" in r["verbs"] or "*" in r["verbs"])
       and not set(r["resources"]) <= DELETABLE]
check("delete limité à pods, jobs, replicasets", not bad)
check("aucun deletecollection", all("deletecollection" not in r["verbs"] for r in role["rules"]))

# 2. Pas de Secret, pas de droits RBAC, pas de nodes, pas de sous-ressource dangereuse, pas de verbe d'escalade.
res = {x for r in role["rules"] for x in r["resources"]}
groups = {g for r in role["rules"] for g in r["apiGroups"]}
verbs = {v for r in role["rules"] for v in r["verbs"]}
check("aucun Secret", "secrets" not in res)
check("aucun argoproj.io ni external-secrets.io en écriture", not ({"argoproj.io", "external-secrets.io"} & groups))
check("aucun resources * (rôle minimal)", all("*" not in r["resources"] for r in role["rules"]))
check("aucun PVC, quota, réseau, CRD, namespaces dans le rôle d'écriture",
      not ({"persistentvolumeclaims", "persistentvolumes", "namespaces", "resourcequotas", "limitranges", "serviceaccounts", "daemonsets"} & res)
      and groups <= {"", "apps", "batch"})
check("aucun verbe d'écriture sur le groupe core hors configmaps, services, pods",
      all(set(r["resources"]) <= {"configmaps", "services", "pods", "pods/log"} for r in role["rules"] if r["apiGroups"] == [""]))
check("aucun groupe RBAC ni admission", not ({"rbac.authorization.k8s.io", "admissionregistration.k8s.io"} & groups))
check("aucun nodes", not any(x.startswith("nodes") for x in res))
check("aucun exec, attach, portforward, eviction, token", not any(re.search(r"exec|attach|portforward|eviction|token", x) for x in res))
check("aucun bind, escalate, impersonate, *", not ({"bind", "escalate", "impersonate", "*"} & verbs))
# apiGroups avec resources "*" : create/update/patch seulement
star = [r for r in role["rules"] if "*" in r["resources"]]
check("resources * sans delete", all("delete" not in r["verbs"] for r in star))

# 3. Aucun ClusterRoleBinding d'écriture ; lecture liée au ServiceAccount (pas au groupe) ; écriture = scope.tsv.
crbs = [d for d in docs if d["kind"] == "ClusterRoleBinding"]
check("aucun ClusterRoleBinding vers admin-ia-write", all(b["roleRef"]["name"] != "admin-ia-write" for b in crbs))
check("ClusterRoleBinding : lecture seule, ServiceAccount admin-ia exact",
      crbs and all(b["roleRef"]["name"] == "agent-operator-cluster-read" and len(b["subjects"]) == 1 and
                   b["subjects"][0] == {"kind": "ServiceAccount", "name": "admin-ia", "namespace": "admin-ia"} for b in crbs))
check("pas de rôle cluster-admin ni admin", all(b["roleRef"]["name"] not in ("cluster-admin", "admin", "edit") for b in crbs))
scope = sorted(l.split("\t")[0] for l in open("k8s/infrastructure/security/agent-operator/scope.tsv") if l.strip() and not l.startswith("#"))
rbs = [d for d in yaml.safe_load_all(open("k8s/applications/platform/agent-operator-access/admin-ia-rolebindings.yaml")) if d]
check("RoleBindings d'écriture = scope.tsv", sorted(d["metadata"]["namespace"] for d in rbs) == scope)
check("RoleBindings : rôle et sujet exacts", all(
    d["roleRef"]["name"] == "admin-ia-write" and d["roleRef"]["kind"] == "ClusterRole" and
    d["subjects"] == [{"kind": "ServiceAccount", "name": "admin-ia", "namespace": "admin-ia"}] for d in rbs))
check("admin-ia et admin-ia-renewer hors scope.tsv", not ({"admin-ia", "admin-ia-renewer", "argocd", "kube-system", "auth", "optio"} & set(scope)))
vp = open(D + "/view-per-namespace.yaml").read()
check("lecture view liée au ServiceAccount", '"kind": "ServiceAccount", "name": "admin-ia"' in vp and "Group" not in vp.split("subjects")[1])

# 4. Garde-fou d'admission.
vap = next(d for d in docs if d["kind"] == "ValidatingAdmissionPolicy")
txt = yaml.dump(vap)
for needle in ("admin-ia", "DELETE", "rbac.authorization.k8s.io", "eviction", "hostPath", "privileged", "hostPID",
               "ownerReferences", "finalizers", "persistentVolumeClaimRetentionPolicy", "serviceAccountName",
               "secretKeyRef", "capabilities", "hostPort", "nodeName", "ephemeralcontainers"):
    check("policy mentionne " + needle, needle in txt)
check("policy failurePolicy Fail", vap["spec"]["failurePolicy"] == "Fail")

# 5. Renouvellement : contrôles can-i des trois limites, écriture après les contrôles, jeton jamais affiché.
sh = open(D + "/renewer/renew.sh").read()
for c in ("can no delete persistentvolumeclaims", "can no delete namespaces", "can no get secrets",
          "can no patch nodes", "can no create pods --subresource=eviction", "can no create clusterrolebindings",
          "can no create serviceaccounts --subresource=token", "can no impersonate users", "can yes get nodes"):
    check("renew.sh : " + c, c in sh)
check("écriture Doppler après les contrôles", sh.index("contrôles refusés") < sh.index("--data @-"))
check("KUBECONFIG remis à zéro à chaque harness", "unset KUBECONFIG" in sh)
check("jeton jamais affiché", not re.search(r'echo[^|\n]*(\$token|kubeconfig")', sh))
check("un seul ServiceAccount admin-ia", [d["metadata"]["name"] for d in docs if d["kind"] == "ServiceAccount"] == ["admin-ia"])
check("jti de chaque jeton journalisé", "jti=" in sh and 'echo "HARNESS $h' in sh)
rr = yaml.safe_load_all(open(D + "/renewer/rbac.yaml"))
rl = next(d for d in rr if d["kind"] == "Role")
check("TokenRequest limité aux ServiceAccount des harnesses",
      rl["rules"][0]["resourceNames"] == ["admin-ia"] and rl["rules"][0]["verbs"] == ["create"])

# 6. Authentik : compte de service, jamais superuser, jamais de jeton en clair.
bp = open("k8s/infrastructure/auth/authentik/extra/blueprints/identity-admin-ia.yaml").read()
check("blueprint : service_account", "type: service_account" in bp)
check("blueprint : groupe non superuser", re.search(r"name: admin-ia\n\s+is_superuser: false", bp) is not None)
check("blueprint : jeton par !Env", "key: !Env ADMIN_IA_CLAUDE_CODE_AUTHENTIK_TOKEN" in bp)
check("blueprint : un jeton nommé par harness", "identifier: admin-ia-claude-code" in bp and "username: admin-ia\n" in bp)
check("blueprint : aucun droit d'écriture Authentik", not re.search(r"permissions:(?:\n\s+- [\w.]+)*\n\s+- authentik_\w+\.(add|change|delete)_", bp))
argo = open("k8s/infrastructure/controllers/argocd/values.yaml").read()
check("Argo CD : aucun droit admin-ia (la lecture passe par kubectl)", "admin-ia" not in argo)
check("Authentik : aucune liaison admin-ia sur l'application Argo CD",
      "admin-ia" not in open("k8s/infrastructure/auth/authentik/extra/blueprints/apps-argocd.yaml").read())
import os, subprocess, tempfile
check("renew.sh : WRITE_NS dans scope.tsv", re.search(r"^WRITE_NS=(\S+)", sh, re.M).group(1) in scope)
check("renew.sh : droits d'écriture contrôlés dans WRITE_NS, jamais dans argocd",
      all("-n argocd" not in l for l in sh.splitlines() if l.strip().startswith("can yes") and ("patch" in l or "create" in l or "delete" in l)))
py = sys.executable
if subprocess.run([py, "-I", "-c", "import celpy"], capture_output=True).returncode:
    # Sans cel-python, les expressions du garde-fou ne seraient pas jouées : en CI, on l'installe (même version que oke-baseline).
    if os.environ.get("CI"):
        venv = tempfile.mkdtemp(prefix="admin-ia-cel-")
        subprocess.run([sys.executable, "-m", "venv", venv], check=False)
        subprocess.run([venv + "/bin/pip", "install", "--quiet", "--disable-pip-version-check", "cel-python==0.5.0", "pyyaml==6.0.4"], check=False)
        py = venv + "/bin/python"
r = subprocess.run([py, "-I", "tests/agent-guard/admin-ia-cel.py"], env={**os.environ, "ADMIN_IA_CEL_REQUIRED": "1" if os.environ.get("CI") else ""})
if r.returncode: ko("expressions CEL du garde-fou")
sys.exit(1 if fails else 0)
PY
