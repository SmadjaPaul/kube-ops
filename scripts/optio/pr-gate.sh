#!/usr/bin/env bash
# PLT-580 : porte de merge d'une PR kube-ops, jouée par le check « pr-scope-check ».
#
# Deux contrôles, sans appel réseau (le workflow fournit les deux fichiers) :
#   1. toute PR : une description « Part of PLT-n » exige une ligne « Reste : … » ;
#   2. PR de la factory seulement (auteur homelab-optio-factory[bot] ou branche optio/…) :
#      périmètre de pr-scope-check.sh (chemins réservés, 400 lignes, 15 fichiers).
# Les autres PR (Renovate, Paul, agents locaux) ne passent que le contrôle 1.
#
# Usage : bash scripts/optio/pr-gate.sh --pull <fichier> --files <fichier>
#   --pull   objet de l'API REST « pulls/N » (body, user.login, head.ref)
#   --files  tableau de l'API REST « pulls/N/files »
#
# Codes de retour : 0 admise, 1 refusée (une ligne « FAIL: … » par raison), 2 usage ou entrée invalide.
set -euo pipefail

readonly FACTORY_AUTHOR='homelab-optio-factory[bot]'
readonly FACTORY_BRANCH_PREFIX='optio/'

die() {
  echo "optio-pr-gate: $*" >&2
  exit 2
}

pull_file=""
files_file=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --pull) [ "$#" -ge 2 ] || die "--pull needs a file"; pull_file=$2; shift 2 ;;
    --files) [ "$#" -ge 2 ] || die "--files needs a file"; files_file=$2; shift 2 ;;
    *) die "unknown argument $1" ;;
  esac
done
[ -r "$pull_file" ] && [ -r "$files_file" ] || die "usage: pr-gate.sh --pull FILE --files FILE"
command -v jq >/dev/null || die "jq is required"

author=$(jq -er '.user.login | strings' "$pull_file") || die "pull: user.login missing"
branch=$(jq -er '.head.ref | strings' "$pull_file") || die "pull: head.ref missing"
body=$(jq -r '.body // ""' "$pull_file") || die "pull: unreadable body"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
status=0

# Espaces insécables (U+00A0, U+202F) ramenés à l'espace : « Reste : » à la française.
printf '%s\n' "$body" |
  LC_ALL=C sed -e $'s/\xc2\xa0/ /g' -e $'s/\xe2\x80\xaf/ /g' >"$work/body"
if grep -qiE 'part of[[:space:]:*_]+\[?(PLT|PRD)-[0-9]+' "$work/body" &&
  ! grep -qiE '^[[:space:]>*_#-]*reste[[:space:]*_]*:[[:space:]*_]*[^[:space:]*_]' "$work/body"; then
  echo "FAIL: « Part of » sans ligne « Reste : <preuve attendue, niveau, déclencheur> » dans la description (gh pr edit)"
  status=1
fi

if [ "$author" = "$FACTORY_AUTHOR" ] || [[ "$branch" == "$FACTORY_BRANCH_PREFIX"* ]]; then
  # Un renommage compte aussi l'ancien chemin : sortir un fichier d'un chemin réservé reste réservé.
  jq -e 'if type == "array" and length > 0 then
      [ .[]
        | {path: .filename, additions, deletions},
          (select(.previous_filename != null) | {path: .previous_filename, additions: 0, deletions: 0}) ]
    else error("files: non-empty array expected") end' "$files_file" >"$work/files.json" ||
    die "files: unreadable list"
  rc=0
  bash "$(dirname "${BASH_SOURCE[0]}")/pr-scope-check.sh" --files "$work/files.json" >"$work/scope" || rc=$?
  case "$rc" in
    0) echo "périmètre factory : OK" ;;
    1) cat "$work/scope"; status=1 ;;
    *) die "pr-scope-check failed (rc=$rc)" ;;
  esac
else
  echo "périmètre : PR hors factory, non applicable"
fi

[ "$status" -eq 0 ] && echo "OK"
exit "$status"
