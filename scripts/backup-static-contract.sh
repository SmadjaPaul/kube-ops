#!/usr/bin/env bash
set -euo pipefail
for cmd in kustomize yq jq; do command -v "$cmd" >/dev/null || { echo "ERROR: $cmd required" >&2; exit 2; }; done

bash tests/harness/velero-storage-tier-test.sh
bash tests/harness/velero-resource-modifier-test.sh
# PLT-202: restore drills read prod Barman prefixes with a writable key; forbid
# any archiving/backup/retention configuration in them.
bash scripts/restore-drill-readonly-contract.sh

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
rendered="$tmp/rendered.yaml"
: >"$rendered"

roots=(
  k8s/applications/ai
  k8s/applications/media
  k8s/applications/automation
  k8s/applications/web
  k8s/applications/tools
  k8s/applications/business
  k8s/applications/catalog
  k8s/applications/games
  k8s/infrastructure/controllers
  # PLT-623: the whole platform domain, not one sub-folder: a domain rendered
  # partially hides the PVCs of its other applications from the gap computation.
  k8s/applications/platform
)
# Rendu partage et parallele (scripts/lib/render-cache.sh)
bash scripts/lib/render-cache.sh prerender "${roots[@]}"
for root in "${roots[@]}"; do
  cat "$(bash scripts/lib/render-cache.sh render "$root")" >>"$rendered"
  printf '\n---\n' >>"$rendered"
done

yq eval-all -o=json -I=0 '.' "$rendered" | jq -s '
  map(select(type=="object")) as $docs |
  [$docs[] |
    select(.kind=="PersistentVolumeClaim") |
    {
      namespace:(.metadata.namespace//"default"),
      name:.metadata.name,
      rebuildable:(.metadata.labels["backup.smadja.dev/strategy"]=="rebuildable"),
      excluded:(.metadata.labels["velero.io/exclude-from-backup"]=="true")
    }
  ] as $pvcs |
  [$docs[] |
    select(.kind=="StatefulSet" and ((.spec.volumeClaimTemplates//[])|length>0)) |
    {
      namespace:(.metadata.namespace//"default"),
      name:.metadata.name,
      rebuildable:(
        ([.spec.volumeClaimTemplates[]? | .metadata.labels["backup.smadja.dev/strategy"]=="rebuildable"] | length) > 0
        and
        ([.spec.volumeClaimTemplates[]? | select(.metadata.labels["backup.smadja.dev/strategy"]!="rebuildable")] | length) == 0
      )
    }
  ] as $stateful |
  ([$docs[] |
    select(.apiVersion=="velero.io/v1" and .kind=="Schedule") |
    .spec.template.includedNamespaces[]?
  ] | unique) as $veleroNamespaces |
  [$docs[] |
    select(.apiVersion=="postgresql.cnpg.io/v1" and .kind=="Cluster") |
    {
      namespace:(.metadata.namespace//"default"),
      name:.metadata.name,
      wal:any(.spec.plugins[]?; .isWALArchiver==true),
      # PLT-1099 (owner decision, 2026-12-26): polyfin-db is never backed up. the BookOrbit database is backed up
      # by CNPG to R2 (D-2027-01-01-02): it is no longer "never", and must have WAL, a backup and a store.
      never:((.metadata.namespace=="media") and (.metadata.name=="polyfin-db")),
      native:(.spec.backup!=null),
      drill:(.metadata.labels["backup.smadja.dev/restore-drill"]=="true"),
      crashVelero:((.metadata.annotations["backup.smadja.dev/velero-crash-consistent"])//""),
      forensicFenced:((.metadata.annotations["backup.smadja.dev/forensic-fenced"])//"")
    }
  ] as $clusters |
  [$docs[] |
    select(.apiVersion=="postgresql.cnpg.io/v1" and .kind=="ScheduledBackup") |
    {namespace:(.metadata.namespace//"default"),cluster:.spec.cluster.name}
  ] as $backups |
  [$docs[] |
    select(.kind=="ObjectStore" and (.apiVersion|startswith("barmancloud.cnpg.io/"))) |
    {namespace:(.metadata.namespace//"default"),name:.metadata.name}
  ] as $stores |
  ((([$pvcs[]|select(.rebuildable!=true and .excluded!=true)]) + ([$stateful[]|select(.rebuildable!=true)])) | map(.namespace) | unique) as $protectedNamespaces |
  # Namespaces where a Velero Schedule backs up pod volumes (FS backup) to R2.
  ([$docs[] |
    select(.apiVersion=="velero.io/v1" and .kind=="Schedule" and .spec.template.defaultVolumesToFsBackup==true and .spec.template.storageLocation=="r2") |
    .spec.template.includedNamespaces[]?
  ] | unique) as $veleroFsNamespaces |
  {
    protectedNamespaces:$protectedNamespaces,
    rebuildablePVCs:[$pvcs[]|select(.rebuildable==true)],
    veleroNamespaces:$veleroNamespaces,
    cnpg:$clusters,
    missingVelero:[
      $protectedNamespaces[] as $n |
      select(($veleroNamespaces|index($n))==null) |
      $n
    ],
    missingCNPG:[
      $clusters[] as $c |
      select(
        ($c.drill|not) and ($c.never|not) and
        # Opt-in exceptions, each on one named Cluster; all other clusters are unchanged:
        # (a) PLT-369: velero-crash-consistent, in a namespace a Velero FS Schedule to R2 covers;
        # (b) PLT-168/PLT-252: fenced forensic copy kept on purpose (forensic-fenced).
        ((($c.crashVelero != "") and (($veleroFsNamespaces|index($c.namespace))!=null))|not) and
        (($c.forensicFenced != "")|not) and
        (($c.wal|not) or
        (any($backups[]?; .namespace==$c.namespace and .cluster==$c.name)|not) or
        (any($stores[]?; .namespace==$c.namespace)|not))
      ) |
      $c
    ],
    # The same two clusters in the render, so a kustomize patch is seen too.
    forbiddenCNPG:[
      $clusters[] as $c |
      select($c.never and ($c.wal or $c.native or any($backups[]?; .namespace==$c.namespace and .cluster==$c.name))) |
      $c
    ]
  } |
  .gapCount=((.missingVelero|length)+(.missingCNPG|length)+(.forbiddenCNPG|length))
' >"$tmp/report.json"

cat "$tmp/report.json"
gaps="$(jq -r '.gapCount' "$tmp/report.json")"
echo "BACKUP_STATIC_GAPS=$gaps"
(( gaps == 0 ))
