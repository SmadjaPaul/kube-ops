#!/usr/bin/env bash
# Chaque scale set : l'image épinglée couvre-t-elle les versions du dépôt servi ?
# Usage : check-pins.sh REPOS_DIR
#   REPOS_DIR/<dépôt> : fichiers de version (gh-api.sh) et, s'ils existent,
#   les workflows du dépôt dans REPOS_DIR/<dépôt>/workflows.
# Le tag de l'image porte le commit qui l'a construite : historique git complet requis.
set -euo pipefail

repos="${1:?dossier des dépôts requis}"
root="$(git rev-parse --show-toplevel)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
rc=0

fail() {
  echo "::error title=ARC_PIN_DRIFT::$1"
  rc=1
}

for app in "$root"/k8s/optional/github-actions-arc*/runner-application*.yaml; do
  name="${app#"$root"/k8s/optional/}"
  sha="$(sed -n 's/.*image: ghcr\.io\/smadjapaul\/arc-ci-runner:[a-z0-9]*-\([0-9a-f]\{7,\}\)@sha256:.*/\1/p' "$app")"
  repo="$(sed -n 's/.*githubConfigUrl: *https:\/\/github\.com\/SmadjaPaul\/\([A-Za-z0-9_-]*\).*/\1/p' "$app")"
  if [[ -z "$sha" || -z "$repo" || ! -d "$repos/$repo" ]] ||
    ! git -C "$root" show "$sha:images/arc-ci-runner/mise.lock" >"$tmp/mise.lock" 2>/dev/null ||
    ! git -C "$root" show "$sha:images/arc-ci-runner/mise.toml" >"$tmp/mise.toml" 2>/dev/null; then
    fail "$name : image épinglée ou dépôt servi illisible, contrôle impossible"
    continue
  fi
  # Versions Node écrites en dur dans les workflows, absentes des fichiers de version.
  rm -rf "$tmp/literal"
  mkdir "$tmp/literal"
  if [[ -d "$repos/$repo/workflows" ]]; then
    { grep -rhoE "node-version: *['\"]?[0-9]+\.[0-9]+\.[0-9]+" "$repos/$repo/workflows" || true; } |
      grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | sort -u | sed 's/^/nodejs /' >"$tmp/versions" || true
  else
    : >"$tmp/versions"
  fi
  dirs=(--repo-dir "$repos/$repo")
  while read -r line; do
    mkdir "$tmp/literal/${line#nodejs }"
    echo "$line" >"$tmp/literal/${line#nodejs }/.tool-versions"
    dirs+=(--repo-dir "$tmp/literal/${line#nodejs }")
  done <"$tmp/versions"
  # pnpm suit packageManager du dépôt ; uv (correctif près) n'est lu par aucun job ARC : hors alerte.
  missing="$(python3 -I "$root/images/arc-ci-runner/drift.py" --image-toml "$tmp/mise.toml" "${dirs[@]}" --json |
    jq -r '[.[] | select(.tool != "pnpm" and .tool != "uv") | "\(.tool)@\(.version)"] | join(" ")')"
  # Les outils que l'image n'embarque pour aucune version ne relèvent pas d'une promotion.
  stale=""
  for item in $missing; do
    if grep -qE "^\[\[tools\.\"?([a-z]+:)?${item%@*}\"?\]\]" "$tmp/mise.lock"; then
      stale+="$item "
    fi
  done
  if [[ -n "$stale" ]]; then
    fail "$name ($repo) : l'image $sha n'a pas ${stale% }. Épingler une image reconstruite."
  else
    echo "ARC_PIN=OK $name repo=$repo image=$sha"
  fi
done
exit "$rc"
