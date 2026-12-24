#!/usr/bin/env bash
# PLT-1089 : AGPL-3.0, article 13. La page docs/postmill-code-source.md dit la version amont et nos
# changements. Version, correctif ou chemin remplace qui change sans la page : echec. Lecture seule.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."

verifier() { # <racine>
  (
    cd "$1"
    app=k8s/applications/catalog/postmill
    page=docs/postmill-code-source.md
    ko() { echo "POSTMILL_CODE_SOURCE=FAIL $* (mettre a jour $page, voir sa derniere section)" >&2; exit 1; }
    [ -f "$page" ] || ko "page absente"

    images=$(grep -oE 'ghcr\.io/postmill-ai/postmill-app:[^" ]+' $app/deployment.yaml | sort -u)
    [ "$(wc -l <<<"$images" | tr -d ' ')" = 1 ] || ko "images Postmill differentes : $images"
    grep -qF "\`$images\`" $page || ko "image absente de la page : $images"
    tag=${images#*:}; tag=${tag%@*}
    grep -qF "github.com/postmill-ai/postmill-app/tree/$tag)" $page || ko "lien vers l'etiquette $tag absent"

    # Fichiers des deux ConfigMap de code et de configuration : la meme liste que le tableau.
    fichiers=$(sed -n '/^configMapGenerator:/,$p' $app/kustomization.yaml | sed -n 's/^      - //p' | sort)
    tableau=$(sed -n 's/^| \[`\([^`]*\)`\].*/\1/p' $page | sort)
    [ "$fichiers" = "$tableau" ] || ko "liste des correctifs : depot [$(echo $fichiers)], page [$(echo $tableau)]"
    for f in $fichiers; do
      somme=$({ sha256sum "$app/$f" 2>/dev/null || shasum -a 256 "$app/$f"; } | cut -d' ' -f1)
      grep -qF "\`$somme\`" <<<"$(grep -F "| [\`$f\`]" $page)" || ko "$f a change (SHA-256 $somme)"
    done

    # Chaque ligne du tableau porte une date (colonne Dates).
    sans_date=$(grep -E '^\| \[`' $page | awk -F'|' '$4 !~ /20[0-9][0-9]-[0-1][0-9]-[0-3][0-9]/ {print $2}')
    [ -z "$sans_date" ] || ko "date manquante :$sans_date"

    # Un correctif peut aussi passer par le demarrage : les lignes command et args sont figees par la page,
    # ecrites sur une ligne ; ni lifecycle ni NODE_OPTIONS.
    demarrage=$(grep -E '^[[:space:]]*(command|args):' $app/deployment.yaml)
    if grep -qvE '(command|args): \[.*\]$' <<<"$demarrage"; then ko "command ou args sur plusieurs lignes"; fi
    if grep -qE 'lifecycle:|NODE_OPTIONS' $app/deployment.yaml; then ko "lifecycle ou NODE_OPTIONS : correctif non decrit"; fi
    somme=$(sed 's/^[[:space:]]*//' <<<"$demarrage" | { sha256sum 2>/dev/null || shasum -a 256; } | cut -d' ' -f1)
    grep -qF "Commandes de démarrage : \`$somme\`" $page || ko "commandes de demarrage changees (SHA-256 $somme)"

    # Tout montage sur le code de l'image (/app) est nomme dans la page, et inversement.
    montes=$(grep -oE "mountPath: [\"']?/app[^, }\"']*" $app/deployment.yaml | sed "s/.*[ \"']//" | sort -u)
    nommes=$(sed -n 's/^- `\(\/app[^`]*\)`.*/\1/p' $page | sort -u)
    [ "$montes" = "$nommes" ] || ko "chemins remplaces : depot [$(echo $montes)], page [$(echo $nommes)]"

    # Le lien montre dans l'interface mene a cette page.
    grep -qF "href=\"https://github.com/SmadjaPaul/kube-ops/blob/main/$page\"" $app/nginx.conf ||
      ko "nginx.conf ne montre plus le lien"
  )
}

verifier .

# Temoins negatifs : chaque changement sans la page doit echouer.
tmp=$(mktemp -d "${TMPDIR:-/tmp}/postmill-code-source.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
app=k8s/applications/catalog/postmill
neuf() {
  rm -rf "$tmp/r"; mkdir -p "$tmp/r/$app" "$tmp/r/docs"
  cp -R "$app/." "$tmp/r/$app/"; cp docs/postmill-code-source.md "$tmp/r/docs/"
}
refuse() { # <nom> <fichier> <expression sed>
  neuf
  sed "$3" "$tmp/r/$2" >"$tmp/modifie"; cp "$tmp/modifie" "$tmp/r/$2"
  if verifier "$tmp/r" >/dev/null 2>&1; then echo "POSTMILL_CODE_SOURCE=FAIL temoin accepte : $1" >&2; exit 1; fi
}
refuse version $app/deployment.yaml 's/postmill-app:v2\.0\.0@/postmill-app:v2.0.1@/g'
refuse digest $app/deployment.yaml 's/\(postmill-app:v2\.0\.0@sha256:\)d74a/\1e74a/g'
refuse correctif-modifie $app/patch-bluesky.cjs '1s/$/ modifie/'
refuse correctif-ajoute $app/kustomization.yaml 's/^      - register-ai\.cjs$/&\n      - deployment.yaml/'
refuse montage-ajoute $app/deployment.yaml 's#mountPath: /tmp }#mountPath: /app/apps/autre.js }#'
refuse lien-retire $app/nginx.conf '/sub_filter/d'
refuse date-retiree docs/postmill-code-source.md 's/| 2026-12-24 (kube-ops#3019)/| (kube-ops#3019)/'
refuse commande-changee $app/deployment.yaml 's#"/patch/register-ai\.cjs"\]#"/patch/autre.cjs"]#'
refuse lifecycle-ajoute $app/deployment.yaml 's/^      containers:$/&\n          lifecycle: {}/'
refuse montage-app $app/deployment.yaml 's#mountPath: /tmp }#mountPath: "/app" }#'
echo "POSTMILL_CODE_SOURCE=PASS temoins=10"
