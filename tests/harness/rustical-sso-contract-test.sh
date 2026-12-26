#!/usr/bin/env bash
# PRD-232 : la page web de l'agenda RustiCal a la connexion unique Authentik seulement.
# Lecture seule, aucun acces cluster.
set -euo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
deploy="${RUSTICAL_DEPLOYMENT:-$repo/k8s/optional/rustical/deployment.yaml}"
value() { NAME="$1" yq -r '[.spec.template.spec.containers[] | select(.name == "rustical") | .env[] | select(.name == strenv(NAME)) | .value] | join(",")' "$deploy"; }
expect() {
  local got
  got="$(value "$1")"
  [[ "$got" == "$2" ]] || { printf 'RUSTICAL_SSO_CONTRACT=FAIL reason=%s got=%s\n' "$1" "$got" >&2; exit 1; }
}
expect RUSTICAL_FRONTEND__ALLOW_PASSWORD_LOGIN false
# Sans fournisseur OIDC, la page n'offrirait plus aucune connexion.
expect RUSTICAL_OIDC__NAME Authentik
expect RUSTICAL_OIDC__ISSUER https://auth.smadja.dev/application/o/rustical/
# L'identifiant des comptes vient de `sub` : le changer separerait chacun de ses agendas.
expect RUSTICAL_OIDC__CLAIM_USERID sub
expect RUSTICAL_OIDC__ALLOW_SIGN_UP true
echo "RUSTICAL_SSO_CONTRACT=PASS"
