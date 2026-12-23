#!/usr/bin/env bash
# Tout objet d'admission, d'exception, RBAC ou de store de secrets doit venir d'un chemin réservé
# (scripts/optio/pr-scope-check.sh). Deux lectures : les sources analysées par yq, et le rendu des racines
# kustomize avec l'origine de chaque objet. Un objet rendu par un chart Helm ou une ressource distante doit
# figurer dans policy/sensitive-objects.tsv. Toute lecture impossible est un échec.
#
#   scripts/check-sensitive-manifests.sh [depot]            contrôle
#   scripts/check-sensitive-manifests.sh [depot] --update   réécrit policy/sensitive-objects.tsv
set -euo pipefail
export LC_ALL=C
here=$(cd "$(dirname "$0")" && pwd -P)
repo=$(cd "${1:-$here/..}" && pwd -P)
baseline="$repo/policy/sensitive-objects.tsv"
kinds='^((Validating|Mutating)(AdmissionPolicy|AdmissionPolicyBinding|WebhookConfiguration|Policy)|ClusterPolicy|PolicyException|(Cluster)?Role(Binding)?|(Cluster)?SecretStore)$'
work=$(cd "$(mktemp -d)" && pwd -P)
trap 'rm -rf "$work"' EXIT
die() { printf 'SENSITIVE_MANIFESTS=FAIL %s\n' "$*" >&2; exit 1; }
for tool in yq jq kustomize helm; do command -v "$tool" >/dev/null || die "missing_tool=$tool"; done
# Rendu sur une copie des fichiers suivis : rien n'est écrit dans le dépôt (charts/ compris).
mkdir "$work/src" "$work/out"
# Poste avec mise : la copie garde les versions épinglées du dépôt.
if [ -f "$here/../mise.toml" ]; then cp "$here/../mise.toml" "$work/src/" && cp "$here/../mise.toml" "$work/"; fi
export MISE_TRUSTED_CONFIG_PATHS="$work"
git -C "$repo" ls-files -z -- k8s | tar -C "$repo" --null -T - -cf - | tar -xf - -C "$work/src"
cd "$work/src"
# Manifestes suivis, hors gabarits des charts vendorisés (couverts par le rendu).
charts=$(find k8s -name Chart.yaml -exec dirname {} \; | sed 's,$,/templates/,')
find k8s \( -type f -o -type l \) | grep -iE '\.(ya?ml|json)$' | { grep -vF "${charts:-//}" || true; } >"$work/manifests"
tr '\n' '\0' <"$work/manifests" >"$work/manifests0"
xargs -0 iconv -f UTF-8 -t UTF-8 <"$work/manifests0" >"$work/bytes" 2>/dev/null || die "not_utf8"
[ "$(tr -dc '\0' <"$work/bytes" | wc -c)" -eq 0 ] || die "not_utf8=nul_byte"
# Retour chariot, U+0085, U+2028, U+2029 : les lecteurs YAML ne coupent pas ces lignes au même endroit.
! grep -qE $'\r|\xc2\x85|\xe2\x80[\xa8\xa9]' "$work/bytes" || die "line_separator"
! grep -qF 'config.kubernetes.io/origin' "$work/bytes" || die "origin_annotation"
# 1. Sources analysées : un objet complet (apiVersion et kind sensible), à toute profondeur.
xargs -0 yq -o=json -I=0 'explode(.) | {"f": filename, "d": .}' <"$work/manifests0" >"$work/parsed" ||
  die "unreadable_manifest"
jq -r --arg k "$kinds" 'select([.d | .. | objects | select(has("apiVersion") and (.kind | type) == "string"
  and (.kind | test($k)))] | length > 0) | .f' "$work/parsed" >"$work/local"
# 2. Racines : les kustomizations que personne n'inclut. Toutes sont rendues, sauf l'agrégat déjà cassé.
: >"$work/all"
: >"$work/included"
while IFS= read -r file; do
  dir=$(dirname "$file")
  others=$(yq '(.resources[], .bases[], .components[], .crds[], .patches[].path, .patchesStrategicMerge[],
    .patchesJson6902[].path, .replacements[].path, .transformers[], .generators[], .validators[]) | select(. != null)' \
    "$file") || die "unreadable_kustomization=$file"
  unread=$(grep -v -e '://' -e '^github.com/' <<<"$others" | grep -E '^[^[:space:]:{]+\.[A-Za-z0-9]+$' |
    grep -viE '\.(ya?ml|json)$' | while IFS= read -r ref; do [ ! -f "$dir/$ref" ] || echo "$ref"; done) || true
  [ -z "$unread" ] || die "unread_extension=$dir/$unread"
  children=""
  while IFS= read -r ref; do
    case "$ref" in '' | *://* | github.com/*) continue ;; esac
    if [ -d "$dir/$ref" ]; then
      children+="$(cd "$dir/$ref" && pwd -P | sed "s,^$work/src/,,")"$'\n'
    fi
  done < <(yq '(.resources[], .bases[], .components[]) | select(. != null)' "$file")
  [ "$dir" != k8s/infrastructure ] || continue
  printf '%s\n' "$dir" >>"$work/all"
  printf '%s' "$children" >>"$work/included"
done < <(grep -E '(^|/)([Kk]ustomization\.ya?ml|Kustomization)$' <(find k8s -type f))
sort -u "$work/all" | { grep -vxF -f "$work/included" || true; } >"$work/roots"
# 3. Rendu avec l'origine de chaque objet.
render() {
  local work=$1 root=$2 wrap
  wrap="$work/w/${root//\//_}"
  mkdir -p "$wrap"
  printf 'resources: [../../src/%s]\nbuildMetadata: [originAnnotations]\n' "$root" >"$wrap/kustomization.yaml"
  kustomize build --enable-helm "$wrap" >"$work/out/${root//\//_}.yaml" 2>"$work/out/${root//\//_}.err"
}
export -f render
# Une reprise : deux racines qui partagent une base téléchargent le même chart en même temps.
xargs -P 6 -I{} bash -c 'render "$@" || render "$@" || { echo "$2"; tail -c 300 "$1/out/${2//\//_}.err"; exit 1; }' \
  _ "$work" {} <"$work/roots" >"$work/failed" || die "render_failed=$(tr '\n' ' ' <"$work/failed")"
find "$work/out" -name '*.yaml' -exec yq -o=json -I=0 '.' {} + >"$work/rendered" || die "unreadable_render"
# Une ligne par objet sensible : type d'origine, origine, identité.
jq -r --arg k "$kinds" 'select(type == "object" and ((.kind // "") | test($k)))
  | (.metadata.annotations["config.kubernetes.io/origin"] // "") as $o
  | ($o | capture("(^|\n)repo: (?<v>[^\n]+)").v? // null) as $repo
  | ($o | capture("(^|\n)configuredIn: (\\.\\./)*src/(?<v>[^\n]+)").v? // null) as $chart
  | ($o | capture("(^|\n)path: (\\.\\./)*src/(?<v>[^\n]+)").v? // null) as $path
  | (if $repo then ["generated", $repo] elif $chart then ["generated", $chart]
     elif $path then ["local", $path] else ["unknown", "-"] end)
    + ["\(.kind)/\(.metadata.namespace // "")/\(.metadata.name)"] | @tsv' "$work/rendered" >"$work/objects"
! grep -q '^unknown' "$work/objects" || die "unknown_origin=$(grep '^unknown' "$work/objects" | head -5 | tr '\n' ' ')"
awk -F'\t' '$1 == "local" { print $2 }' "$work/objects" >>"$work/local"
sort -u "$work/local" | jq -Rn '[inputs | {path: ., additions: 0, deletions: 0}]' >"$work/local.json"
bash "$here/optio/pr-scope-check.sh" --files "$work/local.json" >"$work/scope" 2>&1 || true
sed -n 's/^FAIL: [a-z]* réservé .* : //p' "$work/scope" | sort -u >"$work/reserved"
unreserved=$({ sort -u "$work/local" | grep -vxF -f "$work/reserved" || true; } | tr '\n' ' ')
awk -F'\t' '$1 == "generated" { print $2 "\t" $3 }' "$work/objects" | sort -u >"$work/generated"
if [ "${2:-}" = --update ]; then
  mkdir -p "$repo/policy"
  {
    echo "# Objets sensibles produits par un chart ou une ressource distante : origine<TAB>Type/namespace/nom,..."
    awk -F'\t' '$1 != s { if (s != "") print s "\t" l; s = $1; l = $2; next } { l = l "," $2 }
      END { if (s != "") print s "\t" l }' "$work/generated"
  } >"$baseline"
fi
known="$work/known"
: >"$known"
[ ! -f "$baseline" ] || awk -F'\t' '!/^#/ { n = split($2, o, ","); for (i = 1; i <= n; i++) print $1 "\t" o[i] }' \
  "$baseline" >"$known"
new=$({ grep -vxF -f "$known" "$work/generated" || true; } | tr '\t\n' '  ')
[ -z "$unreserved" ] || die "not_reserved=$unreserved"
[ -z "$new" ] || die "generated_not_listed=$new"
echo "SENSITIVE_MANIFESTS=PASS manifests=$(wc -l <"$work/manifests" | tr -d ' ') roots=$(wc -l <"$work/roots" | tr -d ' ') generated=$(wc -l <"$work/generated" | tr -d ' ')"
