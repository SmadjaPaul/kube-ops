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
- depuis PLT-264, le Pod homelab monte quatre volumes : le PVC `data`, le PVC
  `cache` (`polyfin-cache`, sur `/data/cache`), un `emptyDir` `/tmp` et une
  ConfigMap en lecture seule. La sauvegarde de système de fichiers copie le PVC
  `data` et le scratch `/tmp` (borné à `1Gi`) ; le volume `cache` est exclu et
  le volume ConfigMap n'est jamais copié (Velero saute les volumes ConfigMap).

## Ce qui est écrit dans Git

| Objet | Fichier | Rôle |
|---|---|---|
| Schedule Velero | `k8s/infrastructure/controllers/velero/schedules/daily-polyfin.yaml` | `velero-daily-polyfin`, namespace `velero`, pods `app.kubernetes.io/name: polyfin` du namespace `media`, BSL `r2`, TTL `336h`, 04:45 UTC, `defaultVolumesToFsBackup: true`, `snapshotVolumes: false` |
| Mécanisme | `k8s/infrastructure/controllers/velero/schedules/daily-polyfin.yaml` | la sauvegarde de système de fichiers est pilotée par le Schedule (`defaultVolumesToFsBackup: true`) ; aucune annotation d'opt-in ; la seule annotation Velero est `backup.velero.io/backup-volumes-excludes: cache` (PLT-264) |
| Filet Longhorn | `k8s/applications/media/polyfin/pvc.yaml` | `recurring-job.longhorn.io/source: enabled`, `recurring-job.longhorn.io/persistent-offsite-backup: enabled` |
| Classe | `docs/operations/backup-coverage-classes.tsv` | `media polyfin-data USEFUL` |
| Contrat | `tests/harness/polyfin-backup-coverage-contract-test.sh` | verrouille la sélection, la destination R2, le mécanisme, le filet et la classe |

Le tableau `docs/operations/backup-coverage-static.md` porte la même ligne :
`Velero(velero-daily-polyfin) + Longhorn(persistent-offsite-backup)`.

### Pas d'opt-in par pod

La sauvegarde reste pilotée par le Schedule : le Pod ne porte pas
`backup.velero.io/backup-volumes`. PLT-264 ajoute seulement l'exclusion du
volume `cache`. Ce changement du Deployment recrée le Pod et rejoue l'audit
d'image (`.github/workflows/polyfin-image-audit.yaml`).

Conséquence assumée : le scratch `/tmp` (borné à `1Gi`) voyage avec la
sauvegarde. Le volume ConfigMap des radios n'est jamais copié.

## `/data/cache` : volume séparé, jamais sauvegardé

Polyfin écrit sous `/data/cache` des caches de sources et d'illustrations
reconstructibles. Depuis PLT-264, ce chemin est le PVC `media/polyfin-cache`
(`longhorn-fast`, `20Gi`, classe `REBUILDABLE`) : exclu de Velero par
l'annotation du Pod, et rangé dans le groupe Longhorn `no-backup`, sans
RecurringJob. Sur `oracle-a1`, l'overlay retire ce volume : le cache reste sur
`/data`.

Les fichiers de cache déjà écrits dans `polyfin-data` ne sont pas supprimés par
ce changement : le nouveau montage les masque. Leur taille n'est pas mesurée.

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

2. **Cache exclu** — aucune ligne `PodVolumeBackup` avec `VOLUME=cache`, et
   aucune sauvegarde Longhorn du volume de `polyfin-cache`.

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
