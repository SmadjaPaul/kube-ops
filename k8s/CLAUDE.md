# Rules for k8s/

Repository rules, Safety and decisions: root `AGENTS.md`. These rules apply to manifests under `k8s/`.

## Workloads

- Set pod `hostNetwork: false`, `hostPID: false`, `hostIPC: false` (pod spec fields, not securityContext).
- Set pod securityContext `runAsNonRoot: true`, `runAsUser`, `runAsGroup`, `fsGroup`, `fsGroupChangePolicy: OnRootMismatch`.
- Set container securityContext `allowPrivilegeEscalation: false`, `readOnlyRootFilesystem: true`, `capabilities.drop: ["ALL"]`.
- Set CPU/memory requests and limits on every container, and a size limit on every emptyDir.
- Pin images to a specific tag, never `latest` or `main`.
- Never use `--force`, `--grace-period=0` or `--ignore-not-found`.
- Keep user documentation in `website/docs`; add no new Markdown files under `k8s/` or `images/` (the existing README files stay).
- Commit with Conventional Commits (type and scope).

## Secrets

- Use ExternalSecret `external-secrets.io/v1` with ClusterSecretStore `doppler-cluster`, Doppler keys in UPPER_SNAKE_CASE, `refreshInterval: 1h`.
- For a CNPG database owned by the cluster application role, use the generated `<cluster>-app` Secret, not an ExternalSecret. A database owned by a separate managed role (`spec.managed.roles`) uses that role's `passwordSecret` (example: `k8s/infrastructure/database/pg-shared-homelab/cluster.yaml`).

## Network

- Every application namespace has CiliumNetworkPolicy v2 default-deny ingress and egress; never a new standard NetworkPolicy (three exist: `k8s/clusters/oracle-a1/hindsight`, `k8s/clusters/oracle-a1/baseline/whoami.yaml`, `k8s/infrastructure/controllers/grafana-mcp`).
- External access: HTTPRoute on `Gateway/external` (Cloudflare Tunnel → in-cluster cloudflared). LAN-only: HTTPRoute on `Gateway/internal`.
- Cilium stays the CNI on both clusters (oracle-a1 included: NetworkPolicy, IMDS block).
- No NodePort for external services, no wildcard certificates, no hardcoded legacy VIP ranges.

## Storage and backup

- Application PVCs use `longhorn-fast` or `longhorn-bulk` (single-replica, Talos UserVolumes); on oracle-a1 use `oci-bv`. Disposable scratch (generic ephemeral volumes) uses `longhorn-bulk-scratch` (bulk tier, `Delete`), never `longhorn-bulk` (`Retain` leaks one volume per pod). Only the ephemeral volumes of the homelab ARC runners use `longhorn-ci-scratch` (same, without ext4 journal): never for Optio or durable data. Proxmox CSI is compatibility only, never the default class. No NFS.
- Velero/Kopia with `defaultVolumesToFsBackup: true` backs up PVC state to the R2 BackupStorageLocation `r2` (bucket homelab-backup-velero, prefix `velero/`; never move `archive/hetzner-legacy/`). No CSI snapshots for Proxmox CSI. Large media libraries are not backed up as volumes.
- Recovery order: Velero restore first, PV retain recovery if it fails.
- Longhorn backup target: R2 bucket homelab-backup-longhorn.

## PostgreSQL (CNPG)

- A new homelab database goes by default into the shared cluster `pg-shared-homelab` (D-2026-11-13-02, D-2026-11-16-09), from the template `k8s/infrastructure/database/pg-shared-homelab/app-database.example.tmpl`. A dedicated cluster needs a measured criterion of D-2026-11-16-09; identity or irreplaceable data enter the shared cluster only after a passed restore drill. Exceptions and inventory: `docs/operations/cnpg-cluster-inventory.md`; `mise run check` refuses an unlisted `Cluster`.
- The oracle-a1 cluster `pg-shared` was retired on 2026-12-07 (PLT-760): never target it. No durable data on oracle-a1 until a restore off Oracle is proven (`docs/operations/pg-shared-oke-backup-drill.md`, `k8s/clusters/oracle-a1/README.md`).
- Backups use the barman-cloud plugin with an `ObjectStore` on R2 (bucket homelab-backup-cnpg), `isWALArchiver: true`, ScheduledBackup `method: plugin` with `pluginConfiguration.name: barman-cloud.cloudnative-pg.io`. R2 ObjectStores set `AWS_REQUEST_CHECKSUM_CALCULATION` and `AWS_RESPONSE_CHECKSUM_VALIDATION` to `when_required`.
- Never introduce MinIO, Backblaze B2 or any object store other than R2 (Hetzner is abandoned).

## Authentik blueprints

- Each blueprint file sets the schema reference and `version: 1`.
- Use `identifiers` for lookup and `attrs` for updates; states `present`, `created`, `must_created`, `absent` as intended.
- Use `!KeyOf` and `!Find` for intra-blueprint references, `!Env` for secrets from ExternalSecrets, `authentik_providers_oauth2.scopemapping` for OAuth property mappings.

## Home automation

- MQTT stays internal (Cilium TCP route).
- `HA_SEED_ON_STARTUP: true` overwrites Home Assistant seed files; `false` preserves Home Assistant-managed files.

## Runbooks utiles

- Previews (ApplicationSets dans `k8s/bootstrap/argocd-root/`, guardrails dans `k8s/previews/`) : `docs/runbooks/preview-environments.md`.
- Politiques en Deny et retour arrière [Audit] : `docs/runbooks/kyverno-deny-policies.md`.
- SharedResourceWarning, transfert de propriété entre Applications : `docs/runbooks/argo-shared-resource-transfer.md`.
- Pièges d'outillage (kubectl-ro, policy-check, merge) : `docs/runbooks/agent-tooling-notes.md`.

