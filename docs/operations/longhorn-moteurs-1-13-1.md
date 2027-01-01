# Longhorn : moteurs des volumes de 1.12.1 vers 1.13.1 (PLT-1114)

Statut : **BROUILLON, rien n'est appliqué.** Relevé du 01/01/2027, 18:00 UTC (niveau `RUNTIME`, lecture seule). Cette PR décrit la méthode. Elle ne change aucun réglage et ne lance aucune mise à jour. L'exécution exige l'accord nommé de Paul avec le numéro de cette PR.

## Conclusion

- Le gestionnaire Longhorn est en 1.13.1 depuis le 30/12. **116 volumes** utilisent encore le moteur 1.12.1 : 67 attachés, 49 détachés. **7 volumes** sont déjà en 1.13.1 (5 attachés, 2 détachés).
- Le nœud est unique (`homeops-01`). Chaque volume a **1 réplica** : aucune copie de secours ne protège pendant la mise à jour.
- La mise à jour automatique est désactivée (`concurrent-automatic-engine-upgrade-per-node-limit` vaut 0). Rien ne bouge seul.
- Méthode retenue : mise à jour **en ligne** des volumes attachés et **hors ligne** des volumes détachés, par lots, sans réglage automatique global.
- `NOT_PROVEN` : le comportement des mises à jour en ligne avec un seul réplica sur un seul nœud. La documentation lue (1.10) ne le couvre pas. Les 7 volumes déjà en 1.13.1 indiquent que la mise à jour a marché sur des volumes sans importance (à confirmer par l'historique).

## Relevé

| Moteur | Attachés | Détachés |
|---|---|---|
| 1.12.1 | 67 | 49 |
| 1.13.1 | 5 | 2 |

Les volumes détachés sont surtout des restes d'essais (`drill-*`, `*-restore-*`, `restore-test-longhorn`, `pg-shared-restore-drill`) et des caches de CI (`optio`, 12 volumes). Un volume détaché prend le nouveau moteur au prochain attachement ou par une mise à jour hors ligne sans coupure d'application.

## Règles communes

1. **Avant le premier lot** : sauvegarde Longhorn et sauvegarde Velero récentes et vérifiées pour chaque volume du lot ; instantané etcd frais ; aucune sauvegarde ni restauration Longhorn en cours (`backup-concurrent-limit` 2, `restore-concurrent-limit` 2).
2. **Un lot à la fois**, au plus **3 volumes en parallèle**. Un volume après l'autre pour les bases et les gros volumes.
3. **Fenêtre** : hors des créneaux de sauvegarde (Velero, copie Longhorn du mercredi 03:22 UTC, sauvegardes CNPG).
4. **Arrêt du lot** si un volume passe à `degraded` ou `faulted`, si le nœud signale `DiskPressure`, ou si moins de 2 Gio de mémoire restent disponibles.
5. Aucun changement de Talos ni de Proxmox pendant les lots. Une seule intervention à la fois sur le nœud.

## Ordre des lots

| Lot | Volumes | Méthode | Coupure attendue |
|---|---|---|---|
| 0 | les 49 volumes détachés (essais, restaurations, caches) | hors ligne, en série de 5 | aucune (volumes détachés) |
| 1 | petits volumes non critiques attachés, 1 à 5 Gio : `ntfy`, `mqtt`, `recos`, `changedetection`, `headwind-mdm`, `open-connector`, `trivy-system`, `rustical-pilot`, `postmill-valkey`, `silverbullet`, `trek`, `vikunja-files` | en ligne | aucune attendue |
| 2 | applications avec données (`karakeep`, `grist`, `agentgateway`, `music-assistant`, `optio`, `atelier-video`, `fleet`, `home-assistant`, `sure-storage`, `wellness`, `pinepods-backups`, `paperless-data`) | en ligne | aucune attendue |
| 3 | gros volumes de fichiers : `polyfin-*`, `aiostreams-data`, `rakazo-data`, `immich/library` (100 Gio), `media-share` (2 Tio), `opencloud-data` (400 Gio), `pinepods-downloads` | en ligne, un par un | aucune attendue ; contrôler la durée |
| 4 | volumes des bases CNPG et leurs WAL : `vikunja`, `sure`, `romm`, `wellness`, `bookorbit`, `polyfin-db`, `paperless`, `hindsight`, `matrix` (mas, synapse), `immich`, `pinepods-db`, puis `pg-shared-homelab` et `authentik` | en ligne, un volume à la fois, le volume de données puis son WAL | aucune attendue ; si une coupure survient, la base redémarre seule |

`authentik` (`auth`) et `pg-shared-homelab` (`databases`) passent **en dernier** : toute la connexion et plusieurs applications en dépendent.

## Méthode par volume

En ligne (volume attaché) :
1. Vérifier `robustness = healthy`, `state = attached`, aucune reconstruction, aucun volume `restoring`.
2. Lancer « Upgrade Engine » (interface Longhorn) vers `longhornio/longhorn-engine:v1.13.1`. Le nombre de réplicas double un moment, puis revient à 1.
3. Attendre que `status.currentImage` vaille 1.13.1 et que la robustesse revienne à `healthy`.
4. Contrôler que le Pod de l'application ne redémarre pas et que la base CNPG reste `Cluster in healthy state`.

Hors ligne (volume détaché) : sélectionner les volumes dans l'interface, lancer « Upgrade Engine » par lot. Un volume détaché d'une application qui dort reste détaché.

Un volume avec un frontal iSCSI ne supporte pas la mise à jour en ligne. Ce cas se traite hors ligne, avec l'accord de Paul : on arrête l'application, on met à jour, on redémarre.

## Contrôle après chaque lot

- `kubectl get volumes.longhorn.io -n longhorn-system` : tous les volumes du lot en `attached` ou `detached`, robustesse `healthy`, 1 réplica, moteur 1.13.1.
- `kubectl get engineimages.longhorn.io -n longhorn-system` : le compteur `REFCOUNT` de 1.12.1 baisse du nombre de volumes traités.
- Pods des applications du lot : aucun redémarrage non prévu ; clusters CNPG `healthy`.
- Argo CD et alertes : aucune nouvelle alerte Longhorn, disque ou Velero.
- Journal du lot dans `docs/state/CURRENT.md` (volumes faits, durées).

## Retour arrière

- **Réversible** : arrêter un lot. Les volumes non traités restent en 1.12.1. Un volume en cours de mise à jour en ligne qui échoue garde le moteur d'origine : Longhorn réessaie, il ne perd pas de données.
- **Non réversible par une action simple** : un volume passé en 1.13.1 ne redescend pas en 1.12.1. La documentation lue ne décrit aucun retour arrière de moteur. Le retour est une restauration depuis la sauvegarde Longhorn ou Velero vers un nouveau volume. C'est pourquoi les sauvegardes vérifiées sont exigées avant chaque lot, et pourquoi les bases passent en dernier.
- **Jamais** : supprimer l'image de moteur 1.12.1 tant qu'un volume l'utilise. Son retrait vient après le dernier lot, avec l'accord de Paul.

## Après le dernier lot

- Vérifier que plus aucun volume n'utilise 1.12.1. Puis seulement, décider du retrait de l'image 1.12.1 et du nettoyage des anciens gestionnaires d'instances.
- Réactiver ou non la mise à jour automatique : décision de Paul, hors de cette PR.

## Ce qui reste `NOT_PROVEN`

- Mise à jour en ligne avec un seul réplica sur un seul nœud.
- Durée d'une mise à jour sur `media-share` (2 Tio) et `opencloud-data` (400 Gio).
- Interaction avec la montée de Talos : Longhorn sous Talos 1.14 et 1.15 n'est pas testé. Ordre recommandé : terminer les moteurs **avant** Talos, pour ne changer qu'une chose à la fois.
