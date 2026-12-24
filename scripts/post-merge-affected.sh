#!/usr/bin/env bash
# Files of a merge commit -> applications touched (PLT-390 lot 3). Git only, no cluster.
# Usage: bash scripts/post-merge-affected.sh [SHA [BASE]]   (default HEAD; run from a checkout of the repository)
#   BASE (PLT-398): previous tip of main of a push; the files of BASE..SHA are analysed, not only the tip.
#   Without BASE, unknown or all-zero BASE: the first-parent diff of SHA alone.
# Mapping (keep aligned with k8s/bootstrap/argocd-root/apps-applicationset.yaml: one Application
# `app-<name>` per `argocd-app.yaml` descriptor, PLT-394; the ApplicationSet `applications` is gone):
#   k8s/applications/<domain>/<app>/**   app=<app>, namespace from the descriptor (PLT-625), else from the kustomization, and
#       argo=app-<app>      if k8s/applications/<domain>/<app>/argocd-app.yaml exists (migrated app, homelab)
#       argo=app-<app>      if argocd-app.oracle-a1.yaml exists (OKE, PLT-407): cluster=oracle-a1, verified on that
#                           cluster, never auto-reverted (the check refuses both descriptors in one folder)
#       argo=apps-<domain>  otherwise
# The platform domain counts only for folders with a descriptor, marked `platform=yes`: notify only, never reverted.
# Everything else (domain-level files, platform folders without descriptor, infrastructure, optional, policy, scripts, tests,
# workflows, justfile...) counts as OTHER, except documentation which is ignored.
# Output: AFFECTED_APP name=.. namespace=.. argo=.. stateful=yes|no cluster=homelab|oracle-a1 (per app), AFFECTED_OTHER count=N sample=..,
#         AFFECTED_CLASS=apps-only|mixed|none.
set -euo pipefail

sha=${1:-HEAD}; base=${2:-}
root=$(git rev-parse --show-toplevel)
cd "$root"
git rev-parse --verify "$sha^{commit}" >/dev/null 2>&1 || { echo "ERROR: unknown commit $sha" >&2; exit 2; }
domains=(media tools ai web automation games business catalog platform)

declare -A seen=()
apps=(); other=0; sample=""
while IFS= read -r f; do
  [[ -n $f ]] || continue
  case "$f" in
    docs/*|website/*|images/*|*.md|CHANGELOG*|LICENSE) continue ;;
  esac
  dom=""; app=""; argo=""; dir=""
  if [[ $f =~ ^k8s/applications/([a-z0-9-]+)/([a-z0-9][-a-z0-9]*)/ ]]; then
    d=${BASH_REMATCH[1]}
    for x in "${domains[@]}"; do [[ $x == "$d" ]] && dom=$d; done
    [[ $dom != platform || -f k8s/applications/$d/${BASH_REMATCH[2]}/argocd-app.yaml || -f k8s/applications/$d/${BASH_REMATCH[2]}/argocd-app.oracle-a1.yaml ]] || dom=""
    if [[ -n $dom ]]; then app=${BASH_REMATCH[2]}; argo=apps-$dom; dir=k8s/applications/$dom/$app; fi
  fi
  if [[ -z $app ]]; then
    other=$((other + 1)); [[ -n $sample ]] || sample=$f; continue
  fi
  [[ -z ${seen[$app]:-} ]] || continue
  seen[$app]=1
  # Migrated app (PLT-394): its own Application `app-<name>` replaces the domain Application.
  cl=homelab
  [[ ! -f $dir/argocd-app.yaml ]] || argo=app-$app
  if [[ -f $dir/argocd-app.oracle-a1.yaml ]]; then argo=app-$app; cl=oracle-a1; fi   # OKE (PLT-407)
  apps+=("$app|$argo|$dir|$dom|$cl")
done < <(if [[ -n $base ]] && git rev-parse --verify "$base^{commit}" >/dev/null 2>&1; then git diff --name-only "$base" "$sha"
         else git show --first-parent --name-only --format= "$sha"; fi)

yaml_ns() { # top-level `namespace:` of a YAML file (empty when the key is absent)
  awk '/^namespace:[[:space:]]*/ {sub(/^namespace:[[:space:]]*/, ""); gsub(/["'"'"']/, ""); print; exit}' "$1"
}

ns_of() { # namespace of the app: the descriptor `argocd-app.yaml` (PLT-625, it carries destination.namespace)
  # first, then the kustomization `namespace:` (top level) of DIR, else of its domain dir, else APP
  local dir=$1 dom=$2 app=$3 v="" k
  for k in "$dir/argocd-app.oracle-a1.yaml" "$dir/argocd-app.yaml"; do
    [[ -f $k ]] || continue
    v=$(yaml_ns "$k")
    [[ -z $v ]] || break
  done
  if [[ -z $v ]]; then
    for k in "$dir/kustomization.yaml" "$dir/kustomization.yml" "k8s/applications/$dom/kustomization.yaml"; do
      [[ -f $k ]] || continue
      v=$(yaml_ns "$k")
      [[ -z $v ]] || break
    done
  fi
  printf '%s' "${v:-$app}"
}

for entry in "${apps[@]:-}"; do
  [[ -n $entry ]] || continue
  IFS='|' read -r app argo dir dom cl <<<"$entry"
  stateful=no
  # Stateful: PVC, volumeClaimTemplates or a CNPG Cluster in the app tree (the revert does not restore data).
  if [[ -d $dir ]] && grep -rEqs '^kind:[[:space:]]*PersistentVolumeClaim|volumeClaimTemplates|persistentVolumeClaim:|^kind:[[:space:]]*Cluster$' "$dir"; then stateful=yes; fi
  echo "AFFECTED_APP name=$app namespace=$(ns_of "$dir" "$dom" "$app") argo=$argo stateful=$stateful cluster=$cl$([[ $dom != platform ]] || echo ' platform=yes')"
done
echo "AFFECTED_OTHER count=$other sample=${sample:-none}"
if (( ${#apps[@]} == 0 )); then echo "AFFECTED_CLASS=none"
elif (( other > 0 )); then echo "AFFECTED_CLASS=mixed"
else echo "AFFECTED_CLASS=apps-only"; fi
