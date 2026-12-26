# Couverture statique des sauvegardes PVC (PLT-222)

Généré par `mise run backup-coverage-static` (`scripts/backup-coverage-static.py`). Ne pas éditer à la main.
Niveau de preuve : `STATIC`. Le rendu Git ne prouve ni un volume attaché, ni une sauvegarde `Completed` sur R2.

Règles : Velero couvre un PVC si un pod qui le monte est sélectionné par un Schedule actif (namespace, labels, `defaultVolumesToFsBackup`). Longhorn couvre un PVC Longhorn rattaché à un RecurringJob `backup` (labels source, sélecteur de StorageClass ou groupe `default`) et monté par un pod actif (`allowRecurringJobWhileVolumeDetached: false`). CNPG couvre un PVC de cluster si le WAL et une ScheduledBackup visent un ObjectStore R2. Un Cluster annoté `backup.smadja.dev/velero-crash-consistent` est crédité `Velero-crash` si un Schedule Velero FS couvre son namespace : couverture crash-consistent non prouvée par restauration, jamais comptée comme CNPG(R2).

- PVC déclarés : 87
- PVC couverts vers R2 : 51
- PVC irremplaçables non couverts : 4

| Namespace | PVC | StorageClass | Taille | Source | Couverture R2 | Écarts | Classe |
|---|---|---|---:|---|---|---|---|
| agentgateway | agentgateway-state | longhorn-fast | 1Gi | agentgateway | Velero(velero-daily-agentgateway) + Longhorn(persistent-offsite-backup) | - | USEFUL — SQLite gateway state, rebuildable from Git with effort |
| arc-runners | homelab-infra-ci-tf-plugin-cache | longhorn-fast | 10Gi | github-actions-arc-homelab-infra | **aucune** | Velero: no pod mounts it; Longhorn: no default-group backup job | REBUILDABLE — OpenTofu provider cache for CI, refilled by the next job (PLT-881) |
| atelier-video | atelier-video-donnees | longhorn-bulk | 20Gi | atelier-video | Velero(velero-daily-atelier-video) + Longhorn(persistent-offsite-backup) | - | USEFUL — SQLite database, source videos and renders; consistent DB copy by Velero pre-hook; cluster restore not proven |
| atelier-video | atelier-video-modeles | longhorn-fast | 2Gi | atelier-video | **aucune** | Velero: pod not selected by any Schedule; Longhorn: no default-group backup job | REBUILDABLE — Transcription model, downloaded again with a pinned SHA-256 |
| auth | authentik-postgresql-restored-1 | longhorn-fast | 40Gi | auth | CNPG(R2) | - | IRREPLACEABLE — Authentik identity database |
| auth | authentik-postgresql-restored-1-wal | longhorn-fast | 30Gi | auth | CNPG(R2) | - | IRREPLACEABLE — Authentik identity database WAL |
| changedetection | changedetection-data | longhorn-fast | 2Gi | changedetection | Velero(velero-daily-changedetection) + Longhorn(persistent-offsite-backup) | - | USEFUL — Watched pages and their change history, costly to rebuild |
| databases | pg-shared-homelab-1 | longhorn-fast | 20Gi | database | CNPG(R2) | - | USEFUL — Shared database (Optio, Miniflux) |
| databases | pg-shared-homelab-1-wal | longhorn-fast | 5Gi | database | CNPG(R2) | - | USEFUL — Shared database WAL |
| e2e-lasuite | e2e-lasuite-docs-db-1 | longhorn-fast | 5Gi | optional | **aucune** | CNPG WAL=? base=? | DRILL — End-to-end test database |
| e2e-lasuite | e2e-lasuite-drive-db-1 | longhorn-fast | 5Gi | optional | **aucune** | CNPG WAL=? base=? | DRILL — End-to-end test database |
| e2e-lasuite | e2e-lasuite-yhub-db-1 | longhorn-fast | 5Gi | optional | **aucune** | CNPG WAL=? base=? | DRILL — End-to-end test database |
| fleet | data-fleet-mysql-fast-0 | longhorn-fast | 10Gi | fleet | Velero(velero-daily-fleet) + Longhorn(persistent-offsite-backup-default-group) | - | USEFUL — Fleet device inventory |
| gpt-researcher | gpt-researcher-logs | longhorn-fast | 5Gi | gpt-researcher | **aucune** | Velero: PVC label velero.io/exclude-from-backup; Longhorn: no default-group backup job | REBUILDABLE — Logs |
| gpt-researcher | gpt-researcher-my-docs | longhorn-fast | 10Gi | gpt-researcher | Velero(velero-daily-gpt-researcher) + Longhorn(persistent-offsite-backup-default-group) | - | USEFUL — User research documents |
| gpt-researcher | gpt-researcher-outputs | longhorn-fast | 10Gi | gpt-researcher | Velero(velero-daily-gpt-researcher) + Longhorn(persistent-offsite-backup-default-group) | - | USEFUL — Generated reports |
| grist | grist-data | longhorn-fast | 10Gi | grist | Velero(velero-daily-grist) + Longhorn(persistent-offsite-backup) | - | IRREPLACEABLE — Documents personnels Grist (SQLite dans /persist/docs) et base d'instance, non reconstruibles |
| headwind-mdm | headwind-mdm-data | longhorn-fast | 2Gi | headwind-mdm | Velero(velero-daily-headwind-mdm) + Longhorn(persistent-offsite-backup-default-group) | - | USEFUL — MDM agent APKs and plugin files; database in pg-shared-homelab |
| hermes-engineering | hermes-data | longhorn-fast | 5Gi | Application/hermes-engineering | **aucune** | Velero: workload replicas=0; Longhorn(persistent-offsite-backup) only while attached; workload replicas=0 | UNCLASSIFIED |
| hindsight-personal | hindsight-db-1 | longhorn-bulk | 10Gi | personal-hindsight | CNPG(R2) | - | IRREPLACEABLE — Agent memory database |
| hindsight-personal | hindsight-db-1-wal | longhorn-bulk | 5Gi | personal-hindsight | CNPG(R2) | - | IRREPLACEABLE — Agent memory database WAL |
| home-assistant | home-assistant-home-assistant-0 | longhorn-fast | 5Gi | hassio | Velero(velero-daily-home-assistant) + Longhorn(persistent-offsite-backup-default-group) | - | USEFUL — Home Assistant configuration and history |
| immich | immich-postgresql-1 | longhorn-fast | 15Gi | immich | CNPG(R2) | - | IRREPLACEABLE — Photo library metadata, albums, faces |
| immich | immich-postgresql-1-wal | longhorn-fast | 20Gi | immich | CNPG(R2) | - | IRREPLACEABLE — Photo library metadata WAL |
| immich | library-immich-server-0 | longhorn-bulk | 100Gi | immich | Velero(velero-daily-immich) + restic(immich-restic-backup) + Longhorn(persistent-offsite-backup-default-group) | - | IRREPLACEABLE — Original photos and videos |
| immich | redis-data-immich-redis-master-0 | longhorn-fast | 1Gi | immich | **aucune** | Velero: pod not selected by any Schedule; Longhorn: PVC source labels name no backup job | REBUILDABLE — Job queue cache |
| invoice-ninja | data-invoice-ninja-mysql-0 | longhorn-bulk | 10Gi | invoice-ninja | **aucune** | Velero: workload replicas=0; Longhorn(persistent-offsite-backup-default-group) only while attached; workload replicas=0 | IRREPLACEABLE — Invoices database (app retired 2026-12-08, no new backup, accepted by D-2026-12-08-08; daily Velero backups expire after 336h; final backup invoice-ninja-final-20261208 expires 2027-12-08, volume restore NOT_TESTED; PVC kept until owner mandate) |
| invoice-ninja | invoice-ninja-public | longhorn-bulk | 1Gi | invoice-ninja | **aucune** | Velero: workload replicas=0; Longhorn(persistent-offsite-backup) only while attached; workload replicas=0 | USEFUL — Public assets and logos (app retired 2026-12-08, no new backup, accepted by D-2026-12-08-08; daily Velero backups expire after 336h; final backup invoice-ninja-final-20261208 expires 2027-12-08, volume restore NOT_TESTED; PVC kept until owner mandate) |
| invoice-ninja | invoice-ninja-redis | longhorn-bulk | 1Gi | invoice-ninja | **aucune** | Velero: workload replicas=0; Longhorn: no default-group backup job; workload replicas=0 | REBUILDABLE — Cache and queues (app retired 2026-12-08, no new backup, accepted by D-2026-12-08-08; daily Velero backups expire after 336h; final backup invoice-ninja-final-20261208 expires 2027-12-08, volume restore NOT_TESTED; PVC kept until owner mandate) |
| invoice-ninja | invoice-ninja-storage | longhorn-bulk | 5Gi | invoice-ninja | **aucune** | Velero: pod not selected by any Schedule; Longhorn(persistent-offsite-backup) only while attached; workload replicas=0 | IRREPLACEABLE — Invoice PDFs and documents (app retired 2026-12-08, no new backup, accepted by D-2026-12-08-08; daily Velero backups expire after 336h; final backup invoice-ninja-final-20261208 expires 2027-12-08, volume restore NOT_TESTED; PVC kept until owner mandate) |
| karakeep | data-web-0 | longhorn-fast | 5Gi | karakeep | Velero(velero-daily-karakeep) + Longhorn(persistent-offsite-backup-default-group) | - | IRREPLACEABLE — Bookmarks and archived pages |
| karakeep | meilisearch-data-meilisearch-0 | longhorn-fast | 5Gi | karakeep | **aucune** | Velero: pod not selected by any Schedule; Longhorn: no default-group backup job | REBUILDABLE — Search index |
| lasuite | lasuite-docs-db-1 | longhorn-fast | 5Gi | lasuite | **aucune** | CNPG WAL=R2 base=none | PLANNED — Not deployed: classify and select before go-live |
| lasuite | lasuite-drive-db-1 | longhorn-fast | 5Gi | lasuite | **aucune** | CNPG WAL=R2 base=none | PLANNED — Not deployed: classify and select before go-live |
| lasuite | lasuite-yhub-db-1 | longhorn-fast | 5Gi | lasuite | **aucune** | CNPG WAL=R2 base=none | PLANNED — Not deployed: classify and select before go-live |
| librechat | librechat-librechat-images | longhorn-bulk | 10Gi | Application/personal-librechat | **aucune** | Velero: workload replicas=0; Longhorn: no default-group backup job; workload replicas=0 | USEFUL — User uploaded files |
| librechat | librechat-mongodb | longhorn-fast | 10Gi | Application/personal-librechat | **aucune** | Velero: workload replicas=0; Longhorn: no default-group backup job; workload replicas=0 | USEFUL — Conversations and agent settings |
| matrix | matrix-mas-postgresql-fast-1 | longhorn-fast | 5Gi | matrix | CNPG(R2) | - | IRREPLACEABLE — Matrix identity (MAS) database |
| matrix | matrix-mas-postgresql-fast-1-wal | longhorn-fast | 5Gi | matrix | CNPG(R2) | - | IRREPLACEABLE — Matrix identity (MAS) database WAL |
| matrix | matrix-synapse-media-fast | longhorn-fast | 10Gi | matrix | Velero(velero-daily-matrix) + Longhorn(persistent-offsite-backup) | - | IRREPLACEABLE — Matrix uploaded media |
| matrix | matrix-synapse-postgresql-fast-1 | longhorn-fast | 10Gi | matrix | CNPG(R2) | - | IRREPLACEABLE — Matrix messages and rooms |
| matrix | matrix-synapse-postgresql-fast-1-wal | longhorn-fast | 5Gi | matrix | CNPG(R2) | - | IRREPLACEABLE — Matrix messages and rooms WAL |
| mealie | mealie-data | longhorn-fast | 5Gi | mealie | Velero(velero-daily-mealie) + Longhorn(persistent-offsite-backup-default-group) | - | IRREPLACEABLE — Family recipes |
| media | aiostreams-data | longhorn-fast | 4Gi | aiostreams | Velero(velero-daily-aiostreams) + Longhorn(persistent-offsite-backup-default-group) | - | USEFUL — AIOStreams user configurations (SQLite) |
| media | bookorbit-data | longhorn-fast | 10Gi | bookorbit | **aucune** | Velero: pod not selected by any Schedule; Longhorn: PVC source labels name no backup job | REBUILDABLE — BookOrbit app data, never backed up (owner decision, PLT-1099) |
| media | bookorbit-postgresql-1 | longhorn-fast | 10Gi | bookorbit | **aucune** | CNPG WAL=- base=none | REBUILDABLE — BookOrbit database (users, reading progress), never backed up (owner decision, PLT-1099) |
| media | media-share | longhorn-bulk | 2Ti | media-shared | **aucune** | Velero: PVC label velero.io/exclude-from-backup; Longhorn: PVC source labels name no backup job | REBUILDABLE — Re-downloadable media (2Ti) |
| media | polyfin-cache | longhorn-fast | 20Gi | polyfin | **aucune** | Velero: pod not selected by any Schedule; Longhorn: PVC source labels name no backup job | REBUILDABLE — Polyfin source and artwork caches |
| media | polyfin-data | longhorn-fast | 20Gi | polyfin | **aucune** | Velero: pod not selected by any Schedule; Longhorn: PVC source labels name no backup job | REBUILDABLE — Polyfin files under /data, never backed up (owner decision, PLT-1099) |
| media | polyfin-db-1 | longhorn-fast | 5Gi | polyfin | **aucune** | CNPG WAL=- base=none | REBUILDABLE — Polyfin database (users, watch state, settings), never backed up (owner decision, PLT-1099) |
| media | qbittorrent-mam-config | longhorn-fast | 2Gi | qbittorrent-mam | Velero(velero-daily-qbittorrent-mam) + Longhorn(persistent-offsite-backup-default-group) | - | USEFUL — Client configuration |
| mqtt | data-mosquitto-0 | longhorn-fast | 1Gi | mqtt | **aucune** | Velero: pod not selected by any Schedule; Longhorn: no default-group backup job | REBUILDABLE — MQTT retained messages |
| music-assistant | music-assistant-data | longhorn-fast | 5Gi | music-assistant | Velero(velero-daily-music-assistant) + Longhorn(persistent-offsite-backup-default-group) | - | USEFUL — Music Assistant configuration |
| ntfy | ntfy-data | longhorn-fast | 1Gi | ntfy | Velero(velero-daily-ntfy) | Longhorn: no default-group backup job | REBUILDABLE — Notification cache and users |
| open-connector | open-connector-data | longhorn-bulk | 2Gi | open-connector | Velero(velero-daily-open-connector) + Longhorn(persistent-offsite-backup-default-group) | - | USEFUL — Connector state |
| opencloud | opencloud-data | longhorn-bulk | 400Gi | opencloud | restic(opencloud-restic-backup) + Longhorn(persistent-offsite-backup-default-group) | Velero: pod not selected by any Schedule | IRREPLACEABLE — Family files, shares and accounts; nightly restic with the service stopped, restore proof required before real data |
| opencloud-essai | opencloud-data | longhorn-bulk-scratch | 5Gi | opencloud-essai | **aucune** | Velero: pod not selected by any Schedule; Longhorn: no default-group backup job | DRILL — Disposable trial data |
| opencode | opencode-data-pvc | longhorn-fast | 5Gi | opencode | Velero(velero-daily-opencode) + Longhorn(persistent-offsite-backup-default-group) | - | USEFUL — Agent sessions |
| opencode | opencode-workspace-pvc | longhorn-fast | 10Gi | opencode | Velero(velero-daily-opencode) | Longhorn: no default-group backup job | REBUILDABLE — Git working copies |
| paperless | paperless-data | longhorn-fast | 5Gi | paperless | Velero(velero-daily-paperless) + restic(paperless-restic-backup) + Longhorn(persistent-offsite-backup-default-group) | - | IRREPLACEABLE — Document index and classifier |
| paperless | paperless-media | longhorn-fast | 20Gi | paperless | Velero(velero-daily-paperless) + restic(paperless-restic-backup) + Longhorn(persistent-offsite-backup-default-group) | - | IRREPLACEABLE — Original scanned documents |
| paperless | paperless-postgresql-1 | longhorn-fast | 10Gi | paperless | CNPG(R2) | - | IRREPLACEABLE — Document metadata database |
| pinepods | pinepods-backups | longhorn-fast | 3Gi | pinepods | **aucune** | Velero: PVC label velero.io/exclude-from-backup; Longhorn: no default-group backup job | REBUILDABLE — Application export copies, DB on CNPG |
| pinepods | pinepods-db-1 | longhorn-fast | 60Gi | pinepods | CNPG(R2) | - | USEFUL — Podcast subscriptions and progress |
| pinepods | pinepods-downloads | longhorn-fast | 30Gi | pinepods | **aucune** | Velero: PVC label velero.io/exclude-from-backup; Longhorn: no default-group backup job | REBUILDABLE — Re-downloadable episodes |
| postmill | postmill-uploads | longhorn-fast | 10Gi | postmill | Velero(velero-daily-postmill) + Longhorn(persistent-offsite-backup) | - | USEFUL — Media uploaded to Postmill before the move to R2; this volume keeps its backup |
| postmill | postmill-valkey | longhorn-fast | 2Gi | postmill | Velero(velero-daily-postmill) + Longhorn(persistent-offsite-backup) | - | USEFUL — Inngest queue with scheduled posts |
| postmill-restore-drill | postmill-restore-1 | longhorn-drill | 20Gi | postmill-restore-drill | **aucune** | CNPG WAL=- base=none | DRILL — Restore proof copy |
| rakazo | rakazo-data | longhorn-fast | 30Gi | rakazo | Velero(velero-daily-rakazo) + Longhorn(persistent-offsite-backup-default-group) | - | IRREPLACEABLE — Memoire et fichiers de l agent Rakazo (PLT-985) |
| romm | romm-assets | longhorn-fast | 20Gi | romm | Velero(velero-daily-romm) + Longhorn(persistent-offsite-backup-default-group) | - | USEFUL — Saves, states and screenshots |
| romm | romm-library | longhorn-bulk | 100Gi | romm | Velero(velero-daily-romm) + Longhorn(persistent-offsite-backup-default-group) | - | USEFUL — ROM library, hard to rebuild |
| romm | romm-postgresql-1 | longhorn-fast | 10Gi | romm | CNPG(R2) | - | USEFUL — RomM metadata database |
| romm | romm-postgresql-1-wal | longhorn-fast | 5Gi | romm | CNPG(R2) | - | USEFUL — RomM metadata database WAL |
| romm | romm-redis-data | longhorn-fast | 2Gi | romm | **aucune** | Velero: pod not selected by any Schedule; Longhorn: no default-group backup job | REBUILDABLE — Cache |
| romm | romm-resources | longhorn-bulk | 20Gi | romm | **aucune** | Velero: pod not selected by any Schedule; Longhorn: no default-group backup job | REBUILDABLE — Scraped metadata and covers |
| rustical-pilot | rustical-data | longhorn-fast | 1Gi | rustical-pilot | **aucune** | Velero: no pod mounts it; Longhorn: no default-group backup job | RETIRED — Previous pilot PVC, replaced by rustical-data-bulk, no pod |
| rustical-pilot | rustical-data-bulk | longhorn-bulk | 1Gi | rustical-pilot | Velero(velero-daily-rustical-pilot) + Longhorn(persistent-offsite-backup-default-group) | - | IRREPLACEABLE — Calendars and contacts (pilot, synthetic data today) |
| silverbullet | silverbullet-data | longhorn-fast | 5Gi | silverbullet | Velero(velero-daily-silverbullet) + Longhorn(persistent-offsite-backup-default-group) | - | IRREPLACEABLE — Personal and agent Markdown notes |
| stirling-pdf | stirling-config | longhorn-fast | 2Gi | stirling-pdf | **aucune** | Velero: pod not selected by any Schedule; Longhorn: no default-group backup job | REBUILDABLE — Tool configuration |
| sure | sure-postgresql-1 | longhorn-fast | 10Gi | sure | CNPG(R2) | - | IRREPLACEABLE — Personal finance database |
| sure | sure-storage | longhorn-fast | 5Gi | sure | Velero(velero-daily-sure) + Longhorn(persistent-offsite-backup) | - | IRREPLACEABLE — Finance attachments |
| trek | trek-data | longhorn-fast | 5Gi | trek | Velero(velero-daily-trek) + Longhorn(persistent-offsite-backup-default-group) | - | IRREPLACEABLE — Family trips, bookings and uploaded files (SQLite) |
| trilium | trilium-data | longhorn-fast | 5Gi | trilium | Velero(velero-daily-trilium) + Longhorn(persistent-offsite-backup-default-group) | - | IRREPLACEABLE — Personal notes |
| trivy-system | data-trivy-server-0 | longhorn-fast | 5Gi | security | **aucune** | Velero: pod not selected by any Schedule; Longhorn: no default-group backup job | REBUILDABLE — Vulnerability database |
| vikunja | vikunja-files | longhorn-fast | 2Gi | vikunja | **aucune** | Velero: workload replicas=0; Longhorn(persistent-offsite-backup-default-group) only while attached; workload replicas=0 | IRREPLACEABLE — Task attachments |
| vikunja | vikunja-postgresql-1 | longhorn-fast | 5Gi | vikunja | **aucune** | CNPG WAL=R2 base=none | IRREPLACEABLE — Tasks database |
| wellness | sparkyfitness-db-2 | longhorn-fast | 5Gi | sparkyfitness | CNPG(R2) | - | IRREPLACEABLE — Sport and health data |

## Sources non rendues

- ApplicationSet/apps: generated apps not rendered
- ApplicationSet/factory-review: generated apps not rendered
- ApplicationSet/hermes-personal-tenants: generated apps not rendered
- ApplicationSet/infrastructure: generated apps not rendered
- ApplicationSet/previews: generated apps not rendered
- ApplicationSet/previews-guardrails: generated apps not rendered
- Application/infra-monitoring-alloy (namespace None): git-source chart not rendered; PVC inventory unknown; Velero Schedules on the namespace: none
- Application/infra-monitoring-blackbox (namespace None): git-source chart not rendered; PVC inventory unknown; Velero Schedules on the namespace: none
- Application/infra-monitoring-factory-dora (namespace None): git-source chart not rendered; PVC inventory unknown; Velero Schedules on the namespace: none
- Application/infra-monitoring-hubble (namespace None): git-source chart not rendered; PVC inventory unknown; Velero Schedules on the namespace: none
- Application/infra-monitoring-loki (namespace None): git-source chart not rendered; PVC inventory unknown; Velero Schedules on the namespace: none
- Application/infra-monitoring-prometheus-stack (namespace None): git-source chart not rendered; PVC inventory unknown; Velero Schedules on the namespace: none
- Application/infra-monitoring-proxmox-updates-backlog (namespace None): git-source chart not rendered; PVC inventory unknown; Velero Schedules on the namespace: none
- Application/infra-monitoring-scrape-targets (namespace None): git-source chart not rendered; PVC inventory unknown; Velero Schedules on the namespace: none
- Application/infra-monitoring-tempo (namespace None): git-source chart not rendered; PVC inventory unknown; Velero Schedules on the namespace: none
- Application/personal-docs (namespace lasuite): git-source chart not rendered; PVC inventory unknown; Velero Schedules on the namespace: none
- Application/personal-drive (namespace lasuite): git-source chart not rendered; PVC inventory unknown; Velero Schedules on the namespace: none
- Application/e2e-personal-docs (namespace e2e-lasuite): git-source chart not rendered; PVC inventory unknown; Velero Schedules on the namespace: none
- Application/e2e-personal-drive (namespace e2e-lasuite): git-source chart not rendered; PVC inventory unknown; Velero Schedules on the namespace: none
- Application/personal-sparkyfitness (namespace wellness): git-source chart not rendered; PVC inventory unknown; Velero Schedules on the namespace: velero-daily-sparkyfitness
