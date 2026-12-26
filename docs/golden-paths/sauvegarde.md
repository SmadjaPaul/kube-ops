# Golden path : sauvegarder un volume ou une base

Sauvegarde : quel mécanisme choisir, et comment le prouver. Retour à la [page d'entrée](../golden-paths.md). On sauvegarde selon l'irremplaçabilité de la donnée (D-2026-11-11-05) ; un contenu reconstructible est exclu (D-2026-12-07-10).

## Choisir

| Donnée | Mécanisme | À écrire |
|---|---|---|
| Base dans `pg-shared-homelab` | Barman (WAL) et dump quotidien, déjà en place | rien de plus |
| Base CNPG dédiée (exception listée) | Barman vers R2 | `ObjectStore` + `ScheduledBackup` (`k8s/applications/catalog/vikunja/backup.yaml`) |
| Fichiers d'une app (PVC) | Velero/Kopia vers R2, quotidien | un `Schedule` (ci-dessous) |
| Irremplaçable (photos, documents) | en plus : restic chiffré côté client | composant `k8s/components/restic-backup` ([PLT-286](../operations/plt-286-restic-backups.md)) |
| Cache, média re-téléchargeable, espace de travail | aucun | classe `REBUILDABLE` dans `docs/operations/backup-coverage-classes.tsv` ; aucun label Longhorn `offsite` ; volume d'un pod copié par un `Schedule` : annotation de pod `backup.velero.io/backup-volumes-excludes` (le label du PVC seul ne suffit pas). `scripts/backup-offsite-contract.py` le vérifie en CI |

Longhorn : la tâche hors site est un filet, pas la copie de référence (PLT-602). Les outils de couverture la comptent : ne pas s'en contenter.

Polyfin et BookOrbit ne sont jamais sauvegardés, bases comprises (décision du 26/12/2026, PLT-1099) : le même contrôle refuse leur retour.

## Ajouter un Schedule Velero

1. `k8s/infrastructure/controllers/velero/schedules/daily-<app>.yaml` : copier `daily-vikunja.yaml` (`storageLocation: r2`, `defaultVolumesToFsBackup: true`, `ttl: 336h`). Choisir une heure libre.
2. L'ajouter à `resources:` de `kustomization.yaml`, dans le même dossier.
3. `mise run backup-coverage-static` régénère [la table de couverture](../operations/backup-coverage-static.md).
4. Rien à sauvegarder : `backup: none` et `exceptions.backup` avec la raison dans `app-test.yaml`.

Test : `mise run check` (contrat de sauvegarde), `just app-test <app> <ns> --phase static`.

## Prouver

1. Sauvegarde réussie (moins de 26 h) : `just app-test <app> <ns> --phase runtime`, ou
   `bash scripts/kubectl-ro.sh get backups.velero.io -n velero -l velero.io/schedule-name=velero-daily-<app>`.
2. Audit global : `mise run backup-audit`.
3. Restauration isolée : [drills](../operations/isolated-restore-drills.md). Fichiers : `scripts/velero-restore-drill.sh` et `k8s/infrastructure/controllers/velero/restore-pvc-isolation.yaml` (liste de sources fermée : ajouter la sienne). Base partagée : `scripts/pg-shared-app-restore-proof.sh`.

Une sauvegarde `Completed` ne prouve pas la restauration. Une donnée d'identité ou irremplaçable a un drill `PASS` avant d'entrer dans `pg-shared-homelab` (D-2026-11-16-09). Avant de rejouer un drill, lire le registre des opérations d'Atlas.

La page `website/docs/storage/backup-strategy.md` est périmée (paliers et stockage abandonnés) : ne pas la suivre.

## Retour arrière et limites

- Revert de la PR : le `Schedule` disparaît, les sauvegardes existantes restent jusqu'à leur `ttl`.
- Ne jamais supprimer un PVC pendant un diagnostic. Retrait d'un objet avec état : [réversibilité](../operations/stateful-reversibility.md).
- Un revert Git ne restaure pas les données.
