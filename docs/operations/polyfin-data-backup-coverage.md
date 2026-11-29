# PLT-602 — Couverture de sauvegarde de `media/polyfin-data`

Statut : **décision écrite et appliquée dans Git**, preuve de restauration
**pending** (`NOT_PROVEN` tant que le `PodVolumeBackup` et la restauration
isolée n'ont pas été observés en cluster). Le niveau de preuve de cette page
est `STATIC` : le rendu Git ne prouve ni un volume attaché, ni une sauvegarde
`Completed` sur R2.

## Décision

`media/polyfin-data` est une donnée `USEFUL` : la configuration serveur de
Polyfin se reconstruit à la main, elle n'est ni reproductible ni gratuite à
reprendre. Conformément au contrat de sauvegarde du dépôt
(`.agents/skills/backup-restore` : « Longhorn is not backup ») et à la cible
PLT-56 de ce PVC (`VELERO_KOPIA`, `docs/operations/backup-data-scope-2026-11-05.md`),
le PVC est couvert par **une copie applicative hors site** : sauvegarde de
système de fichiers Velero/Kopia vers R2, quotidienne, via le Schedule
`velero-daily-polyfin`.

Le job récurrent Longhorn hors site reste le **filet de sécurité du volume
complet** (R2, rétention 7). Il n'est pas crédité comme la copie du contrat :
il ne prouve ni la cohérence applicative, ni une restauration.

Ce que la décision ne change pas :

- les utilisateurs, l'état de lecture et les réglages en base vivent dans
  `polyfin-db` (CNPG/Barman → R2, PLT-227) ; la copie du PVC ne les remplace
  pas et ne doit pas les dupliquer ;
- la réclamation reste `longhorn-fast` et `20Gi`, avec les labels de job
  récurrent Longhorn existants ;
- le Pod ne monte que trois volumes : le PVC `data`, un `emptyDir` `/tmp` et
  une ConfigMap en lecture seule. La sauvegarde de système de fichiers copie
  le PVC `data` et le scratch `/tmp` (borné à `1Gi`) ; le volume ConfigMap
  n'est jamais copié (Velero saute les volumes ConfigMap).

## Ce qui est écrit dans Git

| Objet | Fichier | Rôle |
|---|---|---|
| Schedule Velero | `k8s/infrastructure/controllers/velero/schedules/daily-polyfin.yaml` | `velero-daily-polyfin`, namespace `velero`, pods `app.kubernetes.io/name: polyfin` du namespace `media`, BSL `r2`, TTL `336h`, 04:45 UTC, `defaultVolumesToFsBackup: true`, `snapshotVolumes: false` |
| Mécanisme | `k8s/infrastructure/controllers/velero/schedules/daily-polyfin.yaml` | la sauvegarde de système de fichiers est pilotée par le Schedule (`defaultVolumesToFsBackup: true`) ; le Deployment Polyfin ne porte **aucune** annotation Velero et n'est pas modifié |
| Filet Longhorn | `k8s/applications/media/polyfin/pvc.yaml` | `recurring-job.longhorn.io/source: enabled`, `recurring-job.longhorn.io/persistent-offsite-backup: enabled` |
| Classe | `docs/operations/backup-coverage-classes.tsv` | `media polyfin-data USEFUL` |
| Contrat | `tests/harness/polyfin-backup-coverage-contract-test.sh` | verrouille la sélection, la destination R2, le mécanisme, le filet et la classe |

Le tableau `docs/operations/backup-coverage-static.md` porte la même ligne :
`Velero(velero-daily-polyfin) + Longhorn(persistent-offsite-backup)`.

### Pourquoi le Pod n'est pas annoté

L'opt-in par pod (`backup.velero.io/backup-volumes: data`) est la variante la
plus stricte, mais elle impose de modifier le Deployment Polyfin. Ce fichier
est un déclencheur du contrôle d'image
(`.github/workflows/polyfin-image-audit.yaml`) : le moindre changement du
manifeste rejoue l'audit Trivy complet, dont le verdict dépend du registre
d'admission `.github/polyfin/private-pilot-admission.json` (chemin réservé,
décision d'opérateur : chaque nouveau CVE publié par la base Trivy doit y
être accepté explicitement). Aucun CVE n'est publié par ce ticket, et
l'image `polyfin:0.85.0` n'est pas modifiée : le mécanisme est donc porté
par le Schedule, qui laisse le manifeste de l'application intact.

Conséquence assumée : le scratch `/tmp` (borné à `1Gi`) voyage avec la
sauvegarde, alors que l'opt-in par pod l'aurait laissé dehors. Le volume
ConfigMap des radios n'est jamais copié. Si le scratch devient un coût, la
correction est de l'exclure par pod
(`backup.velero.io/backup-volumes-excludes: tmp`), qui modifiera de nouveau
le Deployment et donc rejouera l'audit d'image.

Aucun redémarrage du Pod Polyfin n'est nécessaire : le gabarit du Pod ne
change pas.

## `/data/cache` : copied, and bounded

Polyfin écrit sous `/data/cache` des caches de sources et d'illustrations
reconstructibles. Velero n'exclut pas un chemin à l'intérieur d'un volume :
l'exclusion `backup.velero.io/backup-volumes-excludes` porte sur des noms de
volumes, pas sur des répertoires. Le cache voyage donc avec le volume.

Le coût est borné par la réclamation (20Gi) et par la déduplication de Kopia ;
il reste à **mesurer** la part de `/data/cache` dans l'espace utilisé après
le premier run. Si cette part devient dominante, la correction consiste à
sortir le cache vers son propre volume (`longhorn-bulk-scratch`), pas à
déclasser le PVC.

## Preuves à produire après le déploiement

Ces étapes ne sont pas exécutables depuis une PR : elles demandent le cluster.

1. **Sauvegarde** — après le run de 04:45 UTC, un `PodVolumeBackup`
   `Completed` pour le Pod Polyfin et le volume `polyfin-data` :

   ```bash
   kubectl -n velero get podvolumebackups \
     -o custom-columns=NAME:.metadata.name,POD:.spec.pod.name,VOLUME:.spec.volume,PHASE:.status.phase
   ```

   Attendu : une ligne `PHASE=Completed`, `VOLUME=polyfin-data`, `POD=polyfin-…`.
   Le scratch `/tmp` peut produire une ligne supplémentaire
   (`VOLUME=tmp`), c'est attendu : il est copié avec le pod.
   Un volume sauté (Pod non `Running` pendant la fenêtre) est remonté par
   l'alerte `VeleroBackupSkippedVolumes` : le run suivant doit être rejoué.

2. **Mesure du cache** — taille de `/data/cache` dans le volume restauré ou
   dans le Pod (`du -sh /data/cache`), à consigner avec la taille totale
   utilisée du volume.

3. **Restauration isolée** — prérequis de sécurité, à vérifier avant la
   commande :

   - le namespace de drill est dédié (par exemple `restore-polyfin`) et ne
     restore **que** le PVC et le Deployment : restaurer la Route
     `tv.smadja.dev` ou la ConfigMap des radios en production n'a pas de sens
     et peut concurrencer la route en service ;
   - le ConfigMap `velero/restore-pvc-isolation` porte le namespace de drill :
     il retire `spec.volumeName` du PVC restauré, sinon le PVC du drill
     réclame le PV de production et reste `Pending` (anomalie du drill
     pocket-tts du 30/09/2026) ;
   - le PVC de production et son PV ne sont jamais supprimés ni modifiés.

   ```bash
   velero restore create restore-drill-polyfin-<date> \
     --from-backup <backup-velero-daily-polyfin> \
     --namespace-mappings media:restore-polyfin \
     --include-resources persistentvolumeclaims,deployments
   ```

   Attendu : `Phase: Completed`, le PVC du drill `Bound` sur un **nouveau** PV,
   et la configuration Polyfin présente dans le volume restauré.

4. **Nettoyage** — le namespace de drill et le PVC restauré sont supprimés
   après la preuve ; le résidu est inventorié comme les autres volumes de
   restauration (`REVIEW_HOLD` dans la matrice PLT-56).

## Retour arrière

Revert du commit : le Schedule disparaît, le PVC retombe sur la protection
Longhorn hors site seule. Ne jamais supprimer le PVC `media/polyfin-data` ni
son volume Longhorn : la réclamation porte `Prune=false,Delete=false`.

## Références

- `docs/operations/backup-data-scope-2026-11-05.md` (matrice PLT-56, cible
  `VELERO_KOPIA` de ce PVC)
- `docs/operations/backup-coverage-classes.tsv` (classe `USEFUL`)
- `docs/operations/backup-coverage-static.md` (tableau de couverture statique)
- `docs/operations/longhorn-offsite-pvc-protection.md` (filet Longhorn)
- `k8s/infrastructure/controllers/velero/restore-drills/2026-09-30-pocket-tts.md`
  (anomalie du PVC restauré qui garde l'identité du PV)
- `k8s/applications/media/polyfin/README.md` (backup CNPG de `polyfin-db`)
