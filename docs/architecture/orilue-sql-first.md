# ADR — Orilue, fondation SQL-first (PLT-821)

Statut : accepté. Date : 2026-12-08. Cible : cluster `homelab`, base `orilue` de `pg-shared-homelab`.

## 1. PostgreSQL d'abord

Orilue lit les bases applicatives déjà hébergées par `postgres_fdw` quand SQL les expose, et n'emploie `dlt` que pour ce que SQL ne sait pas faire (API, fichiers, export non exploitable) : un collecteur devant SQL serait redondant, DuckDB reste ponctuel. DuckLake/S3 analytique, Kafka, Airflow et Dagster sont différés jusqu'à besoin démontré ; l'historique reste dans PostgreSQL.
Miniflux est exploitable en SQL (`fdw`) : `entries(id, feed_id, published_at, title, url)`. SparkyFitness et Vikunja sont lus en SQL direct (`sql`, PLT-1181, qui remplace le choix `dlt` pour SparkyFitness) : `*-read.sql` sous un rôle de lecture de la source, `*-load.sql` sous `orilue`. Seuls sortent la date et la durée des séances, l'échéance et la date de fin des tâches, avec le sujet Authentik de la personne ; un compte inactif, sans lien ou au sujet partagé est refusé ; si le sujet d'une personne déjà chargée devient double, le job s'arrête sans rien effacer. Lecture : rôle `orilue_lecture` de chaque cluster, secret et règle réseau par source, un conteneur par source dans le CronJob. Vikunja : droits colonne par colonne. SparkyFitness : aucun droit sur les tables ni `bypassrls`, seulement l'exécution de deux fonctions `SECURITY DEFINER` du propriétaire (`orilue_lecture.seances()` : personne, date, durée ; `orilue_lecture.sujets_ambigus()` : sujets en double). La connexion aux deux bases est en `verify-full` : Orilue lit la seule propriété `ca.crt` du Secret de CA, relue toutes les heures (CNPG renouvelle la CA). Limite : le compte ESO lecteur de chaque namespace peut lire tout ce Secret, clé de la CA comprise ; Orilue non. Grist passe par `dlt` et un lot dédié.

## 2. Règles de lecture

Rôle source `orilue_src_miniflux` : `CONNECT`, `USAGE`, `SELECT` sur les seules colonnes projetées, aucun droit d'écriture ; il a son propre secret généré `pg-orilue--src` ; l'identité par personne arrive avec PLT-822. Aucune table de credentials ni de sessions : les mots de passe viennent de l'ESO, jamais de Git ni de Doppler. Egress Cilium limité au DNS et à PostgreSQL (`egressDeny` : API Kubernetes et `10.0.0.0/8`), entrée fermée. Chaque job porte `statement_timeout` 60 s et `lock_timeout` 10 s ; le SQL échoue fermé, une dérive de schéma arrête le job.

## 3. Lineage, correction, suppression, fraîcheur

Chaque ligne matérialisée porte `source_id` et `extracted_at` (`mart.source_freshness`). Le rejeu est idempotent : le job refait la fenêtre glissante de 90 jours dans une transaction (`DELETE` puis `INSERT`), donc une correction amont est reprise, une suppression amont disparaît ; hors fenêtre, les lignes sont gelées (pas de synchronisation incrémentale sans besoin démontré). Exceptions : une entrée gelée redatée en amont dans la fenêtre remplace sa copie gelée (PLT-1004) ; une entrée redatée en amont hors des 90 jours reste, avec sa nouvelle date (PLT-1181). SparkyFitness et Vikunja sont copiés en entier : corrections et suppressions (corbeille de Vikunja comprise) suivent. Chaque chargement retient l'identité de la source (`landing.source_state` : identifiant système du cluster et OID de la base) ; une source recréée arrête le job sans rien effacer (PLT-1181). Une tâche récurrente de Vikunja ne garde que sa dernière date de fin. Le SQL livré est exécuté sur un PostgreSQL 18 jetable avec des données fictives (`tests/harness/orilue-pipeline-pg-e2e-test.sh`, niveau CI).

Le mart `miniflux_daily.entries_90d` filtre lui aussi la fenêtre glissante `[now() - 90 jours, now()]` : les lignes anciennes conservées dans `landing` et les timestamps futurs ne gonflent pas l'indicateur.

## 4. Reprise, coût, portes

Base dans le cluster partagé : sauvegarde barman-cloud vers R2, restauration isolée selon `docs/operations/pg-shared-app-restore-drill.md` (NOT_TESTED). Coût par job : 70m CPU / 256Mi demandés, 3 CPU / 1Gi plafonnés (plafonds entiers : pas de CPU fractionnaire). Les CronJobs sont `suspend: true` : aucune donnée réelle avant PLT-822 (identité, propriété, serving) et PLT-823 (modèles dbt). Base `orilue`, rôle source SELECT, SQL rejouable : STATIC (`tests/harness/orilue-sql-first-contract-test.sh`, la CI). Extension `postgres_fdw`, serveur `miniflux`, mapping, rejeu sur source réelle : RUNTIME, à prouver après merge (PLT-822). Sauvegarde et restauration isolée : RUNTIME, `pg-shared-app-restore-drill.md`.

## 5. Contrat des sources

<!-- BEGIN CONTRAT SOURCES -->
```yaml
version: 1
sources:
  - {id: miniflux, owner: Paul, mode: fdw, freshness: daily, corrections: rejeu fenetre 90 j, deletions: relecture fenetre}
  - {id: sparkyfitness, owner: Paul, mode: sql, freshness: daily, corrections: copie complete, deletions: copie complete}
  - {id: vikunja, owner: Paul, mode: sql, freshness: daily, corrections: copie complete, deletions: copie complete}
  - {id: grist, owner: Paul, mode: dlt, freshness: weekly, corrections: lot dlt versionne, deletions: lot dlt versionne, alternative: API Grist + lot dlt dedie}
projections:
  - {source: miniflux, table: miniflux_entries, columns: [id, feed_id, published_at, title, url]}
grants:
  - {source: miniflux, role: orilue_src_miniflux, privileges: [CONNECT, USAGE, SELECT], write: false}
  - {source: sparkyfitness, role: orilue_lecture, privileges: [CONNECT, USAGE, EXECUTE], write: false}
  - {source: vikunja, role: orilue_lecture, privileges: [CONNECT, USAGE, SELECT], write: false}
```
<!-- FIN CONTRAT SOURCES -->
