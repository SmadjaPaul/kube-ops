# Matrix — export portable et retrait à blanc (PLT-730)

Lot STATIC de PLT-269 (« 2 membres et 1 agent actifs pendant 30 jours ») : le
parent garde la décision, ce lot écrit la procédure qui la rend exécutable et
sans surprise. Preuve : `STATIC` (Git), aucune preuve runtime n'est revendiquée.

## Ce que ce lot ne fait pas

- Ce lot n'exécute aucun export, aucun retrait, aucune suppression, aucun
  changement de sauvegarde, aucun changement de politique réseau.
- Aucun message, aucun identifiant de compte, aucune donnée personnelle n'est
  lu : le contrôle de complétude ne compare que des compteurs et des sommes.
- Aucune conclusion sur l'usage de Matrix : la preuve d'entrée reste le
  rapport `scripts/matrix-usage-report.sh` (PLT-717), la décision de garder ou
  de retirer reste celle du propriétaire.
- Aucune automatisation destructive n'est ajoutée : la procédure est un
  runbook, le plan est un manifeste, la répétition à blanc est un test.

## Trois notions à ne pas confondre

| Notion | Contenu | Prouve | Ne prouve pas |
| --- | --- | --- | --- |
| Sauvegarde restaurable | Schedule Velero `velero-daily-matrix` (namespace `velero`, `includedNamespaces: [matrix]`, `defaultVolumesToFsBackup: true`, `storageLocation: r2`), CNPG/Barman vers R2 (`matrix-synapse-r2-store`, `matrix-mas-clean-r2-store`, WAL continu + `ScheduledBackup` hebdomadaire), recurring job Longhorn offsite pour le média | Qu'un point de restauration existe sur CETTE plateforme | Que la restauration est possible, ni au-delà de la fenêtre de rétention |
| Export portable | Copies neuves hors cluster : dumps logiques `synapse` et `mas`, archive du media store, inventaire d'identité, référence du matériel de clés, preuve de drill | Que les données survivent à la suppression de la plateforme | Que la restauration est opérationnelle, ni que l'export est complet |
| Contrôle de complétude | Comparaison, par artefact, des compteurs de la source (salons, comptes, objets média) avec ceux de l'export, plus somme de contrôle et taille de chaque artefact | Que l'export couvre tout ce qui est déclaré | Que le contenu est correct, ni que la décision de retirer est prise |

Pourquoi les trois : les mécanismes de sauvegarde sont bornés dans le temps —
`retentionPolicy: 14d` sur les deux ObjectStore CNPG, `ttl: 336h` sur le
Schedule Velero, une recurring job Longhorn offsite pour le média. Au-delà de
quatorze jours il n'y a plus de point de restauration : une sauvegarde
restaurable n'est pas une conservation. L'export portable est la seule chose
qui sort de cette fenêtre ; le contrôle de complétude prouve que l'export et
la sauvegarde couvrent tout le périmètre déclaré.

## Périmètre réellement déclaré

Le plan fait foi : `docs/operations/matrix-retirement-manifest.json` (16 étapes,
29 ressources). Chaque étape y porte sa source Git, sa classe de réversibilité
(`A`/`B`/`C`), son effet au retrait Git et ses dépendances.

| Ordre | Étapes | Action | Classe | Effet au retrait Git |
| --- | --- | --- | --- | --- |
| 1-11 | ingress (4 HTTPRoute), chart ESS, 3 CiliumNetworkPolicy, egress clusterwide, objets Authentik, ExternalSecret, credentials R2, ObjectStore, ScheduledBackup, Backup initiaux | git | A | prune par Argo |
| 12 | dossier applicatif (`app-matrix`) | git | A | Application retirée, sans cascade |
| 13-15 | 2 Cluster CNPG, PVC média, Namespace `matrix` | opérateur | C (B pour le PVC) | conservé (`Prune=false`, `Delete=false`) |
| 16 | Schedule `velero-daily-matrix` | git | A | prune par Argo |

Hors périmètre, explicitement : les clusters CNPG partagés, le Secret
`matrix/matrix-generated` (matériel de clés : exporté par référence, jamais
supprimé par ce plan — voir `docs/operations/matrix-key-recovery.md`), les
buckets R2 et leurs préfixes, les enregistrements DNS, le tunnel Cloudflare et
les clés Doppler (homelab-infra).

## Portes à lever avant toute étape

| Porte | Preuve exigée | État au 2026-12-03 |
| --- | --- | --- |
| `usage-decision` | Rapport 30 jours + décision écrite du propriétaire | `NOT_PROVEN` — PLT-269 ouvert |
| `restorable-backup` | Drill de restauration daté sur les deux bases CNPG et sur le média | `NOT_PROVEN` — aucun drill joué sur le chemin R2 courant (`docs/operations/isolated-restore-drills.md`, 2026-12-01) ; le drill MAS PLT-202 (2026-11) portait sur la copie offsite antérieure |
| `portable-export-complete` | Les six artefacts d'export, complets et vérifiés | `NOT_PROVEN` — aucun export produit |

Tant qu'une porte est fermée, le plan reste un plan : il ne vaut pas
autorisation.

## Ordre, dépendances et points de contrôle

1. **Portes** : les trois portes ci-dessus, plus l'inventaire de l'opérateur
   (`bash scripts/argo-orphan-inventory.sh --output FICHIER`, lecture seule).
2. **Export portable** : dumps logiques `synapse` et `mas`, archive du media
   store, inventaire d'identité (compteurs), référence du matériel de clés
   (`matrix-generated`, exporté par l'opérateur dans un coffre, jamais dans Git
   ni dans la sortie de l'agent), preuve de drill. L'export contient des
   données personnelles : chiffré hors cluster, jamais commité.
3. **Contrôle de complétude** : pour chaque artefact, compteurs de la source
   contre compteurs de l'export, somme de contrôle, taille ; l'échec d'un seul
   artefact bloque le plan.
4. **Étapes 1 à 11 (Git, une PR dans `k8s/applications/platform/matrix` et les
   racines infrastructure)** : l'Application `app-matrix` existe encore, donc
   Argo prune les ressources non protégées ; les ressources `Prune=false`
   restent. Contrôle : `Prune=false` et `Delete=false` relus dans les
   manifests avant merge.
5. **Étape 12 (Git)** : suppression du dossier
   `k8s/applications/platform/matrix`, de sa ligne dans
   `k8s/applications/platform/kustomization.yaml` et dans
   `scripts/affected-tests.conf` ; l'Application est retirée sans cascade
   (`preserveResourcesOnDeletion`), l'état protégé reste hors Argo. Ce retrait
   précède les suppressions explicites, sinon Argo recrée les objets.
6. **Étapes 13 à 15 (opérateur, identité d'écriture)** : suppression explicite
   des deux Cluster CNPG, du PVC média, puis du Namespace. Elles exigent la
   porte `restorable-backup` et l'export complet. Le PV du média est `Retain`
   (classe B) : les données restent relisibles après suppression du PVC.
7. **Étape 16 (Git, racine infrastructure)** : retrait du Schedule
   `velero-daily-matrix` — dernière étape, elle éteint la sauvegarde
   automatique de Matrix.

## Les trois refus

1. **Refus hors périmètre** : toute ressource candidate au retrait qui n'est
   pas dans le manifeste est refusée, sans plan. C'est la protection contre
   une suppression en cascade vers un cluster partagé ou une autre application.
2. **Refus export incomplet** : un artefact d'export absent ou incomplet
   refuse le plan. Aucun retrait ne commence sur un export partiel.
3. **Refus de décision** : sans la porte `usage-decision`, le plan reste
   `DRY_RUN` et n'autorise rien. La décision de retirer appartient au
   propriétaire.

Ces trois refus sont vérifiés par `tests/harness/matrix-retirement-plan-test.sh`
sur l'inventaire synthétique `tests/fixtures/matrix-retirement/`.

## Retour arrière

- Étapes 1 à 11 et 16 : rollback Git (revert du commit) ; Argo recrée les
  objets non protégés. Le retrait des objets Authentik se fait par
  `state: absent` dans `apps-retired.yaml` (`npm run check:authentik-retirements`).
- Étape 12 : rollback Git ; l'Application est recréée, les objets protégés
  n'ont pas été supprimés, ils sont donc encore là.
- Étapes 13 à 15 : rollback = restauration, pas un revert Git. Les deux bases
  se restaurent depuis R2 (Barman/WAL) et le média depuis Velero ou Longhorn,
  dans un namespace isolé (`docs/operations/matrix-mas-postgresql-recovery.md`,
  `scripts/velero-restore-drill.sh`). Un rollback Git restaure des manifestes,
  pas des données.
- L'export portable est le filet de sécurité : même après suppression des
  volumes, les données restent relisibles hors plateforme.

## Limites

1. Ce document est `STATIC` : il ne prouve ni l'état du cluster, ni
   l'exécutabilité de l'export, ni la restaurabilité des données.
2. Le plan est écrit pour l'inventaire déclaré en Git au 2026-12-03 : toute
   évolution de `k8s/applications/platform/matrix` fait échouer ce document.
3. Le retrait des objets Authentik touche `k8s/infrastructure/auth/`, chemin
   réservé : son merge est réservé à Paul.
4. Les fenêtres de rétention (14 jours) signifient qu'un retrait différé de
   plus de quatorze jours après le dernier backup doit refaire l'export.

## Suite (lot parent PLT-269)

Collecter les rapports hebdomadaires (PLT-717) et trancher le critère d'usage à
30 jours. Si le propriétaire décide de retirer : lever les portes dans l'ordre
(drill, puis export), puis rejouer le retrait à blanc sur l'inventaire live.

## Références

- `docs/operations/matrix-retirement-manifest.json` — plan de référence
- `docs/operations/matrix-usage-report.md` — preuve d'usage (PLT-717)
- `docs/operations/stateful-reversibility.md` — classes A/B/C, sémantique Argo
