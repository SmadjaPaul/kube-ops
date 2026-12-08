# Couverture statique des sauvegardes PVC (PLT-222)

Généré par `just backup-coverage-static` (`scripts/backup-coverage-static.py`). Ne pas éditer à la main.
Niveau de preuve : `STATIC`. Le rendu Git ne prouve ni un volume attaché, ni une sauvegarde `Completed` sur R2.

Règles : Velero couvre un PVC si un pod qui le monte est sélectionné par un Schedule actif (namespace, labels, `defaultVolumesToFsBackup`). Longhorn couvre un PVC Longhorn rattaché à un RecurringJob `backup` (labels source, sélecteur de StorageClass ou groupe `default`) et monté par un pod actif (`allowRecurringJobWhileVolumeDetached: false`). CNPG couvre un PVC de cluster si le WAL et une ScheduledBackup visent un ObjectStore R2. Un Cluster annoté `backup.smadja.dev/velero-crash-consistent` est crédité `Velero-crash` si un Schedule Velero FS couvre son namespace : couverture crash-consistent non prouvée par restauration, jamais comptée comme CNPG(R2).

- PVC déclarés : 71
- PVC couverts vers R2 : 63
- PVC irremplaçables non couverts : 0

| Namespace | PVC | StorageClass | Taille | Source | Couverture R2 | Écarts | Classe |
|---|---|---|---:|---|---|---|---|
| agentgateway | agentgateway-state | longhorn-fast | 1Gi | agentgateway | Velero(velero-daily-agentgateway) + Longhorn(persistent-offsite-backup) | - | USEFUL — SQLite gateway state, rebuildable from Git with effort |
| auth | authentik-postgresql-restored-1 | longhorn-fast | 40Gi | auth | CNPG(R2) | - | IRREPLACEABLE — Authentik identity database |
| auth | authentik-postgresql-restored-1-wal | longhorn-fast | 30Gi | auth | CNPG(R2) | - | IRREPLACEABLE — Authentik identity database WAL |
| databases | pg-shared-homelab-1 | longhorn-fast | 20Gi | database | CNPG(R2) | - | UNCLASSIFIED |
| databases | pg-shared-homelab-1-wal | longhorn-fast | 5Gi | database | CNPG(R2) | - | UNCLASSIFIED |
| e2e-lasuite | e2e-lasuite-docs-db-1 | longhorn-fast | 5Gi | optional | **aucune** | CNPG WAL=? base=? | UNCLASSIFIED |
| e2e-lasuite | e2e-lasuite-drive-db-1 | longhorn-fast | 5Gi | optional | **aucune** | CNPG WAL=? base=? | UNCLASSIFIED |
| e2e-lasuite | e2e-lasuite-yhub-db-1 | longhorn-fast | 5Gi | optional | **aucune** | CNPG WAL=? base=? | UNCLASSIFIED |
| fleet | data-fleet-mysql-fast-0 | longhorn-fast | 10Gi | fleet | Velero(velero-daily-fleet) + Longhorn(persistent-offsite-backup-default-group) | - | UNCLASSIFIED |
| gpt-researcher | gpt-researcher-logs | longhorn-fast | 5Gi | gpt-researcher | Longhorn(persistent-offsite-backup-default-group) | Velero: PVC label velero.io/exclude-from-backup | REBUILDABLE — Logs |
| gpt-researcher | gpt-researcher-my-docs | longhorn-fast | 10Gi | gpt-researcher | Velero(velero-daily-gpt-researcher) + Longhorn(persistent-offsite-backup-default-group) | - | USEFUL — User research documents |
| gpt-researcher | gpt-researcher-outputs | longhorn-fast | 10Gi | gpt-researcher | Velero(velero-daily-gpt-researcher) + Longhorn(persistent-offsite-backup-default-group) | - | USEFUL — Generated reports |
| hindsight-personal | hindsight-db-1 | longhorn-bulk | 10Gi | personal-hindsight | CNPG(R2) | - | IRREPLACEABLE — Agent memory database |
| hindsight-personal | hindsight-db-1-wal | longhorn-bulk | 5Gi | personal-hindsight | CNPG(R2) | - | IRREPLACEABLE — Agent memory database WAL |
| home-assistant | home-assistant-home-assistant-0 | longhorn-fast | 5Gi | hassio | Velero(velero-daily-home-assistant) + Longhorn(persistent-offsite-backup-default-group) | - | USEFUL — Home Assistant configuration and history |
| immich | immich-postgresql-1 | longhorn-fast | 15Gi | immich | CNPG(R2) | - | IRREPLACEABLE — Photo library metadata, albums, faces |
| immich | immich-postgresql-1-wal | longhorn-fast | 20Gi | immich | CNPG(R2) | - | IRREPLACEABLE — Photo library metadata WAL |
| immich | library-immich-server-0 | longhorn-bulk | 100Gi | immich | Velero(velero-daily-immich) + Longhorn(persistent-offsite-backup-default-group) | - | IRREPLACEABLE — Original photos and videos |
| immich | redis-data-immich-redis-master-0 | longhorn-fast | 1Gi | immich | Longhorn(immich-redis-offsite) | Velero: pod not selected by any Schedule | REBUILDABLE — Job queue cache |
| invoice-ninja | data-invoice-ninja-mysql-0 | longhorn-bulk | 10Gi | invoice-ninja | Velero(velero-daily-invoice-ninja) + Longhorn(persistent-offsite-backup-default-group) | - | IRREPLACEABLE — Invoices database |
| invoice-ninja | invoice-ninja-public | longhorn-bulk | 1Gi | invoice-ninja | Velero(velero-daily-invoice-ninja) + Longhorn(persistent-offsite-backup) | - | USEFUL — Public assets and logos |
| invoice-ninja | invoice-ninja-redis | longhorn-bulk | 1Gi | invoice-ninja | Velero(velero-daily-invoice-ninja) + Longhorn(persistent-offsite-backup-default-group) | - | REBUILDABLE — Cache and queues |
| invoice-ninja | invoice-ninja-storage | longhorn-bulk | 5Gi | invoice-ninja | Velero(velero-daily-invoice-ninja) + Longhorn(persistent-offsite-backup) | - | IRREPLACEABLE — Invoice PDFs and documents |
| karakeep | data-web-0 | longhorn-fast | 5Gi | karakeep | Velero(velero-daily-karakeep) + Longhorn(persistent-offsite-backup-default-group) | - | IRREPLACEABLE — Bookmarks and archived pages |
| karakeep | meilisearch-data-meilisearch-0 | longhorn-fast | 5Gi | karakeep | Longhorn(persistent-offsite-backup-default-group) | Velero: pod not selected by any Schedule | REBUILDABLE — Search index |
| librechat | librechat-librechat-images | longhorn-bulk | 10Gi | Application/personal-librechat | Velero(velero-daily-librechat) + Longhorn(persistent-offsite-backup-default-group) | - | USEFUL — User uploaded files |
| librechat | librechat-mongodb | longhorn-bulk | 10Gi | Application/personal-librechat | Velero(velero-daily-librechat) + Longhorn(persistent-offsite-backup-default-group) | - | USEFUL — Conversations and agent settings |
| matrix | matrix-mas-postgresql-fast-1 | longhorn-fast | 5Gi | matrix | CNPG(R2) | - | IRREPLACEABLE — Matrix identity (MAS) database |
| matrix | matrix-mas-postgresql-fast-1-wal | longhorn-fast | 5Gi | matrix | CNPG(R2) | - | IRREPLACEABLE — Matrix identity (MAS) database WAL |
| matrix | matrix-synapse-media-fast | longhorn-fast | 10Gi | matrix | Velero(velero-daily-matrix) + Longhorn(persistent-offsite-backup) | - | IRREPLACEABLE — Matrix uploaded media |
| matrix | matrix-synapse-postgresql-fast-1 | longhorn-fast | 10Gi | matrix | CNPG(R2) | - | IRREPLACEABLE — Matrix messages and rooms |
| matrix | matrix-synapse-postgresql-fast-1-wal | longhorn-fast | 5Gi | matrix | CNPG(R2) | - | IRREPLACEABLE — Matrix messages and rooms WAL |
| mealie | mealie-data | longhorn-fast | 5Gi | mealie | Velero(velero-daily-mealie) + Longhorn(persistent-offsite-backup-default-group) | - | IRREPLACEABLE — Family recipes |
| media | aiostreams-data | longhorn-fast | 4Gi | aiostreams | Velero(velero-daily-aiostreams) + Longhorn(persistent-offsite-backup-default-group) | - | USEFUL — AIOStreams user configurations (SQLite) |
| media | bookorbit-data | longhorn-fast | 10Gi | bookorbit | Velero(velero-daily-bookorbit) + Longhorn(persistent-offsite-backup-default-group) | - | USEFUL — BookOrbit app data (library index, settings) |
| media | bookorbit-postgresql-1 | longhorn-fast | 10Gi | bookorbit | CNPG(R2) | - | USEFUL — BookOrbit database (users, reading progress) |
| media | media-share | longhorn-bulk | 2Ti | media-shared | **aucune** | Velero: PVC label velero.io/exclude-from-backup; Longhorn: PVC source labels name no backup job | REBUILDABLE — Re-downloadable media (2Ti) |
| media | polyfin-cache | longhorn-fast | 20Gi | polyfin | **aucune** | Velero: pod not selected by any Schedule; Longhorn: PVC source labels name no backup job | REBUILDABLE — Polyfin source and artwork caches |
| media | polyfin-data | longhorn-fast | 20Gi | polyfin | Velero(velero-daily-polyfin) + Longhorn(persistent-offsite-backup) | - | USEFUL — Polyfin server configuration under /data, costly to rebuild by hand; users and watch state in polyfin-db (CNPG, PLT-602) |
| media | polyfin-db-1 | longhorn-fast | 5Gi | polyfin | CNPG(R2) | - | USEFUL — Polyfin database (R2 cutover PLT-227) |
| media | qbittorrent-mam-config | longhorn-fast | 2Gi | qbittorrent-mam | Velero(velero-daily-qbittorrent-mam) + Longhorn(persistent-offsite-backup-default-group) | - | UNCLASSIFIED |
| mqtt | data-mosquitto-0 | longhorn-fast | 1Gi | mqtt | Velero(velero-daily-mqtt) + Longhorn(persistent-offsite-backup-default-group) | - | REBUILDABLE — MQTT retained messages |
| music-assistant | music-assistant-data | longhorn-fast | 5Gi | music-assistant | Velero(velero-daily-music-assistant) + Longhorn(persistent-offsite-backup-default-group) | - | UNCLASSIFIED |
| ntfy | ntfy-data | longhorn-fast | 1Gi | ntfy | Velero(velero-daily-ntfy) + Longhorn(persistent-offsite-backup-default-group) | - | REBUILDABLE — Notification cache and users |
| open-connector | open-connector-data | longhorn-bulk | 2Gi | open-connector | Velero(velero-daily-open-connector) + Longhorn(persistent-offsite-backup-default-group) | - | USEFUL — Connector state |
| opencode | opencode-data-pvc | longhorn-fast | 5Gi | opencode | Velero(velero-daily-opencode) + Longhorn(persistent-offsite-backup-default-group) | - | USEFUL — Agent sessions |
| opencode | opencode-workspace-pvc | longhorn-fast | 10Gi | opencode | Velero(velero-daily-opencode) + Longhorn(persistent-offsite-backup-default-group) | - | REBUILDABLE — Git working copies |
| paperless | paperless-data | longhorn-fast | 5Gi | paperless | Velero(velero-daily-paperless) + Longhorn(persistent-offsite-backup-default-group) | - | IRREPLACEABLE — Document index and classifier |
| paperless | paperless-media | longhorn-fast | 20Gi | paperless | Velero(velero-daily-paperless) + Longhorn(persistent-offsite-backup-default-group) | - | IRREPLACEABLE — Original scanned documents |
| paperless | paperless-postgresql-1 | longhorn-fast | 10Gi | paperless | CNPG(R2) | - | IRREPLACEABLE — Document metadata database |
| pg-shared-oke-drill | pg-shared-offsite-1 | longhorn-fast | 10Gi | pg-shared-oke-drill | **aucune** | CNPG WAL=- base=none | UNCLASSIFIED |
| pg-shared-restore-drill | pg-shared-restore-1 | longhorn-fast | 20Gi | pg-shared-restore-drill | **aucune** | CNPG WAL=- base=none | UNCLASSIFIED |
| pinepods | pinepods-backups | longhorn-fast | 3Gi | pinepods | Longhorn(persistent-offsite-backup-default-group) | Velero: PVC label velero.io/exclude-from-backup | REBUILDABLE — Application export copies, DB on CNPG |
| pinepods | pinepods-db-1 | longhorn-fast | 60Gi | pinepods | CNPG(R2) | - | USEFUL — Podcast subscriptions and progress |
| pinepods | pinepods-downloads | longhorn-fast | 30Gi | pinepods | Longhorn(persistent-offsite-backup-default-group) | Velero: PVC label velero.io/exclude-from-backup | REBUILDABLE — Re-downloadable episodes |
| romm | romm-assets | longhorn-fast | 20Gi | romm | Velero(velero-daily-romm) + Longhorn(persistent-offsite-backup-default-group) | - | USEFUL — Saves, states and screenshots |
| romm | romm-library | longhorn-bulk | 100Gi | romm | Velero(velero-daily-romm) + Longhorn(persistent-offsite-backup-default-group) | - | USEFUL — ROM library, hard to rebuild |
| romm | romm-postgresql-1 | longhorn-fast | 10Gi | romm | CNPG(R2) | - | USEFUL — RomM metadata database |
| romm | romm-postgresql-1-wal | longhorn-fast | 5Gi | romm | CNPG(R2) | - | USEFUL — RomM metadata database WAL |
| romm | romm-redis-data | longhorn-fast | 2Gi | romm | Velero(velero-daily-romm) + Longhorn(persistent-offsite-backup-default-group) | - | REBUILDABLE — Cache |
| romm | romm-resources | longhorn-bulk | 20Gi | romm | Velero(velero-daily-romm) + Longhorn(persistent-offsite-backup-default-group) | - | REBUILDABLE — Scraped metadata and covers |
| rustical-pilot | rustical-data | longhorn-fast | 1Gi | rustical-pilot | **aucune** | Velero: no pod mounts it; Longhorn(persistent-offsite-backup-default-group) but no pod: detached | RETIRED — Previous pilot PVC, replaced by rustical-data-bulk, no pod |
| rustical-pilot | rustical-data-bulk | longhorn-bulk | 1Gi | rustical-pilot | Velero(velero-daily-rustical-pilot) + Longhorn(persistent-offsite-backup-default-group) | - | IRREPLACEABLE — Calendars and contacts (pilot, synthetic data today) |
| stirling-pdf | stirling-config | longhorn-fast | 2Gi | stirling-pdf | Velero(velero-daily-stirling-pdf) + Longhorn(persistent-offsite-backup-default-group) | - | REBUILDABLE — Tool configuration |
| sure | sure-postgresql-1 | longhorn-fast | 10Gi | sure | CNPG(R2) | - | IRREPLACEABLE — Personal finance database |
| sure | sure-storage | longhorn-fast | 5Gi | sure | Velero(velero-daily-sure) + Longhorn(persistent-offsite-backup) | - | IRREPLACEABLE — Finance attachments |
| trilium | trilium-data | longhorn-fast | 5Gi | trilium | Velero(velero-daily-trilium) + Longhorn(persistent-offsite-backup-default-group) | - | IRREPLACEABLE — Personal notes |
| trivy-system | data-trivy-server-0 | longhorn-fast | 5Gi | security | Longhorn(persistent-offsite-backup-default-group) | Velero: pod not selected by any Schedule | UNCLASSIFIED |
| vikunja | vikunja-files | longhorn-fast | 2Gi | vikunja | Velero(velero-daily-vikunja) + Longhorn(persistent-offsite-backup-default-group) | - | IRREPLACEABLE — Task attachments |
| vikunja | vikunja-postgresql-1 | longhorn-fast | 5Gi | vikunja | CNPG(R2) | - | IRREPLACEABLE — Tasks database |
| wellness | sparkyfitness-db-1 | longhorn-bulk | 5Gi | sparkyfitness | CNPG(R2) | - | IRREPLACEABLE — Sport and health data |

## Sources non rendues

- ApplicationSet/apps: generated apps not rendered
- ApplicationSet/factory-review: generated apps not rendered
- ApplicationSet/hermes-personal-tenants: generated apps not rendered
- ApplicationSet/infrastructure: generated apps not rendered
- ApplicationSet/previews: generated apps not rendered
- ApplicationSet/previews-guardrails: generated apps not rendered
- Application/infra-monitoring-alloy (namespace None): git-source chart not rendered; PVC inventory unknown; Velero Schedules on the namespace: none
- Application/infra-monitoring-blackbox (namespace None): git-source chart not rendered; PVC inventory unknown; Velero Schedules on the namespace: none
- Application/infra-monitoring-hubble (namespace None): git-source chart not rendered; PVC inventory unknown; Velero Schedules on the namespace: none
- Application/infra-monitoring-loki (namespace None): git-source chart not rendered; PVC inventory unknown; Velero Schedules on the namespace: none
- Application/infra-monitoring-prometheus-stack (namespace None): git-source chart not rendered; PVC inventory unknown; Velero Schedules on the namespace: none
- Application/infra-monitoring-proxmox-updates-backlog (namespace None): git-source chart not rendered; PVC inventory unknown; Velero Schedules on the namespace: none
- Application/infra-monitoring-scrape-targets (namespace None): git-source chart not rendered; PVC inventory unknown; Velero Schedules on the namespace: none
- Application/infra-monitoring-tempo (namespace None): git-source chart not rendered; PVC inventory unknown; Velero Schedules on the namespace: none
- Application/e2e-personal-docs (namespace e2e-lasuite): git-source chart not rendered; PVC inventory unknown; Velero Schedules on the namespace: none
- Application/e2e-personal-drive (namespace e2e-lasuite): git-source chart not rendered; PVC inventory unknown; Velero Schedules on the namespace: none
- Application/personal-sparkyfitness (namespace wellness): git-source chart not rendered; PVC inventory unknown; Velero Schedules on the namespace: velero-daily-sparkyfitness
