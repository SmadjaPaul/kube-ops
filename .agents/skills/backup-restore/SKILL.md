---
name: backup-restore
description: Audit and repair Velero/Kopia and CNPG/Barman coverage for stateful workloads.
---

# Backup and restore

Run `mise run backup-audit` first. Which mechanism and how to prove it: `docs/golden-paths/sauvegarde.md`.
Contract: application PVC state -> Velero/Kopia; PostgreSQL -> CNPG Barman WAL + ScheduledBackup + ObjectStore; Longhorn is not backup.
A successful backup is not restore proof. Never delete or reinitialize a PVC during diagnosis. Data and backup deletion follows AGENTS.md Safety.
