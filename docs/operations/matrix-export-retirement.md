# Matrix — export portable et retrait à blanc (PLT-730)

Lot STATIC de PLT-269 (« 2 membres et 1 agent actifs pendant 30 jours ») : le
parent garde la décision, ce lot écrit la procédure. Preuve : `STATIC` (Git).

## Ce que ce lot ne fait pas

- Ce lot n'exécute aucun export, retrait, suppression, changement de
  sauvegarde ou de politique réseau.
- Aucun message, aucun identifiant de compte, aucune donnée personnelle n'est
  lu : seul le contrôle de complétude (compteurs, sommes) est effectué.
- Aucune conclusion sur l'usage de Matrix : la preuve d'entrée reste
  `scripts/matrix-usage-report.sh` (PLT-717), la décision reste celle du
  propriétaire ; aucune automatisation destructive n'est ajoutée.

## Trois notions à ne pas confondre

| Notion | Contenu | Prouve | Ne prouve pas |
| --- | --- | --- | --- |
| Sauvegarde restaurable | Schedule Velero `velero-daily-matrix` (namespace `velero`, `includedNamespaces: [matrix]`, `defaultVolumesToFsBackup: true`, `storageLocation: r2`), CNPG/Barman vers R2 (`matrix-synapse-r2-store`, `matrix-mas-clean-r2-store`, WAL continu + `ScheduledBackup` hebdomadaire), recurring job Longhorn offsite pour le média | Qu'un point de restauration existe sur CETTE plateforme | Que la restauration est possible, ni au-delà de la fenêtre de rétention |
| Export portable | Copies neuves hors cluster : dumps logiques `synapse` et `mas`, archive du media store, inventaire d'identité, référence du matériel de clés, preuve de drill | Que les données survivent à la suppression de la plateforme | Que la restauration est opérationnelle, ni que l'export est complet |
| Contrôle de complétude | Comparaison, par artefact, des compteurs de la source (salons, comptes, objets média) avec ceux de l'export, plus SHA-256 (64 caractères hexadécimaux) et taille strictement positive (`.bytes > 0`) de chaque artefact | Que l'export couvre tout ce qui est déclaré | Que le contenu est correct, ni que la décision de retirer est prise |

Sauvegardes bornées : `retentionPolicy: 14d` sur les deux ObjectStore CNPG,
`ttl: 336h` sur le Schedule Velero. Au-delà, restaurable n'est pas conservé.

## Cinq temps, quatre portes

Cinq phases. Une porte n'est jamais exigée avant l'opération qui la satisfait :
`prepare` les produit, les phases suivantes les exigent. `usage-decision` dit
*si* on retire, `destructive-authorization` *quelles* suppressions.

| Phase | Ce qu'elle fait | Portes exigées avant | Portes produites |
| --- | --- | --- | --- |
| 1 `prepare` | drill de restauration, export portable, contrôle de complétude | *(aucune)* | `restorable-backup`, `portable-export-complete` |
| 2 `decide` | le propriétaire tranche : on garde ou on retire | `restorable-backup`, `portable-export-complete` | `usage-decision` |
| 3 `authorize` | le propriétaire autorise nommément les suppressions | `usage-decision` | `destructive-authorization` |
| 4 `withdraw` | retrait : Git pour la classe A, opérateur pour B et C | `usage-decision`, `destructive-authorization`, `restorable-backup`, `portable-export-complete` | — |
| 5 `decommission` | retrait des mécanismes de sauvegarde, R2 et credentials | `restorable-backup`, `portable-export-complete`, `destructive-authorization` | — |

| Porte | Preuve exigée | État au 2026-12-05 |
| --- | --- | --- |
| `restorable-backup` | Drill de restauration daté sur les deux bases CNPG et le média | `NOT_PROVEN` — aucun drill sur le chemin R2 courant (`docs/operations/isolated-restore-drills.md`, 2026-12-01) |
| `portable-export-complete` | Les six artefacts d'export, complets et vérifiés | `NOT_PROVEN` — aucun export produit |
| `usage-decision` | Verdict d'usage 30 jours + décision écrite du propriétaire | `NOT_PROVEN` — PLT-269 ouvert |
| `destructive-authorization` | Autorisation destructive spécifique, distincte de la décision de retrait, qui nomme les classes B et C | `NOT_PROVEN` — aucune autorisation demandée |

Tant qu'une porte est fermée, le plan reste un plan : il ne vaut pas
autorisation. La seule `usage-decision` ne permet aucune suppression.

## Ce que ce plan ne supprime jamais

- **Le Namespace `matrix`.** Le retirer de Git avec le reste du dossier
  applicatif le laisse en place (`Prune=false`) mais orphelin : le plan ne le
  vise pas. `Prune=false` empêche le prune d'Argo, `Delete=false` la
  suppression de l'Application ; **ni l'un ni l'autre ne protège** d'une
  suppression explicite du Namespace, qui emporte en cascade tout ce qu'il
  contient — dont le Secret `matrix/matrix-generated` (clés de signature et de
  chiffrement, non rejouables) et le ConfigMap `matrix/matrix-markers`.
  Supprimer ce Namespace est une **décision séparée**, hors de ce plan.
- **Les objets hors périmètre** : `matrix-generated`, `matrix-markers`, clusters
  CNPG partagés, buckets R2, DNS, tunnel Cloudflare, clés Doppler.
- **Les mécanismes de sauvegarde, R2 et credentials** pendant `prepare`,
  `decide`, `authorize` et `withdraw` : ObjectStore CNPG, credentials R2,
  `ScheduledBackup`, backups initiaux, Schedule Velero. Ils sont le chemin de
  rollback : les éteindre avant la preuve des données et du rollback
  supprimerait le retour arrière ; ils ne sont retirés qu'en `decommission`.

## Ordre, dépendances et vérifications

L'ordre est celui des phases ; les dépendances étape par étape sont dans le
manifeste `docs/operations/matrix-retirement-manifest.json` (15 étapes,
28 ressources ; phase, source Git, classe A/B/C, effet, dépendances).

- `prepare` : les six artefacts ci-dessus, puis drill de restauration isolé et
  daté. Le matériel de clés est exporté par référence, jamais dans Git ni dans
  la sortie de l'agent. L'export contient des données personnelles : chiffré
  hors cluster, jamais commité. Un artefact en échec bloque le plan.
- Avant merge : `Prune=false` et `Delete=false` relus dans les manifests, et
  inventaire de l'opérateur (`bash scripts/argo-orphan-inventory.sh --output
  FICHIER`, lecture seule) couvrant le périmètre déclaré, sinon refus.
- `decommission` : qu'une fois le retrait stabilisé et les données vérifiées.

## Les six refus

1. **Refus hors périmètre** : ressource candidate hors manifeste, refusée sans
   plan (protection contre une cascade vers un cluster partagé).
2. **Refus cascade namespace** : suppression du Namespace `matrix` refusée,
   avec la liste des objets qu'elle emporterait ; le plan n'a pas d'inventaire
   exhaustif du Namespace.
3. **Refus objet protégé** : suppression directe d'un objet hors périmètre
   (`matrix/matrix-generated`, `matrix/matrix-markers`) refusée.
4. **Refus inventaire incomplet** : inventaire qui ne couvre pas exactement le
   périmètre déclaré, refusé : le plan ne retire que ce qu'il a inventorié.
5. **Refus export incomplet** : artefact absent, incomplet, ou dont le SHA-256
   (64 caractères hexadécimaux minuscules) ou la taille (`.bytes > 0`) est
   invalide : le plan est refusé ; aucun retrait sur un export partiel.
6. **Refus de décision** : sans `usage-decision` et `destructive-authorization`,
   le plan reste `DRY_RUN` et n'autorise rien.

Les six refus sont vérifiés par `tests/harness/matrix-retirement-plan-test.sh`
sur l'inventaire synthétique `tests/fixtures/matrix-retirement/`, y compris les
deux fixtures dérivées (cascade, inventaire incomplet) et les six fixtures
d'export non vérifié (SHA-256 ou taille), qui nomment le champ fautif.

## Retour arrière

- Étapes Git de `withdraw` : revert du commit ; Argo recrée les objets non
  protégés. Objets Authentik : `state: absent` dans `apps-retired.yaml`.
- `decommission` : rollback Git tant que les objets portent `Prune=false` ; une
  suppression explicite se répare en rejouant le provisionnement R2, pas en
  restaurant une valeur secrète.
- Étapes opérateur de `withdraw` : rollback = restauration, pas un revert Git :
  bases depuis R2 (Barman/WAL), média depuis Velero ou Longhorn, en namespace
  isolé (`docs/operations/matrix-mas-postgresql-recovery.md`,
  `scripts/velero-restore-drill.sh`). Un revert Git restaure des manifests,
  pas des données.
- L'export portable reste le filet : les données restent relisibles hors
  plateforme après suppression des volumes.

## Limites et suite (PLT-269)

1. `STATIC` : ni état du cluster, ni exportabilité, ni restaurabilité prouvés.
2. Le plan vaut pour l'inventaire Git du 2026-12-05 : toute évolution de
   `k8s/applications/platform/matrix` le casse.
3. Le retrait des objets Authentik touche `k8s/infrastructure/auth/` : chemin
   réservé, merge réservé à Paul.
4. Rétention 14 jours : un retrait différé de plus de quatorze jours après le
   dernier backup doit refaire l'export.
5. Le plan ne prouve pas que le Namespace `matrix` ne contient pas d'autres
   objets : il refuse de le supprimer plutôt que de le supposer.
6. Suite : collecter les rapports hebdomadaires
   (`docs/operations/matrix-usage-report.md`, PLT-717) et trancher le critère
   d'usage à 30 jours ; si le propriétaire décide de retirer : préparer,
   exporter, rejouer le plan à blanc sur l'inventaire live, puis autoriser.
   Classes A/B/C : `docs/operations/stateful-reversibility.md`.
