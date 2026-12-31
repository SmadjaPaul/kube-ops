#!/usr/bin/env bash
set -euo pipefail

command -v kustomize >/dev/null 2>&1 || {
  echo "ERROR: kustomize is required" >&2
  exit 2
}

canonical_repo='https://github.com/SmadjaPaul/kube-ops.git'

if [[ -d tofu ]]; then
  echo "ERROR: kube-ops must not contain a tofu/ root; external/Talos IaC belongs to homelab-infra" >&2
  exit 1
fi

iac_files="$(find . -type f \( -name '*.tf' -o -name '*.tofu' \) -not -path './.git/*' -print)"
if [[ -n "$iac_files" ]]; then
  echo "ERROR: Terraform/OpenTofu files are forbidden in kube-ops:" >&2
  printf '%s\n' "$iac_files" >&2
  exit 1
fi

control_files=(
  scripts/bootstrap-cluster.sh
  k8s/bootstrap/argocd-root/infrastructure-applicationset.yaml
)

if grep -En 'theepicsaxguy/homelab|peekoff\.com|10\.25\.150\.' "${control_files[@]}"; then
  echo "ERROR: V1 control files still contain upstream or legacy bindings" >&2
  exit 1
fi

for appset in k8s/bootstrap/argocd-root/infrastructure-applicationset.yaml; do
  grep -qF "$canonical_repo" "$appset" || {
    echo "ERROR: $appset does not reference the canonical repository" >&2
    exit 1
  }
done

# Security patch baseline for Cilium 1.20.x (PLT-200): the deployed chart must stay
# on 1.20.x and never fall below the baseline. Renovate keeps the baseline in step
# with the chart bump (same package, same PR); a downgrade still fails.
cilium_baseline=1.20.6 # renovate: datasource=helm depName=cilium registry=https://helm.cilium.io
cilium_version="$(sed -n 's/^    version: \(1\.20\.[0-9][0-9]*\)$/\1/p' k8s/infrastructure/network/cilium/kustomization.yaml)"
[[ -n "$cilium_version" ]] && [[ "$(printf '%s\n%s\n' "$cilium_baseline" "$cilium_version" | sort -V | head -n1)" == "$cilium_baseline" ]] || {
  echo "ERROR: Cilium chart must be 1.20.x and >= ${cilium_baseline} (found: ${cilium_version:-none})" >&2
  exit 1
}
grep -q 'v1.6.1' k8s/infrastructure/network/gateway-api/kustomization.yaml
grep -q 'version: 0.5.12' k8s/infrastructure/storage/proxmox-csi/kustomization.yaml
grep -q 'volumeBindingMode: WaitForFirstConsumer' k8s/infrastructure/storage/proxmox-csi/values.yaml
grep -q 'PROXMOX_CSI_TOKEN_ID' k8s/infrastructure/storage/proxmox-csi/externalsecret.yaml
grep -q 'PROXMOX_CSI_TOKEN_SECRET' k8s/infrastructure/storage/proxmox-csi/externalsecret.yaml

# Longhorn is introduced as a staged V1 storage backend while Proxmox CSI
# remains available for existing PVCs. It must not become the default until the
# dedicated Talos data volume and runtime storage canary are proven.
grep -q '^    version: [0-9]' k8s/infrastructure/storage/longhorn/kustomization.yaml
grep -q 'defaultClass: false' k8s/infrastructure/storage/longhorn/values.yaml
grep -q 'createStorageClass: false' k8s/infrastructure/storage/longhorn/values.yaml
grep -q 'defaultDataPath: /var/mnt/k8s-fast/longhorn' k8s/infrastructure/storage/longhorn/values.yaml
grep -q 'v2DataEngine: false' k8s/infrastructure/storage/longhorn/values.yaml
grep -q 'name: longhorn-fast' k8s/infrastructure/storage/longhorn/storageclasses.yaml
grep -q 'diskSelector: fast' k8s/infrastructure/storage/longhorn/storageclasses.yaml
grep -q 'name: longhorn-bulk' k8s/infrastructure/storage/longhorn/storageclasses.yaml
grep -q 'diskSelector: bulk' k8s/infrastructure/storage/longhorn/storageclasses.yaml
grep -q 'path: /var/mnt/k8s-fast' k8s/infrastructure/storage/longhorn/node-homeops.yaml
grep -q 'path: /var/mnt/k8s-bulk' k8s/infrastructure/storage/longhorn/node-homeops.yaml
grep -q 'cloudflared' k8s/infrastructure/network/kustomization.yaml

# Studio Lechaplais management listener and certificate were retired (PLT-392):
# no route used gestion.lechaplais.com. They must not come back unused.
if grep -rq 'lechaplais-management' k8s/infrastructure/network/gateway/; then
  echo "ERROR: unused lechaplais-management listener/certificate reintroduced" >&2
  exit 1
fi
# Invoice Ninja was retired (PLT-737): zero replica, no route. Data is kept.
if grep -q 'kind: HTTPRoute' k8s/applications/business/invoice-ninja/service-route.yaml; then
  echo "ERROR: retired Invoice Ninja route reintroduced" >&2
  exit 1
fi

# The new AI LLM gateway is ClusterIP-only and its authorizing API key
# policy is strict. Retired Qdrant/OpenWebUI routes must not be referenced.
grep -q 'type: ClusterIP' k8s/applications/platform/agentgateway/resources.yaml
grep -q 'mode: strict' k8s/applications/platform/agentgateway/resources.yaml
ag=k8s/applications/platform/agentgateway/resources.yaml
# PLT-978: the incident sentinel is retired; its consumer does not come back.
if grep -qE 'INCIDENT_SENTINEL_AGENTGATEWAY_KEY|name: incident-sentinel|llm-arc-runners-agent-harness--sentinel' "$ag"; then
  echo 'ERROR: the incident-sentinel consumer is back in the Agentgateway (PLT-978)' >&2
  exit 1
fi
# PLT-499: the gateway knows no pr-triage key and exposes no media route.
if grep -qE 'PR_TRIAGE_AGENTGATEWAY_KEY|name: pr-triage|secretRef: \{name: llm-arc-runners-agent-harness\}|pathPrefix: /(speech|image|video)' "$ag"; then
  echo 'ERROR: the pr-triage key or a media route is back in the Agentgateway (PLT-499)' >&2
  exit 1
fi
# PLT-496 / D-2026-11-24-03: no Factory identity or factory/* alias remains in the gateway.
if grep -qE 'factory/(fast|code|research|embedding)|factory-canary|AGENTGATEWAY_CLIENT_KEY' "$ag" k8s/applications/platform/agentgateway/secrets.yaml; then
  echo 'ERROR: a Factory identity or factory/* alias remains in the Agentgateway (D-2026-11-24-03)' >&2
  exit 1
fi
# The capability aliases exist and point to the pinned models (the only place a provider name lives).
awk '/- name: text\/fast/{f=1} f&&/model:/{print $2; exit}' "$ag" | grep -qx 'MiniMax-M3.1-Flash'
awk '/- name: text\/strong/{f=1} f&&/model:/{print $2; exit}' "$ag" | grep -qx 'DeepSeek-Flash'
if grep -qE '^-[[:space:]]*(litellm|openwebui|qdrant|openclaw(-talos-.*)?)$' k8s/applications/ai/kustomization.yaml; then
  echo 'ERROR: legacy AI workloads must not be rendered by apps-ai' >&2
  exit 1
fi

# Authentik V1 stays on the current stable series and uses upstream-native
# authentication flows rather than carrying a parallel passwordless graph.
# Renovate keeps this exact pin in step with the chart bump (same package, same PR).
authentik_version=2026.11.1 # renovate: datasource=helm depName=authentik registry=https://charts.goauthentik.io
grep -qF "version: ${authentik_version}" k8s/infrastructure/auth/authentik/kustomization.yaml
grep -q 'type: ClusterIP' k8s/infrastructure/auth/authentik/values.yaml
grep -q 'base_url: "https://auth.smadja.dev"' k8s/infrastructure/auth/authentik/values.yaml
grep -q 'disable_startup_analytics: true' k8s/infrastructure/auth/authentik/values.yaml
grep -q 'disable_update_check: true' k8s/infrastructure/auth/authentik/values.yaml
grep -q './blueprints/authentication.yaml' k8s/infrastructure/auth/authentik/extra/kustomization.yml
grep -q 'domain: authentik-default' k8s/infrastructure/auth/authentik/extra/blueprints/brands.yaml
grep -q 'branding_default_flow_background: /static/dist/assets/images/flow_background.jpg' k8s/infrastructure/auth/authentik/extra/blueprints/brands.yaml
if grep -q 'flows-passwordless-authentication.yaml\|flows-default-authentication-passwordless.yaml\|flows-webauthn-setup.yaml' k8s/infrastructure/auth/authentik/extra/kustomization.yml; then
  echo "ERROR: Authentik must use the upstream-native authentication baseline" >&2
  exit 1
fi
if grep -q 'homelab\.orkestack\.com\|sso\.smadja\.dev' k8s/infrastructure/auth/authentik/extra/blueprints/brands.yaml; then
  echo "ERROR: Authentik branding contains stale external bindings" >&2
  exit 1
fi

roots=(
  k8s/infrastructure/controllers
  k8s/infrastructure/network
  k8s/infrastructure/storage
  k8s/infrastructure/monitoring
  k8s/infrastructure/database
  k8s/infrastructure/auth
  k8s/infrastructure/security
  k8s/applications/platform
  k8s/applications/ai
  k8s/applications/media
  k8s/applications/automation
  k8s/applications/web
  k8s/applications/tools
  k8s/applications/business
  k8s/applications/catalog
  k8s/applications/games
)
narrow_roots=(
  k8s/optional/sparkyfitness
  k8s/infrastructure/network/policies/auth
)

# The global invariants above always run.  Rendering may be narrowed for an
# independent PR so an unrelated remote chart cannot block it.  The selector
# is produced by scripts/select-v1-contract-roots.sh and fails closed on an
# unknown root or an empty selection.
requested_roots="${V1_CONTRACT_ROOTS:-all}"
selected_roots=()
if [[ "$requested_roots" == all ]]; then
  selected_roots=("${roots[@]}")
else
  IFS=',' read -r -a requested_array <<<"$requested_roots"
  for requested in "${requested_array[@]}"; do
    [[ -n "$requested" ]] || {
      echo "ERROR: V1_CONTRACT_ROOTS contains an empty root" >&2
      exit 1
    }
    matched=false
    for root in "${roots[@]}" "${narrow_roots[@]}"; do
      if [[ "$requested" == "$root" ]]; then
        selected_roots+=("$root")
        matched=true
        break
      fi
    done
    [[ "$matched" == true ]] || {
      echo "ERROR: V1_CONTRACT_ROOTS contains an unknown active root: $requested" >&2
      exit 1
    }
  done
  ((${#selected_roots[@]} > 0)) || {
    echo "ERROR: V1_CONTRACT_ROOTS selected no roots" >&2
    exit 1
  }
fi

# The games root stays active for RomM; Minecraft manifests were retired.

rendered="$(mktemp)"
trap 'rm -f "$rendered"' EXIT

# Rendu partage (scripts/lib/render-cache.sh) : racines rendues en parallele, reutilisees par
# backup-contract et policy-check ; cache invalide des qu'un fichier de k8s/ change.
for root in "${selected_roots[@]}"; do
  [[ -f "$root/kustomization.yaml" || -f "$root/kustomization.yml" ]] || {
    echo "ERROR: active root has no kustomization: $root" >&2
    exit 1
  }
done
bash scripts/lib/render-cache.sh prerender "${selected_roots[@]}"
for root in "${selected_roots[@]}"; do
  echo "# ROOT: $root" >>"$rendered"
  cat "$(bash scripts/lib/render-cache.sh render "$root")" >>"$rendered"
  printf '\n---\n' >>"$rendered"
done

command -v kubeconform >/dev/null 2>&1 || {
  echo "ERROR: kubeconform is required" >&2
  exit 2
}
command -v yq >/dev/null 2>&1 || {
  echo "ERROR: yq is required" >&2
  exit 2
}
yq eval 'select(.kind != "CustomResourceDefinition")' "$rendered" | bash scripts/check-kube-schemas.sh

# A root may deliberately leave a post-V1 component out of its kustomization
# while retaining its upstream manifests for later activation. Validate what is
# actually rendered by an active root rather than treating inactive source
# files as runtime desired state.
forbidden='peekoff\.com|10\.25\.150\.|172\.20\.20\.103|proxmox-csi-2|bitwarden-backend|truenas|backblaze|BACKBLAZE_|MINIO_|minio\.'
if grep -Ein "$forbidden" "$rendered"; then
  echo "ERROR: active rendered desired state contains a legacy binding" >&2
  exit 1
fi

inventory="$(awk '
  /^---[[:space:]]*$/ { external=0; want_store=0; want_key=0; doc++ }
  /^kind:[[:space:]]*ExternalSecret[[:space:]]*$/ { external=1 }
  external && /^[[:space:]]+secretStoreRef:[[:space:]]*$/ { want_store=1; next }
  external && want_store && /^[[:space:]]+name:[[:space:]]*/ {
    v=$0; sub(/^[[:space:]]+name:[[:space:]]*/, "", v); gsub(/["'\''"]/, "", v)
    print "STORE " doc " " v
    want_store=0
  }
  external && /^[[:space:]]*-?[[:space:]]*remoteRef:[[:space:]]*\{[^}]*key:[[:space:]]*/ {
    v=$0
    sub(/^.*key:[[:space:]]*/, "", v)
    sub(/[[:space:]}].*$/, "", v)
    gsub(/["'\''"]/, "", v)
    print "KEY " doc " " v
    next
  }
  external && /^[[:space:]]*-?[[:space:]]*remoteRef:[[:space:]]*$/ { want_key=1; next }
  external && want_key && /^[[:space:]]+key:[[:space:]]*/ {
    v=$0; sub(/^[[:space:]]+key:[[:space:]]*/, "", v); gsub(/["'\''"]/, "", v)
    print "KEY " doc " " v
    want_key=0
  }
' "$rendered")"

# Lot 0 of docs/architecture/secrets-migration-spec.md: the stores k8s-auth and k8s-databases (secrets
# generated inside the cluster) are active alongside doppler-cluster; their remoteRef keys are Secret
# names (oidc-<ns>, pg-<ns>), not Doppler keys, so only doppler-cluster keys are checked below.
bad_stores="$(printf '%s\n' "$inventory" | awk '$1=="STORE" && $3!="doppler-cluster" && $3!="k8s-auth" && $3!="k8s-databases" && $3!="k8s-agentgateway" && $3!="k8s-home-assistant" && $3!="k8s-rhdh-poc" && $3!="k8s-paperless" && $3!="k8s-miniflux" && $3!="k8s-wellness" && $3!="k8s-trek" && $3!="k8s-fantomes" && $3!="k8s-mealie" && $3!="k8s-immich" && $3!="k8s-rustical" && $3!="k8s-vikunja" && $3!="k8s-sure" && $3!="k8s-romm" && $3!="k8s-karakeep" && $3!="k8s-grist" && $3!="k8s-pinepods" && $3!="k8s-polyfin" && $3!="k8s-bookorbit" {print $3}' | sort -u)"
[[ -z "$bad_stores" ]] || {
  echo "ERROR: active ExternalSecrets reference non-Doppler stores:" >&2
  printf '%s\n' "$bad_stores" >&2
  exit 1
}

bad_keys="$(printf '%s\n' "$inventory" | awk '$1=="STORE" {st[$2]=$3} $1=="KEY" {key[++n]=$3; doc[n]=$2} END {for (i = 1; i <= n; i++) if (st[doc[i]] == "doppler-cluster" || st[doc[i]] == "") print key[i]}' | grep -Ev '^[A-Z][A-Z0-9_]*$' || true)"
[[ -z "$bad_keys" ]] || {
  echo "ERROR: active Doppler keys must be UPPER_SNAKE_CASE:" >&2
  printf '%s\n' "$bad_keys" >&2
  exit 1
}

# Backup resources are part of the full desired-state contract. When CNPG
# object-store resources are active, they must carry an object-storage endpoint:
# the Cloudflare R2 endpoint injected from Doppler R2_S3_ENDPOINT as
# AWS_ENDPOINT_URL_S3; credentials remain externally provisioned through
# Doppler/ESO.
if grep -q '^kind:[[:space:]]*\(ObjectStore\|ScheduledBackup\)[[:space:]]*$' "$rendered"; then
  grep -q 'AWS_ENDPOINT_URL_S3' "$rendered" || {
    echo "ERROR: active backup resources are missing an object-storage endpoint (R2 AWS_ENDPOINT_URL_S3)" >&2
    exit 1
  }
fi

echo "V1_REPOSITORY_BOUNDARY=PASS"
echo "V1_BOOTSTRAP_CONTRACT=PASS"
echo "V1_ACTIVE_RENDER=PASS"
echo "V1_DOPPLER_STORES=PASS"
echo "ACTIVE_DOPPLER_REQUIRED_KEYS_BEGIN"
printf '%s\n' "$inventory" | awk '$1=="KEY" {print $2}' | sort -u
echo "ACTIVE_DOPPLER_REQUIRED_KEYS_END"
