# Longhorn : moteurs des volumes de 1.12.1 vers 1.13.1 (PLT-1114)

Statut : **BROUILLON, la PR elle-même ne change aucun fichier de configuration du cluster.** Relevé du 2027-01-01, 17:50 UTC (`date -u` : 17:50:49 au début de la mesure des volumes, 17:50:51 à la fin ; niveau `RUNTIME`, lecture seule). Deux essais réels ont eu lieu le 01/01 avec l'accord de po (phase 0) : volumes jetables créés puis supprimés (18:05 et 22:28 UTC, moteur 1.13.1 imposé par Longhorn à la création : `BLOCKED`), et mise à jour **hors ligne** du volume reconstructible `pvc-aca051a0-7332-49c7-9167-212a10eaf362` (cache CI tf-plugin) à 22:29 UTC, `PASS` partiel (sections « Résultat »). Aucun autre volume n'a été modifié. La phase 0 bis (mise à jour **en ligne** du volume d'index Karakeep, accord de po du 01/01 à 22:48 UTC) a été exécutée le 02/01 à 06:04 UTC : `PASS` (section « Résultat de la phase 0 bis »). La phase 1 (accord de po du 02/01 à 12:27 UTC, sans `trivy`) a été exécutée le 02/01 de 13:26 à 13:34 UTC : `PASS`, 60 volumes sur 60 (section « Résultat de la phase 1 »). La phase 2 (accords de po du 02/01 à 13:43 et 13:46 UTC) a été exécutée le même jour de 14:03 à 14:08 UTC : `PASS`, 15 volumes sur 15. La phase 3 (accord de po du 02/01 à 14:16 UTC) a été exécutée de 14:27 à 14:29 UTC : `PASS`, 7 volumes sur 7, `media-share` compris (section « Résultat des phases 2 et 3 »). La phase 4 (accord de po du 02/01 à 15:36 UTC) a été exécutée le même jour : sauvegardes manuelles de 15:37 à 16:00 UTC, puis 21 volumes de bases de données (données et WAL, 14 clusters CNPG) de 16:02 à 16:31 UTC : `PASS` (section « Résultat de la phase 4 »). **Phases 0 à 4 faites** : 10 volumes attachés restent en moteur 1.12.1 (exclus ou hors des phases accordées). Chaque phase exige l'accord nommé de Paul avec le numéro de cette PR, **phase par phase** : l'accord de la phase 0 n'ouvre pas la phase 1.

## Conclusion

- Le gestionnaire Longhorn est en 1.13.1 depuis le 30/12. **115 volumes** utilisent encore le moteur 1.12.1 (65 attachés, 50 détachés). **5 volumes** sont en 1.13.1 (4 attachés, 1 détaché). Total : **120 volumes**, tous avec `frontend: blockdev` (recompté le 01/01 à 21:45 UTC, après la suppression de l'essai OpenCloud à 21:18 UTC ; relevé de 17:50 UTC : 122 volumes, 116 + 6).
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
| Le frontal iSCSI ne supporte pas la mise à jour en ligne | Documenté. Relevé réel : 120 volumes sur 120 (122 sur 122 à 17:50 UTC) ont `frontend: blockdev`, aucun n'a le frontal iSCSI. |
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

Tableau du 01/01 à 17:50 UTC. Recomptage du 01/01 à 21:45 UTC : 65 attachés + 50 détachés en 1.12.1, 4 attachés + 1 détaché en 1.13.1 (120 volumes), voir la section « Comment le relevé a été fait ». Depuis, le cache tf-plugin est passé en 1.13.1 (22:29 UTC).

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

Résultat : 122 lignes ; 67 en 1.12.1 attachés `healthy`, 49 en 1.12.1 détachés, 5 en 1.13.1 attachés `healthy`, 1 en 1.13.1 détaché ; 122 `blockdev`. Les relevés précédents de la même journée donnaient 123 lignes (un volume d'essai supprimé entre-temps). Comptage refait le 01/01 à 21:45:47 UTC (même commande) : 120 lignes ; 65 en 1.12.1 attachés `healthy`, 50 en 1.12.1 détachés, 4 en 1.13.1 attachés `healthy`, 1 en 1.13.1 détaché ; 120 `blockdev` ; `refCount` des images : 1.12.1 = 345, 1.13.1 = 15. **Refaire ce comptage juste avant chaque phase.**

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

Un lot de volumes détachés se traite avec la même commande, volume après volume, 5 en série au plus. Un volume avec un frontal iSCSI ne supporte pas la mise à jour en ligne : aucun volume n'est dans ce cas (120 `blockdev` au dernier relevé).

## Phases (chaque phase demande l'accord nommé de Paul)

| Phase | Volumes | Méthode | Coupure attendue |
|---|---|---|---|
| **0** | Volumes jetables créés pour l'essai, puis un volume reconstructible (cache CI `optio` ou `arc-runners`, ou un volume `drill-*`) | en ligne puis hors ligne | aucune ; critères ci-dessous |
| **1** | Restes détachés (49 : `drill-*`, `*-restore-*`, `optio` détachés, etc.), puis petits volumes non critiques attachés de 1 à 5 Gio : `ntfy`, `mqtt`, `recos`, `changedetection`, `headwind-mdm`, `open-connector`, `trivy-system`, `rustical-pilot`, `postmill-valkey`, `silverbullet` (retiré de Git, PLT-1110), `trek`, `vikunja-files` | hors ligne pour les détachés, en ligne pour les attachés | aucune attendue |
| **2** | Applications avec données : `karakeep`, `grist`, `agentgateway`, `music-assistant`, `optio`, `atelier-video`, `fleet`, `home-assistant`, `sure-storage`, `wellness`, `pinepods-backups`, `paperless-data` | en ligne | aucune attendue |
| **3** | Gros volumes de fichiers : `polyfin-cache`, `polyfin-data`, `aiostreams-data`, `rakazo-data`, `immich/library` (100 Gio), `media-share` (2 Tio), `opencloud-data` (400 Gio), `pinepods-downloads` | en ligne, un par un | aucune attendue ; durée à mesurer |
| **4** | Volumes des bases CNPG et leurs WAL, un volume à la fois : `vikunja`, `sure`, `romm`, `wellness`, `paperless`, `hindsight`, `matrix` (mas, synapse), `immich`, `pinepods-db`, `bookorbit` (après kube-ops#3537), `polyfin-db` (sans sauvegarde, perte acceptée : D-2026-12-26-09), puis `pg-shared-homelab` et `authentik` | en ligne, données puis WAL | aucune attendue ; si une coupure survient, la base redémarre seule |

### Phase 0 : essai sur volumes jetables (à accorder seule, en premier)

**Écrit seulement : rien n'est lancé.** Accord nommé de Paul exigé, avec le numéro de cette PR. Exécution par l'identité opérateur de l'administrateur mandaté de Paul (`just kubectl`). Rien n'est créé par Argo CD : les fichiers ci-dessous s'appliquent à la main, depuis le document, et ne vont dans aucun dossier `k8s/`.

**Noms choisis à l'avance (les seuls objets que la phase 0 crée, modifie ou supprime)**

| Objet | Nom exact |
|---|---|
| Namespace d'essai | `longhorn-moteurs-essai` |
| Volume jetable 1 (mise à jour en ligne) | PVC `essai-en-ligne` et Pod `essai-en-ligne` |
| Volume jetable 2 (mise à jour hors ligne) | PVC `essai-hors-ligne` et Pod `essai-hors-ligne` |
| Volume reconstructible (mise à jour en ligne, jamais supprimé) | PVC `arc-runners/homelab-infra-ci-tf-plugin-cache`, volume Longhorn `pvc-aca051a0-7332-49c7-9167-212a10eaf362` (relevé du 2027-01-01 18:03 UTC : moteur 1.12.1, `attached`, `healthy`, 10 Gio, monté par un Pod de runner ARC) |

Les volumes Longhorn des deux PVC d'essai portent un nom `pvc-<uid>` connu seulement après la création ; la commande de contrôle ci-dessous le retrouve et vérifie qu'il appartient bien à `longhorn-moteurs-essai/essai-en-ligne` ou `essai-hors-ligne`.

**Pourquoi ce volume reconstructible.** C'est le cache OpenTofu de la CI : écrit une fois par version de fournisseur, relu ensuite, sans sauvegarde, reconstruit à la demande (commentaire de `k8s/optional/github-actions-arc-homelab-infra/tf-plugin-cache-pvc.yaml`). Si le cache est abîmé, on **vide son contenu** (`docs/operations/ci-tf-plugin-cache.md`) ; on ne recrée pas le volume, on ne le supprime pas. Avant : aucune exécution de CI en cours (`gh run list --status in_progress` vide sur homelab-infra et kube-ops) et aucun Pod de runner actif hors écoute, car toutes les exécutions montent ce volume.

**StorageClass.** `longhorn-drill` : mêmes paramètres que `longhorn-fast`, classe des volumes de données (`dataEngine: v1`, `dataLocality: best-effort`, `diskSelector: fast`, `fsType: ext4`, `numberOfReplicas: 1`), plus deux différences voulues : `reclaimPolicy: Delete` (la suppression du PVC supprime le volume : aucun reste) et le groupe de tâches `drill-no-backup` (aucune sauvegarde ni copie hors site d'un volume d'essai). Relevé en lecture seule le 2027-01-01 18:02 UTC.

**1. Namespace, quota, politique réseau** (`essai-namespace.yaml`)

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: longhorn-moteurs-essai
  labels:
    purpose: plt-1114-essai-moteur-longhorn
    homelab/expires-at: "2027-01-08"
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: ResourceQuota
metadata:
  name: essai
  namespace: longhorn-moteurs-essai
spec:
  hard:
    pods: "2"
    persistentvolumeclaims: "2"
    requests.storage: 2Gi
    requests.cpu: 200m
    requests.memory: 128Mi
    limits.cpu: 500m
    limits.memory: 256Mi
---
# Aucune entrée ni sortie : les Pods d'essai n'ont besoin d'aucun réseau. Avec Cilium, une règle `- {}` vide sous `ingress` et `egress` sélectionne le trafic sans l'autoriser : tout le reste est refusé par défaut (même idiome que `k8s/applications/tools/simplelogin/base/networkpolicy.yaml`).
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata:
  name: refus-total
  namespace: longhorn-moteurs-essai
spec:
  endpointSelector: {}
  ingress:
    - {}
  egress:
    - {}
```

Aucune `NetworkPolicy` ouverte : une seule politique Cilium, qui refuse tout.

**2. Volumes et Pods de test** (`essai-volumes.yaml`)

```yaml
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: essai-en-ligne
  namespace: longhorn-moteurs-essai
  labels: {purpose: plt-1114-essai-moteur-longhorn}
spec:
  accessModes: [ReadWriteOnce]
  storageClassName: longhorn-drill
  resources: {requests: {storage: 1Gi}}
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: essai-hors-ligne
  namespace: longhorn-moteurs-essai
  labels: {purpose: plt-1114-essai-moteur-longhorn}
spec:
  accessModes: [ReadWriteOnce]
  storageClassName: longhorn-drill
  resources: {requests: {storage: 1Gi}}
---
apiVersion: v1
kind: Pod
metadata:
  name: essai-en-ligne
  namespace: longhorn-moteurs-essai
  labels: {purpose: plt-1114-essai-moteur-longhorn}
spec:
  restartPolicy: Never
  securityContext:
    runAsNonRoot: true
    runAsUser: 10001
    runAsGroup: 10001
    fsGroup: 10001
    fsGroupChangePolicy: OnRootMismatch
    seccompProfile: {type: RuntimeDefault}
  containers:
    - name: ecriture
      image: python:3.14.5-alpine3.22@sha256:1a5f0303fd8941565b5bbda3fac2345148a9fd8245d575c2971ccefcd77c78f6
      command:
        - sh
        - -c
        - |
          set -eu
          cd /data
          if [ ! -f controle.bin ]; then
            head -c 209715200 /dev/urandom > controle.bin
            sha256sum controle.bin > controle.sha256
            dd if=controle.bin of=controle.bin conv=notrunc,fsync status=none
          fi
          # une ligne horodatée par seconde, forcée sur disque : un écart de plus d'une seconde = pause d'écriture
          while true; do date +%s.%N | dd of=pouls.log oflag=append conv=notrunc,fsync status=none; sleep 1; done
      resources:
        requests: {cpu: 50m, memory: 64Mi}
        limits: {cpu: 250m, memory: 128Mi}
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities: {drop: [ALL]}
      volumeMounts:
        - {name: data, mountPath: /data}
  volumes:
    - name: data
      persistentVolumeClaim: {claimName: essai-en-ligne}
---
apiVersion: v1
kind: Pod
metadata:
  name: essai-hors-ligne
  namespace: longhorn-moteurs-essai
  labels: {purpose: plt-1114-essai-moteur-longhorn}
spec:
  restartPolicy: Never
  securityContext:
    runAsNonRoot: true
    runAsUser: 10001
    runAsGroup: 10001
    fsGroup: 10001
    fsGroupChangePolicy: OnRootMismatch
    seccompProfile: {type: RuntimeDefault}
  containers:
    - name: ecriture
      image: python:3.14.5-alpine3.22@sha256:1a5f0303fd8941565b5bbda3fac2345148a9fd8245d575c2971ccefcd77c78f6
      command:
        - sh
        - -c
        - |
          set -eu
          cd /data
          if [ ! -f controle.bin ]; then
            head -c 209715200 /dev/urandom > controle.bin
            sha256sum controle.bin > controle.sha256
            dd if=controle.bin of=controle.bin conv=notrunc,fsync status=none
          fi
          sha256sum -c controle.sha256
          sleep 3600
      resources:
        requests: {cpu: 50m, memory: 64Mi}
        limits: {cpu: 250m, memory: 128Mi}
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities: {drop: [ALL]}
      volumeMounts:
        - {name: data, mountPath: /data}
  volumes:
    - name: data
      persistentVolumeClaim: {claimName: essai-hors-ligne}
```

Données de contrôle : 200 Mo pseudo-aléatoires (`controle.bin`) et leur somme SHA-256 (`controle.sha256`), écrites par le Pod lui-même. Le quota limite l'essai à 2 Pods, 2 PVC et 2 Gio.

**3. Déroulé et critères** (`kc` = `just kubectl`, depuis homelab-infra)

1. Appliquer `essai-namespace.yaml`, puis `essai-volumes.yaml`. Attendre les deux Pods `Running` et les volumes `attached` (`kc get pods -n longhorn-moteurs-essai`). `PASS` : somme écrite, Pods sans redémarrage.
2. Relever les noms Longhorn : `V1=$(kc get pvc essai-en-ligne -n longhorn-moteurs-essai -o jsonpath='{.spec.volumeName}')`, idem `V2` pour `essai-hors-ligne`. Vérifier : `kc get volumes.longhorn.io -n longhorn-system "$V1" -o jsonpath='{.status.kubernetesStatus.namespace}/{.status.kubernetesStatus.pvcName} {.status.currentImage}'` donne `longhorn-moteurs-essai/essai-en-ligne` et `…longhorn-engine:v1.12.1`. Sinon : arrêt.
3. **Mise à jour en ligne de `essai-en-ligne`** pendant que le Pod écrit : commande `patch` de la section « Identité et commandes d'exécution », avec `V=$V1`. `PASS` : moteur 1.13.1 et `healthy` en moins de 10 minutes ; Pod sans redémarrage ; `kc exec -n longhorn-moteurs-essai essai-en-ligne -- sh -c 'cd /data && sha256sum -c controle.sha256'` répond `controle.bin: OK` ; écart maximal du journal `pouls.log` relevé (`awk 'NR>1{d=$1-p; if(d>m)m=d} {p=$1} END{print m}' /data/pouls.log` dans le Pod) inférieur à 30 s. **Arrêt** : réplica non planifiable, `degraded` ou `faulted`, somme différente, Pod redémarré.
4. **Mise à jour hors ligne de `essai-hors-ligne`** : supprimer le Pod `essai-hors-ligne` (nom explicite), attendre `detached`, patch avec `V=$V2`, recréer le Pod (réappliquer `essai-volumes.yaml`), lire `sha256sum -c` dans ses journaux : `OK`. Mêmes critères d'arrêt.
5. **Volume reconstructible** : `V=pvc-aca051a0-7332-49c7-9167-212a10eaf362`. Préconditions du paragraphe ci-dessus. Mise à jour en ligne avec la même commande. `PASS` : moteur 1.13.1, `healthy`, Pod de runner sans redémarrage, le dossier du cache se lit encore (`ls` dans le Pod de runner actif, ou lecture d'une exécution de CI suivante), durée de la pause notée. Ce volume n'est **jamais supprimé** par l'essai.
6. Rapporter à Paul (durées, pause maximale, débit observé), puis nettoyer (section suivante). Les phases 1 à 4 ne s'ouvrent qu'après ces résultats **et** un nouvel accord nommé.

**4. Suppression bornée aux seuls noms d'essai**

Jamais de sélecteur, jamais `--all`, jamais un nom calculé depuis une liste. Chaque suppression cite un nom explicite et ne part que si trois contrôles passent ; sinon la boucle s'arrête (`REFUS`).

```bash
NS=longhorn-moteurs-essai
kc() { just kubectl "$@"; }
# contrôle 1 : le namespace est bien celui de l'essai
test "$(kc get ns "$NS" -o jsonpath='{.metadata.labels.purpose}')" = plt-1114-essai-moteur-longhorn || { echo REFUS namespace; exit 1; }
for PVC in essai-en-ligne essai-hors-ligne; do
  # contrôle 2 : le PVC porte l'étiquette d'essai
  test "$(kc get pvc "$PVC" -n "$NS" -o jsonpath='{.metadata.labels.purpose}')" = plt-1114-essai-moteur-longhorn || { echo "REFUS pvc $PVC"; exit 1; }
  # contrôle 3 : le volume Longhorn appartient à ce PVC dans ce namespace
  V=$(kc get pvc "$PVC" -n "$NS" -o jsonpath='{.spec.volumeName}')
  test "$(kc get volumes.longhorn.io -n longhorn-system "$V" -o jsonpath='{.status.kubernetesStatus.namespace}/{.status.kubernetesStatus.pvcName}')" = "$NS/$PVC" || { echo "REFUS volume $V"; exit 1; }
  kc delete pod "$PVC" -n "$NS" --ignore-not-found
  kc delete pvc "$PVC" -n "$NS"
done
# le namespace ne part que s'il ne contient plus que l'essai (aucun autre Pod, PVC ni Secret applicatif)
kc get all,pvc -n "$NS"
kc delete namespace "$NS"
```

`longhorn-drill` a `reclaimPolicy: Delete` : la suppression du PVC supprime le volume Longhorn. Contrôle final : `kc get volumes.longhorn.io -n longhorn-system` ne montre plus `V1` ni `V2`. Le volume reconstructible n'apparaît dans aucune commande de suppression. La commande `delete namespace` est la seule qui supprime plus d'un objet ; elle ne s'exécute qu'après `kc get all,pvc` relu : il ne reste que les objets d'essai.

#### Résultat de la première tentative (2027-01-01, 18:05 à 18:10 UTC) : `BLOCKED`, correction proposée

- Exécuté avec l'accord de po (carte du 18:04 UTC), identité opérateur (`just kubectl`, aucune autorisation en attente). Namespace, quota et politique créés 18:05:15 ; PVC et Pods créés 18:05:27 ; les deux Pods `Running` à 18:08:11 (environ 2 min 45 s, dont le téléchargement de l'image).
- **Constat : les deux volumes d'essai sont nés avec le moteur 1.13.1** (`status.currentImage: …longhorn-engine:v1.13.1`, `attached`, `healthy`, 1 réplica). Le gestionnaire 1.13.1 crée tout nouveau volume avec son moteur par défaut. **La mise à jour 1.12.1 → 1.13.1 n'est donc pas testable avec ce YAML** : elle n'a pas été tentée. L'image de moteur 1.12.1 reste déployée (`deployed`, 348 références).
- Somme SHA-256 de contrôle écrite : `controle.bin` = `4e7186330f92ecf8aa92bb7387a412020758c2b528c70c56eade99f171e7d501` (en ligne) et `f3e5f63c3304cd1d899e7e831f3f66dbbbd092afc7ccacaedfc09fd90f0b2ce3` (hors ligne), relues : `OK` sur le volume en ligne (29 lignes de pouls, aucun redémarrage). Un premier contrôle a échoué par erreur de commande (mauvais dossier courant) ; la commande du document est corrigée.
- Volume reconstructible : **non touché**. Précondition non remplie : des Pods de runner ARC étaient actifs (`homelab-infra-ci-arc-runner-ffq8w` en `Running`, un second en `Pending`) et le nœud affichait 94 % de CPU.
- Nettoyage fait avec la procédure bornée (18:09:21 à 18:10:51) : les trois contrôles ont passé pour chaque PVC, Pods et PVC supprimés par nom, namespace supprimé après `get all,pvc` vide ; les deux volumes Longhorn ont disparu (0 restant). Le volume `pvc-aca051a0-…` est intact : moteur 1.12.1, `attached`, `healthy`.
- Mémoire de l'hôte Proxmox : non relue (le jeton Proxmox n'existe plus). Mémoire du nœud relevée à 76 %.

#### Méthode corrigée (remplace les deux PVC de l'étape 2 et la suppression de l'étape 4)

Validée par le coordinateur le 2027-01-01 à 18:12 UTC, dans le périmètre de la carte de po : phase 0, volumes jetables, aucune donnée touchée. Les Pods, le namespace, le quota et la politique réseau ne changent pas. **Les PVC dynamiques `essai-en-ligne` et `essai-hors-ligne` sont remplacés** par un objet Longhorn `Volume` en moteur 1.12.1, un PV statique et un PVC qui le réclame. Noms fixes :

| Objet | Nom exact |
|---|---|
| `Volume` Longhorn 1 (en ligne) | `essai-moteur-en-ligne` (namespace `longhorn-system`) |
| `Volume` Longhorn 2 (hors ligne) | `essai-moteur-hors-ligne` |
| PV 1 et 2 | `essai-moteur-en-ligne`, `essai-moteur-hors-ligne` |
| PVC 1 et 2 | `essai-en-ligne`, `essai-hors-ligne` (namespace `longhorn-moteurs-essai`) |

**Créneau et porte de départ.** L'essai ne démarre que si les trois conditions tiennent au moment du lancement, relevées en lecture seule : (1) aucun Pod de runner ARC `Running` (`kc get pods -A | grep arc-runner`) ; (2) CPU du nœud sous 60 % (`kc top node`) ; (3) mémoire **demandée** (`requests`) du nœud sous 85 % (`kc describe node homeops-01`, « Allocated resources »). Hors de ce créneau, aucun objet n'est créé. Si elles ne tiennent pas avant 00:00 UTC, l'essai est reporté au 02/01 après 03:30 UTC (le Mac reste libre de 00:00 à 03:30). Avant chaque étape : relire la mémoire demandée ; si un Pod d'essai reste `Pending` (« Insufficient memory »), faire une pause et ne rien forcer. On ne touche jamais aux runners.

**Objets** (`essai-volumes-1121.yaml`, à appliquer après `essai-namespace.yaml`, en remplacement des deux PVC de `essai-volumes.yaml` ; les deux Pods de ce fichier restent identiques)

```yaml
apiVersion: longhorn.io/v1beta2
kind: Volume
metadata:
  name: essai-moteur-en-ligne
  namespace: longhorn-system
  labels: {purpose: plt-1114-essai-moteur-longhorn}
spec:
  size: "1073741824"
  numberOfReplicas: 1
  frontend: blockdev
  image: docker.io/longhornio/longhorn-engine:v1.12.1
  dataEngine: v1
  dataLocality: best-effort
  diskSelector: [fast]
  staleReplicaTimeout: 30
  accessMode: rwo
---
apiVersion: longhorn.io/v1beta2
kind: Volume
metadata:
  name: essai-moteur-hors-ligne
  namespace: longhorn-system
  labels: {purpose: plt-1114-essai-moteur-longhorn}
spec:
  size: "1073741824"
  numberOfReplicas: 1
  frontend: blockdev
  image: docker.io/longhornio/longhorn-engine:v1.12.1
  dataEngine: v1
  dataLocality: best-effort
  diskSelector: [fast]
  staleReplicaTimeout: 30
  accessMode: rwo
---
apiVersion: v1
kind: PersistentVolume
metadata:
  name: essai-moteur-en-ligne
  labels: {purpose: plt-1114-essai-moteur-longhorn}
spec:
  capacity: {storage: 1Gi}
  accessModes: [ReadWriteOnce]
  persistentVolumeReclaimPolicy: Delete
  storageClassName: longhorn-static
  claimRef: {namespace: longhorn-moteurs-essai, name: essai-en-ligne}
  csi:
    driver: driver.longhorn.io
    fsType: ext4
    volumeHandle: essai-moteur-en-ligne
    volumeAttributes: {numberOfReplicas: "1", staleReplicaTimeout: "30"}
---
apiVersion: v1
kind: PersistentVolume
metadata:
  name: essai-moteur-hors-ligne
  labels: {purpose: plt-1114-essai-moteur-longhorn}
spec:
  capacity: {storage: 1Gi}
  accessModes: [ReadWriteOnce]
  persistentVolumeReclaimPolicy: Delete
  storageClassName: longhorn-static
  claimRef: {namespace: longhorn-moteurs-essai, name: essai-hors-ligne}
  csi:
    driver: driver.longhorn.io
    fsType: ext4
    volumeHandle: essai-moteur-hors-ligne
    volumeAttributes: {numberOfReplicas: "1", staleReplicaTimeout: "30"}
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: essai-en-ligne
  namespace: longhorn-moteurs-essai
  labels: {purpose: plt-1114-essai-moteur-longhorn}
spec:
  accessModes: [ReadWriteOnce]
  storageClassName: longhorn-static
  volumeName: essai-moteur-en-ligne
  resources: {requests: {storage: 1Gi}}
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: essai-hors-ligne
  namespace: longhorn-moteurs-essai
  labels: {purpose: plt-1114-essai-moteur-longhorn}
spec:
  accessModes: [ReadWriteOnce]
  storageClassName: longhorn-static
  volumeName: essai-moteur-hors-ligne
  resources: {requests: {storage: 1Gi}}
```

**Vérification du moteur au départ (obligatoire, avant tout Pod).** Après application des objets `Volume`, `PV` et `PVC` (sans les Pods) : `kc get volumes.longhorn.io -n longhorn-system essai-moteur-en-ligne -o jsonpath='{.spec.image} {.status.currentImage}'` doit donner `…longhorn-engine:v1.12.1` pour les deux champs, et de même pour `essai-moteur-hors-ligne`. **Si Longhorn refuse de créer le volume, ou s'il prend un autre moteur : arrêt, on n'insiste pas.** On supprime ce qui existe avec la suppression bornée ci-dessous, on rapporte, et on ne garde que l'essai sur le volume reconstructible, CI au repos. Puis appliquer les Pods et reprendre l'étape 3 du déroulé (`V1=essai-moteur-en-ligne`, `V2=essai-moteur-hors-ligne` : les noms sont fixes, plus de recherche dans le PVC).

**Suppression bornée (remplace l'étape 4).** Mêmes trois contrôles (namespace, PVC, volume), plus : l'étiquette `purpose` du PV et de l'objet `Volume`, et le `claimRef` du PV. Ordre : Pod, PVC, PV, `Volume`, chacun par nom explicite, aucun sélecteur, aucun `--all`.

```bash
NS=longhorn-moteurs-essai
kc() { just kubectl "$@"; }
L=plt-1114-essai-moteur-longhorn
test "$(kc get ns "$NS" -o jsonpath='{.metadata.labels.purpose}')" = "$L" || { echo REFUS namespace; exit 1; }
for N in en-ligne hors-ligne; do
  PVC=essai-$N; VOL=essai-moteur-$N
  test "$(kc get pvc "$PVC" -n "$NS" -o jsonpath='{.metadata.labels.purpose}')" = "$L" || { echo "REFUS pvc $PVC"; exit 1; }
  test "$(kc get pv "$VOL" -o jsonpath='{.metadata.labels.purpose} {.spec.claimRef.namespace}/{.spec.claimRef.name}')" = "$L $NS/$PVC" || { echo "REFUS pv $VOL"; exit 1; }
  test "$(kc get volumes.longhorn.io -n longhorn-system "$VOL" -o jsonpath='{.metadata.labels.purpose}')" = "$L" || { echo "REFUS volume $VOL"; exit 1; }
  kc delete pod "$PVC" -n "$NS" --ignore-not-found
  kc delete pvc "$PVC" -n "$NS"
  kc delete pv "$VOL" --ignore-not-found        # reclaimPolicy Delete : supprime normalement le volume Longhorn
  kc delete volumes.longhorn.io "$VOL" -n longhorn-system --ignore-not-found
done
kc get all,pvc -n "$NS"
kc delete namespace "$NS"
```

`NOT_PROVEN` : que Longhorn accepte de créer un volume sur un moteur qui n'est plus le moteur par défaut, et que le PV statique avec `longhorn-static` lie le PVC sans autre réglage. Le volume reconstructible, lui, n'apparaît jamais dans la suppression.

#### Résultat de la deuxième tentative (2027-01-01, 22:27 à 22:30 UTC) : `BLOCKED` pour les volumes jetables, `PASS` partiel pour le volume reconstructible

- Porte ouverte sur 3 relevés (22:23, 22:25, 22:27 : 0 runner, CPU 29/27/24 %, mémoire demandée 81/82/81 %). Tête de la PR relue : `c965a4e2…`. Namespace, quota et politique créés à 22:27:58 ; objets `Volume`, PV et PVC créés à 22:28:03 (`Bound`). Aucun Pod créé.
- **Longhorn a remplacé le moteur demandé** : les deux objets `Volume` créés avec `spec.image: …v1.12.1` portent `spec.image` et `status.currentImage` = `…v1.13.1` dès la création (contrôle obligatoire, 5 s après). Conformément à la règle, arrêt sans insister : pas de Pod, pas de mise à jour en ligne testée. Les volumes jetables **ne permettent pas** de tester 1.12.1 → 1.13.1 sur ce gestionnaire.
- Nettoyage (22:28:22 à 22:28:55) avec la suppression bornée, trois contrôles passés par PVC : PVC, PV, `Volume` supprimés par nom, namespace supprimé. Restant : 0 volume `essai`, 0 PV `essai`, namespace absent.
- **Volume reconstructible `pvc-aca051a0-7332-49c7-9167-212a10eaf362`** (détaché à 22:29 : aucun runner ne le montait, 0 runner `Running`, 0 Pod `Pending`, CPU 26 %, mémoire demandée 81 %). Mise à jour **hors ligne** (non en ligne comme prévu : le volume était détaché) : avant `detached unknown`, `spec.image` et `status.currentImage` = v1.12.1 ; patch de `spec.image` à 22:29:19 ; à 22:29:22 (3 s) : `status.currentImage` = v1.13.1, `detached`. `PASS` : mise à jour hors ligne de la méthode `spec.image` sur un volume réel, 3 s, sans erreur. `NOT_PROVEN` : l'attachement sous le moteur 1.13.1 et la lecture du cache par un runner (au prochain Pod de runner : contrôler `healthy`) ; la mise à jour **en ligne** ; la pause d'écriture ; les sommes SHA-256 (aucun volume d'essai n'a existé).
- Conséquence pour la suite : l'essai en ligne demande un volume existant en 1.12.1 : choisir un autre volume reconstructible attaché (par exemple un cache CI monté pendant un créneau) ou un volume `drill-*` encore en 1.12.1 (il en reste parmi les 50 détachés, à attacher par un Pod d'essai).

### Phase 0 bis : mise à jour en ligne d'un seul volume d'index (accord de po du 2027-01-01, 22:48 UTC)

**Accord.** Carte de po du 01/01 à 22:48 UTC : « Oui, index Karakeep » pour la mise à jour en ligne du moteur du seul volume ci-dessous. Aucun autre volume. Pas de phase 1.

| Objet | Nom exact |
|---|---|
| Volume Longhorn | `pvc-ea952b64-42d9-42ac-b65d-585f2474e0f9` (5 Gio, 0,27 Gio écrits, 1 réplica, moteur 1.12.1, `attached`, `healthy`, relevé du 01/01 à 22:30 UTC) |
| PVC / namespace | `meilisearch-data-meilisearch-0` / `karakeep` (StorageClass `longhorn-fast`) |
| Pod / StatefulSet | `meilisearch-0` (1/1, image `getmeili/meilisearch:v1.46.0`), sonde de disponibilité `/health` toutes les 15 s, échec après 3 essais |
| Pourquoi ce volume | Le plus petit volume attaché de données reconstructibles : un index de recherche (0,27 Gio écrits, 4 documents), sans base de données ni donnée unique. Il éprouve la mise à jour **en ligne** avec une perte au pire limitée à l'index. |
| Ce qui est perdu si le volume casse | au pire, seulement l'index de recherche de Karakeep ; il se reconstruit par réindexation depuis la base de Karakeep (`NOT_PROVEN` : non lu) ; la recherche est coupée le temps de la réindexation. **Condition d'arrêt** : dès qu'une des conditions d'arrêt ci-dessous se produit (`degraded`, `faulted`, pause > 30 s, Pod non revenu en 10 minutes), plus aucune commande sur ce volume, rapport à po. |

**Créneau.** Le 02/01 après 03:30 UTC, après les sauvegardes de la nuit **et** après la maintenance Kopia de 05:40 UTC (horaire déduit) ; runners ARC à 0, CPU du nœud sous 60 %, mémoire demandée sous 85 % (3 relevés de suite) ; aucune synchro Argo ; feu vert du coordinateur avant le départ. Hors créneau, rien n'est créé ni modifié. Fin attendue : 15 à 20 minutes.

**Relevé avant** (lecture seule ; la clé Meilisearch reste dans le Pod, elle n'est jamais affichée ; `kc` = `just kubectl`) :

```bash
kc exec -n karakeep meilisearch-0 -- sh -c '
  curl -s -H "Authorization: Bearer $MEILI_MASTER_KEY" http://127.0.0.1:7700/stats
  echo
  curl -s -H "Authorization: Bearer $MEILI_MASTER_KEY" -H "Content-Type: application/json" \
    -d "{\"q\":\"\",\"limit\":20,\"attributesToRetrieve\":[\"id\"]}" http://127.0.0.1:7700/indexes/bookmarks/search
  echo
  du -sb /meili_data/data.ms
  find /meili_data/data.ms -type f | sort | xargs sha256sum | sha256sum'
kc get pod meilisearch-0 -n karakeep -o jsonpath='{.metadata.uid} {.status.containerStatuses[0].restartCount}{"\n"}'
```

Relevé du 01/01 à 22:49 UTC (lecture seule) : index `bookmarks`, **4 documents**, `databaseSize` 2 129 920 octets, `/meili_data/data.ms` = 2 236 550 octets, 0 redémarrage. La somme de contrôle du répertoire n'est valable que si l'index est au repos (`isIndexing: false`) ; si le relevé avant et après diffèrent parce que Karakeep a écrit entre-temps, comparer le nombre de documents et les identifiants de la requête témoin, pas la somme.

**Instantané Longhorn juste avant le patch.** Objet `Snapshot` nommé d'avance, créé puis supprimé par son nom (le CRD `snapshots.longhorn.io` existe, l'identité opérateur a le droit `create`, relevé du 01/01 à 22:55 UTC ; création sur un volume `attached` `NOT_PROVEN` ici) :

```bash
kc apply -f - <<'EOF'
apiVersion: longhorn.io/v1beta2
kind: Snapshot
metadata:
  name: avant-moteur-1-13-1-meili
  namespace: longhorn-system
  labels: {purpose: plt-1114-essai-moteur-longhorn}
spec:
  volume: pvc-ea952b64-42d9-42ac-b65d-585f2474e0f9
  createSnapshot: true
EOF
kc get snapshots.longhorn.io -n longhorn-system avant-moteur-1-13-1-meili -o jsonpath='{.status.readyToUse} {.status.size}{"\n"}'
```

Le patch ne part que si `readyToUse` vaut `true`, **attendu 5 minutes au plus** (relevé toutes les 15 s) : au-delà, arrêt, suppression bornée de l'instantané par son nom (mêmes contrôles), rapport, aucun patch. Suppression à la fin, seulement après `PASS` relu (contrôles : `spec.volume` = le volume visé et étiquette `purpose`) : `kc delete snapshots.longhorn.io -n longhorn-system avant-moteur-1-13-1-meili`. Si le test échoue, l'instantané reste jusqu'à la décision de po. Un instantané ne réinstalle pas l'ancien moteur : il sert à restaurer les données si l'index est abîmé.

**Mesure et surveillance de la pause d'écriture (en direct).** Un écrivain dans le Pod écrase toutes les secondes un seul fichier d'essai avec l'heure courante, forcée sur disque **pour ce fichier seulement** (`dd conv=fsync`, jamais `sync` sans argument, qui viderait tous les systèmes de fichiers du nœud). Fichier : `/meili_data/pouls-essai.log` (hors de `data.ms`).

```bash
kc exec -n karakeep meilisearch-0 -- sh -c 'command -v dd >/dev/null || exit 1
  nohup sh -c "while true; do date +%s.%N | dd of=/meili_data/pouls-essai.log conv=fsync status=none; sleep 1; done" >/dev/null 2>&1 &
  echo $! > /tmp/pouls.pid'
```

`NOT_PROVEN` : `dd conv=fsync` sous BusyBox 1.37 (`dd` présent à `/bin/dd`, relevé à 22:55 UTC) ; à vérifier au premier battement avant le patch. Le PID de l'écrivain est dans `/tmp/pouls.pid`.

*Contrôle avant le patch (obligatoire).* Le fichier doit avancer : deux lectures à 3 s d'intervalle donnent deux valeurs différentes, la dernière a moins de 3 s d'âge. Sinon : pas de patch.

*Surveillance pendant le patch.* Un second `kc exec` diffuse le fichier chaque seconde vers la Mac, où chaque valeur reçue est horodatée à l'arrivée et le journal local est conservé pour le rapport :

```bash
kc exec -n karakeep meilisearch-0 -- sh -c 'while true; do cat /meili_data/pouls-essai.log; sleep 1; done' \
  | while read -r v; do echo "$(date +%s.%N) $v"; done > "$SCRATCH/pouls-meili.log" &
```

Pendant toute la boucle de contrôle, une vérification toutes les 2 s lit la dernière ligne du journal local : si la valeur du Pod n'a pas changé depuis 30 s, ou si aucune ligne n'est arrivée depuis 30 s, **arrêt immédiat** (plus aucune commande sur ce volume, rapport). L'écart maximal final se calcule sur les valeurs du Pod (colonne 2) : `awk 'NR>1 && $2!=q{d=$2-q; if(d>m)m=d} {q=$2} END{print m}' "$SCRATCH/pouls-meili.log"`. `PASS` si inférieur à 30 s.

**Mise à jour** (méthode de « Identité et commandes d'exécution », avec `V=pvc-ea952b64-42d9-42ac-b65d-585f2474e0f9`) : instantané prêt, écrivain vérifié, surveillance lancée, puis patch de `spec.image`, boucle de contrôle de 10 minutes, relevé de l'heure de chaque étape.

**Arrêt immédiat, sans insister** : volume `degraded` ou `faulted`, réplica non planifiable, pause d'écriture supérieure à 30 s (mesurée en direct), `meilisearch-0` redémarré sans reprise en moins de 10 minutes, boucle non terminée en 10 minutes.

**Nettoyage du fichier d'essai, quoi qu'il arrive** (succès, arrêt ou redémarrage du Pod : le fichier persiste sur le volume, l'écrivain non) : par nom, après contrôle du chemin :

```bash
kc exec -n karakeep meilisearch-0 -- sh -c 'kill $(cat /tmp/pouls.pid 2>/dev/null) 2>/dev/null; rm -f /meili_data/pouls-essai.log /tmp/pouls.pid; ls /meili_data'
```

Le relevé final doit montrer `data.ms`, `dumps`, `lost+found` et aucun `pouls-essai.log`. Si le Pod ne répond pas, répéter dès qu'il est `Running`.

**Retour arrière : aucun retour du moteur 1.13.1 vers 1.12.1 n'est décrit ni prouvé, et il n'est pas improvisé.** La voie prévue est la réindexation de Karakeep depuis sa base SQLite. Procédure officielle (page « Meilisearch upgrade » de la documentation Karakeep, `docs/docs/06-administration/10-meilisearch-upgrade.md` du dépôt `karakeep-app/karakeep`, section « Rebuilding the index instead ») :
1. Arrêter Meilisearch, puis supprimer (ou renommer) le dossier `data.ms` du volume `/meili_data`.
2. Redémarrer Meilisearch.
3. Connecté en administrateur : `Admin Settings` → `Background Jobs` → `Reindex All Bookmarks`.
4. Embeddings : non concernés ici (`EMBEDDING_ENABLE_AUTO_INDEXING=false`, 0 embedding dans l'index, relevé à 22:55 UTC).

`NOT_PROVEN` : le comportement de Karakeep au démarrage quand l'index manque (non documenté), la durée (non documentée ; 4 documents, attendue en secondes), la commande en ligne (la documentation ne cite que l'interface), et le fait qu'Argo CD (`app-karakeep`, `selfHeal: true`) remet un StatefulSet mis à l'échelle à 0 : prévoir de renommer `data.ms` depuis le Pod arrêté par l'administrateur mandaté, ou de faire la réindexation par un Pod éphémère, sur accord de po. La restauration de l'instantané est l'autre voie si les données de l'index sont abîmées (volume détaché, restauration Longhorn, `NOT_PROVEN`).

**Relevé après et critères `PASS`** :
1. `status.currentImage` = `docker.io/longhornio/longhorn-engine:v1.13.1`, robustesse `healthy`, état `attached`, durée du patch à l'état final notée.
2. `meilisearch-0` : même UID de Pod, `restartCount` inchangé.
3. `/stats` : 4 documents dans `bookmarks` ; la requête témoin renvoie les mêmes identifiants ; somme de contrôle du répertoire identique si l'index est resté au repos.
4. Pause d'écriture : écart maximal du journal inférieur à 30 s.
5. Recherche Karakeep : une recherche depuis l'interface ou `web-0` renvoie un résultat (`NOT_PROVEN` tant qu'elle n'est pas faite).
6. Arrêt explicite du flux de surveillance en tâche de fond sur la Mac (`kill` du processus lancé, contrôle qu'il n'en reste aucun : `jobs`/`pgrep -f pouls-essai`), puis nettoyage du fichier d'essai (commande ci-dessus), suppression de l'instantané par son nom, relevé final de la mémoire demandée et des Pods `Pending`.

Rapport : `PASS` ou `FAIL` avec durées, empreintes avant et après, pause maximale, état du volume. Pas de phase 1 sans un nouvel accord nommé de po.

#### Résultat de la phase 0 bis (2027-01-02, 06:04 à 06:25 UTC) : `PASS`, un reste à surveiller

Volume : `pvc-ea952b64-42d9-42ac-b65d-585f2474e0f9` (PVC `meilisearch-data-meilisearch-0`, namespace `karakeep`), seul volume touché. Exécution avec l'identité opérateur (`just kubectl`), méthode de la section précédente, niveau de preuve `RUNTIME`.

**Contrôles d'entrée (05:46 à 06:03 UTC).** Document de `main` identique à la tête approuvée `7ec20d02…` (même somme SHA-256). Maintenance Kopia de 05:40 et sauvegardes Velero terminées (un premier départ a été reporté à 05:50 : Pod `kopia-maintain` actif). Porte ouverte sur 3 relevés (05:59, 06:01, 06:03 : 0 runner, CPU 25 à 32 %, mémoire demandée 82 %). Argo sans synchro, 0 Pod `Pending`. Volume `attached`, `healthy`, moteur 1.12.1. `meilisearch-0` `Running`, 0 redémarrage.

| Mesure | Avant | Après |
|---|---|---|
| Moteur (`spec.image` et `status.currentImage`) | v1.12.1 | v1.13.1 |
| État du volume | `attached`, `healthy` | `attached`, `healthy` |
| Documents de l'index `bookmarks` | 4 | 4 |
| Identifiants (requête témoin vide) | `jewrwpxbrzu32jxod4ynvc05`, `dtsst9oz79ihdkj5kbjqr7cf`, `cugqo3af35ydtcnobk1s92bu`, `ih9bh5x9qfem504ymmbdpkwu` | les mêmes |
| Taille de `data.ms` | 2 236 550 octets | 2 236 550 octets |
| Pod `meilisearch-0` | UID `a3178492-51e0-4a7d-814e-604d1ff58bc9`, 0 redémarrage | même UID, 0 redémarrage |
| Somme de contrôle du répertoire `data.ms` | `afe2df24d4a7c74cd31d7fee67bd27b0062dc32b53d631f38c8d3596fb170390` | `993770710a5574c18a4ceeca38f094acb67e790e6a70019fb16348bc46427f42` (**différente**) |

**Déroulé.** Instantané `avant-moteur-1-13-1-meili` créé à 06:04:20, `readyToUse` à 06:04:38 (18 s ; limite de 5 minutes). Écrivain vérifié avant le patch (valeurs croissantes). Patch de `spec.image` à 06:05:35. À 06:05:38 : moteur encore 1.12.1, `healthy`. À 06:05:49 : moteur 1.13.1, `attached`, `healthy`. **Durée du patch à l'état final : environ 14 s.** Aucun `degraded`, aucun `faulted`, aucun redémarrage de Pod.

**Pause d'écriture.** Sur 608 battements, l'écart maximal entre deux valeurs du Pod est de **2 s** (1,2 s à l'arrivée sur la Mac) ; aucun trou proche de 30 s. Limite : la résolution est à la seconde (le `date` de BusyBox n'a pas de nanosecondes) ; le critère « inférieur à 30 s » est tenu avec une grande marge.

**Somme de contrôle différente : cause `NOT_PROVEN`.** Taille, statistiques et requête témoin sont identiques. Hypothèse : les fichiers LMDB de Meilisearch sont réécrits à l'ouverture du réplica. Non vérifiée (aucune somme par fichier avant le patch). Conséquence pour les phases suivantes : ne pas exiger une somme identique d'un répertoire de base ou d'index ouvert ; comparer des données (documents, identifiants, requêtes), et relever les sommes par fichier avant le patch si la cause compte.

**Recherche depuis l'interface de Karakeep : `NOT_PROVEN`** (non faite). La requête témoin Meilisearch renvoie les 4 mêmes documents.

**Nettoyage.** Écrivain arrêté, `/meili_data/pouls-essai.log` et `/tmp/pouls.pid` supprimés (`ls /meili_data` : `data.ms`, `dumps`, `lost+found`), flux de surveillance sur la Mac arrêté (0 processus). Instantané : suppression demandée par son nom à 06:16:08 après contrôle du volume et de l'étiquette ; Longhorn l'a marqué `markRemoved`, mais il est encore listé à 06:25 (`readyToUse` faux, 52 Mo, parent `system-backup-03bf303156f5431e`, volume-head comme enfant). **En purge** ; finalizer non touché. Recontrôles en lecture seule prévus 30 minutes et 2 heures après.

**Ce que ce résultat prouve, et ce qu'il ne prouve pas.** Prouvé (1 réplica, 1 nœud, volume de 5 Gio avec 0,27 Gio écrits, 1 écrivain léger) : la mise à jour en ligne par `spec.image` réussit sans redémarrage du Pod, avec une pause d'écriture de 2 s au plus. `NOT_PROVEN` : le comportement sous charge d'écriture réelle ; les gros volumes (durée de la mise à jour, pause) ; les volumes de bases de données et leurs WAL (`fsync` et transactions en cours) ; le cas de plusieurs volumes en série ; le retour au moteur 1.12.1 ; l'attachement du cache tf-plugin sous 1.13.1 par un runner. Avant la phase 1 : accord nommé de po.

#### Résultat de la phase 1 (2027-01-02, 13:26 à 13:34 UTC) : `PASS`, 60 volumes sur 60

Accord nommé de po : carte du 02/01 à 12:27 UTC, « phase 1 complète » sans `trivy` (sorti du périmètre : 13,75 Gio écrits sur 5 Gio provisionnés). Périmètre exact : les 50 volumes détachés en moteur 1.12.1 (partie A, mise à jour hors ligne), puis 10 volumes attachés `healthy` (partie B, mise à jour en ligne), par lots de 5 au plus, noms explicites relus juste avant le départ. Exécution avec l'identité opérateur (`just kubectl`), méthode de la section « Identité et commandes d'exécution » : `patch` de `spec.image` vers `docker.io/longhornio/longhorn-engine:v1.13.1`, puis attente de l'état final. Niveau de preuve `RUNTIME`.

**Porte d'entrée.** Départ à 13:26 UTC après 3 relevés ouverts (13:21, 13:23, 13:25 : 0 runner, CPU 29 à 43 %, mémoire demandée 82 %). Avant chaque lot de 5 : relevé des runners, du CPU, de la mémoire demandée et des Pods `Pending` (runners 0, CPU 24 à 40 %, mémoire demandée 82 %, 0 `Pending`). Argo sans synchro, aucune sauvegarde ni maintenance Kopia active. Les PR voisines kube-ops#3569, #3571 et #3576 étaient ouvertes, rien d'appliqué ; aucun volume Longhorn en suppression.

| Partie | Volumes | Méthode | Durée |
|---|---|---|---|
| A | 50 détachés (56,8 Gio écrits, 503 Gio provisionnés) | hors ligne, 10 lots de 5 | 13:26:33 à 13:31:38 (5 min), 4 à 5 s par volume |
| B | 10 attachés : `ntfy-data`, `recos-data`, `data-mosquitto-0`, `headwind-mdm-data`, `open-connector-data`, `changedetection-data`, `rustical-data-bulk` (`rustical-pilot`), `vikunja-files`, `trek-data`, `postmill-valkey` | en ligne, 2 lots de 5 | 13:32:01 à 13:34:09 (2 min 08), 10 à 12 s par volume |

Durée totale 7 min 36 (estimation du document : 45 à 60 min). Aucun `degraded`, aucun `faulted`, aucun volume sauté, aucun dépassement de 10 minutes. État final de chaque volume : moteur 1.13.1, `healthy attached` (B) ou `unknown detached` (A).

**Contrôle des Pods de la partie B.** Pour chaque volume, UID du Pod et nombre de redémarrages relevés avant et après : identiques pour les 10 (`vikunja` reste à 3 redémarrages, valeur d'avant).

| Compteur | Avant (02/01 12:27 UTC) | Après (13:34 UTC) |
|---|---|---|
| Volumes en 1.12.1 attachés `healthy` | 63 | 53 |
| Volumes en 1.12.1 détachés | 50 | 0 |
| Volumes en 1.13.1 attachés `healthy` | 5 | 14 |
| Volumes en 1.13.1 détachés | 3 | 54 |
| `refCount` de l'image 1.12.1 | 342 (01/01 22:30 UTC) | 159 |
| `refCount` de l'image 1.13.1 | 12 (01/01 22:30 UTC) | 204 |

**Limites.** Aucune pause d'écriture n'a été mesurée en phase 1 (aucun écrivain d'essai) ; aucun Pod n'a redémarré. `NOT_PROVEN` : le comportement en ligne sous charge d'écriture réelle, pour les volumes de données, les gros volumes et les bases avec WAL (phases 2 à 4 non lancées). Il reste 53 volumes attachés en 1.12.1, dont `trivy`. Chaque phase suivante exige un accord nommé de po. L'instantané `avant-moteur-1-13-1-meili` était encore en purge à 13:34 UTC (7 h 30 après la demande de suppression) ; son finalizer n'a pas été touché.

#### Résultat des phases 2 et 3 (2027-01-02, 14:03 à 14:29 UTC) : `PASS`, 22 volumes sur 22

Accords nommés de po (cartes du 02/01) : phase 2 à 13:43 UTC (12 volumes d'applications), étendue à 13:46 UTC à 6 volumes de plus (Optio, atelier-video, SparkyFitness), soit 15 volumes attachés pour les 12 noms d'application du document ; phase 3 à 14:16 UTC (7 gros volumes). Mise à jour **en ligne**, identité opérateur (`just kubectl`), même `patch` de `spec.image` vers `docker.io/longhornio/longhorn-engine:v1.13.1` que la phase 1. Niveau de preuve `RUNTIME`. Noms relus sur l'état vivant juste avant chaque phase : seuls les volumes attachés `healthy` en 1.12.1 étaient admis. Porte avant chaque lot (phase 2) ou chaque volume (phase 3) : 0 runner, CPU 24 à 28 %, mémoire demandée 82 %, 0 Pod `Pending`, Argo sans opération, aucune sauvegarde ni maintenance Kopia. Le premier départ de la phase 3 (14:17) a attendu la porte jusqu'à 14:26 UTC (un runner ARC, puis jusqu'à 9 Pods `Pending` de courte durée) ; rien n'a été patché pendant ce temps. Un défaut du script de veille (comparaison de chaînes avec espaces) a retardé le départ de la phase 2 de quelques minutes après l'ouverture de la porte, sans effet sur le cluster.

| Phase | Volume | Heure (UTC) | Durée jusqu'à l'état final |
|---|---|---|---|
| 2, groupe A (3 lots de 3) | `karakeep/data-web-0` | 14:03:57 | 11 s |
| | `grist/grist-data` | 14:04:09 | 11 s |
| | `agentgateway/agentgateway-state` | 14:04:22 | 11 s |
| | `music-assistant/music-assistant-data` | 14:04:43 | 11 s |
| | `fleet/data-fleet-mysql-fast-0` (MySQL, base de données) | 14:04:56 | 11 s |
| | `home-assistant/home-assistant-home-assistant-0` | 14:05:08 | 10 s |
| | `sure/sure-storage` | 14:05:30 | 11 s |
| | `pinepods/pinepods-backups` | 14:05:42 | 10 s |
| | `paperless/paperless-data` | 14:05:54 | 11 s |
| 2, groupe B (2 lots de 3) | `optio/home-optio-repo-f6a5…-0` | 14:07:12 | 11 s |
| | `optio/workspace-optio-repo-f6a5…-0` | 14:07:25 | 11 s |
| | `atelier-video/atelier-video-donnees` | 14:07:37 | 10 s |
| | `atelier-video/atelier-video-modeles` | 14:07:57 | 11 s |
| | `wellness/sparkyfitness-server-backup` | 14:08:10 | 11 s |
| | `wellness/sparkyfitness-server-uploads` | 14:08:22 | 10 s |
| 3 (un volume par lot) | `pinepods/pinepods-downloads` | 14:27:00 | 11 s |
| | `rakazo/rakazo-data` | 14:27:22 | 11 s |
| | `media/aiostreams-data` | 14:27:43 | 10 s |
| | `immich/library-immich-server-0` (8,4 Gio écrits) | 14:28:05 | 10 s |
| | `media/polyfin-cache` (37 Gio écrits) | 14:28:27 | 11 s |
| | `media/polyfin-data` (39 Gio écrits) | 14:28:49 | 12 s |
| | `media/media-share` (38 Gio écrits, 2 Tio provisionnés) | 14:29:11 | 11 s |

La durée ne dépend pas de la taille : `media-share` (2 Tio provisionnés) prend 11 s comme un volume de moins de 1 Gio écrit. La mise à jour change l'image du moteur sans recopier de données. Aucun `degraded`, aucun `faulted`, aucun volume sauté, aucun dépassement de 10 minutes.

**Contrôle des Pods.** Pour chaque volume, nom et UID du Pod qui le monte, et nombre de redémarrages, relevés avant et après : identiques pour les 22 volumes, 0 redémarrage. Pour la phase 2, `optio-repo-f6a5…-0` (processus `sleep infinity`, aucun fichier écrit en 10 minutes sur `/home/agent` et `/workspace`) a été contrôlé au repos avant le groupe B. Restent antérieurs et hors sujet : `fleet-5cb85f…` (1 redémarrage du 31/12 à 00:35 UTC), deux Pods de jobs en `Init:Error` (`pg-shared-homelab-dump-29981000`, `factory-merge-29980800`) et d'anciens Pods `pinepods-assistant` en `Error`.

| Compteur | Avant la phase 2 (13:34 UTC) | Après la phase 2 (14:08) | Après la phase 3 (14:30) |
|---|---|---|---|
| Volumes en 1.12.1 attachés `healthy` | 53 | 38 | 31 |
| Volumes en 1.13.1 attachés `healthy` | 14 | 29 | 36 |
| Volumes en 1.13.1 détachés | 54 | 54 | 54 |
| `refCount` de l'image 1.12.1 | 159 | 114 | 93 |
| `refCount` de l'image 1.13.1 | 204 | 249 | 270 |

**Couverture de sauvegarde relevée avant les phases** (dernière sauvegarde Longhorn réussie) : `karakeep/data-web-0`, `grist-data`, `sure-storage`, `fleet` MySQL, `sparkyfitness-server-backup` et `-uploads`, `rakazo-data` : 02/01 entre 03:17 et 03:25 UTC ; `agentgateway`, `home-assistant`, `music-assistant`, `paperless-data`, `atelier-video-donnees`, `aiostreams-data`, `immich/library` : 30/12 entre 03:23 et 03:38 UTC ; `atelier-video-modeles`, `pinepods-backups`, `pinepods-downloads`, `polyfin-data`, `polyfin-cache`, `media-share` : 29/12 entre 10:18 et 10:39 UTC. Les deux volumes Optio ont une dernière sauvegarde du 08/12 (25 jours) : ce sont des clones Git de la Factory, reconstructibles (`NOT_PROVEN` : contenu non lu). Polyfin : aucune sauvegarde exigée, perte acceptée (D-2026-12-26-09). Aucun volume n'était sans aucune sauvegarde. Aucune sauvegarde à la demande n'a précédé ces phases (la mise à jour ne touche pas aux données ; kube-ops#3539 n'est pas fusionnée).

**Exclus et non faits.** `opencloud-data` (retrait en cours dans un autre fil), `trivy`, `prometheus`, `loki`, les bases de données et leurs WAL (phase 4, non accordée) : 31 volumes attachés restent en 1.12.1.

**Limites (`NOT_PROVEN`).**
- La pause d'écriture n'a pas été mesurée (aucun écrivain d'essai intrusif ; la seule mesure reste celle de la phase 0 bis : 2 s au maximum).
- L'état des applications n'a pas été sondé par requête : seul l'état des Pods (`Running`, prêts) a été relevé. L'usage réel (lecture et écriture dans chaque application) n'est pas prouvé.
- Le contenu des volumes n'a pas été relu avant et après, sauf pour l'index Karakeep (phase 0 bis).
- L'instantané `avant-moteur-1-13-1-meili` (volume Karakeep) restait en purge à 13:34 UTC (`markRemoved`, `readyToUse` faux), finalizer non touché : une purge manuelle demande une décision de po.
- Aucun retour arrière 1.13.1 vers 1.12.1 n'est prouvé ; la récupération passe par un instantané ou une sauvegarde Longhorn.

#### Résultat de la phase 4 (2027-01-02, 15:37 à 16:31 UTC) : `PASS`, 21 volumes de bases sur 21

Accord nommé de po : carte du 02/01 à 15:36 UTC (volumes des bases CNPG, données puis WAL, un volume à la fois, à chaud ; `pg-shared-homelab` et `authentik` en dernier ; exclus : `opencloud-data`, `trivy`, `prometheus`, `loki`). Identité opérateur (`just kubectl`), même `patch` de `spec.image` vers `docker.io/longhornio/longhorn-engine:v1.13.1`. Niveau de preuve `RUNTIME`.

**Voie des sauvegardes : `Backup` CNPG créé à la main, pas la levée des `ScheduledBackup` de kube-ops#3539.** La voie du document demandait 6 PR de levée de `suspend`, chacune avec CI, relecture et fusion, donc plus de 30 minutes par vague. Les 12 `ScheduledBackup` `*-avant-longhorn` (fusionnés par kube-ops#3539) sont restés `suspend: true` et n'ont pas été modifiés. Précédent : les sauvegardes manuelles `*-manuel-pre3444/3455/3458-20261230`. Chaque `Backup` reprend le modèle du `ScheduledBackup` (`method: plugin`, plugin `barman-cloud.cloudnative-pg.io`, magasin R2 du cluster) et porte le nom `<cluster>-avant-longhorn-20270102`.

| Vague | Clusters | `stoppedAt` (UTC) | Résultat |
|---|---|---|---|
| 1 | `vikunja-postgresql`, `sure-postgresql` | 15:37:29 et 15:37:34 | `completed` |
| 2 | `romm-postgresql`, `sparkyfitness-db` | 15:48:33 et 15:48:48 | `completed` |
| 3 | `paperless-postgresql`, `hindsight-db` | 15:49:29 et 15:49:30 | `completed` |
| 4 | `pinepods-db`, `matrix-mas-postgresql-fast` | 15:50:13 et 15:50:21 | `completed` |
| 5 | `matrix-synapse-postgresql-fast`, `immich-postgresql` | 15:51:02 et 15:51:24 | `completed` |
| 6 | `authentik-postgresql-restored`, `pg-shared-homelab` | 15:52:53 et 15:59:53 | `completed` |

Par cluster, avant le volume : `Backup` `completed`, `stoppedAt` de moins de 24 h, `backupId` et plage LSN présents, condition `ContinuousArchiving` vraie, cluster `Cluster in healthy state`, primaire relevé. Le « premier point de récupérabilité » reste vide dans le statut du cluster avec le plugin `barman-cloud` : `backupId` et LSN servent de preuve de catalogue. `bookorbit-postgresql` a utilisé sa sauvegarde R2 du 01/01 21:36 UTC (kube-ops#3537, moins de 24 h). `polyfin-db` n'a aucune sauvegarde (D-2026-12-26-09, perte acceptée). **Les 12 `Backup` manuels restent en place** (leur suppression est une décision de po) ; ils expirent avec la rétention de 14 jours du magasin R2. Les `ScheduledBackup` resserviront avant la montée Talos.

| Ordre | Volume | Heure (UTC) | Durée |
|---|---|---|---|
| 1 | `vikunja/vikunja-postgresql-1` | 16:02:39 | 12 s |
| 2 | `sure/sure-postgresql-1` | 16:06:59 | 11 s |
| 3-4 | `romm/romm-postgresql-1` et `-wal` | 16:08:18, 16:09:05 | 12 s, 11 s |
| 5 | `wellness/sparkyfitness-db-2` | 16:09:50 | 11 s |
| 6 | `paperless/paperless-postgresql-1` | 16:10:39 | 11 s |
| 7-8 | `hindsight-personal/hindsight-db-1` et `-wal` | 16:11:25, 16:12:12 | 10 s, 11 s |
| 9-10 | `matrix/matrix-mas-postgresql-fast-1` et `-wal` | 16:12:57, 16:13:44 | 11 s, 11 s |
| 11-12 | `matrix/matrix-synapse-postgresql-fast-1` et `-wal` | 16:14:30, 16:15:18 | 10 s, 12 s |
| 13-14 | `immich/immich-postgresql-1` et `-wal` | 16:16:05, 16:16:43 | 11 s, 6 s |
| 15 | `pinepods/pinepods-db-1` | 16:18:20 | 7 s |
| 16 | `media/bookorbit-postgresql-1` | 16:18:53 | 6 s |
| 17 | `media/polyfin-db-1` | 16:22:37 | 6 s |
| 18-19 | `databases/pg-shared-homelab-1` et `-wal` | 16:23:11, 16:23:44 | 6 s, 7 s |
| 20-21 | `auth/authentik-postgresql-restored-1` et `-wal` | 16:29:39, 16:31:24 | 7 s, 11 s |

Porte avant chaque volume : 0 runner, 0 maintenance Kopia, CPU sous 60 %, mémoire demandée sous 85 %, 0 Pod `Pending`, Argo sans opération. La porte s'est fermée plusieurs fois (un runner ARC, jusqu'à 10 Pods `Pending` de courte durée, mémoire à 86 %) : rien n'a été patché pendant ces attentes. Après chaque volume (attente de 20 s) : cluster `Cluster in healthy state`, primaire inchangé (aucun basculement, une instance par cluster), archivage WAL vrai ; nom, UID et redémarrages du Pod identiques avant et après. Aucun `degraded`, aucun `faulted`, aucun volume sauté, aucun dépassement de 10 minutes.

| Compteur | Avant la phase 4 (14:30 UTC) | Après (16:32 UTC) |
|---|---|---|
| Volumes en 1.12.1 attachés `healthy` | 31 | 10 |
| Volumes en 1.13.1 attachés `healthy` | 36 | 57 |
| Volumes en 1.13.1 détachés | 54 | 54 |
| `refCount` de l'image 1.12.1 | 93 | 30 |
| `refCount` de l'image 1.13.1 | 270 | 333 |

**Volumes encore en 1.12.1 (10).** Exclus par po : `opencloud/opencloud-data` (retrait en cours), `trivy-system/data-trivy-server-0`, `monitoring/prometheus-…-prometheus-0` et `monitoring/storage-loki-0`. Hors des phases accordées : `immich/redis-data-immich-redis-master-0`, `matrix/matrix-synapse-media-fast`, `media/bookorbit-data`, `media/qbittorrent-mam-config`, `paperless/paperless-media`, `postmill/postmill-uploads`. Chacun exige un accord nommé de po.

**Limites (`NOT_PROVEN`).** Pause d'écriture non mesurée. Applications non sondées par requête (seul l'état des Pods et des clusters a été relevé). Aucune restauration rejouée à partir des sauvegardes du jour : le catalogue est lu par `backupId` et LSN, la preuve de restauration reste celle des exercices `*-restore-drill`. Contenu des volumes non relu. Instantané Longhorn `avant-moteur-1-13-1-meili` : toujours `markRemoved` à 16:33 UTC (10 h 17 après la demande de suppression), `readyToUse` faux, finalizer `longhorn.io` intact ; le moteur indique `removed: true`, purge terminée à 100 %, la cause du maintien est `NOT_PROVEN` et une purge manuelle demande une décision de po (taille 52 Mo, sans effet sur le service).

#### Charge du nœud : ce que « 94 % de CPU » et « mémoire pleine » signifient pour les phases 1 à 4

Relevé en lecture seule, 2027-01-01 18:12 UTC :
- **Mémoire réservée : 46 124 Mi sur 47 540 Mi allouables (97 %) ; CPU réservé : 11 105 m sur 11 950 m (92 %).** Les limites dépassent largement (342 % en mémoire) : le nœud est surréservé, non saturé en usage (mémoire utilisée 76 % à 18:04).
- `kc top node` : CPU utilisé 94 % (11 243 m) à 18:04. Plus gros consommateurs à 18:13 : Cilium 1,6 CPU, runners CI (0,4 à 0,6 CPU chacun), `kyverno-reports-controller` 0,5, `kube-apiserver` 0,4, gestionnaire d'instances Longhorn 0,4 CPU et 3 Gio.
- Événements `FailedScheduling` « Insufficient memory » (lus à 18:13) : environ 51 pour les runners CI (`arc-runners*`), 4 pour Velero, quelques-uns pour `sure`, `wellness`, `rakazo`, `pinepods`, `miniflux`, `media`, `immich`, `vikunja`. Un seul Pod `Pending` à 18:12:31, un runner. Les horodatages des événements ne sont pas lisibles dans cette sortie : durée du phénomène `NOT_PROVEN`.
- **Velero n'a pas été touché** : les 4 Pods de maintenance Kopia `Pending` ont fini `Completed` (environ 40 tâches de maintenance par cycle, un cycle toutes les 6 h environ, dernier cycle vers 17:40 UTC d'après leurs noms) ; les sauvegardes du jour relevées sont `Completed` sans erreur. La sauvegarde `fantomes` en échec partiel (03:25 UTC) vient du crochet `copie-sqlite.py`, sans lien avec la mémoire. Inférence, à confirmer : les 40 tâches de maintenance demandent de la mémoire en même temps et créent les pointes de `Pending`.
- **Pour les phases 1 à 4** : une mise à jour de moteur en ligne relance un processus réplica sur le nœud. Elle demande un peu de mémoire et de CPU au gestionnaire d'instances (3 Gio aujourd'hui) et peut échouer à se planifier ou se ralentir si le nœud est à 97 % de mémoire réservée. Règle ajoutée à chaque phase : créneau sans CI (aucun runner `Running`, CPU du nœud sous 60 %, mémoire demandée sous 85 %), mesuré avant chaque lot, et **hors des heures de maintenance Kopia** (vers 05:40, 11:40, 17:40, 23:40 UTC : horaires déduits des noms de tâches, à confirmer). Un lot n'est pas lancé si le créneau n'est pas tenu. La phase 3 (gros volumes) et la phase 4 (bases) demandent la marge la plus large.

## Durées et coupures estimées (relevé du 2027-01-01 17:58 UTC)

Données : 116 volumes en moteur 1.12.1. **49 détachés** (56,6 Gio réellement écrits, 498 Gio provisionnés). **67 attachés** (264 Gio écrits, 3 163 Gio provisionnés) : 41 de moins de 1 Gio écrit, 20 entre 1 et 10 Gio, 6 de plus de 10 Gio (`prometheus` 39,6 Gio, `polyfin-data` 38,4, `media-share` 37,2, `polyfin-cache` 34,8, `opencloud-data` 24,1, `trivy` 13,7). Tous en 1 réplica, un seul nœud.

**Hypothèses (toutes `NOT_PROVEN`, la phase 0 les mesure)** : (a) la mise à jour en ligne change le processus moteur et relance le processus réplica sur les mêmes données, sans copie : quelques secondes à une minute par volume, avec une pause d'écriture de quelques secondes ; (b) pire cas si Longhorn copie les données : 264 Gio à environ 100 à 150 Mo/s (débit des disques non mesuré) = 30 à 45 minutes pour tous les volumes attachés, 5 à 7 minutes pour le plus gros ; (c) une pause d'écriture de plus de 30 s peut redémarrer un pod ; dans ce cas, passer à la mise à jour hors ligne (mise à l'échelle à 0, patch, remise à l'échelle) : coupure de 3 à 5 minutes par application.

| Phase | Volumes | Durée estimée (contrôles compris) | Coupure attendue | Applications touchées (pause d'écriture de quelques secondes) |
|---|---|---|---|---|
| 0 | 2 jetables + 1 reconstructible | 30 à 45 min | aucune | aucune (volumes d'essai, cache CI) |
| 1 | 49 détachés (5 en série) + 12 petits attachés | 45 à 60 min | aucune | `ntfy`, `mqtt`, `recos`, `changedetection`, `headwind-mdm`, `open-connector`, `trivy`, `rustical-pilot`, `postmill-valkey`, `silverbullet` (retiré de Git, PLT-1110), `trek`, `vikunja-files` |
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
