# Longhorn off-site protection for retained PVCs

Status: the target is reconciled and the first restore proofs are recorded in
`dr-restore-evidence-2026-10-20.json`. The four original retained PVCs remain
covered by the existing policy. Immich Redis now has an explicit recurring
backup assignment; the two Mastra workspace PVCs are deliberately protected
by traceable one-off qualification backups until their dynamic lifecycle has a
safe owner-aware scheduling mechanism.

## Native capability and target

The installed Longhorn chart is 1.12.1. Its native `defaultBackupStore`
configuration (rendered into the `longhorn-default-resource` ConfigMap, which
longhorn-manager applies to `BackupTarget/default` at start and on change)
supports an S3-compatible target, a credential Secret and a poll interval.

Since PLT-222 (decision PLT-219) the single backup target is Cloudflare R2:
bucket `homelab-backup-longhorn`, `s3://homelab-backup-longhorn@auto/`, with
the Secret `longhorn-r2-credentials`. ESO builds it in `longhorn-system` from
the Doppler keys `R2_LONGHORN_WRITER_ACCESS_KEY_ID`,
`R2_LONGHORN_WRITER_SECRET_ACCESS_KEY` and `R2_S3_ENDPOINT` (non secret). No
credential value is stored in Git.

Former configuration (abandoned): the Hetzner bucket `smadja-dev-homelab-backups` under
the `longhorn/` prefix, with `longhorn-hetzner-credentials` (removed from Git
on 2026-12-26: the account is closed); Velero's old `velero/` prefix is also untouched.

### Detached volumes after the R2 switch (PLT-222)

`allowRecurringJobWhileVolumeDetached` stays `false`: a detached volume is not
backed up by the recurring jobs, and Velero file-system backups do not cover a
PVC without a running pod. Their last Longhorn backup therefore exists **only in
the Hetzner bucket** (`longhorn/` prefix); Longhorn no longer lists it once the
target is R2, and R2 holds no backup of them until they are attached again.
Known at the switch (12/11/2026, non exhaustive, from the live listing):
`atlantis-system/atlantis-pilot-data`, `listmonk/listmonk-uploads`,
`listmonk/listmonk-postgresql-1`, `twenty/twenty-storage`,
`actual-budget/actual-data`, `babybuddy/config-babybuddy-0`,
`bulwark/bulwark-data`, `chatwoot/chatwoot-postgresql-1`, the three
`dawarich` volumes and `executor/data-executor-0`;
`atlantis-apps/atlantis-apps-data` is faulted and has no backup at all.
The Hetzner store is abandoned and is no longer a supported rollback target.
To protect such a volume on R2, attach it (scale its workload up, or attach it
through a bounded Longhorn operation) and let the next recurring job run, then
check the backup on R2 before the Hetzner bucket is emptied.

The protection changes do not change a PVC volume size,
StorageClass, replica count or data path. The Immich Redis PVC only gains
Longhorn recurring-job source labels; no application restart is required.

## Explicit inclusion (PLT-264)

Only volumes in the `offsite` or `offsite-weekly` group (or with a named job)
are backed up (schedules: [next section](#schedules-and-retention)). A new daily
PVC is not backed up until it carries `recurring-job.longhorn.io/source: enabled`
and `recurring-job-group.longhorn.io/offsite: enabled` (CNPG:
`spec.inheritedMetadata.labels`). Give it `recurring-job-group.longhorn.io/default:
enabled` too: no job selects `default`. Existing backups of excluded volumes stay
on R2 and are no longer pruned; deleting them needs Paul's approval (given on
2026-12-26 for the volumes below).

No rollback to the `default` group (PR #2492 stays): it would back up again every
unlabelled volume, the Optio workspaces included. To protect a volume, label it.

### Never backed up (PLT-1099)

Paul's decision of 2026-12-26: these volumes are never backed up again, by Longhorn
or by Velero. `scripts/backup-offsite-contract.py` holds the list (`NEVER_NAMESPACES`:
`optio`, `monitoring`, `trivy-system`, `arc-runners`; `NEVER`: caches, logs and
re-downloadable data of the other applications, all of Polyfin and BookOrbit) and fails in CI when:

- a volume of the list, or any `REBUILDABLE` volume, carries the label of a backup job or
  group, or gets a kept class;
- a backup RecurringJob selects `default`, or a StorageClass selects a backup job
  (the Optio volumes get no label, only their class `longhorn-bulk-scratch`);
- a Velero Schedule or Backup has no plain list of namespaces, names a namespace of the list, or
  copies one of these volumes from a pod. The PVC label is not enough: the pod excludes it;
- a backup setting is written in a form the check does not read (List, kustomize patch,
  chart values, `.yml`, `.json`).

Polyfin and BookOrbit, databases included (Paul, 2026-12-26): the check also refuses a WAL
archiver or `spec.backup` on `media/polyfin-db` and `media/bookorbit-postgresql`, a CNPG
`ScheduledBackup` or `Backup`, an `ObjectStore`, and a `Job`, `CronJob` (restic, dump) or
`VolumeSnapshot` of the `media` namespace that names their volumes or databases. On these two
Clusters `offsite: disabled` replaces the label CNPG already set on the PVC: CNPG adds labels, it
removes none.

Two rebuildable volumes stay in Velero on purpose (`VELERO_KEPT`): `ntfy/ntfy-data`
and `opencode/opencode-workspace-pvc`.

Limits: the check reads Git only. It does not see a backup started by hand, a label set by hand,
the pods of a chart (except those in `CHART_PODS`), the nine files of `UNREAD`, a copy made by a
long-running workload, a job of another namespace, or a patch that only removes a pod annotation.

Two PVCs come from external charts with no label value
(`wellness/sparkyfitness-server-backup`, `wellness/sparkyfitness-server-uploads`):
their labels are set once on the PVC. Set them again after any PVC re-creation.

## Schedules and retention

Three recurring jobs in `k8s/infrastructure/storage/longhorn/`, each with
concurrency 1:

| RecurringJob | Selects | Schedule (UTC) | Retains |
| --- | --- | --- | --- |
| `persistent-offsite-backup` | volumes that name the job | daily 03:17 | 7 |
| `persistent-offsite-backup-default-group` | group `offsite` | daily 03:17 | 7 |
| `persistent-offsite-backup-weekly` | group `offsite-weekly` | Wednesday 03:22 | 4 |

Since [kube-ops#3321](https://github.com/SmadjaPaul/kube-ops/pull/3321) (merged
2026-12-27), 34 volumes that have another R2 copy (CNPG, restic or Velero) are
copied weekly; the others stay daily. A weekly volume has a Longhorn RPO of 7
days, or 14 if it is detached at the Wednesday run.

Longhorn counts retention per job name. The former daily backups of the 34
volumes (up to 7 each) are no longer pruned: they stay on R2 until someone
deletes them explicitly, with the owner's approval.

## Four PVCs

The four original retained PVCs:

- `agentgateway/agentgateway-state` — SQLite, now copied weekly (group
  `offsite-weekly`); snapshot/restore validation must run
  `PRAGMA integrity_check` and a read-only application-level check.
- `atlantis-system/atlantis-pilot-data` — dormant pilot state; deleted on
  purpose under MANDAT 16 (D-2026-11-16-05), no backup on R2, no longer
  protected.
- `listmonk/listmonk-uploads` — PVC deleted 2026-11-03; PV Released, data-only.
- `twenty/twenty-storage` — PVC deleted 2026-11-03; PV Released, data-only.

`allowRecurringJobWhileVolumeDetached` is disabled since PLT-187
(2026-11-12). With the `default` group job it attached about 95 orphaned
detached volumes every night (PV Released, DR exercises) for an identical
incremental backup. A detached volume cannot be written: its latest Longhorn
backups (never pruned while no new backup is taken) still hold its
content. atlantis-pilot-data (PVC Bound, unmounted) and the PVs of
listmonk-uploads and twenty-storage (PVCs deleted since 2026-11-03, PV
Released) already have completed backups taken after their last mount. When
such a volume is attached again, its recurring job backs it up as usual.
Residual risk: a volume written and detached again between two runs of its job is
not backed up until it is attached at run time; Velero file-system backups do
not cover a PVC without a running pod either. Set the value back to `true` to
restore the attach/backup/detach cycle.

Configuration alone is not protection. Each volume is `PROTECTED` only after:

1. the target is `available=true`;
2. a Longhorn backup reaches `Completed` and its volume/backup URL is recorded;
3. the backup is restored to a new temporary Longhorn volume/PVC;
4. the restored data and checksums pass without mounting the source PVC;
5. RPO and RTO are recorded.

For Agentgateway, the SQLite check is necessary but does not prove application
quiescence for a hot snapshot. If `integrity_check` or the application check
fails, pause the recurring job and use an application-native export or a
controlled quiescence procedure; do not call the raw snapshot protected.

Longhorn backup lifecycle and retention are managed by Longhorn. The S3 bucket
must not receive an independent object-retention policy that conflicts with
the Longhorn retain count.

## Immich Redis and Mastra workspace qualification

The 2026-10-20 qualification created these traceable Longhorn backups in the
existing `longhorn/` S3 prefix:

| PVC | Backup | Restore proof | Application proof |
| --- | --- | --- | --- |
| `immich/redis-data-immich-redis-master-0` | `dr-protect-20261020-immich-redis` | New Longhorn volume/PVC mounted read-only; AOF manifest, base RDB and incremental AOF validated with Redis 8.10.2; Redis loaded on an `emptyDir` copy and answered `PONG` | Redis recovery on a copy PASS; full Immich application recovery NOT TESTED |
| `mastra-sandbox/workspace-sandbox-claim-05473af3` | `dr-protect-20261020-mastra-active` | New volume/PVC mounted read-only; 410 files inventoried; source sandbox remained running | Agent/workflow recovery NOT TESTED |
| `mastra-sandbox/workspace-sandbox-claim-0de14859` | `dr-protect-20261020-mastra-suspended` | New volume/PVC mounted read-only; 408 files inventoried; suspended sandbox was not resumed | Agent/workflow recovery NOT TESTED |

The Redis and active workspace captures are crash-consistent snapshots. The
suspended workspace was detached and no agent process was running. A restored
workspace is file recovery evidence only: it does not prove Factory claim
reattachment or safe agent continuation. The temporary restore namespaces and
volumes are retained pending a separate cleanup approval.

The native recurring policy intentionally covers Immich Redis only. Mastra
workspaces rotate dynamically; attaching a permanent job to a named PVC would
leave orphaned schedules after claim rotation. Until Factory exposes an
owner-aware upstream lifecycle hook, the audit reports the current Mastra
backups/restores separately from continuous policy coverage.

## Rollback

Revert the PR to remove the target, ExternalSecret, recurring job and labels.
Do not delete the existing PVCs or Longhorn volumes. Existing external backup
objects remain an operator retention decision and must be inventoried before
any deletion.

## Engine replica timeout (PLT-1074)

`defaultSettings.engineReplicaTimeout` is `{"v1":"25","v2":"8"}` (chart default:
8 s, allowed range 8 to 30).

Reason: host storage sometimes stalls for more than 16 s. A V1 engine fails its
last replica after twice the value, so a single-replica volume went to error and
its filesystem turned read-only. With 25 s the engine waits 50 s, under the 60 s
SCSI timeout. A stall longer than that still fails the volume. With more than one
replica, a slow replica is now ejected after 25 s instead of 8 s.

Effect: longhorn-manager applies the changed `longhorn-default-setting` ConfigMap
to the `engine-replica-timeout` Setting, on existing installations too. A value
set in the UI for a setting listed in that ConfigMap is overwritten. No Longhorn
pod restarts. A running engine keeps its old value: the new one applies when the
volume is next detached and attached again.

Check after sync:
`bash scripts/kubectl-ro.sh get settings.longhorn.io engine-replica-timeout -n longhorn-system -o jsonpath='{.value}'`.

Rollback: set `'{"v1":"8","v2":"8"}'` and merge. Do not only delete the line:
Longhorn keeps the last applied value. Attached volumes switch back at their next
attach.
