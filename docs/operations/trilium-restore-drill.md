# Essai de restauration de Trilium (volume et namespace d'essai)

Statut : **non exécuté** (NOT_PROVEN). Mealie suit les mêmes étapes avec `mealie.db`.

Le composant `k8s/components/sqlite-copie` écrit `sauvegarde/document.db` sur le volume avant le
backup Velero de 02:00 UTC. C'est cette copie qu'on restaure. L'essai crée un volume neuf dans
`restore-trilium`, réseau coupé ; il ne touche ni le namespace ni le volume de `trilium`.

Sur homelab, `kubectl` désigne `just kubectl` depuis `homelab-infra`. `verify`, `preflight` et
`render` viennent de `scripts/velero-restore-drill.sh` (voir `isolated-restore-drills.md`).

## Avant

- Le backup choisi est `Completed`, avec `hooks attempted` égal à 1 et `failed` égal à 0
  (`velero backup describe <B> --details`).
- Le nœud a la place d'un pod de plus. Les étapes gardent un seul pod d'essai à la fois.
- Finir et nettoyer avant 03:17 UTC : le PVC restauré porte les labels de sauvegarde Longhorn.

## 1. Restaurer dans le namespace d'essai

```bash
B=velero-daily-trilium-<AAAAMMJJhhmmss>
bash scripts/velero-restore-drill.sh preflight --source trilium --backup "$B"
bash scripts/velero-restore-drill.sh render --source trilium --backup "$B" > drill.json
kubectl create -f drill.json
R="$(jq -r '.items[] | select(.kind == "Restore") | .metadata.name' drill.json)"
bash scripts/velero-restore-drill.sh verify --restore "$R"   # rejouer jusqu'à PASS
kubectl -n restore-trilium wait --for=condition=Ready pod -l app.kubernetes.io/name=trilium --timeout=600s
P="$(kubectl -n restore-trilium get pod -l app.kubernetes.io/name=trilium -o name)"
CM="$(kubectl -n restore-trilium get "$P" -o jsonpath='{.spec.volumes[?(@.name=="sqlite-copie")].configMap.name}')"
IMAGE="$(kubectl -n restore-trilium get "$P" -o jsonpath='{.spec.containers[?(@.name=="trilium")].image}')"
```

## 2. Contrôler la copie

```bash
kubectl -n restore-trilium exec -i "$P" -c sauvegarde -- python3 -I - <<'PY'
import sqlite3
c = sqlite3.connect("file:/home/node/trilium-data/sauvegarde/document.db?mode=ro", uri=True)
print(c.execute("pragma integrity_check").fetchall())
print("notes", c.execute("select count(*) from notes where isDeleted = 0").fetchone()[0])
PY
```

Attendu : `[('ok',)]` et un nombre de notes plausible. Noter ce nombre.

## 3. Remettre la copie en place, application arrêtée

Aucun Deployment n'existe dans `restore-trilium` : retirer le pod restauré (`$P`) arrête Trilium.
Le retirer et attendre sa disparition. Puis lancer la restauration.

```bash
kubectl apply -f - <<EOF
apiVersion: v1
kind: Pod
metadata: {name: restauration, namespace: restore-trilium}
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
      env: [{name: SQLITE_BASE, value: /home/node/trilium-data/document.db}]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities: {drop: [ALL]}
      resources:
        requests: {cpu: 25m, memory: 32Mi}
        limits: {cpu: 1000m, memory: 128Mi}
      volumeMounts:
        - {name: donnees, mountPath: /home/node/trilium-data}
        - {name: scripts, mountPath: /scripts, readOnly: true}
  volumes:
    - name: donnees
      persistentVolumeClaim: {claimName: trilium-data}
    - name: scripts
      configMap: {name: $CM}
EOF
kubectl -n restore-trilium wait --for=jsonpath='{.status.phase}'=Succeeded pod/restauration --timeout=300s
kubectl -n restore-trilium logs restauration   # attendu : RESTAURATION=OK
```

Retirer le pod `restauration` avant l'étape suivante.

## 4. Démarrer Trilium sur le volume restauré

```bash
kubectl apply -f - <<EOF
apiVersion: v1
kind: Pod
metadata: {name: trilium-essai, namespace: restore-trilium}
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  enableServiceLinks: false
  securityContext:
    fsGroup: 1000
    seccompProfile: {type: RuntimeDefault}
  containers:
    - name: trilium
      image: $IMAGE
      env: [{name: TRILIUM_DATA_DIR, value: /home/node/trilium-data}]
      securityContext:
        runAsUser: 0
        runAsGroup: 0
        capabilities: {add: [SETUID, SETGID]}
      resources:
        requests: {cpu: 25m, memory: 256Mi}
        limits: {cpu: 1000m, memory: 1Gi}
      readinessProbe:
        httpGet: {path: /api/health-check, port: 8080}
      volumeMounts:
        - {name: donnees, mountPath: /home/node/trilium-data}
  volumes:
    - name: donnees
      persistentVolumeClaim: {claimName: trilium-data}
EOF
kubectl -n restore-trilium wait --for=condition=Ready pod/trilium-essai --timeout=300s
kubectl -n restore-trilium port-forward pod/trilium-essai 18080:8080
```

Preuve de fin (niveau USER) : le propriétaire se connecte sur `http://localhost:18080`, ouvre une
note récente et une pièce jointe. Ne pas configurer de synchronisation depuis ce pod.

## 5. Nettoyer

Ce sont des gestes de suppression : ils reviennent au propriétaire. Suivre le paragraphe
« Nettoyage » de `isolated-restore-drills.md`. La classe `longhorn-fast` est en `Retain` : noter
le PV du PVC `trilium-data` de `restore-trilium` avant tout nettoyage. Ce PV et son volume
Longhorn restent après le retrait du namespace et doivent être retirés aussi.

Consigner le résultat dans le registre des opérations d'Atlas (OP-019).
