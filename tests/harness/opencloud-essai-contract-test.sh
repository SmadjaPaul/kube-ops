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
# Politique réseau figée en entier : tout ajout ou élargissement d'entrée ou de sortie échoue ici.
want='{"egress":[{"toEndpoints":[{"matchLabels":{"k8s:io.kubernetes.pod.namespace":"kube-system","k8s:k8s-app":"kube-dns"}}],"toPorts":[{"ports":[{"port":"53","protocol":"UDP"},{"port":"53","protocol":"TCP"}],"rules":{"dns":[{"matchName":"auth.smadja.dev"}]}}]},{"toCIDRSet":[{"cidr":"10.0.20.192/32"}],"toPorts":[{"ports":[{"port":"443","protocol":"TCP"}]}]},{"toEndpoints":[{"matchLabels":{"app.kubernetes.io/name":"authentik","k8s:io.kubernetes.pod.namespace":"auth"}}],"toPorts":[{"ports":[{"port":"9000","protocol":"TCP"}]}]},{"toFQDNs":[{"matchName":"auth.smadja.dev"}],"toPorts":[{"ports":[{"port":"443","protocol":"TCP"}]}]}],"egressDeny":[{"toEntities":["kube-apiserver"]},{"toCIDRSet":[{"cidr":"10.0.0.0/8","except":["10.0.20.192/32"]}]}],"enableDefaultDeny":{"egress":true,"ingress":true},"endpointSelector":{},"ingress":[{"fromEntities":["ingress"],"toPorts":[{"ports":[{"port":"8080","protocol":"TCP"},{"port":"8000","protocol":"TCP"}]}]}]}'
eq 'politique réseau' "$want" "$(yq ea -N -o=json -I=0 'select(.kind == "CiliumNetworkPolicy") | .spec' "$r")"
ns='select(.kind == "Namespace") | .metadata.labels'
for mode in enforce audit warn; do
  eq "PSA $mode" restricted "$(q "$ns[\"pod-security.kubernetes.io/$mode\"]")"
done
eq 'stockage jetable' longhorn-bulk-scratch "$(q 'select(.kind == "PersistentVolumeClaim") | .spec.storageClassName')"
eq 'date de fin' 2027-01-15 "$(q 'select(.kind == "Namespace" or .kind == "PersistentVolumeClaim") | .metadata.labels["homelab/expires-at"]')"
eq 'images sans digest' '' "$(q 'select(.kind == "Deployment") | .spec.template.spec | (.initContainers + .containers)[].image | select(test("@sha256:[0-9a-f]{64}$") | not)')"
# Serveur et initialisation dans la même version.
eq 'une version du serveur' 1 "$(yq ea -N -r 'select(.kind == "Deployment") | .spec.template.spec | (.initContainers + .containers)[].image | select(test("/opencloud:"))' "$r" | sort -u | wc -l | tr -d ' ')"

env_of() { q "select(.kind == \"Deployment\") | .spec.template.spec.containers[] | select(.name == \"$1\") | .env[] | select(.name == \"$2\") | .value"; }
eq 'langue par défaut' fr "$(env_of opencloud OC_DEFAULT_LANGUAGE)"
for client in DESKTOP ANDROID IOS; do
  eq "portées $client" openid,profile,email,groups,offline_access "$(env_of opencloud "WEBFINGER_${client}_OIDC_CLIENT_SCOPES")"
done
eq 'mot de passe refusé' false "$(env_of opencloud PROXY_ENABLE_BASIC_AUTH)"
eq 'TLS vérifié' false "$(env_of opencloud OC_INSECURE)"
eq 'outils MCP' spaces,files,search "$(env_of mcp OPENCLOUD_MCP_TOOLSETS)"
eq 'aucun jeton MCP dans le pod' '' "$(env_of mcp OPENCLOUD_USER)$(env_of mcp OPENCLOUD_APP_TOKEN)"
eq 'client OIDC' "$(q '.entries[] | select(.model == "authentik_providers_oauth2.oauth2provider") | .attrs.client_id' "$bp")" "$(env_of opencloud OC_OIDC_CLIENT_ID)"
eq 'émetteur OIDC' "https://auth.smadja.dev/application/o/$(q '.entries[] | select(.model == "authentik_core.application") | .identifiers.slug' "$bp")/" "$(env_of opencloud OC_OIDC_ISSUER)"
eq 'client public' public "$(q '.entries[] | select(.model == "authentik_providers_oauth2.oauth2provider") | .attrs.client_type' "$bp")"
eq 'redirections' 'http://127\.0\.0\.1:[0-9]+=regex https://opencloud-essai.smadja.dev/=strict https://opencloud-essai.smadja.dev/oidc-callback.html=strict https://opencloud-essai.smadja.dev/oidc-silent-redirect.html=strict oc://android.opencloud.eu=strict oc://ios.opencloud.eu=strict' \
  "$(q '.entries[] | select(.model == "authentik_providers_oauth2.oauth2provider") | .attrs.redirect_uris[] | .url + "=" + .matching_mode' "$bp")"
eq 'renouvellement borné' days=5 "$(q '.entries[] | select(.model == "authentik_providers_oauth2.oauth2provider") | .attrs.refresh_token_validity' "$bp")"
# Accès figé : un groupe (administration) et trois comptes de test nommés ; jamais un groupe de la famille.
bind='.entries[] | select(.model == "authentik_policies.policybinding") | .identifiers'
eq 'groupes liés' authentik-admins "$(q "$bind | select(has(\"group\")) | .group[1][1]" "$bp")"
eq 'comptes liés' 'e2e-user e2e-user-secondary test-userready' "$(q "$bind | select(has(\"user\")) | .user[1][1]" "$bp")"
eq 'forme des liaisons' 'group,target target,user target,user target,user' "$(yq ea -N -r "$bind | keys | sort | join(\",\")" "$bp" | sort | paste -sd' ' -)"
eq 'rôles' '[{"role_name":"admin","claim_value":"authentik-admins"},{"role_name":"user","claim_value":"family"}]' \
  "$(yq -o=json -I=0 '.role_assignment.oidc_role_mapper.role_mapping' "$repo/k8s/optional/opencloud-essai/proxy.yaml")"
eq 'synchro manuelle' false "$(q '.spec.syncPolicy | has("automated")' "$app")"
# NetBird : le routeur atteint le namespace de l'essai sur les deux ports, par la regle Gateway.
nb="$repo/k8s/clusters/homelab/netbird-router/ciliumnetworkpolicy.yaml"
gw='.spec.egress[] | select(.toEndpoints[].matchExpressions[].values[] == "opencloud-essai")'
eq 'NetBird : ports 8000 et 8080' '8000 8080' "$(q "$gw | .toPorts[].ports[].port | select(. == \"8000\" or . == \"8080\")" "$nb")"
echo 'OPENCLOUD_ESSAI_CONTRACT=PASS'
