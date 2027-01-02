# Inventaire des clusters CNPG et règle de création (PLT-267)

Règle (D-2026-11-13-02, jalon J4 Atlas ; texte dans `homelab-infra/docs/decisions.md`) : toute nouvelle base PostgreSQL va dans un cluster CNPG partagé (`pg-shared`). Quatre exceptions écrites au maximum : Authentik, Immich, Matrix, Factory (retirée, PLT-478 : plus aucun cluster). Une 5e exception exige une décision de Paul.

La garde `tests/harness/cnpg-cluster-allowlist-test.sh` (lancée par `mise run check`) refuse tout `Cluster` `postgresql.cnpg.io` absent de la table ci-dessous. Ajouter une ligne ici n'est donc pas un contournement : une ligne `à consolider` ou `partagé` créée après le 13/11/2026 est refusée en revue. Seule une ligne d'exception existante peut couvrir un cluster supplémentaire de la même application.

La consolidation se fait au fil de l'eau, une base à la fois, avec restauration prouvée (PLT-221) avant de retirer l'ancien cluster. Aucune migration de masse (PLT-169).

| Cluster | Application | Statut | Cible de consolidation |
| --- | --- | --- | --- |
| `pg-shared` | cluster partagé (Oracle, OKE) | partagé | cible |
| `pg-shared-homelab` | cluster partagé (homelab, PLT-375 ; décision option C du 16/11/2026, D-2026-11-16-09 dans homelab-infra/docs/decisions.md ; nom distinct du `pg-shared` d'OKE ; dump logique quotidien par base vers R2 `homelab-backup-pgdump`, CronJob `pg-shared-homelab-dump`) | partagé | cible |
| `authentik-postgresql-restored` | Authentik | exception (identité, D-02) | aucune |
| `immich-postgresql` | Immich | exception (données photo irremplaçables, restauration dédiée) | aucune |
| `matrix-synapse-postgresql-fast` | Matrix | exception (identité, D-02) | aucune |
| `matrix-mas-postgresql-fast` | Matrix | exception (identité, D-02) | aucune |
| `vaultwarden-db` | Vaultwarden | exception (coffre de mots de passe, restauration dédiée ; accord de Paul requis à la fusion, PRD-231) | aucune |
| `simplelogin-db` | SimpleLogin | exception (alias e-mail sur OKE, restauration dédiée hors du homelab ; accord de Paul requis à la fusion, PRD-236) | aucune |
| `paperless-postgresql` | Paperless | à consolider | `pg-shared` |
| `sure-postgresql` | Sure | à consolider | `pg-shared` |
| `vikunja-postgresql` | Vikunja | à consolider | `pg-shared` |
| `romm-postgresql` | RomM | à consolider | `pg-shared` |
| `bookorbit-postgresql` | BookOrbit | à consolider | `pg-shared` |
| `polyfin-db` | Polyfin | à consolider | `pg-shared` |
| `pinepods-db` | PinePods | à consolider | `pg-shared` |
| `hindsight-db` | Hindsight | à consolider | `pg-shared` |
| `hindsight-db-restore` | Hindsight (restauration) | à consolider | retrait après restauration |
| `hindsight-db-offsite` | Hindsight (drill de restauration hors Oracle, PLT-301) | à consolider | retrait après le drill |
| `pg-shared-offsite` | `pg-shared` (drill de restauration hors Oracle, PLT-190) | à consolider | retrait après le drill |
| `pg-shared-restore` | `pg-shared-homelab` (restauration isolée Optio) | drill temporaire | retrait après le drill |
| `orilue-restore` | `pg-shared-homelab` (restauration isolée d'`orilue`, PLT-1018, préparée, non activée) | drill temporaire | retrait après le drill |
| `postmill-restore` | `pg-shared-homelab` (essai de restauration de `postmill` et `postmillinngest`, PLT-1088) | drill temporaire | retrait après le drill |
| `authentik-restore` | Authentik (restauration isolée, drill) | drill temporaire | retrait après le drill |
| `simplelogin-restore` | SimpleLogin (restauration isolée, drill, PRD-236) | drill temporaire | retrait après le drill |
| `bookorbit-restore` | BookOrbit (restauration isolée, drill) | drill temporaire | retrait après le drill |
| `vaultwarden-restore` | Vaultwarden (restauration isolée, drill, PRD-231) | drill temporaire | retrait après le drill |
| `synapse-restore` | Matrix Synapse (restauration isolée, drill) | drill temporaire | retrait après le drill |
| `mas-restore` | Matrix MAS (restauration isolée, drill) | drill temporaire | retrait après le drill |
| `sparkyfitness-db` | SparkyFitness | à consolider | `pg-shared` |
