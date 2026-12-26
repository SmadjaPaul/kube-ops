#!/usr/bin/env bash
set -euo pipefail
# grep : 0 = trouvé, 1 = rien, 2 et plus = erreur, qui fait échouer le contrôle.
found() {
  local rc=0
  grep "$@" >/dev/null || rc=$?
  [[ $rc -le 1 ]] || { echo "found: grep en erreur (code $rc)" >&2; exit "$rc"; }
  return "$rc"
}
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
blueprint="$repo/k8s/infrastructure/auth/authentik/extra/blueprints/apps-miniflux.yaml"
external="$repo/k8s/infrastructure/auth/authentik/extra/secrets.yml"
extra="$repo/k8s/infrastructure/auth/authentik/extra/kustomization.yml"
values="$repo/k8s/infrastructure/auth/authentik/values.yaml"
app="$repo/k8s/applications/catalog/miniflux/externalsecret.yaml"
ci_list="$repo/scripts/check-bash-tests-ci.list"

grep -Fq 'url: https://actualites.smadja.dev/oauth2/oidc/callback, matching_mode: strict' "$blueprint"
grep -Fq 'url: https://rss.smadja.dev/oauth2/oidc/callback, matching_mode: strict' "$blueprint"
# Un nom, une route : seul actualites est sur `external` ; l'ancien nom rss reste interne.
routes="$(yq -o=json -I=0 '.' "$repo/k8s/applications/catalog/miniflux/service-route.yaml" |
  jq -sc '[.[] | select(.kind == "HTTPRoute") | [.metadata.name, .spec.hostnames, [.spec.parentRefs[].name]]] | sort')"
[[ "$routes" == '[["miniflux",["rss.smadja.dev"],["internal"]],["miniflux-actualites",["actualites.smadja.dev"],["internal","external"]]]' ]] ||
  { echo "routes Miniflux inattendues : $routes" >&2; exit 1; }
grep -Fq 'BASE_URL, value: "https://actualites.smadja.dev"' "$repo/k8s/applications/catalog/miniflux/deployment.yaml"
grep -Fq 'client_id: miniflux' "$blueprint"
grep -Fq 'client_secret: !Env MINIFLUX_OIDC_CLIENT_SECRET' "$blueprint"
grep -Fq '[scope_name, "groups"]' "$blueprint"
grep -Fq '[name, "family"]' "$blueprint"
grep -Fq '[name, "authentik-admins"]' "$blueprint"
# PRD-151b : active via GitOps ; le label instantiate=false empecherait l'instanciation.
if grep -Fq 'blueprints.goauthentik.io/instantiate' "$blueprint"; then
  echo 'Miniflux blueprint must not opt out of instantiation' >&2
  exit 1
fi
# PRD-151 (D-2026-11-20-04) : plus aucune cle Doppler ; secret client genere dans le cluster.
if grep -Eq 'APP_MINIFLUX|authentik-blueprint-miniflux' "$external" "$values" "$app"; then
  echo 'Miniflux OIDC must not read Doppler (secret generated in the cluster)' >&2
  exit 1
fi
source_es="$repo/k8s/infrastructure/auth/authentik/extra/miniflux-oidc-externalsecret.yaml"
rbac="$repo/k8s/infrastructure/auth/authentik/extra/eso-k8s-reader-rbac.yaml"
grep -Fq 'kind: Password' "$source_es"
grep -Fq 'refreshPolicy: CreatedOnce' "$source_es"
grep -Fq 'creationPolicy: Orphan' "$source_es"
grep -Fq 'MINIFLUX_OIDC_CLIENT_SECRET: "{{ .password }}"' "$source_es"
grep -Fq -- '- oidc-miniflux' "$rbac"
grep -Fq './miniflux-oidc-externalsecret.yaml' "$extra" || grep -Fq 'miniflux-oidc-externalsecret.yaml' "$extra"
if found -E 'remoteRef:.*optional:' "$external"; then
  echo 'ESO remoteRef does not support optional; isolate the optional Secret instead' >&2
  exit 1
fi
grep -Fq -- '- ./blueprints/apps-miniflux.yaml' "$extra"
sed -n '/^configMapGenerator:/,$p' "$extra" | grep -Fq -- '- ./blueprints/apps-miniflux.yaml'
grep -Fq 'application	miniflux' "$repo/k8s/infrastructure/auth/authentik/extra/authentik-objects.inventory.tsv"
grep -Fq 'name: authentik-blueprint-oidc-existing' "$values"
grep -Fq 'authentik-blueprint-oidc-existing' "$values"
grep -Fq 'name: oidc-miniflux' "$values"
grep -A2 -F 'name: oidc-miniflux' "$values" | grep -Fq 'optional: true'
grep -F 'secret.reloader.stakater.com/reload:' "$values" | grep -Eq '(^|,)oidc-miniflux(,|")'
grep -Fq 'Activation par Git' "$repo/docs/operations/miniflux-oidc-prd-151.md"
grep -Fq '/application/o/miniflux/' "$repo/docs/operations/miniflux-oidc-prd-151.md"
grep -Fq 'OAUTH2_REDIRECT_URL, value: "https://actualites.smadja.dev/oauth2/oidc/callback"' "$repo/k8s/applications/catalog/miniflux/deployment.yaml"
grep -Fq 'application/o/miniflux/' "$repo/k8s/applications/catalog/miniflux/deployment.yaml"
# PRD-51 : le scope `groups` doit etre demande, sinon la claim n'arrive pas et personne n'est admin.
grep -Fq 'OAUTH2_ADDITIONAL_SCOPES, value: "groups"' "$repo/k8s/applications/catalog/miniflux/deployment.yaml"
# PRD-151c : le Secret miniflux-oidc n'est pas optionnel dans le Deployment Miniflux (Reloader
# ignore la creation d'un Secret ; le pod doit attendre le Secret, pas demarrer sans lui).
grep -Fq 'name: miniflux-oidc, key: OAUTH2_CLIENT_ID }' "$repo/k8s/applications/catalog/miniflux/deployment.yaml"
grep -Fq 'name: miniflux-oidc, key: OAUTH2_CLIENT_SECRET }' "$repo/k8s/applications/catalog/miniflux/deployment.yaml"
if grep -F 'secretKeyRef: { name: miniflux-oidc' "$repo/k8s/applications/catalog/miniflux/deployment.yaml" | grep -F 'optional'; then
  echo 'miniflux-oidc doit rester non optionnel dans le Deployment Miniflux' >&2
  exit 1
fi
shared="$(sed -n '/name: authentik-blueprint-oidc-existing/,/^---/p' "$external")"
if grep -Eq 'MINIFLUX|APP_MINIFLUX' <<<"$shared"; then
  echo 'Miniflux keys must not be part of the shared OIDC ExternalSecret' >&2
  exit 1
fi
for key in APP_GRAFANA_OAUTH_CLIENT_ID APP_IMMICH_OAUTH_CLIENT_ID APP_HASSIO_OAUTH_CLIENT_ID \
  APP_KARAKEEP_OAUTH_CLIENT_ID APP_KUBECTL_OAUTH_CLIENT_ID APP_CLOUDFLARE_OAUTH_CLIENT_ID \
  APP_PINEPODS_OAUTH_CLIENT_ID; do
  grep -Fq "$key" "$external"
done
for client_blueprint in apps-grafana.yaml apps-immich.yaml apps-home-assistant.yaml \
  apps-karakeep.yaml apps-kubernetes.yaml apps-cloudflare.yaml apps-pinepods.yaml; do
  grep -Fq "./blueprints/$client_blueprint" "$extra"
done
grep -Fq 'tests/harness/miniflux-authentik-blueprint-contract-test.sh' "$ci_list"
grep -Fq 'name: k8s-auth' "$app"
grep -Fq 'key: oidc-miniflux' "$app"
grep -Fq 'OAUTH2_CLIENT_ID: miniflux' "$app"
if found -E 'client_secret: [^!]' "$blueprint"; then
  echo 'Miniflux client secret must come from the runtime environment' >&2
  exit 1
fi
echo 'MINIFLUX_AUTHENTIK_BLUEPRINT=PASS'
