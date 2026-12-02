#!/usr/bin/env bash
# PRD-52 : contrat de l'environnement jetable La Suite (k8s/optional/lasuite-e2e).
#   - Application racine lasuite-e2e : projet applications, namespace lasuite, synchro
#     automatique sans prune, sans finalizer (retrait sans cascade) ;
#   - AppProject applications : depots amont des Applications filles admis ;
#   - calque : base lasuite inchangee (synchro manuelle), filles en synchro auto sans prune,
#     routes sur Gateway/internal seulement, quota de stockage present.
# Niveau de preuve : STATIC. Aucun cluster n'est appele.
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
app="$repo/k8s/bootstrap/argocd-root/lasuite-e2e-application.yaml"
project="$repo/k8s/bootstrap/argocd-root/applications-project.yaml"
overlay="$repo/k8s/optional/lasuite-e2e"
fail() {
  echo "LASUITE_E2E=FAIL: $*" >&2
  exit 1
}
command -v yq >/dev/null || fail "yq (v4) requis"
command -v kustomize >/dev/null || fail "kustomize requis"

# ------------------------------------------------------------ Application racine
[ -f "$app" ] || fail "Application absente : $app"
grep -Eq '^  - lasuite-e2e-application\.yaml$' "$repo/k8s/bootstrap/argocd-root/kustomization.yaml" \
  || fail "lasuite-e2e-application.yaml absent de la kustomization du root"
[ "$(yq -r '.spec.project' "$app")" = applications ] || fail "projet attendu : applications"
[ "$(yq -r '.spec.source.path' "$app")" = k8s/optional/lasuite-e2e ] || fail "source attendue : k8s/optional/lasuite-e2e"
[ "$(yq -r '.spec.source.repoURL' "$app")" = https://github.com/SmadjaPaul/kube-ops.git ] || fail "depot canonique attendu"
[ "$(yq -r '.spec.destination.namespace' "$app")" = lasuite ] || fail "namespace attendu : lasuite"
[ "$(yq -r '.spec.syncPolicy.automated.prune' "$app")" = false ] || fail "racine : prune doit valoir false"
[ "$(yq -r '.metadata.finalizers // [] | length' "$app")" = 0 ] || fail "racine : aucun finalizer (retrait sans cascade)"

# ------------------------------------------------------------ AppProject
for repo_url in https://github.com/suitenumerique/docs.git https://github.com/suitenumerique/drive.git \
  https://collaboraonline.github.io/online/; do
  yq -e ".spec.sourceRepos[] | select(. == \"$repo_url\")" "$project" >/dev/null \
    || fail "depot non admis par le projet applications : $repo_url"
done

# ------------------------------------------------------------ Base dormante inchangee
base="$(kustomize build "$repo/k8s/optional/lasuite")"
q() { yq -r "$1" <<<"$2" | grep -v -e '^---$' -e '^$' -e '^null$' || true; }
[ "$(q 'select(.kind == "Application") | select(.spec.syncPolicy.automated != null) | .metadata.name' "$base")" = "" ] \
  || fail "la base k8s/optional/lasuite doit rester en synchro manuelle"

# ------------------------------------------------------------ Calque
render="$(kustomize build "$overlay")"
apps="$(q 'select(.kind == "Application") | .metadata.name' "$render" | sort | paste -sd, -)"
[ "$apps" = personal-docs,personal-drive,personal-office ] || fail "Applications filles inattendues : $apps"
bad="$(q 'select(.kind == "Application") | select(.spec.syncPolicy.automated.prune != false) | .metadata.name' "$render")"
[ -z "$bad" ] || fail "fille sans automated.prune=false : $bad"
bad="$(q 'select(.kind == "Application") | select(.spec.project != "applications" or .spec.destination.namespace != "lasuite") | .metadata.name' "$render")"
[ -z "$bad" ] || fail "fille hors projet applications ou hors namespace lasuite : $bad"
bad="$(q 'select(.kind == "HTTPRoute") | .spec.parentRefs[] | select(.name != "internal" or .namespace != "gateway") | .name' "$render")"
[ -z "$bad" ] || fail "route hors Gateway/internal : $bad"
other_ns="$(q 'select(.kind != "Namespace" and .kind != "Application") | .metadata.namespace' "$render" | sort -u | paste -sd, -)"
[ "$other_ns" = lasuite ] || fail "objets hors namespace lasuite : $other_ns"
yq -e 'select(.kind == "ResourceQuota" and .metadata.name == "lasuite-e2e-storage") | .spec.hard["requests.storage"]' <<<"$render" >/dev/null \
  || fail "quota de stockage lasuite-e2e-storage absent"
[ "$(q 'select(.kind == "Namespace") | .metadata.labels["kube-ops.dev/environment"]' "$render")" = e2e ] \
  || fail "namespace non marque kube-ops.dev/environment=e2e"

echo "LASUITE_E2E=PASS"
