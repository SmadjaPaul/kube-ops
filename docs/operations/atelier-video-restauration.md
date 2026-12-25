# Atelier vidéo : sauvegarde et restauration (PLT-1088)

Personne n'a `kubectl` : chaque geste est une PR. Statut au 24/12/2026 : la copie, l'installation et le contrôle ont été joués sur un Mac avec le vrai code de l'atelier ([sortie datée](#preuve-sans-cluster)). **Aucune sauvegarde ni restauration n'a été jouée sur le cluster** : hook Velero, Kopia, `Restore` et pod vérificateur ne sont pas prouvés.

## Ce qui sauvegarde le volume `atelier-video-donnees`

| Mécanisme | Quand (UTC) | Où | Garde | Base SQLite |
|---|---|---|---|---|
| Velero/Kopia, fichier par fichier (référence) | 05:40 | R2 `homelab-backup-velero` | 14 jours | copie cohérente `sauvegarde/atelier.sqlite3`, écrite par le hook du pod |
| Longhorn, instantané du volume (filet) | 03:17 | R2 `homelab-backup-longhorn` | 7 sauvegardes | tous les fichiers au même instant ; restauration jamais essayée |

- Relevé du 24/12 à 09:47 UTC : **aucune sauvegarde du volume n'existe encore**. Velero compte 0 tentative ; le volume date de 08:01, après les deux créneaux du jour. L'état des sauvegardes Longhorn n'est pas exporté vers Grafana Cloud.
- Ensuite, on perd au plus les écritures faites depuis la sauvegarde de la veille.
- Dans la sauvegarde Velero, la base vivante `racine/atelier.sqlite3` peut être illisible : **ne jamais la reprendre**, installer la copie.
- Si le hook échoue (`on-error: Continue`), les fichiers partent quand même, avec la copie de la veille. La sauvegarde sort `PartiallyFailed` et l'alerte `VeleroBackupPartialFailure` se lève. Velero 1.18.5 : avec `Fail`, le pod et son volume seraient sautés en entier (`pkg/backup/backup.go`, `backupItemBlock`).
- `scheduleName` ne choisit que les sauvegardes `Completed`. Pour reprendre les fichiers d'un jour `PartiallyFailed`, nommer la sauvegarde (`backupName` à la place de `scheduleName`).
- Le hook refuse de remplacer une copie qui a des productions, ou qui est illisible, par une base vide ou absente : il échoue, la copie reste. Il ne voit pas une perte partielle (des productions en moins) : supprimer des productions est un geste normal. Il abandonne après 240 s une base verrouillée.
- Toutes les productions supprimées exprès : le hook échoue chaque jour (alerte), et la copie garde les productions supprimées, qu'une restauration ferait revenir. Cela cesse dès qu'une production est créée. Retirer la copie avant serait une suppression : à décider avec Paul.
- Les fichiers sont lus après la copie : un export refait entre-temps sort « à refaire » (l'atelier le recalcule).
- Ne sont pas sauvegardés : les Secrets (Doppler les recrée) et le modèle de transcription (retéléchargé).

`init/sauvegarde.py` (dans `k8s/applications/catalog/atelier-video/`) a trois gestes : `copier` (hook), `installer` (met la copie à la place de la base, renomme l'ancienne, ne supprime rien), `verifier` (intégrité, productions, versions, empreintes des originaux, transcriptions, exports et voix, âge de la copie, nom de l'essai). `copier` retire `essai-verifie`, puis `installee` et `installee-base` seulement après une copie réussie. `installee` note la copie installée et sa date d'inode ; `installee-base` est un lien dur vers la base posée. L'un des deux suffit pour ne pas réinstaller : une lecture, un `chmod` ou un `chown` ne font rien. Kopia restaure sans liens durs et avec une date neuve : repris d'une sauvegarde, ces marqueurs ne font pas sauter l'installation. Une restauration Longhorn, par blocs, les garde.

## Cas 1 : base abîmée, volume intact

La copie du dernier hook est sur le volume. PR : ajouter à `deployment.yaml`, entre `modele` et `acces`, l'init container suivant (seul ajout que le test du dépôt admet), puis le retirer par une seconde PR.

```yaml
        - name: restauration
          image: *image
          command: [python3, -I, /init/sauvegarde.py, installer, /donnees]
          resources:
            requests: {cpu: 50m, memory: 64Mi}
            limits: {cpu: "1", memory: 512Mi}
          securityContext: *durci
          volumeMounts:
            - {name: init, mountPath: /init, readOnly: true}
            - {name: donnees, mountPath: /donnees}
```

Une même copie ne s’installe qu’une fois par volume, mais un hook réussi à 05:40 en écrit une nouvelle et retire le marqueur : retirer l’init container avant, sinon un redémarrage reviendrait à cette copie. Si la base abîmée passe encore le contrôle d'intégrité, le hook suivant remplace la copie : passer alors par le cas 2.

## Cas 2 : volume perdu ou abîmé

### Étape A : restaurer à côté et contrôler (c'est aussi l'essai réel)

L'essai attend l'accord de Paul. Ne rien lancer sans lui.

1. Avant : `velero-daily-atelier-video` a une sauvegarde `Completed` faite **après** la fusion du hook, de moins de 26 heures, sans init container `restauration` sur le pod ; l'atelier a au moins une production avec montage et export. Le namespace `restore-atelier-video` et sa politique `default-deny` existent (Argo les crée avec cette procédure ; le relire avant).
2. **Îlot vide, obligatoire.** Dans Grafana Cloud (Explore, métriques), les deux requêtes doivent rendre `0` :

   ```promql
   count(kube_pod_status_phase{namespace="restore-atelier-video"}) or vector(0)
   count(kube_persistentvolumeclaim_status_phase{namespace="restore-atelier-video"}) or vector(0)
   count(longhorn_volume_robustness{pvc_namespace="restore-atelier-video"}) or vector(0)
   ```

   Témoin : les mêmes avec `namespace="atelier-video"` rendent plus que `0` (sinon la mesure ne dit rien). Si l'îlot n'est pas vide, ne pas lancer : `existingResourcePolicy: none` ignorerait le pod et le volume déjà là, et l'ancien verdict resterait. Vider l'îlot est un geste d'écriture hors Git, avec l'accord de Paul.
3. PR d'une ligne : ajouter `- drills/atelier-video-restauration.yaml` aux `resources` de `k8s/infrastructure/controllers/velero/kustomization.yaml`. Argo crée le `Restore` ; il écrit dans `restore-atelier-video`, jamais dans `atelier-video`.
4. Verdict (Grafana Cloud), qui nomme l'essai (le conteneur porte le nom du `Restore`) :

   ```promql
   kube_pod_status_phase{namespace="restore-atelier-video", phase=~"Succeeded|Failed"} == 1
     and on (namespace, pod) kube_pod_container_status_restarts_total{namespace="restore-atelier-video", container="atelier-video-essai-1"}
   ```

   `phase="Succeeded"` = PASS, `phase="Failed"` = FAIL. Aucune série après 30 minutes : pas de verdict pour cet essai (pod bloqué, refusé, ou pod d'un autre essai), l'essai n'est pas réussi.
5. Détail, dans le Grafana du homelab (Loki local) : `{namespace="restore-atelier-video", container="atelier-video-essai-1"}`. Ces lignes ne partent **pas** vers Grafana Cloud (namespace hors liste, niveau sous `warn`). La ligne porte `essai` (nom du `Restore`) et `sauvegarde` (sauvegarde source) : vérifier que la sauvegarde est la dernière `Completed`.
6. Réussite : `"resultat": "PASS"`, `productions` et `versions` égaux à ce que rend l'atelier en production, `manquants` et `modifies` vides, `copie_perimee` à `false`. L'âge maximal est **26 heures** (une sauvegarde par jour, plus la marge du contrôle), dans la commande du fichier d'essai. Pour contrôler exprès une sauvegarde plus ancienne, changer ce nombre dans la même PR. Noter la durée entre la fusion et le verdict.
7. Retour arrière : retirer la ligne. Le namespace `restore-atelier-video` est permanent (`k8s/infrastructure/controllers/atelier-video-restore-island`, homelab seulement, aucun trafic, Pod Security `restricted`). Retirer la ligne ne supprime rien de ce qui a été restauré : voir le nettoyage.

#### Nettoyage de l'essai (suppression de données : accord de Paul)

L'îlot garde une copie du contenu de l'atelier : pod, PVC `atelier-video-donnees` et son volume, PVC `atelier-video-modeles` (`Pending`, attendu : aucun pod ne le monte, classe `WaitForFirstConsumer`), ConfigMaps. Le volume sort en `Retain` bien que sa classe d'essai soit en `Delete` : Velero 1.18.5 recopie la politique du volume d'origine ([`patchDynamicPVWithVolumeInfo`](https://github.com/vmware-tanzu/velero/blob/v1.18.5/pkg/controller/restore_finalizer_controller.go#L318), source lue). La fonction ne regarde aucun réglage du `Restore`. Supprimer le pod et le PVC seuls laisserait un PV et un volume Longhorn.

Ne **pas** faire ce nettoyage après l'étape B : la production utiliserait ce volume. Les noms des PVC sont les mêmes qu’en production : le script fixe le namespace de l’îlot et n’accepte pas d’autre cible.

Un seul script fait le nettoyage : [`scripts/atelier-video-nettoyage-essai.sh`](../../scripts/atelier-video-nettoyage-essai.sh). Depuis le clone principal de kube-ops, à côté de `homelab-infra` (sinon définir `HOMELAB_INFRA`) :

```bash
# Apercu : lit, controle, affiche ce qui serait supprime. N'ecrit rien.
bash scripts/atelier-video-nettoyage-essai.sh atelier-video-essai-1
# Apres accord de Paul et lecture de l'apercu :
bash scripts/atelier-video-nettoyage-essai.sh atelier-video-essai-1 --supprimer
```

Il passe par `just kubectl`. Il s'arrête avant toute écriture si le contexte ou les nœuds ne sont pas ceux du homelab, si une lecture échoue ou rend vide, s'il y a plus d'un PV dans l'îlot, si le volume est partagé avec un autre PV, si Longhorn n’attribue pas le volume à `restore-atelier-video`, ou si le PVC vient d'un autre essai. Il passe le PV en `Delete`, relit les PV et l’attribution du volume (arrêt si quelque chose a changé), puis supprime les PVC, le pod et les ConfigMaps de l'essai, et rien hors de `restore-atelier-video`. Avant chaque suppression, il relit l'objet : même UID et même étiquette `velero.io/restore-name`, sinon il s'arrête ; un objet déjà absent est accepté. **Ne pas lancer de restauration pendant un nettoyage.** S'il s'arrête après le passage en `Delete` et avant d'avoir demandé la suppression du PVC des données, il remet le PV en `Retain` et le relit ; s'il affiche `ATTENTION`, remettre `Retain` à la main avant toute autre action. Il s'arrête à la première erreur et peut être relancé. Il finit par `PREUVE : ...` quand une relecture ne trouve ni PV, ni volume Longhorn, ni PVC, ni pod, ni ConfigMap de l'essai. Sans cette ligne, le nettoyage n'est pas fait.

Cas à traiter à la main : si le PVC des données est déjà parti et qu'un PV reste dans l'îlot, le script s'arrête sans rien écrire, car il ne peut plus savoir de quel essai vient ce PV. Si un nettoyage vient d'être coupé, attendre que Longhorn retire le PV, puis relancer.

Preuve indépendante par Grafana Cloud, toutes à `0` :

```promql
count(longhorn_volume_robustness{pvc_namespace="restore-atelier-video"}) or vector(0)
count(kube_pod_status_phase{namespace="restore-atelier-video"}) or vector(0)
count(kube_persistentvolumeclaim_status_phase{namespace="restore-atelier-video"}) or vector(0)
```

Témoin : `count(longhorn_volume_robustness{pvc_namespace="atelier-video"})` reste au-dessus de `0`.

Le pod restauré n'a plus d'`ownerReferences` : Velero 1.18.5 les retire avant de créer l'objet ([`resetMetadata`](https://github.com/vmware-tanzu/velero/blob/v1.18.5/pkg/restore/restore.go#L2416-L2439)). Le ReplicaSet absent ne le fait donc pas supprimer (source lue, pas encore vu sur le cluster).

Pour rejouer : vider l'îlot (point 2), puis changer le nom du `Restore` (`-essai-2`), le nom du conteneur **et** celui que la commande passe à `verifier`. Velero ne rejoue pas un `Restore` terminé, et le vérificateur refuse un volume déjà contrôlé par un autre essai.

### Étape B : remettre le volume restauré en production (NON PROUVÉ)

Aucun essai n'a montré ce geste. Le qualifier à la suite de l'étape A, avant d'en avoir besoin.

1. Relever le nom du volume restauré : métrique `longhorn_volume_robustness{pvc_namespace="restore-atelier-video"}`, labels `pvc` et `volume`.
2. PR : déclarer ce `PersistentVolume` avec `claimRef` vers `atelier-video/atelier-video-donnees-r1` et `persistentVolumeReclaimPolicy: Retain` ; ajouter le PVC `atelier-video-donnees-r1` (`volumeName`, classe `longhorn-drill`, mêmes labels de sauvegarde que `storage.yaml`) ; pointer `claimName` du Deployment dessus.
3. L'ancien PVC reste en place : rien n'est supprimé, et un revert rebranche l'ancien volume. Après cette étape, ne plus faire le nettoyage de l'étape A.
4. Vérifier que le projet Argo de l'atelier admet un `PersistentVolume` ; sinon l'ajouter dans la même PR.

## Secours : Longhorn

La restauration d'une sauvegarde Longhorn demande son URL, lisible seulement dans Longhorn. Elle n'est ni écrite ni essayée par Git : ne pas compter dessus.

## Preuve sans cluster

```bash
python3 tests/harness/atelier-video-sauvegarde-test.py                                  # CI, données synthétiques
ATELIER_CODE=<clone de content-factory> python3 tests/harness/atelier-video-sauvegarde-test.py
```

Le second joue le vrai code de l'atelier : écritures en cours, hook, copie fichier par fichier, arrêt brutal (`SIGKILL`), installation et relecture ailleurs. Il montre aussi que, sans le hook, la base copiée est illisible.

Sortie du second, le 24/12/2026 à 21:45 UTC (Mac, Python 3.12.16, content-factory `cbf0b1231`, image déclarée sur `main` à cette date) :

```text
Ran 21 tests in 11.251s
OK
sans hook : 31 versions validées avant la copie, relues : illisible (ContentFactoryError: base de données illisible)
```

La CI ne joue pas les deux tests du vrai code (dépôt privé) : les rejouer à la main après un changement d'image ou de `sauvegarde.py`. La coupure de courant et le disque plein sont simulés.
