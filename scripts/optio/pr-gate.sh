#!/usr/bin/env bash
# PLT-580 : porte de merge d'une PR kube-ops, jouée par le check « pr-scope-check ».
#
# Deux contrôles, sans appel réseau (le workflow fournit les deux fichiers) :
#   1. toute PR : une description « Part of PLT-n » exige une ligne « Reste : … » ;
#   2. périmètre de pr-scope-check.sh (chemins réservés ; taille : seuils 400 lignes / 15 fichiers
#      avec « Taille justifiée : », plafond dur 1500 / 50 ; voir son en-tête), choisi par
#      l'AUTEUR (login GitHub, non choisi par l'auteur), jamais par le nom de branche (PLT-580) :
#      - toute PR dont l'auteur n'est ni SmadjaPaul ni renovate[bot] (factory, autre app,
#        autre compte), et toute branche optio/… : périmètre appliqué. Un chemin réservé est un
#        merge réservé à Paul (D-2026-11-30-05) : refusé tant que la dernière revue de SmadjaPaul
#        n'approuve pas la tête actuelle, PR prête, auto-merge coupé. Cette approbation ne lève
#        ni la ligne « Taille justifiée : », ni le plafond dur. Seule exception au plafond dur : une
#        ligne « Exception plafond : génération|migration|vendoring — <raison> » ; le refus suit alors
#        le même chemin que le chemin réservé (approbation de Paul sur la tête actuelle).
#      - auteur SmadjaPaul (Paul et les agents locaux, même compte) : GitHub interdit à l'auteur
#        d'approuver sa PR, le refus serait sans issue. Le périmètre est jugé et chaque écart
#        sort en avertissement (::warning), sans refus. Fermer ce cas demande une identité
#        distincte pour les agents locaux (choix du propriétaire).
#      - renovate[bot] : contrôle 1 seulement, et seulement si TOUS les commits de la PR sont de
#        renovate[bot] (--commits, API « pulls/N/commits ») ; sinon traité comme une PR factory (PLT-609).
#
# Usage : bash scripts/optio/pr-gate.sh --pull <fichier> --files <fichier> [--reviews <fichier>]
#                                       [--head-sha <sha>] [--strict]
#   --pull     objet de l'API REST « pulls/N » (body, user.login, head.ref, head.sha, draft, auto_merge)
#   --files    tableau de l'API REST « pulls/N/files »
#   --reviews  tableau de l'API REST « pulls/N/reviews » ; absent : aucune approbation
#   --head-sha tête portée par l'événement ; différente de celle lue par l'API : refus
#   --commits  tableau de l'API REST « pulls/N/commits » ; absent ou illisible : aucune exemption Renovate
#   --strict   transmet --strict à pr-scope-check.sh (400 lignes / 15 fichiers, sans exclusion ni justification) ;
#              voie de merge automatique (local-review.mjs)
#   Liste de fichiers incomplète (pull.changed_files différent du nombre lu, limite de l'API) : refus.
#
# Codes de retour : 0 admise, 1 refusée (une ligne « FAIL: … » par raison), 2 usage ou entrée invalide.
set -euo pipefail

readonly FACTORY_BRANCH_PREFIX='optio/'
readonly OWNER_LOGIN='SmadjaPaul'
# Seule app exemptée du périmètre : ses PR ne font que monter des versions.
readonly RENOVATE_AUTHOR='renovate[bot]'
# Les lignes de refus de pr-scope-check.sh qui exigent l'approbation du propriétaire : chemin
# réservé, ou plafond dur dépassé avec une exception déclarée (jamais le plafond sans exception).
readonly RESERVED_LINE='^FAIL: ((chemin|fichier) réservé |plafond dur avec exception réservée |volume exclu au-dessus du plafond avec exception réservée )'

die() {
  echo "optio-pr-gate: $*" >&2
  exit 2
}

pull_file=""
files_file=""
reviews_file=""
commits_file=""
scope_strict=()
event_head=""
check_head=false
while [ "$#" -gt 0 ]; do
  case "$1" in
    --pull) [ "$#" -ge 2 ] || die "--pull needs a file"; pull_file=$2; shift 2 ;;
    --files) [ "$#" -ge 2 ] || die "--files needs a file"; files_file=$2; shift 2 ;;
    --reviews) [ "$#" -ge 2 ] || die "--reviews needs a file"; reviews_file=$2; shift 2 ;;
    --commits) [ "$#" -ge 2 ] || die "--commits needs a file"; commits_file=$2; shift 2 ;;
    --strict) scope_strict=(--strict); shift ;;
    --head-sha) [ "$#" -ge 2 ] || die "--head-sha needs a value"; event_head=$2; check_head=true; shift 2 ;;
    *) die "unknown argument $1" ;;
  esac
done
[ -r "$pull_file" ] && [ -r "$files_file" ] ||
  die "usage: pr-gate.sh --pull FILE --files FILE [--reviews FILE] [--head-sha SHA]"
command -v jq >/dev/null || die "jq is required"

author=$(jq -er '.user.login | strings' "$pull_file") || die "pull: user.login missing"
branch=$(jq -er '.head.ref | strings' "$pull_file") || die "pull: head.ref missing"
body=$(jq -r '.body // ""' "$pull_file") || die "pull: unreadable body"

# 0 si la dernière revue décisive de Paul approuve la tête actuelle. Un commentaire de revue
# ne compte pas ; un nouveau commit, un retrait ou une demande de changement annule l'accord.
owner_approved() {
  [ -n "$reviews_file" ] || return 1
  local head verdict
  head=$(jq -er '.head.sha | strings | select(length > 0)' "$pull_file") || die "pull: head.sha missing"
  verdict=$(jq -r --arg owner "$OWNER_LOGIN" --arg head "$head" '
    if type != "array" then error("reviews: array expected") else
      [ .[] | select(.user.login == $owner
                     and (.state | IN("APPROVED", "CHANGES_REQUESTED", "DISMISSED"))) ]
      | sort_by(.submitted_at) | last
      | .state == "APPROVED" and .commit_id == $head
    end' "$reviews_file") || die "reviews: unreadable list"
  [ "$verdict" = true ]
}

# Le check s'attache à la tête de l'événement : les fichiers et revues lus doivent être les siens.
if [ "$check_head" = true ]; then
  [ -n "$event_head" ] || die "--head-sha is empty"
  api_head=$(jq -er '.head.sha | strings | select(length > 0)' "$pull_file") || die "pull: head.sha missing"
  if [ "$api_head" != "$event_head" ]; then
    echo "FAIL: la tête a changé (événement $event_head, API $api_head) : le check de la nouvelle tête fait foi"
    exit 1
  fi
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
status=0

# Espaces insécables (U+00A0, U+202F) ramenés à l'espace : « Reste : » à la française.
printf '%s\n' "$body" |
  LC_ALL=C sed -e $'s/\xc2\xa0/ /g' -e $'s/\xe2\x80\xaf/ /g' >"$work/body"
if grep -qiE 'part of[[:space:]:*_]+\[?(PLT|PRD)-[0-9]+' "$work/body" &&
  ! grep -qiE '^[[:space:]>*_#-]*reste[[:space:]*_]*:[[:space:]*_]*[^[:space:]*_]' "$work/body"; then
  echo "FAIL: « Part of » sans ligne « Reste : <preuve attendue, niveau, déclencheur> » dans la description (gh pr edit)"
  status=1
fi

# Périmètre de pr-scope-check.sh dans "$work/scope" ; code de retour 0 dans le périmètre, 1 hors.
judge_scope() {
  # Un renommage compte aussi l'ancien chemin : sortir un fichier d'un chemin réservé reste réservé.
  jq -e 'if type == "array" and length > 0 then
      [ .[]
        | {path: .filename, additions, deletions},
          (select(.previous_filename != null) | {path: .previous_filename, additions: 0, deletions: 0}) ]
    else error("files: non-empty array expected") end' "$files_file" >"$work/files.json" ||
    die "files: unreadable list"
  local rc=0
  bash "$(dirname "${BASH_SOURCE[0]}")/pr-scope-check.sh" ${scope_strict[@]+"${scope_strict[@]}"} --files "$work/files.json" --body "$work/body" >"$work/scope" || rc=$?
  case "$rc" in
    0 | 1) ;;
    *) die "pr-scope-check failed (rc=$rc)" ;;
  esac
  # PLT-609 : RBAC par contenu (heuristique). Un manifeste (.yaml, .yml, .json, casse ignorée) dont
  # le patch contient un objet Role, ClusterRole, RoleBinding ou ClusterRoleBinding est réservé,
  # quel que soit son nom ; guillemets simples ou doubles et étiquette !!str acceptés.
  # Patch absent (diff trop gros, renommage seul) : contenu inconnu, le fichier est réservé.
  # Une kustomization qui ajoute une ressource distante (:// ou ?ref=) ou un fichier ni YAML ni
  # JSON est réservée : ce contenu échappe au contrôle ci-dessus.
  local rbac
  rbac=$(jq -r '
    def q: "[\"\u0027]?";
    def rbac_re: "kind" + q + "[[:space:]]*:[[:space:]]*(!!str[[:space:]]+)?" + q + "(Cluster)?Role(Binding)?" + q
      + "([[:space:]]|,|}|$)";
    def added: split("\n") | map(select(startswith("+") and (startswith("+++") | not)) | .[1:]);
    def item: capture("^[[:space:]]*-[[:space:]]*" + q + "(?<v>[^\"\u0027[:space:]#]+)").v? // empty;
    def remote_or_foreign:
      [ added[] | select(test("://|\\?ref=")
                         or ((item // "") | (test("\\.[A-Za-z0-9]+$") and (test("\\.(ya?ml|json)$"; "i") | not)))) ]
      | length > 0;
    .[] | select(.filename | test("\\.(ya?ml|json)$"; "i"))
    | if (.patch | type) != "string" then "FAIL: fichier réservé (rbac par contenu, patch absent) : \(.filename)"
      elif (.patch | test(rbac_re)) then "FAIL: fichier réservé (rbac par contenu) : \(.filename)"
      elif ((.filename | test("(^|/)kustomization\\.ya?ml$"; "i")) and (.patch | remote_or_foreign)) then
        "FAIL: fichier réservé (kustomization : ressource distante ou non YAML) : \(.filename)"
      else empty end' "$files_file") || die "files: unreadable list"
  if [ -n "$rbac" ]; then
    # Le verdict OK de pr-scope-check est remplacé par les refus.
    grep -v '^OK$' "$work/scope" >"$work/scope.tmp" || true
    printf '%s\n' "$rbac" >>"$work/scope.tmp"
    mv "$work/scope.tmp" "$work/scope"
    rc=1
  fi
  return "$rc"
}

# Lignes INFO (volume) et WARN (seuil, documentation, changement sensible) de pr-scope-check.sh :
# visibles dans le journal du check ; un WARN devient une annotation, jamais un refus.
show_scope_notes() {
  sed -nE -e 's/^WARN: /::warning title=pr-scope-check::/p' -e '/^INFO: /p' "$work/scope"
}

# PLT-609 : exemption Renovate seulement si chaque commit de la PR est signé et vérifié par GitHub
# ET a pour committer renovate[bot]. L'auteur se falsifie (git commit --author=…), pas la signature.
# Un seul commit qui ne remplit pas les deux conditions fait juger la PR comme une PR factory.
renovate_only() {
  [ -n "$commits_file" ] || return 1
  jq -e --arg r "$RENOVATE_AUTHOR" '
    type == "array" and length > 0
    and all(.[]; (.commit.verification.verified? == true) and ((.committer.login? // "") == $r))' \
    "$commits_file" >/dev/null 2>&1
}

# PLT-609 : l'API « pulls/N/files » plafonne la liste ; une liste incomplète ne peut pas être jugée.
if jq -e '(.changed_files? | type) == "number"' "$pull_file" >/dev/null; then
  expected=$(jq -r '.changed_files' "$pull_file")
  listed=$(jq -r 'if type == "array" then length else -1 end' "$files_file" 2>/dev/null || echo -1)
  if [ "$expected" != "$listed" ]; then
    echo "FAIL: liste de fichiers incomplète ($listed lus, $expected dans la PR) : merge réservé à Paul"
    status=1
  fi
fi

if [[ "$branch" == "$FACTORY_BRANCH_PREFIX"* ]]; then
  scope_mode=enforced
elif [ "$author" = "$OWNER_LOGIN" ]; then
  scope_mode=advisory
elif [ "$author" = "$RENOVATE_AUTHOR" ] && renovate_only; then
  scope_mode=none
else
  scope_mode=enforced
fi

if [ "$scope_mode" = advisory ]; then
  # Un avertissement ne refuse jamais : une liste vide (PR sans fichier) n'est pas une erreur ici.
  if jq -e 'type == "array" and length == 0' "$files_file" >/dev/null 2>&1; then
    echo "périmètre (auteur $OWNER_LOGIN, avertissement seul) : aucun fichier"
  elif judge_scope; then
    show_scope_notes
    echo "périmètre (auteur $OWNER_LOGIN, avertissement seul) : OK"
  else
    # Même compte pour Paul et les agents locaux : aucune approbation possible, donc aucun refus.
    show_scope_notes
    sed -nE 's/^FAIL: /::warning title=pr-scope-check::hors périmètre (merge réservé à Paul ou à un agent local qu il autorise pour cette PR, voir factory-merge.md) : /p' "$work/scope"
    echo "périmètre (auteur $OWNER_LOGIN) : hors périmètre, avertissement seul ; merge réservé à Paul"
  fi
elif [ "$scope_mode" = enforced ]; then
  rc=0
  judge_scope || rc=$?
  case "$rc" in
    0)
      show_scope_notes
      echo "périmètre factory : OK"
      ;;
    1)
      if ! grep -qE "$RESERVED_LINE" "$work/scope"; then
        cat "$work/scope"
        status=1
      elif ! owner_approved; then
        cat "$work/scope"
        echo "FAIL: merge réservé à Paul : $OWNER_LOGIN approuve la tête actuelle, puis « Ready for review » ou relance du check"
        status=1
      elif ! jq -e '.draft == false' "$pull_file" >/dev/null; then
        # Un brouillon garde les revues : sans ce refus, il resterait vert après un retrait.
        cat "$work/scope"
        echo "FAIL: merge réservé à Paul : PR en brouillon, la passer en « Ready for review »"
        status=1
      elif ! jq -e '.auto_merge == null' "$pull_file" >/dev/null; then
        cat "$work/scope"
        echo "FAIL: merge réservé à Paul : auto-merge activé, le désactiver puis relancer le check"
        status=1
      else
        echo "merge réservé à Paul : tête approuvée par $OWNER_LOGIN"
        show_scope_notes
        sed -nE "s/$RESERVED_LINE/réservé approuvé : /p" "$work/scope"
        # Tout autre refus (taille sans justification, plafond dur sans exception) reste un refus.
        if grep -E '^FAIL: ' "$work/scope" | grep -vE "$RESERVED_LINE"; then status=1; fi
      fi
      ;;
  esac
else
  echo "périmètre : PR $RENOVATE_AUTHOR, non applicable"
fi

[ "$status" -eq 0 ] && echo "OK"
exit "$status"
