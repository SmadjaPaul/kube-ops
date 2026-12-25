#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
arc_root="$repo_root/k8s/optional/github-actions-arc"
homelab_arc_root="$repo_root/k8s/optional/github-actions-arc-homelab-infra"
pilot_arc_root="$repo_root/k8s/optional/github-actions-arc-homelab-iac-pilot"
website_arc_root="$repo_root/k8s/optional/github-actions-arc-website"
aiostreams_network_policy="$repo_root/k8s/applications/media/aiostreams/networkpolicy.yaml"
infrastructure_project="$repo_root/k8s/bootstrap/argocd-root/infrastructure-project.yaml"
applications_project="$repo_root/k8s/bootstrap/argocd-root/applications-project.yaml"
rendered="$(mktemp)"
website_rendered="$(mktemp)"
cleanup() { rm -f "$rendered" "$website_rendered"; }
trap cleanup EXIT

kubectl kustomize "$arc_root" >"$rendered"
printf '\n---\n' >>"$rendered"
kubectl kustomize "$homelab_arc_root" >>"$rendered"
printf '\n---\n' >>"$rendered"
kubectl kustomize "$pilot_arc_root" >>"$rendered"
# PRD-28: the website scale set is rendered apart, so the Application count
# checked below for the shared directories keeps its meaning.
kubectl kustomize "$website_arc_root" >"$website_rendered"

required_patterns=(
  'name: arc-systems'
  'name: arc-runners'
  'name: arc-github-app'
  'name: infra-arc-controller'
  'name: apps-arc-homelab-infra-ci'
  'name: arc-runner-bounds'
  'name: arc-systems-github-egress'
  'name: arc-runners-github-egress'
  'targetRevision: 0.15.0'
  'name: arc-gha-rs-controller'
  'minRunners: 0'
  'maxRunners: 2'
  'pod-security.kubernetes.io/enforce: restricted'
)

for pattern in "${required_patterns[@]}"; do
  grep -F -- "$pattern" "$rendered" >/dev/null || {
    printf 'ARC_GITOPS_CONTRACT=FAIL missing=%s\n' "$pattern" >&2
    exit 1
  }
done

# PLT-417: every ARC scale set keeps its heavy scratch writes off the Talos system
# disk (etcd shares it): any `ephemeral` volume must use longhorn-ci-scratch (PLT-1074)
# (bulk tier, reclaimPolicy Delete; longhorn-bulk is Retain and would leak one
# volume per job), and /tmp plus the runner's heavy dirs must not be the container layer.
scratch_contract() {
  local file=$1 tmp_volume=${2:-tmp} name classes tmp_mounted
  name="$(yq eval '.metadata.name' "$file")"
  classes="$(yq eval '[.spec.source.helm.valuesObject.template.spec.volumes[] | select(has("ephemeral")) | .ephemeral.volumeClaimTemplate.spec.storageClassName] | unique | join(",")' "$file")"
  tmp_mounted="$(yq eval '[.spec.source.helm.valuesObject.template.spec.containers[] | select(.name == "runner") | .volumeMounts[] | select(.mountPath == "/tmp") | .name] | join(",")' "$file")"
  [[ "$classes" == 'longhorn-ci-scratch' && "$tmp_mounted" == "$tmp_volume" ]] || {
    printf 'ARC_GITOPS_CONTRACT=FAIL scratch app=%s classes=%s tmp_mounted=%s\n' "$name" "$classes" "$tmp_mounted" >&2
    exit 1
  }
}
# Every scale set uses scratch volumes (PLT-417), except website (PLT-876), homelab-infra and
# homelab-iac-pilot: bounded tmpfs, asserted with their own checks below. Lot 1 moved the ones that do not run
# this repository's CI; lot 2 the rest, once a real run had passed on lot 1.
scratch_scale_sets=(
  github-actions-arc-ha-config/runner-application.yaml
  github-actions-arc-agent-harness/runner-application.yaml
  github-actions-arc-agent-harness/runner-application-agents.yaml
  github-actions-arc-agent-harness/runner-application-sentinel.yaml
  github-actions-arc-atlas/runner-application.yaml
  github-actions-arc-kube-ops/runner-application.yaml
  github-actions-arc-kube-ops-pr/runner-application.yaml
)
for runner_file in "${scratch_scale_sets[@]}"; do
  # PLT-935: the agent-harness CI scale set mounts /tmp from its single `work` volume.
  tmp_volume=tmp
  [[ "$runner_file" != github-actions-arc-agent-harness/runner-application.yaml ]] || tmp_volume=work
  scratch_contract "$repo_root/k8s/optional/$runner_file" "$tmp_volume"
done

# PLT-1096: the ha-config runner keeps both uv paths (cache and managed Python) on the
# scratch volume, in the same mount as the CI venv (RUNNER_TEMP). Any other variable,
# another value or a valueFrom (secret) fails.
ha_config_runner="$repo_root/k8s/optional/github-actions-arc-ha-config/runner-application.yaml"
ha_config_env="$(yq eval '.spec.source.helm.valuesObject.template.spec.containers[] | select(.name == "runner") | .env | tojson(0)' "$ha_config_runner")"
[[ "$ha_config_env" == '[{"name":"UV_CACHE_DIR","value":"/home/runner/_work/_cache/uv"},{"name":"UV_PYTHON_INSTALL_DIR","value":"/home/runner/_work/_cache/uv-python"}]' ]] || {
  printf 'ARC_GITOPS_CONTRACT=FAIL ha-config env=%s\n' "$ha_config_env" >&2
  exit 1
}

scratch_class="$repo_root/k8s/infrastructure/storage/longhorn/scratch-storageclass.yaml"
[[ "$(yq eval '[.reclaimPolicy, .parameters.diskSelector, .volumeBindingMode, .mountOptions[]] | join(",")' "$scratch_class")" == 'Delete,bulk,WaitForFirstConsumer,noinit_itable' ]] || {
  printf 'ARC_GITOPS_CONTRACT=FAIL longhorn-bulk-scratch must be Delete/bulk/WaitForFirstConsumer/noinit_itable\n' >&2
  exit 1
}
# PLT-1074: the CI class is the scratch class plus "no ext4 journal", nothing else; the scratch
# class itself keeps its journal (Optio workspaces hold work to recover).
ci_scratch_class="$repo_root/k8s/infrastructure/storage/longhorn/ci-scratch-storageclass.yaml"
[[ "$(yq eval '.parameters.mkfsParams' "$ci_scratch_class")" == '-O ^has_journal' &&
  "$(yq eval '.parameters | has("mkfsParams")' "$scratch_class")" == 'false' &&
  "$(yq eval -o=json 'del(.metadata.name) | del(.parameters.mkfsParams) | ... comments=""' "$ci_scratch_class")" == \
  "$(yq eval -o=json 'del(.metadata.name) | ... comments=""' "$scratch_class")" ]] || {
  printf 'ARC_GITOPS_CONTRACT=FAIL longhorn-ci-scratch must be longhorn-bulk-scratch without journal\n' >&2
  exit 1
}
# No Optio nor durable volume on the journal-less class: outside comments, only the ARC runner
# Applications, the class itself and the storage-class admission policy may name it.
no_journal_users="$(grep -rE '^[^#]*longhorn-ci-scratch' "$repo_root/k8s" | cut -d: -f1 | sort -u |
  grep -vE '/k8s/optional/github-actions-arc[a-z-]*/runner-application[a-z-]*\.yaml$|/longhorn/ci-scratch-storageclass\.yaml$|/policies/platform-baseline\.yaml$|/k8s/CLAUDE\.md$|/ci-writes-rules\.yaml$' || true)"
[[ -z "$no_journal_users" ]] || {
  printf 'ARC_GITOPS_CONTRACT=FAIL longhorn-ci-scratch used outside the ARC runners: %s\n' "$no_journal_users" >&2
  exit 1
}
# Inside a runner Application, only generic ephemeral volumes use it.
for runner_file in "$repo_root"/k8s/optional/github-actions-arc*/runner-application*.yaml; do
  [[ "$(yq eval '[.. | select(tag == "!!str" and . == "longhorn-ci-scratch")] | length' "$runner_file")" == \
    "$(yq eval '[.spec.source.helm.valuesObject.template.spec.volumes[] | .ephemeral.volumeClaimTemplate.spec.storageClassName | select(. == "longhorn-ci-scratch")] | length' "$runner_file")" ]] || {
    printf 'ARC_GITOPS_CONTRACT=FAIL longhorn-ci-scratch outside an ephemeral volume: %s\n' "$runner_file" >&2
    exit 1
  }
done

assert_yq() {
  local expression=$1 expected=$2 actual
  actual="$(yq eval-all "$expression" "$rendered")"
  [[ "$actual" == "$expected" ]] || {
    printf 'ARC_GITOPS_CONTRACT=FAIL expression=%s expected=%s actual=%s\n' \
      "$expression" "$expected" "$actual" >&2
    exit 1
  }
}

homelab_runner_values='select(.kind == "Application" and .metadata.name == "apps-arc-homelab-infra-ci") | .spec.source.helm.valuesObject'
assert_yq "$homelab_runner_values | .githubConfigUrl" 'https://github.com/SmadjaPaul/homelab-infra'
assert_yq "$homelab_runner_values | .githubConfigSecret" 'arc-github-app'
assert_yq "$homelab_runner_values | .minRunners" '0'
assert_yq "$homelab_runner_values | .maxRunners" '2'
assert_yq "$homelab_runner_values | .template.spec.automountServiceAccountToken" 'false'
assert_yq "$homelab_runner_values | .template.spec.securityContext.runAsNonRoot" 'true'
assert_yq "$homelab_runner_values | .template.spec.securityContext.runAsUser" '1001'
assert_yq "$homelab_runner_values | .template.spec.securityContext.runAsGroup" '1001'
assert_yq "$homelab_runner_values | .template.spec.securityContext.fsGroup" '1001'
assert_yq "$homelab_runner_values | .template.spec.containers | length" '1'
# Scratch in bounded tmpfs, never the container layer or a disk emptyDir (the Talos system
# disk holds etcd). tmpfs counts against the memory limit: the caps (3Gi) leave 1Gi to the
# processes. A new volume, a missing cap or a higher cap fails here.
assert_yq "$homelab_runner_values | [.template.spec.volumes[] | select(has(\"persistentVolumeClaim\") | not) | .name + \"=\" + .emptyDir.medium + \":\" + .emptyDir.sizeLimit] | join(\",\")" 'work=Memory:1Gi,local=Memory:1Gi,tmp=Memory:1Gi'
assert_yq "$homelab_runner_values | [.template.spec.containers[0].volumeMounts[] | .name + \"=\" + .mountPath] | join(\",\")" 'work=/home/runner/_work,local=/home/runner/.local,tmp=/tmp,tf-plugin-cache=/opt/tf-plugin-cache'
assert_yq "$homelab_runner_values | .template.spec.containers[0].resources.limits.memory" '4Gi'
# PLT-881: the OpenTofu provider cache is one shared persistent volume on the fast
# tier (written once per provider version), mounted by the homelab-infra runners only.
homelab_cache_pvc='select(.kind == "PersistentVolumeClaim" and .metadata.name == "homelab-infra-ci-tf-plugin-cache")'
assert_yq "$homelab_cache_pvc | [.metadata.namespace, .spec.storageClassName, .spec.accessModes[0]] | join(\",\")" 'arc-runners,longhorn-fast,ReadWriteOnce'
assert_yq "$homelab_runner_values | [.template.spec.volumes[] | select(has(\"persistentVolumeClaim\")) | .persistentVolumeClaim.claimName] | join(\",\")" 'homelab-infra-ci-tf-plugin-cache'
assert_yq "$homelab_runner_values | [.template.spec.containers[0].volumeMounts[] | select(.name == \"tf-plugin-cache\") | .mountPath] | join(\",\")" '/opt/tf-plugin-cache'
assert_yq "$homelab_runner_values | .template.spec.containers[0].name" 'runner'
# PLT-935 : image qualifiée avant promotion. Runs, digests, écart des SBOM et commandes de contrôle :
# docs/operations/ci-writes.md, « Qualification de l'image tools1-b929a0c ». Retour arrière : l'ancien digest.
assert_yq "$homelab_runner_values | .template.spec.containers[0].image" \
  'ghcr.io/smadjapaul/arc-ci-runner:tools1-b929a0c@sha256:c33583e43bdcb9e49049efbf4ab675a11a8a56aae96e9ce04f1853515f461878'
assert_yq "$homelab_runner_values | .template.spec.containers[0].securityContext.allowPrivilegeEscalation" 'false'
assert_yq "$homelab_runner_values | .template.spec.containers[0].securityContext.seccompProfile.type" 'RuntimeDefault'

pilot_runner_values='select(.kind == "Application" and .metadata.name == "apps-arc-homelab-iac-pilot") | .spec.source.helm.valuesObject'
assert_yq "$pilot_runner_values | .githubConfigUrl" 'https://github.com/SmadjaPaul/homelab-infra'
assert_yq "$pilot_runner_values | .githubConfigSecret" 'arc-github-app'
assert_yq "$pilot_runner_values | .minRunners" '0'
assert_yq "$pilot_runner_values | .maxRunners" '2'
assert_yq "$pilot_runner_values | .template.spec.automountServiceAccountToken" 'false'
assert_yq "$pilot_runner_values | .template.spec.securityContext.runAsNonRoot" 'true'
assert_yq "$pilot_runner_values | .template.spec.containers | length" '1'
# Same rule as homelab-infra above: bounded tmpfs only, caps (1.5Gi) under the memory limit.
assert_yq "$pilot_runner_values | [.template.spec.volumes[] | .name + \"=\" + .emptyDir.medium + \":\" + .emptyDir.sizeLimit] | join(\",\")" 'work=Memory:1Gi,tmp=Memory:512Mi'
assert_yq "$pilot_runner_values | [.template.spec.containers[0].volumeMounts[] | .name + \"=\" + .mountPath] | join(\",\")" 'work=/home/runner/_work,tmp=/tmp'
assert_yq "$pilot_runner_values | .template.spec.containers[0].resources | [.requests.memory, .limits.memory] | join(\",\")" '1Gi,3Gi'

homelab_download_policy='select(.kind == "CiliumNetworkPolicy" and .metadata.name == "arc-runners-homelab-infra-downloads")'
assert_yq "$homelab_download_policy | .metadata.namespace" 'arc-runners'
assert_yq "$homelab_download_policy | .spec.endpointSelector.matchLabels.\"k8s:actions.github.com/scale-set-name\"" 'homelab-infra-ci-arc'
assert_yq "$homelab_download_policy | [.spec.egress[]?.toFQDNs[]?.matchName] | unique | sort | join(\",\")" \
  'api.cloudflare.com,api.doppler.com,api.github.com,api.nuget.org,codeload.github.com,files.pythonhosted.org,github-registry-files.githubusercontent.com,github-releases.githubusercontent.com,github.com,mise-versions.jdx.dev,mise.jdx.dev,nodejs.org,objects-origin.githubusercontent.com,objects.githubusercontent.com,pypi.org,raw.githubusercontent.com,registry.npmjs.org,registry.opentofu.org,registry.terraform.io,release-assets.githubusercontent.com,releases.hashicorp.com,tuf-repo-cdn.sigstore.dev'

# PLT-296/PLT-298: LAN egress for plans is one /32 and one port per API, nothing else.
for lan_policy in 'proxmox-api|10.0.20.51/32|8006/TCP' 'unifi-api|10.0.20.1/32|443/TCP'; do
  IFS='|' read -r lan_name lan_cidr lan_port <<<"$lan_policy"
  lan_expr="select(.kind == \"CiliumNetworkPolicy\" and .metadata.name == \"arc-runners-homelab-infra-$lan_name\")"
  assert_yq "$lan_expr | .spec.endpointSelector.matchLabels.\"k8s:actions.github.com/scale-set-name\"" 'homelab-infra-ci-arc'
  assert_yq "$lan_expr | .spec.egress | length" '1'
  assert_yq "$lan_expr | [.spec.egress[0].toCIDR[]] | join(\",\")" "$lan_cidr"
  assert_yq "$lan_expr | [.spec.egress[0].toPorts[].ports[] | (.port + \"/\" + .protocol)] | join(\",\")" "$lan_port"
done

pilot_network_policy='select(.kind == "CiliumNetworkPolicy" and .metadata.name == "arc-runners-homelab-iac-pilot-egress")'
assert_yq "$pilot_network_policy | [.spec.egress[]?.toEndpoints[]? | select(.matchLabels.\"k8s:app.kubernetes.io/name\" == \"aiostreams\") | .matchLabels.\"k8s:io.kubernetes.pod.namespace\"] | join(\",\")" 'media'
assert_yq "$pilot_network_policy | [.spec.egress[] | select(.toEndpoints[0].matchLabels.\"k8s:app.kubernetes.io/name\" == \"aiostreams\") | .toPorts[]?.ports[]? | (.port + \"/\" + .protocol)] | join(\",\")" '3000/TCP'
assert_yq "$pilot_network_policy | [.spec.egress[]?.toFQDNs[]?.matchName | select(. == \"pypi.org\" or . == \"files.pythonhosted.org\")] | join(\",\")" 'pypi.org,files.pythonhosted.org'
# PLT-765: a single R2 host, the account endpoint already used by Velero, on 443 only.
r2_host="$(yq eval '.. | select(has("s3Url")) | .s3Url' "$repo_root/k8s/infrastructure/controllers/velero/values.yaml" | sort -u | sed 's#^https://##')"
[[ "$r2_host" == *.eu.r2.cloudflarestorage.com ]]
assert_yq "$pilot_network_policy | [.spec.egress[]?.toFQDNs[]? | (.matchName, .matchPattern) | select(. != null) | select(test(\"r2\\.cloudflarestorage\"))] | join(\",\")" "$r2_host"
assert_yq "$pilot_network_policy | [.spec.egress[] | select(.toFQDNs[]?.matchName == \"$r2_host\") | .toPorts[]?.ports[]? | (.port + \"/\" + .protocol)] | join(\",\")" '443/TCP'
# PLT-765 : temoin de la copie, un seul hote Healthchecks, en 443 uniquement.
assert_yq "$pilot_network_policy | [.spec.egress[]?.toFQDNs[]? | (.matchName, .matchPattern) | select(. != null) | select(test(\"hc-ping\"))] | join(\",\")" 'hc-ping.com'
assert_yq "$pilot_network_policy | [.spec.egress[] | select(.toFQDNs[]?.matchName == \"hc-ping.com\") | .toPorts[]?.ports[]? | (.port + \"/\" + .protocol)] | join(\",\")" '443/TCP'

assert_yq_file() {
  local expression=$1 file=$2 expected=$3 actual
  actual="$(yq eval "$expression" "$file")"
  [[ "$actual" == "$expected" ]] || {
    printf 'ARC_GITOPS_CONTRACT=FAIL expression=%s file=%s expected=%s actual=%s\n' \
      "$expression" "$file" "$expected" "$actual" >&2
    exit 1
  }
}

assert_yq_file '.spec.ingress[] | select(.fromEndpoints[0].matchLabels."k8s:actions.github.com/scale-set-name" == "homelab-iac-pilot-arc") | [.fromEndpoints[0].matchLabels."k8s:io.kubernetes.pod.namespace", .toPorts[]?.ports[]? | (.port + "/" + .protocol)] | join(",")' \
  "$aiostreams_network_policy" 'arc-runners,3000/TCP'

# PRD-28: dedicated website scale set, own namespace, quota and default-deny egress.
assert_yq_website() {
  local expression=$1 expected=$2 actual
  actual="$(yq eval-all "$expression" "$website_rendered")"
  [[ "$actual" == "$expected" ]] || {
    printf 'ARC_GITOPS_CONTRACT=FAIL website expression=%s expected=%s actual=%s\n' \
      "$expression" "$expected" "$actual" >&2
    exit 1
  }
}
website_values='select(.kind == "Application" and .metadata.name == "apps-arc-website-ci") | .spec.source.helm.valuesObject'
assert_yq_website 'select(.kind == "Application" and .metadata.name == "apps-arc-website-ci") | .spec.destination.namespace' 'arc-runners-website'
assert_yq_website 'select(.kind == "Application" and .metadata.name == "apps-arc-website-ci") | .spec.source.helm.releaseName' 'website-ci-arc'
assert_yq_website 'select(.kind == "Application" and .metadata.name == "apps-arc-website-ci") | .spec.source.targetRevision' '0.15.0'
assert_yq_website "$website_values | .githubConfigUrl" 'https://github.com/SmadjaPaul/website'
assert_yq_website "$website_values | .githubConfigSecret" 'arc-github-app'
assert_yq_website "$website_values | .minRunners" '0'
assert_yq_website "$website_values | .maxRunners" '1'
assert_yq_website "$website_values | .template.spec.automountServiceAccountToken" 'false'
assert_yq_website "$website_values | .template.spec.securityContext.runAsNonRoot" 'true'
assert_yq_website "$website_values | .template.spec.securityContext.runAsUser" '1001'
assert_yq_website "$website_values | .template.spec | (has(\"serviceAccountName\") or has(\"hostNetwork\") or has(\"imagePullSecrets\"))" 'false'
assert_yq_website "$website_values | .template.spec.containers | length" '1'
assert_yq_website "$website_values | .template.spec.containers[0] | (has(\"env\") or has(\"envFrom\"))" 'false'
assert_yq_website "$website_values | [.template.spec.volumes[].name] | join(\",\")" 'work,tmp'
# PLT-876: the website scratch volumes are bounded tmpfs, not disk volumes.
assert_yq_website "$website_values | [.template.spec.volumes[] | .emptyDir.medium + \":\" + .emptyDir.sizeLimit] | join(\",\")" 'Memory:3Gi,Memory:1Gi'
assert_yq_website "$website_values | [.template.spec.containers[0].volumeMounts[] | .name + \"=\" + .mountPath] | join(\",\")" 'work=/home/runner/_work,tmp=/tmp'
assert_yq_website "$website_values | .template.spec.containers[0].image | test(\"^ghcr.io/smadjapaul/arc-ci-runner:[A-Za-z0-9._-]+@sha256:[0-9a-f]{64}$\")" 'true'
assert_yq_website "$website_values | .template.spec.containers[0].securityContext.allowPrivilegeEscalation" 'false'
assert_yq_website "$website_values | (.template.spec.containers[0].securityContext.capabilities.drop | join(\",\"))" 'ALL'
assert_yq_website "$website_values | .template.spec.containers[0].securityContext.seccompProfile.type" 'RuntimeDefault'
# CPU ceiling (D-2026-11-15-05): one runner at 250m is the most the node can host.
assert_yq_website "$website_values | .template.spec.containers[0].resources | [.requests.cpu, .requests.memory, .limits.cpu, .limits.memory, .limits.\"ephemeral-storage\"] | join(\",\")" '250m,4Gi,2,8Gi,6Gi'
assert_yq_website 'select(.kind == "Namespace") | .metadata.name + "," + .metadata.labels."pod-security.kubernetes.io/enforce"' 'arc-runners-website,restricted'
assert_yq_website 'select(.kind == "ResourceQuota") | .metadata.namespace' 'arc-runners-website'
assert_yq_website 'select(.kind == "ResourceQuota") | .spec.hard | [.pods, .["requests.cpu"], .["limits.cpu"], .["limits.memory"], .["limits.ephemeral-storage"]] | join(",")' '1,250m,2,8Gi,6Gi'
assert_yq_website 'select(.kind == "ExternalSecret") | .metadata.namespace + "," + .spec.target.name' 'arc-runners-website,arc-github-app'
website_policy='select(.kind == "CiliumNetworkPolicy" and .metadata.name == "arc-runners-website-egress")'
assert_yq_website "$website_policy | .metadata.namespace" 'arc-runners-website'
assert_yq_website "$website_policy | .spec.endpointSelector | length" '0'
assert_yq_website "$website_policy | .spec | has(\"enableDefaultDeny\")" 'false'
assert_yq_website "$website_policy | [.spec.egress[]?.toFQDNs[]?.matchName] | unique | sort | join(\",\")" \
  'api.cloudflare.com,api.github.com,api.sanity.io,cdn.sanity.io,codeload.github.com,github-registry-files.githubusercontent.com,github-releases.githubusercontent.com,github.com,lechaplais.com,objects-origin.githubusercontent.com,objects.githubusercontent.com,raw.githubusercontent.com,registry.npmjs.org,release-assets.githubusercontent.com,tli60dkb.api.sanity.io,tli60dkb.apicdn.sanity.io'
assert_yq_website "$website_policy | [.spec.egress[]?.toFQDNs[]?.matchPattern] | sort | join(\",\")" '*.actions.githubusercontent.com,*.blob.core.windows.net'
# No LAN, no Kubernetes API, no catch-all: only DNS endpoints and FQDNs.
assert_yq_website "$website_policy | [.spec.egress[]?.toCIDR[]?, .spec.egress[]?.toCIDRSet[]?, .spec.egress[]?.toEntities[]?, .spec.egress[]?.toServices[]?] | length" '0'
assert_yq_website "$website_policy | [.spec.egress[]?.toPorts[]?.ports[]? | (.port + \"/\" + .protocol)] | unique | sort | join(\",\")" '443/TCP,53/TCP,53/UDP'
for project in "$infrastructure_project" "$applications_project"; do
  grep -F -- '    - namespace: arc-runners-website' "$project" >/dev/null || {
    printf 'ARC_GITOPS_CONTRACT=FAIL website-namespace-not-in-appproject file=%s\n' "$project" >&2
    exit 1
  }
done
grep -F -- 'path: k8s/optional/github-actions-arc-website' \
  "$repo_root/k8s/bootstrap/argocd-root/infrastructure-applicationset.yaml" >/dev/null || {
  printf 'ARC_GITOPS_CONTRACT=FAIL website-path-not-in-applicationset\n' >&2
  exit 1
}

# agent-harness scale sets: own namespace, repository scope, ephemeral (min 0; CI max 3, agents and
# sentinel max 1, PLT-607), no secret in the CI runner nor in the agents runner (PLT-499).
agent_harness_rendered="$(mktemp)"
kubectl kustomize "$repo_root/k8s/optional/github-actions-arc-agent-harness" >"$agent_harness_rendered"
ah_values='select(.kind == "Application" and .metadata.name == "apps-arc-agent-harness-ci") | .spec.source.helm.valuesObject'
assert_yq_ah() {
  local actual
  actual="$(yq eval-all "$1" "$agent_harness_rendered")"
  [[ "$actual" == "$2" ]] || {
    printf 'ARC_GITOPS_CONTRACT=FAIL agent-harness expression=%s expected=%s actual=%s\n' "$1" "$2" "$actual" >&2
    rm -f "$agent_harness_rendered"
    exit 1
  }
}
assert_yq_ah 'select(.kind == "Application" and .metadata.name == "apps-arc-agent-harness-ci") | .spec.source.helm.releaseName' 'agent-harness-ci-arc'
assert_yq_ah 'select(.kind == "Application" and .metadata.name == "apps-arc-agent-harness-agents") | .spec.source.helm.releaseName' 'agent-harness-agents-arc'
assert_yq_ah 'select(.kind == "Application" and .metadata.name == "apps-arc-agent-harness-ci") | .spec.destination.namespace' 'arc-runners-agent-harness'
assert_yq_ah 'select(.kind == "Application" and .metadata.name == "apps-arc-agent-harness-agents") | .spec.destination.namespace' 'arc-runners-agent-harness'
assert_yq_ah "$ah_values | .githubConfigUrl" 'https://github.com/SmadjaPaul/agent-harness'
assert_yq_ah "$ah_values | .minRunners" '0'
assert_yq_ah "$ah_values | .maxRunners" '3'
assert_yq_ah "$ah_values | .template.spec.automountServiceAccountToken" 'false'
# PLT-490 / PLT-499: neither the common CI scale set (pull_request jobs run PR code) nor the agents
# scale set carries a secret; the pr-triage Agentgateway key is retired and its copy is not rendered.
# No envFrom anywhere; scratch volume mounts only (PLT-417).
ah_agents_values='select(.kind == "Application" and .metadata.name == "apps-arc-agent-harness-agents") | .spec.source.helm.valuesObject'
for v in "$ah_values" "$ah_agents_values"; do
  assert_yq_ah "$v | .template.spec.containers[0] | has(\"envFrom\")" 'false'
  assert_yq_ah "$v | .githubConfigUrl" 'https://github.com/SmadjaPaul/agent-harness'
done
assert_yq_ah "$ah_agents_values | [.template.spec.containers[0].volumeMounts[].name] | join(\",\")" 'work,tmp'
# PLT-935: CI scale set, one per-pod volume, two distinct subPaths. Under 16Gi: from there mkfs.ext4
# writes a 128 MB journal instead of 64 MB, which cancels the gain.
assert_yq_ah "$ah_values | [.template.spec.volumes[] | .name + \"=\" + .ephemeral.volumeClaimTemplate.spec.resources.requests.storage] | join(\",\")" 'work=15Gi'
assert_yq_ah "$ah_values | [.template.spec.containers[0].volumeMounts[] | .name + \":\" + .subPath + \"=\" + .mountPath] | join(\",\")" 'work:work=/home/runner/_work,work:tmp=/tmp'
assert_yq_ah "$ah_agents_values | .maxRunners" '1'
assert_yq_ah 'select(.kind == "Application" and .metadata.name == "apps-arc-agent-harness-sentinel") | .spec.source.helm.valuesObject.maxRunners' '1'
# PLT-607: the namespace quota admits exactly the sum of the maxRunners (3 + 1 + 1 pods).
assert_yq_ah 'select(.kind == "ResourceQuota") | .spec.hard | [.pods, .["requests.cpu"], .["requests.memory"], .["requests.ephemeral-storage"], .["limits.cpu"], .["limits.memory"], .["limits.ephemeral-storage"]] | join(",")' '5,1250m,2560Mi,2560Mi,10,10Gi,20Gi'
# PLT-1036: exactly these three literal cache paths, on the scratch volume. Any other variable, or a
# valueFrom (secret), fails.
assert_yq_ah "$ah_values | .template.spec.containers[0].env | tojson(0)" '[{"name":"MISE_DATA_DIR","value":"/home/runner/_work/_cache/mise"},{"name":"UV_CACHE_DIR","value":"/home/runner/_work/_cache/uv"},{"name":"npm_config_cache","value":"/home/runner/_work/_cache/npm"}]'
assert_yq_ah "$ah_agents_values | .template.spec.containers[0] | has(\"env\")" 'false'
assert_yq_ah '[select(.kind == "ExternalSecret" and .metadata.name == "pr-triage-agentgateway")] | length' '0'
# PLT-455: only the sentinel policy may reach the Kubernetes API (toEntities kube-apiserver); no CIDR anywhere.
assert_yq_ah 'select(.kind == "CiliumNetworkPolicy") | [.spec.egress[]?.toCIDR[]?] | length' '0'
assert_yq_ah 'select(.kind == "CiliumNetworkPolicy" and .metadata.name != "incident-sentinel-egress") | [.spec.egress[]?.toEntities[]?] | length' '0'
assert_yq_ah 'select(.kind == "CiliumNetworkPolicy" and .metadata.name == "incident-sentinel-egress") | [.spec.egress[]?.toEntities[]?] | join(",")' 'kube-apiserver'
assert_yq_ah 'select(.kind == "Application" and .metadata.name == "apps-arc-agent-harness-sentinel") | .spec.source.helm.valuesObject.template.spec.serviceAccountName' 'incident-sentinel'
assert_yq_ah 'select(.kind == "Application" and .metadata.name == "apps-arc-agent-harness-sentinel") | .spec.source.helm.valuesObject.template.spec.containers[0].env | map(.name) | join(",")' 'INCIDENT_SENTINEL_AGENTGATEWAY_KEY'
# PLT-542: GHCR and dl.google.com (daemonless Factory image build) only for the CI scale set, never for
# the agents scale set (pr-triage) or the sentinel.
fi_policy='select(.kind == "CiliumNetworkPolicy" and .metadata.name == "arc-runners-agent-harness-factory-images")'
assert_yq_ah "$fi_policy | .spec.endpointSelector.matchLabels | to_entries | map(.key + \"=\" + .value) | join(\",\")" 'k8s:actions.github.com/scale-set-name=agent-harness-ci-arc'
assert_yq_ah "$fi_policy | [.spec.egress[].toFQDNs[].matchName] | join(\",\")" 'ghcr.io,pkg-containers.githubusercontent.com,dl.google.com'
assert_yq_ah "$fi_policy | [.spec.egress[].toPorts[].ports[] | .port + \"/\" + .protocol] | join(\",\")" '443/TCP'
assert_yq_ah "$fi_policy | [.spec.egress[].toFQDNs[] | has(\"matchPattern\")] | any" 'false'
for fqdn in ghcr.io pkg-containers.githubusercontent.com dl.google.com; do
  [[ "$(grep -cE "^ +- matchName: ${fqdn//./\\.}$" "$agent_harness_rendered")" == "1" ]] || {
    printf 'ARC_GITOPS_CONTRACT=FAIL agent-harness fqdn=%s outside the factory-images policy\n' "$fqdn" >&2
    exit 1
  }
done
# PLT-583: api.osv.dev (443) only, and only for the CI scale set.
osv_policy='select(.kind == "CiliumNetworkPolicy" and .metadata.name == "arc-runners-agent-harness-osv")'
assert_yq_ah "$osv_policy | .spec.endpointSelector.matchLabels | to_entries | map(.key + \"=\" + .value) | join(\",\")" 'k8s:actions.github.com/scale-set-name=agent-harness-ci-arc'
assert_yq_ah "$osv_policy | [.spec.egress[].toFQDNs[].matchName] | join(\",\")" 'api.osv.dev'
assert_yq_ah "$osv_policy | [.spec.egress[].toPorts[].ports[] | .port + \"/\" + .protocol] | join(\",\")" '443/TCP'
assert_yq_ah "$osv_policy | [.spec.egress[] | keys | .[]] | sort | join(\",\")" 'toFQDNs,toPorts'
assert_yq_ah "$osv_policy | [.spec.egress[].toFQDNs[] | has(\"matchPattern\")] | any" 'false'
[[ "$(grep -cE '^ +- matchName: api\.osv\.dev$' "$agent_harness_rendered")" == "1" ]] || {
  printf 'ARC_GITOPS_CONTRACT=FAIL agent-harness fqdn=api.osv.dev outside the osv policy\n' >&2
  exit 1
}
rm -f "$agent_harness_rendered"
for project in "$infrastructure_project" "$applications_project"; do
  grep -F -- '    - namespace: arc-runners-agent-harness' "$project" >/dev/null || {
    printf 'ARC_GITOPS_CONTRACT=FAIL agent-harness-namespace-not-in-appproject file=%s\n' "$project" >&2
    exit 1
  }
done
grep -F -- 'path: k8s/optional/github-actions-arc-agent-harness' \
  "$repo_root/k8s/bootstrap/argocd-root/infrastructure-applicationset.yaml" >/dev/null || {
  printf 'ARC_GITOPS_CONTRACT=FAIL agent-harness-path-not-in-applicationset\n' >&2
  exit 1
}

[[ "$(grep -Ec '^[[:space:]]+automated:' "$rendered")" == "3" ]] || {
  printf 'ARC_GITOPS_CONTRACT=FAIL child-applications-not-automated\n' >&2
  exit 1
}

for project in "$infrastructure_project" "$applications_project"; do
  grep -F -- '    - ghcr.io/actions/actions-runner-controller-charts' "$project" >/dev/null || {
    printf 'ARC_GITOPS_CONTRACT=FAIL appproject-oci-source-allowlist file=%s\n' "$project" >&2
    exit 1
  }
done

if grep -En 'privileged:\s*true|ACTIONS_RUNNER_REQUIRE_JOB_CONTAINER:\s*false|github_token:|github_app_private_key:\s*\|' "$rendered"; then
  printf 'ARC_GITOPS_CONTRACT=FAIL insecure-or-inline-credential\n' >&2
  exit 1
fi

# PLT-442: the kube-ops PR CI scale set runs PR code, so it never mounts a Kubernetes token.
kube_ops_pr_root="$repo_root/k8s/optional/github-actions-arc-kube-ops-pr"
grep -F -- 'automountServiceAccountToken: false' "$kube_ops_pr_root/runner-application.yaml" >/dev/null || {
  printf 'ARC_GITOPS_CONTRACT=FAIL kube-ops-pr-mounts-token\n' >&2
  exit 1
}
if grep -En 'serviceAccountName:|automountServiceAccountToken:\s*true|kube-apiserver' "$kube_ops_pr_root"/*.yaml; then
  printf 'ARC_GITOPS_CONTRACT=FAIL kube-ops-pr-token-or-apiserver-access\n' >&2
  exit 1
fi
grep -F -- 'path: k8s/optional/github-actions-arc-kube-ops-pr' \
  "$repo_root/k8s/bootstrap/argocd-root/infrastructure-applicationset.yaml" >/dev/null || {
  printf 'ARC_GITOPS_CONTRACT=FAIL kube-ops-pr-path-not-in-applicationset\n' >&2
  exit 1
}

printf 'ARC_GITOPS_CONTRACT=PASS\n'
