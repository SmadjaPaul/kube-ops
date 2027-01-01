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

**Méthode retenue.** kube-ops#3539 ajoute, pour 12 clusters, un `ScheduledBackup` à la demande (modèle `immich-postgresql-a-la-demande` : `immediate: true`, plugin `barman-cloud`, magasin R2 du cluster) **suspendu** (`suspend: true`) : la fusion ne lance rien. Les 12 objets se lancent **par vagues de 2** : une petite PR par vague passe `suspend` à `false` pour ses 2 objets. Vagues : 1 `vikunja` + `sure` ; 2 `romm` + `sparkyfitness` ; 3 `paperless` + `hindsight` ; 4 `pinepods` + `matrix-mas` ; 5 `matrix-synapse` + `immich` ; 6 `pg-shared-homelab` + `authentik`. On n'ouvre la PR de la vague N+1 qu'après la preuve de la vague N (critères ci-dessous). `bookorbit-postgresql` est traité par kube-ops#3537 ; `polyfin-db` n'est pas sauvegardé (D-2026-12-26-09). Après la phase 4 : une PR retire les objets ; leurs `Backup` partent avec (`backupOwnerReference: self`), les sauvegardes déjà écrites restent 14 jours dans R2. `NOT_PROVEN` : que la levée de la suspension déclenche la sauvegarde immédiate ; la vague 1 le vérifie ; repli : un `Backup` créé à la main par l'administrateur mandaté de Paul.

**Ordre.** Les 6 vagues ci-dessus, du moins au plus critique ; `bookorbit` après la vague 5 (selon kube-ops#3537), `pg-shared-homelab` et `authentik` en dernier. 2 sauvegardes en parallèle au plus : une vague à la fois.

**Critère de fin, par cluster** (tous requis) :
1. `kubectl get backups.postgresql.cnpg.io -n <ns>` : la sauvegarde a `phase: completed`.
2. Son `stoppedAt` date de moins de 24 h, et la taille de la sauvegarde dans le magasin est plausible (comparable à la dernière, pas nulle).
3. Test de lecture du catalogue : `kubectl cnpg status <cluster> -n <ns>` (ou lecture du magasin) montre un premier point de récupérabilité et la dernière sauvegarde ; une lecture de la sauvegarde ne suffit pas à prouver une restauration : la preuve de restauration reste celle des exercices déjà faits (`*-restore-drill`).
4. L'archivage des WAL est sain (`ContinuousArchiving` vrai).

**Délai attendu.** Une vague : 5 à 15 minutes pour les petites bases ; `immich` (vague 5) et `pinepods-db` (vague 4) à mesurer (`NOT_PROVEN`). Les 6 vagues : 1 h à 1 h 30 avec les contrôles.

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

## Durées et coupures estimées (relevé du 2027-01-01 17:58 UTC)

Données : 116 volumes en moteur 1.12.1. **49 détachés** (56,6 Gio réellement écrits, 498 Gio provisionnés). **67 attachés** (264 Gio écrits, 3 163 Gio provisionnés) : 41 de moins de 1 Gio écrit, 20 entre 1 et 10 Gio, 6 de plus de 10 Gio (`prometheus` 39,6 Gio, `polyfin-data` 38,4, `media-share` 37,2, `polyfin-cache` 34,8, `opencloud-data` 24,1, `trivy` 13,7). Tous en 1 réplica, un seul nœud.

**Hypothèses (toutes `NOT_PROVEN`, la phase 0 les mesure)** : (a) la mise à jour en ligne change le processus moteur et relance le processus réplica sur les mêmes données, sans copie : quelques secondes à une minute par volume, avec une pause d'écriture de quelques secondes ; (b) pire cas si Longhorn copie les données : 264 Gio à environ 100 à 150 Mo/s (débit des disques non mesuré) = 30 à 45 minutes pour tous les volumes attachés, 5 à 7 minutes pour le plus gros ; (c) une pause d'écriture de plus de 30 s peut redémarrer un pod ; dans ce cas, passer à la mise à jour hors ligne (mise à l'échelle à 0, patch, remise à l'échelle) : coupure de 3 à 5 minutes par application.

| Phase | Volumes | Durée estimée (contrôles compris) | Coupure attendue | Applications touchées (pause d'écriture de quelques secondes) |
|---|---|---|---|---|
| 0 | 2 jetables + 1 reconstructible | 30 à 45 min | aucune | aucune (volumes d'essai, cache CI) |
| 1 | 49 détachés (5 en série) + 12 petits attachés | 45 à 60 min | aucune | `ntfy`, `mqtt`, `recos`, `changedetection`, `headwind-mdm`, `open-connector`, `trivy`, `rustical-pilot`, `postmill-valkey`, `silverbullet`, `trek`, `vikunja-files` |
| 2 | 12 volumes d'applications | 30 à 45 min | aucune | `karakeep`, `grist`, `agentgateway`, `music-assistant`, `optio`, `atelier-video`, `fleet`, `home-assistant`, `sure-storage`, `wellness`, `pinepods-backups`, `paperless-data` |
| 3 | 8 gros volumes | 1 h à 1 h 30 (un par un, 5 à 10 min chacun) | aucune ; à mesurer sur `media-share` | `polyfin`, `aiostreams`, `rakazo`, `immich` (photos), médias, `opencloud`, `pinepods` |
| 4 | environ 22 volumes de bases (données puis WAL) | 1 h 30 à 2 h, plus 1 h à 1 h 30 de sauvegardes | aucune attendue ; une base peut redémarrer seule | `vikunja`, `sure`, `romm`, `wellness`, `paperless`, `hindsight`, `matrix`, `immich`, `pinepods`, `bookorbit`, `polyfin`, `pg-shared-homelab` (toutes les applications qui l'utilisent), `authentik` (connexion de tous les services, en dernier) |

Total phases 0 à 4 : 5 h 15 à 7 h 30 de travail, sauvegardes comprises. Rien n'a été mesuré sur ce cluster : `NOT_PROVEN`.

## Calendrier proposé

Le Mac ne sert à rien entre le 02/01 00:00 et 03:30 UTC (aucun essai, aucune action).

- **Samedi 02/01, après-midi (po sur place)** : phase 0 seule d'abord, puis, si elle passe, phases 1 et 2. Durée : 1 h 45 à 2 h 30 au total. Les phases 3 et 4 ne tiennent pas dans la même après-midi sans fatigue ni risque : un cluster à nœud unique ne tolère pas une erreur de rythme.
- **Autre jour (po sur place)** : phase 3 (gros volumes), puis les sauvegardes par vagues, puis la phase 4 : 3 h 30 à 5 h. Les sauvegardes se font le même jour que la phase 4 (moins de 24 h avant chaque base).
- **Troisième jour** : Talos 1.14.9 seul (instantané etcd, instantané Proxmox, montée, contrôles) : 1 h 30 à 2 h, avec une coupure complète du nœud de 5 à 20 minutes (`NOT_PROVEN` : seule la coupure ICMP de 11 s est mesurée). Talos 1.15.0 : après l'épreuve sur VM jetable décrite dans homelab-infra#1372, et un accord séparé.
- Tout samedi (phases 0 à 4 + sauvegardes + Talos) : 7 h à 9 h 30 sans marge : déconseillé.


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
