#!/usr/bin/env bash
# Contrat de l'essai OpenCloud : isolé, interne, jetable, sans synchro automatique ni secret dans Git.
set -euo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
r="$tmp/r.yaml"
kustomize build "$repo/k8s/optional/opencloud-essai" >"$r"
app="$repo/k8s/bootstrap/argocd-root/opencloud-essai-application.yaml"
bp="$repo/k8s/infrastructure/auth/authentik/extra/blueprints/apps-opencloud-essai.yaml"

eq() { # libellé, attendu, obtenu
  if [ "$2" != "$3" ]; then echo "FAIL $1: attendu [$2], obtenu [$3]" >&2; exit 1; fi
}
q() { yq ea -N -r "$1" "${2:-$r}" | sort -u | paste -sd' ' -; }

eq 'un seul namespace' opencloud-essai "$(q 'select(.kind != "Namespace") | .metadata.namespace')"
eq 'types rendus' 'CiliumNetworkPolicy ConfigMap Deployment HTTPRoute Namespace PersistentVolumeClaim ResourceQuota Service' "$(q '.kind')"
eq 'Gateway interne seule' internal "$(q 'select(.kind == "HTTPRoute") | .spec.parentRefs[].name')"
eq 'hôtes' 'opencloud-essai-mcp.smadja.dev opencloud-essai.smadja.dev' "$(q 'select(.kind == "HTTPRoute") | .spec.hostnames[]')"
eq 'entrée réseau' ingress "$(q 'select(.kind == "CiliumNetworkPolicy") | .spec.ingress[].fromEntities[]')"
eq 'sortie par nom' auth.smadja.dev "$(q 'select(.kind == "CiliumNetworkPolicy") | .spec.egress[] | select(has("toFQDNs")) | .toFQDNs[].matchName')"
eq 'sortie par entité' '' "$(q 'select(.kind == "CiliumNetworkPolicy") | .spec.egress[] | select(has("toEntities")) | .toEntities[]')"
eq 'stockage jetable' longhorn-bulk-scratch "$(q 'select(.kind == "PersistentVolumeClaim") | .spec.storageClassName')"
eq 'date de fin' 2027-01-15 "$(q 'select(.kind == "Namespace" or .kind == "PersistentVolumeClaim") | .metadata.labels["homelab/expires-at"]')"
eq 'images sans digest' '' "$(q 'select(.kind == "Deployment") | .spec.template.spec | (.initContainers + .containers)[].image | select(test("@sha256:[0-9a-f]{64}$") | not)')"
# Serveur et initialisation dans la même version.
eq 'une version du serveur' 1 "$(yq ea -N -r 'select(.kind == "Deployment") | .spec.template.spec | (.initContainers + .containers)[].image | select(test("/opencloud:"))' "$r" | sort -u | wc -l | tr -d ' ')"

env_of() { q "select(.kind == \"Deployment\") | .spec.template.spec.containers[] | select(.name == \"$1\") | .env[] | select(.name == \"$2\") | .value"; }
eq 'mot de passe refusé' false "$(env_of opencloud PROXY_ENABLE_BASIC_AUTH)"
eq 'TLS vérifié' false "$(env_of opencloud OC_INSECURE)"
eq 'outils MCP' spaces,files,search "$(env_of mcp OPENCLOUD_MCP_TOOLSETS)"
eq 'aucun jeton MCP dans le pod' '' "$(env_of mcp OPENCLOUD_USER)$(env_of mcp OPENCLOUD_APP_TOKEN)"
eq 'client OIDC' "$(q '.entries[] | select(.model == "authentik_providers_oauth2.oauth2provider") | .attrs.client_id' "$bp")" "$(env_of opencloud OC_OIDC_CLIENT_ID)"
eq 'émetteur OIDC' "https://auth.smadja.dev/application/o/$(q '.entries[] | select(.model == "authentik_core.application") | .identifiers.slug' "$bp")/" "$(env_of opencloud OC_OIDC_ISSUER)"
eq 'client public' public "$(q '.entries[] | select(.model == "authentik_providers_oauth2.oauth2provider") | .attrs.client_type' "$bp")"
eq 'redirections strictes' strict "$(q '.entries[] | select(.model == "authentik_providers_oauth2.oauth2provider") | .attrs.redirect_uris[].matching_mode' "$bp")"
eq 'synchro manuelle' false "$(q '.spec.syncPolicy | has("automated")' "$app")"
# NetBird : le routeur atteint le namespace de l'essai sur les deux ports, par la regle Gateway.
nb="$repo/k8s/clusters/homelab/netbird-router/ciliumnetworkpolicy.yaml"
gw='.spec.egress[] | select(.toEndpoints[].matchExpressions[].values[] == "opencloud-essai")'
eq 'NetBird : ports 8000 et 8080' '8000 8080' "$(q "$gw | .toPorts[].ports[].port | select(. == \"8000\" or . == \"8080\")" "$nb")"
echo 'OPENCLOUD_ESSAI_CONTRACT=PASS'
