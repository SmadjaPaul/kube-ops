#!/usr/bin/env bash
# PLT-676 : paquet d'une revue Pi (option B) en ConfigMap immuable, liée à son empreinte.
#
# Le runner dépose dans un dossier, à partir du dépôt récupéré au SHA exact : pr.diff, task.md et,
# lus au commit de base, trusted-AGENTS.md et trusted-CLAUDE.md. Ce script en fait une ConfigMap du
# namespace factory-review :
#   - immutable: true (une modification exige une nouvelle ConfigMap, donc un nouveau nom) ;
#   - empreinte = sha256 du JSON canonique (clés triées) de .data ; nom review-bundle-<16 premiers
#     caractères>, empreinte complète en annotation ; le Job (review-job-render.sh --bundle-sha256)
#     monte ce nom et reçoit l'empreinte, qu'il peut recalculer ;
#   - clés autorisées seulement, texte UTF-8 seulement, 1 000 000 octets au plus (limite d'une ConfigMap).
#
# Usage : bash scripts/optio/review-bundle-render.sh --dir DOSSIER
# Sortie : la ConfigMap en JSON (stdout). Codes : 0 rendue, 2 entrée invalide (rien n'est rendu).
set -euo pipefail

readonly NAMESPACE=factory-review
readonly MAX_BYTES=1000000
readonly REQUIRED=(pr.diff task.md)
readonly OPTIONAL=(trusted-AGENTS.md trusted-CLAUDE.md)

die() { echo "optio-review-bundle-render: $*" >&2; exit 2; }

dir=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --dir) [ "$#" -ge 2 ] || die "--dir needs a value"; dir=$2; shift 2 ;;
    *) die "unknown argument $1" ;;
  esac
done
command -v jq >/dev/null || die "jq is required"
command -v node >/dev/null || die "node is required"
[ -d "$dir" ] || die "--dir DIRECTORY required"

# Aucun autre fichier, ni sous-dossier, ni lien : le paquet est exactement la liste attendue.
while IFS= read -r -d '' entry; do
  name=${entry#"$dir"/}
  case " ${REQUIRED[*]} ${OPTIONAL[*]} " in
    *" $name "*) [ -f "$entry" ] && [ ! -L "$entry" ] || die "not a regular file: $name" ;;
    *) die "unexpected entry in bundle: $name" ;;
  esac
done < <(find "$dir" -mindepth 1 -print0)
for name in "${REQUIRED[@]}"; do [ -f "$dir/$name" ] || die "missing $name"; done

total=0
args=()
for name in "${REQUIRED[@]}" "${OPTIONAL[@]}"; do
  [ -f "$dir/$name" ] || continue
  # Texte UTF-8 valide seulement (une ConfigMap .data n'admet que du texte).
  node -e 'new TextDecoder("utf-8", { fatal: true }).decode(require("fs").readFileSync(process.argv[1]))' \
    "$dir/$name" 2>/dev/null || die "$name is not UTF-8 text"
  total=$((total + $(wc -c <"$dir/$name")))
  args+=(--rawfile "$name" "$dir/$name")
done
[ "$total" -le "$MAX_BYTES" ] || die "bundle too large ($total bytes > $MAX_BYTES): no review"

data=$(jq -cnS "${args[@]}" '$ARGS.named')
sha=$(printf '%s' "$data" | node -e '
  let s = ""; process.stdin.setEncoding("utf8");
  process.stdin.on("data", (c) => (s += c)).on("end", () => console.log(require("crypto").createHash("sha256").update(s).digest("hex")));')
jq -n --argjson data "$data" --arg sha "$sha" --arg ns "$NAMESPACE" '
  {apiVersion: "v1", kind: "ConfigMap", immutable: true,
   metadata: {name: ("review-bundle-" + $sha[0:16]), namespace: $ns,
     labels: {"app.kubernetes.io/name": "factory-review-bundle", "app.kubernetes.io/part-of": "factory-review"},
     annotations: {"factory.review/bundle-sha256": $sha}},
   data: $data}'
