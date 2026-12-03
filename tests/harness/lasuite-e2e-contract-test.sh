#!/usr/bin/env bash
set -euo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
kustomize build "$repo/k8s/optional" >"$tmp/rendered.yaml"
rendered="$tmp/rendered.yaml"

for required in \
  'name: e2e-lasuite' \
  'namespace: e2e-lasuite' \
  'name: e2e-personal-docs' \
  'name: e2e-personal-drive' \
  'name: e2e-personal-office' \
  'name: e2e-lasuite-docs-db' \
  'name: e2e-lasuite-drive-db' \
  'name: e2e-lasuite-yhub-db' \
  'docs-e2e.smadja.dev' \
  'drive-e2e.smadja.dev' \
  'office-e2e.smadja.dev' \
  'destinationPath: s3://homelab-backup-cnpg/lasuite-e2e' \
  'R2_LASUITE_E2E_DOCS_ACCESS_KEY_ID' \
  'R2_LASUITE_E2E_DRIVE_ACCESS_KEY_ID' \
  'R2_LASUITE_E2E_CNPG_ACCESS_KEY_ID' \
  'requests.cpu: "2"' \
  'requests.memory: 6Gi' \
  'limits.memory: 16Gi'; do
  grep -Fq "$required" "$rendered" || { echo "missing E2E contract: $required" >&2; exit 1; }
done

if rg -n \
  'namespace: lasuite$|(^|[[:space:]])docs\.smadja\.dev([:/[:space:]]|$)|(^|[[:space:]])drive\.smadja\.dev([:/[:space:]]|$)|(^|[[:space:]])office\.smadja\.dev([:/[:space:]]|$)|name: personal-(docs|drive|office)(-|$)|name: lasuite-(docs|drive|yhub)-db|AWS_STORAGE_BUCKET_NAME: lasuite-(docs|drive)-media|s3://homelab-backup-cnpg/homelab/lasuite($|[^-])|(^|[[:space:]])automated:' "$rendered"; then
  echo 'production identity, URL, storage scope, or automatic sync leaked into E2E render' >&2
  exit 1
fi

if rg -n 'R2_LASUITE_(DOCS|DRIVE)_(ACCESS_KEY|SECRET_ACCESS_KEY)|R2_CNPG_WRITER_' "$rendered"; then
  echo 'production R2 credentials leaked into E2E render' >&2
  exit 1
fi
if rg -n 'fromEntities:' "$rendered"; then
  echo 'direct ingress entity is not allowed in the private E2E policy' >&2
  exit 1
fi

grep -Fq 'path: k8s/optional' "$repo/k8s/bootstrap/argocd-root/lasuite-e2e-application.yaml"
if rg -n '^[[:space:]]+automated:' "$repo/k8s/bootstrap/argocd-root/lasuite-e2e-application.yaml"; then
  echo 'lasuite-e2e Argo Application must remain manual-sync' >&2
  exit 1
fi
blueprint="$repo/k8s/infrastructure/auth/authentik/extra/blueprints/apps-lasuite-e2e.yaml"
grep -Fq 'https://docs-e2e.smadja.dev/api/v1.0/callback/' "$blueprint"
grep -Fq 'https://drive-e2e.smadja.dev/api/v1.0/callback/' "$blueprint"
grep -Fq 'client_id: lasuite-docs-e2e' "$blueprint"
grep -Fq 'client_id: lasuite-drive-e2e' "$blueprint"
grep -Fq '[scope_name, "groups"]' "$blueprint"
grep -Fq '[name, "family"]' "$blueprint"
grep -Fq '[name, "authentik-admins"]' "$blueprint"
grep -Fq 'oidc-e2e-lasuite--docs' "$repo/k8s/infrastructure/auth/authentik/extra/eso-k8s-reader-rbac.yaml"
grep -Fq 'oidc-e2e-lasuite--drive' "$repo/k8s/infrastructure/auth/authentik/extra/eso-k8s-reader-rbac.yaml"
echo 'LASUITE_E2E_ISOLATION=PASS'
