#!/usr/bin/env bash
# PLT-523 : contrôle déterministe du périmètre d'une PR kube-ops.
#
# Pourquoi : les chemins réservés de kube-ops ne sont protégés que par la consigne du
# relecteur (docs/operations/optio-review.md : « aucun contrôle technique »). Ce script
# rend ce contrôle déterministe et testable : il lit la liste des fichiers d'une PR et
# refuse, avec des raisons, une PR hors périmètre (chemin réservé, diff trop gros,
# trop de fichiers). Aucun appel réseau : il ne fait que juger le fichier fourni.
#
# Usage :
#   bash scripts/optio/pr-scope-check.sh --files <fichier> [--body <fichier>]
#        [--max-lines 400] [--max-files 15] [--hard-max-lines 1500] [--hard-max-files 50] [--strict]
#
# Entrées :
#   --files FILE         sortie de `gh pr view N --json files` : chemin, additions et
#                        suppressions par fichier. Un tableau JSON nu est aussi accepté.
#   --body FILE          description de la PR (texte). Absente : description vide.
#   --max-lines N        seuil de recommandation, lignes modifiées (additions + suppressions) : 400.
#   --max-files N        seuil de recommandation, fichiers touchés : 15.
#   --hard-max-lines N   plafond dur, lignes : 1500.
#   --hard-max-files N   plafond dur, fichiers : 50.
#   --strict             ancienne politique, pour les merges automatiques (pi-merge.sh, factory-merge) :
#                        aucune exclusion (ni générés ni documentation), plafond dur = seuil
#                        de recommandation (400 / 15 par défaut), donc aucun refus levé par une
#                        justification. Ignore --max-*, --hard-max-* et PR_SCOPE_* : valeurs fixes 400 / 15.
#                        Sans cette option, un merge automatique ne doit pas s'élargir avec la
#                        politique assouplie.
#   Variables équivalentes (l'option l'emporte) : PR_SCOPE_MAX_LINES, PR_SCOPE_MAX_FILES,
#   PR_SCOPE_HARD_MAX_LINES, PR_SCOPE_HARD_MAX_FILES. Valeur non entière, ou plafond inférieur
#   au seuil : code 2, rien n'est jugé (fail-closed).
#
# Politique de taille (assouplie ; seuls les chemins réservés restent un refus par nature) :
#   1. Au-dessus d'un seuil de recommandation : WARN (découper si possible), pas un refus ;
#      mais la description DOIT contenir une ligne « Taille justifiée : <explication> »
#      non vide, sinon FAIL.
#   2. Au-dessus du plafond dur : FAIL. Seule issue : une ligne « Exception plafond :
#      génération|migration|vendoring — <raison> » dans la description ; le FAIL devient alors
#      « plafond dur avec exception réservée (<type> : approbation du propriétaire requise) », traité par
#      pr-gate.sh comme un chemin réservé (approbation de la tête par le propriétaire). Sans cette
#      ligne valide, aucune issue : il faut découper.
#   3. Exclusions du volume, par motif explicite (jamais parce qu'un fichier est volumineux) :
#      fichiers générés (verrous de dépendances, snapshots, fixtures sous tests/) et
#      documentation (*.md à la racine, docs/**/*.md ; pas les consignes d'agents). Le volume
#      exclu est plafonné : au-delà de 3 fois le plafond dur de lignes, FAIL (mêmes issues que
#      le plafond dur : découper, ou « Exception plafond »). Un fichier réservé ou sensible n'est jamais exclu. Un fichier généré
#      non reconnu par un motif compte en entier. La documentation volumineuse ne donne
#      qu'un WARN.
#   4. Changement sensible (identité, permissions, sécurité, réseau, stockage, sauvegardes),
#      même à faible volume : WARN « revue renforcée requise » (signalement, pas un refus).
#   La sortie affiche toujours le volume total, le volume exclu et la raison de l'exclusion.
#
# Sortie (stdout), une ligne par fait :
#   INFO: …        volume ; justification ou exception acceptée ;
#   WARN: …        avertissement, sans effet sur le code de retour ;
#   FAIL: <raison> refus : d'abord les chemins réservés (ordre des fichiers), puis la taille ;
#   OK             aucune ligne FAIL (code de retour 0).
#
# Codes de retour : 0 dans le périmètre, 1 hors périmètre, 2 usage, configuration ou entrée invalide.
set -euo pipefail

readonly DEFAULT_MAX_LINES=400
readonly DEFAULT_MAX_FILES=15
readonly DEFAULT_HARD_MAX_LINES=1500
readonly DEFAULT_HARD_MAX_FILES=50

# Fichiers générés exclus du volume : noms exacts (verrous de dépendances), puis motifs de
# chemin (snapshots, fixtures). Motif bash non cité ; un fichier hors de cette liste compte
# toujours, quelle que soit sa taille.
readonly GENERATED_NAMES=(
  package-lock.json npm-shrinkwrap.json pnpm-lock.yaml yarn.lock go.sum Cargo.lock
  poetry.lock uv.lock Pipfile.lock composer.lock Gemfile.lock mise.lock .terraform.lock.hcl Chart.lock
)
readonly GENERATED_PATTERNS=(
  '*.snap'
  '*/__snapshots__/*'
  '__snapshots__/*'
  'tests/fixtures/*'
  'tests/*/fixtures/*'
  'tests/*/testdata/*'
  'tests/testdata/*'
)

# Changements sensibles : sous-chaînes du chemin en minuscules, par catégorie (« catégorie:motif »).
# Signalement seulement : un fichier réservé reste un refus par les listes ci-dessous.
readonly SENSITIVE_RULES=(
  'identité:/auth/' 'identité:authentik' 'identité:keycloak' 'identité:oidc'
  'permissions:rbac' 'permissions:serviceaccount' 'permissions:clusterrole' 'permissions:rolebinding'
  'sécurité:/security/' 'sécurité:kyverno' 'sécurité:secret' 'sécurité:certificate'
  'réseau:networkpolicy' 'réseau:/network/' 'réseau:httproute' 'réseau:ingress' 'réseau:cilium' 'réseau:netbird'
  'stockage:/storage/' 'stockage:pvc' 'stockage:persistentvolume' 'stockage:longhorn' 'stockage:rook-ceph'
  'sauvegardes:backup' 'sauvegardes:velero' 'sauvegardes:restic' 'sauvegardes:kopia'
)

# Chemins réservés : liste recopiée telle quelle de la consigne REVUE
# (docs/operations/optio-intake.md, étape 7, point 3 « it touches a reserved path »).
# Verrou étroit (PLT-609, décision de Paul du 02/12/2026) : seuls les chemins réellement
# sensibles restent réservés ; tout autre chemin suit la revue et la CI ordinaires.
# Une entrée qui finit par « / » couvre le répertoire et tout son contenu ; une entrée
# qui finit par « * » couvre les chemins qui commencent par son préfixe ; un « * » au
# milieu (k8s/clusters/*/bootstrap/) vaut un nom de cluster quelconque ; sinon l'entrée
# est le chemin exact, à la racine du dépôt.
readonly RESERVED_PATHS=(
  # Workflows GitHub (D-2026-11-30-06) et configuration de Renovate (merge sans revue).
  '.github/'
  'renovate.json*'
  '.renovaterc*'
  # Racine Argo CD et AppProjects, sur chaque cluster ; contrôleur Argo CD et sa route.
  'k8s/bootstrap/'
  'k8s/clusters/*/bootstrap/'
  'k8s/clusters/*/argocd-root/'
  'k8s/infrastructure/controllers/argocd/'
  # Authentification et identité.
  'k8s/infrastructure/auth/'
  # Secrets : protections inchangées (D-2026-12-01-01, point 5).
  'k8s/infrastructure/controllers/external-secrets/'
  'k8s/clusters/*/external-secrets/'
  # Kustomizations parentes des dossiers réservés : retirer une entrée désactive le dossier.
  'k8s/infrastructure/kustomization.yaml'
  'k8s/infrastructure/controllers/kustomization.yaml'
  'k8s/infrastructure/security/kustomization.yaml'
  'k8s/applications/platform/optio/kustomization.yaml'
  # Contrôles du dépôt (PLT-1064) : politiques Kyverno et d'admission, listes de référence,
  # scripts de contrôle lus par la CI et leurs tests. Les exceptions suivent RESERVED_FILE_PATTERNS.
  'policy/'
  'k8s/infrastructure/security/policies/'
  'k8s/infrastructure/security/kyverno/'
  'k8s/infrastructure/previews/'
  'k8s/infrastructure/controllers/velero-ha-restore-drill/admission.yaml'
  'package.json'
  'scripts/policy-check.sh'
  'scripts/gitleaks-scan.sh'
  'scripts/app-test*'
  'scripts/plan/'
  'scripts/check-*.sh'
  'scripts/check-*.mjs'
  'scripts/check-bash-tests.exemptions.tsv'
  'scripts/argo-project-namespaces.baseline.tsv'
  'scripts/backup-*contract*'
  'scripts/backup-coverage-static.py'
  'scripts/select-*'
  'scripts/run-checks-parallel.mjs'
  'scripts/lib/render-cache.sh'
  'tests/plan/'
  'tests/harness/app-test*'
  'tests/harness/argo-app-descriptors*'
  'tests/harness/argo-project-namespaces*'
  'tests/harness/check-*'
  'tests/harness/gitleaks-scan*'
  'tests/harness/harness-test-registration*'
  'tests/harness/plan-replay*'
  'tests/harness/render-cache*'
  'tests/harness/run-checks-parallel*'
  'tests/harness/v1-contract*'
  # Garde-fous des agents (sans apostrophe ici : le test lit les entrées entre quotes) :
  # porte de merge, liste des chemins réservés elle-même, politiques de merge, admission
  # et disjoncteur, revue (consigne, exécution, verdict), enveloppe de rôle.
  'scripts/optio/pr-scope-check.sh'
  'scripts/optio/pr-gate.sh'
  'scripts/optio/pi-merge.sh'
  'scripts/optio/pi-merge-policy.json'
  'scripts/optio/pi-release.json'
  # Admission des tickets et consignes envoyées aux tâches (PLT-1027).
  'scripts/optio/dispatch.sh'
  'scripts/optio/triage.py'
  'docs/operations/optio-intake.md'
  'scripts/optio/pi-breaker.sh'
  'scripts/optio/pi-breaker-policy.json'
  'scripts/optio/pi-breaker-lifts.json'
  'scripts/optio/review-runner*'
  'scripts/optio/review-job-render.sh'
  'scripts/optio/review-bundle-render.sh'
  'scripts/optio/review-verdict-check.mjs'
  'scripts/optio/role-envelope.mjs'
  'scripts/optio/factory-review-publish.mjs'
  'scripts/optio/factory-review-run.mjs'
  'scripts/optio/factory-review-gate.mjs'
  'scripts/optio/factory-merge*'
  'docs/operations/factory-merge.md'
  'scripts/optio/review-rechecks.json'
  'scripts/optio/local-review*'
  # Manifestes de la porte : commit du code et image du pod qui porte les clés.
  'k8s/optional/factory-review/'
  'docs/operations/optio-review.md'
  # Consignes de confiance du reviewer (lues sur la merge-base) et routage de son modèle.
  'AGENTS.md'
  'CLAUDE.md'
  'k8s/applications/platform/agentgateway/resources.yaml'
  'k8s/applications/platform/agentgateway/kustomization.yaml'
  # Accès et outils MCP de chaque personne ; le contrôle ne sait pas lire sa réponse JSON en ligne.
  'k8s/applications/platform/mcp-gateway/config.yaml'
  # Garde-fous des agents : réglages, hooks et démarrage, isolation de leurs pods,
  # droits en écriture bornés de agent-operator, garde-fous par cluster.
  '.claude/settings*'
  '.optio/'
  'k8s/infrastructure/security/optio-agents/'
  'k8s/infrastructure/security/agent-operator/'
  'k8s/infrastructure/security/admin-ia/'
  'k8s/infrastructure/security/rhdh-readonly/'
  'k8s/clusters/*/agent-operator/'
  'k8s/clusters/*/agent-token-renewer/'
  'k8s/clusters/*/guardrails/'
  'k8s/applications/platform/optio/networkpolicy.yaml'
  'k8s/applications/platform/optio/argocd-app.yaml'
  'k8s/applications/platform/optio/values.yaml'
  'k8s/applications/platform/optio/volume-scan.yaml'
  # Manifestes signalés par le contrôle statique de optio-pr-scope-check-test.sh.
  'k8s/applications/automation/hassio/ha-mcp-token-rotate.yaml'
  'k8s/applications/media/immich/immich-server/serviceaccount.yaml'
  'k8s/applications/platform/agent-operator-access/cronjob-run.yaml'
  'k8s/applications/platform/agent-operator-access/admin-ia-rolebindings.yaml'
  'k8s/applications/platform/agent-operator-access/admin-ia-restart-rolebindings.yaml'
  'k8s/applications/platform/rhdh-poc/smoke.yaml'
  # Garde-fous de l’improver (PLT-982) : les tests qui gardent juges, mergeur et garde-fous
  # d’agents sont réservés au merge humain, comme les garde-fous eux-mêmes.
  # Les évals, juges, seuils d’adoption, hooks, permissions et budgets le sont déjà plus haut.
  'tests/harness/factory-review*'
  'tests/harness/factory-merge*'
  'tests/harness/optio-review*'
  'tests/harness/local-review*'
  'tests/harness/review-runner*'
  'tests/harness/optio-pi-merge*'
  'tests/harness/optio-pi-breaker-test.sh'
  'tests/harness/optio-pr-scope*'
  'tests/agent-guard/'
  'tests/policies/'
)

# Listes de tests bash jouées par la CI : ajouter des lignes reste libre (chaque nouveau test doit s'y inscrire) ;
# tout autre changement est réservé. Un renommage arrive à 0/0 et un compteur absent vaut 0 : réservés.
# Le fichier des exemptions reste réservé en bloc (RESERVED_PATHS).
readonly APPEND_ONLY_PATHS=(
  'scripts/check-bash-tests.list'
  'scripts/check-bash-tests-ci.list'
)

# Même consigne REVUE, dernière entrée : « any rbac, role, rolebinding,
# policy exception, admission policy, app-test.yaml or secret store file ».
# Ces catégories n'ont pas de chemin fixe : le seul signal déterministe dans ce dépôt est
# le nom du fichier. Les motifs ci-dessous sont donc des sous-chaînes du nom de fichier,
# appliquées aux manifestes Kubernetes (.yaml, .yml), seuls fichiers qui portent ces objets.
# « role » couvre Role, ClusterRole, RoleBinding et ClusterRoleBinding.
readonly RESERVED_FILE_PATTERNS=(
  'rbac'
  'role'
  'secretstore'
  'secret-store'
  # Exceptions aux contrôles (PLT-1064) et politiques d'admission, à côté des applications.
  'exception'
  'policy-exception'
  'policyexception'
  'policy_exception'
  'admissionpolicy'
  'admission-policy'
  'admission_policy'
  '-admission.'
  'app-test.yaml'
  'app-test.yml'
)

usage() {
  echo "usage: optio/pr-scope-check.sh --files FILE [--body FILE] [--max-lines N] [--max-files N] [--hard-max-lines N] [--hard-max-files N] [--strict]" >&2
}

die() {
  echo "optio-pr-scope-check: $*" >&2
  exit 2
}

# Entrée réservée trouvée : écrit l'entrée correspondante, sinon code 1.
reserved_path_rule() {
  local path=$1
  local entry
  for entry in "${RESERVED_PATHS[@]}"; do
    # « * » dans une entrée vaut un segment ou un suffixe quelconque (motif bash non cité).
    if [[ "$entry" == */ ]]; then
      # shellcheck disable=SC2053
      if [[ "$path" == ${entry}* ]]; then
        printf '%s\n' "$entry"
        return 0
      fi
    elif [[ "$entry" == *'*'* ]]; then
      # shellcheck disable=SC2053
      if [[ "$path" == ${entry} ]]; then
        printf '%s\n' "$entry"
        return 0
      fi
    elif [[ "$path" == "$entry" ]]; then
      printf '%s\n' "$entry"
      return 0
    fi
  done
  return 1
}

# Liste de APPEND_ONLY_PATHS dont le diff n'est pas un ajout de lignes seul.
rewritten_list() {
  local path=$1 additions=$2 deletions=$3 known=$4 entry
  for entry in "${APPEND_ONLY_PATHS[@]}"; do
    [[ "$path" == "$entry" ]] || continue
    [ "$known" = true ] && [ "$additions" -gt 0 ] && [ "$deletions" -eq 0 ] && return 1
    return 0
  done
  return 1
}

# Fichier réservé trouvé (rbac, role, store de secrets) : écrit le motif correspondant, sinon code 1.
reserved_file_rule() {
  local base=${1##*/} # chemin déjà en minuscules : Kustomize accepte un nom en majuscules.
  local pattern
  case "$base" in
    *.yaml | *.yml) ;;
    *) return 1 ;;
  esac
  for pattern in "${RESERVED_FILE_PATTERNS[@]}"; do
    if [[ "$base" == *"$pattern"* ]]; then
      printf '%s\n' "$pattern"
      return 0
    fi
  done
  return 1
}

# Fichier généré (voir GENERATED_*) : écrit la catégorie, sinon code 1.
generated_rule() {
  local path=$1
  local base=${path##*/}
  local name pattern
  for name in "${GENERATED_NAMES[@]}"; do
    if [[ "$base" == "$name" ]]; then
      printf 'verrou de dépendances\n'
      return 0
    fi
  done
  # Un segment « .. » ferait passer un chemin hors de tests/ pour une fixture : compté en entier.
  [[ "/$path/" == *'/../'* ]] && return 1
  for pattern in "${GENERATED_PATTERNS[@]}"; do
    # shellcheck disable=SC2053
    if [[ "$path" == $pattern ]]; then
      case "$pattern" in
        *snap*) printf 'snapshot\n' ;;
        *) printf 'fixture\n' ;;
      esac
      return 0
    fi
  done
  return 1
}

# Documentation exclue du volume (avertissement seul) : *.md à la racine et docs/**/*.md.
# Ni docs/run.sh, ni les consignes d'agents (.claude/agents/*.md, scripts/optio/prompts/*.md) :
# celles-ci pilotent des agents, elles comptent comme du code.
doc_rule() {
  local path=$1
  case "$path" in
    .claude/* | scripts/optio/prompts/*) return 1 ;;
    docs/*.md) return 0 ;;
    */*) return 1 ;;
    *.md) return 0 ;;
  esac
  return 1
}

# Changement sensible : écrit la catégorie, sinon code 1. Documentation exclue.
sensitive_rule() {
  local path=$1 lower=$2 entry
  doc_rule "$path" && return 1
  for entry in "${SENSITIVE_RULES[@]}"; do
    if [[ "/$lower" == *"${entry#*:}"* ]]; then
      printf '%s\n' "${entry%%:*}"
      return 0
    fi
  done
  return 1
}

# Entier non négatif (chiffres seulement) ou arrêt code 2, nom de la source cité.
check_int() {
  case "$2" in
    '' | *[!0-9]*) die "$1 must be a non-negative integer (got '$2')" ;;
  esac
}

files_file=""
body_file=""
strict=0
max_lines=${PR_SCOPE_MAX_LINES-$DEFAULT_MAX_LINES}
max_files=${PR_SCOPE_MAX_FILES-$DEFAULT_MAX_FILES}
hard_lines=${PR_SCOPE_HARD_MAX_LINES-$DEFAULT_HARD_MAX_LINES}
hard_files=${PR_SCOPE_HARD_MAX_FILES-$DEFAULT_HARD_MAX_FILES}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --files)
      [ "$#" -ge 2 ] || die "--files needs a file"
      files_file=$2
      shift 2
      ;;
    --max-lines)
      [ "$#" -ge 2 ] || die "--max-lines needs a number"
      max_lines=$2
      shift 2
      ;;
    --max-files)
      [ "$#" -ge 2 ] || die "--max-files needs a number"
      max_files=$2
      shift 2
      ;;
    --strict)
      strict=1
      shift
      ;;
    --body)
      [ "$#" -ge 2 ] || die "--body needs a file"
      body_file=$2
      shift 2
      ;;
    --hard-max-lines)
      [ "$#" -ge 2 ] || die "--hard-max-lines needs a number"
      hard_lines=$2
      shift 2
      ;;
    --hard-max-files)
      [ "$#" -ge 2 ] || die "--hard-max-files needs a number"
      hard_files=$2
      shift 2
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      die "unknown argument: $1"
      ;;
  esac
done

[ -n "$files_file" ] || {
  usage
  die "--files is required"
}
check_int "max-lines" "$max_lines"
check_int "max-files" "$max_files"
check_int "hard-max-lines" "$hard_lines"
check_int "hard-max-files" "$hard_files"
if [ "$strict" -eq 1 ]; then
  max_lines=$DEFAULT_MAX_LINES
  max_files=$DEFAULT_MAX_FILES
  hard_lines=$max_lines
  hard_files=$max_files
fi
# Un plafond inférieur au seuil n'a pas de sens : configuration invalide, fail-closed.
[ "$hard_lines" -ge "$max_lines" ] || die "hard-max-lines ($hard_lines) is below max-lines ($max_lines)"
[ "$hard_files" -ge "$max_files" ] || die "hard-max-files ($hard_files) is below max-files ($max_files)"
[ -r "$files_file" ] || die "cannot read --files file: $files_file"
if [ -n "$body_file" ]; then
  [ -r "$body_file" ] || die "cannot read --body file: $body_file"
  # Espaces insécables (U+00A0, U+202F) ramenés à l'espace : lignes à la française.
  body=$(LC_ALL=C sed -e $'s/\xc2\xa0/ /g' -e $'s/\xe2\x80\xaf/ /g' "$body_file")
else
  body=""
fi

# Liste des fichiers : objet {"files": [...]}, {"files": {"nodes": [...]}} ou tableau nu.
files_json="$(jq -c '
  (if type == "array" then .
   elif (.files? | type) == "array" then .files
   elif ((.files.nodes? | type) == "array") then .files.nodes
   else error("no file list found") end)
  | map({
      path: ((.path // "") | tostring),
      additions: (.additions // 0),
      deletions: (.deletions // 0),
      known: (.deletions != null)
    })
  | if all(.[]; (.additions | type) == "number" and (.deletions | type) == "number"
               and .additions >= 0 and .deletions >= 0
               and .additions < 1000000000 and .deletions < 1000000000
               and .additions == (.additions | floor) and .deletions == (.deletions | floor))
    then . else error("invalid additions/deletions") end
' "$files_file")" || die "invalid JSON or invalid additions/deletions (negative, non-integer or >= 1e9) in --files file: $files_file"

if [ "$(jq -r '[.[] | select(.path == "")] | length' <<<"$files_json")" != "0" ]; then
  die "a file without a path was found in --files file: $files_file"
fi

total_lines=0
file_count=0
reason_count=0
counted_lines=0
counted_files=0
doc_lines=0
doc_files=0
gen_lines=0
gen_files=0
gen_detail=""
warnings=""

while IFS=$'\t' read -r path additions deletions known; do
  file_count=$((file_count + 1))
  lines=$((additions + deletions))
  total_lines=$((total_lines + lines))
  protected=0
  # bash 3.2 n'a pas d'expansion de casse. Sans `tr`, aucune règle sur les noms ne tient : arrêt.
  lower=$(printf '%s' "$path" | tr '[:upper:]' '[:lower:]') || die "tr indisponible ou en échec"
  if rule="$(reserved_path_rule "$path")"; then
    printf 'FAIL: chemin réservé (%s) : %s\n' "$rule" "$path"
    reason_count=$((reason_count + 1))
    protected=1
  elif rewritten_list "$path" "$additions" "$deletions" "$known"; then
    printf 'FAIL: chemin réservé (%s, hors ajout de lignes seul) : %s\n' "$path" "$path"
    reason_count=$((reason_count + 1))
    protected=1
  elif pattern="$(reserved_file_rule "$lower")"; then
    printf 'FAIL: fichier réservé (%s) : %s\n' "$pattern" "$path"
    reason_count=$((reason_count + 1))
    protected=1
  fi
  if category="$(sensitive_rule "$path" "$lower")"; then
    warnings+="WARN: changement sensible (${category}) : revue renforcée requise, même à faible volume : ${path}"$'\n'
    protected=1
  fi
  if [ "$strict" -eq 1 ]; then
    counted_lines=$((counted_lines + lines))
    counted_files=$((counted_files + 1))
  elif [ "$protected" -eq 0 ] && category="$(generated_rule "$path")"; then
    gen_lines=$((gen_lines + lines))
    gen_files=$((gen_files + 1))
    gen_detail+="${gen_detail:+, }${category} ${path}"
  elif [ "$protected" -eq 0 ] && doc_rule "$path"; then
    doc_lines=$((doc_lines + lines))
    doc_files=$((doc_files + 1))
  else
    counted_lines=$((counted_lines + lines))
    counted_files=$((counted_files + 1))
  fi
done < <(jq -r '.[] | [.path, (.additions | tostring), (.deletions | tostring), (.known | tostring)] | @tsv' <<<"$files_json")

# Volume : total, exclu (avec la raison), compté.
excl_detail="aucun"
if [ "$gen_files" -gt 0 ] || [ "$doc_files" -gt 0 ]; then
  excl_detail=""
  [ "$gen_files" -eq 0 ] || excl_detail="générés : ${gen_files} fichier(s), ${gen_lines} ligne(s) (${gen_detail})"
  [ "$doc_files" -eq 0 ] || excl_detail+="${excl_detail:+ ; }documentation : ${doc_files} fichier(s), ${doc_lines} ligne(s) (*.md, docs/**/*.md)"
fi
printf 'INFO: volume total %s lignes / %s fichiers ; exclu %s lignes / %s fichiers (%s) ; compté %s lignes / %s fichiers (seuils %s/%s, plafond %s/%s)\n' \
  "$total_lines" "$file_count" "$((gen_lines + doc_lines))" "$((gen_files + doc_files))" "$excl_detail" \
  "$counted_lines" "$counted_files" "$max_lines" "$max_files" "$hard_lines" "$hard_files"
printf '%s' "$warnings"

if [ "$doc_lines" -gt "$max_lines" ] || [ "$doc_files" -gt "$max_files" ]; then
  printf 'WARN: documentation volumineuse (%s lignes, %s fichiers) : avertissement seul, hors volume compté\n' "$doc_lines" "$doc_files"
fi

over_soft=0
if [ "$counted_lines" -gt "$max_lines" ] || [ "$counted_files" -gt "$max_files" ]; then
  over_soft=1
  printf 'WARN: au-dessus du seuil de recommandation (%s lignes / %s fichiers pour %s / %s) : découper la PR si possible\n' \
    "$counted_lines" "$counted_files" "$max_lines" "$max_files"
fi

# Lignes de la description : « Taille justifiée : … » et « Exception plafond : … ».
justified=0
# Gabarit non rempli « <explication> » : refusé, comme une ligne vide.
if taille_lines=$(grep -iE '^[[:space:]>*_#-]*taille[[:space:]]+justifi(é|e)e[[:space:]*_]*:[[:space:]*_]*[^[:space:]*_]' <<<"$body") \
  && grep -qviE ':[[:space:]*_]*<[[:space:]]*explication[[:space:]]*>[[:space:]*_.]*$' <<<"$taille_lines"; then
  justified=1
fi
exception_type=""
if line=$(grep -iE '^[[:space:]>*_#-]*exception[[:space:]]+plafond[[:space:]*_]*:[[:space:]*_]*(génération|generation|migration|vendoring)[[:space:]]*(—|–|-|:)[[:space:]]*[^[:space:]*_]' <<<"$body" | head -n 1); then
  exception_type=$(printf '%s' "$line" | tr '[:upper:]' '[:lower:]' | sed -E 's/^[^:]*:[[:space:]*_]*(génération|generation|migration|vendoring).*$/\1/')
fi

# --strict : ni justification ni exception ne lèvent quoi que ce soit.
if [ "$strict" -eq 1 ]; then
  justified=0
  exception_type=""
fi

if [ "$over_soft" -eq 1 ]; then
  if [ "$justified" -eq 1 ]; then
    printf 'INFO: taille justifiée dans la description (ligne « Taille justifiée : » présente)\n'
  else
    printf 'FAIL: taille au-dessus du seuil (%s lignes, %s fichiers ; seuils %s / %s) sans ligne « Taille justifiée : <explication> » dans la description (gh pr edit)\n' \
      "$counted_lines" "$counted_files" "$max_lines" "$max_files"
    reason_count=$((reason_count + 1))
  fi
fi

excl_total=$((gen_lines + doc_lines))
excl_cap=$((3 * hard_lines))
if [ "$excl_total" -gt "$excl_cap" ] && [ "$counted_lines" -le "$hard_lines" ] && [ "$counted_files" -le "$hard_files" ]; then
  if [ -n "$exception_type" ]; then
    printf 'FAIL: volume exclu au-dessus du plafond avec exception réservée (%s : approbation du propriétaire requise) : %s lignes exclues (plafond %s)\n' \
      "$exception_type" "$excl_total" "$excl_cap"
  else
    printf 'FAIL: volume exclu (générés + documentation) trop gros : %s lignes (plafond %s = 3 x plafond dur) ; découper la PR, ou déclarer « Exception plafond : génération|migration|vendoring — <raison> » (approbation du propriétaire)\n' \
      "$excl_total" "$excl_cap"
  fi
  reason_count=$((reason_count + 1))
elif [ "$counted_lines" -gt "$hard_lines" ] || [ "$counted_files" -gt "$hard_files" ]; then
  if [ -n "$exception_type" ]; then
    printf 'FAIL: plafond dur avec exception réservée (%s : approbation du propriétaire requise) : %s lignes, %s fichiers (plafond %s / %s)\n' \
      "$exception_type" "$counted_lines" "$counted_files" "$hard_lines" "$hard_files"
  else
    printf 'FAIL: plafond dur dépassé : %s lignes, %s fichiers (plafond %s / %s) ; découper la PR, ou déclarer « Exception plafond : génération|migration|vendoring — <raison> » (approbation du propriétaire)\n' \
      "$counted_lines" "$counted_files" "$hard_lines" "$hard_files"
  fi
  reason_count=$((reason_count + 1))
elif grep -qiE '^[[:space:]>*_#-]*exception[[:space:]]+plafond' <<<"$body"; then
  printf 'WARN: ligne « Exception plafond » sans effet (plafond non dépassé)\n'
fi

[ "$reason_count" -eq 0 ] || exit 1
printf 'OK\n'
