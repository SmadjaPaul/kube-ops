#!/usr/bin/env bash
# PLT-837 : contrat de qualification du digest MySQL 8.4.13 de Fleet.
#
# La fiche docs/operations/plt-837-mysql-8-4-13-digest-qualification-2026-12-17.md
# qualifie le digest `mysql:8.4.13@sha256:32e5836...` du StatefulSet
# `fleet-mysql-fast` (k8s/optional/fleet/mysql.yaml), change par la PR Renovate
# kube-ops#2145.
#
# Le contrat relie la fiche au desired state, a l historique Git et aux preuves
# CI citees :
#   - le digest qualifie de la fiche est celui du desired state, et lui seul ;
#   - la phase de la qualification est deduite de l historique, pas declaree ;
#   - la tete qualifiee existe, porte le digest (et lui seul dans le manifeste :
#     une ligne ajoutee, une retiree ; elle peut porter la fiche de qualification
#     avec lui, aucun autre fichier) et, selon la phase, est soit le commit de
#     la branche de base qui a introduit le digest, soit la tete de la PR
#     qualifiee encore absente de la base ;
#   - le message du commit qualifie est relie a la PR qualifiee : en phase
#     sur-main il cite (#<PR>), comme le squash cree par GitHub a la fusion ;
#     en phase avant-merge il ne cite aucune autre PR, un commit de branche
#     Renovate ne portant pas de numero de PR ;
#   - la fusion a eu lieu hors de la fenetre protegee 01:00-06:00 UTC ;
#   - chaque check requis a une preuve CI machine lisible (SHA exacte,
#     conclusion, horodatage, URL de run) recoupee avec l historique.
#
# Deux phases, parce que la qualification precede le merge :
#   - avant-merge : le digest n est pas encore sur la branche de base, la tete
#     qualifiee est la tete de la PR qualifiee. Un digest Renovate nouveau se
#     qualifie donc avant son merge, et la fiche passe en sur-main apres.
#   - sur-main : le digest est sur la branche de base, la tete qualifiee est le
#     commit de la base qui l a introduit. C est une valeur durable, controlee
#     par git : la branche de la PR peut disparaitre, la preuve reste.
#
# Un commit de branche ne peut donc pas se faire passer pour une fusion : la
# phase est deduite de la presence du digest sur la branche de base, et la tete
# qualifiee doit etre le commit que cette deduplication designe.
#
# Les preuves CI sont un bloc JSON : le contrat ne se contente pas d une mention
# "PASS" en prose, il recoupe la cible, la conclusion et l horodatage avec git.
# Le contrat est statique et hors ligne : il ne peut pas authentifier un
# check-run distant. Il verifie la structure des citations (cible, conclusion,
# horodatage, URL de run du depot, un run par check) et leur chronologie avec
# git. L authenticite d un check-run est un fait de niveau CI (le check-run
# publie par la CI sur la commit) et de revue (recoupement avec les check-runs
# reels) : le contrat ne pretend pas etre cette preuve.
#
# Statique : aucun cluster, aucun secret, aucun reseau, aucune ecriture dans le
# depot (mktemp seulement).
set -euo pipefail

command -v yq >/dev/null 2>&1 || { echo "ERROR: yq required" >&2; exit 2; }
command -v git >/dev/null 2>&1 || { echo "ERROR: git required" >&2; exit 2; }
command -v jq >/dev/null 2>&1 || { echo "ERROR: jq required" >&2; exit 2; }

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
record_rel="docs/operations/plt-837-mysql-8-4-13-digest-qualification-2026-12-17.md"
manifest_rel="k8s/optional/fleet/mysql.yaml"
record="$repo_root/$record_rel"
manifest="$repo_root/$manifest_rel"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/fleet-mysql-digest.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

fail() { echo "FLEET_MYSQL_DIGEST_QUALIFICATION=FAIL $*" >&2; exit 1; }

# Checks exiges par la porte de merge (sur la tete de la PR qualifiee) et par la
# porte du depot (sur la tete qualifiee).
pr_gate_checks=(docs-required pr-scope-check workflow-integrity factory-review)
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

# manifest_image <manifeste> : l image du conteneur `mysql` du StatefulSet Fleet.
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

# ci_evidence <fiche> : le bloc JSON de la section "Preuves CI".
ci_evidence() {
  awk '
    /^##[[:space:]]+Preuves CI/ { section = 1; next }
    section && /^##[[:space:]]/ { exit }
    section && /^```json[[:space:]]*$/ { block = 1; next }
    block && /^```/ { exit }
    block { print }
  ' "$1"
}

# evidence_entry <json> <check> <sha> : l entree du check sur cette tete, si
# elle est unique.
evidence_entry() {
  jq -c --arg c "$2" --arg s "$3" \
    '[.[] | select(.check == $c and .head_sha == $s)] | if length == 1 then .[0] else empty end' <<<"$1"
}

# is_required_check <nom> : le nom est un check exige par le contrat.
is_required_check() {
  local candidate="$1" required
  for required in "${pr_gate_checks[@]}" "${head_gate_checks[@]}"; do
    if [[ "$candidate" == "$required" ]]; then
      return 0
    fi
  done
  return 1
}

# status_paragraph <fiche> : le paragraphe "Statut : ..." de la fiche.
status_paragraph() {
  awk '/^Statut[ ]*:/{flag=1} flag && /^$/{exit} flag{print}' "$1"
}

# static_level <fiche> : la ligne "- **STATIC** : ..." des niveaux de preuve.
static_level() {
  awk '/^-[[:space:]]*\*\*STATIC\*\*/{print; exit}' "$1"
}

# check_evidence <entree json> <sha attendue> <libelle> : 0 = conforme.
# Une preuve CI est une entree structurée : la SHA sur laquelle le check a
# tourne, sa conclusion, son horodatage et son URL de run.
check_evidence() {
  local entry="$1" expected="$2" label="$3" rc=0
  local head_sha conclusion completed_at run_url
  head_sha="$(jq -r '.head_sha // ""' <<<"$entry")"
  conclusion="$(jq -r '.conclusion // ""' <<<"$entry")"
  completed_at="$(jq -r '.completed_at // ""' <<<"$entry")"
  run_url="$(jq -r '.run_url // ""' <<<"$entry")"
  if [[ "$head_sha" != "$expected" ]]; then
    echo "preuve CI ciblee sur une autre tete : $head_sha (attendu $expected, $label)"
    rc=1
  fi
  if [[ "$conclusion" != "success" ]]; then
    echo "preuve CI sans reussite : conclusion=$conclusion"
    rc=1
  fi
  if [[ ! "$completed_at" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]; then
    echo "preuve CI sans horodatage exploitable : completed_at=$completed_at"
    rc=1
  fi
  if [[ ! "$run_url" =~ ^https://github\.com/SmadjaPaul/kube-ops/(actions/)?runs/[0-9]+(/job/[0-9]+)?$ ]]; then
    echo "preuve CI sans URL de run du depot : run_url=$run_url"
    rc=1
  fi
  return "$rc"
}

# --- 1. la fiche et le desired state -------------------------------------------

# check_record <fiche> <manifeste> : 0 = conforme, 1 = ecart (raisons sur stdout).
check_record() {
  local record_file="$1" manifest_file="$2" rc=0
  local declared image pr head pr_head phase status evidence entry check_name target conclusion run_url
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
  pr_head="$(record_value tete_pr "$record_file")"
  if [[ ! "$pr_head" =~ ^[0-9a-f]{40}$ ]]; then
    echo "tete de PR illisible dans la fiche : '$pr_head'"
    rc=1
  fi
  phase="$(record_value phase "$record_file")"
  case "$phase" in
    sur-main|avant-merge) ;;
    *)
      echo "phase illisible dans la fiche : '$phase' (sur-main ou avant-merge)"
      rc=1
      ;;
  esac

  # Les preuves CI : un bloc JSON, une entree par check et par tete.
  evidence="$(ci_evidence "$record_file")"
  if [[ -z "$evidence" ]]; then
    echo "bloc de preuves CI absent de la fiche"
    rc=1
    evidence=""
  elif ! jq -e 'type == "array" and length > 0' >/dev/null 2>&1 <<<"$evidence"; then
    echo "le bloc de preuves CI n est pas un tableau JSON d entrees"
    rc=1
    evidence=""
  fi

  if [[ -n "$evidence" ]]; then
    # Chaque check requis a une preuve sur la tete attendue, reussie.
    for required_check in "${pr_gate_checks[@]}"; do
      entry="$(evidence_entry "$evidence" "$required_check" "$pr_head")"
      if [[ -z "$entry" ]]; then
        echo "check requis sans preuve CI sur la tete de la PR qualifiee : $required_check"
        rc=1
        continue
      fi
      check_evidence "$entry" "$pr_head" "la tete de la PR qualifiee" || rc=1
    done
    for required_check in "${head_gate_checks[@]}"; do
      entry="$(evidence_entry "$evidence" "$required_check" "$head")"
      if [[ -z "$entry" ]]; then
        echo "check requis sans preuve CI sur la tete qualifiee : $required_check"
        rc=1
        continue
      fi
      check_evidence "$entry" "$head" "la tete qualifiee" || rc=1
    done
    # Aucun check requis ne porte une autre conclusion, ni une cible inconnue.
    while IFS= read -r entry; do
      check_name="$(jq -r '.check // ""' <<<"$entry")"
      conclusion="$(jq -r '.conclusion // ""' <<<"$entry")"
      target="$(jq -r '.head_sha // ""' <<<"$entry")"
      if is_required_check "$check_name"; then
        if [[ "$conclusion" != "success" ]]; then
          echo "preuve CI sans reussite : $check_name ($conclusion)"
          rc=1
        fi
        if [[ "$target" != "$pr_head" && "$target" != "$head" ]]; then
          echo "preuve CI ciblee sur une tete inconnue : $check_name ($target)"
          rc=1
        fi
      fi
    done < <(jq -c '.[]' <<<"$evidence")

    # Un run unique ne prouve pas deux controles distincts : chaque check
    # requis cite son propre run.
    local -A seen_runs=()
    while IFS= read -r entry; do
      check_name="$(jq -r '.check // ""' <<<"$entry")"
      is_required_check "$check_name" || continue
      target="$(jq -r '.head_sha // ""' <<<"$entry")"
      [[ "$target" == "$pr_head" || "$target" == "$head" ]] || continue
      run_url="$(jq -r '.run_url // ""' <<<"$entry")"
      [[ -n "$run_url" ]] || continue
      if [[ -n "${seen_runs["$run_url"]:-}" ]]; then
        echo "deux checks requis citent le meme run CI : $check_name et ${seen_runs["$run_url"]} ($run_url)"
        rc=1
      fi
      seen_runs["$run_url"]="$check_name"
    done < <(jq -c '.[]' <<<"$evidence")
  fi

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

  # Le niveau STATIC n annonce que ce que le contrat verifie : l age du digest
  # vient du registre, le contrat ne le verifie pas.
  local static_line folded
  static_line="$(static_level "$record_file")"
  if [[ -z "$static_line" ]]; then
    echo "niveau STATIC absent des niveaux de preuve"
    rc=1
  else
    # Pliage des accents : le "a" accentue (deux octets UTF-8) doit devenir un
    # seul "a". `tr` joue octet par octet : il ne sait pas replier une
    # sequence de deux octets en un caractere, il en fait deux (le mot accentue
    # passe alors entre les mailles de la detection). La substitution de bash
    # replie la sequence entiere.
    folded="${static_line//$'\303\242'/a}"
    folded="${folded//$'\303\202'/A}"
    if grep -qiE '(^|[^a-zA-Z])age([^a-zA-Z]|$)' <<<"$folded"; then
      echo "le niveau STATIC annonce l age du digest : le contrat ne verifie pas la publication de l image, c est un constat hors contrat"
      rc=1
    fi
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

# --- 2. la fiche et l historique Git -------------------------------------------

# check_history <racine git> <fiche> <chemin du manifeste> : 0 = conforme, 1 = ecart.
check_history() {
  local repo="$1" record_file="$2" manifest_path="$3" rc=0
  local head head_full pr pr_head digest digest_hex base phase derived merge_commit
  local added removed removed_lines added_lines epoch minutes message
  local numstat manifest_numstat
  local evidence entry required_check completed ts head_epoch pr_epoch

  head="$(record_value tete_qualifiee "$record_file")"
  pr_head="$(record_value tete_pr "$record_file")"
  digest="$(record_value digest_qualifie "$record_file")"
  pr="$(record_value pr_qualifiee "$record_file")"
  phase="$(record_value phase "$record_file")"
  digest_hex="${digest##*sha256:}"

  if [[ ! "$head" =~ ^[0-9a-f]{40}$ ]]; then
    echo "tete qualifiee illisible dans la fiche : '$head'"
    return 1
  fi
  if [[ ! "$pr_head" =~ ^[0-9a-f]{40}$ ]]; then
    echo "tete de PR illisible dans la fiche : '$pr_head'"
    return 1
  fi
  if [[ ! "$pr" =~ ^[0-9]+$ ]]; then
    echo "PR qualifiee illisible dans la fiche : '$pr'"
    return 1
  fi
  if ! base="$(base_ref "$repo")"; then
    echo "branche de base introuvable dans le depot"
    return 1
  fi

  # La phase est deduite de l historique : le digest est-il sur la branche de
  # base, et quel commit l y a introduit ?
  merge_commit="$(git -C "$repo" log --format=%H --max-count=1 -S"$digest_hex" "$base" -- "$manifest_path")"
  if [[ -n "$merge_commit" ]]; then
    derived="sur-main"
  else
    derived="avant-merge"
  fi
  if [[ "$phase" != "$derived" ]]; then
    echo "phase declaree dans la fiche ($phase) et phase deduite de l historique ($derived)"
    rc=1
  fi

  if ! git -C "$repo" cat-file -e "${head}^{commit}" 2>/dev/null; then
    if [[ "$derived" == "avant-merge" ]]; then
      echo "la tete de la PR qualifiee est absente du clone : $head (branche supprimee ? la qualification doit passer en phase sur-main)"
    else
      echo "tete qualifiee absente de l historique : $head"
    fi
    return 1
  fi
  head_full="$(git -C "$repo" rev-parse "${head}^{commit}")"

  if [[ "$derived" == "sur-main" ]]; then
    # La tete qualifiee est le commit de la branche de base qui porte le digest.
    if [[ "$head_full" != "$merge_commit" ]]; then
      echo "la tete qualifiee n est pas le commit de la branche de base qui porte le digest : $head (attendu $merge_commit)"
      rc=1
    fi
    if ! git -C "$repo" merge-base --is-ancestor "$head_full" "$base"; then
      echo "tete qualifiee absente de la branche de base $base : $head"
      rc=1
    fi
  else
    # Avant merge : la tete qualifiee est la tete de la PR qualifiee, encore
    # absente de la branche de base.
    if [[ "$head" != "$pr_head" ]]; then
      echo "en phase avant-merge, la tete qualifiee doit etre la tete de la PR qualifiee : $head (PR : $pr_head)"
      rc=1
    fi
    if git -C "$repo" merge-base --is-ancestor "$head_full" "$base"; then
      echo "la tete qualifiee est deja sur la branche de base : la phase doit etre sur-main"
      rc=1
    fi
  fi

  # Le commit qualifie porte le digest, et lui seul dans le manifeste : une
  # ligne ajoutee, une retiree. Il peut aussi porter la fiche de qualification
  # elle-meme : une PR qui met a jour la fiche et le digest produit un commit a
  # deux fichiers, et la fusion squash de GitHub conserve les deux. Aucun autre
  # fichier n est tolere.
  numstat="$(git -C "$repo" show --numstat --format='' "$head_full" | sed '/^$/d')"
  while IFS=$'\t' read -r _ _ file_path; do
    [[ -n "$file_path" ]] || continue
    if [[ "$file_path" != "$manifest_path" && "$file_path" != "$record_rel" ]]; then
      echo "le commit qualifie touche un fichier hors du digest et de la fiche : $file_path"
      rc=1
    fi
  done <<<"$numstat"
  manifest_numstat="$(awk -F'\t' -v p="$manifest_path" '$3 == p { print $1 " " $2; exit }' <<<"$numstat")"
  if [[ -z "$manifest_numstat" ]]; then
    echo "le commit qualifie ne touche pas le manifeste : $manifest_path"
    rc=1
  else
    read -r added removed <<<"$manifest_numstat"
    if [[ "$added" != "1" || "$removed" != "1" ]]; then
      echo "le commit qualifie ne porte pas le digest seul dans le manifeste : $added ajout(s), $removed retrait(s)"
      rc=1
    fi
  fi
  removed_lines="$(git -C "$repo" show --format='' --unified=0 "$head_full" -- "$manifest_path" | grep -c '^-[^-]' || true)"
  added_lines="$(git -C "$repo" show --format='' --unified=0 "$head_full" -- "$manifest_path" | grep -c '^+[^+]' || true)"
  if [[ "$removed_lines" != "1" || "$added_lines" != "1" ]]; then
    echo "le commit qualifie change autre chose que la ligne de l image : $removed_lines retrait(s), $added_lines ajout(s)"
    rc=1
  fi
  diff_lines="$(git -C "$repo" show --format='' --unified=0 "$head_full" -- "$manifest_path")"
  if ! grep -q "^+.*image: mysql:8\.4\.13@sha256:${digest_hex}$" <<<"$diff_lines"; then
    echo "la ligne ajoutee ne porte pas le digest qualifie : $digest"
    rc=1
  fi
  head_content="$(git -C "$repo" show "${head_full}:${manifest_path}")"
  if ! grep -qF "sha256:${digest_hex}" <<<"$head_content"; then
    echo "le commit qualifie ne porte pas le digest qualifie : $digest"
    rc=1
  fi
  parent_content="$(git -C "$repo" show "${head_full}^:${manifest_path}")"
  if grep -qF "sha256:${digest_hex}" <<<"$parent_content"; then
    echo "le parent du commit qualifie porte deja le digest qualifie"
    rc=1
  fi

  # Le message du commit qualifie est relie a la PR qualifiee, selon la phase.
  #
  # En phase sur-main, la tete qualifiee est le commit de squash que GitHub
  # cree a la fusion : son message porte le numero de PR (#<PR>), c est le lien
  # direct entre la fiche et la PR.
  #
  # En phase avant-merge, la tete qualifiee est la tete de la PR qualifiee : un
  # commit de branche Renovate ne porte pas de numero de PR, car ce numero
  # n existe pas au moment du commit de branche (seul le squash de GitHub
  # l ajoute). Le lien est alors l identite de la tete (tete_qualifiee =
  # tete_pr) et la cible des preuves CI ; le message ne doit alors pas citer
  # une autre PR.
  message="$(git -C "$repo" show -s --format=%B "$head_full")"
  if [[ "$derived" == "sur-main" ]]; then
    if ! grep -q "(#$pr)" <<<"$message"; then
      echo "le message de la tete qualifiee ne cite pas la PR qualifiee (#$pr)"
      rc=1
    fi
  else
    while IFS= read -r cited_pr; do
      [[ -n "$cited_pr" ]] || continue
      if [[ "$cited_pr" != "(#$pr)" ]]; then
        echo "le message de la tete qualifiee cite une autre PR que la PR qualifiee (#$pr) : $cited_pr"
        rc=1
      fi
    done < <(grep -oE '\(#[0-9]+\)' <<<"$message" || true)
  fi

  # Fenetre protegee : pas de fusion d un digest entre 01:00 et 06:00 UTC. Elle
  # ne concerne que la fusion, pas le commit d une PR encore ouverte.
  if [[ "$derived" == "sur-main" ]]; then
    epoch="$(git -C "$repo" show -s --format=%ct "$head_full")"
    minutes=$(((epoch % 86400) / 60))
    if ((minutes >= 60 && minutes < 360)); then
      echo "fusion dans la fenetre protegee 01:00-06:00 UTC : ${minutes} minutes"
      rc=1
    fi
  fi

  # Chronologie des preuves CI : les checks de la tete qualifiee sont posterieurs
  # a son commit ; ceux de la PR qualifiee lui sont anterieurs (la revue precede
  # la fusion), ou posterieurs a son commit quand la tete de PR est encore dans
  # le clone.
  evidence="$(ci_evidence "$record_file")"
  if [[ -n "$evidence" ]]; then
    head_epoch="$(git -C "$repo" show -s --format=%ct "$head_full")"
    pr_epoch=""
    if git -C "$repo" cat-file -e "${pr_head}^{commit}" 2>/dev/null; then
      pr_epoch="$(git -C "$repo" show -s --format=%ct "${pr_head}^{commit}")"
    fi
    for required_check in "${head_gate_checks[@]}"; do
      entry="$(evidence_entry "$evidence" "$required_check" "$head")"
      [[ -n "$entry" ]] || continue
      completed="$(jq -r '.completed_at // ""' <<<"$entry")"
      ts="$(date -u -d "$completed" +%s 2>/dev/null || echo "")"
      [[ -n "$ts" ]] || continue
      if ((ts < head_epoch)); then
        echo "preuve CI anterieure au commit qualifie : $required_check ($completed)"
        rc=1
      fi
    done
    for required_check in "${pr_gate_checks[@]}"; do
      entry="$(evidence_entry "$evidence" "$required_check" "$pr_head")"
      [[ -n "$entry" ]] || continue
      completed="$(jq -r '.completed_at // ""' <<<"$entry")"
      ts="$(date -u -d "$completed" +%s 2>/dev/null || echo "")"
      [[ -n "$ts" ]] || continue
      if [[ -n "$pr_epoch" ]]; then
        if ((ts < pr_epoch)); then
          echo "preuve CI anterieure au commit de la PR qualifiee : $required_check ($completed)"
          rc=1
        fi
      elif ((ts > head_epoch)); then
        echo "preuve CI posterieure a la fusion : $required_check ($completed)"
        rc=1
      fi
    done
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
phase="$(record_value phase "$record")"

# --- 4. fixtures ----------------------------------------------------------------

# expect_refusal <nom> <commande...> : le contrat doit refuser ce cas.
expect_refusal() {
  local label="$1"
  shift
  if "$@" >"$tmp/$label.out" 2>&1; then
    fail "le contrat accepte un cas invalide : $label"
  fi
}

# set_ref <fichier> <cle> <valeur> : remplace une valeur de reference de la
# fiche, sur place.
set_ref() {
  local file="$1" key="$2" value="$3"
  sed -i "s#^- \`$key\` : \`[^\`]*\`#- \`$key\` : \`$value\`#" "$file"
}

# record_with_evidence <sortie> <fichier json> : copie de la fiche dont le
# bloc de preuves CI est remplace.
record_with_evidence() {
  local out="$1"
  awk -v blockfile="$2" '
    /^```json[[:space:]]*$/ && !seen { print; while ((getline line < blockfile) > 0) print line; seen = 1; inblock = 1; next }
    inblock && /^```/ { inblock = 0; print; next }
    inblock { next }
    { print }
  ' "$record" >"$out"
}

# Un desired state dont le digest n est pas qualifie : refuse.
cp "$manifest" "$tmp/manifest.yaml"
sed -i "s/sha256:${digest_hex}/sha256:1111111111111111111111111111111111111111111111111111111111111111/" "$tmp/manifest.yaml"
expect_refusal unqualified check_record "$record" "$tmp/manifest.yaml"
grep -q 'ecart de digest' "$tmp/unqualified.out" ||
  fail "l ecart de digest n est pas signale : $(tr '\n' ' ' <"$tmp/unqualified.out")"

# Une fiche qui decrit un autre digest : refuse.
sed "s#^- \`digest_qualifie\` : \`[^\`]*\`#- \`digest_qualifie\` : \`mysql:8.4.13@sha256:2222222222222222222222222222222222222222222222222222222222222222\`#" \
  "$record" >"$tmp/other-digest.md"
expect_refusal other-digest check_record "$tmp/other-digest.md" "$manifest"
grep -q 'ecart de digest' "$tmp/other-digest.out" ||
  fail "l ecart de digest n est pas signale : $(tr '\n' ' ' <"$tmp/other-digest.out")"

# Une fiche absente : refuse.
expect_refusal absent check_record "$tmp/absent.md" "$manifest"

# Une tete qualifiee inconnue : l historique ne peut pas etre relie.
cp "$record" "$tmp/unknown-head.md"
set_ref "$tmp/unknown-head.md" tete_qualifiee "0000000000000000000000000000000000000000"
expect_refusal unknown-head check_history "$repo_root" "$tmp/unknown-head.md" "$manifest_rel"
grep -qE 'commit de la branche de base|absente de l historique' "$tmp/unknown-head.out" ||
  fail "la tete qualifiee inconnue n est pas signalee : $(tr '\n' ' ' <"$tmp/unknown-head.out")"

# Un check requis sans reussite : refuse.
jq 'map(if .check == "factory-review" then .conclusion = "pending" else . end)' \
  <<<"$(ci_evidence "$record")" >"$tmp/pending-evidence.json"
record_with_evidence "$tmp/pending-check.md" "$tmp/pending-evidence.json"
if cmp -s "$record" "$tmp/pending-check.md"; then
  fail "la fixture du check pending n a pas modifie la fiche"
fi
expect_refusal pending-check check_record "$tmp/pending-check.md" "$manifest"
grep -qE 'sans reussite' "$tmp/pending-check.out" ||
  fail "l absence de reussite n est pas signalee : $(tr '\n' ' ' <"$tmp/pending-check.out")"

# Une preuve CI ciblee sur une autre tete que celle annoncee : refuse.
jq 'map(if .check == "factory-review" then .head_sha = "1111111111111111111111111111111111111111" else . end)' \
  <<<"$(ci_evidence "$record")" >"$tmp/retargeted-evidence.json"
record_with_evidence "$tmp/retargeted.md" "$tmp/retargeted-evidence.json"
if cmp -s "$record" "$tmp/retargeted.md"; then
  fail "la fixture du check retargete n a pas modifie la fiche"
fi
expect_refusal retargeted check_record "$tmp/retargeted.md" "$manifest"
grep -qE 'ciblee sur une autre tete|ciblee sur une tete inconnue' "$tmp/retargeted.out" ||
  fail "la preuve retargetee n est pas signalee : $(tr '\n' ' ' <"$tmp/retargeted.out")"

# Deux checks requis qui citent le meme run : refuse (un run unique ne prouve
# pas deux controles distincts).
jq --arg head "$head_sha" \
  'map(if .check == "v1-contract" and .head_sha == $head
        then .run_url = "https://github.com/SmadjaPaul/kube-ops/actions/runs/48861514121/job/150253387341"
        else . end)' \
  <<<"$(ci_evidence "$record")" >"$tmp/same-run-evidence.json"
record_with_evidence "$tmp/same-run.md" "$tmp/same-run-evidence.json"
if cmp -s "$record" "$tmp/same-run.md"; then
  fail "la fixture du run partage n a pas modifie la fiche"
fi
expect_refusal same-run check_record "$tmp/same-run.md" "$manifest"
grep -q 'meme run CI' "$tmp/same-run.out" ||
  fail "la reutilisation d un run CI n est pas signalee : $(tr '\n' ' ' <"$tmp/same-run.out")"

# Un statut qui ne cite pas la tete qualifiee : refuse (le resultat de CI
# annonce ne serait rattache a aucun commit).
awk '/^Statut[ ]*:/{print "Statut : **digest qualifie sur main** ; runtime non exerce (2026-12-17)."; next} {print}' \
  "$record" >"$tmp/no-head-status.md"
if cmp -s "$record" "$tmp/no-head-status.md"; then
  fail "la fixture du statut sans tete n a pas modifie la fiche"
fi
expect_refusal no-head-status check_record "$tmp/no-head-status.md" "$manifest"
grep -q 'ne cite pas la tete qualifiee' "$tmp/no-head-status.out" ||
  fail "le statut sans tete n est pas signale : $(tr '\n' ' ' <"$tmp/no-head-status.out")"

# Un niveau STATIC qui annonce l age du digest : refuse (le contrat ne
# verifie pas la publication de l image).
awk '{ if ($0 ~ /^-[[:space:]]*\*\*STATIC\*\*/) print "- **STATIC** : digest, age du digest, tete qualifiee ; runtime non exerce."; else print }' \
  "$record" >"$tmp/static-age.md"
if cmp -s "$record" "$tmp/static-age.md"; then
  fail "la fixture du niveau STATIC n a pas modifie la fiche"
fi
expect_refusal static-age check_record "$tmp/static-age.md" "$manifest"
grep -q 'age du digest' "$tmp/static-age.out" ||
  fail "l age annonce en STATIC n est pas signale : $(tr '\n' ' ' <"$tmp/static-age.out")"

# Le meme constat accentue ("l age du digest", avec la cedille du a accentue) :
# refuse aussi. Le pliage des accents doit replier les deux octets de "a
# accentue" en un seul "a", sinon le mot accentue passe entre les mailles de la
# detection.
static_age_line="$(printf -- "- **STATIC** : digest, l'\303\242ge du digest, tete qualifiee ; runtime non exerce.")"
awk -v line="$static_age_line" \
  '{ if ($0 ~ /^-[[:space:]]*\*\*STATIC\*\*/) print line; else print }' \
  "$record" >"$tmp/static-age-accent.md"
if cmp -s "$record" "$tmp/static-age-accent.md"; then
  fail "la fixture du niveau STATIC accentue n a pas modifie la fiche"
fi
expect_refusal static-age-accent check_record "$tmp/static-age-accent.md" "$manifest"
grep -q 'age du digest' "$tmp/static-age-accent.out" ||
  fail "l age accentue annonce en STATIC n est pas signale : $(tr '\n' ' ' <"$tmp/static-age-accent.out")"

# --- 5. un digest qualifie avant son merge --------------------------------------

# Depot de reference : `main` sans le digest, des branches de PR qui le portent.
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

# pr_branch <nom> <message> : une branche de PR qui porte le digest seul, avec
# le message demande. Le message d une branche Renovate ne porte pas de numero
# de PR : ce numero n existe pas au moment du commit de branche, seul le squash
# de GitHub a la fusion l ajoute.
pr_branch() {
  local name="$1" message="$2"
  git -C "$fixture_repo" switch -q -c "$name" main
  sed -i "s/sha256:1111111111111111111111111111111111111111111111111111111111111111/sha256:${digest_hex}/" \
    "$fixture_repo/$manifest_rel"
  GIT_AUTHOR_DATE="2026-12-17T07:41:14Z" GIT_COMMITTER_DATE="2026-12-17T07:41:14Z" \
    git -C "$fixture_repo" commit -qam "$message"
  git -C "$fixture_repo" rev-parse HEAD
}

# pre_merge_record <sortie> <tete de PR> : la fiche de qualification en phase
# avant-merge, tete qualifiee = tete de la PR, preuves CI sur cette tete.
pre_merge_record() {
  local out="$1" pr_head_sha="$2"
  jq --arg sha "$pr_head_sha" --arg ts "2026-12-17T08:00:00Z" \
    'map(.head_sha = $sha | .completed_at = $ts) | unique_by(.check)' \
    <<<"$(ci_evidence "$record")" >"$tmp/pre-merge-evidence.json"
  record_with_evidence "$out" "$tmp/pre-merge-evidence.json"
  set_ref "$out" tete_qualifiee "$pr_head_sha"
  set_ref "$out" tete_pr "$pr_head_sha"
  set_ref "$out" phase "avant-merge"
  sed -i "s/$head_sha/$pr_head_sha/g" "$out"
}

# La forme reelle d une branche Renovate : le message ne porte pas de numero de
# PR. C est la forme que le contrat doit accepter en phase avant-merge.
branch_head="$(pr_branch "renovate/mysql-8.4.13" \
  "chore(deps): update mysql:8.4.13 docker digest to 32e5836")"

# La fiche de qualification avant merge : phase avant-merge, tete qualifiee =
# tete de la PR, preuves CI sur cette tete.
pre_merge_record "$tmp/pre-merge.md" "$branch_head"
if ! check_record "$tmp/pre-merge.md" "$fixture_repo/$manifest_rel" >"$tmp/pre-merge-record.out" 2>&1; then
  cat "$tmp/pre-merge-record.out" >&2
  fail "le contrat refuse une qualification avant merge"
fi
if ! check_history "$fixture_repo" "$tmp/pre-merge.md" "$manifest_rel" >"$tmp/pre-merge-history.out" 2>&1; then
  cat "$tmp/pre-merge-history.out" >&2
  fail "le contrat refuse l historique d une qualification avant merge"
fi

# Un message de branche qui cite la PR qualifiee est accepte aussi : en phase
# avant-merge, les deux formes sont valides.
cited_head="$(pr_branch "renovate/mysql-8.4.13-citee" \
  "chore(deps): update mysql:8.4.13 docker digest to 32e5836 (#${pr_number})")"
pre_merge_record "$tmp/cited-pr.md" "$cited_head"
if ! check_history "$fixture_repo" "$tmp/cited-pr.md" "$manifest_rel" >"$tmp/cited-pr.out" 2>&1; then
  cat "$tmp/cited-pr.out" >&2
  fail "le contrat refuse un message de branche qui cite la PR qualifiee"
fi

# Un message qui cite une autre PR que la PR qualifiee : refuse (le lien
# entre la fiche et la PR ne doit pas pointer ailleurs).
other_pr_head="$(pr_branch "renovate/mysql-8.4.13-autre-pr" \
  "chore(deps): update mysql:8.4.13 docker digest to 32e5836 (#9999)")"
pre_merge_record "$tmp/other-pr.md" "$other_pr_head"
expect_refusal other-pr check_history "$fixture_repo" "$tmp/other-pr.md" "$manifest_rel"
grep -q 'cite une autre PR que la PR qualifiee' "$tmp/other-pr.out" ||
  fail "la citation d une autre PR n est pas signalee : $(tr '\n' ' ' <"$tmp/other-pr.out")"

# La meme fiche en phase sur-main alors que le digest n est pas sur la branche de
# base : refuse (un commit de branche ne se fait pas passer pour une fusion).
cp "$record" "$tmp/branch-as-merge.md"
set_ref "$tmp/branch-as-merge.md" tete_qualifiee "$branch_head"
set_ref "$tmp/branch-as-merge.md" phase "sur-main"
expect_refusal branch-as-merge check_history "$fixture_repo" "$tmp/branch-as-merge.md" "$manifest_rel"
grep -qE 'phase deduite|n est pas le commit de la branche de base' "$tmp/branch-as-merge.out" ||
  fail "le commit de branche presente comme fusion n est pas signale : $(tr '\n' ' ' <"$tmp/branch-as-merge.out")"

# Une fiche en phase avant-merge dont la tete qualifiee n est pas la tete de la
# PR qualifiee : refuse.
cp "$tmp/pre-merge.md" "$tmp/wrong-pre-merge.md"
set_ref "$tmp/wrong-pre-merge.md" tete_pr "$(git -C "$fixture_repo" rev-parse main)"
expect_refusal wrong-pre-merge check_history "$fixture_repo" "$tmp/wrong-pre-merge.md" "$manifest_rel"
grep -q 'doit etre la tete de la PR qualifiee' "$tmp/wrong-pre-merge.out" ||
  fail "la tete de PR incoherente n est pas signalee : $(tr '\n' ' ' <"$tmp/wrong-pre-merge.out")"

# --- 6. un digest fusionne dont le commit de fusion ne cite pas la PR -------------

# En phase sur-main, la tete qualifiee est le commit de squash que GitHub cree
# a la fusion : son message porte le numero de PR, c est le lien entre la fiche
# et la PR. Un commit de fusion qui ne le porte pas : refuse.
merged_repo="$tmp/merged"
cp -R "$fixture_repo" "$merged_repo"
git -C "$merged_repo" switch -q main
sed -i "s/sha256:1111111111111111111111111111111111111111111111111111111111111111/sha256:${digest_hex}/" \
  "$merged_repo/$manifest_rel"
GIT_AUTHOR_DATE="2026-12-17T07:41:14Z" GIT_COMMITTER_DATE="2026-12-17T07:41:14Z" \
  git -C "$merged_repo" commit -qam "chore(deps): update mysql:8.4.13 docker digest to 32e5836"
merged_head="$(git -C "$merged_repo" rev-parse HEAD)"
jq --arg sha "$merged_head" --arg old "$head_sha" \
  'map(if .check == "v1-contract" and .head_sha == $old then .head_sha = $sha else . end)' \
  <<<"$(ci_evidence "$record")" >"$tmp/merged-evidence.json"
record_with_evidence "$tmp/merged.md" "$tmp/merged-evidence.json"
set_ref "$tmp/merged.md" tete_qualifiee "$merged_head"
set_ref "$tmp/merged.md" phase "sur-main"
sed -i "s/$head_sha/$merged_head/g" "$tmp/merged.md"
expect_refusal merged-without-pr check_history "$merged_repo" "$tmp/merged.md" "$manifest_rel"
grep -q 'ne cite pas la PR qualifiee' "$tmp/merged-without-pr.out" ||
  fail "le commit de fusion sans numero de PR n est pas signale : $(tr '\n' ' ' <"$tmp/merged-without-pr.out")"

# --- 7. un commit qualifie qui porte la fiche avec le digest ---------------------

# Une PR qui met a jour la fiche et le digest produit un commit a deux fichiers,
# et la fusion squash de GitHub conserve les deux : le commit qualifie peut
# porter la fiche de qualification avec le digest, pas seulement le digest.
qualified_repo="$tmp/qualified"
cp -R "$fixture_repo" "$qualified_repo"
git -C "$qualified_repo" switch -q main
sed -i "s/sha256:1111111111111111111111111111111111111111111111111111111111111111/sha256:${digest_hex}/" \
  "$qualified_repo/$manifest_rel"
mkdir -p "$qualified_repo/$(dirname "$record_rel")"
cp "$record" "$qualified_repo/$record_rel"
GIT_AUTHOR_DATE="2026-12-17T07:41:14Z" GIT_COMMITTER_DATE="2026-12-17T07:41:14Z" \
  git -C "$qualified_repo" add -A
GIT_AUTHOR_DATE="2026-12-17T07:41:14Z" GIT_COMMITTER_DATE="2026-12-17T07:41:14Z" \
  git -C "$qualified_repo" commit -qm "chore(deps): update mysql:8.4.13 docker digest to 32e5836 (#${pr_number})"
qualified_head="$(git -C "$qualified_repo" rev-parse HEAD)"
jq --arg sha "$qualified_head" --arg old "$head_sha" \
  'map(if .check == "v1-contract" and .head_sha == $old then .head_sha = $sha else . end)' \
  <<<"$(ci_evidence "$record")" >"$tmp/qualified-evidence.json"
record_with_evidence "$tmp/qualified.md" "$tmp/qualified-evidence.json"
set_ref "$tmp/qualified.md" tete_qualifiee "$qualified_head"
set_ref "$tmp/qualified.md" phase "sur-main"
sed -i "s/$head_sha/$qualified_head/g" "$tmp/qualified.md"
if ! check_history "$qualified_repo" "$tmp/qualified.md" "$manifest_rel" >"$tmp/qualified.out" 2>&1; then
  cat "$tmp/qualified.out" >&2
  fail "le contrat refuse un commit qualifie qui porte la fiche avec le digest"
fi

# Un commit qualifie qui touche un troisieme fichier : refuse.
third_repo="$tmp/third"
cp -R "$fixture_repo" "$third_repo"
git -C "$third_repo" switch -q main
sed -i "s/sha256:1111111111111111111111111111111111111111111111111111111111111111/sha256:${digest_hex}/" \
  "$third_repo/$manifest_rel"
mkdir -p "$third_repo/$(dirname "$record_rel")"
cp "$record" "$third_repo/$record_rel"
printf 'constat hors contrat\n' >"$third_repo/docs/operations/autre-constat.md"
GIT_AUTHOR_DATE="2026-12-17T07:41:14Z" GIT_COMMITTER_DATE="2026-12-17T07:41:14Z" \
  git -C "$third_repo" add -A
GIT_AUTHOR_DATE="2026-12-17T07:41:14Z" GIT_COMMITTER_DATE="2026-12-17T07:41:14Z" \
  git -C "$third_repo" commit -qm "chore(deps): update mysql:8.4.13 docker digest to 32e5836 (#${pr_number})"
third_head="$(git -C "$third_repo" rev-parse HEAD)"
jq --arg sha "$third_head" --arg old "$head_sha" \
  'map(if .check == "v1-contract" and .head_sha == $old then .head_sha = $sha else . end)' \
  <<<"$(ci_evidence "$record")" >"$tmp/third-evidence.json"
record_with_evidence "$tmp/third.md" "$tmp/third-evidence.json"
set_ref "$tmp/third.md" tete_qualifiee "$third_head"
set_ref "$tmp/third.md" phase "sur-main"
sed -i "s/$head_sha/$third_head/g" "$tmp/third.md"
expect_refusal third-file check_history "$third_repo" "$tmp/third.md" "$manifest_rel"
grep -q 'hors du digest et de la fiche' "$tmp/third-file.out" ||
  fail "le fichier tiers du commit qualifie n est pas signale : $(tr '\n' ' ' <"$tmp/third-file.out")"

echo "FLEET_MYSQL_DIGEST_QUALIFICATION=PASS digest=${digest_hex} tete=${head_sha:0:8} pr=${pr_number} phase=${phase}"
