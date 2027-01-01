# Longhorn : moteurs des volumes de 1.12.1 vers 1.13.1 (PLT-1114)

Statut : **BROUILLON, rien n'est appliqué.** Relevé du 01/01/2027, 18:00 UTC (niveau `RUNTIME`, lecture seule). Cette PR décrit la méthode. Elle ne change aucun réglage et ne lance aucune mise à jour. L'exécution exige l'accord nommé de Paul avec le numéro de cette PR.

## Conclusion

- Le gestionnaire Longhorn est en 1.13.1 depuis le 30/12. **116 volumes** utilisent encore le moteur 1.12.1 : 67 attachés, 49 détachés. **7 volumes** sont déjà en 1.13.1 (5 attachés, 2 détachés).
- Le nœud est unique (`homeops-01`). Chaque volume a **1 réplica** : aucune copie de secours ne protège pendant la mise à jour.
- La mise à jour automatique est désactivée (`concurrent-automatic-engine-upgrade-per-node-limit` vaut 0). Rien ne bouge seul.
- Méthode retenue : mise à jour **en ligne** des volumes attachés et **hors ligne** des volumes détachés, par lots, sans réglage automatique global.
- `NOT_PROVEN` : le comportement de la mise à jour en ligne avec un seul réplica sur un seul nœud. La documentation 1.13 ne le couvre pas. Une **étape 0** (volumes jetables) l'éprouve avant tout volume de données.
- **Bases sans sauvegarde** : `polyfin-db` n'a volontairement aucune sauvegarde (D-2026-12-26-09) : la perte est acceptée par Paul. `bookorbit-postgresql` n'en a pas encore : sa sauvegarde vers R2 est ajoutée par kube-ops#3537 (décision D-2027-01-01-02, homelab-infra#1385). Les 12 autres clusters ont une sauvegarde, à rafraîchir avant le lot 4 (section « Sauvegardes à la demande »).

## Ce que dit la documentation officielle Longhorn 1.13

Sources lues le 01/01/2027 : [mise à jour du moteur](https://longhorn.io/docs/1.13.0/deploy/upgrade/upgrade-engine/), [mise à jour](https://longhorn.io/docs/1.13.0/deploy/upgrade/), [mise à jour automatique](https://longhorn.io/docs/1.13.0/deploy/upgrade/auto-upgrade-engine/), [notes importantes](https://longhorn.io/docs/1.13.0/important-notes/). Le site indique 1.13.1 comme dernière version, dont les pages n'ont pas été lues.

| Point | Statut |
|---|---|
| Mise à jour en ligne admise de 1.12.x vers 1.13.0 | Documenté |
| Le frontal iSCSI ne supporte pas la mise à jour en ligne | Documenté. Relevé réel : 122 volumes sur 122 ont `frontend: blockdev`, aucun n'a le frontal iSCSI. |
| Mise à jour en ligne seulement sur volume sain | Documenté |
| Pendant la mise à jour en ligne, le nombre de réplicas double un moment | Documenté |
| Comportement avec 1 seul réplica, 1 seul nœud, espace disque, anti-affinité | **Non documenté** : `NOT_PROVEN`. Réglages réels : `replica-soft-anti-affinity` faux, `replica-disk-soft-anti-affinity` vrai, 2 disques (fast-nvme 326 Go disponibles, bulk-hdd 8,5 To disponibles). Un réplica supplémentaire non planifiable est un risque à éprouver sur un volume jetable. |
| Mise à jour hors ligne si la mise à jour en ligne est impossible ou si le volume est dégradé | Documenté (détacher, « Upgrade Engine » par lot, reprendre) |
| Sauvegardes avant la mise à jour, gestionnaire avant moteur | Documenté |
| Éviter la mise à jour avec des volumes `Faulted` (perte possible de réplicas inutilisables) | Documenté |
| Mise à jour automatique : limite à 0 désactive, volumes attachés sains en ligne, détachés hors ligne, 3 recommandé | Documenté. Relevé réel : la limite vaut 0. |
| Aucun retour arrière de Longhorn ; pas de retour de moteur décrit | Documenté pour la version (« downgrade unsupported ») ; retour de moteur : non documenté, traité comme impossible |
| Durée de support des moteurs 1.12 avec le gestionnaire 1.13, compatibilité Talos | **Non documenté** dans ces pages : `NOT_PROVEN` |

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

## Préalable : sauvegardes des bases (relevé du 01/01, 18:00 UTC)

| Base | Sauvegarde CNPG (barman) | Autre copie | Statut |
|---|---|---|---|
| `pg-shared-homelab` | quotidienne, dernière le 01/01 03:48 | Velero `databases` | prête |
| `authentik-postgresql-restored`, `hindsight-db`, `matrix-*` (mas, synapse), `paperless`, `sparkyfitness-db` | hebdomadaire, dernière le 27/12 | Velero `matrix` quotidienne (01/01 02:46) ; Longhorn hors site, dernière copie des volumes `synapse` le 30/12 | à rafraîchir avant le lot 4 (sauvegarde à la demande) |
| `immich`, `pinepods-db`, `romm`, `sure`, `vikunja` | hebdomadaire, plus une sauvegarde manuelle du 30/12 | Longhorn hors site | à rafraîchir avant le lot 4 |
| `polyfin-db` | **aucune, par décision** : D-2026-12-26-09 (« aucune sauvegarde ; perte acceptée »). Dernière sauvegarde ancienne : 14/12. | Copie Longhorn hors site du volume : 30/12 07:48 (restes d'avant la décision ; le cluster porte l'étiquette `offsite: disabled`) | **pas un préalable** : Paul accepte la perte. Si Paul veut une sauvegarde avant les moteurs, il doit le décider (nouvelle décision), comme pour BookOrbit. |
| `bookorbit-postgresql` | aucune planification ; dernière sauvegarde manuelle le 24/12 | Longhorn hors site : dernière copie le 30/12 07:48 | **préalable** : fusion et application de kube-ops#3537 (sauvegarde vers R2, tête `2412dc8892b070cb9ccb9590c5627f02b5a31e9f`), puis une sauvegarde `completed`. Pas de doublon avec cette PR : aucune ligne `bookorbit` n'est ajoutée ici. |

`synapse` a bien une sauvegarde hebdomadaire (27/12) : pas de blocage, à rafraîchir. La décision D-2026-12-26-09 s'applique à `polyfin-db` : aucune PR de sauvegarde n'est proposée tant que Paul n'a pas décidé autrement.

## Sauvegardes à la demande avant le lot 4

But : une sauvegarde de base fraîche (moins de 24 h) pour chaque cluster CNPG du lot 4, juste avant sa mise à jour de moteur. Clusters concernés (13 : les 14 du cluster moins `polyfin-db`, qui n'est pas sauvegardé) : `authentik-postgresql-restored`, `pg-shared-homelab`, `hindsight-db`, `immich-postgresql`, `matrix-mas-postgresql-fast`, `matrix-synapse-postgresql-fast`, `paperless-postgresql`, `pinepods-db`, `romm-postgresql`, `sure-postgresql`, `vikunja-postgresql`, `sparkyfitness-db`, et `bookorbit-postgresql` (après kube-ops#3537).

**Méthode retenue (celle du dépôt).** Une PR ajoute, par cluster, un `ScheduledBackup` à la demande sur le modèle de `k8s/applications/media/immich/immich-server/database-on-demand-backup.yaml` : `immediate: true`, `method: plugin`, `barman-cloud.cloudnative-pg.io`, magasin R2 du cluster (`<app>-r2-store`, rétention 14 jours), `backupOwnerReference: self`, étiquette `backup.smadja.dev/purpose: a-la-demande`. Argo CD l'applique et CNPG lance la sauvegarde. Un objet `Backup` fixe serait effacé par la rétention puis recréé : à éviter. Un `Backup` créé à la main avec un accès en écriture au cluster est possible seulement pour l'administrateur mandaté de Paul, et jamais par un agent en lecture seule (`kubectl-ro`).

**Ordre.** Du moins critique au plus critique, comme les lots : `vikunja`, `sure`, `romm`, `sparkyfitness`, `paperless`, `hindsight`, `pinepods`, `matrix` (mas, puis synapse), `immich`, `bookorbit`, puis `pg-shared-homelab` et `authentik`. Au plus 2 sauvegardes en parallèle (`backup-concurrent-limit` Longhorn à 2, même prudence pour R2).

**Critère de fin, par cluster** (tous requis) :
1. `kubectl get backups.postgresql.cnpg.io -n <ns>` : la sauvegarde a `phase: completed`.
2. Son `stoppedAt` date de moins de 24 h, et la taille de la sauvegarde dans le magasin est plausible (comparable à la dernière, pas nulle).
3. Test de lecture du catalogue : `kubectl cnpg status <cluster> -n <ns>` (ou lecture du magasin) montre un premier point de récupérabilité et la dernière sauvegarde ; une lecture de la sauvegarde ne suffit pas à prouver une restauration : la preuve de restauration reste celle des exercices déjà faits (`*-restore-drill`).
4. L'archivage des WAL est sain (`ContinuousArchiving` vrai).

**Délai attendu.** Quelques minutes pour les petites bases, plusieurs dizaines de minutes pour `immich` et `pinepods-db` (`NOT_PROVEN`, à mesurer sur la première sauvegarde). Prévoir 2 heures pour l'ensemble.

**Arrêt.** Si une sauvegarde échoue ou reste sans `completed` après 30 minutes : arrêter, ne pas lancer le lot 4 pour ce cluster, rapporter à Paul. Ne jamais mettre à jour le moteur d'un volume de base sans sauvegarde fraîche `completed`.

## Étape 0 : essai sur volumes jetables (avant tout volume de données)

1. **Volume jetable d'essai.** Créer un volume `longhorn-essai-moteur` avec la même StorageClass que les volumes de données, 1 réplica, 1 Gio, attaché à un Pod de test. Y écrire des données de contrôle (par exemple 200 Mo de blocs pseudo-aléatoires) et noter leur somme de contrôle SHA-256.
2. **Mise à jour en ligne** du volume jetable (volume attaché, Pod en cours d'exécution). Critères `PASS` : moteur 1.13.1, robustesse `healthy`, 1 réplica, Pod sans redémarrage, somme de contrôle identique, écriture et lecture continues pendant la mise à jour. Critères d'arrêt : réplica non planifiable, volume `degraded` ou `faulted`, somme différente, Pod redémarré. Tout arrêt bloque la suite et se rapporte à Paul.
3. **Mise à jour hors ligne** d'un second volume jetable (Pod supprimé, volume détaché, « Upgrade Engine », rattachement). Mêmes critères.
4. **Volume reconstructible** : un cache de CI (`optio`, `arc-runners`) ou un volume d'essai (`drill-*`). Mêmes critères, plus la durée.
5. Supprimer les volumes et Pods jetables, puis consigner les résultats dans `docs/state/CURRENT.md`.
6. Seulement après ces quatre `PASS` : lot 0, puis lots suivants.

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
