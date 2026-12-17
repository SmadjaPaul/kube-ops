#!/usr/bin/env bash
# PLT-837 : contrat de qualification du digest MySQL 8.4.13 de Fleet.
#
# Le digest `mysql:8.4.13@sha256:32e5836...` du StatefulSet `fleet-mysql-fast`
# (k8s/optional/fleet/mysql.yaml) a ete qualifie par la PR Renovate
# `renovate/mysql-8.4.13` (kube-ops#2145) sur la tete `ae3a2c95...`, fusionnee
# par le commit `e438a1be6...`. La fiche
# docs/operations/plt-837-mysql-8-4-13-digest-qualification-2026-12-17.md porte
# la qualification (tete, checks a tete exacte, voie de merge, fenetre de
# redemarrage).
#
# Ce contrat relie la fiche au desired state et a l'historique Git :
#   - le digest qualifie de la fiche est celui du desired state, et lui seul ;
#   - le commit de fusion existe, est un ancetre de HEAD, ne touche que la ligne
#     de l'image et porte le digest qualifie ;
#   - la fusion a eu lieu hors de la fenetre protegee 01:00-06:00 UTC ;
#   - la fiche nomme les checks requis, la fenetre et le reste (runtime non
#     exerce).
#
# Un digest nouveau (Renovate) fait echouer le contrat : la qualification doit
# etre refaite (fiche mise a jour) avant qu'un digest non qualifie n'atteigne le
# cluster.
#
# Statique : aucun cluster, aucun secret, aucun reseau, aucune ecriture dans le
# depot (mktemp seulement).
set -euo pipefail

command -v yq >/dev/null 2>&1 || { echo "ERROR: yq required" >&2; exit 2; }
command -v git >/dev/null 2>&1 || { echo "ERROR: git required" >&2; exit 2; }

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
record_rel="docs/operations/plt-837-mysql-8-4-13-digest-qualification-2026-12-17.md"
manifest_rel="k8s/optional/fleet/mysql.yaml"
record="$repo_root/$record_rel"
manifest="$repo_root/$manifest_rel"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/fleet-mysql-digest.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

fail() { echo "FLEET_MYSQL_DIGEST_QUALIFICATION=FAIL $*" >&2; exit 1; }

# --- helpers -------------------------------------------------------------------

# record_value <cle> <fiche> : la valeur de la ligne "- `cle` : `valeur`".
record_value() {
  awk -v key="$1" '
    index($0, "- `" key "` : `") == 1 {
      line = substr($0, length("- `" key "` : `") + 1)
      sub(/`.*$/, "", line)
      print line
      exit
    }' "$2"
}

# manifest_image <manifeste> : l'image du conteneur `mysql` du StatefulSet Fleet.
manifest_image() {
  yq -r 'select(.kind == "StatefulSet" and .metadata.name == "fleet-mysql-fast")
    | .spec.template.spec.containers[] | select(.name == "mysql") | .image' "$1"
}

# --- 1. la fiche et le desired state -------------------------------------------

# check_record <fiche> <manifeste> : 0 = conforme, 1 = ecart (raisons sur stdout).
check_record() {
  local record_file="$1" manifest_file="$2" rc=0 declared image
  if [[ ! -f "$record_file" ]]; then
    echo "fiche de qualification absente : $record_file"
    return 1
  fi
  if [[ ! -f "$manifest_file" ]]; then
    echo "manifeste absent : $manifest_file"
    return 1
  fi

  declared="$(record_value digest_qualifie "$record_file")"
  if [[ ! "$declared" =~ ^mysql:8\.4\.13@sha256:[0-9a-f]{64}$ ]]; then
    echo "digest qualifie illisible ou mal forme dans la fiche : '$declared'"
    rc=1
  fi

  image="$(manifest_image "$manifest_file")"
  if [[ "$image" != "$declared" ]]; then
    echo "ecart de digest : fiche=$declared desired state=$image"
    rc=1
  fi
  # MySQL 8.4 est la ligne LTS qualifiee (renovate.json : lignes 8.4 et 9.7).
  if [[ "$image" != mysql:8.4.* ]]; then
    echo "image hors de la ligne qualifiee 8.4 : $image"
    rc=1
  fi

  for required_check in docs-required pr-scope-check v1-contract workflow-integrity factory-review; do
    if ! grep -q -- "$required_check" "$record_file"; then
      echo "check requis absent de la fiche : $required_check"
      rc=1
    fi
  done
  for marker in '01:00' '06:00'; do
    if ! grep -q -- "$marker" "$record_file"; then
      echo "fenetre de redemarrage absente de la fiche : $marker"
      rc=1
    fi
  done
  if ! grep -q '^## Reste' "$record_file"; then
    echo "section '## Reste' absente de la fiche"
    rc=1
  fi
  if ! grep -qiE 'runtime non exerc' "$record_file"; then
    echo "la fiche doit dire que le runtime n'est pas exerce"
    rc=1
  fi
  return "$rc"
}

# --- 2. la fiche et l'historique Git -------------------------------------------

# check_history <racine git> <fiche> <chemin du manifeste> : 0 = conforme, 1 = ecart.
check_history() {
  local repo="$1" record_file="$2" manifest_path="$3" rc=0
  local merge head digest digest_hex added removed path touched removed_lines added_lines epoch minutes

  merge="$(record_value commit_de_fusion "$record_file")"
  head="$(record_value tete_qualifiee "$record_file")"
  digest="$(record_value digest_qualifie "$record_file")"
  digest_hex="${digest##*sha256:}"

  if [[ ! "$merge" =~ ^[0-9a-f]{40}$ ]]; then
    echo "commit de fusion illisible dans la fiche : '$merge'"
    return 1
  fi
  if [[ ! "$head" =~ ^[0-9a-f]{40}$ ]]; then
    echo "tete qualifiee illisible dans la fiche : '$head'"
    rc=1
  fi
  if ! git -C "$repo" cat-file -e "${merge}^{commit}" 2>/dev/null; then
    echo "commit de fusion absent de l'historique : $merge"
    return 1
  fi
  if ! git -C "$repo" merge-base --is-ancestor "$merge" HEAD; then
    echo "le commit de fusion n'est pas un ancetre de HEAD : $merge"
    rc=1
  fi

  # La fusion porte le digest seul : un fichier, une ligne ajoutee, une retiree.
  touched="$(git -C "$repo" show --numstat --format='' "$merge" | sed '/^$/d' | wc -l | tr -d ' ')"
  read -r added removed path <<<"$(git -C "$repo" show --numstat --format='' "$merge" | sed '/^$/d')"
  if [[ "$touched" != "1" || "$added" != "1" || "$removed" != "1" || "$path" != "$manifest_path" ]]; then
    echo "la fusion ne porte pas le digest seul : $touched fichier(s), $added ajout(s), $removed retrait(s), $path"
    rc=1
  fi
  removed_lines="$(git -C "$repo" show --format='' --unified=0 "$merge" -- "$manifest_path" | grep -c '^-[^-]' || true)"
  added_lines="$(git -C "$repo" show --format='' --unified=0 "$merge" -- "$manifest_path" | grep -c '^+[^+]' || true)"
  if [[ "$removed_lines" != "1" || "$added_lines" != "1" ]]; then
    echo "la fusion change autre chose que la ligne de l'image : $removed_lines retrait(s), $added_lines ajout(s)"
    rc=1
  fi
  if ! git -C "$repo" show --format='' --unified=0 "$merge" -- "$manifest_path" |
    grep -q "^+.*image: mysql:8\.4\.13@sha256:${digest_hex}$"; then
    echo "la ligne ajoutee ne porte pas le digest qualifie : $digest"
    rc=1
  fi
  if ! git -C "$repo" show "${merge}:${manifest_path}" | grep -qF "sha256:${digest_hex}"; then
    echo "le commit de fusion ne porte pas le digest qualifie : $digest"
    rc=1
  fi
  if git -C "$repo" show "${merge}^:${manifest_path}" | grep -qF "sha256:${digest_hex}"; then
    echo "le parent du commit de fusion porte deja le digest qualifie"
    rc=1
  fi

  # Fenetre protegee : pas de fusion d'un digest entre 01:00 et 06:00 UTC.
  epoch="$(git -C "$repo" show -s --format=%ct "$merge")"
  minutes=$(((epoch % 86400) / 60))
  if ((minutes >= 60 && minutes < 360)); then
    echo "fusion dans la fenetre protegee 01:00-06:00 UTC : ${minutes} minutes"
    rc=1
  fi
  return "$rc"
}

# --- 3. le depot reel ----------------------------------------------------------

if ! check_record "$record" "$manifest" >"$tmp/record.out" 2>&1; then
  cat "$tmp/record.out" >&2
  fail "la fiche de qualification et le desired state ne concordent pas"
fi
if ! check_history "$repo_root" "$record" "$manifest_rel" >"$tmp/history.out" 2>&1; then
  cat "$tmp/history.out" >&2
  fail "la qualification n'est pas reliee a l'historique Git"
fi

digest="$(record_value digest_qualifie "$record")"
digest_hex="${digest##*sha256:}"
head_sha="$(record_value tete_qualifiee "$record")"
merge_sha="$(record_value commit_de_fusion "$record")"

# --- 4. fixtures negatives -----------------------------------------------------

# Un desired state dont le digest n'est pas qualifie : refuse.
cp "$manifest" "$tmp/manifest.yaml"
sed -i "s/sha256:${digest_hex}/sha256:1111111111111111111111111111111111111111111111111111111111111111/" "$tmp/manifest.yaml"
if check_record "$record" "$tmp/manifest.yaml" >"$tmp/unqualified.out" 2>&1; then
  fail "le contrat accepte un desired state dont le digest n'est pas qualifie"
fi
grep -q 'ecart de digest' "$tmp/unqualified.out" ||
  fail "l'ecart de digest n'est pas signale : $(tr '\n' ' ' <"$tmp/unqualified.out")"

# Une fiche qui decrit un autre digest : refuse.
sed "s#^- \`digest_qualifie\` : \`[^\`]*\`#- \`digest_qualifie\` : \`mysql:8.4.13@sha256:2222222222222222222222222222222222222222222222222222222222222222\`#" \
  "$record" >"$tmp/other-digest.md"
if check_record "$tmp/other-digest.md" "$manifest" >"$tmp/other-digest.out" 2>&1; then
  fail "le contrat accepte une fiche qui qualifie un autre digest"
fi
grep -q 'ecart de digest' "$tmp/other-digest.out" ||
  fail "l'ecart de digest n'est pas signale : $(tr '\n' ' ' <"$tmp/other-digest.out")"

# Une fiche absente : refuse.
if check_record "$tmp/absent.md" "$manifest" >"$tmp/absent.out" 2>&1; then
  fail "le contrat accepte une fiche de qualification absente"
fi

# Un commit de fusion inconnu : l'historique ne peut pas etre relie.
sed "s#^- \`commit_de_fusion\` : \`[^\`]*\`#- \`commit_de_fusion\` : \`0000000000000000000000000000000000000000\`#" \
  "$record" >"$tmp/unknown-merge.md"
if check_history "$repo_root" "$tmp/unknown-merge.md" "$manifest_rel" >"$tmp/unknown-merge.out" 2>&1; then
  fail "le contrat accepte un commit de fusion inconnu"
fi
grep -q 'absent de l.historique' "$tmp/unknown-merge.out" ||
  fail "le commit de fusion inconnu n'est pas signale : $(tr '\n' ' ' <"$tmp/unknown-merge.out")"

echo "FLEET_MYSQL_DIGEST_QUALIFICATION=PASS digest=${digest_hex} tete=${head_sha:0:8} fusion=${merge_sha:0:8}"
