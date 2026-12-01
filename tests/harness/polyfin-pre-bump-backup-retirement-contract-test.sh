#!/usr/bin/env bash
# PRD-141 : le Backup ponctuel de pré-bump 0.89.2 ne doit plus être rendu par la
# Kustomization de Polyfin ; le point de retour est le magasin d'objets R2.
#
# Pourquoi : chez CloudNativePG, la ressource `Backup` déclenche et enregistre
# l'opération, l'archive vit dans le magasin d'objets (barman-cloud) et c'est la
# politique de rétention de l'`ObjectStore` qui fixe son cycle de vie. Retirer
# l'objet Kubernetes ne supprime donc aucune donnée de sauvegarde : le contrat
# refuse le `Backup` ponctuel rendu et impose que le README désigne le point de
# retour par le magasin et l'horodatage, pas par l'objet.
#
# Sources (versions déployées : CNPG 1.28, plugin barman-cloud v0.11.0) :
# - https://cloudnative-pg.io/docs/1.28/backup/#on-demand-backups
# - https://cloudnative-pg.io/plugin-barman-cloud/docs/concepts/#the-object-store
# - https://cloudnative-pg.io/plugin-barman-cloud/docs/usage/#restoring-a-cluster
# - https://cloudnative-pg.io/plugin-barman-cloud/docs/retention/
#
# Statique : aucun réseau, aucune écriture dans le dépôt, aucun port fixe.
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
app="$ROOT/k8s/applications/media/polyfin"
kustomization="$app/kustomization.yaml"
readme="$app/README.md"
retired_file="backup-pre-bump-0892.yaml"
retired_object="polyfin-pre-bump-20261130-0-89-2"
store="polyfin-r2-store"
stamp="2026-11-29T23:44:39Z"

fail() {
  echo "POLYFIN_PRE_BUMP_RETIREMENT=FAIL $1" >&2
  exit 1
}

command -v kustomize >/dev/null 2>&1 || fail "kustomize is required to render the Polyfin root"

# 1. Le fichier ponctuel est retiré et n'est plus listé dans le Kustomization.
if [[ -f "$app/$retired_file" ]]; then
  fail "$retired_file is still present in the Polyfin root"
fi
if grep -Fq -- "- $retired_file" "$kustomization"; then
  fail "$retired_file is still listed in kustomization.yaml"
fi

# 2. Le rendu ne contient plus aucun Backup polyfin-pre-bump-*.
tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/polyfin-pre-bump.XXXXXX")"
trap 'rm -rf "$tmp_dir"' EXIT
rendered="$tmp_dir/polyfin.yaml"
kustomize build "$app" >"$rendered"
backup_names="$(yq -r 'select(.kind == "Backup") | .metadata.name' "$rendered" | grep -v '^null$' || true)"
if grep -q '^polyfin-pre-bump-' <<<"$backup_names"; then
  fail "the rendered root still carries a polyfin-pre-bump-* Backup: $(grep '^polyfin-pre-bump-' <<<"$backup_names" | tr '\n' ' ')"
fi

# 3. Le README désigne le point de retour par le magasin et l'horodatage.
if grep -Fq "$retired_object" "$readme"; then
  fail "the README still points at the retired Backup object $retired_object"
fi
rollback_seen=no
while IFS= read -r paragraph; do
  [[ -n "$paragraph" ]] || continue
  rollback_seen=yes
  if grep -Fq 'polyfin-pre-bump-' <<<"$paragraph"; then
    fail "a rollback paragraph still restores from a Backup object: $paragraph"
  fi
  grep -Fq "$store" <<<"$paragraph" ||
    fail "a rollback paragraph does not name the object store $store: $paragraph"
  grep -Fq "$stamp" <<<"$paragraph" ||
    fail "a rollback paragraph does not name the rollback timestamp $stamp: $paragraph"
done < <(awk 'BEGIN{RS=""} /Rollback:/ {gsub(/\n/, " "); print}' "$readme")
[[ "$rollback_seen" == yes ]] || fail "the README no longer describes any rollback"

echo 'POLYFIN_PRE_BUMP_RETIREMENT=PASS'
