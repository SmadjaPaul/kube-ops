#!/usr/bin/env bash
set -euo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
blueprint="$repo/k8s/infrastructure/auth/authentik/extra/blueprints/apps-miniflux.yaml"
external="$repo/k8s/infrastructure/auth/authentik/extra/secrets.yml"
extra="$repo/k8s/infrastructure/auth/authentik/extra/kustomization.yml"
values="$repo/k8s/infrastructure/auth/authentik/values.yaml"
app="$repo/k8s/applications/catalog/miniflux/externalsecret.yaml"

grep -Fq 'url: https://rss.smadja.dev/oauth2/oidc/callback, matching_mode: strict' "$blueprint"
grep -Fq 'client_id: !Env MINIFLUX_OIDC_CLIENT_ID' "$blueprint"
grep -Fq 'client_secret: !Env MINIFLUX_OIDC_CLIENT_SECRET' "$blueprint"
grep -Fq '[scope_name, "groups"]' "$blueprint"
grep -Fq '[name, "family"]' "$blueprint"
grep -Fq '[name, "authentik-admins"]' "$blueprint"
grep -Fq 'APP_MINIFLUX_OIDC_CLIENT_ID' "$external"
grep -Fq 'APP_MINIFLUX_OIDC_CLIENT_SECRET' "$external"
grep -Fq './blueprints/apps-miniflux.yaml' "$extra"
grep -Fq 'name: authentik-blueprint-oidc-existing' "$values"
grep -Fq 'authentik-blueprint-oidc-existing' "$values"
grep -Fq 'secretKey: OAUTH2_CLIENT_ID' "$app"
grep -Fq 'key: APP_MINIFLUX_OIDC_CLIENT_ID' "$app"
grep -Fq 'key: APP_MINIFLUX_OIDC_CLIENT_SECRET' "$app"
if rg -n 'client_secret: [^!]' "$blueprint"; then
  echo 'Miniflux client secret must come from the runtime environment' >&2
  exit 1
fi
echo 'MINIFLUX_AUTHENTIK_BLUEPRINT=PASS'
