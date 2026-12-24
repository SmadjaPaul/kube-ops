# Atelier vidéo : sauvegarde et restauration (PLT-1088)

Personne n'a `kubectl` : chaque geste est une PR. Statut au 24/12/2026 : la copie, l'installation et le contrôle sont prouvés sans cluster ; **aucune restauration n'a été jouée sur le cluster**.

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
- Le hook refuse de remplacer une copie qui a des productions par une base vide ou absente : il échoue, la copie reste.
- Les fichiers sont lus après la copie : un export refait entre-temps sort « à refaire » (l'atelier le recalcule).
- Ne sont pas sauvegardés : les Secrets (Doppler les recrée) et le modèle de transcription (retéléchargé).

`init/sauvegarde.py` (dans `k8s/applications/catalog/atelier-video/`) a trois gestes : `copier` (hook), `installer` (met la copie à la place de la base, renomme l'ancienne, ne supprime rien), `verifier` (intégrité, productions, versions, empreintes des originaux, transcriptions, exports et voix, âge de la copie).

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

Une même copie ne s’installe qu’une fois, mais le hook de 05:40 en écrit une nouvelle : retirer l’init container avant, sinon un redémarrage reviendrait à cette copie. Si la base abîmée passe encore le contrôle d'intégrité, le hook suivant remplace la copie : passer alors par le cas 2.

## Cas 2 : volume perdu ou abîmé

### Étape A : restaurer à côté et contrôler (c'est aussi l'essai réel)

L'essai attend l'accord de Paul. Ne rien lancer sans lui.

1. Avant : `velero-daily-atelier-video` a une sauvegarde `Completed` faite **après** la fusion du hook, de moins de 26 heures, sans init container `restauration` sur le pod ; l'atelier a au moins une production avec montage et export. Le namespace `restore-atelier-video` et sa politique `default-deny` existent (Argo les crée avec cette procédure ; le relire avant).
2. PR d'une ligne : ajouter `- drills/atelier-video-restauration.yaml` aux `resources` de `k8s/infrastructure/controllers/velero/kustomization.yaml`. Argo crée le `Restore` ; il écrit dans `restore-atelier-video`, jamais dans `atelier-video`.
3. Lire le verdict : journaux Grafana Cloud `{namespace="restore-atelier-video", container="verification"}`.
4. Réussite : `"resultat": "PASS"`, `productions` et `versions` égaux à ce que rend l'atelier en production, `manquants` et `modifies` vides, `copie_perimee` à `false`. L'âge maximal est **26 heures** (une sauvegarde par jour, plus la marge du contrôle), dans la commande du fichier d'essai. Pour contrôler exprès une sauvegarde plus ancienne, changer ce nombre dans la même PR. Noter la durée entre la fusion et le verdict.
5. Retour arrière : retirer la ligne. Le namespace `restore-atelier-video` est permanent (`k8s/infrastructure/controllers/atelier-video-restore-island`, aucun trafic). Le pod et son volume (classe `longhorn-drill`) y restent : leur suppression est un geste d'écriture à part.

Pour rejouer, changer le nom du `Restore` (`-essai-2`) : Velero ne rejoue pas un `Restore` terminé.

### Étape B : remettre le volume restauré en production (NON PROUVÉ)

Aucun essai n'a montré ce geste. Le qualifier à la suite de l'étape A, avant d'en avoir besoin.

1. Relever le nom du volume restauré : métrique `longhorn_volume_robustness{pvc_namespace="restore-atelier-video"}`, labels `pvc` et `volume`.
2. PR : déclarer ce `PersistentVolume` avec `claimRef` vers `atelier-video/atelier-video-donnees-r1` et `persistentVolumeReclaimPolicy: Retain` ; ajouter le PVC `atelier-video-donnees-r1` (`volumeName`, classe `longhorn-drill`, mêmes labels de sauvegarde que `storage.yaml`) ; pointer `claimName` du Deployment dessus.
3. L'ancien PVC reste en place : rien n'est supprimé, et un revert rebranche l'ancien volume.
4. Vérifier que le projet Argo de l'atelier admet un `PersistentVolume` ; sinon l'ajouter dans la même PR.

## Secours : Longhorn

La restauration d'une sauvegarde Longhorn demande son URL, lisible seulement dans Longhorn. Elle n'est ni écrite ni essayée par Git : ne pas compter dessus.

## Preuve sans cluster

```bash
python3 tests/harness/atelier-video-sauvegarde-test.py                                  # CI, données synthétiques
ATELIER_CODE=<clone de content-factory> python3 tests/harness/atelier-video-sauvegarde-test.py
```

Le second joue le vrai code de l'atelier : écritures en cours, hook, copie fichier par fichier, arrêt brutal (`SIGKILL`), installation et relecture ailleurs. Il montre aussi que, sans le hook, la base copiée est illisible.
