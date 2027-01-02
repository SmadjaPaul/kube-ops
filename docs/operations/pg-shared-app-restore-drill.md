# Drill de restauration par application depuis pg-shared (homelab)

Statut : **RTO MESURÉ le 22/11/2026 (PLT-375), RPO non mesuré.** Le drill a tourné par GitOps
(voie « Drill GitOps » ci-dessous), sur `pg-shared-homelab` : RTO du cluster 284 s. Le jeu de
données restauré est quasi vide (aucune application n'est encore migrée) : ce RTO est un
plancher, pas une garantie pour des bases de plusieurs Go. Le RPO ≤ 5 min reste non prouvé.
Le script `scripts/pg-shared-app-restore-proof.sh` (voie impérative, blocants B1 à B6) reste
non exécuté.

Contexte : un `Cluster` CloudNativePG et ses sauvegardes Barman couvrent tout le cluster.
Une seule application se restaure donc soit par PITR dans un cluster temporaire puis
dump ciblé (`--mode pitr`), soit par `pg_dump -Fc` vers une base temporaire (`--mode dump`).
Ce drill mesure les deux chemins. Étude de référence : section 4 de
`pg-shared-etude` (notes de session, non versionnées).

## Ce qui est en Git

| Chemin | Rôle |
| --- | --- |
| `scripts/pg-shared-app-restore-proof.sh` | Drill : dry-run par défaut, exécution gardée, mesure RTO/RPO, nettoyage |
| `docs/operations/pg-shared-app-restore-drill.md` | Ce runbook |
| `tests/harness/pg-shared-app-restore-grants-test.sh` | Données et droits restaurés vers un serveur sans les rôles (PLT-1005) ni les extensions (PLT-1018) |
| `k8s/optional/orilue-restore-drill/` | Cible GitOps préparée pour `orilue`, **non activée** (section « Cible orilue préparée ») |
| `tests/harness/orilue-restore-drill-logs-test.sh` | La cible reste inerte ; aucun mot de passe dans les deux journaux |
| `k8s/applications/platform/postmill-restore-drill/` | Essai temporaire `postmill` et `postmillinngest` (section « Essai Postmill ») |
| `k8s/applications/platform/postmill-restore-check/` | Politiques réseau restantes du contrôle et de la suppression de la copie |

Le `.justfile` n'est pas touché : la commande n'y est
pas branchée.

## Garanties du script

- `--dry-run` par défaut. Aucun accès cluster, aucune écriture.
- `--execute` exige `--confirm I-APPROVE-PG-SHARED-APP-RESTORE-DRILL`. Sans cette chaîne exacte, refus avant tout accès.
- Relevé température informatif : maximum Tctl de la dernière heure (Prometheus via `scripts/kubectl-ro.sh`), affiché dans la sortie, sans seuil ni refus.
- Lecture seule sur la source (`kubectl-ro`). Les écritures passent par une seule fonction `drill_write`.
- `drill_write` refuse tout `delete` visant un PVC. Les PVC résiduels sont listés en lecture seule.
- Nettoyage du Cluster temporaire sur EXIT, INT et TERM. Un échec de suppression donne `CLEANUP=LEFTOVER` et un code de sortie 1.
- RPO mesuré seulement : `RPO = T_W - epoch max restauré`, où T_W vient du commit de la graine. Sans mesure, `STATUS=NOT_PROVEN`.

## Commandes exactes

### 1. Dry-run (sans risque, aucun accès cluster)

```
bash scripts/pg-shared-app-restore-proof.sh \
  --app <base_testee> --other-db <base_temoin> --source-namespace <namespace_source> \
  --mode pitr --id <suffixe_court>
```

Résultat attendu : le plan des étapes s'affiche et la dernière ligne est
`STATUS=NOT_TESTED RPO=NOT_MEASURED RTO=NOT_MEASURED`, code de sortie 0.

### 2. Refus attendus (vérifiés localement)

| Commande | Sortie attendue |
| --- | --- |
| sans `--other-db` | `REFUS: au moins un --other-db requis`, code 2 |
| `--namespace` ne finissant pas par `-drill` | `REFUS: --namespace doit se terminer par -drill`, code 2 |
| `--execute` sans `--confirm` | `REFUS: confirmation explicite absente`, code 2 |
| `--execute --confirm` correct, sans `PG_PROOF_IMAGE` | `REFUS: PG_PROOF_IMAGE requise`, code 2 |

### 3. Exécution (interdite tant que les blocants B1 à B5 ne sont pas levés)

```
PG_PROOF_IMAGE='<image>@sha256:<digest>' \
PG_PROOF_DB_SECRET='<nom_du_secret_applicatif>' \
PG_PROOF_OBJECTSTORE='<nom_objectstore_R2_lecture_seule>' \
bash scripts/pg-shared-app-restore-proof.sh \
  --app <base_testee> --other-db <base_temoin> --source-namespace <namespace_source> \
  --mode pitr --id <suffixe_court> \
  --execute --confirm I-APPROVE-PG-SHARED-APP-RESTORE-DRILL
```

Durée attendue : attente d'archivage de 360 s, puis restauration. Le RTO dépend du volume
de WAL à rejouer ; la littérature interne cite 3 à 29 min sur des clusters isolés.

Les noms des variables sont à remplir par Paul. Aucune valeur de secret n'est écrite dans
ce document ni dans le script.

## Droits sur un cluster neuf (PLT-1005)

Un dump garde les `GRANT`. Un cluster neuf n'a pas les rôles qu'ils citent : le dump de
`miniflux` cite `orilue_src_miniflux`. Reproduit le 21/12/2026 sur PostgreSQL 18.4 jetable
avec des données fictives : `pg_restore --no-owner` restaure les données, affiche
`role "orilue_src_miniflux" does not exist` et sort en code 1. Le Job de dump échoue donc.

En mode `dump`, le script relève sur la source les rôles cités par un droit ou une politique
RLS de la base testée (`GRANT_ROLE=` dans les logs du Job graine). Le cluster temporaire les
crée en `NOLOGIN` par `bootstrap.initdb.postInitSQL` (`ROLE_NOLOGIN=` dans la sortie). Les
droits sont restaurés sans `--no-privileges`. Un nom hors `[a-z_][a-z0-9_]*` arrête le drill
avant la création du cluster.

Même principe pour les extensions que le rôle applicatif ne peut pas créer (PLT-1018) : la base
`orilue` utilise `postgres_fdw`, posée en production par la ressource CNPG `Database`. Le script
relève ces extensions et le droit `USAGE` du rôle sur les foreign data wrappers, puis le cluster
temporaire les pose par `postInitApplicationSQL` (`EXTENSION_SUPERUSER=` dans la sortie). Une
extension installée hors du schéma `public` n'est pas couverte.

Les commentaires SQL (`COMMENT ON`) ne sont pas restaurés : `pg_restore` tourne avec
`--no-comments`, car `COMMENT ON EXTENSION` exige d'être propriétaire de l'extension et ferait
sortir la commande en code 1. Toute autre erreur de `pg_restore` arrête toujours le drill.

Le mode `pitr` restaure le cluster entier, rôles compris : il n'est pas concerné.

Restauration manuelle d'un dump quotidien (`dump-cronjob.yaml`) vers un serveur neuf : créer
d'abord les rôles cités, sinon `pg_restore` sort en code 1. Pour `miniflux`, en superutilisateur :

```sql
CREATE ROLE orilue_src_miniflux NOLOGIN;
CREATE ROLE miniflux_assistant NOLOGIN;
```

Puis restaurer sous le rôle applicatif, propriétaire de la base cible (toutes les bases sauf `orilue`) :

```
pg_restore --no-owner --no-comments --role=<rôle applicatif> -d <base> <fichier.dump>
```

Piège : avec `--no-owner` mais sans `--role`, `pg_restore` lancé par le superutilisateur rend 0, mais les
objets appartiennent à `postgres` et l'application reçoit `permission denied for schema`. Un code 0
ne suffit donc pas : lire une table avec le rôle applicatif.

### Cas de `orilue` : deux propriétaires (PLT-1179)

Depuis les migrations du 31/12/2026, le schéma `orilue` appartient à `orilue_owner` et le reste à `orilue`.
La commande ci-dessus ne convient plus : `--no-owner --role=orilue` donne au pipeline les tables protégées
de l'API et s'arrête en code 1. Il faut garder les propriétaires du dump.

1. Les rôles d'abord. Sur un cluster rendu par Git, `managed.roles` (`cluster.yaml`) les crée. Sinon, en
   superutilisateur :

   ```sql
   CREATE ROLE orilue NOLOGIN;
   CREATE ROLE orilue_owner NOLOGIN;
   CREATE ROLE orilue_runtime NOLOGIN;
   CREATE ROLE orilue_ingestion NOLOGIN;
   -- dump pris après les migrations 0010 et 0011 :
   CREATE ROLE orilue_direction_writer NOLOGIN;
   CREATE ROLE orilue_agent_reader NOLOGIN;
   CREATE ROLE orilue_mcp_reader NOLOGIN;
   CREATE ROLE orilue_mcp_writer NOLOGIN;
   CREATE ROLE orilue_api NOLOGIN;
   ```

2. La base, neuve et vide, propriété de `orilue`. D'abord, fusionner `replicas: 0` pour l'API (`k8s/optional/orilue-api/deployment.yaml`) :
   Argo CD annule un arrêt fait à la main.
3. En superutilisateur, sans `--no-owner` ni `--role` :

   ```
   pg_restore --exit-on-error -d orilue orilue.dump
   ```

   Toute erreur sur le `USER MAPPING` écrit son mot de passe dans la sortie et dans le journal du serveur, qui est
   collecté. `--exit-on-error` ne l'évite pas. Lancer donc la commande avec les `PGOPTIONS` du Job
   `k8s/optional/orilue-restore-drill/verify-job.yaml` et sa sortie jetée (`>/dev/null 2>&1`), puis lire le code de sortie.
   Le dump pose lui-même l'extension `postgres_fdw`, son droit d'usage, les propriétaires, les droits et la RLS.
4. Remettre ce qu'un dump d'une seule base ne contient pas, puis contrôler :

   ```sql
   REVOKE CONNECT ON DATABASE orilue FROM PUBLIC;
   GRANT CONNECT ON DATABASE orilue TO orilue_api;
   GRANT orilue_runtime TO orilue_api;
   -- dump pris après 0011 :
   GRANT CONNECT ON DATABASE orilue TO orilue_mcp_reader, orilue_mcp_writer;
   GRANT orilue_agent_reader TO orilue_mcp_reader;
   GRANT orilue_direction_writer TO orilue_mcp_writer;
   SELECT relname, relowner::regrole, relforcerowsecurity FROM pg_class
   WHERE relnamespace = 'orilue'::regnamespace AND relkind = 'r' ORDER BY 1;
   ```

   Attendu : cinq tables, toutes à `orilue_owner` ; `private_record`, `share_grant` et `agent_delegation` à `t`. Après la `0010`,
   une sixième, `direction_version`, à `t` aussi. Après la `0013`, une septième, `agent_opening`, à `f`.
   Les appartenances viennent aussi de `inRoles` sur un cluster rendu par Git.
5. Remettre `replicas: 1` seulement si le contrôle de l'étape 4 est conforme. L'API ne le remplace pas : au démarrage,
   elle vérifie les appartenances de son rôle, pas les propriétaires des tables, ni la RLS, ni les droits.

Preuve, `STATIC` : le 31/12/2026, neuf migrations d'Orilue (`6346374`) et données fictives sur deux PostgreSQL 16
locaux jetables ; code 0 et `pg_dump --schema-only` identique avant et après. L'ancienne commande y échoue. `NOT_TESTED` :
un vrai dump quotidien et PostgreSQL 18.

Le mode `dump` du script ne convient pas à `orilue` : il lit la base avec le rôle `orilue`, qui n'a aucun droit
sur le schéma `orilue`, et échoue. Utiliser le mode `pitr` ou cette procédure.

Le rôle `orilue_src_miniflux` reste sans connexion tant que la configuration GitOps (`managed.roles` de `cluster.yaml`)
ne l'a pas repris. Les droits sur la base (`GRANT CONNECT ON DATABASE`) ne sont pas restaurés
par `pg_restore` sans `--create` : le Job de `orilue-database.yaml` les réapplique.

Limite : les `ALTER DEFAULT PRIVILEGES FOR ROLE <autre rôle>` et les droits accordés par un rôle
autre que le propriétaire ne sont pas couverts par le test.

Limite : le mode `dump` ne gère pas une extension qui dépend d'une autre extension
(`CREATE EXTENSION` sans `CASCADE`, par ordre alphabétique).

Limite : un dump d'`orilue`, en mode `dump` comme au dump quotidien (`pgdump`, superutilisateur), contient le
`USER MAPPING` vers `miniflux` avec son mot de passe en clair. Traiter le dump et la cible du drill
comme sensibles, ne pas afficher leur contenu, et supprimer la cible après la preuve (nettoyage :
« Garanties du script » ; PVC résiduels : B6).
Une restauration en échec peut recopier cette commande, mot de passe compris, dans le journal du Job :
ne pas afficher ni copier ce journal.

Test de non-régression : `tests/harness/pg-shared-app-restore-grants-test.sh`. Il joue le script
en mode `dump` contre des serveurs jetables, sans cluster. Il demande les binaires serveur
PostgreSQL (`PG_BINDIR` s'ils ne sont pas trouvés), l'extension `postgres_fdw` (contrib), `jq` et `yq`.

## Résultats attendus et critères

| Indicateur | Source | PASS | FAIL | NOT_PROVEN |
| --- | --- | --- | --- | --- |
| Relevé température (informatif) | max Tctl 1 h (Prometheus) | affiché, hors verdict | — | affiché `indisponible`, hors verdict |
| `T_W_EPOCH` | logs du Job graine | présent | absent | — |
| RTO (`RTO_S`) | création → Ready | ≤ 1800 s | > 1800 s | non mesuré |
| RPO (`RPO_S`) | T_W − epoch max restauré | ≤ 300 s | > 300 s | non mesuré |
| `NONIMPACT` | empreintes des témoins source avant/après | `PASS` | `FAIL` (empreinte modifiée) | `NOT_TESTED` (Job non lancé) |
| `APP_ROWS` | Job verify | ≥ 1 | 0 | illisible |
| `CLEANUP` | suppression du Cluster temporaire | `OK` | `LEFTOVER` (action Paul) | — |

Verdict global : `STATUS=PASS` seulement si RPO et RTO sont mesurés dans les seuils et si le
non-impact est `PASS`. Un RPO n'est jamais déclaré ≤ 5 min sans mesure.

## Ce que Paul doit approuver avant tout passage à l'exécution

| Id | Blocant | Pourquoi |
| --- | --- | --- |
| B1 | Identité d'écriture du drill | `kubectl-rw` n'admet ni `Cluster`, ni `Job`, ni `exec`. Sans identité approuvée, `drill_write` échoue fermé (code 75). |
| B2 | Écriture de la table `restore_drill_marks` dans la base testée et les témoins | Écriture dans des bases de production : une table de marques. Suppression de la table après drill à approuver. |
| B3 | Capteur et seuil de température | Levé : le seuil de 70 °C est retiré du script (décision Paul, cluster sans contrainte de ressources). Le relevé Tctl reste informatif, sans condition d'arrêt. Plus de blocant. |
| B4 | ObjectStore R2 en lecture seule dans le namespace de drill | Le plugin barman-cloud lit l'ObjectStore du même namespace que le Cluster. Il faut une copie en lecture seule, avec un jeton `Object Read only` restreint au préfixe `homelab-backup-cnpg/<ns>`. Pas le jeton écrivain. |
| B5 | Image PostgreSQL pinée par digest et nom du Secret applicatif | Valeurs à fournir ; le script refuse une image sans `@sha256:`. |
| B6 | Résidus PVC | Une suppression de Cluster CNPG peut emporter ses PVC par owner reference. Décision D-13 de Paul : garder ou supprimer. Le script ne supprime jamais de PVC. |

Décisions hors périmètre de ce drill :

- Le mode `dump` mesure le chemin dump au moment du drill, pas le RPO du dump quotidien (24 h).
- Le RPO ≤ 5 min de `pg-shared` dépend aussi de `archive_timeout: 5min` sur le cluster source. Il est à vérifier séparément, pas par ce drill.

## D1b : restauration Barman avec un Secret de rôle neuf (secrets, lot 1)

Statut : **PASS le 26/11/2026** pour la base `optio` (preuves : `secrets-migration-evidence.md`, lot 1). **Obligatoire avant la première donnée réelle** dans `pg-shared-homelab` et avant de migrer une base existante vers un rôle au mot de passe généré. Elle ne bloque pas le merge du lot 1 (`docs/architecture/secrets-migration-spec.md`, §3.4 et lot 1). Exécution sous **MANDAT** : un opérateur la lance ; aucun agent ne la lance.

Ce qu'elle prouve (fait F5/F6 de la spec) : Barman ne sauvegarde aucun Secret ; sur un cluster reconstruit, l'ExternalSecret `pg-<ns>` est neuf (statut vide), ESO génère une valeur **neuve**, CNPG l'applique au rôle de la base restaurée, et la connexion réussit. Cette réapplication au premier passage après restauration est attendue mais non documentée par CNPG : c'est ce que D1b prouve.

Prérequis : les blocants B1 à B6 ci-dessus levés ; une application de test déjà créée avec le gabarit `app-database.example.tmpl` (rôle `<app>`, Secret `pg-<ns>`), avec des lignes synthétiques (jamais de donnée réelle).

Procédure :

1. Lancer le drill de restauration ci-dessus (`--mode pitr`) : le cluster temporaire `bootstrap.recovery` est créé dans un namespace `*-drill`.
2. Dans ce namespace, créer le rôle géré `<app>` avec un Secret **neuf** : un `Password` et un ExternalSecret `pg-<ns-du-drill>` (forme C : `CreatedOnce`, `Orphan`, classe `T1`, `cnpg.io/reload: "true"`), et la ligne `managed.roles` correspondante dans le Cluster temporaire. Aucune copie de la valeur de la source.
3. Observer, sans lire de valeur : `get cluster -n <ns-drill> <cluster> -o yaml` : condition `PasswordSecretChange` présente, rôle dans `managedRolesStatus` avec l'état `reconciled`.
4. Job de connexion dans le namespace du drill, avec les variables `PG*` de la copie : `psql -c 'select count(*) from restore_drill_marks'` réussit (lignes synthétiques restaurées).
5. Nettoyage : comme le drill (le script nettoie le Cluster temporaire) ; le Secret `Orphan` du drill est supprimé par l'opérateur (**MANDAT**).

Critère `PASS` (spec §3.4) : cluster temporaire restauré depuis R2, rôle géré avec un Secret neuf, connexion réussie, aucune valeur lue. `FAIL` : la connexion est refusée (mot de passe non réappliqué après restauration) ; dans ce cas T1 n'est plus « jetable » et le lot 1 doit être rouvert avant toute donnée réelle. Preuves : `docs/operations/secrets-migration-evidence.md`, section lot 1.

## Drill GitOps (voie retenue, PLT-375)

Les blocants B1 à B6 portent sur la voie impérative. Un agent n'a que la lecture cluster : le
drill passe donc par Argo, comme le drill Hindsight (PLT-301). Dossier
`k8s/applications/platform/pg-shared-restore-drill` (kube-ops#1820) : namespace isolé
(`pg-shared-restore-drill`, deny-all sauf DNS, R2 et opérateur CNPG), ExternalSecret en lecture
seule (`R2_CNPG_RESTORE_RO_*`, jamais le jeton écrivain), `ObjectStore` sur
`s3://homelab-backup-cnpg/homelab/pg-shared`, `Cluster` `bootstrap.recovery` (`serverName:
pg-shared-homelab`, base `app`, sans archiveur WAL, donc aucune écriture dans R2), Job
`pg-shared-restore-verify` (attend la base, inventaire, `pg_dump -Fc` de la base cible, relecture
`pg_restore --list`). Aucune écriture sur la base vivante : B1 et B2 sans objet. L'`ObjectStore` reste
l'objet de B4 (section « Cible orilue préparée »). Aucun PVC
supprimé par un agent (B6) : le retrait du drill par PR laisse Argo supprimer l'application ;
les PVC résiduels éventuels sont listés en lecture seule.

Mesure du RTO, en lecture seule : `Cluster.metadata.creationTimestamp` jusqu'à la condition `Ready`
(`kubectl-ro.sh get cluster -n pg-shared-restore-drill pg-shared-restore -o json`).

## Cible orilue préparée (PLT-1018), non activée

Statut : **`NOT_TESTED` sur le cluster.** `k8s/optional/orilue-restore-drill/` n'est référencé par
aucune Application Argo : sa présence dans `main` ne crée rien et ne lit aucune sauvegarde.

**Activation interdite sans un nouvel accord explicite de Paul.** La voie déclare un `ObjectStore`
en lecture seule dans le namespace du drill : c'est l'objet de B4. Paul a refusé B4 le 22/12/2026
pour la cible `orilue` (comme B1 et B2) ; le drill Optio existant est antérieur au refus.
Lu dans le tableau de bord Cloudflare le 24/12/2026 vers 11 h 30 : les deux jetons de restauration CNPG
(`r2-cnpg-restore-ro`, émis le 15/11/2026, et `homelab-r2-cnpg-restore-ro`, émis le 12/11/2026) sont
`Object Read only`, limités au bucket `homelab-backup-cnpg`. La lecture porte sur tout le bucket, pas
sur un préfixe : elle couvre les archives de toutes les bases. Non prouvé : lequel des deux est
derrière `R2_CNPG_RESTORE_RO_*` dans Doppler (déduit du nom ; aucune valeur lue).

Elle restaure `pg-shared-homelab` depuis R2 dans le namespace `orilue-restore-drill`, puis le Job
`orilue-restore-verify` fait `pg_dump -Fc` de la copie, `pg_restore` dans la base `orilue_relu` de
la même copie et compare les comptes et le propriétaire de chaque table. La copie active le superutilisateur
(`enableSuperuserAccess`) et le Job s'y connecte avec le Secret `orilue-restore-superuser`. Aucune
écriture sur la base vivante ni dans R2.

### Journaux de la cible

Les journaux des pods sont collectés (Alloy vers Loki, 168 h ; constat du 22/12 dans kube-ops#2868).
La cible coupe la fuite à la source :

| Journal | Protection |
| --- | --- |
| Serveur PostgreSQL restauré (csvlog) | `log_min_error_statement: panic`, `log_statement: none`, durées désactivées |
| Sessions du Job | `PGOPTIONS` répète ces réglages et l'échantillonnage à zéro : un `ALTER DATABASE` ou `ALTER ROLE … SET` restauré ne les annule pas |
| Job `orilue-restore-verify` | sortie de `psql`, `pg_dump` et `pg_restore` jetée ; seuls les comptes et le verdict sortent |

Les sessions hors du Job restent soumises à un tel réglage restauré. Un échec ne donne que
`ORILUE_RESTORE=FAIL reason=<étape>` ; diagnostiquer sur un serveur jetable avec des données
fictives. Le mot de passe reste dans le catalogue de la copie et, pendant le Job, dans le dump sur
`emptyDir`. Cette protection ne couvre pas la voie impérative du script.

### Activation (après le nouvel accord)

**PR préalable, réseau.** La politique et le drill appartiennent à deux Applications Argo
distinctes : l'ordre de synchronisation n'est pas garanti dans une seule PR.

1. `orilue-restore-drill` ajouté à la liste `NotIn` de `clusterwide-dns-kubeapi`
   (`k8s/infrastructure/network/policies/clusterwide/allow-cluster-essentials.yaml`) et à la boucle de
   `tests/harness/optio-clusterwide-exclusion-test.sh`. Sans cela, la copie a l'egress 10.0.0.0/8.
2. Namespace ajouté au regex d'exclusion de `cnpg-podmonitor.yaml`.
3. Contrôle « inerte » de `tests/harness/orilue-restore-drill-logs-test.sh` adapté à ces deux fichiers.

Après la fusion, vérifier en lecture seule que la politique appliquée porte l'exclusion. Ensuite
seulement, **PR de l'Application** :

4. `k8s/applications/platform/orilue-restore-drill/` : `kustomization.yaml` avec
   `resources: [../../../optional/orilue-restore-drill]`, `argocd-app.yaml` et `app-test.yaml`
   (modèle : `pg-shared-restore-drill`) ; ligne dans `k8s/applications/platform/kustomization.yaml`.
5. Dossier ajouté à `active_drill_roots` (`scripts/restore-drill-readonly-contract.sh`). Le volume
   est déjà classé `DRILL` dans `backup-coverage-classes.tsv`.
6. Date `homelab/expires-at` mise à jour (`namespace.yaml`, `cluster.yaml`) ; contrôle « inerte »
   adapté.

La fusion de cette PR synchronise : lecture de R2, copie de **toutes** les bases de
`pg-shared-homelab` (volume de 20 Gi), puis Job.

### Retrait, dès la preuve faite

Supprimer l'Application ne supprime rien : l'ApplicationSet `apps` porte
`preserveResourcesOnDeletion: true`. Le Cluster, les PVC, les Secrets et le namespace resteraient.

1. **PR 1** : garder `argocd-app.yaml` ; copier `namespace.yaml` dans
   `k8s/applications/platform/orilue-restore-drill/` et réduire sa `kustomization.yaml` à
   `resources: [namespace.yaml]`. `prune: true` supprime le reste. Jamais un rendu vide.
2. Vérifier en lecture seule que le drill a disparu : Cluster et PVC (`get cluster,pvc -n
   orilue-restore-drill`), PV (`get pv`, aucun `claimRef` de ce namespace) et volume Longhorn
   (`get volumes.longhorn.io -n longhorn-system`). La classe `longhorn-drill` est en `Delete`.
3. **PR 2** : retirer le dossier de l'application et sa ligne dans la kustomization `platform`.
4. Le namespace vide reste ; sa suppression est un geste de Paul.

Verdicts : `PASS` (comptes et propriétaires égaux), `FAIL`, ou `NOT_PROVEN
reason=no_table` si `orilue` n'a aucune table (attendu tant que le pipeline n'a jamais tourné).

## Essai Postmill (PLT-1088)

**Essais terminés.** La copie, sa source, le Job de contrôle, le CronJob et leurs tests sont retirés
(« Retrait, après lecture du résultat ») : ce qui suit est l'historique. **Plus rien ne supprime une copie créée à
la main** : ne pas appliquer `cluster.yaml` hors d'un nouvel essai autorisé par Paul, avec son nettoyage.

Statut au 26/12/2026 : **troisième essai réussi (`PASS`), copie supprimée** (kube-ops#3270, section « Résultat du
troisième essai »). Second essai, le 26/12/2026 : **`CONNECT_FAIL`, données non contrôlées** (section « Essai du
26/12/2026 »). Premier essai, le 25/12/2026 : **`FAIL`, données non contrôlées.** La copie est restaurée, le contrôle n'a pas pu
s'y connecter et le nettoyage n'a rien supprimé (section « Essai du 25/12/2026 »). La PR réseau (namespace exclu de
`clusterwide-dns-kubeapi` et de la collecte CNPG) est dans `main`. Lu le 24/12/2026 à 11 h 22
(Grafana Cloud) : `infra-network` `Synced` et `Healthy`, et l'exclusion `postmill-restore-drill` est
dans le rendu de `k8s/infrastructure/network/policies`.

Accord de Paul, 24/12/2026 : **le premier essai seulement**, sur une copie temporaire de
`pg-shared-homelab` (`orilue` comprise, car la restauration porte sur tout le cluster) ; en sortie
des nombres de lignes, jamais le contenu ; copie supprimée à la fin. Il lève pour cet essai le
refus B4 du 22/12. Il n'autorise ni la cible `orilue` ni un autre essai (le second a son propre accord,
section « Essai du 26/12/2026 »). L'accord porte sur la copie,
sa sortie et sa suppression : il ne nomme ni le jeton R2 ni sa portée. B4 demandait un jeton limité à
un préfixe ; ceux lus ci-dessous couvrent tout le bucket.
Lu dans le tableau de bord Cloudflare le 24/12/2026 vers 11 h 30 : les deux jetons de restauration CNPG
(`r2-cnpg-restore-ro`, émis le 15/11/2026, et `homelab-r2-cnpg-restore-ro`, émis le 12/11/2026) sont
`Object Read only`, limités au bucket `homelab-backup-cnpg`. La lecture porte sur tout le bucket, pas
sur un préfixe : elle couvre les archives de toutes les bases. Non prouvé : lequel des deux est
derrière `R2_CNPG_RESTORE_RO_*` dans Doppler (déduit du nom ; aucune valeur lue).

**Ce qui borne le risque, même si ce lien était faux** (autre clé, peut-être écrivaine) :

- aucun archiveur WAL (`spec.plugins` absent), aucun `Backup`, aucune rétention sur l'`ObjectStore` :
  l'`ObjectStore` ne sert que de source de restauration, rien n'y est écrit (contrat statique
  `scripts/restore-drill-readonly-contract.sh`, en CI) ;
- réseau : seuls les pods de la copie (Job de restauration et instance) atteignent R2 ; le Job de
  contrôle, sous superutilisateur, ne joint que PostgreSQL de la copie et le DNS.

Limite : la politique réseau choisit la destination, pas l'opération. Avec une clé écrivaine, rien
côté réseau n'empêcherait une écriture dans R2 depuis les pods de la copie.

Deux Applications :

| Dossier sous `k8s/applications/platform/` | Contenu |
| --- | --- |
| `postmill-restore-drill/` | namespace, politiques réseau, `ObjectStore`, ExternalSecret, `Cluster` `postmill-restore` (jamais appliqué par Argo), Job `postmill-restore-create-3` et ses droits |
| `postmill-restore-check/` | Job `postmill-restore-verify-3`, CronJob `postmill-restore-cleanup` et ses droits |

Le Job `postmill-restore-verify-3` se connecte aux seules bases `postmill` et `postmillinngest` (et à
leurs relectures `_relu`), sous le superutilisateur de la copie. Les comptes comparent la copie
restaurée à sa relecture, pas à la base vivante. Protections de journaux : celles de la cible
`orilue` (ci-dessus), plus `log_error_verbosity=terse`, et `log_min_messages=panic` sur les sessions
du Job (leurs erreurs n'entrent pas au journal serveur). `pg_restore` s'arrête à la première erreur ;
seuls le code d'étape et des nombres sortent. `pg_dump` envoie son flux à `pg_restore` par un tube :
aucun dump n'est écrit sur disque, et un échec de l'un ou de l'autre donne `FAIL` avec sa raison. La
base `_relu` est dans la copie et part avec elle.

### Suppression de la copie

Le CronJob `postmill-restore-cleanup` passe toutes les 10 min, sans état et sans délai global. C'est le
seul mécanisme de suppression, et il ne vise que le Cluster `postmill-restore`.

- Droits : `get` et `delete` sur ce Cluster, `get` sur le Job de contrôle et sur le PVC
  `postmill-restore-1`, tous nommés, dans ce namespace. Réseau : l'API Kubernetes seule.
- Règle : il supprime le Cluster s'il a au moins 35 min et que le contrôle est fini, ou au moins
  75 min sinon (**même sans Job de contrôle**). Au plus tard environ 85 min après sa création si
  l'API répond et qu'une place de pod est libre.
- Il couvre une copie arrivée tard ou recréée à la main : chaque passage relit le cluster. Une panne de
  l'API, un refus ou une exécution bloquée (coupée à 5 min) n'arrêtent pas les passages suivants.
- Une exécution **réussit** seulement si le Cluster et le PVC sont absents **et** si le contrôle est fini.
  Son message dit les deux faits à part : `copy=absent`, puis `control=passed` (Job `Complete`, donc la copie
  a été vue) ou `control=failed` (Job `Failed`, qui ne dit pas que la copie a existé). Toute autre fin est un
  échec.
- CNPG pose le Cluster comme propriétaire du pod, du PVC et des Secrets qu'il crée : Kubernetes les
  supprime avec lui. La classe `longhorn-drill` est en `Delete` : le PV et le volume Longhorn suivent.

**Attendu pendant l'essai.** Tant que la copie existe, les exécutions échouent : l'application
`app-postmill-restore-check` passe `Degraded` (notification Argo) et `KubeJobFailed` peut se
déclencher sur la dernière exécution en échec, jusqu'à 6 h après.

**Une seule copie par essai.** Argo CD n'applique jamais `cluster.yaml` (annotation
`argocd.argoproj.io/hook: Skip`). Le Job `postmill-restore-create-3`, qui n'est pas un hook, crée la copie
par `kubectl create` depuis le même fichier, monté en ConfigMap.

- Preuve dans Argo CD **v3.6.6** (chart `argo-cd` 10.20.12) : la [doc des
  hooks](https://github.com/argoproj/argo-cd/blob/v3.6.6/docs/user-guide/sync-waves.md) dit qu'un objet `Skip`
  n'est pas appliqué. Le code le confirme : `syncPhases` (`gitops-engine/pkg/sync/sync_phase.go`) ne rend
  aucune phase, donc aucune tâche de synchronisation ; `controller/state.go` et `controller/health.go`
  l'excluent de l'état `Synced` et de la santé.
- Le hook d'avant ne pouvait pas tenir la règle. Sans politique, un hook reçoit `BeforeHookCreation`
  (`pkg/sync/hook/delete_policy.go`) : chaque relance le supprime et le recrée. Et au bout de
  `controller.sync.timeout.seconds` (1800 s), Argo supprime un hook encore en cours
  (`terminateHooksPreemptively`, `sync_context.go`). `retry.limit: 0` n'aurait empêché ni ce second cas,
  ni une recréation au commit suivant.
- `kubectl create` ne remplace rien : si le `Cluster` existe, le Job rend `COPY_CREATE=PASS
  copy=already_there`. Cela couvre une réponse tardive de l'API à l'essai précédent, mais aussi une
  **ancienne copie** restée là ou une copie **en cours de suppression** (l'API répond `AlreadyExists` tant que
  l'objet existe). D'où la lecture de son absence avant la fusion (« Capacité, avant de fusionner »).
- Le Job n'a pas de TTL et ne rejoue pas une fois fini ; `activeDeadlineSeconds: 600` borne toute création à
  ses 10 premières minutes. Une copie supprimée par le nettoyage ne revient donc pas.
- Restent des gestes volontaires : supprimer le Job dans le cluster (Argo le recrée), le retirer de Git puis
  le remettre, synchroniser à la main avec `Force` et `Replace` (Argo peut alors supprimer puis recréer le
  Job ; lu dans le code, non joué), ou créer la copie à la main. Modifier l'image du Job fait échouer la
  synchronisation (champ immuable), sans créer de copie : ne pas fusionner de mise à jour de ce dossier avant
  le retrait.

**Ne pas faire de revert.** Annuler la PR de cet essai après sa fusion remettrait `cluster.yaml` en hook
`Sync` avec `BeforeHookCreation` et 1 Gi : une nouvelle copie, et le défaut du second essai. Annuler la PR 1
du retrait recréerait le Job, donc une copie. À la place : laisser le CronJob supprimer la copie, puis suivre
« Retrait, après lecture du résultat », toujours par de nouvelles PR. Un défaut se corrige de même.

**Pourquoi deux Applications.** Les objets du contrôle sont dans une Application sans vague ni hook :
Argo n'attend pas la fin du Job, donc un contrôle en échec ne relance pas la restauration.

### Essai du 25/12/2026

- **Nettoyage** : `kubectl --request-timeout` sans kubeconfig ignore l'accès du pod et vise
  `localhost:8080` ([kubernetes#93474](https://github.com/kubernetes/kubernetes/issues/93474)). Chaque
  passage échouait donc à sa première lecture. Option retirée ; `activeDeadlineSeconds` (5 min) borne
  l'exécution. Cause établie par le code de kubectl, pas par le journal du pod.
- **Contrôle** (`reason=connect`) : Argo a rejoué la synchronisation (`retryCount: 2`) et le hook
  `BeforeHookCreation` a recréé le Cluster à 07:45:56 UTC, avec un nouveau Secret superutilisateur. Cause
  très probable, non prouvée : le Job, démarré vers 07:44:50, a gardé le mot de passe de la première
  copie dans son environnement. Course rejouée une fois par l'auteur dans un k3s local jetable
  (journal non joint) : l'ancien Job a fini en `reason=connect`, le Job corrigé en `PASS`. La preuve rejouable
  est `tests/harness/postmill-restore-verify-test.sh`, qui refait la course sans kubelet. Correction : section
  « Troisième essai Postmill ».

### Essai du 26/12/2026

Accord de Paul, 26/12/2026, pour **ce second essai seulement** (kube-ops#3250).

- Verdict : `POSTMILL_RESTORE=CONNECT_FAIL reason=copy_replaced`. **Données non contrôlées.**
- La création du `Cluster` a échoué côté Argo (« request did not complete within requested timeout -
  context deadline exceeded »). Les relances (`retry.limit: 3`) ont rejoué le hook `BeforeHookCreation` :
  **4 copies** créées. La dernière, à 12 h 10 min 19 (heure de Paris), était saine ; la synchronisation a
  fini `Succeeded` à 12 h 13 min 17. Le contrôle s'était connecté à la copie précédente.
- 2 pods `full-recovery` `OOMKilled` (limite 1 Gi ; la base vivante a 2 Gi).
- Copie et disques supprimés, prouvé à 12 h 58. Le CronJob n'a jamais rendu `PASS` : il exigeait un contrôle
  `Complete`.

### Troisième essai Postmill

**Accord de Paul, 26/12/2026, pour ce troisième essai seulement** (kube-ops#3270) : la fusion de #3270
a lancé l'essai. Un essai de plus demande un nouvel accord. Bornes, celles des essais précédents : copie temporaire de
`pg-shared-homelab` (`orilue` comprise), des nombres de lignes en sortie, copie supprimée à la fin.

L'Application `app-postmill-restore-check` rend le Job `postmill-restore-verify-3` de
`k8s/optional/postmill-restore-verify/` (`extraPaths` dans son `argocd-app.yaml`). Il lit le mot de passe
dans un volume à chaque connexion ; le kubelet met ce volume à jour en une à deux minutes. Si la copie est
perdue, relancée ou remplacée en route, il écrit `POSTMILL_RESTORE_RESTART reason=…`, se reconnecte et
**recommence tout depuis zéro** (bases `_relu` supprimées, comptes refaits), dans la limite de 55 min. Un
verdict ne porte que sur une copie ; les nombres écrits avant une reprise ne valent pas. Le Job
`postmill-restore-create-3` de `app-postmill-restore-drill` crée la copie à la synchronisation qui suit la
fusion.

**Attendu** : une seule copie, `POSTMILL_RESTORE=PASS` avec des nombres, puis suppression de la copie (35 à
85 min après sa création) et `CLEANUP=PASS copy=absent control=passed`.

| Verdict | Lecture |
| --- | --- |
| `PASS` | les deux bases se lisent, la relecture donne les mêmes comptes |
| `CONNECT_FAIL` | pas de connexion en 40 min (`secret_missing`, `password_refused`, `name_unresolved`, `unreachable`), ou copie perdue (`lost_…`), relancée ou remplacée (`copy_replaced`) sans reprise possible avant 50 min : **rien sur les données** |
| `EMPTY` | aucune table ou aucune ligne |
| `INCOMPLETE` | base ou table clé absente, `User` ou `Organization` vide, ou comptes différents |
| `FAIL` | une étape du contrôle a échoué, la connexion marchant encore (raison = étape), ou 55 min dépassées (`timeout`) : **rien sur les données** |

Limite : les comptes comparent la copie à sa relecture, pas à la base vivante. Des lignes absentes de la
sauvegarde ne sont donc pas vues, sauf une table clé absente ou vide. **`PASS` ne prouve pas les données de
`postmillinngest`** : une seule ligne dans une seule de ses tables suffit.

Le script rend son verdict avant la coupure du Job (70 min). Un pod jamais démarré, lui, n'en laisse pas.

### Résultat du troisième essai (26/12/2026)

- kube-ops#3270 fusionnée à 13:18:52 UTC (`a3293830`).
- Une seule copie : `Cluster` créé à 13:22:47 UTC, pod `postmill-restore-1` à 13:25:49 UTC.
- Job `postmill-restore-verify-3` : `Complete`, donc `POSTMILL_RESTORE=PASS`.
- Suppression : `CLEANUP=NOT_PASS reason=delete_requested` au passage de 14:00 UTC. **Copie absente** : aucun pod, PVC
  ni volume Longhorn sur trois relevés Grafana Cloud, de 14:05 à 14:07 UTC (témoins `databases` : 14 pods, 8 volumes),
  et plus de `Cluster` dans l'arbre Argo CD. Passage de 14:10 UTC : CronJob « completed its last execution successfully »,
  donc Cluster et PVC absents, lus par le CronJob.

Limites : le verdict est déduit du statut du Job ; son journal n'a pas été lu, les nombres ne sont pas
relevés et une reprise du contrôle (`POSTMILL_RESTORE_RESTART`) n'est pas exclue. La copie n'est pas comparée à la base en service.

Retrait : PR 1 (la source) fusionnée à 14:35:10 UTC, après la preuve d'absence ci-dessus ; PR 2 (le
contrôle et le CronJob) ensuite. Les sections
ci-dessous décrivent l'essai tel qu'il a été joué.

### Capacité, avant de fusionner

La copie demande un volume de 20 Gi en `longhorn-drill`, sur le disque `fast` de la base vivante.

- Mesure du **24/12/2026 à 10 h 46**, Grafana Cloud
  (`node_filesystem_avail_bytes{mountpoint="/var/mnt/k8s-fast"}`) : **375,7 Go libres sur 548,4**.
- Mesure du **26/12/2026 à 08:39 UTC**, même requête, avant le second essai : **372,7 Go libres sur
  548,4**. Au même instant, aucune série `longhorn_volume_robustness` ni `kube_pod_status_ready` de la
  copie (témoins `databases` non vides) : la copie du premier essai est absente.
- Aucune mesure refaite pour le troisième essai : **la relire avant de fusionner**.
- **Au même moment, avant de fusionner**, lire que le `Cluster` et le PVC de la copie sont absents. Les deux
  commandes doivent répondre `No resources found`. Sinon, ou si la lecture échoue, ne pas fusionner (accès
  refusé, jeton expiré : `docs/operations/agent-operator-token-renewal.md`).

  ```bash
  bash scripts/kubectl-ro.sh get clusters.postgresql.cnpg.io -n postmill-restore-drill
  bash scripts/kubectl-ro.sh get persistentvolumeclaims -n postmill-restore-drill
  ```
- La copie est bornée à 20 Gio.
- Taille réelle des données de `pg-shared-homelab` : aucune mesure trouvée.
- Aucune alerte sur le remplissage du disque `fast` : les métriques `longhorn_disk_*` ne sont pas
  collectées.

Mémoire : PostgreSQL restauré a une limite de 2 Gi (celle de la base vivante) et demande 768 Mi. CNPG 1.30.2
donne `spec.resources` du Cluster à l'instance **et** aux pods `full-recovery` (`CreatePrimaryJob`,
[`pkg/specs/jobs.go`](https://github.com/cloudnative-pg/cloudnative-pg/blob/v1.30.2/pkg/specs/jobs.go)). Le
plugin barman-cloud garde 512 Mi (`ObjectStore.spec.instanceSidecarConfiguration.resources`). Non prouvé : que
2 Gi suffisent à la restauration.

### Juste après la fusion

Fusionner à un moment calme : la restauration lit R2 et écrit sur le disque de la base vivante.

1. Dans les 10 min : `app-postmill-restore-drill` est `Synced` à la révision fusionnée, le Job
   `postmill-restore-create-3` est `Healthy` (message du pod : `COPY_CREATE=PASS`) et le Job
   `postmill-restore-verify-3` existe. `copy=already_there` dit seulement que le `Cluster` existait déjà :
   réponse de l'API perdue, ancienne copie ou copie en cours de suppression. Lire alors son âge (première
   commande de « Capacité, avant de fusionner ») : plus ancien que la fusion, prévenir Paul. `NOT_PASS` et
   Job `Degraded` : ne rien relancer. Ce n'est **pas** une preuve d'absence : l'API a pu créer la copie sans que
   sa réponse arrive. Lire si le `Cluster` existe ; s'il existe, l'essai continue et le CronJob le supprime.
   `app-postmill-restore-check` peut rester en cours et `OutOfSync`, ancien Job `postmill-restore-verify-2`
   encore présent : avec `PruneLast=true`, Argo peut attendre que le Job `-3` soit `Healthy` avant de retirer
   l'ancien (déduit du code d'Argo CD). Ne rien synchroniser à la main.
2. Dans les 20 min : le CronJob `postmill-restore-cleanup` a lancé un Job enfant après la fusion, qui
   rend `reason=cluster_too_young`. Sans passage planifié, la suppression n'aura pas lieu : prévenir Paul.
   Un Job de restauration ou un pod `postmill-restore-1` doit être visible (Grafana Cloud ci-dessous). Argo ne
   dit rien de l'état du `Cluster` : il ne l'applique pas.
3. Avant 70 min : le Job de contrôle a rendu son verdict.
4. 1 h 30 après la fusion : vérifier que la copie est absente (lectures ci-dessous). « Environ 85 min »
   suppose une place de pod libre : un pod resté en attente est coupé à 5 min et la copie reste.
5. Après l'absence : lire encore que la copie n'est pas revenue, puis ouvrir le retrait.

### Lecture de la preuve

Portail MCP Argo CD, lecture seule, `get_application_resource_tree` sur `app-postmill-restore-check`.
Lire le **message** de santé du CronJob, pas seulement son statut : Argo CD dit `Healthy` aussi pour un
CronJob qui n'a jamais réussi.

| Message du CronJob `postmill-restore-cleanup` | Lecture |
| --- | --- |
| `CronJob has completed its last execution successfully` | au dernier passage : Cluster et PVC absents, contrôle fini. **Ne dit pas que le contrôle a réussi** : lire `control=` |
| `CronJob has not completed its last execution successfully` | copie présente, ou absence non prouvée |
| `The CronJob never completed successfully. It may not be healthy` (statut `Healthy`) | **aucune preuve** |
| `CronJob has not been scheduled yet` (statut `Healthy`) | **aucune preuve** |
| `The job is running. Its last execution may not have been successful` (statut `Healthy`) | relire après le passage |

Le Job `postmill-restore-verify-3` : `Healthy` = `POSTMILL_RESTORE=PASS` ; `Degraded` = un autre verdict
de la table ci-dessus (`CONNECT_FAIL`, `EMPTY`, `INCOMPLETE`, `FAIL`), ou Job coupé à 70 min
(`activeDeadlineSeconds: 4200`). Absent ou sans `health` :
`NOT_TESTED`. Les Jobs créés par le CronJob apparaissent aussi dans l'arbre (trois succès et un échec
gardés).

La preuve complète est : contrôle `Healthy`, message « completed its last execution successfully » et, sur le
pod du dernier passage, `CLEANUP=PASS copy=absent control=passed`.
C'est un état à l'instant du dernier passage, relu à chaque lecture. La raison d'un échec est dans le
message de santé du **pod** (message de fin du conteneur, `CLEANUP=NOT_PASS reason=…`). Si ce message n'est
pas lisible, l'état du Job de contrôle distingue les deux succès. PV et volume
Longhorn ne sont pas lisibles par le portail : voir Grafana Cloud ci-dessous.

**Grafana Cloud** (lecture), pour l'absence quand le contrôle n'est pas fini, ou en confirmation.
Les deux premières requêtes ne rendent **aucune série**, et les deux témoins en rendent.

```promql
kube_pod_status_ready{cluster="homelab",namespace="postmill-restore-drill",condition="true",pod=~"postmill-restore-[0-9].*"}
longhorn_volume_robustness{cluster="homelab",pvc_namespace="postmill-restore-drill"}
# Témoins : non vides, sinon la mesure manque et rien n'est prouvé.
count(kube_pod_status_ready{cluster="homelab",namespace="databases",condition="true"})
count(longhorn_volume_robustness{cluster="homelab",pvc_namespace="databases"})
```

Une absence ne dit pas que la copie a existé : lire les mêmes deux premières requêtes sur la période de
l'essai. Les pods des Jobs de contrôle et de nettoyage restent : ils ne portent pas la copie. Ne pas
utiliser `kube_pod_info` ni `kube_persistentvolumeclaim_info` : ils ne sont pas exportés vers Grafana
Cloud, une réponse vide ne prouve rien.

### Si la suppression n'avance pas

Le CronJob réessaie seul : aucun renommage ni relance. Pour une image non tirée ou un défaut du
script, corriger `postmill-restore-check/cleanup-cronjob.yaml` par PR. **Ne rien toucher dans
`postmill-restore-drill/`.** Un PVC resté sans Cluster (`pvc_still_present`) n'est pas dans les droits
du Job : sa suppression est un geste de Paul.

### Retrait, après lecture du résultat

L'ApplicationSet `apps` porte `preserveResourcesOnDeletion: true` : retirer le dossier d'abord ne
supprime rien. **La copie et sa source partent avant le CronJob.** Condition pour commencer : la copie
est absente (message de succès du CronJob, ou les requêtes Grafana Cloud ci-dessus avec leurs témoins).

1. **PR 1, la source** : dans `postmill-restore-drill/kustomization.yaml`, ne garder que
   `namespace.yaml` et `networkpolicy.yaml` (retirer `cluster.yaml`, `objectstore.yaml`, `create-rbac.yaml`,
   `create-job.yaml` et le `configMapGenerator`). `prune` supprime l'`ObjectStore`, le Secret de la clé R2 et
   le Job de création. Le CronJob reste. Retirer le dossier de
   `active_drill_roots`, le test `postmill-restore-single-copy-test.sh` (il ne porte que sur les objets
   retirés) et ses inscriptions. Les tests du CronJob et du Job de contrôle restent : ces deux-là sont encore
   déployés. **Garder la ligne `postmill-restore` de
   `cnpg-cluster-inventory.md`** : `cluster.yaml` reste sous `k8s/`.
2. **PR 2, le CronJob** : au moins 35 min après la fusion de la PR 1, et copie toujours absente
   (mêmes lectures), ne garder que `networkpolicy.yaml` dans
   `postmill-restore-check/kustomization.yaml`. Dans le même commit, retirer `extraPaths` de son
   `argocd-app.yaml`, puis `k8s/optional/postmill-restore-verify/`. Dans la même PR, retirer les tests de ce
   qui part : `postmill-restore-verify-test.sh`, `postmill-restore-cleanup-test.sh`, leurs inscriptions, et la
   section PLT-1088 de `orilue-restore-drill-logs-test.sh`.
3. **PR 3** : retirer les deux dossiers, leurs lignes dans la kustomization `platform`, la ligne de
   `cnpg-cluster-inventory.md`, celle de `backup-coverage-classes.tsv` et l'exclusion réseau.
4. Le namespace vide et ses politiques réseau restent (trois du drill, deux du contrôle) ; leur suppression est un geste de Paul.

## Preuves

Drill du 22/11/2026, `STATUS=PASS` sur le chemin PITR (dernier WAL archivé) puis dump ciblé.

| Indicateur | Valeur | Source |
| --- | --- | --- |
| Cluster créé (Argo) | 02:35:08 UTC | `creationTimestamp` |
| Cluster `Ready` | 02:39:52 UTC | condition `Ready` |
| **RTO (cluster)** | **284 s (4 min 44 s)**, seuil 1800 s : PASS | différence |
| Pod primaire restauré (job `full-recovery` puis démarrage) | 02:39:39 UTC | pod |
| Version restaurée | PostgreSQL 18.4 | Job verify |
| Taille des bases | `app` 8,0 Mo, `postgres` 8,0 Mo | Job verify |
| Dump de la base cible | 1 s, 1080 octets, 0 entrée : aucune table utilisateur | Job verify |
| `DRILL_STATUS` | `PASS` | logs du Job |

Limites (honnêtes) :

- La base restaurée ne contient aucune table applicative : `pg-shared-homelab` n'héberge encore
  aucune application. Le RTO mesure essentiellement le démarrage (Argo, ESO, tirage de la sauvegarde
  de base, rejeu de quelques WAL). Il croîtra avec le volume : à refaire avec chaque base migrée,
  avant retrait de l'ancien cluster (cf. `pg-shared-migration-plan.md`).
- Les 284 s incluent le temps de synchronisation Argo et de création de l'ExternalSecret.
- Le RPO n'est pas mesuré (`pg_last_xact_replay_timestamp` vide, aucune écriture témoin). Il
  dépend de `archive_timeout: 5min`, à prouver avec la table de marques du mode impératif.
- D1b (rôle géré avec Secret neuf après restauration) n'est pas exécuté ici.

Nettoyage : retrait du dossier par PR (voir PLT-375).
