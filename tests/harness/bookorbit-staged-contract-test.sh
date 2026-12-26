#!/usr/bin/env bash
set -euo pipefail
root=k8s/applications/media
pkg="$root/bookorbit"
oidc_blueprint=k8s/infrastructure/auth/authentik/extra/blueprints/apps-bookorbit.yaml
oidc_secret=k8s/infrastructure/auth/authentik/extra/bookorbit-oidc-externalsecret.yaml
assert_contains() {
  local needle=$1
  local file=$2
  if ! grep -Fq -- "$needle" "$file"; then
    echo "BOOKORBIT_STAGE=FAIL: missing '$needle' in $file" >&2
    return 1
  fi
}

# PLT-394 : l'app est declaree par son descripteur (Application app-bookorbit).
assert_contains 'name: bookorbit' "$root/bookorbit/argocd-app.yaml"
assert_contains 'ghcr.io/bookorbit/bookorbit:3.13.0@sha256:35efa51e56a50dc37df2d864da497395f3900cf8dd747ce8d8dc12e721b3d898' "$pkg/app.yaml"
assert_contains 'value: /data/book-dock' "$pkg/app.yaml"
# Valeur exacte : l'ancienne racine /data/media/books ne doit pas passer.
browse_root=$(awk '/- name: LIBRARY_BROWSE_ROOT$/ { getline; print $2 }' "$pkg/app.yaml")
if [ "$browse_root" != /data/media ]; then
  echo "BOOKORBIT_STAGE=FAIL: LIBRARY_BROWSE_ROOT must be exactly /data/media" >&2
  exit 1
fi
assert_contains 'APP_BOOKORBIT_BOOK_REQUEST_ENCRYPTION_KEY' "$pkg/external-secret.yaml"
assert_contains 'APP_BOOKORBIT_JWT_SECRET' "$pkg/external-secret.yaml"
assert_contains 'APP_BOOKORBIT_AI_ENCRYPTION_KEY' "$pkg/external-secret.yaml"
# Velero must back up only the BookOrbit data volume, not the shared 2-TiB media.
if ! grep -Eq '^[[:space:]]*backup\.velero\.io/backup-volumes:[[:space:]]*"?data"?[[:space:]]*(#.*)?$' "$pkg/app.yaml"; then
  echo "BOOKORBIT_BACKUP_SCOPE=FAIL: backup-volumes must be exactly 'data'" >&2
  exit 1
fi
velero=k8s/infrastructure/controllers/velero/schedules/daily-bookorbit.yaml
assert_contains 'defaultVolumesToFsBackup: false' "$velero"
assert_contains 'snapshotVolumes: false' "$velero"
if grep -Eq 'defaultVolumesToFsBackup: true|backup\.velero\.io/backup-volumes: (media|data,media)' "$velero" "$pkg/app.yaml"; then
  echo "BOOKORBIT_BACKUP_SCOPE=FAIL: shared media volume may be backed up" >&2
  exit 1
fi
assert_contains 'bookorbit-postgresql' "$pkg/database.yaml"
assert_contains 'bookorbit-postgresql-weekly' "$pkg/backup.yaml"
assert_contains 'R2_CNPG_WRITER_ACCESS_KEY_ID' "$pkg/backup.yaml"
assert_contains 'R2_CNPG_WRITER_SECRET_ACCESS_KEY' "$pkg/backup.yaml"
assert_contains 'bookorbit-r2-store' "$pkg/database.yaml"
assert_contains 'storageLocation: r2' "$velero"
if grep -Eqi 'HETZNER|hetzner|your-objectstorage' "$pkg/backup.yaml" "$pkg/database.yaml" "$velero"; then
  echo "BOOKORBIT_STAGE=FAIL: BookOrbit backups must target R2 only, not Hetzner" >&2
  exit 1
fi
# PRD-122 : seule exposition admise = deux HTTPRoute (livres, et book l'ancien nom) sur internal + external,
# publiee par le tunnel Cloudflare (homelab-infra D-2026-11-30-03 : l'exposition n'exige pas
# Cloudflare Access, l'authentification BookOrbit reste le seul controle ; Access, MANDAT 28,
# reste permis et facultatif). L'ancien nom n'est servi nulle part.
command -v yq >/dev/null || { echo "BOOKORBIT_EXPOSURE=FAIL: yq required" >&2; exit 1; }
assert_equals() {
  if [[ $2 != "$3" ]]; then
    echo "BOOKORBIT_EXPOSURE=FAIL: $1: expected '$3', got '$2'" >&2
    return 1
  fi
}
route='select(.kind == "HTTPRoute")'
assert_equals 'route count' "$(yq -N "$route | .metadata.name" "$pkg"/*.yaml)" $'bookorbit\nbookorbit-ancien'
for pair in bookorbit=livres bookorbit-ancien=book; do
  named="$route | select(.metadata.name == \"${pair%=*}\")"
  assert_equals "parents ${pair%=*}" "$(yq -N "$named | .spec.parentRefs[] | .namespace + \"/\" + .name" "$pkg/app.yaml" | sort | paste -sd, -)" 'gateway/external,gateway/internal'
  assert_equals "hostnames ${pair%=*}" "$(yq -N "$named | .spec.hostnames[]" "$pkg/app.yaml")" "${pair#*=}.smadja.dev"
done
assert_contains 'smadja.cloudflareaccess.com' "$pkg/app.yaml"
assert_contains 'Rollback: remove `external` first' "$pkg/app.yaml"
# PRD-139 / D-2026-11-30-03 : les commentaires de l'app doivent citer la decision en vigueur
# (tunnel sans Cloudflare Access obligatoire) et ne plus porter les formules remplacees.
for doc in "$pkg/app.yaml" "$pkg/app-test.yaml" "$pkg/README.md"; do
  assert_contains 'D-2026-11-30-03' "$doc"
done
if grep -rEqi 'only behind the cloudflare access|derriere Cloudflare Access|prealable au merge' "$pkg"; then
  echo "BOOKORBIT_EXPOSURE=FAIL: a comment of $pkg still states the mandatory Cloudflare Access rule (D-2026-11-30-03)" >&2
  exit 1
fi
for variable in APP_URL CLIENT_URL; do
  assert_equals "$variable" "$(yq -N "select(.kind == \"Deployment\") | .spec.template.spec.containers[0].env[] | select(.name == \"$variable\") | .value" "$pkg/app.yaml")" 'https://livres.smadja.dev'
done
assert_contains 'auth_probe: /api/v1/opds' "$pkg/app-test.yaml"
if grep -rFq -- 'bookorbit.smadja.dev' k8s; then
  echo "BOOKORBIT_EXPOSURE=FAIL: former hostname bookorbit.smadja.dev still referenced under k8s/" >&2
  exit 1
fi
assert_equals 'OIDC redirect URIs' "$(grep -o '{url: [^,]*' "$oidc_blueprint" | tr -d '"' | paste -sd' ' -)" \
  '{url: https://book.smadja.dev/oauth2-callback {url: https://livres.smadja.dev/oauth2-callback {url: bookorbit://oauth2-callback'
assert_contains 'meta_launch_url: https://livres.smadja.dev' "$oidc_blueprint"
assert_contains 'OIDC' "$pkg/README.md"
# PRD-123/#2605: desired-state admission is current; user workflow remains unproven.
assert_contains 'admitted in desired state' "$pkg/README.md"
assert_contains 'user workflow NOT_PROVEN' "$pkg/README.md"
# Decypharr references must stay explicitly historical, not imply current integration.
assert_contains 'Historical only: BookOrbit 3.2 / Decypharr v2.5' "$pkg/README.md"
assert_contains 'client_id: bookorbit' "$oidc_blueprint"
assert_contains 'client_secret: !Env BOOKORBIT_CLIENT_SECRET' "$oidc_blueprint"
assert_contains 'https://book.smadja.dev/oauth2-callback' "$oidc_blueprint"
assert_contains 'https://livres.smadja.dev/oauth2-callback' "$oidc_blueprint"
assert_contains 'bookorbit://oauth2-callback' "$oidc_blueprint"
assert_contains 'APP_BOOKORBIT_OIDC_CLIENT_SECRET' "$oidc_secret"
assert_contains 'apps-bookorbit.yaml' k8s/infrastructure/auth/authentik/extra/kustomization.yml
assert_contains 'bookorbit-oidc-externalsecret.yaml' k8s/infrastructure/auth/authentik/extra/kustomization.yml
if grep -Eq 'client_id: bookorbit-v36-staged|APP_BOOKORBIT_OAUTH_CLIENT_SECRET|bookorbit-authentik-(blueprint|secret)\.staged' \
  "$oidc_blueprint" "$oidc_secret"; then
  echo "BOOKORBIT_ADMISSION=FAIL: staged OIDC contract remains referenced" >&2
  exit 1
fi
echo "BOOKORBIT_ADMITTED=PASS (STATIC_ONLY; NO RUNTIME PROOF)"
