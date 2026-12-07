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
  'destinationPath: s3://lasuite-e2e-cnpg-backup/lasuite-e2e' \
  'R2_LASUITE_E2E_DOCS_ACCESS_KEY_ID' \
  'R2_LASUITE_E2E_DRIVE_ACCESS_KEY_ID' \
  'R2_LASUITE_E2E_CNPG_ACCESS_KEY_ID' \
  'AWS_STORAGE_BUCKET_NAME: lasuite-e2e-docs-media' \
  'AWS_STORAGE_BUCKET_NAME: lasuite-e2e-drive-media' \
  'destinationPath: s3://lasuite-e2e-cnpg-backup/lasuite-e2e' \
  'requests.cpu: 2500m' \
  'requests.memory: 8Gi' \
  'limits.cpu: "24"' \
  'limits.memory: 22Gi'; do
  grep -Fq "$required" "$rendered" || { echo "missing E2E contract: $required" >&2; exit 1; }
done

if rg -n 's3://homelab-backup-cnpg|lasuite-e2e.*(shared|production)|homelab-backup-cnpg/lasuite-e2e' "$rendered"; then
  echo 'E2E backups must use a dedicated bucket, not the shared production bucket' >&2
  exit 1
fi

if rg -n \
  'namespace: lasuite$|(^|[[:space:]])docs\.smadja\.dev([:/[:space:]]|$)|(^|[[:space:]])drive\.smadja\.dev([:/[:space:]]|$)|(^|[[:space:]])office\.smadja\.dev([:/[:space:]]|$)|name: personal-(docs|drive|office)(-|$)|name: lasuite-(docs|drive|yhub)-db|AWS_STORAGE_BUCKET_NAME: (lasuite|homelab-lasuite)-(docs|drive)(-media)?([[:space:]]|$)|s3://homelab-backup-cnpg/homelab/lasuite($|[^-])|(^|[[:space:]])automated:' "$rendered"; then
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

grep -Fq 'tests/harness/lasuite-e2e-contract-test.sh' "$repo/scripts/check-bash-tests-ci.list"
auth_extra="$repo/k8s/infrastructure/auth/authentik/extra/kustomization.yml"
auth_values="$repo/k8s/infrastructure/auth/authentik/values.yaml"
auth_rbac="$repo/k8s/infrastructure/auth/authentik/extra/eso-k8s-reader-rbac.yaml"
test -f "$repo/k8s/infrastructure/auth/authentik/extra/blueprints/apps-lasuite-e2e.dormant.yaml"
test -f "$repo/k8s/infrastructure/auth/authentik/extra/lasuite-e2e-oidc.yaml"
grep -Fq 'blueprints.goauthentik.io/instantiate: "false"' "$repo/k8s/infrastructure/auth/authentik/extra/blueprints/apps-lasuite-e2e.dormant.yaml"
if rg -n 'lasuite-e2e-oidc.yaml|apps-lasuite-e2e' "$auth_extra"; then
  echo 'E2E OIDC secrets and blueprint must stay out of Authentik auto-sync until owner activation' >&2
  exit 1
fi
if rg -n 'oidc-e2e-lasuite|LASUITE_.*E2E_OIDC' "$auth_values" "$auth_rbac"; then
  echo 'E2E OIDC references must not change active Authentik runtime before owner activation' >&2
  exit 1
fi
grep -Fq 'trois buckets dédiés' "$repo/k8s/optional/lasuite-e2e/README.md"
grep -Fq 's3://lasuite-e2e-cnpg-backup/lasuite-e2e/' "$repo/k8s/optional/lasuite-e2e/README.md"
grep -Fq 'Supprimer uniquement les Applications `e2e-personal-docs`' "$repo/k8s/optional/lasuite-e2e/README.md"

grep -Fq 'path: k8s/optional' "$repo/k8s/bootstrap/argocd-root/lasuite-e2e-application.yaml"
if rg -n '^[[:space:]]+automated:' "$repo/k8s/bootstrap/argocd-root/lasuite-e2e-application.yaml"; then
  echo 'lasuite-e2e Argo Application must remain manual-sync' >&2
  exit 1
fi
blueprint="$repo/k8s/infrastructure/auth/authentik/extra/blueprints/apps-lasuite-e2e.dormant.yaml"
grep -Fq 'https://docs-e2e.smadja.dev/api/v1.0/callback/' "$blueprint"
grep -Fq 'https://drive-e2e.smadja.dev/api/v1.0/callback/' "$blueprint"
grep -Fq 'client_id: lasuite-docs-e2e' "$blueprint"
grep -Fq 'client_id: lasuite-drive-e2e' "$blueprint"
grep -Fq '[scope_name, "groups"]' "$blueprint"
grep -Fq '[name, "family"]' "$blueprint"
grep -Fq '[name, "authentik-admins"]' "$blueprint"
echo 'LASUITE_E2E_ISOLATION=PASS'
