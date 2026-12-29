# Évalue les validations de admin-ia-guard avec cel-python (pip install cel-python). Sans celpy : SKIP, non bloquant.
# Sémantique cel-python, pas celle de l'API server : la compilation réelle reste à voir en CI (kustomize + dry-run) et au premier essai.
import re, sys, yaml
try:
    import celpy
except ImportError:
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
cases = [
 ("conditions", 0, req(), {}, True),
 # (validation index, request, object, attendu=autorisé)
 ("delete pvc", 0, req("DELETE", "", "persistentvolumeclaims"), None, False),
 ("delete pod", 0, req("DELETE", "", "pods"), None, True),
 ("delete job", 0, req("DELETE", "batch", "jobs"), None, True),
 ("delete cnpg", 0, req("DELETE", "postgresql.cnpg.io", "clusters"), None, False),
 ("create rolebinding", 1, req("CREATE", "rbac.authorization.k8s.io", "rolebindings"), None, False),
 ("update admission policy", 1, req("UPDATE", "admissionregistration.k8s.io", "validatingadmissionpolicies"), None, False),
 ("update own sa", 1, req("UPDATE", "", "serviceaccounts", ns="admin-ia"), None, False),
 ("delete namespace", 1, req("DELETE", "", "namespaces"), None, False),
 ("create namespace", 1, req("CREATE", "", "namespaces"), None, True),
 ("patch deployment", 1, req("UPDATE", "apps", "deployments"), None, True),
 ("exec", 2, req("CREATE", "", "pods", "exec"), None, False),
 ("eviction", 2, req("CREATE", "", "pods", "eviction"), None, False),
 ("token", 2, req("CREATE", "", "serviceaccounts", "token"), None, False),
 ("log", 2, req("CONNECT", "", "pods", "log"), None, True),
 ("clean pod", 3, req(), {"spec": pod()}, True),
 ("hostPath pod", 3, req(), {"spec": pod(volumes=[{"name": "v", "hostPath": {"path": "/"}}])}, False),
 ("hostPID deploy", 3, req("CREATE", "apps", "deployments"), {"spec": {"template": {"spec": pod(hostPID=True)}}}, False),
 ("privileged cronjob", 3, req("CREATE", "batch", "cronjobs"), {"spec": {"jobTemplate": {"spec": {"template": {"spec": pod(c={"securityContext": {"privileged": True}})}}}}}, False),
 ("clean deploy", 3, req("CREATE", "apps", "deployments"), {"spec": {"template": {"spec": pod()}}}, True),
 ("delete (no podspec)", 3, req("DELETE", "", "pods"), None, True),
 ("create job secretKeyRef", 4, req("CREATE", "batch", "jobs"), {"spec": {"template": {"spec": pod(c={"env": [{"name": "a", "valueFrom": {"secretKeyRef": {"name": "s", "key": "k"}}}]})}}}, False),
 ("create pod secret volume", 4, req(), {"spec": pod(volumes=[{"name": "v", "secret": {"secretName": "s"}}])}, False),
 ("update deploy keeps secretKeyRef (limite connue)", 4, req("UPDATE", "apps", "deployments"), {"spec": {"template": {"spec": pod(c={"envFrom": [{"secretRef": {"name": "s"}}]})}}}, True),
 ("create clean job", 4, req("CREATE", "batch", "jobs"), {"spec": {"template": {"spec": pod()}}}, True),
]
fails = 0
for name, idx, r, obj, want in cases:
    if name == "conditions": continue
    expr = vap["spec"]["validations"][idx]["expression"]
    act = {"request": r, "object": obj}
    try: got = run(expr, act)
    except Exception as e: print("ERR ", name, repr(e)[:200]); fails += 1; continue
    ok = got == want
    print(("ok   " if ok else "FAIL ") + name); fails += (not ok)
# l'identité visée
m = vap["spec"]["matchConditions"][0]["expression"]
print("ok   matchCondition" if run(m, {"request": req()}) and not run(m, {"request": req(user="system:serviceaccount:agent-operator:agent-operator")}) else "FAIL matchCondition")
sys.exit(1 if fails else 0)
