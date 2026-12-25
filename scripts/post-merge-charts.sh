#!/usr/bin/env bash
# Charts Helm des apps touchees par un merge, prepares HORS du cluster (PLT-935).
#
# `app-test --phase runtime` rend l'app (`kustomize build --enable-helm`). Le runner du cluster n'a aucun
# depot de charts dans sa liste de sortie reseau, et ne doit pas en avoir : il porte une identite de lecture
# du cluster. Un job heberge par GitHub telecharge donc les charts et les passe par un artefact du meme run ;
# kustomize reutilise `<racine>/charts/<nom>-<version>/` sans appel reseau.
#
# Usage : bash scripts/post-merge-charts.sh pack ARCHIVE SHA [BASE]   job heberge : telecharge et archive
#         bash scripts/post-merge-charts.sh unpack ARCHIVE            runner du cluster : extrait dans le depot
#         bash scripts/post-merge-charts.sh roots SHA [BASE]          racines a charts des apps homelab touchees
# `pack` ecrit present=true|false dans $GITHUB_OUTPUT. Codes : 0 ok, 1 rendu ou archive refuse, 2 usage.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"

roots() { # SHA [BASE] : dossiers d'apps homelab touchees dont une kustomization declare helmCharts
  local app dir
  while read -r app; do
    for dir in k8s/applications/*/"$app"; do
      [[ -d $dir ]] || continue
      if [[ -n $(find "$dir" -name 'kustomization.y*ml' -not -path '*/charts/*' -exec grep -lE '^[[:space:]]*helmCharts:' {} +) ]]; then
        printf '%s\n' "$dir"
      fi
    done
  done < <(bash scripts/post-merge-affected.sh "$@" | sed -n '/ cluster=homelab/s/^AFFECTED_APP name=\([^ ]*\) .*/\1/p')
}

out() { [[ -z ${GITHUB_OUTPUT:-} ]] || printf '%s\n' "$1" >>"$GITHUB_OUTPUT"; }

case "${1:-}" in
  roots) [[ $# -ge 2 && $# -le 3 ]] || { echo "usage: post-merge-charts.sh roots SHA [BASE]" >&2; exit 2; }
    shift; roots "$@" ;;
  pack) [[ $# -ge 3 && $# -le 4 ]] || { echo "usage: post-merge-charts.sh pack ARCHIVE SHA [BASE]" >&2; exit 2; }
    archive=$2; shift 2
    list=$(roots "$@")
    [[ -n $list ]] || { echo "CHARTS=none"; out present=false; exit 0; }
    dirs=()
    while read -r root; do
      bash scripts/lib/render-cache.sh render "$root" >/dev/null
      while read -r d; do dirs+=("$d"); done < <(find "$root" -type d -name charts -prune)
    done <<<"$list"
    (( ${#dirs[@]} )) || { echo "ERROR: rendu sans dossier charts" >&2; exit 1; }
    tar -czf "$archive" -- "${dirs[@]}"
    printf 'CHARTS=%s\n' "${dirs[*]}"; out present=true ;;
  unpack) [[ $# -eq 2 ]] || { echo "usage: post-merge-charts.sh unpack ARCHIVE" >&2; exit 2; }
    # Seuls des fichiers et dossiers sous k8s/applications/**/charts/ : ni lien, ni chemin absolu, ni `..`.
    tar -tzf "$2" | awk '!/^k8s\/applications\/[^\/]+\/([^\/]+\/)+charts\// || /(^|\/)\.\.(\/|$)/ {bad=1} END {exit bad || NR == 0}' ||
      { echo "ERROR: chemin inattendu dans l'archive des charts" >&2; exit 1; }
    tar -tvzf "$2" | awk '!/^[-d]/ {bad=1} END {exit bad}' || { echo "ERROR: lien ou type inattendu dans l'archive des charts" >&2; exit 1; }
    # Plafond avant extraction (valeurs du runner : 50 Mo extraits, 5000 entrees).
    # Octets du contenu, pas la colonne "taille" de `tar -tv` : elle change entre GNU tar et bsdtar. `head` coupe au
    # plafond (tar recoit alors SIGPIPE, d'ou le `|| true`).
    max=${CHARTS_MAX_BYTES:-52428800}
    bytes=$({ tar -xzOf "$2" 2>/dev/null || true; } | head -c "$((max + 1))" | wc -c)
    entries=$(tar -tzf "$2" | wc -l)
    (( bytes <= max && entries <= ${CHARTS_MAX_ENTRIES:-5000} )) || { echo "ERROR: archive des charts trop grande" >&2; exit 1; }
    tar -xzf "$2" --no-same-owner; echo "CHARTS_UNPACKED=yes" ;;
  *) sed -n '9,12s/^# \{0,1\}//p' "$0" >&2; exit 2 ;;
esac
