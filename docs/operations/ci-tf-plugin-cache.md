# Cache de providers OpenTofu des runners CI (PLT-997)

Fiche du volume `homelab-infra-ci-tf-plugin-cache` : ce qu'il porte, l'alerte
qui surveille son remplissage et la procédure de purge.

## Ce que le volume porte

`k8s/optional/github-actions-arc-homelab-infra/tf-plugin-cache-pvc.yaml` : cache
de providers OpenTofu partagé par les jobs `static-ci` de homelab-infra, monté
sur `/opt/tf-plugin-cache` par le scale set `homelab-infra-ci-arc` du namespace
`arc-runners` (`runner-application.yaml`). Un répertoire par version de
provider, écrit une fois puis relu. OpenTofu ne purge jamais ce cache.

Occupation relevée le 15/12 : 1,43 Go sur 10 Gi (RUNTIME, PLT-885). C'est un
cache : aucune sauvegarde ne le couvre, il se reconstruit à la demande. Le PVC
est en `Prune=false,Delete=false` et le volume Longhorn est en `Retain` :
supprimer le PVC laisse un PV `Released` et un volume Longhorn.

## Alerte de remplissage

| Élément | Valeur |
| --- | --- |
| Alerte | `CITfPluginCacheNearlyFull`, `severity: warning`, `automation: human` (la purge demande l'identité d'administration) |
| Règle | `k8s/infrastructure/monitoring/prometheus-stack/ci-tf-plugin-cache-rules.yaml` |
| Seuil | 80 % de la capacité du volume, tenu 1 h |
| Métriques | `longhorn_volume_actual_size_bytes` / `longhorn_volume_capacity_bytes` |
| Contrat | `tests/harness/ci-tf-plugin-cache-test.sh` |

Pourquoi ces métriques : le volume n'est monté que pendant un job. Les séries
`kubelet_volume_stats_*` n'existent que lorsqu'un pod monte le volume : elles
sont absentes au repos, et les alertes génériques du chart qui les lisent
(`KubePersistentVolumeFillingUp`, 3 % libre ou prédiction à 4 jours) ne
couvrent donc ni ce volume au repos ni un seuil à 80 %. Les séries
`longhorn_volume_*` sont publiées par longhorn-manager pour chaque volume,
monté ou non (étiquettes `pvc` et `pvc_namespace`). L'allow-list du
ServiceMonitor Longhorn (`k8s/infrastructure/storage/longhorn/values.yaml`,
PLT-663) les conserve.

`warning` est visible dans Prometheus et dans Alertmanager, il n'est pas notifié
(le receiver par défaut est `null`). Une notification téléphonique demanderait
une route dédiée dans Alertmanager : hors de cette fiche.

## Première vérification (lecture seule)

Le taux de remplissage vu par Longhorn, la même expression que la règle :

```bash
d=$(mktemp -d) &&
promql='max by (pvc) (longhorn_volume_actual_size_bytes{pvc="homelab-infra-ci-tf-plugin-cache"}) / max by (pvc) (longhorn_volume_capacity_bytes{pvc="homelab-infra-ci-tf-plugin-cache"})' &&
encoded=$(python3 -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1]))' "$promql") &&
bash scripts/kubectl-ro.sh get --raw \
  "/api/v1/namespaces/monitoring/services/kube-prometheus-stack-prometheus:9090/proxy/api/v1/query?query=$encoded" \
  >"$d/taux.json" &&
jq -r '.data.result[] | "\(.metric.pvc) \(.value[1])"' "$d/taux.json"
```

La valeur imprimée est un ratio de 0 à 1 (0,8 = seuil de la règle).

Le volume porté par le PVC, et l'état de ses réplicas :

```bash
bash scripts/kubectl-ro.sh get pvc homelab-infra-ci-tf-plugin-cache -n arc-runners \
  -o custom-columns=NAME:.metadata.name,VOLUME:.spec.volumeName,TAILLE:.status.capacity.storage
bash scripts/kubectl-ro.sh get volumes.longhorn.io -n longhorn-system \
  -o custom-columns=NAME:.metadata.name,TAILLE:.spec.size,ETAT:.status.state,ROBUSTESSE:.status.robustness
```

Une réponse vide ou en erreur ne prouve aucun taux : c'est une absence de
mesure, pas un volume sain.

## Procédure de purge

Purger vide le contenu du volume. Le PVC, le PV et le volume Longhorn restent
en place : rien à recréer, le job suivant remplit le cache à nouveau.

La purge écrit dans le cluster : elle demande l'identité d'administration
(Paul ou un agent d'administration mandaté), pas la lecture seule des agents
ordinaires. Les commandes ci-dessous supposent cette identité ; avec
`scripts/kubectl-ro.sh` elles sont refusées, c'est attendu.

1. Vérifier qu'aucun runner `homelab-infra` n'est en cours, sinon attendre : les
   providers d'un job en cours sont des liens vers ce cache, la purge peut le
   faire échouer.

   ```bash
   bash scripts/kubectl-ro.sh get pods -n arc-runners
   ```

2. Écrire le manifeste du pod ponctuel ci-dessous dans un fichier temporaire,
   puis l'appliquer avec l'identité d'administration du cluster (`cd
   ../homelab-infra && just kubectl apply -f "$d/purge.yaml"` pour un agent
   d'administration mandaté). Le pod tourne sous l'identité du runner
   (`runAsUser: 1001`, `fsGroup: 1001`) : les fichiers du cache lui
   appartiennent.

```bash
d=$(mktemp -d) &&
cat >"$d/purge.yaml" <<'YAML'
apiVersion: v1
kind: Pod
metadata:
  name: tf-plugin-cache-purge
  namespace: arc-runners
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 1001
    runAsGroup: 1001
    fsGroup: 1001
    fsGroupChangePolicy: OnRootMismatch
    seccompProfile: {type: RuntimeDefault}
  containers:
    - name: purge
      image: busybox:1.38@sha256:a46257e06c82ad85242d0d38077d0a52d9896389ca60a1a59d3463db586e5fa4
      command: ["sh", "-c", "find /opt/tf-plugin-cache -mindepth 1 -maxdepth 1 -exec rm -rf {} + && ls -A /opt/tf-plugin-cache | wc -l && df -h /opt/tf-plugin-cache"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities: {drop: ["ALL"]}
      resources:
        requests: {cpu: 10m, memory: 32Mi}
        limits: {cpu: 200m, memory: 128Mi}
      volumeMounts:
        - {name: tf-plugin-cache, mountPath: /opt/tf-plugin-cache}
  volumes:
    - name: tf-plugin-cache
      persistentVolumeClaim:
        claimName: homelab-infra-ci-tf-plugin-cache
YAML
```

3. Lire la sortie du pod (lecture seule) :

   ```bash
   bash scripts/kubectl-ro.sh logs pod/tf-plugin-cache-purge -n arc-runners
   ```

   La ligne `0` (nombre d'entrées restantes) suivie d'un `df` revenu à quelques
   pour cent prouvent la purge. Un pod en échec ou un log illisible ne prouve
   rien.

4. Supprimer le pod ponctuel avec la même identité d'administration
   (`just kubectl delete pod/tf-plugin-cache-purge -n arc-runners`).

5. Rendre les blocs libérés à Longhorn. `longhorn_volume_actual_size_bytes`
   compte les blocs alloués : effacer des fichiers ne le fait pas baisser.
   Vérifier d'abord que le volume n'a aucun snapshot (un snapshot retient ses
   blocs, le trim ne les rend pas) :

   ```bash
   bash scripts/kubectl-ro.sh get snapshots.longhorn.io -n longhorn-system \
     -o custom-columns=NAME:.metadata.name,VOLUME:.spec.volume
   ```

   Puis, dans l'interface Longhorn, lancer « Trim Filesystem » sur le volume
   pendant qu'un job le monte (l'action exige un volume attaché et monté).
   L'alerte se résout quand le taux mesuré repasse sous 80 %.

Ne jamais supprimer le PVC ni le volume Longhorn pour purger le cache :
`Prune=false,Delete=false` et `Retain` laisseraient un volume orphelin, et
recréer le volume fait perdre le cache pour tous les jobs. Une suppression de
PVC ou de volume suit la fiche du PVC et le registre des opérations.

## Preuve

| Niveau | Ce que ce niveau établit | Comment |
| --- | --- | --- |
| STATIC | la règle, son enregistrement Kustomize, l'allow-list Longhorn et la fiche | `tests/harness/ci-tf-plugin-cache-test.sh`, `tests/harness/monitoring-cardinality-drop-test.sh`, `tests/harness/prometheus-rule-contract-test.sh` |
| CI | les contrats ci-dessus passent sur la PR | CI de la PR |
| RECONCILED | Argo a appliqué la règle | `just verify-delivery homelab infra-monitoring-prometheus-stack` |
| RUNTIME | l'alerte s'évalue au repos, sans pod qui monte le volume | `longhorn_volume_actual_size_bytes{pvc="homelab-infra-ci-tf-plugin-cache"}` dans Prometheus |

État à la livraison de la PR : STATIC et CI. RECONCILED et RUNTIME restent à
produire après le merge ; ce document ne les affirme pas. La purge n'a pas été
exécutée : aucune suppression n'entre dans PLT-997.
