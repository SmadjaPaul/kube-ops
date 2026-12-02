#!/usr/bin/env bash
# PRD-149 : contrat WOPI Collabora de la base dormante La Suite (k8s/optional/lasuite).
#
# Refus : route office exposant les endpoints admin (/cool/adminws) ou metriques
# (/cool/getMetrics), y compris par un catch-all ; decalage entre l'hote de la
# discovery WOPI de Drive, l'hote de la route office et l'aliasgroup Collabora ;
# cles de preuve generees par le chart (elles viennent de l'ESO) ; base admise
# par Argo (elle reste dormante).
#
# Lecture seule : aucun reseau, aucune ecriture dans le depot, aucun port fixe ;
# LASUITE_ROOT permet de pointer la racine (fixture negative).
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$repo_root"
root="${LASUITE_ROOT:-k8s/optional/lasuite}"

fail() { echo "LASUITE_WOPI_CONTRACT=FAIL $*" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || fail "outil absent : $1"; }
# assert <libelle> <obtenu> <attendu>
assert() { [ "$2" = "$3" ] || fail "$1 : attendu [$3], obtenu [$2]"; }
# assert_has <libelle> <obtenu> <fragment>
assert_has() { case "$2" in *"$3"*) ;; *) fail "$1 : [$3] absent de [$2]" ;; esac; }

drive_var() {
  yq -r "select(.kind == \"Application\" and .metadata.name == \"personal-drive\") | .spec.source.helm.valuesObject.backend.envVars.$1" "$root/apps.yaml"
}
office_var() {
  yq -r "select(.kind == \"Application\" and .metadata.name == \"personal-office\") | .spec.source.helm.valuesObject.$1" "$root/office-app.yaml"
}
host_of() { printf '%s' "$1" | sed -e 's|^[a-z]*://||' -e 's|/.*$||' -e 's|:[0-9]*$||'; }

# check_root <racine> : toutes les verifications du contrat sur une racine.
check_root() {
  local root=$1
  local discovery route_host alias_host src_base options paths image_tag keys

  assert_has "client WOPI Collabora" ",$(drive_var WOPI_CLIENTS)," ",collabora,"

  discovery="$(drive_var WOPI_COLLABORA_DISCOVERY_URL)"
  assert_has "discovery WOPI" "$discovery" "/hosting/discovery"
  route_host="$(yq -r 'select(.kind == "HTTPRoute") | .spec.hostnames[0]' "$root/office-route.yaml")"
  assert "hote de la route office" "$route_host" "$(host_of "$discovery")"

  src_base="$(drive_var WOPI_SRC_BASE_URL)"
  alias_host="$(office_var 'collabora.aliasgroups[0].host')"
  assert "hote de l'aliasgroup Collabora" "$(host_of "$alias_host")" "$(host_of "$src_base")"

  options="$(drive_var WOPI_COLLABORA_OPTIONS)"
  assert_has "options Collabora" "$options" '"SupportsRename": false'

  assert "cles de preuve WOPI" "$(office_var 'collabora.proofKeysSecretRef')" "lasuite-office-proof"
  assert "preuve non generee par le chart" "$(office_var 'collabora.proofKeyGeneration.enabled')" "false"
  assert "secret admin Collabora" "$(office_var 'collabora.existingSecret.secretName')" "lasuite-office-admin"
  assert "secret admin fourni par l'ESO" "$(office_var 'collabora.existingSecret.enabled')" "true"
  assert "cle admin username" "$(office_var 'collabora.existingSecret.usernameKey')" "username"
  assert "cle admin password" "$(office_var 'collabora.existingSecret.passwordKey')" "password"

  image_tag="$(office_var 'image.tag')"
  case "$image_tag" in '' | null | latest | main) fail "image Collabora non epinglee : $image_tag" ;; esac

  for pair in "lasuite-office-admin username" "lasuite-office-admin password" \
    "lasuite-office-proof proof_key" "lasuite-office-proof proof_key.pub"; do
    set -- $pair
    keys="$(yq -r "select(.kind == \"ExternalSecret\" and .metadata.name == \"$1\") | .spec.data[].secretKey" \
      "$root/office-secret.yaml")"
    [ -n "$keys" ] || fail "ExternalSecret $1 absent"
    grep -qx "$2" <<<"$keys" || fail "cle $2 absente du secret $1"
  done

  paths="$(yq -r 'select(.kind == "HTTPRoute") | .spec.rules[].matches[].path | (.type // "") + " " + (.value // "")' \
    "$root/office-route.yaml")"
  if grep -Fxq 'PathPrefix /' <<<"$paths"; then
    fail "la route office ne doit pas avoir de catch-all : les endpoints admin et metriques seraient exposes"
  fi
  assert_has "route de la discovery WOPI" "$paths" "PathPrefix /hosting/"
  assert_has "route de l'editeur Collabora" "$paths" "PathPrefix /browser/"
  case "$paths" in
    *adminws* | *getMetrics* | */metrics*) fail "la route office expose les endpoints admin ou metriques : $paths" ;;
  esac
  # La base dormante ne rend pas encore la route office : la qualification
  # precede la promotion (decision PRD-146, PR #2323).
  if grep -Eq '^[[:space:]]*-[[:space:]]*office-route\.yaml' "$root/kustomization.yaml"; then
    fail "la base dormante ne doit pas importer la route office : la qualification precede la promotion"
  fi

  # Dormance : aucun root Argo n'importe la base (pas de promotion).
  if grep -rEq 'path:.*optional/lasuite' k8s/ --include='*.yaml' | grep -v "^k8s/optional/lasuite/"; then
    fail "la base La Suite est importee par un root Argo : elle doit rester dormante"
  fi
}

need yq
check_root "$root"

# Fixture negative : la meme racine avec une route office catch-all doit etre refusee.
tmp="$(mktemp -d "${TMPDIR:-/tmp}/lasuite-wopi.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
cp "$root"/*.yaml "$tmp"/
sed -i 's|value: /hosting/|value: /|' "$tmp/office-route.yaml"
if ( check_root "$tmp" ) >/dev/null 2>&1; then
  fail "reason=fixture_catch_all_not_detected"
fi

echo "LASUITE_WOPI_CONTRACT=PASS"
