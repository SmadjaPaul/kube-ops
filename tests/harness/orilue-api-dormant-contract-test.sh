#!/usr/bin/env bash
# PLT-1021 : contrat de l'API de lecture Orilue, preparee mais dormante (docs/operations/orilue-api.md).
# 1. Image epinglee par digest, toujours. Import par une racine, replica ou client Authentik charge : refuse.
# 2. Client Authentik et reglages de l'API coherents (emetteur, audience, azp, portee, duree).
# 3. Pod durci, reseau ferme, aucune route ni secret en clair.
# Statique, sans cluster ni reseau ; fixtures en mktemp, chacune refusee pour son propre code.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$repo_root"
for tool in yq kustomize; do
  command -v "$tool" >/dev/null || { echo "ERROR: $tool is required" >&2; exit 2; }
done
tmp="$(mktemp -d "${TMPDIR:-/tmp}/orilue-api.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
api=k8s/optional/orilue-api
cluster=k8s/infrastructure/database/pg-shared-homelab/cluster.yaml
clusterwide=k8s/infrastructure/network/policies/clusterwide/allow-cluster-essentials.yaml
# 1 = dormante. Seule la PR d'activation decidee par Paul met 0 ; les autres regles restent.
dormant=1
loaded=k8s/infrastructure/auth/authentik/extra/blueprints/apps-orilue-api.yaml

violation() { echo "VIOLATION $1" >>"$tmp/violations.txt"; }
check() { # <code> <expression yq> <fichier> : l'expression doit etre vraie
  yq -e "$2" "$3" >/dev/null 2>&1 || violation "$1"
}
env_of() { yq -r ".spec.template.spec.containers[0].env[] | select(.name == \"$1\") | .value" "$tmp/deployment.yaml"; }

analyze() { # <racine>
  local root="$1" blueprint="$1/$api/authentik-blueprint.staged.yaml" kinds image slug client wired=0
  : >"$tmp/violations.txt"
  [ ! -f "$root/$loaded" ] || { blueprint="$root/$loaded"; wired=1; }
  kustomize build "$root/$api" >"$tmp/app.yaml" || { violation render-app; return; }
  kustomize build "$root/$api/database" >"$tmp/db.yaml" || { violation render-db; return; }

  # Liste fermee des objets : ni Service, ni route, ni RBAC, ni Secret, ni PVC.
  kinds="$(yq eval-all -r '.kind' "$tmp/app.yaml" "$tmp/db.yaml" | grep -v '^---$' | sort | tr '\n' ' ')"
  [ "$kinds" = "CiliumNetworkPolicy CiliumNetworkPolicy Deployment ExternalSecret ExternalSecret ExternalSecret Password " ] || violation "unexpected-kind"

  yq 'select(.kind == "Deployment")' "$tmp/app.yaml" >"$tmp/deployment.yaml"
  yq 'select(.kind == "CiliumNetworkPolicy")' "$tmp/app.yaml" >"$tmp/cnp.yaml"

  # Dormance : toute reference au dossier (hors lui-meme, k8s/optional/kustomization.yaml compris) ou
  # generateur large sur k8s/optional.
  if grep -rlE 'optional/(orilue-api|\*)|orilue-api/|^[[:space:]]*-[[:space:]].*orilue-api' "$root/k8s" --include='*.yaml' --include='*.yml' --include='*.json' --include='*.tmpl' |
    grep -vF "$root/$api/" >"$tmp/references.txt"; then wired=1; fi
  image="$(yq -r '.spec.template.spec.containers[0].image' "$tmp/deployment.yaml")"
  [[ "$image" =~ ^ghcr\.io/smadjapaul/orilue-api(:[A-Za-z0-9._-]+)?@sha256:[0-9a-f]{64}$ ]] || violation image-not-pinned
  if [ "$dormant" = 1 ]; then
    [ "$wired" = 0 ] || violation wired-while-dormant
    check replicas-while-dormant '.spec.replicas == 0' "$tmp/deployment.yaml"
  fi
  # Dormante apres PLT-1022 : CNPG ne supprime que les roles declares absent ; retirer l'entree les laisserait.
  if [ "$dormant" = 1 ]; then
    check roles-not-absent '[.spec.managed.roles[] | select(.name == "orilue_owner" or .name == "orilue_runtime" or .name == "orilue_ingestion" or .name == "orilue_api") | select(.ensure == "absent")] | length == 4' "$root/$cluster"
  fi
  # Les politiques Cilium s'additionnent : sans cette exclusion, DNS "*" reste ouvert malgre la liste ci-dessous.
  if [ "$wired" = 1 ]; then
    check clusterwide-dns 'select(.metadata.name == "clusterwide-dns-kubeapi") | [.spec.endpointSelector.matchExpressions[] | select(.key == "k8s:app.kubernetes.io/name" and .operator == "NotIn") | .values[] | select(. == "orilue-api")] | length == 1' "$root/$clusterwide"
  fi
  state="wired=$wired replicas=$(yq -r '.spec.replicas' "$tmp/deployment.yaml")"

  # Pod : non root, durci, borne ; un seul conteneur.
  check one-container '(.spec.template.spec.containers | length) == 1 and .spec.template.spec.initContainers == null' "$tmp/deployment.yaml"
  check run-as-root '.spec.template.spec.securityContext.runAsNonRoot == true and .spec.template.spec.securityContext.runAsUser > 0' "$tmp/deployment.yaml"
  check weak-container '.spec.template.spec.containers[0].securityContext | (.allowPrivilegeEscalation == false and .readOnlyRootFilesystem == true and .capabilities.drop[0] == "ALL")' "$tmp/deployment.yaml"
  check service-account-token '.spec.template.spec.automountServiceAccountToken == false' "$tmp/deployment.yaml"
  check no-resources '.spec.template.spec.containers[0].resources | (.requests.cpu != null and .requests.memory != null and .limits.cpu != null and .limits.memory != null)' "$tmp/deployment.yaml"
  check literal-secret '[.spec.template.spec.containers[0].env[] | select(.name | test("(?i)password|secret|token|key$"))] | length == 0' "$tmp/deployment.yaml"
  check wrong-login '[select(.kind == "ExternalSecret")][0].spec.target.template.data | (.PGUSER == "orilue_api" and .PGPASSWORD == "{{ .password }}")' <(yq 'select(.kind == "ExternalSecret" and .metadata.name == "orilue-api-db")' "$tmp/app.yaml")
  # Image privee : meme cle Doppler que factory-review, lue par le kubelet seul.
  check pull-secret '.spec.template.spec | ((.imagePullSecrets | map(.name) | join(",")) == "orilue-api-ghcr-pull" and (.volumes == null) and ([.containers[0].envFrom[].secretRef.name] | join(",")) == "orilue-api-db")' "$tmp/deployment.yaml"
  check pull-secret '.spec | (.secretStoreRef.name == "doppler-cluster" and .target.name == "orilue-api-ghcr-pull" and .target.template.type == "kubernetes.io/dockerconfigjson" and (.data | length) == 1 and .data[0].remoteRef.key == "APP_FACTORY_ARC_GHCR_READ_TOKEN")' <(yq 'select(.kind == "ExternalSecret" and .metadata.name == "orilue-api-ghcr-pull")' "$tmp/app.yaml")

  # Reseau : entree du seul noeud local (sondes), sortie en liste fermee, API Kubernetes et LAN refuses.
  check ingress-open '(.spec.ingress | length) == 1 and (.spec.ingress[0].fromEntities | join(",")) == "host" and .spec.ingress[0].fromEndpoints == null and .spec.ingress[0].fromCIDRSet == null' "$tmp/cnp.yaml"
  check egress-open '(.spec.egress | length) == 4 and ([.spec.egress[] | select(.toEntities != null or .toFQDNs != null or .toCIDR != null or .toPorts == null)] | length) == 0 and ([.spec.egress[].toCIDRSet[]?.cidr] | join(",")) == "10.0.20.192/32" and ([.spec.egress[].toEndpoints[]?.matchLabels."k8s:io.kubernetes.pod.namespace"] | join(",")) == "kube-system,databases,auth"' "$tmp/cnp.yaml"
  # Le serveur Authentik seul, ni worker ni autre composant (modele mcp-gateway).
  check authentik-component '[.spec.egress[].toEndpoints[]?.matchLabels | select(."k8s:io.kubernetes.pod.namespace" == "auth") | ."app.kubernetes.io/component"] | join(",") == "server"' "$tmp/cnp.yaml"
  check no-egress-deny '([.spec.egressDeny[].toEntities[]?] | join(",")) == "kube-apiserver" and ([.spec.egressDeny[].toCIDRSet[]? | .cidr + "-" + (.except | join(","))] | join(";")) == "10.0.0.0/8-10.0.20.192/32"' "$tmp/cnp.yaml"
  if grep -rqE '^[^#]*(policyCIDRMatchMode|policy-cidr-match-mode)' "$root/k8s/infrastructure/network/cilium" --include='*.yaml' --exclude-dir=charts 2>/dev/null; then violation cidr-matches-pods; fi
  check dns-open '([.spec.egress[].toPorts[].rules.dns[]? | (.matchName // "pattern")] | join(",")) == "pg-shared-homelab-rw.databases.svc.cluster.local,auth.smadja.dev"' "$tmp/cnp.yaml"
  check dns-search-list '[.spec.template.spec.dnsConfig.options[] | select(.name == "ndots" and .value == "1")] | length == 1' "$tmp/deployment.yaml"
  # Cote base : une seule source (les pods de l'API), un seul cluster, le seul port PostgreSQL.
  check database-policy 'select(.kind == "CiliumNetworkPolicy") | (.metadata.namespace == "databases" and (.spec | keys | join(",")) == "endpointSelector,ingress" and (.spec.endpointSelector | to_json(0)) == "{\"matchLabels\":{\"cnpg.io/cluster\":\"pg-shared-homelab\"}}" and (.spec.ingress | to_json(0)) == "[{\"fromEndpoints\":[{\"matchLabels\":{\"app.kubernetes.io/name\":\"orilue-api\",\"k8s:io.kubernetes.pod.namespace\":\"orilue\"}}],\"toPorts\":[{\"ports\":[{\"port\":\"5432\",\"protocol\":\"TCP\"}]}]}]")' "$tmp/db.yaml"

  # Authentik <-> API : les controles du verificateur d'Orilue (iss, aud, azp, scope, RS256).
  yq '.entries[] | select(.model == "authentik_providers_oauth2.oauth2provider") | .attrs' "$blueprint" >"$tmp/provider.yaml"
  slug="$(yq -r '.entries[] | select(.model == "authentik_core.application") | .identifiers.slug' "$blueprint")"
  client="$(yq -r '.client_id' "$tmp/provider.yaml")"
  [ "$(env_of ORILUE_OIDC_ISSUER)" = "https://auth.smadja.dev/application/o/$slug/" ] || violation issuer-mismatch
  [ "$(env_of ORILUE_OIDC_JWKS_URL)" = "https://auth.smadja.dev/application/o/$slug/jwks/" ] || violation jwks-mismatch
  [ "$(env_of ORILUE_OIDC_AUDIENCE)" = "$client" ] || violation audience-mismatch
  [ "$(env_of ORILUE_OIDC_AUTHORIZED_PARTIES)" = "$client" ] || violation azp-mismatch
  [ "$(env_of ORILUE_READ_SCOPE)" = "$(yq -r '.entries[] | select(.model == "authentik_providers_oauth2.scopemapping") | .attrs.scope_name' "$blueprint")" ] || violation scope-mismatch
  check shared-issuer '.issuer_mode == "per_provider"' "$tmp/provider.yaml"
  check unstable-subject '.sub_mode == "hashed_user_id"' "$tmp/provider.yaml"
  check no-signing-key '.signing_key != null' "$tmp/provider.yaml"
  check long-token '.access_token_validity | test("^minutes=([1-9]|10)$")' "$tmp/provider.yaml"
  check extra-grant '(.grant_types | join(",")) == "authorization_code" and .refresh_token_validity == null' "$tmp/provider.yaml"
  check stored-secret '.client_type == "public" and .client_secret == null' "$tmp/provider.yaml"
  check open-access '[.entries[] | select(.model == "authentik_policies.policybinding") | .identifiers | has("group")] | (length > 0 and all)' "$blueprint"
}

expect_refused() { # <code> <fichier> <expression sed>
  rm -rf "$tmp/bad"
  mkdir -p "$tmp/bad/k8s/optional"
  cp -R "$repo_root/$api" "$tmp/bad/k8s/optional/"
  # Etat dormant de reference, quel que soit l'etat reel du depot.
  sed -i.bak -E 's|^( *replicas: ).*|\10|' "$tmp/bad/$api/deployment.yaml"
  [ -f "$tmp/bad/$api/authentik-blueprint.staged.yaml" ] ||
    cp "$repo_root/$loaded" "$tmp/bad/$api/authentik-blueprint.staged.yaml"
  mkdir -p "$tmp/bad/$(dirname "$2")"
  if [ -f "$tmp/bad/$2" ]; then
    cp "$tmp/bad/$2" "$tmp/before"
    sed -i.bak "$3" "$tmp/bad/$2"
    if cmp -s "$tmp/before" "$tmp/bad/$2"; then echo "SELF-TEST FAIL: $1: fixture unchanged" >&2; exit 1; fi
  else
    printf '%s\n' "$3" >"$tmp/bad/$2"
  fi
  analyze "$tmp/bad"
  grep -qx "VIOLATION $1" "$tmp/violations.txt" ||
    { echo "SELF-TEST FAIL: variant $1 not refused:" >&2; cat "$tmp/violations.txt" >&2; exit 1; }
}

analyze "$repo_root"
if [ -s "$tmp/violations.txt" ]; then
  cat "$tmp/violations.txt" >&2
  echo "ORILUE_API=FAIL" >&2
  exit 1
fi
real_state="dormant=$dormant $state"
dormant=1 # les contre-exemples jugent toujours les regles de dormance

deploy="$api/deployment.yaml" cnp="$api/networkpolicy.yaml" bp="$api/authentik-blueprint.staged.yaml"
expect_refused roles-not-absent "$cluster" 'spec: {managed: {roles: [{name: orilue_owner, ensure: absent}, {name: orilue_runtime, ensure: absent}, {name: orilue_ingestion, ensure: absent}, {name: orilue_api, ensure: present}]}}'
expect_refused wired-while-dormant k8s/applications/platform/orilue/kustomization.yaml 'resources: [../../../optional/orilue-api]'
expect_refused wired-while-dormant k8s/bootstrap/argocd-root/x-applicationset.yaml '- path: k8s/optional/*'
expect_refused wired-while-dormant k8s/optional/kustomization.yaml '  - orilue-api'
expect_refused wired-while-dormant k8s/applications/platform/x/applicationset.template.json '{"path": "k8s/optional/orilue-api"}'
expect_refused wired-while-dormant k8s/applications/platform/x/applicationset.tmpl 'path: k8s/optional/orilue-api'
expect_refused replicas-while-dormant "$deploy" 's/replicas: 0/replicas: 1/'
expect_refused image-not-pinned "$deploy" 's/@sha256:[0-9a-f]*//'
expect_refused pull-secret "$deploy" '/imagePullSecrets:/d'
expect_refused pull-secret "$api/externalsecret.yaml" 's/APP_FACTORY_ARC_GHCR_READ_TOKEN/AUTRE_CLE/'
expect_refused authentik-component "$cnp" 's/, app.kubernetes.io\/component: server//'
expect_refused unexpected-kind "$api/externalsecret.yaml" 's/^kind: ExternalSecret/kind: HTTPRoute/'
expect_refused run-as-root "$deploy" 's/runAsNonRoot: true/runAsNonRoot: false/'
expect_refused weak-container "$deploy" 's/readOnlyRootFilesystem: true/readOnlyRootFilesystem: false/'
expect_refused service-account-token "$deploy" 's/automountServiceAccountToken: false/automountServiceAccountToken: true/'
expect_refused no-resources "$deploy" 's/, memory: 512Mi//'
expect_refused literal-secret "$deploy" 's/PYTHONDONTWRITEBYTECODE/PGPASSWORD/'
expect_refused wrong-login "$api/externalsecret.yaml" 's/PGUSER: orilue_api/PGUSER: orilue/'
expect_refused ingress-open "$cnp" 's/fromEntities: \[host\]/fromEntities: [host, ingress]/'
expect_refused egress-open "$cnp" 's|toCIDRSet: \[{cidr: 10.0.20.192/32}\]|toCIDRSet: [{cidr: 0.0.0.0/0}]|'
expect_refused no-egress-deny "$cnp" 's/\[kube-apiserver\]/[health]/'
expect_refused clusterwide-dns k8s/applications/platform/orilue/kustomization.yaml 'resources: [../../../optional/orilue-api]'
expect_refused cidr-matches-pods k8s/infrastructure/network/cilium/values.yaml 'policyCIDRMatchMode: [pods]'
expect_refused dns-open "$cnp" 's/{matchName: auth.smadja.dev}/{matchPattern: "*"}/'
expect_refused dns-search-list "$deploy" 's/value: "1"}\]/value: "5"}]/'
expect_refused database-policy "$api/database/networkpolicy.yaml" 's/cluster: pg-shared-homelab/cluster: autre/'
expect_refused database-policy "$api/database/networkpolicy.yaml" 's/, app.kubernetes.io\/name: orilue-api//'
expect_refused database-policy "$api/database/networkpolicy.yaml" 's/"5432"/"8000"/'
expect_refused issuer-mismatch "$bp" 's/slug: orilue-api/slug: orilue/'
expect_refused audience-mismatch "$bp" 's/client_id: orilue-api/client_id: autre/'
expect_refused azp-mismatch "$deploy" 's/AUTHORIZED_PARTIES, value: orilue-api/AUTHORIZED_PARTIES, value: autre/'
expect_refused scope-mismatch "$bp" 's/scope_name: orilue.read/scope_name: orilue.all/'
expect_refused long-token "$bp" 's/minutes=5/minutes=60/'
expect_refused extra-grant "$bp" 's/\[authorization_code\]/[authorization_code, refresh_token]/'
expect_refused stored-secret "$bp" 's/client_type: public/client_type: confidential/'

echo "ORILUE_API=PASS $real_state (self-test ok)"
