#!/usr/bin/env bash
# Registre des objets d'admission, d'exception, RBAC et de store de secrets rendus par les racines
# kustomize et les chemins Argo du dépôt : policy/sensitive-objects.tsv (chemin réservé). Une ligne par
# objet : racine, kind, namespace, nom, sha256 du contenu (hors métadonnées autres que nom et namespace).
# Objet absent, empreinte différente ou ligne périmée : échec. Complété par le contrôle de texte de
# tests/harness/optio-pr-scope-check-test.sh. Ne couvre pas les charts déployés directement par Argo,
# ni les surcharges portées par une Application.
#
#   scripts/check-sensitive-manifests.sh [depot]            contrôle
#   scripts/check-sensitive-manifests.sh [depot] --update   réécrit le registre (exceptions gardées)
set -euo pipefail
export LC_ALL=C
here=$(cd "$(dirname "$0")" && pwd -P)
repo=$(cd "${1:-$here/..}" && pwd -P)
registry="$repo/policy/sensitive-objects.tsv"
kinds='^((Validating|Mutating)(AdmissionPolicy|AdmissionPolicyBinding|WebhookConfiguration|Policy)|ClusterPolicy|PolicyException|(Cluster)?Role(Binding)?|(Cluster)?SecretStore)$'
work=$(cd "$(mktemp -d)" && pwd -P)
trap 'rm -rf "$work"' EXIT
die() { printf 'SENSITIVE_MANIFESTS=FAIL %s\n' "$*" >&2; exit 1; }
for tool in yq jq kustomize helm shasum; do command -v "$tool" >/dev/null || die "missing_tool=$tool"; done
cd "$repo"

# Manifestes présents, hors gabarits des charts vendorisés.
charts=$(git ls-files -co --exclude-standard -- 'k8s/*Chart.yaml' | sed 's,Chart\.yaml$,templates/,')
{ git ls-files -z -co --exclude-standard -- k8s | tr '\0' '\n' | while IFS= read -r f; do [ ! -e "$f" ] && [ ! -L "$f" ] || echo "$f"; done |
  grep -iE '\.(ya?ml|json)$' | grep -vF "${charts:-//}" || true; } >"$work/manifests"
[ -s "$work/manifests" ] || die "no_manifest"
tr '\n' '\0' <"$work/manifests" >"$work/manifests0"
xargs -0 iconv -f UTF-8 -t UTF-8 <"$work/manifests0" >"$work/bytes" 2>/dev/null || die "not_utf8"
[ "$(tr -dc '\0' <"$work/bytes" | wc -c)" -eq 0 ] || die "not_utf8=nul_byte"
# Retour chariot, U+0085, U+2028, U+2029 : les lecteurs YAML ne coupent pas ces lignes au même endroit.
! grep -qE $'\r|\xc2\x85|\xe2\x80[\xa8\xa9]' "$work/bytes" || die "line_separator"

known="$work/known"
: >"$known"
: >"$work/exceptions"
if [ -f "$registry" ]; then
  { grep -vE '^(#|exception	)' "$registry" || true; } | sort -u >"$known"
  awk -F'\t' '$1 == "exception" { print $2 }' "$registry" | sort -u >"$work/exceptions"
fi

# 1. Racines : chemins de ce dépôt déployés par une Application ou un ApplicationSet, et kustomizations
#    que personne n'inclut.
xargs -0 yq -o=json -I=0 'explode(.) | select(tag == "!!map") | select(.kind == "Application" or .kind == "ApplicationSet")' \
  <"$work/manifests0" >"$work/apps" || die "unreadable_manifest"
jq -r '(if .kind == "Application" then .spec else .spec.template.spec end) as $s
  | (($s.sources // [$s.source])[] | select(. != null and ((.repoURL // "") | test("/kube-ops(\\.git)?$"))) | .path),
    (.spec.generators // [] | .. | objects | .git? // empty
      | (.directories[]? | select(.exclude != true) | .path), (.files[]?.path | "files:" + .))
  | select(. != null and (contains("{{") | not))' "$work/apps" >"$work/paths" || die "unreadable_application"
while IFS= read -r path; do
  case "$path" in
    files:*) compgen -G "${path#files:}" | sed 's,/[^/]*$,,' || true ;;
    *) compgen -G "$path" || echo "$path" ;;
  esac
done <"$work/paths" >"$work/deployed"

: >"$work/included"
{ grep -E '(^|/)kustomization\.ya?ml$' "$work/manifests" || true; } >"$work/kustomizations"
while IFS= read -r file; do
  dir=$(dirname "$file")
  ! grep -qxF "$dir" "$work/exceptions" || continue
  refs=$(yq '(.resources[], .bases[], .components[]) | select(. != null)' "$file") || die "unreadable_kustomization=$file"
  while IFS= read -r ref; do
    [ -z "$ref" ] || [ ! -d "$dir/$ref" ] || (cd "$dir/$ref" && pwd -P) | sed "s,^$repo/,," >>"$work/included"
  done <<<"$refs"
done <"$work/kustomizations"
{ sed 's,/[^/]*$,,' "$work/kustomizations" | { grep -vxF -f "$work/included" || true; }
  cat "$work/deployed"; } | sed 's,^\./,,;s,/$,,' | sort -u >"$work/roots"
[ -s "$work/roots" ] || die "no_root"

# 2. Rendu (cache et reprises de render-cache.sh) ; un chemin sans kustomization est appliqué tel quel.
render() {
  local work=$1 cache=$2 root=$3 id out
  id=${root//\//_}
  if [ -f "$root/kustomization.yaml" ] || [ -f "$root/kustomization.yml" ]; then
    out=$(bash "$cache" render "$root" 2>"$work/$id.err") || return 1
    yq -o=json -I=0 '.' "$out" >"$work/$id.json" 2>>"$work/$id.err"
  else
    [ -d "$root" ] || return 1
    find "$root" -type f \( -name '*.yaml' -o -name '*.yml' -o -name '*.json' \) -exec yq -o=json -I=0 'explode(.)' {} + \
      >"$work/$id.json" 2>"$work/$id.err"
  fi
}
export -f render
export RENDER_CACHE_REPO="$repo"
# shellcheck disable=SC2016
{ grep -vxF -f "$work/exceptions" "$work/roots" || true; } |
  xargs -P 6 -I{} bash -c 'render "$@" || echo "$3"' _ "$work" "$here/lib/render-cache.sh" {} >"$work/failed"
if [ -s "$work/failed" ]; then
  while IFS= read -r root; do tail -c 400 "$work/${root//\//_}.err" >&2 2>/dev/null || true; done <"$work/failed"
  die "render_failed=$(sort "$work/failed" | tr '\n' ' ')"
fi

# 3. Une ligne par objet sensible, empreinte du contenu canonique.
mkdir "$work/objects"
: >"$work/keys"
while IFS= read -r root; do
  ! grep -qxF "$root" "$work/exceptions" || continue
  jq -rS --arg k "$kinds" --arg r "$root" 'recurse(if type == "object" and .kind == "List" then .items[]? else empty end)
    | select(type == "object" and ((.kind | type) == "string") and (.kind | test($k)) and has("metadata"))
    | .metadata |= {name, namespace}
    | [$r, .kind, (.metadata.namespace // "-"), (.metadata.name // "-"), tojson] | join("\u001f")' \
    "$work/${root//\//_}.json" >>"$work/keys" || die "unreadable_render=$root"
done <"$work/roots"
awk -F'\037' -v d="$work/objects" '{ f = sprintf("%s/%06d", d, NR); print $5 >f; close(f)
  print $1 "\t" $2 "\t" $3 "\t" $4 }' "$work/keys" >"$work/names"
: >"$work/sums"
[ ! -s "$work/names" ] || (cd "$work/objects" && find . -type f | sort | xargs shasum -a 256 | cut -d' ' -f1) >"$work/sums"
paste "$work/names" "$work/sums" | sed '/^$/d' | sort -u >"$work/current"

if [ "${2:-}" = --update ]; then
  mkdir -p "$repo/policy"
  {
    echo "# racine<TAB>kind<TAB>namespace<TAB>nom<TAB>sha256 ; « exception<TAB>racine » : racine non rendue."
    sed 's,^,exception	,' "$work/exceptions"
    cat "$work/current"
  } >"$registry"
  cp "$work/current" "$known"
fi
show() { head -20 "$1" | cut -f1-4 | tr '\t\n' '/ '; }
comm -23 "$work/current" "$known" >"$work/new"
comm -13 "$work/current" "$known" >"$work/stale"
sed 's/^/SENSITIVE_MANIFESTS_EXCEPTION root=/' "$work/exceptions"
[ ! -s "$work/new" ] || die "not_registered=$(show "$work/new")"
[ ! -s "$work/stale" ] || die "stale_entry=$(show "$work/stale")"
echo "SENSITIVE_MANIFESTS=PASS manifests=$(wc -l <"$work/manifests" | tr -d ' ') roots=$(wc -l <"$work/roots" | tr -d ' ') objects=$(wc -l <"$work/current" | tr -d ' ')"
