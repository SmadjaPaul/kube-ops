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
   Si elle reste `Terminating` plus de 5 minutes alors qu'aucun pod ne la monte, arrêter et ne pas forcer
   (pas de retrait de finalizer) : vérifier `just kubectl -n monitoring get pods` puis relire l'état Longhorn.
2. `selfHeal` recrée le StatefulSet avec le nouveau modèle ; le contrôleur crée une PVC `longhorn-fast` (5Gi).
3. Si la synchro est en erreur après les 5 essais : rafraîchir ou resynchroniser `infra-monitoring-loki`.
4. Vérifier : PVC `storage-loki-0` en `longhorn-fast`, pod `loki-0` prêt, application `Synced`/`Healthy`.
5. Le PV `Released` et le volume Longhorn d'origine restent en place. Les supprimer seulement
   après une journée de bon fonctionnement et sur ordre de Paul.

## Preuves attendues (RUNTIME) et seuils de réussite

- Ingestion : une requête LogQL `{namespace="monitoring"}` sur les 5 dernières minutes renvoie au moins une ligne.
- Volume : PVC `storage-loki-0` en `longhorn-fast`, `Bound`, 5Gi.
- Débit : `longhorn_volume_write_throughput{pvc="storage-loki-0"}` existe et est non nul (le volume écrit sur le NVMe).
- HDD : `sum(rate(node_disk_writes_completed_total{device=~"sd[ab]"}[30m]))` baisse par rapport à la base
  (148 écritures/s sur `sda`, 19 sur `sdb`, mesures du 15/12) ; seuil de réussite de cette étape : baisse d'au
  moins 40 % (Loki ~58 Ko/s sur 105 Ko/s au total, avant les bascules Hermes et MongoDB).
- Si une preuve manque après 30 minutes : ne rien supprimer de plus, appliquer le retour arrière.

## Retour arrière

Avant le point de non-retour (étape 5 non faite, ancien PV conservé) :

1. Revert de la PR : `values.yaml` revient à `longhorn-bulk` 20Gi.
2. Supprimer la PVC `longhorn-fast` recréée (`just kubectl -n monitoring delete pvc storage-loki-0 --wait=false`),
   puis le StatefulSet (`--cascade=foreground`) : le nouveau volume `longhorn-fast` est vide, son contenu est perdu.
3. `selfHeal` recrée le StatefulSet et une PVC `longhorn-bulk`, vide elle aussi : Loki repart d'un volume neuf.
   L'ancien PV `Retain` n'est pas relié automatiquement ; sa reprise n'est pas prévue (logs reconstructibles).
4. Supprimer ensuite le volume `longhorn-fast` orphelin (PV `Released` ou volume Longhorn) seulement après vérification.

Dans les deux sens, les logs écrits depuis la bascule sont perdus.
