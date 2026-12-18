#!/usr/bin/env bash
# PLT-837 : contrat de qualification du digest MySQL 8.4.13 de Fleet.
#
# Le digest `mysql:8.4.13@sha256:32e5836...` du StatefulSet `fleet-mysql-fast`
# (k8s/optional/fleet/mysql.yaml) a ete qualifie par la PR Renovate
# `renovate/mysql-8.4.13` (kube-ops#2145), fusionnee sur `main` par le commit
# `e438a1be6...`. La fiche
# docs/operations/plt-837-mysql-8-4-13-digest-qualification-2026-12-17.md porte
# la qualification (tete qualifiee, checks de la PR et de la fusion, voie de
# merge, fenetre de redemarrage).
#
# Ce contrat relie la fiche au desired state, a l'historique Git et aux preuves :
#   - le digest qualifie de la fiche est celui du desired state, et lui seul ;
#   - la tete qualifiee (l etat qualifie sur `main`) existe, est un ancetre de
#     la branche de base, n est pas la tete de la branche de la PR, ne touche
#     que la ligne de l image et porte le digest qualifie ;
#   - le message de cette tete qualifiee cite la PR qualifiee ;
#   - la fusion a eu lieu hors de la fenetre protegee 01:00-06:00 UTC ;
#   - la fiche donne, pour chaque check requis, un resultat et sa cible (la PR
#     qualifiee ou la tete qualifiee).
#
# Pourquoi la tete de la PR (`ae3a2c95...`) n est pas une valeur du contrat :
# la branche `renovate/mysql-8.4.13` a ete supprimee apres la fusion (l API
# GitHub renvoie 404 sur cette branche), l objet n est donc plus dans aucun
# clone et un contrat statique, hors ligne, ne peut pas exiger son existence :
# la porte de `main` echouerait des la suppression de la branche. L ancrage
# verifiable est la tete qualifiee, un commit de `main` ; la tete de la PR reste
# une preuve citee dans la fiche.
#
# Un digest nouveau (Renovate) fait echouer le contrat : la qualification doit
# etre refaite (fiche mise a jour) avant qu un digest non qualifie n atteigne le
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

# Checks exiges par la porte de merge (sur la PR qualifiee) et par la porte du
# depot (sur la tete qualifiee).
merge_gate_checks=(docs-required pr-scope-check workflow-integrity factory-review)
head_gate_checks=(v1-contract)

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

# base_ref <racine git> : la branche de base du depot, telle que le clone la
# expose. La CI clone toutes les branches (`refs/remotes/origin/main`), un clone
# local peut n avoir que `refs/heads/main`.
base_ref() {
  local repo="$1" candidate
  for candidate in refs/remotes/origin/main refs/heads/main main; do
    if git -C "$repo" rev-parse --verify -q "$candidate" >/dev/null 2>&1; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  return 1
}

# table_rows <fiche> : les lignes de tableau de checks, "check|cible|verdict".
# Seules les lignes dont la premiere cellule est un nom de check sont retenues.
table_rows() {
  awk -F'|' '
    /^\|/ {
      if (NF < 5) next;
      check = $2; cible = $3; verdict = $4;
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", check);
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", cible);
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", verdict);
      if (check !~ /^`[a-z0-9][a-z0-9-]*`$/) next;
      gsub(/`/, "", check);
      gsub(/`/, "", cible);
      print check "|" cible "|" verdict;
    }' "$1"
}

# status_paragraph <fiche> : le paragraphe "Statut : ..." de la fiche.
status_paragraph() {
  awk '/^Statut[ ]*:/{flag=1} flag && /^$/{exit} flag{print}' "$1"
}

# --- 1. la fiche et le desired state -------------------------------------------

# check_record <fiche> <manifeste> : 0 = conforme, 1 = ecart (raisons sur stdout).
check_record() {
  local record_file="$1" manifest_file="$2" rc=0 declared image pr head status rows verdict check cible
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

  pr="$(record_value pr_qualifiee "$record_file")"
  if [[ ! "$pr" =~ ^[0-9]+$ ]]; then
    echo "PR qualifiee illisible dans la fiche : '$pr'"
    rc=1
  fi
  head="$(record_value tete_qualifiee "$record_file")"
  if [[ ! "$head" =~ ^[0-9a-f]{40}$ ]]; then
    echo "tete qualifiee illisible dans la fiche : '$head'"
    rc=1
  fi

  # Chaque check requis porte un resultat PASS et une cible : la PR qualifiee
  # pour la porte de merge, la tete qualifiee pour la porte du depot.
  rows="$(table_rows "$record_file")"
  for required_check in "${merge_gate_checks[@]}"; do
    verdict="$(awk -F'|' -v c="$required_check" -v p="kube-ops#$pr" '$1==c && $2==p {print $3; exit}' <<<"$rows")"
    if [[ "$verdict" != "PASS" ]]; then
      echo "check requis sans resultat PASS a la cible de la PR qualifiee : $required_check"
      rc=1
    fi
  done
  for required_check in "${head_gate_checks[@]}"; do
    verdict="$(awk -F'|' -v c="$required_check" -v h="$head" '$1==c && $2==h {print $3; exit}' <<<"$rows")"
    if [[ "$verdict" != "PASS" ]]; then
      echo "check requis sans resultat PASS a la tete qualifiee : $required_check"
      rc=1
    fi
  done
  # Aucun check requis ne porte un autre verdict que PASS.
  while IFS='|' read -r check cible verdict; do
    for required_check in "${merge_gate_checks[@]}" "${head_gate_checks[@]}"; do
      if [[ "$check" == "$required_check" && "$verdict" != "PASS" ]]; then
        echo "verdict non PASS pour un check requis : $check ($verdict)"
        rc=1
      fi
    done
  done <<<"$rows"

  # Le statut annonce un resultat de CI rattache a la tete qualifiee.
  status="$(status_paragraph "$record_file")"
  if [[ "$status" != *"$head"* ]]; then
    echo "le statut de la fiche ne cite pas la tete qualifiee : $head"
    rc=1
  fi
  if [[ "$status" != *PASS* ]]; then
    echo "le statut de la fiche n annonce aucun resultat de CI"
    rc=1
  fi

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
    echo "la fiche doit dire que le runtime n est pas exerce"
    rc=1
  fi
  return "$rc"
}

# --- 2. la fiche et l'historique Git -------------------------------------------

# check_history <racine git> <fiche> <chemin du manifeste> : 0 = conforme, 1 = ecart.
check_history() {
  local repo="$1" record_file="$2" manifest_path="$3" rc=0
  local head head_full digest digest_hex pr base touched added removed path
  local removed_lines added_lines epoch minutes message

  head="$(record_value tete_qualifiee "$record_file")"
  digest="$(record_value digest_qualifie "$record_file")"
  pr="$(record_value pr_qualifiee "$record_file")"
  digest_hex="${digest##*sha256:}"

  if [[ ! "$head" =~ ^[0-9a-f]{40}$ ]]; then
    echo "tete qualifiee illisible dans la fiche : '$head'"
    return 1
  fi
  if [[ ! "$pr" =~ ^[0-9]+$ ]]; then
    echo "PR qualifiee illisible dans la fiche : '$pr'"
    return 1
  fi
  if ! git -C "$repo" cat-file -e "${head}^{commit}" 2>/dev/null; then
    echo "tete qualifiee absente de l historique : $head"
    return 1
  fi
  head_full="$(git -C "$repo" rev-parse "${head}^{commit}")"

  # La tete qualifiee n est pas la tete de la branche : une PR ne se qualifie
  # pas elle-meme.
  if [[ "$head_full" == "$(git -C "$repo" rev-parse HEAD)" ]]; then
    echo "la tete qualifiee est la tete de la branche : $head"
    rc=1
  fi

  # La tete qualifiee est sur la branche de base : un commit de branche de PR
  # n y est pas. L ancetre de HEAD ne suffit pas (HEAD est la branche de la PR).
  if ! base="$(base_ref "$repo")"; then
    echo "branche de base introuvable dans le depot"
    return 1
  fi
  if ! git -C "$repo" merge-base --is-ancestor "$head_full" "$base"; then
    echo "tete qualifiee absente de la branche de base $base : $head"
    rc=1
  fi
  if ! git -C "$repo" merge-base --is-ancestor "$head_full" HEAD; then
    echo "la tete qualifiee n est pas un ancetre de HEAD : $head"
    rc=1
  fi

  # La fusion porte le digest seul : un fichier, une ligne ajoutee, une retiree.
  touched="$(git -C "$repo" show --numstat --format='' "$head_full" | sed '/^$/d' | wc -l | tr -d ' ')"
  read -r added removed path <<<"$(git -C "$repo" show --numstat --format='' "$head_full" | sed '/^$/d')"
  if [[ "$touched" != "1" || "$added" != "1" || "$removed" != "1" || "$path" != "$manifest_path" ]]; then
    echo "la fusion ne porte pas le digest seul : $touched fichier(s), $added ajout(s), $removed retrait(s), $path"
    rc=1
  fi
  removed_lines="$(git -C "$repo" show --format='' --unified=0 "$head_full" -- "$manifest_path" | grep -c '^-[^-]' || true)"
  added_lines="$(git -C "$repo" show --format='' --unified=0 "$head_full" -- "$manifest_path" | grep -c '^+[^+]' || true)"
  if [[ "$removed_lines" != "1" || "$added_lines" != "1" ]]; then
    echo "la fusion change autre chose que la ligne de l image : $removed_lines retrait(s), $added_lines ajout(s)"
    rc=1
  fi
  if ! git -C "$repo" show --format='' --unified=0 "$head_full" -- "$manifest_path" |
    grep -q "^+.*image: mysql:8\.4\.13@sha256:${digest_hex}$"; then
    echo "la ligne ajoutee ne porte pas le digest qualifie : $digest"
    rc=1
  fi
  if ! git -C "$repo" show "${head_full}:${manifest_path}" | grep -qF "sha256:${digest_hex}"; then
    echo "le commit de fusion ne porte pas le digest qualifie : $digest"
    rc=1
  fi
  if git -C "$repo" show "${head_full}^:${manifest_path}" | grep -qF "sha256:${digest_hex}"; then
    echo "le parent du commit de fusion porte deja le digest qualifie"
    rc=1
  fi

  # La fusion cite la PR qualifiee : le message relie la fiche a la PR.
  message="$(git -C "$repo" show -s --format=%B "$head_full")"
  if ! grep -q "(#$pr)" <<<"$message"; then
    echo "le message de la tete qualifiee ne cite pas la PR qualifiee (#$pr)"
    rc=1
  fi

  # Fenetre protegee : pas de fusion d un digest entre 01:00 et 06:00 UTC.
  epoch="$(git -C "$repo" show -s --format=%ct "$head_full")"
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
  fail "la qualification n est pas reliee a l historique Git"
fi

digest="$(record_value digest_qualifie "$record")"
digest_hex="${digest##*sha256:}"
head_sha="$(record_value tete_qualifiee "$record")"
pr_number="$(record_value pr_qualifiee "$record")"

# --- 4. fixtures negatives -----------------------------------------------------

# Un desired state dont le digest n est pas qualifie : refuse.
cp "$manifest" "$tmp/manifest.yaml"
sed -i "s/sha256:${digest_hex}/sha256:1111111111111111111111111111111111111111111111111111111111111111/" "$tmp/manifest.yaml"
if check_record "$record" "$tmp/manifest.yaml" >"$tmp/unqualified.out" 2>&1; then
  fail "le contrat accepte un desired state dont le digest n est pas qualifie"
fi
grep -q 'ecart de digest' "$tmp/unqualified.out" ||
  fail "l ecart de digest n est pas signale : $(tr '\n' ' ' <"$tmp/unqualified.out")"

# Une fiche qui decrit un autre digest : refuse.
sed "s#^- \`digest_qualifie\` : \`[^\`]*\`#- \`digest_qualifie\` : \`mysql:8.4.13@sha256:2222222222222222222222222222222222222222222222222222222222222222\`#" \
  "$record" >"$tmp/other-digest.md"
if check_record "$tmp/other-digest.md" "$manifest" >"$tmp/other-digest.out" 2>&1; then
  fail "le contrat accepte une fiche qui qualifie un autre digest"
fi
grep -q 'ecart de digest' "$tmp/other-digest.out" ||
  fail "l ecart de digest n est pas signale : $(tr '\n' ' ' <"$tmp/other-digest.out")"

# Une fiche absente : refuse.
if check_record "$tmp/absent.md" "$manifest" >"$tmp/absent.out" 2>&1; then
  fail "le contrat accepte une fiche de qualification absente"
fi

# Une tete qualifiee inconnue : l historique ne peut pas etre relie.
sed "s#^- \`tete_qualifiee\` : \`[^\`]*\`#- \`tete_qualifiee\` : \`0000000000000000000000000000000000000000\`#" \
  "$record" >"$tmp/unknown-head.md"
if check_history "$repo_root" "$tmp/unknown-head.md" "$manifest_rel" >"$tmp/unknown-head.out" 2>&1; then
  fail "le contrat accepte une tete qualifiee inconnue"
fi
grep -q 'absente de l.historique' "$tmp/unknown-head.out" ||
  fail "la tete qualifiee inconnue n est pas signalee : $(tr '\n' ' ' <"$tmp/unknown-head.out")"

# Une PR qui se qualifie elle-meme : son commit de branche n est pas sur la
# branche de base, l ancetre de HEAD ne suffit pas.
fixture_repo="$tmp/pr-branch"
mkdir -p "$fixture_repo/$(dirname "$manifest_rel")"
git -C "$fixture_repo" init -q -b main
git -C "$fixture_repo" config user.email "contrat@example.invalid"
git -C "$fixture_repo" config user.name "contrat PLT-837"
cat >"$fixture_repo/$manifest_rel" <<YAML
apiVersion: apps/v1
kind: StatefulSet
metadata:
  name: fleet-mysql-fast
spec:
  template:
    spec:
      containers:
        - name: mysql
          image: mysql:8.4.13@sha256:1111111111111111111111111111111111111111111111111111111111111111
YAML
git -C "$fixture_repo" add -A
GIT_AUTHOR_DATE="2026-12-11T19:45:00Z" GIT_COMMITTER_DATE="2026-12-11T19:45:00Z" \
  git -C "$fixture_repo" commit -qm "base"
git -C "$fixture_repo" switch -q -c renovate/mysql-8.4.13
sed -i "s/sha256:1111111111111111111111111111111111111111111111111111111111111111/sha256:${digest_hex}/" \
  "$fixture_repo/$manifest_rel"
GIT_AUTHOR_DATE="2026-12-17T07:41:14Z" GIT_COMMITTER_DATE="2026-12-17T07:41:14Z" \
  git -C "$fixture_repo" commit -qam "chore(deps): update mysql:8.4.13 docker digest to 32e5836 (#${pr_number})"
branch_head="$(git -C "$fixture_repo" rev-parse HEAD)"
sed "s#^- \`tete_qualifiee\` : \`[^\`]*\`#- \`tete_qualifiee\` : \`${branch_head}\`#" \
  "$record" >"$tmp/branch-head.md"
if check_history "$fixture_repo" "$tmp/branch-head.md" "$manifest_rel" >"$tmp/branch-head.out" 2>&1; then
  fail "le contrat accepte un commit de branche comme tete qualifiee"
fi
grep -q 'absente de la branche de base' "$tmp/branch-head.out" ||
  fail "le commit de branche n est pas signale : $(tr '\n' ' ' <"$tmp/branch-head.out")"

# Un check requis sans resultat PASS : refuse.
sed "s%| \`factory-review\` | \`kube-ops#${pr_number}\` | PASS |%| \`factory-review\` | \`kube-ops#${pr_number}\` | pending |%" \
  "$record" >"$tmp/pending-check.md"
if cmp -s "$record" "$tmp/pending-check.md"; then
  fail "la fixture du check pending n a pas modifie la fiche"
fi
if check_record "$tmp/pending-check.md" "$manifest" >"$tmp/pending-check.out" 2>&1; then
  fail "le contrat accepte un check requis sans resultat PASS"
fi
grep -q 'sans resultat PASS' "$tmp/pending-check.out" ||
  fail "l absence de resultat n est pas signalee : $(tr '\n' ' ' <"$tmp/pending-check.out")"

# Un statut qui ne cite pas la tete qualifiee : refuse (le resultat de CI
# annonce ne serait rattache a aucun commit).
awk '/^Statut[ ]*:/{print "Statut : **digest qualifie sur main** ; runtime non exerce (2026-12-17)."; next} {print}' \
  "$record" >"$tmp/no-head-status.md"
if cmp -s "$record" "$tmp/no-head-status.md"; then
  fail "la fixture du statut sans tete n a pas modifie la fiche"
fi
if check_record "$tmp/no-head-status.md" "$manifest" >"$tmp/no-head-status.out" 2>&1; then
  fail "le contrat accepte un statut qui ne cite pas la tete qualifiee"
fi
grep -q 'ne cite pas la tete qualifiee' "$tmp/no-head-status.out" ||
  fail "le statut sans tete n est pas signale : $(tr '\n' ' ' <"$tmp/no-head-status.out")"

echo "FLEET_MYSQL_DIGEST_QUALIFICATION=PASS digest=${digest_hex} tete=${head_sha:0:8} pr=${pr_number}"
