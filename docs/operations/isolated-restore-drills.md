# Drills de restauration isolés : base Authentik et Velero paramétrable

Statut au 2026-12-07 : base Authentik `PASS` (RUNTIME, PLT-703). Preuve de
restauration `NOT_PROVEN` pour les volumes Velero de karakeep, mealie, trilium,
vikunja (fichiers), sure (stockage), matrix (media) et fleet (MySQL).

Drill Authentik du 2026-12-07 : `apply` à 18:31:22Z, `AUTHENTIK_RESTORE=PASS` à
18:39:24Z (8 min 02 s), dernière transaction rejouée à 18:30:55Z (27 s avant
`apply` ; `archive_timeout` vaut 900 s, compter jusqu'à 15 min de perte).

Les deux drills écrivent dans le cluster (création d'objets). Ils demandent donc
une identité d'écriture : Paul, ou un agent qui a ce mandat. Les commandes de
préparation et de vérification restent en lecture seule (`scripts/kubectl-ro.sh`).

## Base Authentik (CNPG, R2)

Racine : `k8s/optional/authentik-restore-drill/`, hors Argo CD. Elle crée le
namespace `authentik-restore-drill` et y restaure `auth/authentik-postgresql-restored`
depuis `s3://homelab-backup-cnpg/authentik` (dernier point : base backup plus WAL).

Garanties, vérifiées par `scripts/restore-drill-readonly-contract.sh` :

- pas d'archiveur WAL (`spec.plugins` absent) : le drill n'écrit rien dans R2 ;
- identité R2 en lecture seule (`R2_CNPG_RESTORE_RO_*`) ;
- `ObjectStore` sans `retentionPolicy` ni `serverName` ;
- aucune exposition ; la politique du namespace ouvre DNS, R2, l'API et l'opérateur
  CNPG. La politique `clusterwide-dns-kubeapi` ouvre en plus `10.0.0.0/8` ;
- aucune référence au namespace `auth`.

Jouer le drill (écriture) :

```bash
bash scripts/restore-drill-readonly-contract.sh k8s/optional/authentik-restore-drill
kubectl apply -k k8s/optional/authentik-restore-drill
kubectl -n authentik-restore-drill wait --for=condition=complete job/authentik-restore-verify --timeout=60m
kubectl -n authentik-restore-drill logs job/authentik-restore-verify
```

Critère PASS : dernière ligne `AUTHENTIK_RESTORE=PASS`, compteurs
`users>0` et `flows>0`. Le Job n'affiche que des compteurs et un nom de migration.
Relever aussi la durée entre `apply` et le PASS (RTO).

Rejouer : supprimer le namespace (`kubectl delete namespace authentik-restore-drill`),
attendre sa disparition, puis relancer `apply`. Toujours supprimer le namespace à la
fin : il porte 50 Gi de volumes `longhorn-fast`. La classe est en `Retain` : noter les
PV avant (`kubectl get pv`, `claimRef.namespace=authentik-restore-drill`), puis
supprimer ces PV et leurs `volumes.longhorn.io` (namespace `longhorn-system`). Les
volumes sont dans le groupe Longhorn `default` : nettoyer avant la sauvegarde de
03:17 UTC, sinon une copie des données part vers la cible de sauvegarde.

Hors périmètre : la reprise applicative d'Authentik (connexion OIDC).

## Velero, namespace isolé

Script : `scripts/velero-restore-drill.sh`. Il ne fait que des lectures et du rendu.

Garde-fous du rendu (refus, code 2, rien sur la sortie standard) :

- cible égale à la source ou à `velero` ;
- cible qui n'a pas la forme `restore-<nom>` (aucun namespace de production) ;
- source système ou déjà jetable ;
- Backup qui n'est pas celui d'un Schedule quotidien.

Le rendu contient un Namespace étiqueté drill, une `CiliumNetworkPolicy` qui coupe
tout le réseau de la cible, et un `Restore` avec `namespaceMapping` source vers
cible, limité à la source, sans contrôleur ni exposition, sans objet CNPG,
`existingResourcePolicy: none` et le modifier `restore-pvc-isolation` (le PVC
restauré ne vise jamais le PV de production).

Sources couvertes par le modifier : `karakeep`, `mealie`, `trilium`, `vikunja`,
`sure`, `matrix`, `fleet`. Le preflight refuse une autre source.

Exemple pour vikunja :

```bash
B=$(bash scripts/kubectl-ro.sh get backups.velero.io -n velero \
  -l velero.io/schedule-name=velero-daily-vikunja -o json |
  jq -r '[.items[] | select(.status.phase == "Completed")] | sort_by(.status.completionTimestamp) | last | .metadata.name')
bash scripts/velero-restore-drill.sh preflight --source vikunja --backup "$B"   # lecture seule
bash scripts/velero-restore-drill.sh render --source vikunja --backup "$B" > drill.json
kubectl create -f drill.json                                                   # écriture
R=$(jq -r '.items[] | select(.kind == "Restore") | .metadata.name' drill.json)
bash scripts/velero-restore-drill.sh verify --restore "$R"                     # lecture seule
```

Critère PASS : `VERIFY=PASS` (Restore `Completed`, zéro erreur, chaque
`PodVolumeRestore` `Completed` avec autant d'octets que son `PodVolumeBackup`).
Le contenu applicatif reste à contrôler à part (lecture des fichiers ou démarrage
de l'application) ; pour Fleet, le pod MySQL restauré démarre sur les données
restaurées, réseau coupé.

Nettoyage (écriture) : `kubectl delete namespace restore-<source>` puis
`kubectl -n velero delete restore <R>`. Vérifier qu'aucun PV `Released` du drill ne
reste.

Contrat hors ligne : `tests/harness/velero-restore-drill-test.sh`.
