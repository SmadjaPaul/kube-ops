#!/usr/bin/env bash
# PRD-149 : contrat WOPI Collabora de la base La Suite (k8s/optional/lasuite).
#
# Refus : route office sans les chemins WOPI (discovery, editeur) ; decalage entre l'hote de la
# discovery WOPI de Drive, l'hote de la route office et l'aliasgroup Collabora ;
# cles de preuve generees par le chart (elles viennent de l'ESO) ; base admise
# par Argo avec synchro automatique ou par une seconde Application. Le filtrage admin de la route office est
# verifie par le contrat d'isolation PRD-148.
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
  assert_has "options Collabora" "$options" '"SupportsRename": False'

  assert "cles de preuve WOPI" "$(office_var 'collabora.proofKeysSecretRef')" "lasuite-office-proof"
  assert "preuve non generee par le chart" "$(office_var 'collabora.proofKeyGeneration.enabled')" "false"
  assert "secret admin Collabora" "$(office_var 'collabora.existingSecret.secretName')" "lasuite-office-admin"
  assert "secret admin fourni par l'ESO" "$(office_var 'collabora.existingSecret.enabled')" "true"
  assert "cle admin username" "$(office_var 'collabora.existingSecret.usernameKey')" "username"
  assert "cle admin password" "$(office_var 'collabora.existingSecret.passwordKey')" "password"

  image_tag="$(office_var 'image.tag')"
  case "$image_tag" in '' | null | latest | main) fail "image Collabora non epinglee : $image_tag" ;; esac

  for pair in "lasuite-office-admin username" "lasuite-office-admin password"; do
    set -- $pair
    # Les cles viennent soit de spec.data (Doppler), soit de target.template.data (generateur ESO).
    keys="$(yq -r "select(.kind == \"ExternalSecret\" and .metadata.name == \"$1\") | ((.spec.data // []) | map(.secretKey)) as \$d | ((.spec.target.template.data // {}) | keys) as \$t | (\$d + \$t) | .[]" \
      "$root/office-secret.yaml")"
    [ -n "$keys" ] || fail "ExternalSecret $1 absent"
    grep -qx "$2" <<<"$keys" || fail "cle $2 absente du secret $1"
  done

  # PRD-155 : la preuve WOPI nait dans le cluster (Job idempotent). Ni ESO ni le chart
  # ne savent produire une cle PEM RSA : le chart utilise `lookup`, vide sous Argo CD.
  proof_job="$(yq -r 'select(.kind == "Job") | .metadata.name' "$root/office-secret.yaml" | grep -v -e '^---$' -e '^null$' | head -1)"
  [ -n "$proof_job" ] || fail "Job de generation des cles de preuve absent"
  proof_key="$(yq -r 'select(.kind == "Job") | .spec.template.spec.initContainers[0].args[0]' "$root/office-secret.yaml")"
  assert_has "generation de la cle privee" "$proof_key" "openssl genrsa"
  assert_has "generation de la cle publique" "$proof_key" "proof_key.pub"
  proof_write="$(yq -r 'select(.kind == "Job") | .spec.template.spec.containers[0].args[0]' "$root/office-secret.yaml")"
  assert_has "Secret de preuve" "$proof_write" "lasuite-office-proof"
  assert_has "cle privee du Secret" "$proof_write" "--from-file=proof_key="
  assert_has "cle publique du Secret" "$proof_write" "--from-file=proof_key.pub="
  if yq -r 'select(.kind == "ExternalSecret") | .spec.data[]?.remoteRef.key' "$root/office-secret.yaml" | grep -q 'WOPI_PROOF'; then
    fail "les cles de preuve sont encore lues dans doppler-cluster"
  fi
  # Interblocage : le Job passe avant l'Application personal-office (vague 0), son identite et
  # sa politique reseau avant lui ; un hook PostSync attendrait l'editeur qui attend le Secret.
  assert "hook du Job de preuve" "$(yq -r 'select(.kind == "Job") | .metadata.annotations["argocd.argoproj.io/hook"]' "$root/office-secret.yaml")" "Sync"
  assert "vague du Job de preuve" "$(yq -r 'select(.kind == "Job") | .metadata.annotations["argocd.argoproj.io/sync-wave"]' "$root/office-secret.yaml")" "-1"
  for kind in ServiceAccount Role RoleBinding CiliumNetworkPolicy; do
    assert "vague de $kind" "$(yq -r "select(.kind == \"$kind\") | .metadata.annotations[\"argocd.argoproj.io/sync-wave\"]" "$root/office-secret.yaml")" "-2"
  done
  assert "vague du Namespace" "$(yq -r '.metadata.annotations["argocd.argoproj.io/sync-wave"]' "$root/namespace.yaml")" "-3"
  assert "vague de personal-office" "$(yq -r '.metadata.annotations["argocd.argoproj.io/sync-wave"] // "0"' "$root/office-app.yaml")" "0"
  # Le Job doit pouvoir parler a l'API Kubernetes : le namespace est en default deny.
  grep -Fq "serviceAccountName: lasuite-office-proof-key" "$root/office-secret.yaml" || fail "ServiceAccount du Job de preuve absent"

  # Le filtrage de la route office (refus admin et metriques, pas de catch-all)
  # appartient au contrat d'isolation PRD-148 (lasuite-isolation-contract-test.sh).
  # Ici : seuls les chemins WOPI dont Drive et l'editeur ont besoin atteignent Collabora.
  paths="$(yq -r 'select(.kind == "HTTPRoute") | .spec.rules[] | select(.backendRefs[0].name == "personal-office") | .matches[].path.value' \
    "$root/office-route.yaml")"
  assert_has "route de la discovery WOPI" "$paths" "/hosting/"
  assert_has "route de l'editeur Collabora" "$paths" "/browser/"

  # Une seule Application importe la base, et sa synchro reste manuelle : aucun merge
  # ne demarre ni ne modifie La Suite sans un sync explicite.
  local app=k8s/bootstrap/argocd-root/lasuite-application.yaml
  local others
  others="$(grep -rlE 'path:.*optional/lasuite([/[:space:]"]|$)' k8s/ --include='*.yaml' --include='*.yml' | grep -v "^k8s/optional/lasuite/" | grep -vx "$app" || true)"
  [[ -z "$others" ]] || fail "la base La Suite est importee par un autre root Argo : $others"
  assert "une seule Application dans $app" "$(yq ea '[.] | length' "$app")" "1"
  assert "synchro manuelle de la production" "$(yq -r '.spec.syncPolicy.automated // "absente"' "$app")" "absente"
}

need yq
check_root "$root"

# Fixture negative : un aliasgroup Collabora sur un autre hote que le WOPI host doit etre refuse.
tmp="$(mktemp -d "${TMPDIR:-/tmp}/lasuite-wopi.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
cp "$root"/*.yaml "$tmp"/
yq -i '(select(.kind == "Application") | .spec.source.helm.valuesObject.collabora.aliasgroups[0].host) = "https://autre.invalid:443"' "$tmp/office-app.yaml"
if ( check_root "$tmp" ) >/dev/null 2>&1; then
  fail "reason=fixture_alias_mismatch_not_detected"
fi

echo "LASUITE_WOPI_CONTRACT=PASS"
