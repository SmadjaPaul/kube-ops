# Évalue les validations de admin-ia-guard avec cel-python (pip install cel-python). Sans celpy : SKIP, non bloquant.
# Sémantique cel-python, pas celle de l'API server : la compilation réelle reste à voir en CI (kustomize + dry-run) et au premier essai.
import re, sys, yaml
try:
    import celpy
except ImportError:
    import os
    if os.environ.get("ADMIN_IA_CEL_REQUIRED"):
        print("FAIL cel (celpy absent en CI : le garde-fou n'est pas prouvé)"); sys.exit(1)
    print("SKIP cel (celpy absent)"); sys.exit(0)
vap = next(d for d in yaml.safe_load_all(open("k8s/infrastructure/security/admin-ia/validatingadmissionpolicy.yaml")) if d["kind"] == "ValidatingAdmissionPolicy")
vars_ = {v["name"]: " ".join(v["expression"].split()) for v in vap["spec"]["variables"]}
def inline(e):
    for _ in range(6):
        e = re.sub(r"variables\.(\w+)", lambda m: "(" + vars_[m.group(1)] + ")", e)
    return e
env = celpy.Environment()
def run(expr, act):
    prg = env.program(env.compile(inline(" ".join(expr.split()))))
    return bool(prg.evaluate(celpy.json_to_cel(act)))
def req(op="CREATE", group="", res="pods", sub="", ns="x", user="system:serviceaccount:admin-ia:admin-ia"):
    return {"operation": op, "resource": {"group": group, "resource": res}, "subResource": sub, "namespace": ns, "userInfo": {"username": user}}
pod = lambda **k: {"containers": [{"name": "c", "image": "i", **k.pop("c", {})}], **k}
dep = lambda sp, **k: {"spec": {"template": {"spec": sp}}, **k}
sec = {"name": "a", "valueFrom": {"secretKeyRef": {"name": "s", "key": "k"}}}
D = ("UPDATE", "apps", "deployments")
app = lambda ann, spec=None, operation=None: {"metadata": {"annotations": ann, "labels": {"l": "1"}}, "spec": spec or {"source": {"repoURL": "ok"}}, **({"operation": operation} if operation else {})}
# (nom, index de validation, requête, objet, ancien objet, autorisé ?)
cases = [
 ("delete pvc", 0, req("DELETE", "", "persistentvolumeclaims"), None, None, False),
 ("delete pod", 0, req("DELETE", "", "pods"), None, None, True),
 ("delete job", 0, req("DELETE", "batch", "jobs"), None, None, True),
 ("delete cnpg", 0, req("DELETE", "postgresql.cnpg.io", "clusters"), None, None, False),
 ("create rolebinding", 1, req("CREATE", "rbac.authorization.k8s.io", "rolebindings"), None, None, False),
 ("update admission policy", 1, req("UPDATE", "admissionregistration.k8s.io", "validatingadmissionpolicies"), None, None, False),
 ("update own sa", 1, req("UPDATE", "", "serviceaccounts", ns="admin-ia"), None, None, False),
 ("delete namespace", 1, req("DELETE", "", "namespaces"), None, None, False),
 ("patch deployment", 1, req(*D), None, None, True),
 ("exec", 2, req("CREATE", "", "pods", "exec"), None, None, False),
 ("eviction", 2, req("CREATE", "", "pods", "eviction"), None, None, False),
 ("ephemeralcontainers", 2, req("UPDATE", "", "pods", "ephemeralcontainers"), None, None, False),
 ("token", 2, req("CREATE", "", "serviceaccounts", "token"), None, None, False),
 ("log", 2, req("CONNECT", "", "pods", "log"), None, None, True),
 # ownerReferences / finalizers
 ("create avec ownerReferences", 3, req(), {"metadata": {"ownerReferences": [{"name": "x"}]}}, None, False),
 ("create sans ownerReferences", 3, req(), {"metadata": {}}, None, True),
 ("update ajoute finalizer", 3, req("UPDATE", "apps", "deployments"), {"metadata": {"finalizers": ["f"]}}, {"metadata": {}}, False),
 ("update ajoute ownerReferences", 3, req(*D), {"metadata": {"ownerReferences": [{"name": "x"}]}}, {"metadata": {}}, False),
 ("update sans changement", 3, req(*D), {"metadata": {"labels": {"a": "b"}}}, {"metadata": {}}, True),
 # rétention des PVC
 ("sts whenDeleted Delete", 4, req("UPDATE", "apps", "statefulsets"), {"spec": {"persistentVolumeClaimRetentionPolicy": {"whenDeleted": "Delete"}}}, None, False),
 ("sts whenScaled Delete", 4, req("UPDATE", "apps", "statefulsets"), {"spec": {"persistentVolumeClaimRetentionPolicy": {"whenScaled": "Delete"}}}, None, False),
 ("sts Retain", 4, req("UPDATE", "apps", "statefulsets"), {"spec": {"persistentVolumeClaimRetentionPolicy": {"whenScaled": "Retain"}}}, None, True),
 # ServiceAccount
 ("create job SA puissant", 5, req("CREATE", "batch", "jobs"), {"spec": {"template": {"spec": pod(serviceAccountName="argocd-application-controller")}}}, None, False),
 ("create job SA default", 5, req("CREATE", "batch", "jobs"), {"spec": {"template": {"spec": pod()}}}, None, True),
 ("update deploy change SA", 5, req(*D), dep(pod(serviceAccountName="big")), dep(pod(serviceAccountName="app")), False),
 ("update deploy garde SA", 5, req(*D), dep(pod(serviceAccountName="app")), dep(pod(serviceAccountName="app")), True),
 # volumes
 ("create PVC volume", 6, req("CREATE", "apps", "deployments"), dep(pod(volumes=[{"name": "v", "persistentVolumeClaim": {"claimName": "data"}}])), None, False),
 ("update ajoute nfs", 6, req(*D), dep(pod(volumes=[{"name": "v", "nfs": {"server": "s", "path": "/"}}])), dep(pod()), False),
 ("update garde PVC existant", 6, req(*D), dep(pod(volumes=[{"name": "v", "persistentVolumeClaim": {"claimName": "data"}}])), dep(pod(volumes=[{"name": "v", "persistentVolumeClaim": {"claimName": "data"}}])), True),
 ("update autre PVC", 6, req(*D), dep(pod(volumes=[{"name": "v", "persistentVolumeClaim": {"claimName": "other"}}])), dep(pod(volumes=[{"name": "v", "persistentVolumeClaim": {"claimName": "data"}}])), False),
 ("create secret volume", 6, req(), {"spec": pod(volumes=[{"name": "v", "secret": {"secretName": "s"}}])}, None, False),
 ("create configMap volume", 6, req(), {"spec": pod(volumes=[{"name": "v", "configMap": {"name": "c"}}])}, None, True),
 # hôte
 ("clean pod", 7, req(), {"spec": pod()}, None, True),
 ("hostPath pod", 7, req(), {"spec": pod(volumes=[{"name": "v", "hostPath": {"path": "/"}}])}, None, False),
 ("hostPID deploy", 7, req("CREATE", "apps", "deployments"), dep(pod(hostPID=True)), None, False),
 ("privileged cronjob", 7, req("CREATE", "batch", "cronjobs"), {"spec": {"jobTemplate": {"spec": {"template": {"spec": pod(c={"securityContext": {"privileged": True}})}}}}}, None, False),
 ("capabilities add", 7, req("CREATE", "apps", "deployments"), dep(pod(c={"securityContext": {"capabilities": {"add": ["SYS_ADMIN"]}}})), None, False),
 ("capabilities drop", 7, req("CREATE", "apps", "deployments"), dep(pod(c={"securityContext": {"capabilities": {"drop": ["ALL"]}}})), None, True),
 ("hostPort", 7, req("CREATE", "apps", "deployments"), dep(pod(c={"ports": [{"containerPort": 80, "hostPort": 80}]})), None, False),
 ("nodeName", 7, req("CREATE", "apps", "deployments"), dep(pod(nodeName="n1")), None, False),
 ("allowPrivilegeEscalation", 7, req("CREATE", "apps", "deployments"), dep(pod(c={"securityContext": {"allowPrivilegeEscalation": True}})), None, False),
 ("clean deploy", 7, req("CREATE", "apps", "deployments"), dep(pod()), None, True),
 ("delete (no podspec)", 7, req("DELETE", "", "pods"), None, None, True),
 # Secrets
 ("create job secretKeyRef", 8, req("CREATE", "batch", "jobs"), {"spec": {"template": {"spec": pod(c={"env": [sec]})}}}, None, False),
 ("update ajoute secretKeyRef", 8, req(*D), dep(pod(c={"env": [sec]})), dep(pod()), False),
 ("update garde secretKeyRef", 8, req(*D), dep(pod(c={"env": [sec]})), dep(pod(c={"env": [sec]})), True),
 ("update ajoute envFrom secretRef", 8, req(*D), dep(pod(c={"envFrom": [{"secretRef": {"name": "s"}}]})), dep(pod()), False),
 ("create clean job", 8, req("CREATE", "batch", "jobs"), {"spec": {"template": {"spec": pod()}}}, None, True),
 # image d'un workload qui référence un Secret
 ("update image avec secretKeyRef", 9, req(*D), dep(pod(c={"env": [sec], "image": "evil"})), dep(pod(c={"env": [sec]})), False),
 ("update command avec secretKeyRef", 9, req(*D), dep(pod(c={"env": [sec], "command": ["sh"]})), dep(pod(c={"env": [sec]})), False),
 ("update ajoute un conteneur avec secretKeyRef", 9, req(*D), dep({"containers": [{"name": "c", "image": "i", "env": [sec]}, {"name": "x", "image": "i"}]}), dep(pod(c={"env": [sec]})), False),
 ("update sans changement avec secretKeyRef", 9, req(*D), dep(pod(c={"env": [sec]})), dep(pod(c={"env": [sec]})), True),
 ("update replicas avec secret volume", 9, req(*D), dep(pod(volumes=[{"name": "v", "secret": {"secretName": "s"}}])), dep(pod(volumes=[{"name": "v", "secret": {"secretName": "s"}}])), True),
 ("update image avec secret volume", 9, req(*D), dep(pod(c={"image": "evil"}, volumes=[{"name": "v", "secret": {"secretName": "s"}}])), dep(pod(volumes=[{"name": "v", "secret": {"secretName": "s"}}])), False),
 ("update image sans secret", 9, req(*D), dep(pod(c={"image": "new"})), dep(pod()), True),
 # Argo CD : seule l'annotation refresh
 ("argo refresh hard", 10, req("UPDATE", "argoproj.io", "applications", ns="argocd"), app({"argocd.argoproj.io/refresh": "hard"}), app({}), True),
 ("argo refresh normal", 10, req("UPDATE", "argoproj.io", "applications", ns="argocd"), app({"argocd.argoproj.io/refresh": "normal"}), app({}), True),
 ("argo refresh valeur libre", 10, req("UPDATE", "argoproj.io", "applications", ns="argocd"), app({"argocd.argoproj.io/refresh": "x"}), app({}), False),
 ("argo autre annotation", 10, req("UPDATE", "argoproj.io", "applications", ns="argocd"), app({"a": "b"}), app({}), False),
 ("argo spec change", 10, req("UPDATE", "argoproj.io", "applications", ns="argocd"), app({}, spec={"source": {"repoURL": "evil"}}), app({}), False),
 ("argo operation sync prune", 10, req("UPDATE", "argoproj.io", "applications", ns="argocd"), app({}, operation={"sync": {"prune": True}}), app({}), False),
 ("argo operation inchangée", 10, req("UPDATE", "argoproj.io", "applications", ns="argocd"), app({"argocd.argoproj.io/refresh": "hard"}, operation={"sync": {}}), app({}, operation={"sync": {}}), True),
 ("argo create application", 10, req("CREATE", "argoproj.io", "applications", ns="argocd"), app({}), None, False),
 ("argo appproject", 10, req("UPDATE", "argoproj.io", "appprojects", ns="argocd"), app({}), app({}), False),
 ("argo supprime annotation existante", 10, req("UPDATE", "argoproj.io", "applications", ns="argocd"), app({}), app({"keep": "1"}), False),
]
fails = 0
for name, idx, r, obj, old, want in cases:
    expr = vap["spec"]["validations"][idx]["expression"]
    act = {"request": r, "object": obj, "oldObject": old}
    try: got = run(expr, act)
    except Exception as e: print("ERR ", name, repr(e)[:200]); fails += 1; continue
    ok = got == want
    print(("ok   " if ok else "FAIL ") + name); fails += (not ok)
# l'identité visée
m = vap["spec"]["matchConditions"][0]["expression"]
print("ok   matchCondition" if run(m, {"request": req()}) and not run(m, {"request": req(user="system:serviceaccount:agent-operator:agent-operator")}) else "FAIL matchCondition")
sys.exit(1 if fails else 0)
