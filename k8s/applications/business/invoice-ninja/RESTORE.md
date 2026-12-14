# Invoice Ninja restore procedure

This is a human-gated drill procedure. It is intentionally written for an
isolated namespace and must not be run against `invoice-ninja` in place.

## Coverage contract

- PLT-737: the application is retired and the logical dump CronJob is
  suspended. The schedule `velero-daily-invoice-ninja` stays, but with no
  running pod its new backups hold Kubernetes objects only, no volume data.
  Do not use them to restore data.
- Reference backup: `invoice-ninja-final-20261208` (Kubernetes objects and the
  four PVCs, expires 2027-12-08). It holds the last logical dump in
  `invoice-ninja-storage/logical-backups/mysql-latest.sql`.
- Earlier daily backups expire 14 days after creation, the last one on
  2026-12-22.

## Preflight before creating restore resources

The Invoice Ninja namespace drill is different from the two-leg synthetic CNPG
and Velero/Kopia drill. It does not establish CNPG recovery evidence.

Before creating resources, record the approved window, named temporary namespace,
exact source backup and expected four PVBs, and a second operator able to stop
the test. Cleanup requires a separate named approval. Stop if any gate is missing.

Verify the full Velero backup resource list, not just the Completed phase.
If the CLI or complete resource list is unavailable, stop. In particular,
review cluster-scoped PV metadata before using
`--include-cluster-resources=true`.

Measure free CPU, memory, ephemeral disk and Longhorn capacity immediately
before the test. Preserve headroom for the other workloads. A restore
must not change their namespaces, PVCs, deployments or resource quotas.

Exclude public routes and production credentials. Also verify isolation from
production databases, outbound services and third-party integrations: omitting
HTTPRoute alone does not stop egress. Establish drill-only network restrictions
before starting recovered application pods, or stop if isolation is unproven.

Do not reuse or delete PVCs belonging to earlier restore drills. Inventory all
created resources and retain them until explicitly authorized cleanup.

## Velero namespace restore

Choose a fresh drill namespace and a `Completed` backup. Do not use a
backup whose phase is `InProgress`, `PartiallyFailed`, or `Failed`.

```bash
DRILL_NS=invoice-ninja-restore-YYYYMMDD
BACKUP_NAME=invoice-ninja-final-20261208
RESTORE_NAME="invoice-ninja-restore-$(date -u +%Y%m%d%H%M%S)"

# Gate: the backup must contain file-system volume data for all four
# non-rebuildable Invoice Ninja PVCs. `Completed` alone is insufficient.
velero backup describe "$BACKUP_NAME" --details
PVB_JSON="$(kubectl -n velero get podvolumebackups \
  -l "velero.io/backup-name=$BACKUP_NAME" \
  -o json)"
jq -e '
  (.items | length == 4) and
  (all(.items[]; .status.phase == "Completed")) and
  ([.items[].spec.volume] | sort == ["data", "data", "public", "storage"])
' <<<"$PVB_JSON"
# Stop if the details show `Pod Volume Backups: <none included>`, if a PVB is
# not Completed, or if any protected pod volume is absent from the backup.
# Before including cluster-scoped PV metadata, review the full Backup Resource
# List. Abort if unexpected cluster-scoped resources or additional PVs exist;
# only the four confirmed Invoice Ninja FSB metadata PVs may be admitted.


kubectl create namespace "$DRILL_NS"
velero restore create "$RESTORE_NAME" \
  --from-backup "$BACKUP_NAME" \
  --namespace-mappings "invoice-ninja:$DRILL_NS" \
  --include-cluster-resources=true \
  --restore-volumes=true \
  --resource-modifier-configmap restore-pvc-isolation \
  --exclude-resources "customresourcedefinitions.apiextensions.k8s.io,namespaces,secrets,externalsecrets.external-secrets.io,httproutes.gateway.networking.k8s.io" \
  --wait

# The modifier deletes the source PVCs' stale volumeName before restore using
# an idempotent JSON Merge Patch. The
# namespace in the modifier is the source namespace, not $DRILL_NS. This is
# required because volumeName is immutable on a PVC and otherwise points at a
# production PV. PersistentVolumes are included as File System Backup metadata; Velero dynamically provisions fresh target PVs from the isolated PVCs. CRDs and namespaces remain excluded. `--restore-volumes=true` enables PodVolumeRestore creation and data recovery. Do not run without verifying the four PVs and their owners.

# `Completed` only means that Kubernetes objects were restored.  It is not
# proof that Velero's filesystem data movers restored the PVC contents.  Stop
# here if any PVC is still unbound, if no PVR was created for this namespace,
# or if a PVR did not complete.  Do not continue to SQL validation in that
# case: the resulting PVC may be an empty dynamically provisioned volume.
PVR_JSON="$(kubectl -n velero get podvolumerestores \
  -l "velero.io/restore-name=$RESTORE_NAME" \
  -o json)"
jq -e --arg ns "$DRILL_NS" '
  ([.items[] | select(.spec.pod.namespace == $ns)] | length == 4) and
  (all(.items[]; .status.phase == "Completed")) and
  ([.items[].spec.volume] | sort == ["data", "data", "public", "storage"])
' <<<"$PVR_JSON"

kubectl -n invoice-ninja get pvc -o json > "$DRILL_NS-source-pvcs.json"
kubectl -n "$DRILL_NS" get pvc -o json > "$DRILL_NS-pvcs.json"
# Compare source vs restored PVC by name. For old backups also inspect
# recorded source class in the backup: STOP if current source has changed.
jq -e --slurpfile source "$DRILL_NS-source-pvcs.json" '
  all(.items[];
    . as $restored |
    (.spec.volumeName // "") != "" and
    (.spec.storageClassName | IN("longhorn-fast", "longhorn-bulk")) and
    (.spec.storageClassName == (
      [$source[0].items[] |
        select(.metadata.name == $restored.metadata.name) |
        .spec.storageClassName] | first
    ))
  )
' "$DRILL_NS-pvcs.json"
while read -r pv_name; do
  claim_namespace="$(kubectl get pv "$pv_name" -o jsonpath='{.spec.claimRef.namespace}')"
  test "$claim_namespace" = "$DRILL_NS"
done < <(jq -r '.items[].spec.volumeName' "$DRILL_NS-pvcs.json")

# The restore helper is injected into filesystem-restored pods.  Its readiness
# is the final non-invasive proof that the `.velero` completion marker exists
# on every restored application volume.
kubectl get pods -n "$DRILL_NS" -o json |
  jq -e '
    (.items | length) > 0 and all(.items[];
      all(.status.initContainerStatuses[]?;
        .name != "restore-wait" or .ready == true
      )
    )
  ' >/dev/null

kubectl -n "$DRILL_NS" wait --for=condition=available deployment/invoice-ninja --timeout=10m
kubectl -n "$DRILL_NS" wait --for=condition=ready pod -l app.kubernetes.io/name=invoice-ninja-mysql --timeout=10m
kubectl -n "$DRILL_NS" wait --for=condition=ready pod -l app.kubernetes.io/name=invoice-ninja-redis --timeout=10m
```

Secrets and ExternalSecrets are excluded deliberately: use drill-only,
Secret-backed credentials if the restored application needs to start. The
HTTPRoute is excluded deliberately so it cannot attach to either Gateway.
Validate the restored objects, PVCs, and pod readiness locally; do not publish
a second DNS record or expose the drill namespace.

## Logical SQL validation

The logical dump is on the restored `invoice-ninja-storage` PVC, mounted by the
restored application at `/var/www/html/storage`. Copy only that artifact to a
disposable MySQL check workload in the drill namespace, import it there, and
run a schema/table-count check. Supply the disposable workload's password
interactively or from its Secret-backed environment; do not print it.

```bash
APP_POD="$(kubectl -n "$DRILL_NS" get pod \
  -l app.kubernetes.io/name=invoice-ninja \
  -o jsonpath='{.items[0].metadata.name}')"
kubectl -n "$DRILL_NS" cp \
  "$APP_POD:/var/www/html/storage/logical-backups/mysql-latest.sql" \
  ./invoice-ninja-mysql-latest.sql

# The disposable MySQL check workload must be created by the drill harness
# with a Secret-backed MYSQL_ROOT_PASSWORD and a /restore mount.
kubectl -n "$DRILL_NS" cp ./invoice-ninja-mysql-latest.sql \
  invoice-ninja-mysql-restore-check-0:/restore/mysql-latest.sql
kubectl -n "$DRILL_NS" exec statefulset/invoice-ninja-mysql-restore-check -- \
  sh -c 'MYSQL_PWD="$(cat /run/secrets/mysql-root-password)" mysql -h 127.0.0.1 -uroot ninja < /restore/mysql-latest.sql'
```

Acceptance requires: the SQL file is non-empty, import exits zero, the
expected Invoice Ninja schema exists, and the restored application can reach
the imported database. Remove the isolated namespace and local SQL artifact
only after recording the drill result and obtaining the normal operator
approval for cleanup.

## Human action for the blocked MCP

The only missing Doppler key observed for this application is
`APP_INVOICE_NINJA_API_TOKEN`. Create it with the value issued by Invoice
Ninja; never commit or print that value:

```bash
read -r -s APP_INVOICE_NINJA_API_TOKEN
printf '\\n'
printf '%s' "$APP_INVOICE_NINJA_API_TOKEN" | doppler secrets set \
  APP_INVOICE_NINJA_API_TOKEN \
  --project infrastructure --config prd
unset APP_INVOICE_NINJA_API_TOKEN
```

After ESO reports `Ready=True`, the MCP Deployment should become eligible for
normal reconciliation. OIDC login and a real user action remain separate
browser-gated acceptance tests.
