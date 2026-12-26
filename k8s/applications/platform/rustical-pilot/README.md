# RustiCal pilot

This is a bounded private RustiCal pilot. It uses the reviewed RustiCal image,
route, NetworkPolicy, OIDC contract, durable PVC and Velero schedule, with
synthetic data only. No family data belongs here.

## Backup and restore

A Velero pre-backup hook (sidecar `sauvegarde`) writes a consistent copy to
`sauvegarde/db.sqlite3` on the data volume with the SQLite online backup API.
Do not trust the raw `db.sqlite3` of a file-level backup: it can be torn. A
failed hook makes the backup `PartiallyFailed` and keeps the previous copy.
The RustiCal image is `FROM scratch` (upstream Dockerfile, v0.20.3): it has no
shell and no sqlite, so the hook and the restore run in a Python container.

### Restore the copy on the data volume

On homelab, `kubectl` below means `just kubectl` from `homelab-infra`.
If the volume itself is lost, restore it with Velero first. For an older copy,
restore an older backup in an isolated namespace: each night overwrites it.
`restaurer-sqlite.py` moves the current files aside and deletes nothing.

**1. Stop RustiCal through Git** (Argo CD selfHeal would undo a `kubectl scale`).
Open a PR that adds these lines to `kustomization.yaml` in this folder, then
merge it:

```yaml
replicas:
  - name: rustical
    count: 0
```

**2. Restore.** The block stops at the first failed command.

```bash
(
set -eu
test "$(kubectl -n rustical-pilot get deployment rustical -o jsonpath='{.spec.replicas}')" = 0
kubectl -n rustical-pilot wait --for=delete pod -l app.kubernetes.io/name=rustical --timeout=600s
scripts="$(kubectl -n rustical-pilot get deployment rustical -o jsonpath='{.spec.template.spec.volumes[?(@.name=="scripts")].configMap.name}')"
kubectl apply -f - <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: rustical-restauration
  namespace: rustical-pilot
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 1000
    runAsGroup: 1000
    fsGroup: 1000
    seccompProfile: {type: RuntimeDefault}
  containers:
    - name: restauration
      image: python:3.14.5-alpine3.22@sha256:1a5f0303fd8941565b5bbda3fac2345148a9fd8245d575c2971ccefcd77c78f6
      command: ["python3", "-I", "/scripts/restaurer-sqlite.py"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities: {drop: [ALL]}
      resources:
        requests: {cpu: 25m, memory: 32Mi}
        limits: {cpu: 500m, memory: 128Mi}
      volumeMounts:
        - {name: state, mountPath: /var/lib/rustical}
        - {name: scripts, mountPath: /scripts, readOnly: true}
  volumes:
    - name: state
      persistentVolumeClaim: {claimName: rustical-data-bulk}
    - name: scripts
      configMap: {name: $scripts}
EOF
kubectl -n rustical-pilot wait --for=jsonpath='{.status.phase}'=Succeeded pod/rustical-restauration --timeout=180s
sortie="$(kubectl -n rustical-pilot logs rustical-restauration)"
echo "$sortie"
echo "$sortie" | grep -q '^RESTAURATION=OK'
)
echo "exit=$?"
```

**If `exit` is not 0, STOP**: the restore is not proven. Read
`kubectl -n rustical-pilot logs rustical-restauration`, then do step 3 anyway.

**3. Return.**

```bash
kubectl -n rustical-pilot delete pod rustical-restauration --ignore-not-found
```

Then merge the revert of the step 1 PR and check:

```bash
kubectl -n rustical-pilot rollout status deployment rustical --timeout=600s
```

PILOT_GO requires:

- ESO Ready for both the Authentik blueprint Secret and runtime Secret;
- two-user OIDC login/logout and group authorization proof;
- synthetic CalDAV/CardDAV create/read/update/delete checks; and
- a simple rollback path through GitOps.

FAMILY_GO additionally requires all of:

- a SQLite database plus WAL-consistent backup and restore proof;
- CPU, RAM and disk-write measurements; and
- revalidation of the restored calendar and contact through CalDAV/CardDAV.
