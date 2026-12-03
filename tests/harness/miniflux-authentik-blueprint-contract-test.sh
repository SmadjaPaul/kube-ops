#!/usr/bin/env bash
set -euo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
blueprint="$repo/k8s/infrastructure/auth/authentik/extra/blueprints/apps-miniflux.yaml"
external="$repo/k8s/infrastructure/auth/authentik/extra/secrets.yml"
extra="$repo/k8s/infrastructure/auth/authentik/extra/kustomization.yml"
values="$repo/k8s/infrastructure/auth/authentik/values.yaml"
app="$repo/k8s/applications/catalog/miniflux/externalsecret.yaml"
ci_list="$repo/scripts/check-bash-tests-ci.list"

grep -Fq 'url: https://rss.smadja.dev/oauth2/oidc/callback, matching_mode: strict' "$blueprint"
grep -Fq 'client_id: !Env MINIFLUX_OIDC_CLIENT_ID' "$blueprint"
grep -Fq 'client_secret: !Env MINIFLUX_OIDC_CLIENT_SECRET' "$blueprint"
grep -Fq '[scope_name, "groups"]' "$blueprint"
grep -Fq '[name, "family"]' "$blueprint"
grep -Fq '[name, "authentik-admins"]' "$blueprint"
grep -Fq 'blueprints.goauthentik.io/instantiate: "false"' "$blueprint"
grep -Fq 'name: authentik-blueprint-miniflux' "$external"
grep -Fq "remoteRef: { key: 'APP_MINIFLUX_OIDC_CLIENT_ID' }" "$external"
grep -Fq "remoteRef: { key: 'APP_MINIFLUX_OIDC_CLIENT_SECRET' }" "$external"
if rg -n 'remoteRef:.*optional:' "$external"; then
  echo 'ESO remoteRef does not support optional; isolate the optional Secret instead' >&2
  exit 1
fi
if grep -Fq './blueprints/apps-miniflux.yaml' "$extra"; then
  echo 'Miniflux blueprint must stay out of Authentik active ConfigMap until owner activation' >&2
  exit 1
fi
grep -Fq 'name: authentik-blueprint-oidc-existing' "$values"
grep -Fq 'authentik-blueprint-oidc-existing' "$values"
grep -Fq 'name: authentik-blueprint-miniflux' "$values"
grep -A2 -F 'name: authentik-blueprint-miniflux' "$values" | grep -Fq 'optional: true'
grep -F 'secret.reloader.stakater.com/reload:' "$values" | grep -Eq '(^|,)authentik-blueprint-miniflux(,|")'
grep -Fq '**Internal / Interne**' "$repo/docs/operations/miniflux-oidc-prd-151.md"
grep -Fq 'ne figure pas dans la liste des chemins locaux' "$repo/docs/operations/miniflux-oidc-prd-151.md"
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
grep -Fq 'secretKey: OAUTH2_CLIENT_ID' "$app"
grep -Fq 'key: APP_MINIFLUX_OIDC_CLIENT_ID' "$app"
grep -Fq 'key: APP_MINIFLUX_OIDC_CLIENT_SECRET' "$app"
if rg -n 'client_secret: [^!]' "$blueprint"; then
  echo 'Miniflux client secret must come from the runtime environment' >&2
  exit 1
fi
echo 'MINIFLUX_AUTHENTIK_BLUEPRINT=PASS'
