#!/usr/bin/env bash
# PRD-231 : une base d'application sur OKE (scripts/check-argo-app-descriptors.sh, bloc `placement`).
# Un seul rendu passe : base nommee, archivee, sauvegardee, restauration prouvee ou essai hors d'atteinte.
# Chaque mutation retire UNE condition et doit etre refusee avec sa raison. Aucun reseau, aucun cluster.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
w="$tmp/w" app="$tmp/w/k8s/applications/tools/coffre-essai"
desc="$app/argocd-app.oracle-a1.yaml" res="$app/all.yaml"
fail() { echo "FAIL: $*" >&2; exit 1; }

mkdir -p "$app" "$w/k8s/bootstrap" "$w/k8s/clusters/oracle-a1"
cp -R "$repo_root/k8s/bootstrap/argocd-root" "$w/k8s/bootstrap/"
cp -R "$repo_root/k8s/clusters/oracle-a1/argocd-root" "$repo_root/k8s/clusters/oracle-a1/capacity.yaml" "$w/k8s/clusters/oracle-a1/"
printf 'resources: [coffre-essai]\n' >"$w/k8s/applications/tools/kustomization.yaml"
printf 'resources: [all.yaml]\n' >"$app/kustomization.yaml"
echo "procedure d'essai" >"$w/essai.md"
printf 'Releve\nRESTORE_PROOF=PASS cluster=vaultwarden/vaultwarden-db date=2026-12-31\n' >"$w/preuve.md"
cat >"$tmp/desc" <<'YAML'
name: coffre-essai
namespace: vaultwarden
cluster: oracle-a1
postMerge: notify
placement:
  class: risk-isolated
  state: replicated-offsite
  exposure: none
  survivesHomelabOff: false
  arch: arm64
  requests: {cpu: 70m, memory: 352Mi, pods: 1}
  dependsOn: [authentik]
  restoreTrial: essai.md
YAML
cat >"$tmp/res" <<'YAML'
apiVersion: v1
kind: Namespace
metadata: {name: vaultwarden}
---
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata: {name: vaultwarden-db, namespace: vaultwarden}
spec:
  instances: 1
  plugins: [{name: barman-cloud.cloudnative-pg.io, isWALArchiver: true, parameters: {barmanObjectName: r2}}]
  storage: {size: 50Gi}
  resources: {requests: {cpu: 50m, memory: 256Mi}}
---
apiVersion: barmancloud.cnpg.io/v1
kind: ObjectStore
metadata: {name: r2, namespace: vaultwarden}
spec:
  retentionPolicy: 14d
  instanceSidecarConfiguration:
    env: [{name: AWS_ENDPOINT_URL_S3, value: "https://s3.invalid"}]
    resources: {requests: {cpu: 20m, memory: 96Mi}}
  configuration: {destinationPath: "s3://archive/oracle-a1"}
---
apiVersion: postgresql.cnpg.io/v1
kind: ScheduledBackup
metadata: {name: daily, namespace: vaultwarden}
spec:
  schedule: "0 0 3 * * *"
  cluster: {name: vaultwarden-db}
  method: plugin
  pluginConfiguration: {name: barman-cloud.cloudnative-pg.io}
---
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata: {name: coffre, namespace: vaultwarden}
spec:
  endpointSelector: {}
  ingress:
    - fromEndpoints:
        - matchLabels: {"k8s:io.kubernetes.pod.namespace": vaultwarden}
        - matchLabels: {"k8s:io.kubernetes.pod.namespace": monitoring}
YAML
fresh() { cp "$tmp/desc" "$desc"; cp "$tmp/res" "$res"; }
run() { bash "$repo_root/scripts/check-argo-app-descriptors.sh" "$w" >"$tmp/out" 2>&1; }
passes() { run || { cat "$tmp/out" >&2; fail "$1: must pass"; }; }
refused() { # <raison attendue> <cas>
  if run; then fail "$2: must be refused"; fi
  grep -qF -- "$1" "$tmp/out" || { cat "$tmp/out" >&2; fail "$2: expected '$1'"; }
}
# Meme refus, lu directement dans la bibliotheque du controle : une seconde au lieu de quatre par mutation.
allowed="$(sed -n "s/^oke_offsite_databases='\\(.*\\)'$/\\1/p" "$repo_root/scripts/check-argo-app-descriptors.sh")"
rule() { # <raison attendue> <cas>
  yq eval-all -o=json '[.]' "$res" | jq --argjson allowed "$allowed" --argjson trial "$(yq eval '.placement | has("restoreTrial")' "$desc")" \
    -f "$repo_root/scripts/lib/oke-offsite-database.jq" >"$tmp/out" || fail "$2: the rule did not run"
  grep -qF -- "$1" "$tmp/out" || { cat "$tmp/out" >&2; fail "$2: expected '$1'"; }
}
kind() { yq eval -i "with(select(.kind == \"$1\"); $2)" "$res"; }
add() { printf -- '---\n%s\n' "$1" >>"$res"; }
proven() { yq eval -i 'del(.placement.restoreTrial) | .placement.restoreProof = "preuve.md" | .placement.exposure = "public"' "$desc"; }

fresh; passes "isolated restore trial"
fresh; kind CiliumNetworkPolicy '.spec.ingress = [{}]'; passes "trial closed to everyone"
fresh; proven; passes "database with its recorded restore"

# Toute autre base reste refusee, preuve ou essai declares.
fresh; kind Cluster '.metadata.name = "autre-db"'; refused "Cluster vaultwarden/autre-db is not in the reviewed list" "another database, trial"
fresh; proven; kind Cluster '.metadata.name = "autre-db"'; refused "Cluster vaultwarden/autre-db is not in the reviewed list" "another database, proof"
fresh; yq eval -i 'with(select(.kind == "Namespace"); .metadata.name = "autre") | with(select(.metadata.namespace == "vaultwarden"); .metadata.namespace = "autre")' "$res"
yq eval -i '.namespace = "autre"' "$desc"; refused "Cluster autre/vaultwarden-db is not in the reviewed list" "same name, another namespace"
fresh; add 'apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata: {name: seconde, namespace: vaultwarden}
spec: {instances: 1, resources: {requests: {cpu: 10m, memory: 10Mi}}}'
refused "Cluster vaultwarden/seconde is not in the reviewed list" "second database beside the listed one"
fresh; proven; add 'apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: fichiers, namespace: vaultwarden}'
refused "PersistentVolumeClaim/fichiers is not a listed CNPG database" "volume beside the listed database"
fresh; proven; add 'apiVersion: apps/v1
kind: StatefulSet
metadata: {name: sts, namespace: vaultwarden}
spec: {volumeClaimTemplates: [{metadata: {name: d}}], template: {spec: {containers: [{name: c, resources: {requests: {cpu: 1m, memory: 1Mi}}}]}}}'
refused "StatefulSet/sts is not a listed CNPG database" "StatefulSet volume beside the listed database"
fresh; proven; yq eval -i '.placement.state = "disposable" | del(.placement.restoreProof)' "$desc"
refused "no application data on OKE until a restore off Oracle is proven" "listed database without replicated-offsite"
fresh; yq eval -i '.disposableData = "raison"' "$desc"; refused "disposableData contradicts state replicated-offsite" "disposable and replicated"

# Une regle qui ne peut pas se jouer refuse : ni la base nommee ni une autre ne passe sur une erreur de lecture.
fresh; kind CiliumNetworkPolicy '.spec.ingress += [null]'; refused "the offsite database check could not run" "unreadable policy, listed database"
fresh; kind Cluster '.metadata.name = "autre-db"'; kind CiliumNetworkPolicy '.spec.ingress += [null]'
refused "the offsite database check could not run" "unreadable policy, another database"
fresh; proven; kind Cluster '.metadata.name = "autre-db"'; kind ScheduledBackup '.spec = "x"'; refused "the offsite database check could not run" "unreadable backup, proof"
mkdir -p "$tmp/bin"
direct() (
  PATH="$tmp/bin:$PATH" here="$repo_root/scripts" repo="$w" oke_offsite_databases="$allowed"
  eval "$(sed -n '/^repo_file() {/p; /^offsite_refusals() {/,/^}/p' "$repo_root/scripts/check-argo-app-descriptors.sh")"
  offsite_refusals "$desc" "$res" >"$tmp/out" 2>&1
)
fresh; proven; direct && [[ ! -s $tmp/out ]] || fail "direct call without failure: must be admitted"
while IFS='~' read -r tool at; do # chaque lecture de offsite_refusals tombe en panne, une a la fois
  printf '#!/usr/bin/env bash\nif [[ " $* " == *%q* ]]; then exit 5; fi\nexec %q "$@"\n' "$at" "$(command -v "$tool")" >"$tmp/bin/$tool"
  chmod +x "$tmp/bin/$tool"
  if direct; then fail "$tool fails on '$at': must be refused"; fi
  rm "$tmp/bin/$tool"
done <<'EOT'
yq~restoreProof
yq~restoreTrial
yq~eval-all
yq~.metadata.namespace + "/"
jq~--argjson allowed
jq~.[]
EOT

# Archive et sauvegarde.
fresh; proven; kind Cluster 'del(.spec.plugins)'; refused "has no active WAL archiver" "no archiver"
fresh; proven; kind Cluster '.spec.plugins[0].isWALArchiver = false'; rule "has no active WAL archiver" "archiver off"
fresh; proven; kind Cluster '.spec.plugins[0].enabled = false'; rule "has no active WAL archiver" "plugin disabled"
fresh; proven; kind Cluster '.metadata.annotations."cnpg.io/skipEmptyWalArchiveCheck" = "enabled"'; rule "skips the empty archive check" "archive check skipped"
fresh; proven; kind Cluster '.spec.plugins[0].parameters.barmanObjectName = "absent"'; rule "archives to no rendered ObjectStore" "dangling store"
fresh; proven; kind ObjectStore '.spec.configuration.destinationPath = "/tmp"'; rule "archives to no rendered ObjectStore" "destination not S3"
fresh; proven; kind ObjectStore 'del(.spec.retentionPolicy)'; rule "archives to no rendered ObjectStore" "no retention"
fresh; proven; kind ScheduledBackup '.spec.suspend = true'; rule "has no active ScheduledBackup" "backup suspended"
fresh; proven; kind ScheduledBackup '.spec.cluster.name = "autre"'; rule "has no active ScheduledBackup" "backup of another database"

# Preuve : une ligne pour CETTE base, pas un fichier quelconque.
fresh; proven; yq eval -i '.placement.restoreProof = "essai.md"' "$desc"; refused "has no line 'RESTORE_PROOF=PASS cluster=vaultwarden/vaultwarden-db" "file without proof"
printf 'RESTORE_PROOF=PASS cluster=databases/pg-shared date=2026-12-01\nRESTORE_PROOF=NOT_TESTED cluster=vaultwarden/vaultwarden-db date=2026-12-31\n' >"$w/autre.md"
fresh; proven; yq eval -i '.placement.restoreProof = "autre.md"' "$desc"; refused "has no line 'RESTORE_PROOF=PASS cluster=vaultwarden/vaultwarden-db" "proof of another database"
fresh; proven; yq eval -i 'del(.placement.restoreProof)' "$desc"; refused "requires placement.restoreProof" "neither proof nor trial"
fresh; yq eval -i '.placement.restoreProof = "preuve.md"' "$desc"; refused "are exclusive" "trial and proof"
fresh; yq eval -i '.placement.restoreTrial = "absent.md"' "$desc"; refused "must be the runbook file" "trial without runbook"

# Essai : personne ne peut atteindre l'application.
fresh; yq eval -i '.placement.exposure = "public"' "$desc"; refused "restoreTrial requires exposure: none" "public trial"
fresh; kind CiliumNetworkPolicy '.spec.ingress[0].fromEndpoints[1].matchLabels."k8s:io.kubernetes.pod.namespace" = "cloudflared"'; refused "admits a source outside" "tunnel admitted"
fresh; kind CiliumNetworkPolicy '.spec.ingress += [{"fromEntities": ["cluster"]}]'; rule "admits a source outside" "entity admitted"
fresh; kind CiliumNetworkPolicy '.spec.ingress += [{"toPorts": []}]'; rule "admits a source outside" "ingress without source"
fresh; kind CiliumNetworkPolicy '.spec.ingress[0].fromEndpoints[0] = {"matchExpressions": [{"key": "k8s:io.kubernetes.pod.namespace", "operator": "Exists"}]}'; rule "admits a source outside" "expression source"
fresh; kind CiliumNetworkPolicy '.spec.ingress[0].fromEndpoints[0].matchLabels = {"k8s:io.cilium.k8s.namespace.labels.a": "b"}'; rule "admits a source outside" "namespace label source"
fresh; kind CiliumNetworkPolicy '.spec.endpointSelector = {"matchLabels": {"app": "x"}}'; rule "has no default-deny ingress" "partial isolation"
fresh; kind CiliumNetworkPolicy '.spec.ingress = []'; rule "has no default-deny ingress" "empty ingress list, open in Cilium"
fresh; kind CiliumNetworkPolicy '.spec.enableDefaultDeny.ingress = false'; rule "has no default-deny ingress" "default-deny disabled"
fresh; kind CiliumNetworkPolicy '.specs = [{"endpointSelector": {}, "ingress": [{}]}]'; rule "uses specs" "rules hidden in specs"
fresh; add 'apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata: {name: coffre, namespace: vaultwarden}'
rule "HTTPRoute/coffre is refused during a restore trial" "route during the trial"
fresh; add 'apiVersion: v1
kind: Service
metadata: {name: coffre, namespace: vaultwarden}
spec: {type: NodePort}'
rule "Service/coffre must be ClusterIP" "NodePort during the trial"
fresh; yq eval -i '.placement.state = "disposable"' "$desc"; refused "restoreTrial requires state: replicated-offsite" "trial with another state"
fresh; yq eval -i 'select(.kind == "Namespace")' "$res"; refused "restoreTrial is declared but" "trial without database"

echo "OK: OKE offsite database contract"
