#!/usr/bin/env bash
# Valide des manifestes rendus avec kubeconform, sans reseau : les schemas des types natifs de
# Kubernetes sont dans le depot (policy/kube-schemas-<version>.json).
#
#   scripts/check-kube-schemas.sh [fichier.yaml...]    sans fichier : lit l'entree standard
#   scripts/check-kube-schemas.sh --update             retelecharge le fichier de schemas (reseau)
#
# Un type natif sans schema (faute dans apiVersion, version d'API retiree) est une ERREUR. Seuls les
# types d'un groupe d'API absent de Kubernetes (CRD : cilium.io, gateway.networking.k8s.io...) sont
# sautes : ils n'ont pas de schema ici, et n'en avaient pas non plus dans le depot public.
#
# Changer de version de Kubernetes : modifier les quatre constantes, puis --update (il affiche
# l'empreinte du fichier produit).
set -euo pipefail

version=v1.36.0
source_commit=d1c4696e4196b30341bd6831f1eaead0585ce936 # yannh/kubernetes-json-schema
source_sha256=ed76a6bccfa27ff085c390952d64267a18c91beb045b3e33117d482e26510cf3
schemas_sha256=6d3d29dd1205f97546c8d23fd95e73d9f22d422b4053c705ad64a2c727bf0f77

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
schemas="$root/policy/kube-schemas-$version.json"

for tool in jq yq kubeconform; do
  command -v "$tool" >/dev/null 2>&1 || { echo "ERROR: $tool is required" >&2; exit 2; }
done
sha256() { { if command -v sha256sum >/dev/null 2>&1; then sha256sum; else shasum -a 256; fi; } <"$1" | cut -d' ' -f1; }

work="$(mktemp -d "${TMPDIR:-/tmp}/kube-schemas.XXXXXX")"
trap 'rm -rf "$work"' EXIT

if [[ "${1:-}" == --update ]]; then
  curl --retry 5 --retry-all-errors --retry-delay 2 -fsSLo "$work/source.json" \
    "https://raw.githubusercontent.com/yannh/kubernetes-json-schema/$source_commit/$version-standalone-strict/_definitions.json"
  [[ "$(sha256 "$work/source.json")" == "$source_sha256" ]] || { echo "ERROR: source_sha256 mismatch: $(sha256 "$work/source.json")" >&2; exit 1; }
  # Les descriptions (textes) ne servent pas a la validation : sans elles, 330 Ko au lieu de 1,5 Mo.
  # Une propriete nommee « description » est un objet : elle est gardee.
  jq -c 'del(.. | objects | select(.description | type == "string") | .description)' "$work/source.json" >"$schemas"
  echo "schemas_sha256=$(sha256 "$schemas")"
  exit 0
fi

[[ "$(sha256 "$schemas")" == "$schemas_sha256" ]] || { echo "ERROR: $schemas does not match schemas_sha256" >&2; exit 1; }

# L'API lit un champ facultatif a null comme un champ absent : on le retire. Un champ obligatoire a
# null devient donc manquant, et reste une erreur.
(($# > 0)) || set -- -
yq eval 'del(.. | select(tag == "!!null"))' "$@" >"$work/manifestes.yaml"

# kubeconform lit un fichier par type : chacun renvoie a sa definition dans le fichier unique.
mkdir "$work/schemas"
cp "$schemas" "$work/schemas/definitions.json"
jq -r '.definitions | to_entries[] | .key as $name | .value["x-kubernetes-group-version-kind"][]?
  | [(if .group == "" then .version else .group end), .version, (.kind | ascii_downcase), $name] | join(" ")' \
  "$schemas" >"$work/natifs"
while read -r group api kind name; do
  # shellcheck disable=SC2016 # « $ref » est un mot-cle JSON Schema
  printf '{"$ref":"definitions.json#/definitions/%s"}\n' "$name" >"$work/schemas/${group}_${api}_${kind}.json"
done <"$work/natifs"

# Les types des groupes hors de Kubernetes, seuls sautes. Un groupe de CRD contient toujours un point.
# Un type natif sous un groupe qui commence pareil (networking.k8s.oi) est une faute : il n'est pas saute.
yq eval -N -r '(.apiVersion // "") + "/" + (.kind // "")' "$work/manifestes.yaml" | sort -u >"$work/types"
skip="$(awk 'NR == FNR { natif[$1] = 1; split($1, g, "."); proche[g[1] "/" $2 "/" $3] = 1; next }
  { split($0, p, "/"); split(p[1], g, ".")
    if (p[1] ~ /\./ && !(p[1] in natif) && p[3] != "" && !((g[1] "/" p[2] "/" tolower(p[3])) in proche)) print }' "$work/natifs" "$work/types" | paste -sd, -)"

kubeconform -strict -summary -kubernetes-version "${version#v}" -skip "$skip" \
  -schema-location "$work/schemas/{{.Group}}_{{.ResourceAPIVersion}}_{{.ResourceKind}}.json" "$work/manifestes.yaml"
