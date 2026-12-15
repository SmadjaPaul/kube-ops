# Loki : passage du volume sur le NVMe (PLT-885)

Statut : préparé, **non appliqué**. Niveau de preuve : STATIC.

## Pourquoi

Les deux disques de `tank` (14 To) ne s'arrêtent jamais : ~11 écritures par seconde chacun
(mesure du 15/12, RUNTIME). Loki en produit environ 58 Ko/s sur 105 Ko/s au total
(Hermes ~20, MongoDB LibreChat ~4, workspaces Optio). Les logs sont `REBUILDABLE`
(`docs/operations/backup-coverage-classes.tsv`), rétention 168 h, usage mesuré 1,0 Go
(1,2 Go au maximum sur 7 jours).

Accord de Paul (conversation du 15/12/2026) pour déplacer Loki, Hermes et MongoDB vers le NVMe.
Coût NVMe estimé : ~5 Go/jour pour Loki (QLC, 220 TBW).

## Changement

`values.yaml` : `longhorn-bulk` 20Gi devient `longhorn-fast` 5Gi.
`volumeClaimTemplates` d'un StatefulSet est immuable : la synchro Argo seule échoue.
Les logs des 7 derniers jours sont perdus (acceptés : classe `REBUILDABLE`).
Le volume `longhorn-bulk` a la politique `Retain` : il reste après suppression de la PVC.

## Procédure (agent admin ou Paul, après le merge)

Avant : lire `docs/registre-operations.md` (Atlas) et y inscrire l'opération avant de la déclarer finie.

```bash
cd homelab-infra
just kubectl -n monitoring get statefulset loki -o jsonpath='{.spec.volumeClaimTemplates[0].spec.storageClassName}'
just kubectl -n monitoring delete statefulset loki
just kubectl -n monitoring delete pvc storage-loki-0
just kubectl -n monitoring get pvc,pods
```

1. L'ancienne valeur doit être `longhorn-bulk`. Sinon, arrêter.
2. La suppression de la PVC libère le PV `Retain` (phase `Released`). Noter son nom.
3. Laisser Argo recréer le StatefulSet (`infra-monitoring-loki`, synchro ou rafraîchissement forcé).
4. Vérifier : PVC `storage-loki-0` en `longhorn-fast`, pod `loki-0` prêt.
5. Supprimer ensuite le PV `Released` et le volume Longhorn orphelin
   (`pvc-d27f9f77-ba98-4db3-bea3-d141a6d3a5cc`), seulement après la vérification 4.

## Preuves attendues (RUNTIME)

- Requête LogQL récente renvoyant des lignes (Loki ingère de nouveau).
- `longhorn_volume_write_throughput{pvc="storage-loki-0"}` sur un volume `longhorn-fast`.
- Écritures de `sda`/`sdb` en baisse (`node_disk_writes_completed_total`), base 148 et 19 par seconde.

## Retour arrière

Rétablir `longhorn-bulk` 20Gi dans `values.yaml` (revert de la PR), puis refaire la procédure.
Les logs écrits depuis la bascule sont perdus dans ce cas aussi.
