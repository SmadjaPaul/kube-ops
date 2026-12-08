# ADR — Orilue, fondation SQL-first (PLT-821)

Statut : accepté. Date : 2026-12-08. Cible : cluster `homelab`, base `orilue` de `pg-shared-homelab`.

## 1. PostgreSQL d'abord

Orilue lit les bases applicatives déjà hébergées par `postgres_fdw` quand SQL les expose, et n'emploie `dlt` que pour ce que SQL ne sait pas faire (API, fichiers, export non exploitable) : un collecteur devant SQL serait redondant, DuckDB reste ponctuel. DuckLake/S3 analytique, Kafka, Airflow et Dagster sont différés jusqu'à besoin démontré ; l'historique reste dans PostgreSQL.
Miniflux est exploitable en SQL (`fdw`) : `entries(id, feed_id, published_at, title, url)`. SparkyFitness et Grist ne le sont pas (schéma instable, API d'écriture) : ils passent par `dlt` et un lot dédié, sans forcer FDW.

## 2. Règles de lecture

Rôle source `orilue_src_miniflux` : `CONNECT`, `USAGE`, `SELECT` sur les seules tables projetées, aucun droit d'écriture ; il partage le secret généré `pg-orilue` avec la base analytique (mêmes identifiants, droits distincts), l'identité par personne arrive avec PLT-822. Aucune table de credentials ni de sessions : les mots de passe viennent de l'ESO, jamais de Git ni de Doppler. Egress Cilium limité au DNS et à PostgreSQL, entrée fermée. Chaque job porte `statement_timeout` 60 s et `lock_timeout` 10 s ; le SQL échoue fermé, une dérive de schéma arrête le job.

## 3. Lineage, correction, suppression, fraîcheur

Chaque ligne matérialisée porte `source_id` et `extracted_at` (`mart.source_freshness`). Le rejeu est idempotent : le job refait la fenêtre glissante de 90 jours dans une transaction (`DELETE` puis `INSERT`), donc une correction amont est reprise, une suppression amont disparaît ; hors fenêtre, les lignes sont gelées (pas de synchronisation incrémentale sans besoin démontré).

## 4. Reprise, coût, portes

Base dans le cluster partagé : sauvegarde barman-cloud vers R2, restauration isolée selon `docs/operations/pg-shared-app-restore-drill.md` (NOT_TESTED). Coût par job : 50m CPU / 128Mi demandés, 1 CPU / 512Mi plafonnés (plafond entier : pas de CPU fractionnaire). Les CronJobs sont `suspend: true` : aucune donnée réelle avant PLT-822 (identité, propriété, serving) et PLT-823 (modèles dbt).

## 5. Contrat des sources

Contrôlé par `tests/harness/orilue-sql-first-contract-test.sh`.

<!-- BEGIN CONTRAT SOURCES -->
```yaml
version: 1
sources:
  - {id: miniflux, owner: Paul, mode: fdw, freshness: daily, corrections: rejeu fenetre 90 j, deletions: relecture fenetre}
  - {id: sparkyfitness, owner: Paul, mode: dlt, freshness: daily, corrections: lot dlt versionne, deletions: lot dlt versionne, alternative: API JSON + dlt}
  - {id: grist, owner: Paul, mode: dlt, freshness: weekly, corrections: lot dlt versionne, deletions: lot dlt versionne, alternative: API Grist + lot dlt dedie}
projections:
  - {source: miniflux, table: miniflux_entries, columns: [id, feed_id, published_at, title, url]}
grants:
  - {source: miniflux, role: orilue_src_miniflux, privileges: [CONNECT, USAGE, SELECT], write: false}
```
<!-- FIN CONTRAT SOURCES -->

## 6. Cible et preuve

Base `orilue`, rôle source SELECT, SQL rejouable : STATIC (ce test, la CI). Extension `postgres_fdw`, serveur `miniflux`, mapping, rejeu sur source réelle : RUNTIME, à prouver après merge (PLT-822). Sauvegarde et restauration isolée : RUNTIME, `pg-shared-app-restore-drill.md`.

## 7. Reste

PLT-822, PLT-823, PLT-825 : fixture dlt, premier build dbt et preuves RUNTIME restent à produire. `dlt`, `dbt` et PostgreSQL ne sont pas dans le pod : aucun RUNTIME n'est revendiqué ici.
