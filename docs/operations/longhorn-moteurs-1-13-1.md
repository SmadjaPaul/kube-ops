# Longhorn : moteurs des volumes de 1.12.1 vers 1.13.1 (PLT-1114)

Statut : **BROUILLON, rien n'est appliqué.** Relevé du 2027-01-01, 17:50 UTC (`date -u` : 17:50:49 au début de la mesure des volumes, 17:50:51 à la fin ; niveau `RUNTIME`, lecture seule). Cette PR décrit la méthode. Elle ne change aucun réglage et ne lance aucune mise à jour. Chaque phase exige l'accord nommé de Paul avec le numéro de cette PR, **phase par phase** : l'accord de la phase 0 n'ouvre pas la phase 1.

## Conclusion

- Le gestionnaire Longhorn est en 1.13.1 depuis le 30/12. **116 volumes** utilisent encore le moteur 1.12.1 (67 attachés, 49 détachés). **6 volumes** sont en 1.13.1 (5 attachés, 1 détaché). Total : **122 volumes**, tous avec `frontend: blockdev`.
- Le nœud est unique (`homeops-01`). Chaque volume a **1 réplica** : aucune copie de secours ne protège pendant la mise à jour.
- La mise à jour automatique est désactivée (`concurrent-automatic-engine-upgrade-per-node-limit` vaut 0). Rien ne bouge seul.
- Méthode retenue : mise à jour **en ligne** des volumes attachés et **hors ligne** des volumes détachés, par lots, sans réglage automatique global.
- `NOT_PROVEN` : le comportement de la mise à jour en ligne avec un seul réplica sur un seul nœud. La documentation 1.13 ne le couvre pas. Une **étape 0** (volumes jetables) l'éprouve avant tout volume de données.
- **Bases sans sauvegarde** : `polyfin-db` n'a volontairement aucune sauvegarde (D-2026-12-26-09) : la perte est acceptée par Paul. `bookorbit-postgresql` n'en a pas encore : sa sauvegarde vers R2 est ajoutée par kube-ops#3537 (décision D-2027-01-01-02, homelab-infra#1385). Les 12 autres clusters ont une sauvegarde, à rafraîchir avant la phase 4 (section « Sauvegardes à la demande »).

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
| 1.13.1 | 5 | 1 |

Les volumes détachés sont surtout des restes d'essais (`drill-*`, `*-restore-*`, `restore-test-longhorn`, `pg-shared-restore-drill`) et des caches de CI (`optio`, 12 volumes). Un volume détaché prend le nouveau moteur au prochain attachement ou par une mise à jour hors ligne sans coupure d'application.

## Règles communes

1. **Avant le premier lot** : sauvegarde Longhorn et sauvegarde Velero récentes et vérifiées pour chaque volume du lot ; instantané etcd frais ; aucune sauvegarde ni restauration Longhorn en cours (`backup-concurrent-limit` 2, `restore-concurrent-limit` 2).
2. **Un lot à la fois**, au plus **3 volumes en parallèle**. Un volume après l'autre pour les bases et les gros volumes.
3. **Fenêtre** : hors des créneaux de sauvegarde (Velero, copie Longhorn du mercredi 03:22 UTC, sauvegardes CNPG).
4. **Arrêt du lot** si un volume passe à `degraded` ou `faulted`, si le nœud signale `DiskPressure`, ou si moins de 2 Gio de mémoire restent disponibles.
5. Aucun changement de Talos ni de Proxmox pendant les lots. Une seule intervention à la fois sur le nœud.

## Préalable : sauvegardes des bases (relevé du 2027-01-01, 17:50 UTC)

| Base | Sauvegarde CNPG (barman) | Autre copie | Statut |
|---|---|---|---|
| `pg-shared-homelab` | quotidienne, dernière le 01/01 03:48 | Velero `databases` | prête |
| `authentik-postgresql-restored`, `hindsight-db`, `matrix-*` (mas, synapse), `paperless`, `sparkyfitness-db` | hebdomadaire, dernière le 27/12 | Velero `matrix` quotidienne (01/01 02:46) ; Longhorn hors site, dernière copie des volumes `synapse` le 30/12 | à rafraîchir avant la phase 4 (sauvegarde à la demande) |
| `immich`, `pinepods-db`, `romm`, `sure`, `vikunja` | hebdomadaire, plus une sauvegarde manuelle du 30/12 | Longhorn hors site | à rafraîchir avant la phase 4 |
| `polyfin-db` | **aucune, par décision** : D-2026-12-26-09 (« aucune sauvegarde ; perte acceptée »). Dernière sauvegarde ancienne : 14/12. | Copie Longhorn hors site du volume : 30/12 07:48 (restes d'avant la décision ; le cluster porte l'étiquette `offsite: disabled`) | **pas un préalable** : Paul accepte la perte. Si Paul veut une sauvegarde avant les moteurs, il doit le décider (nouvelle décision), comme pour BookOrbit. |
| `bookorbit-postgresql` | aucune planification ; dernière sauvegarde manuelle le 24/12 | Longhorn hors site : dernière copie le 30/12 07:48 | **préalable** : fusion et application de kube-ops#3537 (sauvegarde vers R2, tête `2412dc8892b070cb9ccb9590c5627f02b5a31e9f`), puis une sauvegarde `completed`. Pas de doublon avec cette PR : aucune ligne `bookorbit` n'est ajoutée ici. |

`synapse` a bien une sauvegarde hebdomadaire (27/12) : pas de blocage, à rafraîchir. La décision D-2026-12-26-09 s'applique à `polyfin-db` : aucune PR de sauvegarde n'est proposée tant que Paul n'a pas décidé autrement.

## Sauvegardes à la demande avant la phase 4

But : une sauvegarde de base fraîche (moins de 24 h) pour chaque cluster CNPG de la phase 4, juste avant sa mise à jour de moteur. Clusters concernés (13 : les 14 du cluster moins `polyfin-db`, qui n'est pas sauvegardé) : `authentik-postgresql-restored`, `pg-shared-homelab`, `hindsight-db`, `immich-postgresql`, `matrix-mas-postgresql-fast`, `matrix-synapse-postgresql-fast`, `paperless-postgresql`, `pinepods-db`, `romm-postgresql`, `sure-postgresql`, `vikunja-postgresql`, `sparkyfitness-db`, et `bookorbit-postgresql` (après kube-ops#3537).

**Méthode retenue (celle du dépôt).** Une PR ajoute, par cluster, un `ScheduledBackup` à la demande sur le modèle de `k8s/applications/media/immich/immich-server/database-on-demand-backup.yaml` : `immediate: true`, `method: plugin`, `barman-cloud.cloudnative-pg.io`, magasin R2 du cluster (`<app>-r2-store`, rétention 14 jours), `backupOwnerReference: self`, étiquette `backup.smadja.dev/purpose: a-la-demande`. Argo CD l'applique et CNPG lance la sauvegarde. Un objet `Backup` fixe serait effacé par la rétention puis recréé : à éviter. Un `Backup` créé à la main avec un accès en écriture au cluster est possible seulement pour l'administrateur mandaté de Paul, et jamais par un agent en lecture seule (`kubectl-ro`).

**Ordre.** Du moins critique au plus critique, comme les lots : `vikunja`, `sure`, `romm`, `sparkyfitness`, `paperless`, `hindsight`, `pinepods`, `matrix` (mas, puis synapse), `immich`, `bookorbit`, puis `pg-shared-homelab` et `authentik`. Au plus 2 sauvegardes en parallèle (`backup-concurrent-limit` Longhorn à 2, même prudence pour R2).

**Critère de fin, par cluster** (tous requis) :
1. `kubectl get backups.postgresql.cnpg.io -n <ns>` : la sauvegarde a `phase: completed`.
2. Son `stoppedAt` date de moins de 24 h, et la taille de la sauvegarde dans le magasin est plausible (comparable à la dernière, pas nulle).
3. Test de lecture du catalogue : `kubectl cnpg status <cluster> -n <ns>` (ou lecture du magasin) montre un premier point de récupérabilité et la dernière sauvegarde ; une lecture de la sauvegarde ne suffit pas à prouver une restauration : la preuve de restauration reste celle des exercices déjà faits (`*-restore-drill`).
4. L'archivage des WAL est sain (`ContinuousArchiving` vrai).

**Délai attendu.** Quelques minutes pour les petites bases, plusieurs dizaines de minutes pour `immich` et `pinepods-db` (`NOT_PROVEN`, à mesurer sur la première sauvegarde). Prévoir 2 heures pour l'ensemble.

**Arrêt.** Si une sauvegarde échoue ou reste sans `completed` après 30 minutes : arrêter, ne pas lancer la phase 4 pour ce cluster, rapporter à Paul. Ne jamais mettre à jour le moteur d'un volume de base sans sauvegarde fraîche `completed`.

## Comment le relevé a été fait

Commande (lecture seule, identité admin IA, 2027-01-01 17:50:49 à 17:50:51 UTC) :

```bash
date -u +%FT%TZ
bash scripts/admin-ia-kubectl.sh get volumes.longhorn.io -n longhorn-system \
  -o jsonpath='{range .items[*]}{.status.currentImage}{"|"}{.status.state}{"|"}{.status.robustness}{"|"}{.spec.frontend}{"\n"}{end}'
date -u +%FT%TZ
```

Résultat : 122 lignes ; 67 en 1.12.1 attachés `healthy`, 49 en 1.12.1 détachés, 5 en 1.13.1 attachés `healthy`, 1 en 1.13.1 détaché ; 122 `blockdev`. Les relevés précédents de la même journée donnaient 123 lignes (un volume d'essai supprimé entre-temps). **Refaire ce comptage juste avant chaque phase.**

## Identité et commandes d'exécution (sans interface)

- L'identité admin IA **ne peut pas** modifier les volumes Longhorn (`kubectl auth can-i patch volumes.longhorn.io` : non, relevé le 2027-01-01). L'exécution se fait avec l'identité opérateur de l'administrateur mandaté de Paul : `just kubectl` (depuis le dépôt homelab-infra), sur la Mac de Paul, avec son accord de phase. Aucun agent en lecture seule (`kubectl-ro`) n'exécute ces commandes.
- Le moteur visé est l'image `docker.io/longhornio/longhorn-engine:v1.13.1`, la valeur que porte déjà `status.currentImage` des volumes en 1.13.1.
- Mise à jour d'un volume (en ligne s'il est attaché, hors ligne s'il est détaché) : on change `spec.image` du volume ; le gestionnaire réalise alors la mise à jour. `NOT_PROVEN` : la documentation décrit seulement l'interface ; cette commande correspond à ce que fait la mise à jour automatique, et l'étape 0 la vérifie.

```bash
# variables d'une exécution (exemple : un volume)
V=pvc-xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx
IMG=docker.io/longhornio/longhorn-engine:v1.13.1

# 1. avant : état du volume
just kubectl get volumes.longhorn.io -n longhorn-system "$V" \
  -o jsonpath='{.status.state} {.status.robustness} {.status.currentImage}{"\n"}'

# 2. mise à jour (le volume doit être healthy s'il est attaché)
just kubectl patch volumes.longhorn.io -n longhorn-system "$V" --type merge \
  -p "{\"spec\":{\"image\":\"$IMG\"}}"

# 3. boucle de contrôle : attendre le moteur 1.13.1 et healthy (arrêt après 10 minutes)
for i in $(seq 1 60); do
  s=$(just kubectl get volumes.longhorn.io -n longhorn-system "$V" \
    -o jsonpath='{.status.currentImage} {.status.robustness} {.status.state}')
  echo "$(date -u +%T) $s"
  case "$s" in "$IMG healthy attached"|"$IMG unknown detached") break;; esac
  sleep 10
done
```

Arrêt du lot si la boucle n'atteint pas l'état final en 10 minutes, si la robustesse passe à `degraded` ou `faulted`, ou si le volume affiche un écart durable entre `spec.image` et `status.currentImage` (le gestionnaire réessaie alors en boucle : ne pas le laisser seul).

Un lot de volumes détachés se traite avec la même commande, volume après volume, 5 en série au plus. Un volume avec un frontal iSCSI ne supporte pas la mise à jour en ligne : aucun volume n'est dans ce cas (122 `blockdev`).

## Phases (chaque phase demande l'accord nommé de Paul)

| Phase | Volumes | Méthode | Coupure attendue |
|---|---|---|---|
| **0** | Volumes jetables créés pour l'essai, puis un volume reconstructible (cache CI `optio` ou `arc-runners`, ou un volume `drill-*`) | en ligne puis hors ligne | aucune ; critères ci-dessous |
| **1** | Restes détachés (49 : `drill-*`, `*-restore-*`, `optio` détachés, etc.), puis petits volumes non critiques attachés de 1 à 5 Gio : `ntfy`, `mqtt`, `recos`, `changedetection`, `headwind-mdm`, `open-connector`, `trivy-system`, `rustical-pilot`, `postmill-valkey`, `silverbullet`, `trek`, `vikunja-files` | hors ligne pour les détachés, en ligne pour les attachés | aucune attendue |
| **2** | Applications avec données : `karakeep`, `grist`, `agentgateway`, `music-assistant`, `optio`, `atelier-video`, `fleet`, `home-assistant`, `sure-storage`, `wellness`, `pinepods-backups`, `paperless-data` | en ligne | aucune attendue |
| **3** | Gros volumes de fichiers : `polyfin-cache`, `polyfin-data`, `aiostreams-data`, `rakazo-data`, `immich/library` (100 Gio), `media-share` (2 Tio), `opencloud-data` (400 Gio), `pinepods-downloads` | en ligne, un par un | aucune attendue ; durée à mesurer |
| **4** | Volumes des bases CNPG et leurs WAL, un volume à la fois : `vikunja`, `sure`, `romm`, `wellness`, `paperless`, `hindsight`, `matrix` (mas, synapse), `immich`, `pinepods-db`, `bookorbit` (après kube-ops#3537), `polyfin-db` (sans sauvegarde, perte acceptée : D-2026-12-26-09), puis `pg-shared-homelab` et `authentik` | en ligne, données puis WAL | aucune attendue ; si une coupure survient, la base redémarre seule |

### Phase 0 : essai sur volumes jetables (à accorder seule, en premier)

1. **Volume jetable d'essai.** Créer un volume `longhorn-essai-moteur` avec la même StorageClass que les volumes de données, 1 réplica, 1 Gio, attaché à un Pod de test. Y écrire des données de contrôle (par exemple 200 Mo de blocs pseudo-aléatoires) et noter leur somme de contrôle SHA-256.
2. **Mise à jour en ligne** du volume jetable, Pod en cours d'exécution (commande ci-dessus). `PASS` : moteur 1.13.1, `healthy`, 1 réplica, Pod sans redémarrage, somme de contrôle identique, écriture et lecture continues pendant la mise à jour. **Arrêt** : réplica non planifiable, `degraded`, `faulted`, somme différente, Pod redémarré.
3. **Mise à jour hors ligne** d'un second volume jetable (Pod supprimé, volume détaché, même commande, rattachement). Mêmes critères.
4. **Volume reconstructible** : mêmes critères, plus la durée.
5. Supprimer les volumes et Pods jetables, puis consigner les résultats dans `docs/state/CURRENT.md`.
6. Les phases suivantes ne s'ouvrent qu'après ces résultats **et** un nouvel accord de Paul.

Conditions communes à chaque phase : sauvegardes vérifiées, aucune sauvegarde ni restauration Longhorn en cours, hors des créneaux de sauvegarde, 3 volumes en parallèle au plus, arrêt si moins de 2 Gio de mémoire.

## Contrôle après chaque lot ou phase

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
