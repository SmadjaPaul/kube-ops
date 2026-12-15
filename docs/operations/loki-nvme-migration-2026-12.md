# Loki : passage du volume sur le NVMe (PLT-885)

Statut : préparé, **non appliqué**. Niveau de preuve : STATIC.

## Pourquoi

Les deux disques de `tank` (14 To) ne s'arrêtent jamais : ~11 écritures par seconde chacun
(mesure du 15/12, RUNTIME). Loki en produit environ 58 Ko/s sur 105 Ko/s au total
(Hermes ~20, MongoDB LibreChat ~4, workspaces Optio). Les logs sont `REBUILDABLE`
(`docs/operations/backup-coverage-classes.tsv`), rétention 168 h, usage mesuré 1,0 Go
(1,2 Go au maximum sur 7 jours).

Accord de Paul (conversation du 15/12/2026) pour déplacer Loki, Hermes et MongoDB vers le NVMe.
Coût NVMe estimé : 58 Ko/s × 86 400 s ≈ 5 Go/jour pour Loki (QLC, 220 TBW, soit ~0,8 % par an).

## Changement

`values.yaml` : `longhorn-bulk` 20Gi devient `longhorn-fast` 5Gi.
`volumeClaimTemplates` d'un StatefulSet est immuable.
L'application `infra-monitoring-loki` a une synchro automatique (`selfHeal`) : après le merge,
la synchro échoue sur ce champ et réessaie (5 essais), sans toucher au pod `loki-0`, qui continue
d'ingérer sur l'ancien volume. Cet échec est attendu ; la procédure ci-dessous le résout.

Données : Loki repart d'un volume vide. Les logs des 7 derniers jours (~1 Go) sont perdus et
l'ingestion s'interrompt quelques minutes pendant la bascule. Accepté : classe `REBUILDABLE`.
Le PV `longhorn-bulk` est `Retain` (vérifié le 15/12 : `pvc-d27f9f77-ba98-4db3-bea3-d141a6d3a5cc`) : il
reste après la suppression de la PVC et sert de retour arrière.

## Procédure (agent admin ou Paul, juste après le merge)

Avant : lire `docs/registre-operations.md` (Atlas) et y inscrire l'opération avant de la déclarer finie.
Lancer chaque commande depuis `homelab-infra` (kubeconfig opérateur du homelab, pas OKE).

```bash
just kubectl -n monitoring get pvc storage-loki-0 -o jsonpath='{.spec.storageClassName} {.spec.volumeName}{"\n"}'
just kubectl get pv pvc-d27f9f77-ba98-4db3-bea3-d141a6d3a5cc -o jsonpath='{.spec.persistentVolumeReclaimPolicy}{"\n"}'
```

Attendu : `longhorn-bulk pvc-d27f9f77-ba98-4db3-bea3-d141a6d3a5cc` puis `Retain`. Sinon, arrêter.

```bash
just kubectl -n monitoring delete pvc storage-loki-0 --wait=false
just kubectl -n monitoring delete statefulset loki --cascade=foreground
just kubectl -n monitoring get pvc,pods -w
```

1. La PVC reste `Terminating` tant que `loki-0` l'utilise ; la suppression du StatefulSet arrête le pod.
2. `selfHeal` recrée le StatefulSet avec le nouveau modèle ; le contrôleur crée une PVC `longhorn-fast` (5Gi).
3. Si la synchro est en erreur après les 5 essais : rafraîchir ou resynchroniser `infra-monitoring-loki`.
4. Vérifier : PVC `storage-loki-0` en `longhorn-fast`, pod `loki-0` prêt, application `Synced`/`Healthy`.
5. Le PV `Released` et le volume Longhorn d'origine restent en place. Les supprimer seulement
   après une journée de bon fonctionnement et sur ordre de Paul.

## Preuves attendues (RUNTIME)

- Requête LogQL récente renvoyant des lignes (Loki ingère de nouveau).
- `longhorn_volume_write_throughput{pvc="storage-loki-0"}` sur un volume `longhorn-fast`.
- Écritures de `sda`/`sdb` en baisse (`node_disk_writes_completed_total`), base 148 et 19 par seconde.

## Retour arrière

Rétablir `longhorn-bulk` 20Gi dans `values.yaml` (revert de la PR), puis refaire la procédure.
Les logs écrits depuis la bascule sont perdus dans ce cas aussi.
