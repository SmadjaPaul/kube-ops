#!/usr/bin/env bash
# PLT-527 : orchestrateur Optio sans LLM.
#
# Pourquoi : la prise des tickets était faite par un modèle toutes les 10 min
# alors que toutes ses règles sont déterministes. Ce script les applique :
# il lit Linear (une seule requête filtrée), lit les travaux Optio, décide avec
# scripts/optio/select-actions.sh, relit l'état réel des PR sur GitHub et crée
# les tâches de ticket, de revue et de correction.
#
# PLT-542 : les tickets peuvent viser plusieurs dépôts configurés dans Optio.
# Les revues et corrections ne concernent que le dépôt principal (--repo-url).
# Seules les tâches qui consomment un agent prennent une place.
#
# PLT-560 : l'état des PR est lu par l'API Optio (GitHub anonyme en repli) ;
# une PR d'un autre dépôt restée ouverte après la tâche reçoit une tâche de
# REPRISE bornée ; une tâche sans PR détectée dont la PR est mergée est annulée
# et son ticket reçoit la preuve ; une panne de pod est reprise plus tard.
# PLT-915 : la reprise d'une PR rouge ou en conflit est celle d'Optio quand la
# tâche qui l'a ouverte porte autoResume : le dispatch n'y crée pas de REPRISE,
# il ferait doublon. Il garde la reprise pour ce que la reprise native ne couvre
# pas : l'état vert (merge ou avis) et les tâches créées avant le drapeau.
#
# PLT-580 : un ticket dont la PR est mergée et qui porte le commentaire « Reste : preuve
# RUNTIME » reçoit UNE tâche « [PLT-n] vérification RUNTIME » (lecture seule, sans PR) ;
# le verdict que la tâche écrit dans ses journaux (ligne OPTIO_VERIF=) est posté dans
# Linear par ce script, qui passe le ticket à Done si chaque critère est prouvé.
#
# PLT-603 : budget par tâche. Une tâche arrêtée par error_max_turns est relancée une fois
# à neuf, jamais deux ; elle ne compte pas dans le breaker Pi (sorte neutre « budget ») ; une PR laissée en brouillon n'est pas relue et son ticket est prévenu une fois.
#
# PLT-580 : une PR de kube-ops refusée par le seul check « pr-scope-check » (plafond de taille,
# ligne « Taille justifiée : » absente (un gh pr edit de la description suffit), chemin réservé, ligne « Reste : ») ne reçoit ni correction, ni revue, ni reprise : aucun
# agent ne peut la rendre mergeable. Son ticket est prévenu une fois. Chemin réservé :
# le merge est réservé à Paul (D-2026-11-30-05).
#
# PLT-603 : aucune tâche sans issue. Une PR de kube-ops que l'API Optio dit verte, sans
# conflit ni demande de changement, n'est pas corrigée sur un « failing » ancien. Une PR d'un
# autre dépôt, verte, dont la description porte « Merge réservé à Paul » n'est pas reprise.
# Exception PLT-639 : un dépôt de LOW_RISK_JSON reprend sa PR verte, une fois par tête.
# Une revue finie sans merge sur la tête actuelle donne un avis, une fois.
# Une revue bloquante (brouillon refusé, demande de changement, verdict de la factory ou de
# Paul) est corrigée, 3 fois au plus ; sinon le ticket est prévenu.
#
# PLT-651 : une tâche figée — « running » et sans activité mesurée depuis STALE_IDLE_HOURS —
# ne compte plus dans les places, pour MAX_STALE_RELEASED tâches au plus : le total des
# tâches actives créées par le dispatch reste borné à places + MAX_STALE_RELEASED. Son
# ticket reçoit un avis par tâche ; le dispatcher n'annule ni ne relance la tâche.
#
# Sans --apply, le script n'écrit rien (ni Optio, ni Linear) : il affiche
# seulement les actions prévues, en JSON. Avec --apply, il les exécute.
#
# Usage :
#   bash scripts/optio/dispatch.sh [--apply] [--slots N] [--instructions FILE]
#                                 [--select-actions FILE] [--api-url URL]
#                                 [--repo-url URL] [--pi-release FILE]
#
# Environnement :
#   LINEAR_INTAKE_KEY    clé Linear (LINEAR_API_KEY acceptée en repli) ;
#   OPTIO_API_TOKEN      jeton de l'API Optio (en-tête Authorization: Bearer) ;
#   OPTIO_API_URL        base de l'API Optio
#                        (défaut : http://optio-api.optio.svc.cluster.local:4000) ;
#   OPTIO_WORKSPACE_ID   espace de travail (en-tête x-workspace-id, facultatif) ;
#   OPTIO_DISPATCH_LOCK_FILE  fichier de verrou local (défaut : $TMPDIR/optio-dispatch.lock).
#
# Sortie : deux lignes JSON. La première décrit les actions (prévues en mode
# essai, effectuées en mode --apply), la dernière est le compte rendu :
# {"tickets_read":n,"created":n,"reviews":n,"fixes":n,"retried":n,"cancelled":n,
#  "skipped":n,"errors":n,"resumed":n,"closed":n,"notices":n,"verified":n}.
#
# Codes de retour : 0 succès, 1 erreur d'API, 2 usage ou configuration,
# 3 un passage est déjà en cours.
#
# PLT-603 : garde quota. Tant que le quota du modèle paraît vide (échec 429 récent d'une
# tâche), aucune tâche n'est créée ni relancée ; puis une seule à la fois sert d'essai.
set -euo pipefail

readonly DEFAULT_API_URL="http://optio-api.optio.svc.cluster.local:4000"
readonly DEFAULT_REPO_URL="https://github.com/smadjapaul/kube-ops"
readonly LINEAR_GRAPHQL_URL="https://api.linear.app/graphql"
readonly GITHUB_REPO_API="https://api.github.com/repos/smadjapaul/kube-ops"
readonly GITHUB_RAW_BASE="https://raw.githubusercontent.com/smadjapaul/kube-ops/main"
readonly INSTRUCTIONS_PATH="docs/operations/optio-intake.md"
readonly SELECT_ACTIONS_PATH="scripts/optio/select-actions.sh"
readonly MAX_RETRIES=2
# Un échec dû à la limite du forfait (fenêtre de 5 heures) attend entre deux
# reprises et a un plafond plus haut : six reprises ; les limites hebdomadaires
# attendent l'heure de reset publiée, avec un repli prudent si elle est illisible.
readonly MAX_LIMIT_RETRIES=6
readonly LIMIT_RETRY_DELAY=3600
readonly WEEKLY_LIMIT_UNKNOWN_DELAY=604800
# PLT-603 : le budget de requêtes de la tâche est épuisé. Une reprise repartirait à
# neuf et dépenserait le même budget : aucune reprise, un humain découpe le ticket.
readonly TURNS_ERROR_PATTERN='error_max_turns'
readonly TURNS_REASON='budget de requêtes épuisé deux fois (error_max_turns) : ticket à découper'
# Une panne de pod (CPU saturé) ne se répare pas en quelques secondes : reprise
# différée, avec un plafond.
readonly MAX_INFRA_RETRIES=6
readonly INFRA_RETRY_DELAY=1800
readonly INFRA_ERROR_PATTERN='Timed out waiting for pod|Pod needs recovery|Pod is recovering'
# Tâches de REPRISE d'une PR d'un autre dépôt : 3 au plus par PR, une par tête.
readonly MAX_RESUMES=3
# PLT-603 : garde quota. L'état est déduit des seules tâches Optio, sans appel au modèle.
# Après un échec de quota : aucun lancement pendant QUOTA_COOLDOWN ; ensuite un essai à la
# fois, jusqu'à ce qu'un agent lancé après l'échec aboutisse ou tourne QUOTA_PROBE_PROOF
# sans échouer. Un échec plus vieux que QUOTA_MEMORY (au-delà de la fenêtre de 5 h) est
# oublié : la file ne reste jamais bloquée.
# PLT-680 : le runner Pi coupe une session sur la cause « rate_limited: gateway 429 ».
# Elle vaut comme le quota Claude Code, même délai et même plafond. Elle n'est lue qu'à
# deux endroits : en tête du message (Optio garde la cause du runner), ou sur la dernière
# ligne non vide, celle du runner (événement structuré pi_runner_error). Le reste de
# stderr est non fiable : un grep ou un test peut y afficher la même chaîne.
readonly PI_QUOTA_CAUSE='rate_limited: gateway 429'
# PLT-750 : la reconnaissance d'un quota épuisé est partagée (scripts/optio/quota.jq) :
# le module est lu une fois, à la lecture des données, et le verdict (quotaFailure)
# est transmis au sélecteur ; le sélecteur seul le recalcule avec le même module.
readonly QUOTA_MODULE_PATH="scripts/optio/quota.jq"
# PLT-671 (agent-harness#170) : le code de cause Pi « quota_exhausted: … » (jeton ou quota
# du fournisseur épuisé) vaut comme le quota, aux deux mêmes endroits ancrés : attente,
# puis reprise après le délai, jamais de relance à neuf. « rate_limited » reste inchangé.
# shellcheck disable=SC2016 # programme jq
readonly JQ_WEEKLY_RESET='
def weekly_reset_epoch($message; $failed_at):
  # jq 1.6 nests named groups under .namedCaptures; later releases expose them
  # directly. Read the stable match().captures array instead of capture().
  # Normalize an empty match stream to null so unsupported text still emits a candidate row.
  (try ([$message
         | match("resets (?<reset>[A-Za-z]{3} [0-9]{1,2}, [0-9]{1,2}(?:am|pm) \\(UTC\\))")
         | .captures[] | select(.name == "reset") | .string][0]
        | if . == null then null else strptime("%b %d, %I%p (UTC)") end) catch null) as $reset
  | (try ($failed_at | sub("\\.[0-9]+"; "") | fromdateiso8601) catch null) as $failed
  | if $reset == null or $failed == null then null else
      ($failed | gmtime | .[0]) as $year
      | [($year - 1), $year, ($year + 1)] as $years
      | [$years[] as $candidate_year | ($reset | .[0] = $candidate_year | mktime)] as $candidates
      | ([$candidates[] | select(. > $failed and . <= $failed + 604800)] | min)
    end;
'
# PLT-659 : réserve de quota d'une tâche Optio. Abonnement Claude : Claude Code avec Sonnet ou Opus
# (labels agent:claude, agent:opus, PLT-607). Passerelle : tout le reste (MiniMax text/strong, Pi).
# shellcheck disable=SC2016 # programme jq
readonly JQ_QUOTA_POOL='
def task_pool:
  if (.agentType // "") == "pi" then "passerelle"
  elif ((.metadata.agentOptions.claudeModel // "") | IN("sonnet", "opus")) then "abonnement"
  else "passerelle" end;
'
readonly QUOTA_COOLDOWN=1800
readonly QUOTA_PROBE_PROOF=900
readonly QUOTA_MEMORY=21600
# Dépôts PR-only. L'agent y ouvre la PR et le merge reste humain. Les dépôts admis sur Pi
# (pi-release.json) s'y ajoutent : leur merge est réservé au script (PLT-639).
readonly NO_MERGE_REPOS=(website atlas)
# PLT-773 : périmètre borné de la reprise native d'Optio. Les tâches Pi de code de ces dépôts sont
# créées avec autoResume : Optio les reprend seul sur conflit, CI rouge ou demande de changement,
# 3 fois au plus (OPTIO_MAX_AUTO_RESUMES). Le dispatch ne crée aucune REPRISE sur une tâche qui porte
# déjà autoResume, même quand le coupe-circuit est actif : Optio reste son seul propriétaire jusqu'à
# ce que la tâche soit explicitement remise à autoResume=false. PLT-915 : les tâches Claude Code de
# ticket d'un dépôt qui n'est pas le dépôt principal sont natives aussi : Optio reprend seul leur PR
# rouge ou en conflit, le dispatch n'y crée pas de REPRISE.
# Coupe-circuit sans merge : OPTIO_NATIVE_RESUME_REPOS="" dans le job dispatch empêche les nouvelles
# tâches natives. Les tâches existantes continuent côté Optio ; le dispatch ne les reprend pas.
# OPTIO_MAX_AUTO_RESUMES (déploiement Optio) n'est qu'un plafond par défaut, surchargé par dépôt.
native_resume_repos="${OPTIO_NATIVE_RESUME_REPOS-kube-ops homelab-infra agent-harness website ha-config terraform-provider-polyfin terraform-provider-aiostreams Atlas}"
readonly NATIVE_RESUME_REASON='reprise native Optio (autoResume, PLT-773)'
# PLT-639 (D-2026-12-01-01) : classe « faible risque » d'un dépôt sans merge LLM, par liste
# d'autorisation de chemins, en échec fermé (tout autre fichier est sensible). Seule une PR verte
# entièrement faible risque est mergée sans revue, par la tâche ou sa reprise, avec une trace.
# RISQUE TEMPORAIREMENT ACCEPTÉ (PLT-694) : le jeton de la tâche peut merger toute PR du dépôt ;
# la classe n'est appliquée que par la consigne, côté client. Ce n'est pas une sécurité validée.
# Atlas n'y figure pas : sans CI hébergée, aucune PR n'y est « verte ».
# Liste exacte de comptes rendus et de notices d outils, sans motif : README.md (consigne d entrée du dépôt),
# les politiques de docs/ et tout nouveau fichier restent sensibles.
readonly LOW_RISK_JSON='{"agent-harness": {"allow": [
  "docs/eval-rejeu-2026-11-24.md",
  "docs/factory-usage-report.md", "docs/proof-parallel-2026-11-22.md",
  "docs/replay-candidates.md", "docs/replay-scope.md"]}}'
readonly NO_RETRY_REASON='relance refusée : la consigne enregistrée d une tâche Claude Code d un dépôt admis sur Pi peut ordonner un merge (PLT-639) ; reprendre le ticket par une tâche neuve'
readonly NO_CHECKS_DELAY=900
readonly NO_PR_PATTERN='did not open a pull request'
# Trois places : les fenêtres de quota du 29/11 se sont épuisées vers 1500 requêtes, et
# une tâche en vol à la coupure est perdue (budget de 150 requêtes par tâche).
readonly DEFAULT_SLOTS=3
readonly TASKS_LIMIT=1000
readonly PER_PAGE=100
readonly MAX_PAGES=5
# PLT-580 : tâche de vérification RUNTIME, une par ticket tant qu'elle est active ou
# terminée depuis moins de 24 h, 3 au plus au total ; 10 candidats lus, 5 verdicts par passage.
readonly VERIFY_SUFFIX=' vérification RUNTIME'
readonly SCOPE_CHECK='pr-scope-check'
readonly OWNER_LOGIN='SmadjaPaul'
readonly FACTORY_LOGIN='homelab-optio-factory[bot]'
# Dépôts dont les commentaires d'une PR sont lisibles sans jeton, en plus du dépôt principal.
readonly PUBLIC_REPOS=(terraform-provider-polyfin terraform-provider-aiostreams)
# Lectures anonymes de commentaires par passage (60 appels GitHub par heure, 6 passages) :
# une part réservée à chacun, pour que les autres dépôts n'affament pas le dépôt principal.
readonly MAX_MAIN_READS=2
readonly MAX_OTHER_READS=1
# D5 : checks indicatifs, jamais corrigés seuls (stateful-plan : continue-on-error, non requis).
readonly ADVISORY_CHECKS='["stateful-plan"]'
# PLT-659 : checks qui restent rouges tant que Paul n'a pas approuvé (approbation exigée par
# policy-check, chemin réservé de pr-scope-check). Seuls, ils ne justifient aucune reprise.
readonly OWNER_GATE_CHECKS='["policy-check", "pr-scope-check"]'
readonly VERIFY_REMAINDER='Reste : preuve RUNTIME'
readonly VERIFY_RECENT=86400
readonly MAX_VERIFY_TASKS=3
readonly MAX_VERIFY_CANDIDATES=10
readonly MAX_VERDICTS=5
# PLT-651 : une tâche « running » sans activité depuis 3 h (lastActivityAt d'Optio, dernier
# événement lu de l'agent) est figée. Au plus 2 tâches figées rendent leur place.
readonly STALE_IDLE_HOURS=3
readonly MAX_STALE_RELEASED=2
readonly STALE_MARKER='optio-dispatch, tâche figée'
# PLT-691 : coupe-circuit Pi. Le dispatcher recalcule la suspension à chaque passage (pi-breaker.sh,
# sans état persistant) depuis les tâches Pi d'Optio ; les levées de Paul sont un fichier GitOps.
readonly BREAKER_FILES=(pi-breaker.sh pi-breaker-policy.json pi-breaker-lifts.json)

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

apply_mode=false
slots=$DEFAULT_SLOTS
instructions_file=""
select_actions_file=""
select_actions_path=""
api_url_override=""
repo_url=$DEFAULT_REPO_URL
pi_release=""
pi_admissions='{}'
# Dépôts de pi.admit tels que lus dans la release, même retirés pour ce passage (PLT-639).
pi_admit_json='[]'
pi_credential_id=""
pi_proofs='{}'
pi_evidence_present=false
pi_breaker_dir=""
pi_breaker_path=""
pi_breaker_suspended='{}'
pi_breaker_ok=false
pi_roles='[]'
pi_merge_registry=""
pi_merge_decisions='[]'
retries_unreadable=false
main_reads=0
other_reads=0
verdict_result=""
gate_result=""

linear_key=""
optio_token=""
workspace_id=""
api_url=$DEFAULT_API_URL
work_dir=""

tickets_read=0
created=0
reviews_created=0
fixes_created=0
retried=0
cancelled=0
skipped=0
errors=0
resumed=0
closed=0
notices=0
verified=0
resume_places=0

HTTP_CODE=""
HTTP_BODY=""
HTTP_ERROR=""

configured_repos=""
free_places=0
quota_reason=""
quota_caps='{}'
review_retries=0
applied=0
# PLT-750 : le module jq partagé (reconnaissance d'un quota épuisé) et son contenu.
quota_module_path=""
quota_module=""

code_instruction=""
review_consigne=""
correction_consigne=""
consigne_suffix=""
other_consigne=""
resume_consigne=""
nomerge_consigne=""
resume_nomerge_consigne=""
verify_consigne=""
# PLT-639 : clause faible risque, ajoutée à la consigne sans merge d un dépôt de LOW_RISK_JSON.
# Absente : aucune clause, donc aucun merge LLM dans ces dépôts.
lowrisk_consigne=""
no_merge_json=""

usage() {
  cat >&2 <<'USAGE'
usage: optio/dispatch.sh [--apply] [--slots N] [--instructions FILE]
                         [--select-actions FILE] [--api-url URL] [--repo-url URL] [--pi-release FILE]
                         [--pi-breaker-dir DIR] [--pi-merge-registry FILE]
USAGE
}

warn() {
  echo "optio-dispatch: $*" >&2
}

die_usage() {
  warn "$*"
  usage
  exit 2
}

# Un dépôt dont le garde-fou refuse le merge par un agent : l'agent y ouvre la
# PR et la rend verte, le merge reste humain.
is_no_merge_repo() {
  jq -e --arg repo "${1:-}" 'index($repo | ascii_downcase) != null' <<<"$no_merge_json" >/dev/null
}

# Dépôt sans merge LLM dont la classe faible risque permet le merge (PLT-639).
is_low_risk_repo() {
  is_no_merge_repo "${1:-}" &&
    jq -e --arg repo "${1:-}" 'has($repo | ascii_downcase)' <<<"$LOW_RISK_JSON" >/dev/null
}

# PLT-773 : la tâche de ce dépôt (URL ou nom) est-elle créée avec la reprise native d'Optio ?
is_native_resume_repo() {
  local name
  name="$(printf '%s' "${1%.git}" | sed 's#/*$##; s#.*/##' | tr '[:upper:]' '[:lower:]')"
  case " $(printf '%s' "$native_resume_repos" | tr '[:upper:]' '[:lower:]') " in
    *" $name "*) return 0 ;;
  esac
  return 1
}

# L'URL d'un dépôt comparée sans casse, sans « .git » ni barre finale : deux écritures
# du même dépôt sont le même dépôt.
repo_slug() {
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | sed -e 's#/*$##' -e 's#\.git$##' -e 's#/*$##'
}

# Le dépôt principal garde --repo-url : ses PR ont la voie de correction du dispatch
# ([CORRIGE PR-N]). Les PR d'un autre dépôt n'en ont pas.
is_main_repo() {
  [ -n "${1:-}" ] || return 0
  [ "$(repo_slug "$1")" = "$(repo_slug "$repo_url")" ]
}

# La même liste, en minuscules, pour jq.
load_no_merge_repos() {
  no_merge_json="$(printf '%s\n' "${NO_MERGE_REPOS[@]}" | jq -Rn '[inputs | ascii_downcase]')"
}

# --- entrées -----------------------------------------------------------------

parse_args() {
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --apply)
        apply_mode=true
        shift
        ;;
      --slots)
        [ "$#" -ge 2 ] || die_usage "--slots needs a number"
        slots=$2
        shift 2
        ;;
      --instructions)
        [ "$#" -ge 2 ] || die_usage "--instructions needs a file"
        instructions_file=$2
        shift 2
        ;;
      --select-actions)
        [ "$#" -ge 2 ] || die_usage "--select-actions needs a file"
        select_actions_file=$2
        shift 2
        ;;
      --api-url)
        [ "$#" -ge 2 ] || die_usage "--api-url needs an url"
        api_url_override=$2
        shift 2
        ;;
      --repo-url)
        [ "$#" -ge 2 ] || die_usage "--repo-url needs an url"
        repo_url=$2
        shift 2
        ;;
      --pi-release)
        [ "$#" -ge 2 ] || die_usage "--pi-release needs a file"
        pi_release=$2
        shift 2
        ;;
      --pi-breaker-dir)
        [ "$#" -ge 2 ] || die_usage "--pi-breaker-dir needs a directory"
        pi_breaker_dir=$2
        shift 2
        ;;
      --pi-merge-registry)
        [ "$#" -ge 2 ] || die_usage "--pi-merge-registry needs a file"
        pi_merge_registry=$2
        shift 2
        ;;
      -h | --help)
        usage
        exit 0
        ;;
      *)
        die_usage "unknown argument: $1"
        ;;
    esac
  done
  case "$slots" in
    '' | *[!0-9]*) die_usage "--slots must be a non-negative integer" ;;
  esac
}

# Le fichier est un export Atlas enrichi par la release. Seules les nouvelles
# tâches d'implémentation de la liste explicite peuvent choisir le runtime Pi.
load_pi_release() {
  [ -n "$pi_release" ] || return 0
  local release uuid owner
  uuid='^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$'
  owner="${repo_url%/}"
  owner="${owner%/*}"
  owner="${owner##*/}"
  if ! release="$(jq -cse --arg owner "$owner" --arg uuid "$uuid" '
    def pin: type == "string" and test("^[a-zA-Z0-9][a-zA-Z0-9._:/-]+@sha256:[a-f0-9]{64}$");
    def slug: type == "string" and test("^[a-z0-9][a-z0-9-]*$");
    def repo_name: type == "string" and test("^[a-zA-Z0-9][a-zA-Z0-9._-]*$");
    select(length == 1) | .[0] as $release | $release
    | select((.owner | ascii_downcase) == ($owner | ascii_downcase)
       and (.repos | type) == "array"
       and all(.repos[]; (.name | repo_name) and (.factory_profile | slug)
         and (.entrypoint == "AGENTS.md" or .entrypoint == "CLAUDE.md" or .entrypoint == "README.md")
         and (.factory_merge == "policy" or .factory_merge == "pr-only"))
       and ([.repos[].name | ascii_downcase] | length == (unique | length))
       and (.pi.image | pin)
       and (.pi.bundles | type) == "object"
       and (.pi.admit | type) == "array"
       and all(.pi.admit[]; repo_name)
       and ([.pi.admit[] | ascii_downcase] | length == (unique | length)))
    | [.pi.admit[] | ascii_downcase] as $admit
    | [.repos[] | select((.name | ascii_downcase) as $n | $admit | index($n) != null)] as $repos
    | select(($repos | length) == ($admit | length)
       and all($repos[]; $release.pi.bundles[.factory_profile] | pin))
    | {
        admissions: ($repos | map({key: (.name | ascii_downcase), value: {
          profile: .factory_profile, entrypoint: .entrypoint,
          bundle: $release.pi.bundles[.factory_profile], image: $release.pi.image
        }}) | from_entries),
        # PLT-639 : un dépôt admis sur Pi ne merge que par script (D-2026-11-30-09). Aucune
        # tâche LLM, ticket ou reprise, ne reçoit la consigne de merge pour lui, même quand
        # son admission est retirée pour ce passage ; sa PR verte n est pas reprise.
        prOnly: ([.repos[] | select(.factory_merge == "pr-only") | .name | ascii_downcase] + $admit),
        admit: $admit,
        roles: ((.pi.roles // []) | if type == "array" then map(select(type == "string"))
                elif type == "object" then keys else [] end),
        evidencePresent: (.pi.evidence != null and .pi.evidence != {}),
        proofs: ((.pi.evidence // {}) as $ev
          | (if ($ev | type) == "object" and ($ev | has("task")) then
              (if ($repos | length) == 1 then {($repos[0].name | ascii_downcase): $ev} else {} end)
            elif ($ev | type) == "object" then ($ev | with_entries(.key |= ascii_downcase))
            else {} end) as $by
          | $repos | map((.name | ascii_downcase) as $n | ($by[$n] // {}) as $p
            | {key: $n, value: (if ($p | type) == "object" and $p.optio == "0.26.12"
                and $p.image == $release.pi.image and ($p.task | type == "string" and test($uuid))
              then $p.task else "" end)}) | from_entries)
      }
  ' "$pi_release" 2>/dev/null)"; then
    die_usage "invalid Pi release: expected Atlas repository mapping and pinned image and bundles"
  fi
  pi_admissions="$(jq -c '.admissions' <<<"$release")"
  pi_admit_json="$(jq -c '.admit' <<<"$release")"
  pi_roles="$(jq -c '.roles' <<<"$release")"
  pi_proofs="$(jq -c '.proofs' <<<"$release")"
  pi_evidence_present="$(jq -r '.evidencePresent' <<<"$release")"
  if [ "$pi_evidence_present" = true ]; then
    local missing name
    missing="$(jq -r 'to_entries[] | select(.value == "") | .key' <<<"$pi_proofs")"
    for name in $missing; do warn "Pi runtime evidence is malformed or stale for $name; admission unchanged"; done
  fi
  no_merge_json="$(jq -c --argjson base "$no_merge_json" '($base + .prOnly) | unique' <<<"$release")"
  if [ "$apply_mode" = true ] && [ "$pi_admissions" != '{}' ]; then
    pi_credential_id="${OPTIO_PI_CREDENTIAL_ID:-}"
    if [ "$pi_admissions" != '{}' ] && ! [[ "$pi_credential_id" =~ $uuid ]]; then
      disable_pi "Pi apply requires OPTIO_PI_CREDENTIAL_ID for the Agentgateway virtual key"
    fi
  fi
}

# Une admission Pi avec credential Agentgateway absent n'arrête pas le passage : les nouvelles tâches
# restent sur Claude Code, l'erreur est comptée et les exceptions de merge humain restent appliquées.
disable_pi() {
  warn "$*: Pi is disabled for this pass, new tasks stay on Claude Code"
  pi_admissions='{}'
  errors=$((errors + 1))
}

check_environment() {
  linear_key="${LINEAR_INTAKE_KEY:-${LINEAR_API_KEY:-}}"
  [ -n "$linear_key" ] || die_usage "LINEAR_INTAKE_KEY (or LINEAR_API_KEY) is required"
  optio_token="${OPTIO_API_TOKEN:-}"
  [ -n "$optio_token" ] || die_usage "OPTIO_API_TOKEN is required"
  workspace_id="${OPTIO_WORKSPACE_ID:-}"
  api_url="${api_url_override:-${OPTIO_API_URL:-$DEFAULT_API_URL}}"
}

# Un seul passage à la fois : le verrou est local au nœud, flock est facultatif.
acquire_lock() {
  local lock_file="${OPTIO_DISPATCH_LOCK_FILE:-${TMPDIR:-/tmp}/optio-dispatch.lock}"
  if ! command -v flock >/dev/null 2>&1; then
    warn "flock is absent: no local lock is taken"
    return 0
  fi
  if ! (umask 077 && : >"$lock_file") 2>/dev/null; then
    warn "the lock file is not writable: $lock_file"
    return 0
  fi
  exec 9>"$lock_file"
  if ! flock -n 9; then
    warn "another pass is already running (lock $lock_file)"
    emit_output
    exit 3
  fi
}

# --- HTTP --------------------------------------------------------------------

# Les secrets ne passent jamais en argument : ils sont écrits dans un fichier
# d'en-têtes en mode 600, lu par curl avec -H @fichier.
write_headers() {
  local file=$1
  shift
  (umask 077 && : >"$file")
  chmod 600 "$file"
  local header
  for header in "$@"; do
    printf '%s\n' "$header" >>"$file"
  done
}

# http_request <méthode> <url> [fichier d'en-têtes] [fichier de corps]
# Renvoie 0 si la réponse est un 2xx, 1 sinon.
http_request() {
  local method=$1 url=$2 headers=${3:-} body=${4:-}
  local out="$work_dir/http-body" err="$work_dir/http-error"
  : >"$out"
  : >"$err"
  local -a args=(-sS -o "$out" -w '%{http_code}' -X "$method")
  if [ -n "$headers" ]; then args+=(-H "@$headers"); fi
  if [ -n "$body" ]; then args+=(--data-binary "@$body"); fi
  args+=("$url")
  local rc=0
  HTTP_CODE="$(curl "${args[@]}" 2>"$err")" || rc=$?
  HTTP_BODY="$out"
  if [ "$rc" -ne 0 ]; then
    HTTP_ERROR="$(tr '\n' ' ' <"$err" | cut -c1-200)"
    return 1
  fi
  if ! [[ "$HTTP_CODE" =~ ^2[0-9][0-9]$ ]]; then
    HTTP_ERROR="HTTP $HTTP_CODE"
    return 1
  fi
  HTTP_ERROR=""
  return 0
}

api_error() {
  errors=$((errors + 1))
  warn "API error ($1): $2"
}

# --- lectures ----------------------------------------------------------------

linear_query='query OptioIntake {
  issues(filter: { labels: { name: { eq: "wip:optio" } }, state: { type: { in: ["backlog", "unstarted"] } } }, first: 50) {
    nodes {
      id
      identifier
      title
      description
      priority
      createdAt
      url
      team { states(first: 20) { nodes { id name type } } }
      labels { nodes { name } }
      comments(first: 20, filter: { body: { contains: "optio-dispatch, écarté" } }) { nodes { body } }
      assignee { id name }
      relations(first: 50) { nodes { type relatedIssue { identifier state { type name } } } }
      inverseRelations(first: 50) { nodes { type issue { identifier state { type name } } } }
    }
  }
}'

# Une seule requête Linear, filtrée côté serveur (50 au plus).
fetch_linear() {
  jq -n --arg q "$linear_query" '{query: $q}' >"$work_dir/linear-request.json"
  write_headers "$work_dir/linear-headers" \
    "Authorization: $linear_key" \
    "Content-Type: application/json"
  if ! http_request POST "$LINEAR_GRAPHQL_URL" "$work_dir/linear-headers" "$work_dir/linear-request.json"; then
    api_error "Linear" "$HTTP_ERROR"
    return 1
  fi
  if ! jq -e . "$HTTP_BODY" >/dev/null 2>&1; then
    api_error "Linear" "the response is not JSON"
    return 1
  fi
  if jq -e '(.errors // []) | length > 0' "$HTTP_BODY" >/dev/null 2>&1; then
    api_error "Linear" "the GraphQL query returned errors"
    return 1
  fi
  cp "$HTTP_BODY" "$work_dir/linear.json"
  tickets_read="$(jq '(.data.issues.nodes // []) | length' "$work_dir/linear.json")"
  return 0
}

# La liste des travaux Optio, et la forme attendue par select-actions.sh.
fetch_optio_tasks() {
  write_headers "$work_dir/optio-headers" \
    "Authorization: Bearer $optio_token" \
    "Content-Type: application/json"
  if [ -n "$workspace_id" ]; then
    printf 'x-workspace-id: %s\n' "$workspace_id" >>"$work_dir/optio-headers"
  fi
  if ! http_request GET "$api_url/api/tasks?limit=$TASKS_LIMIT" "$work_dir/optio-headers"; then
    api_error "Optio" "$HTTP_ERROR"
    return 1
  fi
  if ! jq -e . "$HTTP_BODY" >/dev/null 2>&1; then
    api_error "Optio" "the response is not JSON"
    return 1
  fi
  jq 'if type == "array" then . elif (.tasks? | type) == "array" then .tasks else [] end' \
    "$HTTP_BODY" >"$work_dir/tasks.json"
  # PLT-750 : le verdict de quota est calculé une fois, à la lecture, puis transmis
  # au sélecteur (quotaFailure) : la sélection et la reprise reconnaissent la même cause.
  if ! jq "$quota_module"'[.[] | . + {quotaFailure: (((.errorMessage // "") | tostring) | quota_recognized)}]' \
    "$work_dir/tasks.json" >"$work_dir/tasks.tmp"; then
    api_error "Optio" "the quota verdict could not be computed"
    return 1
  fi
  mv "$work_dir/tasks.tmp" "$work_dir/tasks.json"
  jq --arg pi_cause "$PI_QUOTA_CAUSE" "$quota_module"'[.[] | {
        name: (.title // ""),
        state: (.state // ""),
        repoUrl: (.repoUrl // ""),
        prUrl: (.prUrl // ""),
        prNumber: (.prNumber // null),
        prChecksStatus: (.prChecksStatus // ""),
        conflicts: (.conflicts // false),
        agentType: (.agentType // ""),
        # PLT-750 : le verdict calculé à la lecture, transmis tel quel.
        quotaFailure: (.quotaFailure // false),
        # PLT-533 : seule la cause est lue (échec de quota ou non), jamais la fin de stderr.
        # PLT-680 : la cause du runner Pi est reportée sur la dernière ligne quand elle est ancrée.
        errorMessage: (((.errorMessage // "") | tostring) as $m
                       | (($m | split("Agent stderr")[0] // "")[0:300]) as $head
                       | $head + (if ($m | quota_pi_anchored) then
                           (if $head == "" or ($head | endswith("\n")) then " " else "\n " end) + $pi_cause
                         else "" end)),
        startedAt: (.startedAt // ""),
        lastActivityAt: (.lastActivityAt // ""),
        runTarget: (.runTarget // "")
      }]' "$work_dir/tasks.json" >"$work_dir/work.json"
  return 0
}

# Les dépôts configurés dans Optio (GET /api/repos, réponse {"repos":[...]}) :
# seuls les noms sous le même propriétaire que le dépôt principal sont gardés.
# En cas d'échec la liste reste vide : aucun ticket n'est pris, les revues et
# corrections continuent, et l'erreur est comptée.
fetch_optio_repos() {
  configured_repos=""
  if ! http_request GET "$api_url/api/repos" "$work_dir/optio-headers"; then
    api_error "Optio" "$HTTP_ERROR"
    return 0
  fi
  if ! jq -e '(.repos? | type) == "array"' "$HTTP_BODY" >/dev/null 2>&1; then
    api_error "Optio" "the repository list has an unexpected shape"
    return 0
  fi
  configured_repos="$(jq -r --arg main "$repo_url" '
    def norm: (ascii_downcase | sub("/+$"; "") | sub("\\.git$"; "") | sub("/+$"; ""));
    ($main | norm | sub("[^/]+$"; "")) as $owner
    | [.repos[] | (.repoUrl // "") | norm | select(startswith($owner)) | ltrimstr($owner)
       | select(contains("/") | not)]
    | unique | join(",")' "$HTTP_BODY")"
  return 0
}

# Chaque UUID désigne une tâche réelle terminée du même dépôt, avec sa PR et sa preuve de bundle.
check_pi_evidence() {
  local name task
  while IFS=$'\t' read -r name task; do
    [ -n "$name" ] || continue
    check_pi_repo_evidence "$name" "$task" || true
  done < <(jq -r 'to_entries[] | select(.value != "") | [.key, .value] | @tsv' <<<"$pi_proofs")
  return 0
}

check_pi_repo_evidence() {
  local name=$1 task=$2
  if ! http_request GET "$api_url/api/tasks/$task" "$work_dir/optio-headers"; then
    warn "Pi runtime evidence unavailable ($name): $HTTP_ERROR; admission unchanged"
    return 0
  fi
  local expected
  if ! expected="$(jq -ce --arg id "$task" --arg main "$repo_url" --arg name "$name" --argjson admit "$pi_admissions" '
    def norm: (ascii_downcase | sub("/+$"; "") | sub("\\.git$"; ""));
    ($main | norm | sub("[^/]+$"; "")) as $owner
    | .task
    | ((.repoUrl // "") | norm) as $repo
    | (.id == $id and .type == "repo-task" and .agentType == "pi"
      and (.state == "pr_opened" or .state == "completed")
      and $repo == ($owner + $name) and ($admit[$name] != null)
      and ((.prUrl // "" | ascii_downcase) | startswith($repo + "/pull/")))
    | if . then $admit[$name] else empty end
  ' "$HTTP_BODY" 2>/dev/null)"; then
    warn "Pi runtime evidence mismatch ($name): task/repository/PR; admission unchanged"
    return 0
  fi
  if ! http_request GET "$api_url/api/tasks/$task/logs?search=FACTORY_PI_EVIDENCE&limit=100" "$work_dir/optio-headers"; then
    warn "Pi runtime log evidence unavailable ($name): $HTTP_ERROR; admission unchanged"
    return 0
  fi
  if ! jq -e --arg id "$task" --argjson expected "$expected" '
    (.logs | type) == "array" and any(.logs[];
      (.content // "" | select(startswith("FACTORY_PI_EVIDENCE="))
       | ltrimstr("FACTORY_PI_EVIDENCE=") | fromjson?)
      | .type == "factory_run" and .status == "completed" and .run_id == $id
        and .profile == $expected.profile and .bundle_ref == $expected.bundle)
  ' "$HTTP_BODY" >/dev/null 2>&1; then
    warn "Pi runtime bundle/profile evidence ($name) missing or mismatched; admission unchanged"
  fi
  return 0
}


# Toutes les PR ouvertes des dépôts configurés, lues par l'API Optio avec son
# propre accès GitHub (dépôts privés compris, aucun appel anonyme). Optio omet en
# silence un dépôt en erreur : une absence ne prouve jamais une fermeture hors du
# contrôle fait dans fetch_pr_state.
fetch_optio_prs() {
  echo '[]' >"$work_dir/open-prs.json"
  if ! http_request GET "$api_url/api/pull-requests" "$work_dir/optio-headers"; then
    api_error "Optio" "pull requests: $HTTP_ERROR"
    return 1
  fi
  if ! jq -e '(.pullRequests? | type) == "array"' "$HTTP_BODY" >/dev/null 2>&1; then
    api_error "Optio" "the pull request list has an unexpected shape"
    return 1
  fi
  jq '[.pullRequests[]
       | {number, title: (.title // ""), draft: (.draft // false), url: (.url // ""),
          sha: (.headSha // ""), createdAt: (.createdAt // ""),
          # PLT-603 : seule la présence de la ligne est gardée, jamais la description. Test
          # ligne par ligne : une recherche sur un long texte peut faire échouer jq.
          reserved: ((.body // "") | tostring | split("\n")
                     | any(.[]; test("^\\s*(?:[*_]+\\s*)?Merge réservé à Paul[^:A-Za-z0-9]*:"; "i"))),
          repoUrl: (.repo.repoUrl // "")}]' "$HTTP_BODY" >"$work_dir/open-prs.json"
}

# L'état réel des PR du dépôt principal. La liste d'Optio fait foi quand elle
# contient entre 1 et 49 PR de ce dépôt (une page complète, ni vide ni tronquée) ;
# sinon la liste est relue sur GitHub sans jeton (60 requêtes par heure).
fetch_pr_state() {
  if fetch_optio_prs &&
    jq -e --arg repo "$repo_url" '
      def norm: (ascii_downcase | sub("/+$"; "") | sub("\\.git$"; "") | sub("/+$"; ""));
      [.[] | select((.repoUrl | norm) == ($repo | norm))]
      | if length > 0 and length < 50
        then map({number, draft, head: {sha: .sha}}) else false end' \
      "$work_dir/open-prs.json" >"$work_dir/pulls.tmp"; then
    mv "$work_dir/pulls.tmp" "$work_dir/pulls.json"
    return 0
  fi
  fetch_github_pulls
}

# Les en-têtes des lectures anonymes de GitHub, écrits avant chaque usage.
write_github_headers() {
  write_headers "$work_dir/github-headers" \
    "Accept: application/vnd.github+json" \
    "User-Agent: kube-ops-optio-dispatch"
}

fetch_github_pulls() {
  write_github_headers
  : >"$work_dir/pulls.ndjson"
  local page=1 count=0
  while [ "$page" -le "$MAX_PAGES" ]; do
    if ! http_request GET \
      "$GITHUB_REPO_API/pulls?state=open&per_page=$PER_PAGE&page=$page" \
      "$work_dir/github-headers"; then
      api_error "GitHub" "$HTTP_ERROR"
      return 1
    fi
    if ! jq -e . "$HTTP_BODY" >/dev/null 2>&1; then
      api_error "GitHub" "the response is not JSON"
      return 1
    fi
    count="$(jq 'if type == "array" then length else 0 end' "$HTTP_BODY")"
    jq -c '.[]' "$HTTP_BODY" >>"$work_dir/pulls.ndjson"
    if [ "$count" -lt "$PER_PAGE" ]; then
      break
    fi
    page=$((page + 1))
  done
  jq -s '.' "$work_dir/pulls.ndjson" >"$work_dir/pulls.json"
  return 0
}

# pr_status <url de PR> : état, checks et tête d'une PR de n'importe quel dépôt
# configuré, écrits dans $work_dir/pr-status.json.
pr_status() {
  local encoded
  encoded="$(jq -rn --arg u "$1" '$u | @uri')"
  if ! http_request GET "$api_url/api/pull-requests/status?prUrl=$encoded" "$work_dir/optio-headers"; then
    api_error "Optio" "pull request status: $HTTP_ERROR"
    return 1
  fi
  if ! jq -e '(.prState? | type) == "string"' "$HTTP_BODY" >/dev/null 2>&1; then
    api_error "Optio" "the pull request status has an unexpected shape"
    return 1
  fi
  cp "$HTTP_BODY" "$work_dir/pr-status.json"
}

pr_is_open() {
  local number=$1
  jq -e --arg n "$number" 'any(.[]; (.number | tostring) == $n)' "$work_dir/pulls.json" >/dev/null
}

# --- refus du check de périmètre (PLT-580) --------------------------------------

# Verdict d'une tête de PR, lu dans les checks et les statuts GitHub :
#   refused  seul pr-scope-check échoue ;
#   pending  il est rejoué, ou vert après un échec avec d'autres checks en cours : attendre ;
#   cleared  son dernier passage est vert, un ancien échec reste sur la même tête ;
#   green    (PLT-603) rien n'est rouge ni en cours, et l'état en direct d'Optio, donné en
#            second argument, est sans conflit ni demande de changement ;
#   other    tout autre cas : le comportement ne change pas ;
#   unknown  lecture impossible : rien n'est créé pour cette PR à ce passage.
scope_verdict() {
  local sha=$1 live=${2:-} runs
  scope_result=unknown
  write_github_headers
  http_request GET "$GITHUB_REPO_API/commits/$sha/check-runs?per_page=$PER_PAGE" \
    "$work_dir/github-headers" || return 0
  runs="$(jq -c --arg name "$SCOPE_CHECK" --argjson advisory "$ADVISORY_CHECKS" '
    def red: .conclusion as $c
      | ["failure", "timed_out", "cancelled", "action_required", "startup_failure", "stale"]
      | index($c) != null;
    if (.check_runs | type) != "array" or .total_count > (.check_runs | length) then error("partial")
    else
      ([.check_runs[] | select(.name == $name)] | sort_by(.id)) as $scope
      # Un passage annulé puis rejoué sous le même nom ne compte pas (concurrence
      # des workflows) ; un échec reste un échec, même suivi par un autre passage.
      | .check_runs as $all
      # D5 : un check indicatif (non requis par la protection de branche) ne se corrige pas.
      | {other: any($all[]; . as $r | .name != $name and (($advisory | index($r.name)) == null) and red
                   and ((.conclusion == "cancelled"
                         and any($all[]; .name == $r.name and .id > $r.id)) | not)),
         running: any(.check_runs[]; .status != "completed"),
         latest: (($scope | last) as $l
                  | if $l == null then "absent" elif $l.status != "completed" then "running"
                    elif ($l | red) then "red" else "green" end),
         before: any($scope[]; red)}
    end' "$HTTP_BODY" 2>/dev/null)" || return 0
  # Une réponse 200 vide ne prouve rien.
  [ -n "$runs" ] || return 0
  # Optio dit « failing » après un check annulé puis rejoué : tout vert se lit aussi ici.
  if jq -e --arg live "$live" '.other or .latest == "absent"
    or (.latest == "green" and (.before | not) and ($live == "" or .running))' \
    <<<"$runs" >/dev/null; then
    scope_result=other
    return 0
  fi
  http_request GET "$GITHUB_REPO_API/commits/$sha/status?per_page=$PER_PAGE" \
    "$work_dir/github-headers" || return 0
  scope_result="$(jq -r --argjson runs "$runs" '
    if (.statuses | type) != "array" then "unknown"
    elif any(.statuses[]; .state == "failure" or .state == "error") then "other"
    elif $runs.latest == "green" and ($runs.before | not) then
      if any(.statuses[]; .state == "pending") then "other" else "green" end
    elif $runs.latest == "running" then "pending"
    elif $runs.latest == "red" then "refused"
    elif $runs.running or any(.statuses[]; .state == "pending") then "pending"
    else "cleared" end' "$HTTP_BODY" 2>/dev/null)" || scope_result=unknown
  [ -n "$scope_result" ] || scope_result=unknown
}

# État en direct d'une PR par l'API Optio, dans HTTP_BODY. Un échec n'est pas compté.
live_status() {
  local encoded
  encoded="$(jq -rn --arg u "$1" '$u | @uri')"
  http_request GET "$api_url/api/pull-requests/status?prUrl=$encoded" "$work_dir/optio-headers"
}

live_changes_requested() {
  live_status "$1" &&
    jq -es 'length == 1 and (.[0] | .prState == "open" and .reviewStatus == "changes_requested")' \
      "$HTTP_BODY" >/dev/null 2>&1
}

# D1 : la dernière réponse d'état (HTTP_BODY) d'une PR du dépôt principal dit mergeable=false.
# Le conflit l'emporte sur un verdict « green » ou « cleared ». mergeable inconnu : rien.
note_conflict() {
  jq -es 'length == 1 and (.[0] | .prState == "open" and .mergeable == false)' \
    "$HTTP_BODY" >/dev/null 2>&1 || return 0
  jq --arg n "$1" '. + [$n] | unique' "$work_dir/conflicting.json" >"$work_dir/conflicting.tmp"
  mv "$work_dir/conflicting.tmp" "$work_dir/conflicting.json"
}

# Panneau des PR d'Optio (auteurs et dates des revues et commentaires, jamais leur texte),
# lu une fois par passage. Illisible : liste vide.
load_inbox() {
  [ ! -f "$work_dir/inbox.json" ] || return 0
  if http_request GET "$api_url/api/pr-inbox" "$work_dir/optio-headers" &&
    jq -es 'length == 1 and (.[0].items | type == "array")' "$HTTP_BODY" >/dev/null 2>&1; then
    # Une entrée mal formée est ignorée : elle ne doit pas arrêter le passage.
    jq 'def text: strings // "";
      def rows: [(arrays // [])[] | objects | .author |= text];
      [.items[] | objects | .facts | objects
       | {url: (.url | text), lastPushAt: (.lastPushAt | text),
          reviews: (.reviews | rows), comments: (.comments | rows)}]' \
      "$HTTP_BODY" >"$work_dir/inbox.json"
  else
    warn "the pull request panel could not be read: no review author is known"
    echo '[]' >"$work_dir/inbox.json"
  fi
}

# shellcheck disable=SC2016
readonly JQ_INBOX='
def lc: ascii_downcase;
def facts($url): [.[] | select((.url // "" | lc) == ($url | lc))] | .[0];
def trusted: ((.author // "") | lc) as $a
  | $a == ($owner | lc) or $a == ($bot | lc);
# Le panneau Optio rend l App sans « [bot] » et sans type : ce nom nu n a aucune autorité. Il
# fait seulement lire les commentaires, où GitHub donne le nom exact.
def worth_reading: trusted
  or ((.author // "") | lc) == ($bot | lc | sub("\\[bot\\]$"; ""));
'

is_public_repo() {
  local name=$1 public
  for public in "${repo_url##*/}" "${PUBLIC_REPOS[@]}"; do
    [ "$public" != "$name" ] || return 0
  done
  return 1
}

# Une demande de changement qu'Optio signale, écrit sur la sortie standard :
#   foreign  dépôt public, aucun auteur de confiance : elle ne dicte rien ;
#   unknown  dépôt public, auteurs illisibles : elle ne dicte rien à ce passage ;
#   stale    la tête est postérieure à la demande et une tâche l'a déjà traitée ;
#   trusted  à corriger (dépôt privé : tout relecteur est un collaborateur).
# change_request <url> <dépôt> <préfixe des tâches de correction>
change_request() {
  local url=$1 public=false
  ! is_public_repo "$2" || public=true
  load_inbox
  jq -r -n --arg url "$url" --arg public "$public" --arg owner "$OWNER_LOGIN" --arg bot "$FACTORY_LOGIN" \
    --arg prefix "$3" --arg repo "$repo_url" --slurpfile tasks "$work_dir/tasks.json" \
    --slurpfile inbox "$work_dir/inbox.json" "$JQ_COMMON$JQ_INBOX"'
    ($inbox[0] | facts($url)) as $f
    | [$f.reviews[]? | select(.state == "changes_requested")] as $asked
    | [$asked[] | select($public != "true" or trusted)] as $ok
    | if ($asked | length) == 0 then (if $public == "true" then "unknown" else "trusted" end)
      elif ($ok | length) == 0 then "foreign"
      else ([$ok[] | (.submittedAt // "") | epoch | select(. != null)] | max) as $at
        | (($f.lastPushAt // "") | epoch) as $push
        | if $at != null and $push != null and $push > $at
             and any($tasks[0][]; ((.title // "") | startswith($prefix))
                     and (((.createdAt // "") | epoch) as $c | $c != null and $c > $at))
          then "stale" else "trusted" end
      end'
}

# PLT-603 : un relecteur qui partage le compte de l'auteur ne peut refuser qu'en commentaire.
# comment_verdict <dépôt public> <numéro> <url> écrit dans verdict_result :
#   blocked     le dernier avis de la factory ou de Paul est un refus ;
#   stale       ce refus précède la tête actuelle ;
#   clear       aucun refus ;
#   unreadable  pas lu (quota, panne, budget du passage) : jamais traité comme « clear ».
# L'API Optio ne rend pas le texte des commentaires ; sans avis de confiance dans son
# panneau, aucune lecture. Un ancien « MERGE RÉSERVÉ » sans « sans défaut bloquant » refuse.
comment_verdict() {
  local repo=$1 number=$2 url=$3 since
  load_inbox
  if jq -e --arg url "$url" --arg owner "$OWNER_LOGIN" --arg bot "$FACTORY_LOGIN" "$JQ_INBOX"'
      facts($url) as $f | $f != null and (($f.comments // []) | length < 20 and all(.[]; worth_reading | not))' \
    "$work_dir/inbox.json" >/dev/null; then
    verdict_result=clear
    return 0
  fi
  since="$(jq -r --arg url "$url" --arg owner "$OWNER_LOGIN" --arg bot "$FACTORY_LOGIN" \
    "$JQ_INBOX"'facts($url).lastPushAt // ""' "$work_dir/inbox.json")"
  verdict_result=unreadable
  if [ "$repo" = "${repo_url##*/}" ]; then
    [ "$main_reads" -lt "$MAX_MAIN_READS" ] || return 0
    main_reads=$((main_reads + 1))
  else
    [ "$other_reads" -lt "$MAX_OTHER_READS" ] || return 0
    other_reads=$((other_reads + 1))
  fi
  write_github_headers
  http_request GET "https://api.github.com/repos/smadjapaul/$repo/issues/$number/comments?per_page=$PER_PAGE" \
    "$work_dir/github-headers" || return 0
  verdict_result="$(jq -rs --arg owner "$OWNER_LOGIN" --arg bot "$FACTORY_LOGIN" --arg since "$since" \
    --argjson page "$PER_PAGE" --arg repo "$repo_url" "$JQ_COMMON"'
    if length != 1 or (.[0] | type != "array" or length >= $page) then "unreadable" else
      [.[0][] | select(.user.login == $owner or .user.login == $bot) | (.body // "") as $b
       | {at: ((.created_at // "") | epoch),
          refusal: (if ($b | startswith("**[CHANGES REQUESTED]**")) then true
                    elif ($b | startswith("**[APPROVED]**")) then false
                    elif ($b | startswith("**[MERGE RÉSERVÉ À PAUL]**"))
                    # Un avis nu ne refuse que s il cite un défaut hors des formules « aucun défaut ».
                    then (($b | split("\n")[0] | contains("sans défaut bloquant") | not)
                          and ($b | gsub("(aucune?|sans|pas de|no|zero|0)( [^ .,;:\n]+){0,2} (défauts?|defects?)"; ""; "i")
                               | gsub("(défauts?|defects?)( [^ .,;:\n]+){0,2} ?: ?(aucune?|néant|none|0)"; ""; "i")
                               | test("défaut|defect"; "i")))
                    else null end)}
       | select(.refusal != null)]
      | last as $v | ($since | epoch) as $push
      | if $v == null or ($v.refusal | not) then "clear"
        elif $v.at != null and $push != null and $v.at < $push then "stale"
        else "blocked" end
    end' "$HTTP_BODY" 2>/dev/null)" || verdict_result=unreadable
  [ -n "$verdict_result" ] || verdict_result=unreadable
}

refuse_pr() {
  jq --arg n "$1" '. + [$n] | unique' "$work_dir/refused.json" >"$work_dir/refused.tmp"
  mv "$work_dir/refused.tmp" "$work_dir/refused.json"
}

# Aucune revue ne doit merger par-dessus ; les checks rouges et les conflits restent corrigés.
# Avec une raison, le ticket la reçoit quand plus rien n'est prévu.
block_review() {
  jq --arg n "$1" --arg r "${2:-}" '.[$n] = $r' "$work_dir/noreview.json" >"$work_dir/noreview.tmp"
  mv "$work_dir/noreview.tmp" "$work_dir/noreview.json"
}

# Les PR prêtes du dépôt principal qui portent un défaut bloquant rejoignent les PR refusées :
# correction (le sélecteur la borne à 3), et aucune revue qui mergerait par-dessus. Lecture des
# commentaires à tour de rôle : chaque PR passe première une fois par cycle, puis les avis récents.
check_blocking_reviews() {
  local number reviewed url request asked
  echo '{}' >"$work_dir/noreview.json"
  echo '[]' >"$work_dir/unread.json"
  load_inbox
  while read -r number reviewed; do
    [ -n "$number" ] || continue
    url="${repo_url%.git}/pull/$number"
    asked=false
    ! live_changes_requested "$url" || asked=true
    note_conflict "$number"
    if [ "$asked" = true ]; then
      request="$(change_request "$url" "${repo_url##*/}" "[CORRIGE PR-$number ")"
      case "$request" in
        foreign) block_review "$number" "demande de changement d un tiers : aucune revue ni correction pour elle, un relecteur humain décide" ;;
        stale) block_review "$number" "demande de changement antérieure à la tête corrigée : au relecteur de revoir, aucune revue d ici là" ;;
        unknown) block_review "$number" ;;
        *) refuse_pr "$number" ;;
      esac
      # Une demande écartée ne masque pas un refus en commentaire de la factory ou de Paul.
      if [ "$reviewed" = true ] && { [ "$request" = foreign ] || [ "$request" = unknown ]; }; then
        comment_verdict "${repo_url##*/}" "$number" "$url"
        [ "$verdict_result" != blocked ] || refuse_pr "$number"
      fi
    elif [ "$reviewed" = true ]; then
      comment_verdict "${repo_url##*/}" "$number" "$url"
      case "$verdict_result" in
        # Une revue finie sur la tête n a rien posté de plus récent : l ancien refus tient.
        blocked | stale) refuse_pr "$number" ;;
        unreadable)
          jq --arg n "$number" '. + [$n]' "$work_dir/unread.json" >"$work_dir/unread.tmp"
          mv "$work_dir/unread.tmp" "$work_dir/unread.json"
          ;;
      esac
    fi
  done < <(jq -r -n --slurpfile tasks "$work_dir/tasks.json" --slurpfile pulls "$work_dir/pulls.json" \
    --slurpfile inbox "$work_dir/inbox.json" --arg owner "$OWNER_LOGIN" --arg bot "$FACTORY_LOGIN" \
    --arg repo "$repo_url" "$JQ_COMMON$JQ_INBOX"'
    ($tasks[0]) as $T
    | [$pulls[0][]
       | select(.draft != true)
       | (.number | tostring) as $n
       | select(any($T[]; is_main and pr_of == $n))
       | ("[REVUE PR-" + $n + " " + ((.head.sha // "") | .[0:8]) + "]") as $name
       | [$T[] | select(is_main and (.title // "") == $name)] as $reviews
       | ($inbox[0] | facts(($repo | sub("\\.git$"; "")) + "/pull/" + $n)) as $f
       | {n: $n, reviewed: (($reviews | length) > 0 and all($reviews[]; idle)),
          recent: any($f.comments[]?; worth_reading and (((.at // "") | epoch) as $at
                      | $at != null and now - $at < 1800))}] as $all
    | ($all | length) as $len
    | $all | to_entries
    | map(.rank = ((.key + $len - ((now / 600 | floor) % ([$len, 1] | max))) % ([$len, 1] | max)))
    | sort_by([(if .rank == 0 then 0 elif .value.recent then 1 else 2 end), .rank])
    | .[].value | .n + " " + (.reviewed | tostring)')
}

# PLT-603 : Optio ne rafraîchit les checks d'une tâche que tant qu'il surveille sa PR ; un
# « failing » ancien lançait des corrections sur une PR verte. L'état est relu par l'API Optio
# (aucun appel anonyme). Écrit l'état des checks seulement pour la même tête, ouverte, sans
# conflit et sans demande de changement ; sinon, ou illisible, rien : les règles habituelles.
live_checks() {
  local number=$1 sha=$2 set_aside=${3:-false}
  live_status "${repo_url%.git}/pull/$number" || return 0
  note_conflict "$number"
  jq -rs --arg sha "$sha" --argjson aside "$set_aside" 'if length == 1 then .[0] | select(.prState == "open"
      and .mergeable == true and .headSha == $sha and ($aside or .reviewStatus != "changes_requested"))
    | .checksStatus // empty else empty end' "$HTTP_BODY" 2>/dev/null || true
}

# D-2026-11-30-05 : un brouillon que Paul a revu (approbation, demande de changement ou revue
# écartée) est à lui. Verdict « owner » : ni correction, ni revue, ni reprise. Illisible : unknown.
owner_review() {
  local number=$1 found
  write_github_headers
  if ! http_request GET "$GITHUB_REPO_API/pulls/$number/reviews?per_page=$PER_PAGE" \
    "$work_dir/github-headers" ||
    ! found="$(jq -rs --arg owner "$OWNER_LOGIN" --argjson page "$PER_PAGE" '
      if length != 1 or (.[0] | type != "array" or length >= $page) then error("partial") else
        any(.[0][]; .user.login == $owner
                    and (.state | IN("APPROVED", "CHANGES_REQUESTED", "DISMISSED"))) end' \
      "$HTTP_BODY" 2>/dev/null)"; then
    scope_result=unknown
  elif [ "$found" = true ]; then
    scope_result=owner
  fi
}

# Seules les PR ouvertes du dépôt principal qui recevraient une correction (checks, conflit
# ou refus de revue), ou dont une revue ou correction a échoué, sont lues : les lectures anonymes de GitHub sont comptées.
check_scope_refusals() {
  echo '{}' >"$work_dir/scope.json"
  local number sha draft live
  jq -n --slurpfile tasks "$work_dir/tasks.json" --slurpfile pulls "$work_dir/pulls.json" \
    --arg repo "$repo_url" "$JQ_COMMON"'review_refused($tasks[0]; $pulls[0])' \
    >"$work_dir/refused.json"
  echo '[]' >"$work_dir/conflicting.json"
  check_blocking_reviews
  while read -r number sha draft; do
    [ -n "$sha" ] || continue
    # Un brouillon n'est jamais dit « vert » : sa revue peut avoir listé des défauts.
    live=""
    # Une PR refusée non plus : la correction de son défaut ne doit pas être retirée.
    if [ "$draft" != true ] &&
      ! jq -e --arg n "$number" 'index($n) != null' "$work_dir/refused.json" >/dev/null; then
      live="$(live_checks "$number" "$sha" "$(jq -r --arg n "$number" \
        '.[$n] // "" | . != ""' "$work_dir/noreview.json")")"
    fi
    if [ "$live" = passing ]; then
      scope_result=green
    else
      scope_verdict "$sha" "$live"
      # Les revues ne sont lues que si le verdict autoriserait une action (quota anonyme).
      case "$draft $scope_result" in
        "true other" | "true cleared") owner_review "$number" ;;
      esac
    fi
    [ "$scope_result" != unknown ] ||
      warn "the checks of pull request #$number could not be read: nothing is created for it"
    jq --arg n "$number" --arg v "$scope_result" '.[$n] = $v' "$work_dir/scope.json" \
      >"$work_dir/scope.tmp"
    mv "$work_dir/scope.tmp" "$work_dir/scope.json"
  done < <(jq -r -n --slurpfile tasks "$work_dir/tasks.json" \
    --slurpfile refused "$work_dir/refused.json" \
    --slurpfile pulls "$work_dir/pulls.json" --arg repo "$repo_url" "$JQ_COMMON"'
    [$refused[0][], ($tasks[0][] | select(is_main)
     | (if ((.prChecksStatus // "") | ascii_downcase) == "failing" or .conflicts == true
        then ((.prNumber // ((.prUrl // "") | split("/") | last)) | tostring) else empty end),
       (select(st == "failed") | (.title // "")
        | match("^\\[(?:REVUE|CORRIGE) PR-([0-9]+)") | .captures[0].string))]
    | unique[] as $n
    | $pulls[0][] | select((.number | tostring) == $n)
    | $n + " " + (.head.sha // "") + " " + (.draft == true | tostring)')
}

# Les reprises d'une revue ou d'une correction d'une PR refusée sont retirées, et le
# ticket de la PR reçoit un seul commentaire.
drop_scope_refusals() {
  jq -n --slurpfile retries "$work_dir/retries.json" --slurpfile scope "$work_dir/scope.json" \
    --slurpfile tasks "$work_dir/tasks.json" --slurpfile refused "$work_dir/refused.json" \
    --slurpfile noreview "$work_dir/noreview.json" --arg repo "$repo_url" "$JQ_COMMON"'
    ($scope[0]) as $S
    | def held: ([(.name // "") | match("^\\[(?:REVUE|CORRIGE) PR-([0-9]+)")] | .[0]) as $m
        | $m != null and ($S[$m.captures[0].string] as $v
                          | $v == "refused" or $v == "pending" or $v == "unknown" or $v == "owner"
                            # PR verte : sa revue reste reprise, jamais sa correction.
                            or ($v == "green" and ((.name // "") | startswith("[CORRIGE ")))
                            # Refus ou demande ouverte : aucune revue reprise qui mergerait par-dessus.
                            or ((($refused[0] | index($m.captures[0].string)) != null
                                 or ($noreview[0] | has($m.captures[0].string)))
                                and ((.name // "") | startswith("[REVUE ")))
                             # D2 : aucune revue reprise tant qu un rôle de la PR est actif.
                             or (((.name // "") | startswith("[REVUE ")) and any($tasks[0][];
                                   (idle | not) and ((.title // "") | test("^\\[(?:REVUE|CORRIGE) PR-"
                                     + $m.captures[0].string + "[ \\]]")))));
    $retries[0]
    | .eligible |= map(select(held | not))
    # Un brouillon déjà signalé ne reçoit pas un second avis pour la même PR.
    | [.blocked[].key] as $have
    | .blocked += ([$tasks[0][]
        | select(is_main)
        | (ident) as $id
        | select($id != null)
        | ((.prNumber // ((.prUrl // "") | split("/") | last)) | tostring) as $n
        | select($S[$n] == "refused")
        | select(($have | index($id + " brouillon #" + $n)) == null)
        | {identifier: $id, key: ($id + " pr-scope-check #" + $n), prUrl: (.prUrl // ""),
           reason: "check pr-scope-check refusé : aucune correction ni revue. Lire le journal du check : chemin réservé, merge réservé à Paul (approuver la tête, puis « Ready for review ») ; sinon ajouter la ligne « Reste : » ou « Taille justifiée : <explication> » à la description (modifier la description de la PR suffit, sans nouveau commit), ou reprendre la PR sur une branche claude/"}]
      | unique_by(.key))' >"$work_dir/retries.tmp"
  mv "$work_dir/retries.tmp" "$work_dir/retries.json"
}

# PLT-603 : une PR passée par une revue (ou refusée) pour laquelle plus rien n'est prévu ne
# reste pas silencieuse : le ticket reçoit un avis, une fois par tête. Rien tant qu'une
# reprise, une correction ou un travail du ticket est attendu.
add_review_blocks() {
  # Reprises illisibles à ce passage : on ignore ce qui est prévu, donc aucun avis.
  [ "$retries_unreadable" = false ] || return 0
  jq -n --slurpfile retries "$work_dir/retries.json" --slurpfile tasks "$work_dir/tasks.json" \
    --slurpfile pulls "$work_dir/pulls.json" --slurpfile scope "$work_dir/scope.json" \
    --slurpfile refused "$work_dir/refused.json" --slurpfile noreview "$work_dir/noreview.json" \
    --slurpfile unread "$work_dir/unread.json" --slurpfile conflicting "$work_dir/conflicting.json" \
    --arg repo "$repo_url" --arg no_pr "$NO_PR_PATTERN" "$JQ_COMMON"'
    ($tasks[0]) as $T
    | $retries[0]
    | .pending as $pending
    | .blocked += ([$pulls[0][]
        | . as $p
        | (.number | tostring) as $n
        | ((.head.sha // "") | .[0:8]) as $sha
        | select($sha != "")
        | (($refused[0] | index($n)) != null) as $refusal
        | [$T[] | select(is_main and ((.title // "") | test("^\\[REVUE PR-" + $n + "[ \\]]")))] as $reviews
        | $noreview[0][$n] as $hold
        | select($refusal or $hold != null or ($reviews | length) > 0)
        # Commentaires pas lus à ce passage : on ne sait pas si un refus attend.
        | select(($unread[0] | index($n)) == null)
        | [$reviews[] | select(.title == "[REVUE PR-" + $n + " " + $sha + "]")] as $head
        | [$T[] | fixes_of($n)] as $fix
        | select(all(($head + $fix)[]; .title as $t | ($pending | index($t)) == null))
        | select(all($head[]; idle))
        | [$T[] | select(is_main and ident != null and pr_of == $n)] as $own
        | select(($own | length) > 0)
        | ($own[0] | ident) as $id
        | select(any($T[]; (idle | not) and (ident == $id
                 or ((.title // "") | startswith("[CORRIGE PR-" + $n + " ")))) | not)
        | ($scope[0][$n] // "") as $v
        | select($v != "refused" and $v != "pending" and $v != "unknown" and $v != "owner")
        # Checks rouges ou conflit : la correction suit ses propres règles.
        | (($conflicting[0] | index($n)) != null) as $conflict
        | (($conflict | not) and ($v == "green" or $v == "cleared" or all($own[]; .conflicts != true
             and ((.prChecksStatus // "") | ascii_downcase) != "failing"))) as $quiet
        | (if $hold == "" then empty
           elif $hold != null and $quiet then $hold
           elif $hold != null then empty
           elif any($fix[]; st == "needs_attention" and ((.errorMessage // "") | test($no_pr) | not))
           then "correction en attente d une intervention : aucune autre ne sera lancée"
           elif ($refusal or $p.draft == true) and ($fix | length) >= 3
           then "refus de revue non levé après 3 corrections"
           elif $conflict and ($fix | length) >= 3
           then "conflit non levé après 3 corrections"
           elif $refusal then empty
           elif $p.draft == true then
             (if ($head | length) == 0 and $quiet
              then "PR laissée en brouillon après une revue, tête changée : ni revue ni correction prévue"
              else empty end)
           elif ($head | length) > 0 and $quiet
           then "revue terminée sur la tête actuelle sans merge (budget épuisé, merge refusé ou revue interrompue) : pas de nouvelle revue sur cette tête"
           else empty end) as $reason
        # Un avis d une autre nature ne masque pas celui-ci sur la même tête.
        | {identifier: $id, key: ($id + " revue #" + $n + " " + $sha
             + (if $hold != null then " sans revue" else "" end)), prUrl: ($own[0].prUrl // ""),
           reason: $reason}]
      | unique_by(.key))' >"$work_dir/retries.tmp"
  mv "$work_dir/retries.tmp" "$work_dir/retries.json"
}

# --- PR d'autres dépôts restées ouvertes (PLT-560) ------------------------------

# Fonctions jq communes aux reprises et aux clôtures.
# shellcheck disable=SC2016
readonly JQ_COMMON='
def norm: (ascii_downcase | sub("/+$"; "") | sub("\\.git$"; "") | sub("/+$"; ""));
def is_main: ((.repoUrl // "") | norm) as $u | ($u == "" or $u == ($repo | norm));
def st: ((.state // "") | ascii_downcase);
def idle: (st as $s | $s == "completed" or $s == "cancelled" or $s == "canceled"
           or $s == "failed" or $s == "pr_opened" or $s == "needs_attention");
def epoch: (try (sub("\\.[0-9]+"; "") | fromdateiso8601) catch null);
def pr_of: (.prNumber // ((.prUrl // "") | split("/") | last)) | tostring;
def fixes_of($n): select(is_main and ((.title // "") | startswith("[CORRIGE PR-" + $n + " ")));
# Numéros des PR du dépôt principal refusées par leur revue : brouillon et revue finie sur la
# tête actuelle (la revue met en brouillon la PR qu elle refuse). Tant que la tête ne change
# pas, chaque correction finie sans résultat en appelle une autre, 3 au plus.
def review_refused($T; $P):
  [$P[] | select(.draft == true) | (.number | tostring) as $n
   | ((.head.sha // "") | .[0:8]) as $sha | select($sha != "")
   | select(any($T[]; is_main and idle and (.title // "") == "[REVUE PR-" + $n + " " + $sha + "]"))
   | [$T[] | fixes_of($n)] as $fix
   | select(($fix | length) < 3 and all($fix[]; idle))
   | $n];
def ident: ([(.title // "") | match("^\\[([A-Za-z][A-Za-z0-9]*-[0-9]+)\\]")] | .[0])
  | if . == null then null else .captures[0].string end;
def tagged($id): ((. // "") | test("[\\(\\[]" + $id + "[\\)\\]]"; "i"));
# Filtre Linear pour des identifiants (« PLT-1 ») : « and » croise équipe et numéro ;
# en clés voisines dans un élément de « or », Linear rend aussi des tickets non demandés.
def issue_filter: map(split("-")) | group_by(.[0])
  | {"or": map({"and": [{team: {key: {eq: .[0][0]}}}, {number: {in: map(.[1] | tonumber)}}]})};
'

# Une PR ouverte appartient à une tâche de ticket quand c'est sa PR, ou quand une
# tâche qui n'a rien enregistré a un titre de PR portant son ticket et une PR
# créée pendant son exécution. Rien d'autre n'est repris.
build_resume_candidates() {
  local jq_program
  IFS= read -r -d '' jq_program <<'JQ' || true
($tasks[0]) as $T
| ($prs[0] | map(. + {repoKey: (.repoUrl | norm)})) as $P
| ([$T[]
    | select((is_main | not) and idle and st != "cancelled" and st != "canceled")
    | . as $t
    | (ident) as $id
    | select($id != null)
    | select(any($T[]; ident == $id and (idle | not)) | not)
    | $P[]
    | . as $p
    | select($p.repoKey == (($t.repoUrl // "") | norm))
    | select((($t.prUrl // "") | norm) == ($p.url | norm)
             or ((($t.prUrl // "") == "") and ($t | st == "needs_attention" or st == "failed")
                 and ($p.title | tagged($id))
                 and (($p.createdAt | epoch) as $c
                      | ($t.createdAt // "" | epoch) as $from
                      | (($t.completedAt // $t.updatedAt // "") | epoch) as $to
                      | $c != null and $from != null and $c >= $from - 120
                        and ($to == null or $c <= $to + 600))))
    | {task: ($t.title // ""), identifier: $id, repoUrl: $t.repoUrl,
       repo: ($p.repoKey | split("/") | last), prNumber: $p.number, prUrl: $p.url,
       draft: $p.draft, sha8: ($p.sha | .[0:8]), createdAt: $p.createdAt,
       native: (($t.autoResume // false) == true),
       reserved: $p.reserved}]
   ) as $matched
| ($matched | group_by(.prUrl) | map(.[0])) as $unique
| [$unique[]
   | . as $c
   | ("[REPRISE " + $c.repo + "#" + ($c.prNumber | tostring) + " ") as $prefix
   | ([$T[] | select(((.title // "") | startswith($prefix))
                     and ((.repoUrl // "") | norm) == ($c.repoUrl | norm))]) as $done
   | ([$done[] | select((.title // "") | startswith($prefix + $c.sha8 + " "))]) as $same
   | $c + {name: ($prefix + $c.sha8 + " " + (($done | length) + 1 | tostring) + "]"),
           key: ($c.repo + "#" + ($c.prNumber | tostring) + " " + $c.sha8)}
   | . + (if any($done[]; idle | not) then {skip: "reprise de PR en cours"}
          elif any($same[]; (.errorMessage // "") | test($turns)) then
            {skip: $turns_reason, blocked: true}
          elif any($same[]; st != "failed") then
            {skip: "PR laissée ouverte après une reprise sur cette tête", blocked: true,
             # D4 : la base peut avancer après la reprise ; un conflit est alors repris.
             # Jamais un brouillon : il peut être au propriétaire (D-2026-11-30-05).
             conflictRetry: (($c.draft != true) and ($done | length) < $max and all($same[];
               ((.completedAt // .updatedAt // "") | epoch) as $f | $f != null and (now - $f) >= $delay))}
          elif ($done | length) >= $max then
            {skip: ("reprises de PR au plafond : " + ($max | tostring)), blocked: true}
          elif any($same[]; ((.completedAt // .updatedAt // "") | epoch) as $f
                            | $f != null and (now - $f) < $delay) then
            {skip: "reprise de PR en attente : échec récent"}
          else {skip: null} end)
   # Un brouillon n est repris que sur une demande de changement (plan_resumes).
   | . + (if .draft and .skip == null then {skip: "PR en brouillon", blocked: true} else {} end)] as $all
| {matched: ($matched | map(.task) | unique), candidates: $all}
JQ
  jq -n --slurpfile tasks "$work_dir/tasks.json" \
    --slurpfile prs "$work_dir/open-prs.json" \
    --arg repo "$repo_url" --argjson max "$MAX_RESUMES" --argjson delay "$LIMIT_RETRY_DELAY" \
    --arg turns "$TURNS_ERROR_PATTERN" --arg turns_reason "$TURNS_REASON" \
    "$JQ_COMMON$jq_program" >"$work_dir/resume-candidates.json"
}

# La CI est relue pour chaque PR candidate : des checks en attente interdisent
# la reprise (le passage suivant reviendra). Une PR d'un dépôt sans merge, ou dont
# la description réserve le merge à Paul, n'est reprise que pour corriger la CI ou
# un conflit ou une demande de changement ; sinon, verte, elle attend le merge d'un
# humain et son ticket est prévenu une seule fois.
# Brouillon d'un autre dépôt : repris si un relecteur autre que Paul demande un changement
# (D-2026-11-30-05 : un brouillon que Paul a revu est à lui). Sur un dépôt public, seule la
# factory le peut. Auteurs illisibles : rien.
draft_changes_requested() {
  local url=$1 repo=$2 public=false
  live_changes_requested "$url" || return 1
  load_inbox
  ! is_public_repo "$repo" || public=true
  jq -e --arg url "$url" --arg public "$public" --arg owner "$OWNER_LOGIN" --arg bot "$FACTORY_LOGIN" \
    "$JQ_INBOX"'[facts($url).reviews[]?]
      | any(.[]; .state == "changes_requested" and ($public != "true" or trusted))
        and all(.[]; (.author // "" | lc) != ($owner | lc) or .state == "commented")' \
    "$work_dir/inbox.json" >/dev/null || return 1
  [ "$(change_request "$url" "$repo" "$3")" = trusted ]
}

# PLT-659 : verdict des checks rouges d'une tête de PR d'un autre dépôt, dans gate_result :
#   real        un check rouge n'est pas une porte d'approbation de Paul, ou aucun check-run rouge
#               (statut de commit) : échec imputable à la PR ;
#   owner-gate  seuls des checks de OWNER_GATE_CHECKS sont rouges (approbation de Paul absente,
#               chemin réservé) : la PR attend Paul ;
#   unread      lecture impossible (dépôt privé sans jeton de lecture, réponse partielle).
# Lu sur GitHub : avec TRIAGE_GITHUB_READ_TOKEN s'il est valide, sinon sans jeton pour un dépôt public.
owner_gate_verdict() {
  local repo=$1 sha=$2 headers
  gate_result=unread
  [[ "$sha" =~ ^[0-9a-f]{7,40}$ ]] || return 0
  if read_github_token; then
    headers="$work_dir/github-read-headers"
  elif is_public_repo "$repo"; then
    write_github_headers
    headers="$work_dir/github-headers"
  else
    return 0
  fi
  http_request GET "https://api.github.com/repos/smadjapaul/$repo/commits/$sha/check-runs?per_page=$PER_PAGE" \
    "$headers" || return 0
  gate_result="$(jq -r --argjson gates "$OWNER_GATE_CHECKS" --argjson advisory "$ADVISORY_CHECKS" '
    def red: .conclusion as $c
      | ["failure", "timed_out", "cancelled", "action_required", "startup_failure", "stale"] | index($c) != null;
    if (.check_runs | type) != "array" or .total_count > (.check_runs | length) then "unread"
    else .check_runs as $all
      | [$all[] | . as $r | select(red)
         # Un passage annulé puis rejoué sous le même nom ne compte pas.
         | select((.conclusion == "cancelled" and any($all[]; .name == $r.name and .id > $r.id)) | not)
         | select(($advisory | index($r.name)) == null)
         | .name] as $red
      # Optio dit « failing » sans check-run rouge (statut de commit) : échec non attribué à Paul.
      | if ($red | length) == 0 then "real"
        elif all($red[]; . as $n | $gates | index($n) != null) then "owner-gate"
        else "real" end
    end' "$HTTP_BODY" 2>/dev/null)" || gate_result=unread
  [ -n "$gate_result" ] || gate_result=unread
}

plan_resumes() {
  if ! build_resume_candidates; then
    warn "the pull requests to resume could not be listed"
    errors=$((errors + 1))
    return 1
  fi
  : >"$work_dir/resumes.ndjson"
  : >"$work_dir/resume-skips.ndjson"
  : >"$work_dir/resume-ready.ndjson"
  local entry reason state repo changes verdict url number prefix
  while IFS= read -r entry; do
    [ -n "$entry" ] || continue
    repo="$(jq -r '.repo // ""' <<<"$entry")"
    reason="$(jq -r '.skip // ""' <<<"$entry")"
    url="$(jq -r '.prUrl' <<<"$entry")"
    number="$(jq -r '.prNumber' <<<"$entry")"
    prefix="[REPRISE $repo#$number "
    if [ "$(jq -r '.conflictRetry // false' <<<"$entry")" = true ] && live_status "$url" &&
      jq -es 'length == 1 and (.[0] | .prState == "open" and .mergeable == false)' \
        "$HTTP_BODY" >/dev/null 2>&1; then
      reason=""
      entry="$(jq -c 'del(.skip, .blocked)' <<<"$entry")"
    fi
    if [ "$reason" = "PR en brouillon" ] && draft_changes_requested "$url" "$repo" "$prefix"; then
      reason=""
    fi
    if [ -z "$reason" ]; then
      if ! pr_status "$(jq -r '.prUrl' <<<"$entry")"; then
        reason="état de la PR illisible"
      else
        state="$(jq -r --argjson entry "$entry" --argjson wait "$NO_CHECKS_DELAY" '
          (try ($entry.createdAt | sub("\\.[0-9]+"; "") | fromdateiso8601) catch null) as $c
          | if .prState != "open" then "closed"
            elif .mergeable == false then "conflict"
            elif .checksStatus == "pending" then "pending"
            elif .checksStatus == "failing" then "failing"
            elif .checksStatus == "none" and $c != null and (now - $c) < $wait then
              "waiting"
            elif .checksStatus == "passing" then "green"
            else "no-ci" end' "$work_dir/pr-status.json")"
        # PLT-659 : une PR réservée à Paul dont un check est rouge n'est reprise que si un check
        # autre qu'une porte d'approbation de Paul échoue. Checks illisibles : aucune reprise.
        if [ "$state" = failing ] && [ "$(jq -r '.reserved' <<<"$entry")" = true ]; then
          owner_gate_verdict "$repo" "$(jq -r '.headSha // ""' "$work_dir/pr-status.json")"
          case "$gate_result" in
            real) ;;
            *)
              jq -c --arg ci "$gate_result" '. + {ci: $ci, comments: ""}' <<<"$entry" \
                >>"$work_dir/resume-ready.ndjson"
              continue
              ;;
          esac
        fi
        # PLT-773 : autoResume est une réservation de reprise détenue par Optio. Ne jamais
        # reprendre ici une tâche déjà marquée native, y compris après activation du coupe-circuit.
        # Le coupe-circuit interdit les nouvelles réservations ; il ne transfère pas les anciennes.
        # Une PR verte garde son flux de dispatch (PLT-639).
        if [ "$(jq -r '.native // false' <<<"$entry")" = true ] &&
          { [ "$state" = conflict ] || [ "$state" = failing ] ||
            [ "$(jq -r '.reviewStatus // empty' "$work_dir/pr-status.json")" = changes_requested ]; }; then
          jq -c --arg reason "$NATIVE_RESUME_REASON" '. + {skip: $reason}' <<<"$entry" \
            >>"$work_dir/resume-skips.ndjson"
          continue
        fi
        case "$state" in
          closed) reason="PR fermée ou mergée";;
          conflict | failing) reason="";;
          pending) reason="CI en cours";;
          waiting) reason="aucun check encore publié";;
          green | no-ci)
            # Dépôt sans merge ou merge réservé : la PR n'est jamais reprise pour être mergée.
            # Elle attend le merge d'un humain, prévenu sur le ticket. Une demande de
            # changement est un défaut à corriger : la reprise reste, checks verts compris.
            changes="$(jq -r '.reviewStatus // ""' "$work_dir/pr-status.json")"
            verdict=""
            if [ "$changes" = changes_requested ]; then
              case "$(change_request "$url" "$repo" "$prefix")" in
                foreign) verdict=foreign ;;
                stale) verdict=stale-request ;;
                unknown) reason="auteurs de la demande de changement illisibles" ;;
              esac
            # PLT-639 : une PR verte d'un dépôt à classe faible risque est reprise une fois par
            # tête ; la reprise merge seulement si toute la PR est faible risque, sinon elle
            # écrit « Merge réservé à Paul » et la PR n'est plus reprise.
            elif [ "$(jq -r '.reserved' <<<"$entry")" = true ] ||
              { is_no_merge_repo "$repo" && ! is_low_risk_repo "$repo"; }; then
              verdict=unreadable
              if is_public_repo "$repo"; then
                comment_verdict "$repo" "$number" "$url"
                verdict=$verdict_result
                # Lisible mais pas lu : ni reprise, ni avis avant de savoir.
                if [ "$verdict" = unreadable ]; then
                  reason="commentaires de la PR pas lus à ce passage"
                  verdict=""
                fi
              fi
              [ "$verdict" != blocked ] || verdict=""
            fi
            if [ -n "$verdict" ]; then
              jq -c --arg state "$state" --arg verdict "$verdict" \
                '. + {ci: $state, comments: $verdict}' <<<"$entry" >>"$work_dir/resume-ready.ndjson"
              continue
            fi
            ;;
        esac
      fi
    fi
    if [ -z "$reason" ]; then
      printf '%s\n' "$entry" >>"$work_dir/resumes.ndjson"
    else
      jq -c --arg reason "$reason" '. + {skip: $reason}' <<<"$entry" >>"$work_dir/resume-skips.ndjson"
    fi
  # Chaque candidat passe premier à son tour : la lecture réservée ne s'arrête pas aux mêmes.
  done < <(jq -c '.candidates | (length) as $len
    | if $len == 0 then empty else ((now / 600 | floor) % $len) as $at | (.[$at:] + .[:$at])[] end' \
    "$work_dir/resume-candidates.json")
  jq -n --slurpfile eligible "$work_dir/resumes.ndjson" \
    --slurpfile skips "$work_dir/resume-skips.ndjson" \
    --slurpfile ready "$work_dir/resume-ready.ndjson" \
    --slurpfile found "$work_dir/resume-candidates.json" '
    {matched: $found[0].matched,
     eligible: ($eligible | sort_by(.prUrl)),
     skipped: ($skips | map({id: .key, reason: .skip})),
     ready: ($ready | sort_by(.prUrl)),
     blocked: ($skips | map(select(.blocked == true)
               | {identifier, key, prUrl, reason: .skip}))}' >"$work_dir/resumes.json"
}

# --- reprises -----------------------------------------------------------------

# Les tâches en échec qui peuvent être reprises : une tâche de ticket sans PR
# (tous dépôts), ou une revue ou correction du dépôt principal arrêtée par la
# limite du forfait et encore utile (PR ouverte, même tête pour une revue).
build_retry_candidates() {
  local jq_program
  IFS= read -r -d '' jq_program <<'JQ' || true
def norm: (ascii_downcase | sub("/+$"; "") | sub("\\.git$"; "") | sub("/+$"; ""));
def is_main: ((.repoUrl // "") | norm) as $u | ($u == "" or $u == ($repo | norm));
def st: ((.state // "") | ascii_downcase);
def has_pr:
  (((.prUrl // "") | tostring) != "")
  or (((.prNumber // null) | tostring) as $n | $n != "null" and $n != "" and $n != "0");
# PLT-750 : le verdict de quota est celui calculé à la lecture (quotaFailure).
def limit_hit: (.quotaFailure // false);
def infra_hit: ((.errorMessage // "") | tostring | test($infra_pattern; "i"));
def turns_hit: ((.errorMessage // "") | tostring | test($turns_pattern));
def parts($re): ([(.title // "") | match($re)] | .[0] // null)
  | if . == null then null else [.captures[] | .string] end;
def open_pr($n): ([$pulls[0][] | select((.number | tostring) == $n)] | .[0]) // null;
def candidate($kind; $pr; $sha):
  (.completedAt // .updatedAt // "") as $failed
  | (.errorMessage // "" | tostring) as $message
  | (if ($message | test("weekly limit"; "i")) then weekly_reset_epoch($message; $failed) else null end) as $reset
  | {id: (.id | tostring), name: (.title // ""), kind: $kind, prNumber: $pr, sha8: $sha,
   agentType: (.agentType // ""),
   repo: ((.repoUrl // "") | norm | split("/") | last),
   limit: limit_hit, infra: ((limit_hit | not) and infra_hit), turns: turns_hit,
   limitRetryDelay: (if ($message | test("weekly limit"; "i"))
                     then (if $reset == null then $weekly_unknown_delay
                           else [($reset - (try ($failed | sub("\\.[0-9]+"; "") | fromdateiso8601) catch 0)), 0] | max end)
                     else null end),
   weeklyResetKnown: ($reset != null),
   weeklyResetAt: $reset,
   failedAt: $failed,
   retryCount: ((.retryCount // 0)
                | if type == "number" then . else (try tonumber catch 0) end)};

($tasks[0]) as $T
| ([$T[]
    | select(st == "failed" and is_main and (limit_hit or infra_hit))
    | . as $t
    | (parts("^\\[REVUE PR-([0-9]+)(?: ([0-9A-Fa-f]+))?\\]")) as $m
    | select($m != null)
    | (open_pr($m[0])) as $p
    | select($p != null)
    | (($p.head.sha // "") | .[0:8]) as $head
    | select(($m[1] // "") == "" or $m[1] == $head)
    | candidate("review"; ($m[0] | tonumber); ($m[1] // ""))]
   | group_by(.prNumber) | map(.[0])) as $reviews
| ([$T[]
    | select(is_main)
    | . as $t
    | (parts("^\\[CORRIGE PR-([0-9]+) ([0-9]+)\\]")) as $m
    | select($m != null)
    | {pr: ($m[0] | tonumber), k: ($m[1] | tonumber), task: $t}]) as $corrections
| ([$corrections[]
    | . as $c
    | select(($c.task | st) == "failed" and ($c.task | limit_hit or infra_hit))
    | select(open_pr($c.pr | tostring) != null)
    # La correction la plus récente seulement, et aucune autre en cours.
    | select(all($corrections[]; .pr != $c.pr or .k <= $c.k))
    | select(all($corrections[];
                 .pr != $c.pr or ((.task | st) as $s
                 | $s == "failed" or $s == "completed" or $s == "cancelled" or $s == "canceled")))
    # La PR doit encore avoir besoin d'une correction : checks, conflit, ou (PLT-603)
    # brouillon passé par une revue, même avec des checks verts.
    | select(any($T[];
                 is_main and ((.prNumber // 0) | tostring) == ($c.pr | tostring)
                 and (((.prChecksStatus // "") | ascii_downcase) as $k
                      | $k == "failing" or $k == "conflicts" or (.conflicts // false) == true))
             or (open_pr($c.pr | tostring).draft == true
                 and any($T[]; is_main and ((.title // "")
                       | test("^\\[REVUE PR-" + ($c.pr | tostring) + "[ \\]]")))))
    | $c.task | candidate("fix"; $c.pr; "")]) as $fixes
| ([$T[]
    | select((.title // "") | test("^\\[[A-Za-z][A-Za-z0-9]*-[0-9]+\\]"))
    | select(st == "failed")
    | select(has_pr | not)
    # Une PR ouverte trouvée pour la tâche : c'est la PR qui est reprise.
    | select((.title // "") as $n | ($resumes[0].matched | index($n)) == null)
    | candidate("ticket"; null; "")]) as $tickets
| $reviews + $fixes + $tickets
JQ
  jq -c -n --slurpfile tasks "$work_dir/tasks.json" \
    --slurpfile pulls "$work_dir/pulls.json" \
    --slurpfile resumes "$work_dir/resumes.json" \
    --arg repo "$repo_url" \
    --argjson weekly_unknown_delay "$WEEKLY_LIMIT_UNKNOWN_DELAY" \
    --arg infra_pattern "$INFRA_ERROR_PATTERN" \
    --arg turns_pattern "$TURNS_ERROR_PATTERN" \
    "$JQ_WEEKLY_RESET$jq_program" >"$work_dir/candidates.json"
}

# Une tâche de ticket n'est reprise que si son ticket peut encore être travaillé : un
# échec ancien reste dans Optio après que le ticket est fini, en revue, retiré de la
# factory ou bloqué. L'état est lu ici, par lots de 50 tickets au plus.
# shellcheck disable=SC2016
linear_retry_query='query OptioRetry($filter: IssueFilter!) {
  issues(filter: $filter, first: 50, includeArchived: true) {
    nodes {
      identifier
      archivedAt
      state { type name }
      labels { nodes { name } }
      assignee { id }
      relations(first: 50) { nodes { type relatedIssue { identifier state { type name } } } }
      inverseRelations(first: 50) { nodes { type issue { identifier state { type name } } } }
    }
  }
}'

# Écrit retry-tickets.json : les tickets lus. Un lot illisible n'ajoute rien, et ses
# tâches ne sont pas reprises à ce passage. D'une réponse, seuls les tickets demandés
# par son lot sont gardés.
fetch_retry_tickets() {
  echo '[]' >"$work_dir/retry-tickets.json"
  jq -c "$JQ_COMMON"'[.[] | select(.kind == "ticket")
          | .name | match("^\\[([A-Za-z][A-Za-z0-9]*-[0-9]+)\\]") | .captures[0].string
          | ascii_upcase]
         | unique | . as $all | range(0; length; 50) as $i | $all[$i:$i + 50]
         | {ids: ., filter: issue_filter}' \
    --arg repo "$repo_url" "$work_dir/candidates.json" >"$work_dir/retry-batches.ndjson" || return 1
  local batch
  while IFS= read -r batch; do
    [ -n "$batch" ] || continue
    jq --arg q "$linear_retry_query" '{query: $q, variables: {filter: .filter}}' \
      <<<"$batch" >"$work_dir/retry-request.json"
    linear_send "$work_dir/retry-request.json" || continue
    jq --slurpfile old "$work_dir/retry-tickets.json" --argjson batch "$batch" \
      '$old[0] + [(.data.issues.nodes // [])[]
                  | select(.identifier as $id | $batch.ids | index($id))]' \
      "$HTTP_BODY" >"$work_dir/retry-tickets.tmp" || return 1
    mv "$work_dir/retry-tickets.tmp" "$work_dir/retry-tickets.json"
  done <"$work_dir/retry-batches.ndjson"
}

# Ajoute « ticket » à chaque candidat : la raison de ne pas le reprendre, ou null.
# La requête inclut les archivés afin de distinguer leur état terminal d'une ligne absente.
# Jamais de reprise si le ticket est assigné, en attente (label) ou bloqué. Une tâche
# de code exige wip:optio et un état à faire ou « In Progress » ; une vérification
# exige un état à faire, sans label wip:.
mark_retry_tickets() {
  jq --slurpfile tickets "$work_dir/retry-tickets.json" --arg suffix "$VERIFY_SUFFIX" '
    def lc: ascii_downcase;
    def finished: . == "completed" or . == "canceled" or . == "cancelled" or . == "duplicate";
    map(. as $c
      | if .kind != "ticket" then . + {ticket: null} else
          ($c.name | match("^\\[([A-Za-z][A-Za-z0-9]*-[0-9]+)\\]") | .captures[0].string
           | ascii_upcase) as $id
          | ($c.name | startswith(($c.name | split("]")[0]) + "]" + $suffix)) as $verify
          | ([$tickets[0][] | select(.identifier == $id)] | .[0]) as $t
          | . + {ticket:
              (if $t == null then "ticket absent du résultat Linear"
               elif $t.archivedAt != null then "ticket Linear archivé"
               else
                 (($t.state.type // "") | lc) as $type
                 | ($t.state.name // "") as $name
                 | ([($t.labels.nodes // [])[] | (.name // "") | lc]) as $labels
                 | ([($t.relations.nodes // [])[] | select((.type // "") | lc | . == "blockedby" or . == "blocked_by")
                     | .relatedIssue]
                    + [($t.inverseRelations.nodes // [])[] | select((.type // "") | lc == "blocks") | .issue]
                    | map(select(. != null and ((.state.type // "") | lc | finished | not)) | .identifier)
                    | unique) as $open
                 | if ($type == "backlog" or $type == "unstarted"
                       or ($type == "started" and $name == "In Progress" and ($verify | not))) | not
                   then "ticket Linear " + $name
                   elif $t.assignee != null then "ticket Linear assigné"
                   elif any($labels[]; . == "needs-operator" or . == "différé" or startswith("attend:"))
                   then "ticket Linear en attente (label)"
                   elif ($open | length) > 0 then "ticket Linear bloqué par " + ($open | join(", "))
                   elif $verify then
                     (if any($labels[]; startswith("wip:")) then "ticket Linear réservé (label wip:)" else null end)
                   elif ($labels | index("wip:optio")) == null then "ticket Linear sans le label wip:optio"
                   else null end
               end)}
        end)' <"$work_dir/candidates.json" >"$work_dir/candidates.tmp" || return 1
  mv "$work_dir/candidates.tmp" "$work_dir/candidates.json"
}

# Le nombre de reprises vient de l'historique de la tâche : Optio v0.26.4
# n'incrémente pas retryCount quand une tâche de dépôt est reprise par l'API.
# Sans historique lisible, la tâche n'est pas reprise.
plan_retries() {
  if ! build_retry_candidates; then
    warn "the retry candidates could not be listed"
    errors=$((errors + 1))
    return 1
  fi
  if ! fetch_retry_tickets || ! mark_retry_tickets; then
    warn "the tickets of the failed tasks could not be checked: nothing is retried"
    errors=$((errors + 1))
    retries_unreadable=true
    echo '[]' >"$work_dir/candidates.json"
  fi
  : >"$work_dir/retries.ndjson"
  local entry id count
  while IFS= read -r entry; do
    [ -n "$entry" ] || continue
    id="$(jq -r '.id' <<<"$entry")"
    count=-1
    # PLT-681 : une tâche Pi suit les mêmes plafonds qu'une tâche Claude Code.
    # Un ticket qui ne peut plus être travaillé : son historique n'est pas lu.
    if [ "$(jq -r '.ticket // ""' <<<"$entry")" = "" ]; then
      if ! http_request GET "$api_url/api/tasks/$id/events" "$work_dir/optio-headers"; then
        api_error "Optio" "$HTTP_ERROR"
      elif ! jq -e '(.events? | type) == "array"' "$HTTP_BODY" >/dev/null 2>&1; then
        api_error "Optio" "the task history has an unexpected shape"
      else
        count="$(jq '[.events[] | select(.trigger == "user_retry")] | length' "$HTTP_BODY")"
      fi
    fi
    jq -c --argjson events "$count" '. + {events: $events}' <<<"$entry" >>"$work_dir/retries.ndjson"
  done < <(jq -c '.[]' "$work_dir/candidates.json")

  # eligible : reprise possible ; skipped : écartée avec sa raison ;
  # pending : sous le plafond (une correction en attente bloque la suivante).
  jq -s -c --argjson max "$MAX_RETRIES" --argjson limit_max "$MAX_LIMIT_RETRIES" \
    --argjson delay "$LIMIT_RETRY_DELAY" --argjson infra_max "$MAX_INFRA_RETRIES" \
    --argjson infra_delay "$INFRA_RETRY_DELAY" --arg turns_reason "$TURNS_REASON" \
    --argjson pi_admit "$pi_admit_json" --arg noretry_reason "$NO_RETRY_REASON" '
    def age: (try (now - (sub("\\.[0-9]+"; "") | fromdateiso8601)) catch null);
    map(((.repo // "") | ascii_downcase) as $r
        | . + {noretry: (.kind == "ticket" and .agentType != "pi"
                         and ($pi_admit | index($r)) != null)}
        | . + {count: ([.retryCount, .events] | max)}
        | . + {ceiling: (if .limit then $limit_max elif .infra then $infra_max else $max end),
               wait: (if .limit then (.limitRetryDelay // $delay) elif .infra then $infra_delay else 0 end)}
        | (.failedAt | age) as $age
        | . + {skip:
            (if .ticket != null then .ticket + " : pas de reprise"
             elif .noretry then $noretry_reason
             elif .turns and .count >= 1 then $turns_reason
             elif .events < 0 then "historique des reprises illisible"
             elif .count >= .ceiling then
               "reprise au plafond : " + (.count | tostring) + " reprises déjà faites"
             elif .wait > 0 and $age != null and $age < .wait then
               "reprise en attente : "
               + (if .limit then "limite du forfait" else "panne de pod" end)
               + (if .weeklyResetKnown then
                    ", avant le reset réel dans " + ((.wait / 3600) | ceil | tostring) + " h"
                  elif .limitRetryDelay != null then
                    ", date de reset illisible : attente conservatrice de 7 jours"
                  else ", échec de moins de " + ((.wait / 60) | floor | tostring) + " min" end)
             else null end)})
    | {eligible: map(select(.skip == null)),
       skipped: map(select(.skip != null) | {id: .name, reason: .skip}),
       pending: map(select(.ticket == null and ((.turns and .count >= 1) | not) and (.noretry | not) and (.events < 0 or .count < .ceiling))
                    | .name),
       blocked: map(select(.kind == "ticket" and .ticket == null and (.noretry or (.turns and .count >= 1) or (.events >= 0 and .count >= .ceiling)))
                    | ([.name | match("^\\[([A-Za-z][A-Za-z0-9]*-[0-9]+)\\]")] | .[0].captures[0].string) as $i
                    | {identifier: $i, key: ($i + " " + .id), prUrl: "",
                       reason: (if .noretry then $noretry_reason elif .turns and .count >= 1 then $turns_reason
                                else "tâche Optio en échec, " + (.count | tostring) + " reprises déjà faites"
                                end)})}
  ' "$work_dir/retries.ndjson" >"$work_dir/retries.json"
  add_draft_blocks
}

# PLT-603 : l'agent ouvre sa PR en brouillon dès le premier commit. Une PR de kube-ops
# encore en brouillon quand plus aucun travail du ticket n'est actif est inachevée : le
# ticket reçoit un commentaire, une fois. Une PR remise en brouillon par une revue a déjà
# son motif en commentaire : elle est ignorée. Les autres dépôts passent par les reprises.
add_draft_blocks() {
  jq -c -n --slurpfile retries "$work_dir/retries.json" --slurpfile tasks "$work_dir/tasks.json" \
    --slurpfile pulls "$work_dir/pulls.json" --arg repo "$repo_url" "$JQ_COMMON"'
    ($tasks[0]) as $T
    | $retries[0]
    | .blocked += ([$T[]
        | select(is_main and idle and st != "cancelled" and st != "canceled")
        | (ident) as $id
        | select($id != null)
        | select(any($T[]; ident == $id and (idle | not)) | not)
        | ((.prNumber // 0) | tostring) as $n
        | select(any($pulls[0][]; (.number | tostring) == $n and .draft == true))
        | select(any($T[]; (.title // "") | test("^\\[REVUE PR-" + $n + "[ \\]]")) | not)
        | {identifier: $id, key: ($id + " brouillon #" + $n), prUrl: (.prUrl // ""),
           reason: "PR laissée en brouillon par la tâche : travail inachevé (voir « Reste à faire ») ou merge réservé à Paul (voir la ligne « Merge réservé à Paul » de la PR et le journal du check pr-scope-check)"}]
      | unique_by(.key))' >"$work_dir/retries.tmp"
  mv "$work_dir/retries.tmp" "$work_dir/retries.json"
}

# PLT-651 : les tâches figées. Seul l'état « running » d'une tâche du cluster est jugé, sur
# lastActivityAt ; jamais l'âge. Date absente, illisible ou future : la tâche garde sa place.
# Une tâche pending, queued, provisioning ou d'état inconnu n'est jamais figée. La même règle
# est appliquée par scripts/optio/select-actions.sh.
find_stale_tasks() {
  jq --argjson idle_seconds "$((STALE_IDLE_HOURS * 3600))" --arg repo "$repo_url" "$JQ_COMMON"'
    [.[] | select(st == "running" and (.runTarget // "") != "local")
      | ((.lastActivityAt // "") | epoch) as $s
      | select($s != null and (now - $s) > $idle_seconds)
      | {id: ((.id // "") | tostring), identifier: (ident), title: (.title // ""),
         state: st, since: .lastActivityAt, age: ((now - $s) | floor)}]' \
    "$work_dir/tasks.json" >"$work_dir/stale.json"
}

# Les places libres : les revues et corrections reprises passent en premier,
# puis le sélecteur reçoit ce qui reste. Les tâches figées rendent au plus MAX_STALE_RELEASED places.
count_places() {
  free_places="$(jq -n --argjson slots "$slots" --argjson max "$MAX_STALE_RELEASED" \
    --slurpfile stale "$work_dir/stale.json" --slurpfile tasks "$work_dir/tasks.json" '
    [$tasks[0][] | (.state // "" | ascii_downcase)
     | select(. != "completed" and . != "cancelled" and . != "canceled" and . != "failed"
              and . != "pr_opened" and . != "needs_attention" and . != "waiting_on_deps")]
    | ($slots - length + ([($stale[0] | length), $max] | min)) | if . < 0 then 0 else . end')"
  apply_quota_guard
  review_retries="$(jq --argjson free "$free_places" \
    '[.eligible[] | select(.kind != "ticket")] | .[0:$free] | length' "$work_dir/retries.json")"
  resume_places="$(jq --argjson free "$((free_places - review_retries))" \
    '.eligible[0:$free] | length' "$work_dir/resumes.json")"
}

# Le message d'Optio porte ensuite la fin de stderr, qui n'est pas lue. Une date
# illisible ou future n'est pas retenue, une erreur de lecture n'arrête rien.
# PLT-659 : la garde est tenue par réserve de quota (JQ_QUOTA_POOL) : l'abonnement Claude
# (agent:claude, agent:opus) et la passerelle (MiniMax text/strong de Claude Code, et Pi, qui
# passe par la même passerelle et le même fournisseur). Un quota vide ne retient que les
# lancements de sa réserve ; aucune tâche ne change de réserve (ni vers le payant, ni vers
# MiniMax). quota_caps garde les plafonds, appliqués au plan par apply_quota_caps.
apply_quota_guard() {
  local guard
  if ! guard="$(jq -c \
    --argjson cooldown "$QUOTA_COOLDOWN" --argjson proof "$QUOTA_PROBE_PROOF" \
    --argjson memory "$QUOTA_MEMORY" --argjson weekly_unknown_delay "$WEEKLY_LIMIT_UNKNOWN_DELAY" \
    "$JQ_WEEKLY_RESET$JQ_QUOTA_POOL"'
    def epoch: (try (sub("\\.[0-9]+"; "") | fromdateiso8601) catch null);
    def st: ((.state // "") | ascii_downcase);
    def busy: st as $s | ["completed", "cancelled", "canceled", "failed", "pr_opened",
      "needs_attention", "waiting_on_deps"] | index($s) == null;
    def guard:
      ([.[]
        | select(st == "failed")
        | . as $task
        | (($task.errorMessage // "") | tostring) as $message
        # PLT-750 : le verdict de quota est celui calculé à la lecture des données.
        | select($task.quotaFailure == true)
        | ($task.completedAt // $task.updatedAt // "") as $failed_text
        | ($failed_text | epoch) as $failed_at
        | select($failed_at != null and $failed_at <= now + 300)
        | ($message | test("weekly limit"; "i")) as $weekly
        | (if $weekly then weekly_reset_epoch($message; $failed_text) else null end) as $reset_at
        | select(if $weekly
                 then (if $reset_at == null then now - $failed_at < $weekly_unknown_delay
                       else now < $reset_at + $memory end)
                 else now - $failed_at < $memory end)
        | {failedAt: $failed_at, weekly: $weekly, resetAt: $reset_at}]) as $failures
      | ([$failures[] | select(.weekly and
            (if .resetAt == null then now - .failedAt < $weekly_unknown_delay else now < .resetAt end))]
         | max_by(.failedAt)) as $weekly_hold
      | ($failures | max_by(.failedAt)) as $last
      | if $weekly_hold != null then
          if $weekly_hold.resetAt == null then
            {cap: 0, reason: "quota hebdomadaire : date de reset illisible, attente conservatrice de 7 jours"}
          else {cap: 0, reason: ("quota hebdomadaire : reset à "
                                 + ($weekly_hold.resetAt | gmtime | strftime("%Y-%m-%d %H:%M UTC")))}
          end
        elif $last == null then null
        else (now - $last.failedAt) as $age
        | [.[] | . + {since: ((.startedAt // "") | epoch)}] as $T
        | if $age < $cooldown then
            {cap: 0, reason: ("quota du modèle vide : dernier échec il y a " + ($age / 60 | floor | tostring)
                              + " min, aucun lancement avant " + ($cooldown / 60 | tostring) + " min")}
          elif any($T[]; .since != null and .since > $last.failedAt
                   and ((st as $s | ["completed", "pr_opened", "needs_attention"] | index($s) != null)
                        or (st == "running" and now - .since >= $proof))) then null
          elif any($T[]; busy and (.since == null or .since > $last.failedAt)) then
            {cap: 0, reason: "quota du modèle à confirmer : un essai est en cours"}
          else {cap: 1, reason: "quota du modèle à confirmer : un seul lancement, à l essai"}
          end
        end;
    . as $all
    | [$pools[] as $p | ([$all[] | select(task_pool == $p)] | guard) as $g
       | select($g != null) | {key: $p, value: $g}] | from_entries' \
    --argjson pools '["abonnement", "passerelle"]' "$work_dir/tasks.json")"; then
    warn "the model quota state could not be read: the quota guard is skipped"
    return 0
  fi
  quota_caps="$guard"
  [ "$quota_caps" != '{}' ] || return 0
  quota_reason="$(jq -r 'to_entries | map(.key + " : " + .value.reason) | join(" ; ")' <<<"$quota_caps")"
  warn "$quota_reason"
}

# PLT-659 : plafond de chaque réserve vide, appliqué aux lancements du plan dans l'ordre où ils
# sont écrits (reprises de revue et de correction, revues, corrections, reprises de PR,
# vérifications, reprises de ticket, tickets). Au-delà du plafond, le lancement est écarté avec
# sa raison ; il n'est jamais déplacé vers une autre réserve.
apply_quota_caps() {
  [ "$quota_caps" != '{}' ] || return 0
  jq --argjson caps "$quota_caps" --slurpfile tasks "$work_dir/tasks.json" "$JQ_QUOTA_POOL"'
    def entry_pool: if (.agentType // "") == "pi" then "passerelle"
      elif ((.model // "") | IN("sonnet", "opus")) then "abonnement" else "passerelle" end;
    def retry_pool: (.id | tostring) as $i
      | (([$tasks[0][] | select((.id | tostring) == $i)] | .[0]) // {}) | task_pool;
    . as $plan
    | [(.retries // [] | to_entries[] | select(.value.kind != "ticket")
        | {s: "retries", i: .key, p: (.value | retry_pool), n: .value.name}),
       (("reviews", "fixes", "resumes", "verifications") as $s
        | ($plan[$s] // []) | to_entries[] | {s: $s, i: .key, p: (.value | entry_pool), n: .value.name}),
       (.retries // [] | to_entries[] | select(.value.kind == "ticket")
        | {s: "retries", i: .key, p: (.value | retry_pool), n: .value.name}),
       (.tasks // [] | to_entries[] | {s: "tasks", i: .key, p: (.value | entry_pool), n: .value.name})]
    | (reduce .[] as $e ({used: {}, drop: []};
        if $caps[$e.p] == null then .
        elif (.used[$e.p] // 0) < $caps[$e.p].cap then .used[$e.p] = ((.used[$e.p] // 0) + 1)
        else .drop += [$e] end)) as $r
    | $plan
    | reduce $r.drop[] as $d (.; .[$d.s][$d.i] = null)
    | .tasks |= map(select(. != null)) | .reviews |= map(select(. != null))
    | .fixes |= map(select(. != null)) | .resumes |= map(select(. != null))
    | .verifications |= map(select(. != null)) | .retries |= map(select(. != null))
    | .skipped += [$r.drop[] | {id: .n, reason: ("quota " + .p + " : " + $caps[.p].reason)}]' \
    "$work_dir/plan.json" >"$work_dir/plan.tmp" || {
    warn "the quota caps could not be applied: nothing is launched in this pass"
    errors=$((errors + 1))
    jq '.tasks = [] | .reviews = [] | .fixes = [] | .resumes = [] | .verifications = [] | .retries = []' \
      "$work_dir/plan.json" >"$work_dir/plan.tmp"
  }
  mv "$work_dir/plan.tmp" "$work_dir/plan.json"
}

# Le sélecteur ne reçoit pas les tickets d'une réserve d'abonnement fermée (cap 0) : ils ne
# prennent pas les places des autres tickets. Leur écart est dit par la ligne « quota ».
selector_linear() {
  if jq -e --argjson caps "$quota_caps" '($caps.abonnement.cap // 1) == 0' -n >/dev/null; then
    jq '.data.issues.nodes |= map(select(([(.labels.nodes // [])[] | (.name // "") | ascii_downcase]
         | (index("agent:claude") != null or index("agent:opus") != null)) | not))' \
      "$work_dir/linear.json" >"$work_dir/linear-select.json" && {
      printf '%s' "$work_dir/linear-select.json"
      return 0
    }
  fi
  printf '%s' "$work_dir/linear.json"
}

# --- décision ----------------------------------------------------------------

# PLT-750 : le module jq partagé est résolu une fois, avant toute lecture : le
# fichier local s'il existe, sinon le téléchargement qui accompagne le sélecteur.
resolve_quota_module() {
  quota_module_path=""
  if [ -r "$script_dir/quota.jq" ]; then
    quota_module_path="$script_dir/quota.jq"
  elif [ -r "$work_dir/quota.jq" ]; then
    quota_module_path="$work_dir/quota.jq"
  elif ! download_to "$GITHUB_RAW_BASE/$QUOTA_MODULE_PATH" "$work_dir/quota.jq"; then
    return 1
  else
    quota_module_path="$work_dir/quota.jq"
  fi
  quota_module="$(cat "$quota_module_path")"
  [ -n "$quota_module" ] || return 1
  return 0
}

# Le script de sélection est celui du dépôt ; le travail de commande n'a pas de
# dépôt cloné, il est donc téléchargé depuis la branche main quand il est
# absent. Le chemin est rendu dans select_actions_path et la fonction est
# appelée dans le shell courant : dans une substitution de commande, l'appel à
# api_error qui compte l'erreur de téléchargement tournerait dans un
# sous-processus et son incrément serait perdu.
resolve_select_actions() {
  select_actions_path=""
  if [ -n "$select_actions_file" ]; then
    if [ -f "$select_actions_file" ]; then
      select_actions_path="$select_actions_file"
      return 0
    fi
  elif [ -f "$script_dir/select-actions.sh" ]; then
    select_actions_path="$script_dir/select-actions.sh"
    return 0
  fi
  if ! download_to "$GITHUB_RAW_BASE/$SELECT_ACTIONS_PATH" "$work_dir/select-actions.sh"; then
    return 1
  fi
  select_actions_path="$work_dir/select-actions.sh"
  # PLT-750 : le sélecteur téléchargé emporte le module jq, lu à côté de lui.
  if [ ! -r "$work_dir/quota.jq" ]; then
    if ! download_to "$GITHUB_RAW_BASE/$QUOTA_MODULE_PATH" "$work_dir/quota.jq"; then
      return 1
    fi
  fi
  return 0
}

download_to() {
  local url=$1 target=$2
  write_github_headers
  if ! http_request GET "$url" "$work_dir/github-headers"; then
    api_error "GitHub" "$HTTP_ERROR"
    return 1
  fi
  cp "$HTTP_BODY" "$target"
  return 0
}

run_decision() {
  local select_actions
  if ! resolve_select_actions; then
    return 1
  fi
  select_actions="$select_actions_path"
  if [ ! -r "$select_actions" ]; then
    api_error "Optio" "the selection script is not readable: $select_actions"
    return 1
  fi
  # Le sélecteur plafonne les revues et corrections par numéro de PR croissant :
  # une PR fermée ou mergée prendrait une place à chaque passage et les PR
  # récentes ne seraient jamais choisies. Le travail reste, sans sa PR.
  # Les numéros de PR d'un autre dépôt ne sont jamais comparés à ceux du dépôt
  # principal : ils sont retirés avant la sélection.
  if ! jq -n --slurpfile works "$work_dir/work.json" \
    --slurpfile pulls "$work_dir/pulls.json" \
    --slurpfile retries "$work_dir/retries.json" \
    --slurpfile scope "$work_dir/scope.json" \
    --slurpfile refused "$work_dir/refused.json" \
    --slurpfile noreview "$work_dir/noreview.json" \
    --slurpfile conflicting "$work_dir/conflicting.json" \
    --arg repo "$repo_url" '
      def norm: (ascii_downcase | sub("/+$"; "") | sub("\\.git$"; "") | sub("/+$"; ""));
      ($retries[0].pending) as $pending
      | $works[0]
      | map(. as $w
            | ((.prNumber // ((.prUrl // "") | split("/") | last)) | tostring) as $n
            | ((.repoUrl // "") | norm) as $u
            | ([$pulls[0][] | select((.number | tostring) == $n)] | .[0]) as $p
            # PLT-533 : une tâche qui a eu une PR, même fermée ou mergée, reste hors de la reprise bornée.
            | .hadPr = (((.prUrl // "") != "") or ((.prNumber // 0) | tostring) != "0")
            | (if ($u == "" or $u == ($repo | norm)) and $p != null
               then .headSha8 = (($p.head.sha // "") | .[0:8]) | .draft = ($p.draft == true)
                 | ($scope[0][$n] // "") as $v
                 | .scopeHold = ($v == "refused" or $v == "pending" or $v == "unknown" or $v == "owner")
                 # Pas de revue : le sélecteur n en crée aucune pour un brouillon, et il
                 # corrige toujours un check rouge ou un conflit.
                 | (if ($noreview[0] | has($n)) then .draft = true else . end)
                 | (if $v == "cleared" then .prChecksStatus = "passing" else . end)
               | (if $v == "green" then .prChecksStatus = "passing" | .conflicts = false else . end)
                 # Un refus de revue se corrige comme un check en échec.
                 | (if ($refused[0] | index($n)) != null then .prChecksStatus = "failing" else . end)
                 # D1 : GitHub dit la PR en conflit, quel que soit le verdict des checks.
                 | (if ($conflicting[0] | index($n)) != null then .conflicts = true else . end)
               else .prNumber = null | .prUrl = "" end)
            | .retryPending = (($pending | index($w.name)) != null))' >"$work_dir/work-open.json"; then
    warn "the work list could not be filtered"
    errors=$((errors + 1))
    return 1
  fi
  if ! OPTIO_QUOTA_MODULE="$quota_module_path" bash "$select_actions" \
    --linear "$(selector_linear)" \
    --work "$work_dir/work-open.json" \
    --slots "$((slots - review_retries - resume_places))" \
    --repos "$configured_repos" \
    --main-repo "$repo_url" >"$work_dir/decision.json" 2>"$work_dir/decision-error"; then
    warn "the selection failed: $(tr '\n' ' ' <"$work_dir/decision-error" | cut -c1-200)"
    errors=$((errors + 1))
      return 1
  fi
  if ! jq -e . "$work_dir/decision.json" >/dev/null 2>&1; then
    warn "the selection returned no usable decision"
    errors=$((errors + 1))
      return 1
  fi
  return 0
}

# --- tranche suivante (PLT-642) ---------------------------------------------------

# Un ticket à faire, sans assigné ni autre claim wip:, dont TOUTES les PR (tâches et pièces
# jointes Linear) sont lues mergées sur GitHub avec « Part of <ticket> » et une ligne « Reste : »,
# sans « Fixes », reçoit « .nextTranche » (les URL). Le sélecteur garde les tâches et les
# plafonds. Toute lecture impossible ne marque rien (échec fermé).
readonly MAX_TRANCHE_READS=10
# shellcheck disable=SC2016
readonly TRANCHE_QUERY='query OptioTranche($ids: [ID!]) {
  issues(filter: { id: { in: $ids } }, first: 50) {
    nodes { id state { type } assignee { id } labels { nodes { name } }
      attachments(first: 20) { nodes { url } pageInfo { hasNextPage } } }
  }
}'

mark_next_tranches() {
  local entry id key url urls ok headers name num reads=0
  jq -c --slurpfile tasks "$work_dir/tasks.json" '
    [.data.issues.nodes[]? | select(.assignee == null and (.id // "") != "")
     | select([.labels.nodes[]?.name | ascii_downcase | select(startswith("wip:") and . != "wip:optio")] == [])
     | .identifier as $key
     | {id, key: $key, urls: [$tasks[0][] | select((.title // "") | startswith("[" + $key + "]")) | .prUrl // "" | select(. != "")]}
     | select(.urls != [])]' "$work_dir/linear.json" >"$work_dir/tranche.json" || return 0
  [ "$(jq length "$work_dir/tranche.json")" != 0 ] || return 0
  jq --arg q "$TRANCHE_QUERY" '{query: $q, variables: {ids: map(.id)}}' \
    "$work_dir/tranche.json" >"$work_dir/tranche-request.json"
  linear_send "$work_dir/tranche-request.json" || return 0
  cp "$HTTP_BODY" "$work_dir/tranche-linear.json"
  while IFS= read -r entry; do
    id="$(jq -r '.id' <<<"$entry")"
    key="$(jq -r '.key' <<<"$entry")"
    # Toutes les PR des tâches (.urls) et toutes les PR GitHub jointes sont lues : une page de
    # pièces jointes incomplète donne []. Une pièce jointe qui n'est pas une PR GitHub (document,
    # lien) ne prouve ni n'infirme une tranche : les PR de la Factory sont sur GitHub.
    urls="$(jq -c --argjson e "$entry" '
      [.data.issues.nodes[]? | select(.id == $e.id and .state.type == "unstarted")
       | ([.labels.nodes[]?.name | ascii_downcase]) as $labels
       | select((.assignee // null) == null and ($labels | index("wip:optio") != null)
         and ([$labels[] | select(startswith("wip:") and . != "wip:optio")] | length == 0))
       | select(.attachments.pageInfo.hasNextPage == false)
       | ($e.urls + [.attachments.nodes[]?.url | select(test("^https://github\\.com/[^/]+/[^/]+/pull/[0-9]+"; "i"))])
       | map(ascii_downcase | sub("/+$"; "")) | unique] | .[0] // []' "$work_dir/tranche-linear.json")" || continue
    [ "$urls" != '[]' ] || continue
    ok=true
    while IFS= read -r url; do
      if [[ ! "$url" =~ ^https://github\.com/smadjapaul/([a-z0-9._-]+)/pull/([0-9]+)$ ]] ||
        [ "$reads" -ge "$MAX_TRANCHE_READS" ]; then
        ok=false
        break
      fi
      name=${BASH_REMATCH[1]} num=${BASH_REMATCH[2]} # read_github_token écrase BASH_REMATCH
      if read_github_token; then
        headers="$work_dir/github-read-headers"
      elif is_public_repo "$name"; then
        write_github_headers
        headers="$work_dir/github-headers"
      else
        # A PR in an unreadable private repository invalidates the whole tranche.
        warn "tranche $key : PR de $name illisible sans TRIAGE_GITHUB_READ_TOKEN"
        ok=false
        break
      fi
      reads=$((reads + 1))
      if ! http_request GET "https://api.github.com/repos/smadjapaul/$name/pulls/$num" "$headers" ||
        ! jq -e --arg id "$key" '.merged == true and ((.body // "")
          | test("part of[ \\t]+\\[?" + $id + "(?![0-9])"; "i")
            and test("(^|\\n)[ \\t>*#-]*reste[ \\t*]*:[ \\t*]*\\S"; "i")
            and (test("(fixes|closes|resolves)[ \\t]+\\[?" + $id + "(?![0-9])"; "i") | not))' \
          "$HTTP_BODY" >/dev/null 2>&1; then
        ok=false
        break
      fi
    done < <(jq -r '.[]' <<<"$urls")
    [ "$ok" = true ] || continue
    jq --arg id "$id" --argjson urls "$urls" \
      '(.data.issues.nodes[] | select(.id == $id)) |= (.nextTranche = $urls)' \
      "$work_dir/linear.json" >"$work_dir/linear.tmp" && mv "$work_dir/linear.tmp" "$work_dir/linear.json"
  done < <(jq -c '.[]' "$work_dir/tranche.json")
  return 0
}

# --- tâches mergées et blocages (PLT-560) ----------------------------------------

# shellcheck disable=SC2016
linear_followup_query='query OptioFollowUp($filter: IssueFilter) {
  issues(filter: $filter, first: 30) {
    nodes {
      id
      identifier
      state { type }
      team { states(first: 20) { nodes { id name type } } }
      attachments(first: 10) { nodes { url title createdAt metadata } }
      comments(first: 50, filter: { body: { contains: "optio-dispatch" } }) { nodes { body } }
    }
  }
}'

# linear_send <fichier de requête> : une requête ou mutation Linear ; la réponse
# reste dans HTTP_BODY.
linear_send() {
  if ! http_request POST "$LINEAR_GRAPHQL_URL" "$work_dir/linear-headers" "$1"; then
    api_error "Linear" "$HTTP_ERROR"
    return 1
  fi
  if ! jq -e '((.errors // []) | length) == 0 and (.data | type) == "object"' "$HTTP_BODY" >/dev/null 2>&1; then
    api_error "Linear" "the GraphQL request returned errors"
    return 1
  fi
}

# Optio 0.26.4 ne détecte pas toujours la PR qu'un agent a mergée lui-même : la
# tâche attend alors dans « needs_attention ».
build_closure_candidates() {
  jq -n --slurpfile tasks "$work_dir/tasks.json" \
    --slurpfile resumes "$work_dir/resumes.json" \
    --arg repo "$repo_url" --arg no_pr "$NO_PR_PATTERN" \
    "$JQ_COMMON"'
    ($tasks[0]) as $T
    | [$T[]
       | select(st == "needs_attention" and ((.errorMessage // "") | test($no_pr)))
       | select((is_main | not) or ((.prNumber // 0) | tostring) == "0")
       | . as $t
       | (ident) as $id
       | select($id != null)
       | select((.title // "") as $n | ($resumes[0].matched | index($n)) == null)
       | select(any($T[]; ident == $id and (idle | not)) | not)
       | {taskId: (.id | tostring), name: .title, identifier: $id,
          repoUrl: (.repoUrl | if . == null or . == "" then $repo else . end | norm),
          createdAt: (.createdAt // "")}]' >"$work_dir/closure-candidates.json"
}

plan_followups() {
  echo '[]' >"$work_dir/closures.json"
  echo '[]' >"$work_dir/notices.json"
  if ! build_closure_candidates; then
    warn "the merged tasks could not be listed"
    errors=$((errors + 1))
    return 0
  fi
  jq -n --slurpfile closures "$work_dir/closure-candidates.json" \
    --slurpfile resumes "$work_dir/resumes.json" \
    --slurpfile retries "$work_dir/retries.json" \
    --arg q "$linear_followup_query" --arg repo "$repo_url" "$JQ_COMMON"'
    ([$closures[0][], $resumes[0].blocked[], $resumes[0].ready[], $retries[0].blocked[]
      | .identifier | ascii_upcase]
     | unique | .[0:30]) as $ids
    | if ($ids | length) == 0 then empty else
        {query: $q, variables: {filter: ($ids | issue_filter)}}
      end' >"$work_dir/followup-request.json"
  [ -s "$work_dir/followup-request.json" ] || return 0
  # Une lecture impossible n'arrête pas le passage : l'erreur est comptée.
  linear_send "$work_dir/followup-request.json" || return 0
  jq '.data.issues.nodes // []' "$HTTP_BODY" >"$work_dir/followup.json"

  jq --slurpfile resumes "$work_dir/resumes.json" --slurpfile retries "$work_dir/retries.json" -n \
    --argjson gates "$OWNER_GATE_CHECKS" --slurpfile issues "$work_dir/followup.json" '
    ([$resumes[0].blocked[], $retries[0].blocked[]
     | . as $b
     | ($issues[0][] | select(.identifier == ($b.identifier | ascii_upcase))) as $i
     | select($i.state.type != "completed" and $i.state.type != "canceled")
     | ("optio-dispatch, blocage " + $b.key) as $marker
     | select(any($i.comments.nodes[]?; (.body // "") | contains($marker)) | not)
     | {identifier: $i.identifier, issueId: $i.id, key: $b.key,
        body: ($marker + " : " + $b.reason + ". "
               + (if $b.prUrl != "" then "PR : " + $b.prUrl + ". " else "" end)
               + "Le dispatch ne fera plus rien seul : geste humain attendu.")}]
    + [$resumes[0].ready[]?
     | . as $r
     | ($issues[0][] | select(.identifier == ($r.identifier | ascii_upcase))) as $i
     | select($i.state.type != "completed" and $i.state.type != "canceled")
     # Un avertissement porte son propre marqueur : un premier avis ne le masque pas.
     | ("optio-dispatch, PR prête, merge attendu : " + $r.repo + "#" + ($r.prNumber | tostring)
        + (if ($r.comments // "" | IN("stale", "foreign", "stale-request"))
           then " (" + $r.comments + " " + ($r.sha8 // "") + ")" else "" end)) as $marker
     | select(any($i.comments.nodes[]?; (.body // "") | contains($marker)) | not)
     | {identifier: $i.identifier, issueId: $i.id, key: ($r.repo + "#" + ($r.prNumber | tostring)),
        body: ($marker + " : " + $r.prUrl + ". "
               + (if $r.ci == "green" then "Les checks de la CI sont verts."
                  elif $r.ci == "owner-gate"
                  then "Seuls des checks d approbation de Paul (" + ($gates | join(", ")) + ") sont rouges : aucune reprise."
                  elif $r.ci == "unread"
                  then "Un check est rouge, mais ses noms sont illisibles par le dispatch (dépôt privé sans jeton de lecture) : aucune reprise d une PR réservée, à toi de juger."
                  else "Aucun check de CI publié : rien à corriger dans la PR." end)
               + (if $r.comments == "foreign" or $r.comments == "stale-request"
                  then " Le merge attend Paul."
                  elif $r.reserved
                  then " Le merge attend Paul : la description de la PR porte « Merge réservé à Paul »."
                  else " Le merge attend Paul ou le script de merge : la consigne de ce dépôt ne donne pas le merge aux tâches LLM (aucune interdiction côté serveur, PLT-694)." end)
               + ({unreadable: " Commentaires de la PR non lus : un refus peut y être écrit, lis-les avant de merger.",
                   stale: " Un refus en commentaire précède la tête actuelle : vérifie-le avant de merger.",
                   foreign: " Un tiers demande un changement : aucune reprise, à toi de juger.",
                   "stale-request": " La demande de changement précède la tête corrigée : au relecteur de revoir."}
                  [$r.comments // ""] // ""))}])' \
    >"$work_dir/notices.json"

  : >"$work_dir/closures.ndjson"
  local entry urls url merged open sha id
  while IFS= read -r entry; do
    [ -n "$entry" ] || continue
    id="$(jq -r '.identifier | ascii_upcase' <<<"$entry")"
    # Les PR du ticket, dans le dépôt de la tâche, liées pendant son exécution.
    urls="$(jq -r --argjson e "$entry" --arg id "$id" "$JQ_COMMON"'
      [.[] | select(.identifier == $id) | .attachments.nodes[]?
       | select((.url | ascii_downcase) | startswith($e.repoUrl + "/pull/"))
       | select(.title | tagged($id))
       | ((.createdAt // "") | epoch) as $c
       | ($e.createdAt | epoch) as $from
       | select($c != null and $from != null and $c >= $from - 120)]
      | sort_by(.createdAt) | reverse | .[0:3][] | .url' \
      --arg repo "$repo_url" "$work_dir/followup.json")"
    merged=""
    open=false
    while read -r url; do
      [ -n "$url" ] || continue
      if ! pr_status "$url"; then
        open=true
        continue
      fi
      case "$(jq -r '.prState' "$work_dir/pr-status.json")" in
        merged)
          if [ -z "$merged" ]; then
            merged="$url"
            sha="$(jq -r '(.headSha // "") | .[0:8]' "$work_dir/pr-status.json")"
          fi
          ;;
        open) open=true ;;
      esac
    done <<<"$urls"
    # Sans PR mergée, ou avec une PR encore ouverte, la tâche reste visible.
    if [ -z "$merged" ] || [ "$open" = true ]; then
      continue
    fi
    url="$merged"
    jq -c -n --argjson e "$entry" --slurpfile issues "$work_dir/followup.json" \
      --arg id "$id" --arg url "$url" --arg sha "$sha" '
      ($issues[0][] | select(.identifier == $id)) as $i
      | ($i.state.type == "completed" or $i.state.type == "canceled") as $finished
      | ($url | split("/") | .[-3] + "#" + .[-1]) as $short
      | ("optio-dispatch, preuve de merge " + $short) as $marker
      | $e + {issueId: $i.id, prUrl: $url, sha8: $sha,
              comment: (if $finished or any($i.comments.nodes[]?; (.body // "") | contains($marker))
                        then null
                        else $marker + " : " + $url + " est mergée (tête " + $sha
                             + ", état lu par l API Optio). La tâche Optio " + $e.taskId
                             + " sans PR détectée est annulée. "
                             + "L état du ticket ne change pas ici : le triage relit la PR et décide de la clôture."
                        end)}' >>"$work_dir/closures.ndjson"
  done < <(jq -c '.[]' "$work_dir/closure-candidates.json")
  jq -s '.' "$work_dir/closures.ndjson" >"$work_dir/closures.json"
}

# --- tâche figée (PLT-651) ------------------------------------------------------

# Les tickets des tâches figées et leurs commentaires : le passage suivant relit
# les commentaires et se tait si l'avis est déjà posé.
linear_stale_query="query OptioStale(\$filter: IssueFilter) {
  issues(filter: \$filter, first: 30) {
    nodes {
      id
      identifier
      state { type }
      comments(first: 50, filter: { body: { contains: \"$STALE_MARKER\" } }) { nodes { body } }
    }
  }
}"

# PLT-651 : un avis par tâche figée (une tâche figée de plus sur le même ticket est signalée
# à son tour ; les nouvelles tâches d'un passage tiennent dans un seul commentaire). Le
# dispatcher n'annule ni ne relance la tâche : le geste reste humain.
plan_stale_notices() {
  echo '[]' >"$work_dir/stale-notices.json"
  jq -e '[.[] | select((.identifier // "") != "")] | length > 0' "$work_dir/stale.json" >/dev/null ||
    return 0
  jq -n --slurpfile stale "$work_dir/stale.json" --arg q "$linear_stale_query" "$JQ_COMMON"'
    ([$stale[0][] | select((.identifier // "") != "") | .identifier | ascii_upcase]
     | unique | .[0:30]) as $ids
    | if ($ids | length) == 0 then empty else
        {query: $q, variables: {filter: ($ids | issue_filter)}}
      end' >"$work_dir/stale-request.json"
  [ -s "$work_dir/stale-request.json" ] || return 0
  # Une lecture impossible n'arrête pas le passage : l'erreur est comptée.
  linear_send "$work_dir/stale-request.json" || return 0
  jq '.data.issues.nodes // []' "$HTTP_BODY" >"$work_dir/stale-issues.json"
  jq -n --slurpfile stale "$work_dir/stale.json" --slurpfile issues "$work_dir/stale-issues.json" \
    --arg marker "$STALE_MARKER" --arg max "$MAX_STALE_RELEASED" '
    ($stale[0]) as $S
    | ([$S[] | select((.identifier // "") != "")]
       | group_by(.identifier)
       | map({identifier: .[0].identifier,
              tasks: map({id: (.id // ""), state: (.state // ""), since: (.since // ""),
                          age: (.age // 0)})})) as $by_ticket
    | [$by_ticket[]
       | . as $t
       | ($issues[0][] | select(.identifier == ($t.identifier | ascii_upcase))) as $i
       | select(($i.id // "") != "")
       | select($i.state.type != "completed" and $i.state.type != "canceled")
       # Un avis déjà posé pour cette tâche la fait taire.
       | [$t.tasks[] | . as $task
          | select(any($i.comments.nodes[]?; (.body // "")
                       | contains($marker) and contains("tâche " + $task.id + " (")) | not)] as $new
       | select(($new | length) > 0)
       | {identifier: $t.identifier, issueId: $i.id, key: $t.identifier,
          body: ($marker + " : " + $t.identifier + ", "
                 + ([$new[]
                     | "tâche " + .id + " (" + .state + ") sans activité depuis "
                       + ((.age / 3600) | floor | tostring) + " h (dernière activité " + .since + ")"]
                    | join(" ; "))
                 + ". Constat du " + (now | todate)
                 + " : le dispatch ne fait rien sur la tâche (ni annulation, ni relance). Elle sort du décompte des places dans la limite de "
                 + $max + " tâches figées. Geste humain attendu : lire la session Optio, puis annuler ou relancer.")}]' \
    >"$work_dir/stale-notices.json"
}

# --- vérification RUNTIME (PLT-580) ---------------------------------------------

# Tickets ouverts qui portent le commentaire du triage « Reste : preuve RUNTIME »
# (ou un verdict déjà posté). Le triage a retiré wip:optio : la requête d'entrée ne les voit pas.
# shellcheck disable=SC2016
linear_verify_query='query OptioVerify {
  issues(filter: { state: { type: { in: ["backlog", "unstarted"] } },
                   comments: { some: { body: { contains: "Reste : preuve RUNTIME" } } } }, first: 30) {
    nodes {
      id
      identifier
      title
      description
      url
      team {
        states(first: 20) { nodes { id name type } }
        labels(first: 5, filter: { name: { eq: "Needs-operator" } }) { nodes { id name } }
      }
      labels { nodes { name } }
      assignee { id }
      comments(first: 50, filter: { or: [{ body: { contains: "Reste : preuve RUNTIME" } }, { body: { contains: "optio-dispatch, preuve RUNTIME" } }] }) { nodes { body createdAt } }
    }
  }
}'

# PLT-659 : un ticket annulé (ou doublon) arrête ses tâches encore actives. Sans cette lecture, seules
# les tâches dont la PR est fermée étaient annulées ; PLT-706, sans PR enregistrée, a tourné 30 min de plus.
# shellcheck disable=SC2016
linear_canceled_query='query OptioCanceled($filter: IssueFilter) {
  issues(filter: $filter, first: 30) { nodes { identifier canceledAt state { type } } }
}'

# Tâches « [PLT-n] … » du cluster ni finies ni en attente (PR ouverte, intervention), créées avant
# l'annulation du ticket. Ticket Done, rouvert, sans date ou illisible : la tâche reste.
plan_canceled_tickets() {
  echo '[]' >"$work_dir/canceled-tickets.json"
  jq --arg repo "$repo_url" "$JQ_COMMON"'
    [.[] | select((idle | not) and (.runTarget // "") != "local" and ident != null)
     | {id: (.id | tostring), name: .title, identifier: (ident | ascii_upcase),
        prNumber: (.prNumber // null), createdAt: (.createdAt // "")}]' \
    "$work_dir/tasks.json" >"$work_dir/active-ticket-tasks.json" || { errors=$((errors + 1)); return 0; }
  # Bounded batches cover every active ticket; any unreadable batch leaves all tasks untouched.
  local offset=0 count
  count="$(jq '[.[].identifier] | unique | length' "$work_dir/active-ticket-tasks.json")"
  [ "$count" -gt 0 ] || return 0
  : >"$work_dir/canceled-answers.ndjson"
  while [ "$offset" -lt "$count" ]; do
    jq --arg q "$linear_canceled_query" --argjson offset "$offset" "$JQ_COMMON"'
      ([.[].identifier] | unique | .[$offset:($offset + 30)]) as $ids
      | {query: $q, variables: {filter: ($ids | issue_filter)}}' \
      "$work_dir/active-ticket-tasks.json" >"$work_dir/canceled-request.json" || { errors=$((errors + 1)); return 0; }
    linear_send "$work_dir/canceled-request.json" || return 0
    jq -c '.data.issues.nodes // []' "$HTTP_BODY" >>"$work_dir/canceled-answers.ndjson" || { errors=$((errors + 1)); return 0; }
    offset=$((offset + 30))
  done
  jq -s 'add // []' "$work_dir/canceled-answers.ndjson" >"$work_dir/canceled-answers.json" || { errors=$((errors + 1)); return 0; }
  jq --slurpfile answer "$work_dir/canceled-answers.json" --arg repo "$repo_url" "$JQ_COMMON"'
    [.[] | . as $t
     | ([$answer[0][] | select(.identifier == $t.identifier)] | .[0]) as $i
     | select($i != null and (($i.state.type // "") | IN("canceled", "duplicate")))
     | (($i.canceledAt // "") | epoch) as $end
     | ($t.createdAt | epoch) as $start
     | select($end != null and $start != null and $start < $end)
     | {id, name, prNumber, identifier, createdAt, reason: ("ticket " + $t.identifier + " annulé")}]' \
    <"$work_dir/active-ticket-tasks.json" >"$work_dir/canceled-tickets.tmp" || { errors=$((errors + 1)); return 0; }
  mv "$work_dir/canceled-tickets.tmp" "$work_dir/canceled-tickets.json"
}

# Une annulation décidée sur le snapshot n'est valide que si le ticket est toujours annulé.
# Échec réseau / réponse invalide : pas d'annulation ; linear_send compte déjà l'erreur.
canceled_ticket_still_valid() {
  local entry=$1 identifier created
  identifier="$(jq -r '.identifier' <<<"$entry")"
  created="$(jq -r '.createdAt' <<<"$entry")"
  jq -n --arg q "$linear_canceled_query" --arg id "$identifier" "$JQ_COMMON"'
    {query: $q, variables: {filter: ([$id] | issue_filter)}}' >"$work_dir/canceled-recheck.json" || return 1
  linear_send "$work_dir/canceled-recheck.json" || return 1
  jq -e --arg id "$identifier" --arg created "$created" "$JQ_COMMON"'
    ($created | epoch) as $start
    | any((.data.issues.nodes // [])[];
        . as $ticket
        | (($ticket.canceledAt // "") | epoch) as $end
        | $ticket.identifier == $id
          and (($ticket.state.type // "") | IN("canceled", "duplicate"))
          and $start != null and $end != null and $start < $end)' "$HTTP_BODY" >/dev/null
}

fetch_verify_issues() {
  echo '[]' >"$work_dir/verify-issues.json"
  echo '[]' >"$work_dir/verify-notices.json"
  jq -n --arg q "$linear_verify_query" '{query: $q}' >"$work_dir/verify-request.json"
  linear_send "$work_dir/verify-request.json" || return 1
  jq '.data.issues.nodes // []' "$HTTP_BODY" >"$work_dir/verify-issues.json"
}

# Candidats : ticket sans assigné ni label d'attente, sans autre tâche active, sans tâche de
# vérification active ou récente, 3 tâches de vérification au plus ; la PR est celle que le triage cite.
build_verify_candidates() {
  jq -c -n --slurpfile issues "$work_dir/verify-issues.json" --slurpfile tasks "$work_dir/tasks.json" \
    --arg repo "$repo_url" --arg suffix "$VERIFY_SUFFIX" --arg reste "$VERIFY_REMAINDER" \
    --argjson recent "$VERIFY_RECENT" --argjson max "$MAX_VERIFY_TASKS" \
    --argjson cap "$MAX_VERIFY_CANDIDATES" --arg repos "$configured_repos" "$JQ_COMMON"'
    ($tasks[0]) as $T
    | [$issues[0][]
       | . as $i
       | ([($i.labels.nodes // [])[] | (.name // "") | ascii_downcase]) as $labels
       | select(($i.assignee // null) == null)
       | select(any($labels[]; . == "needs-operator" or . == "différé"
                    or startswith("attend:") or startswith("wip:")) | not)
       | ("[" + $i.identifier + "]" + $suffix) as $name
       | ([$T[] | select((.title // "") | startswith($name) and (ltrimstr($name) | test("^( [0-9]+)?$")))]) as $mine
       | select(($mine | length) < $max)
       | select(any($mine[]; (idle | not)
                    or (((.completedAt // .updatedAt // "") | epoch) as $e
                        | $e == null or (now - $e) < $recent)) | not)
       | select(any($T[]; ((.title // "") | startswith("[" + $i.identifier + "]"))
                    and (((.title // "") | startswith($name)) | not) and (idle | not)) | not)
       | ([($i.comments.nodes // [])[] | (.body // "") | select(contains($reste))
           | ([match("merge à vérifier (https://github\\.com/[^ ]+/pull/[0-9]+)")]
              | .[0] | if . == null then empty else .captures[0].string end)] | last) as $pr
       | select($pr != null)
       # D3 : un critère qui exige le Mac n est pas mesurable depuis le pod ; une fenêtre
       # (« N h après », « N jours après ») se compte depuis le commentaire du triage.
       | ($i.description // "") as $criterion
       | ([$criterion | match("([0-9]+) ?(h|heures?|jours?) apr(e|è)s"; "g")
           | (.captures[0].string | tonumber)
             * (if (.captures[1].string | startswith("j")) then 86400 else 3600 end)]
          | max // 0) as $wait
       | ([($i.comments.nodes // [])[] | select((.body // "") | contains($reste))
           | (.createdAt // "") | epoch | select(. != null)] | max) as $since
       # PLT-659 : deux verdicts sans accès depuis le dernier reste noté par le triage : voie locale. Un
       # seul laisse une tentative (après 24 h) ; un nouveau reste rouvre la voie.
       | select(([($i.comments.nodes // [])[]
                  | select((.body // "") | test("^optio-dispatch, preuve RUNTIME [^ ]+ : Vérificateur sans accès"))
                  | (.createdAt // "") | epoch | select(. == null or $since == null or . >= $since)] | length) < 2)
       | (if ($criterion | test("(exige|depuis|sur) (le|un) Mac([^A-Za-z]|$)"; "i")) then "exige le Mac"
          elif $wait == 0 or ($since != null and now - $since >= $wait) then null
          else "délai non échu" end) as $held
       # PLT-659 : un critère de niveau STATIC ou CI (seul sur sa ligne) se lit dans la PR ; la tâche tourne
       # dans le dépôt de la PR, car un pod de kube-ops ne lit pas un autre dépôt privé (PLT-669).
       | ([$criterion | gsub("[\u00a0\u202f]"; " ") | split("\n")[] | match("^[ \t>*-]*niveau[ \t*]*:(.*)$"; "i") | .captures[0].string
           | gsub("[ \t\r.*`]"; "") | ascii_upcase] | unique) as $levels
       | (($levels | length) == 1 and ($levels[0] | IN("STATIC", "CI"))
          and ($criterion | test("RUNTIME"; "i") | not)) as $static
       | ($pr | sub("/pull/[0-9]+$"; "")) as $pr_url
       | ($pr_url | split("/") | last | ascii_downcase) as $pr_name
       | ($static and (($pr_url | norm | sub("/[^/]+$"; "")) == ($repo | norm | sub("/[^/]+$"; "")))
          and ($pr_url | norm) != ($repo | norm)
          and (($repos | ascii_downcase | split(",") | index($pr_name)) != null)) as $foreign
       | {held: $held, noted: any(($i.comments.nodes // [])[]; (.body // "")
            | contains("optio-dispatch, preuve RUNTIME : pas de tâche (" + ($held // "") + ")")),
          identifier: $i.identifier, issueId: $i.id, title: ($i.title // ""),
          description: ($i.description // ""), url: ($i.url // ""), prUrl: $pr,
          name: (if ($mine | length) == 0 then $name else $name + " " + (($mine | length) + 1 | tostring) end),
          repo: (if $foreign then $pr_name else "kube-ops" end),
          repoUrl: (if $foreign then ($pr_url | norm) else $repo end),
          main: ($foreign | not), model: "text/strong"}]
    | . as $all
    | {candidates: ([$all[] | select(.held == null) | del(.held, .noted)] | .[0:$cap]),
       notices: [$all[] | select(.held != null and (.noted | not))
         | {identifier, issueId, key: .identifier,
            body: ("optio-dispatch, preuve RUNTIME : pas de tâche (" + .held + "). "
              + (if .held == "exige le Mac" then "Mesure à faire sur la voie locale, le ticket reste en Todo."
                 else "La tâche sera créée à la fin du délai cité par le ticket." end))}]}' \
    >"$work_dir/verify-selection.json" || return 1
  jq '.candidates' "$work_dir/verify-selection.json" >"$work_dir/verify-candidates.json"
  jq '.notices' "$work_dir/verify-selection.json" >"$work_dir/verify-notices.json"
}

# Verdict d'une tâche de vérification : la dernière ligne OPTIO_VERIF={...} valide de ses journaux.
# La ligne de verdict est cherchée ligne par ligne : une entrée de journal qui
# contient d'autres lignes avant ou après ne doit pas perdre son verdict
# (PLT-652). Le marqueur est lu comme avant (il peut être précédé de texte sur
# sa ligne) : seule l'entrée entière n'est plus analysée d'un bloc.
read_verdict() {
  local id=$1
  echo 'null' >"$work_dir/verdict.json"
  if ! http_request GET "$api_url/api/tasks/$id/logs?search=OPTIO_VERIF&limit=100" "$work_dir/optio-headers"; then
    api_error "Optio" "verification logs: $HTTP_ERROR"
    return 1
  fi
  jq -c '[(.logs // [])[] | (.content // "")
          | split("\n")[]
          | select(contains("OPTIO_VERIF="))
          | (sub("^.*OPTIO_VERIF="; "") | fromjson?)
          | select(type == "object" and ((.verdict // "") | IN("proven", "not_proven", "no_access", "needs_operator")))
          | {verdict, comment: ((.comment // "") | tostring | gsub("[\r\n]+"; " ") | .[0:1500])}]
         | last' "$HTTP_BODY" >"$work_dir/verdict.json" 2>/dev/null || echo 'null' >"$work_dir/verdict.json"
}

# Les tâches de vérification terminées (completed, ou needs_attention faute de PR) dont le verdict
# n'est pas encore dans Linear : un commentaire, Done si tout est prouvé, Needs-operator si un geste
# humain est requis, puis l'annulation de la tâche restée en needs_attention.
plan_verdicts() {
  echo '[]' >"$work_dir/verdicts.json"
  : >"$work_dir/verdicts.ndjson"
  local entry id
  jq -c -n --slurpfile issues "$work_dir/verify-issues.json" --slurpfile tasks "$work_dir/tasks.json" \
    --arg repo "$repo_url" --arg suffix "$VERIFY_SUFFIX" --argjson recent "$VERIFY_RECENT" \
    --argjson cap "$MAX_VERDICTS" "$JQ_COMMON"'
    [$tasks[0][]
     | select((.title // "") | endswith($suffix) or test($suffix + " [0-9]+$"))
     | select(st == "completed" or st == "needs_attention")
     | select(((.completedAt // .updatedAt // "") | epoch) as $e | $e == null or (now - $e) < $recent * 2)
     | . as $t
     | (ident) as $ident
     | select($ident != null and ((.title | startswith("[" + $ident + "]" + $suffix))))
     | {taskId: (.id | tostring), name: .title, state: st, identifier: $ident}]
    | .[0:$cap][]' >"$work_dir/verdict-tasks.ndjson"
  while IFS= read -r entry; do
    [ -n "$entry" ] || continue
    id="$(jq -r '.taskId' <<<"$entry")"
    # Le verdict n'est lu que si le ticket est ouvert et sans verdict déjà posté pour cette tâche.
    if jq -e --argjson e "$entry" '
         any(.[]; .identifier == $e.identifier
             and (any(.comments.nodes[]?; (.body // "") | contains("optio-dispatch, preuve RUNTIME " + ($e.taskId | .[0:8]))) | not))' \
         "$work_dir/verify-issues.json" >/dev/null; then
      read_verdict "$id" || echo 'null' >"$work_dir/verdict.json"
      jq -c -n --argjson e "$entry" --slurpfile v "$work_dir/verdict.json" \
        --slurpfile issues "$work_dir/verify-issues.json" '
        ($issues[0][] | select(.identifier == $e.identifier)) as $i
        | ($v[0]) as $v
        | ("optio-dispatch, preuve RUNTIME " + ($e.taskId | .[0:8])) as $marker
        | ([$i.team.states.nodes[]? | select(.type == "completed")]
           | (map(select(.name == "Done")) + .) | .[0].id // null) as $state
        | ($i.team.labels.nodes[0].id // null) as $label
        | ($v != null and $v.verdict == "proven" and $state != null) as $done
        | ($v != null and $v.verdict == "needs_operator" and $label != null) as $flag
        | $e + {issueId: $i.id, verdict: ($v.verdict // "none"), done: $done, stateId: $state,
                labelId: (if $flag then $label else null end),
                comment: ($marker + " : "
                  + (if $v == null then "la tâche de vérification " + $e.taskId
                       + " s est terminée sans verdict lisible (ligne OPTIO_VERIF absente de ses journaux). Ticket laissé ouvert."
                     elif $v.verdict == "proven" then "Preuve RUNTIME : " + $v.comment
                       + (if $done then " Ticket passé à Done." else " Ticket laissé ouvert : état Done introuvable." end)
                     elif $v.verdict == "needs_operator" then "Preuve RUNTIME non faite, geste humain requis : " + $v.comment
                       + (if $flag then " Label Needs-operator posé." else "" end)
                     elif $v.verdict == "no_access" then "Vérificateur sans accès, preuve ni faite ni réfutée : " + $v.comment
                       + " Aucun label posé. Au second verdict de ce type, plus de tâche : mesure à faire sur la voie locale."
                     else "Preuve RUNTIME non faite : " + $v.comment end))}' \
        >>"$work_dir/verdicts.ndjson"
    elif [ "$(jq -r '.state' <<<"$entry")" = needs_attention ]; then
      # Rien à poster (déjà fait, ou ticket fermé) : seule l'attente sans objet est annulée.
      jq -c -n --argjson e "$entry" '$e + {issueId: null, verdict: "none", done: false, comment: null}' \
        >>"$work_dir/verdicts.ndjson"
    fi
  done <"$work_dir/verdict-tasks.ndjson"
  jq -s '.' "$work_dir/verdicts.ndjson" >"$work_dir/verdicts.json"
}

plan_verifications() {
  echo '[]' >"$work_dir/verifications.json"
  echo '[]' >"$work_dir/verdicts.json"
  echo '[]' >"$work_dir/verify-issues.json"
  fetch_verify_issues || return 0
  [ "$(jq 'length' "$work_dir/verify-issues.json")" != "0" ] || return 0
  build_verify_candidates || { errors=$((errors + 1)); return 0; }
  : >"$work_dir/verifications.ndjson"
  local entry
  while IFS= read -r entry; do
    [ -n "$entry" ] || continue
    # Seule une PR mergée ouvre la vérification ; une PR ouverte ou illisible attend.
    if pr_status "$(jq -r '.prUrl' <<<"$entry")" &&
      [ "$(jq -r '.prState' "$work_dir/pr-status.json")" = merged ]; then
      printf '%s\n' "$entry" >>"$work_dir/verifications.ndjson"
    fi
  done < <(jq -c '.[]' "$work_dir/verify-candidates.json")
  jq -s '.' "$work_dir/verifications.ndjson" >"$work_dir/verifications.json"
  plan_verdicts
}

# D4 : les tâches « needs_attention » d un autre dépôt dont la PR n est plus ouverte. La
# liste des PR ouvertes ne suffit pas : l état de chaque PR est lu (10 au plus par passage).
# Les tâches sans PR attendue restent aux clôtures ; état illisible : la tâche reste.
collect_closed_foreign() {
  : >"$work_dir/closed-foreign.ndjson"
  local url id
  while read -r url id; do
    [ -n "$id" ] || continue
    live_status "$url" || continue
    jq -es 'length == 1 and (.[0].prState | . == "merged" or . == "closed")' \
      "$HTTP_BODY" >/dev/null 2>&1 || continue
    jq -n --arg id "$id" '$id' >>"$work_dir/closed-foreign.ndjson"
  done < <(jq -r -n --slurpfile tasks "$work_dir/tasks.json" --slurpfile prs "$work_dir/open-prs.json" \
    --arg repo "$repo_url" --arg no_pr "$NO_PR_PATTERN" "$JQ_COMMON"'
    [$prs[0][] | .url | norm] as $open
    | [$tasks[0][]
       | select(st == "needs_attention" and (is_main | not) and ((.prUrl // "") != ""))
       | select(((.errorMessage // "") | test($no_pr)) | not)
       | select(((.title // "") | startswith("[REPRISE ")) | not)
       | select((.prUrl | norm) as $u | ($open | index($u)) == null)]
    | .[0:10][] | .prUrl + " " + (.id | tostring)')
  jq -s '.' "$work_dir/closed-foreign.ndjson" >"$work_dir/closed-foreign.json"
}

# --- consignes ----------------------------------------------------------------

# Les consignes de code, de revue et de correction sont recopiées mot pour mot
# depuis docs/operations/optio-intake.md.
load_instructions() {
  local source
  if [ -n "$instructions_file" ]; then
    if [ ! -r "$instructions_file" ]; then
      warn "the instructions file is not readable: $instructions_file"
      errors=$((errors + 1))
          return 1
    fi
    source="$instructions_file"
  else
    source="$work_dir/instructions.md"
    if ! download_instructions "$source"; then
      return 1
    fi
  fi
  extract_consignes "$source"
  if [ -z "$code_instruction" ] || [ -z "$review_consigne" ] ||
    [ -z "$correction_consigne" ] || [ -z "$consigne_suffix" ] ||
    [ -z "$other_consigne" ]; then
    warn "the instructions do not hold the five expected passages"
    errors=$((errors + 1))
      return 1
  fi
  return 0
}

# raw.githubusercontent.com ne compte pas dans le quota de l'API GitHub.
download_instructions() {
  download_to "$GITHUB_RAW_BASE/$INSTRUCTIONS_PATH" "$1"
}

# Le fichier des consignes contient huit passages délimités : la consigne de
# code (entre guillemets, après « puis : »), les consignes REVUE, CORRECTION,
# AUTRE-DEPOT, SANS-MERGE, REPRISE et REPRISE-SANS-MERGE (entre <<< et >>>), et
# la phrase à ajouter à la fin de la revue et de la correction. Les consignes
# REPRISE et SANS-MERGE manquantes n'écartent que les reprises de PR et les
# tâches des dépôts sans merge.
extract_consignes() {
  local source=$1
  cat >"$work_dir/extract.awk" <<'AWK'
    function emit(tag, text) {
      sub(/[[:space:]]+$/, "", text)
      print "@@" tag "@@"
      print text
    }
    BEGIN { section = ""; text = ""; mode = ""; code = 0; cbuf = ""; suffix = 0; sbuf = "" }
    /^[[:space:]]*Consigne REVUE[[:space:]]*:[[:space:]]*$/ { mode = "REVUE"; next }
    /^[[:space:]]*Consigne CORRECTION[[:space:]]*:[[:space:]]*$/ { mode = "CORRECTION"; next }
    /^[[:space:]]*Consigne AUTRE-DEPOT[[:space:]]*:[[:space:]]*$/ { mode = "OTHER"; next }
    /^[[:space:]]*Consigne SANS-MERGE[[:space:]]*:[[:space:]]*$/ { mode = "SANSMERGE"; next }
    /^[[:space:]]*Consigne VERIFICATION[[:space:]]*:[[:space:]]*$/ { mode = "VERIF"; next }
    /^[[:space:]]*Consigne FAIBLE-RISQUE[[:space:]]*:[[:space:]]*$/ { mode = "LOWRISK"; next }
    /^[[:space:]]*Consigne REPRISE-SANS-MERGE[[:space:]]*:[[:space:]]*$/ { mode = "RESUMENOMERGE"; next }
    /^[[:space:]]*Consigne REPRISE[[:space:]]*:[[:space:]]*$/ { mode = "RESUME"; next }
    mode != "" && /^[[:space:]]*<<<[[:space:]]*$/ { section = mode; text = ""; mode = ""; next }
    section != "" && /^[[:space:]]*>>>[[:space:]]*$/ { emit(section, text); section = ""; text = ""; next }
    section != "" { line = $0; sub(/^[[:space:]]+/, "", line); text = text line " "; next }
    /puis :[[:space:]]*$/ { code = 1; next }
    code == 1 {
      line = $0
      sub(/^[[:space:]]+/, "", line)
      if (first == 0) { sub(/^"/, "", line); first = 1 }
      if (line ~ /n'ouvre pas de PR\./) {
        sub(/".*$/, "", line)
        emit("CODE", cbuf line)
        code = 0; cbuf = ""; first = 0
        next
      }
      cbuf = cbuf line " "
    }
    /mot pour mot : "Never run the full test suite/ {
      suffix = 1
      line = $0
      sub(/^.*mot pour mot : "/, "", line)
      sbuf = line " "
      next
    }
    suffix == 1 {
      line = $0
      sub(/^[[:space:]]+/, "", line)
      if (line ~ /CI is the evidence\."/) {
        sub(/".*$/, "", line)
        emit("SUFFIX", sbuf line)
        suffix = 0; sbuf = ""
        next
      }
      sbuf = sbuf line " "
    }
AWK
  awk -f "$work_dir/extract.awk" "$source" >"$work_dir/consignes.txt"

  code_instruction=""
  review_consigne=""
  correction_consigne=""
  consigne_suffix=""
  other_consigne=""
  resume_consigne=""
  nomerge_consigne=""
  resume_nomerge_consigne=""
  verify_consigne=""
  lowrisk_consigne=""
  local current="" line
  while IFS= read -r line; do
    case "$line" in
      "@@CODE@@") current="code"; continue ;;
      "@@REVUE@@") current="review"; continue ;;
      "@@CORRECTION@@") current="fix"; continue ;;
      "@@SUFFIX@@") current="suffix"; continue ;;
      "@@OTHER@@") current="other"; continue ;;
      "@@RESUME@@") current="resume"; continue ;;
      "@@SANSMERGE@@") current="nomerge"; continue ;;
      "@@RESUMENOMERGE@@") current="resumenomerge"; continue ;;
      "@@VERIF@@") current="verif"; continue ;;
      "@@LOWRISK@@") current="lowrisk"; continue ;;
    esac
    case "$current" in
      code) code_instruction="${code_instruction:+$code_instruction }$line" ;;
      review) review_consigne="${review_consigne:+$review_consigne }$line" ;;
      fix) correction_consigne="${correction_consigne:+$correction_consigne }$line" ;;
      suffix) consigne_suffix="${consigne_suffix:+$consigne_suffix }$line" ;;
      other) other_consigne="${other_consigne:+$other_consigne }$line" ;;
      resume) resume_consigne="${resume_consigne:+$resume_consigne }$line" ;;
      nomerge) nomerge_consigne="${nomerge_consigne:+$nomerge_consigne }$line" ;;
      verif) verify_consigne="${verify_consigne:+$verify_consigne }$line" ;;
      lowrisk) lowrisk_consigne="${lowrisk_consigne:+$lowrisk_consigne }$line" ;;
      resumenomerge) resume_nomerge_consigne="${resume_nomerge_consigne:+$resume_nomerge_consigne }$line" ;;
    esac
  done <"$work_dir/consignes.txt"
  return 0
}

# --- plan --------------------------------------------------------------------

build_plan() {
  local jq_program
  IFS= read -r -d '' jq_program <<'JQ' || true
def lc: ascii_downcase;
def norm: (lc | sub("/+$"; "") | sub("\\.git$"; "") | sub("/+$"; ""));
def is_main: ((.repoUrl // "") | norm) as $u | ($u == "" or $u == ($repo | norm));
# Le dépôt principal garde --repo-url ; les autres sont sous le même propriétaire.
def url_of($name):
  ($repo | norm) as $m
  | ($m | sub("[^/]+$"; "")) as $owner
  | if ($owner + ($name | lc)) == $m then $repo else $owner + ($name | lc) end;
def is_active:
  ((.state // "") | lc) as $s
  | ($s != "completed" and $s != "cancelled" and $s != "canceled" and $s != "failed");
def title_pr_number:
  ([(.title // "")
    | match("\\[(?:REVUE|CORRIGE) PR-(?<n>[0-9]+)")
    | .captures[]
    | select(.name == "n")
    | .string]
   | .[0]) // null;
def open_pr($P; $n):
  ([$P[] | select((.number | tostring) == ($n | tostring))] | .[0]) // null;
def sha8($s):
  (($s // "") | split("") | .[0:8] | join(""));

($decision[0]) as $d
| ($linear[0].data.issues.nodes // []) as $issues
| ($tasks[0]) as $T
| ($pulls[0]) as $P
| ([$T[] | (.title // "")]) as $names
| ([$d.create_tasks[]?
    | . as $t
    | (($issues | map(select(.identifier == $t.identifier)) | .[0]) // {}) as $issue
    | ([($issue.labels.nodes // [])[] | (.name // "") | lc]) as $labels
    | {identifier: $t.identifier, name: $t.name, url: $t.url,
       description: ($t.description // ""),
       repo: $t.repo, repoUrl: url_of($t.repo),
       main: ((url_of($t.repo) | norm) == ($repo | norm)),
       # PLT-607 : agent:opus et agent:claude tournent sur l abonnement Claude (owner
       # workspace, Opus ou Sonnet) ; le défaut reste MiniMax text/strong (passerelle).
       model: (if ($labels | index("agent:opus")) != null then "opus"
               elif ($labels | index("agent:claude")) != null then "sonnet"
               else "text/strong" end)}]) as $cand_tasks
# PLT-542 : un ticket wip:optio écarté par une règle de dépôt ou de zone reçoit UN
# commentaire Linear, avec le nom de la règle et son motif (un terme de la liste
# des règles ou un nom de dépôt, jamais un extrait du ticket). Le marqueur lu
# dans les commentaires déjà posés empêche toute republication.
| ([$d.skipped[]?
    | select((.rule // "") != "")
    | . as $s
    | (($issues | map(select(.identifier == $s.id)) | .[0]) // null) as $i
    | select($i != null and ($i.id // "") != "")
    | ("optio-dispatch, écarté : " + $s.rule
       + (if ($s.motif // "") != "" then " (" + $s.motif + ")" else "" end)) as $marker
    | select(any($i.comments.nodes[]?; (.body // "") | contains($marker)) | not)
    | {identifier: $s.id, issueId: $i.id, key: $s.rule,
       body: ($marker + ". Le dispatch Optio n'a pas pris ce ticket : "
              + (if $s.rule == "zone interdite"
                 then "le ticket cite Proxmox ou Talos avec un apply, OpenTofu ou Terraform. Si aucun apply sur ce serveur n est demandé, reformule la mention ; sinon il reste hors Optio."
                 else "la ligne « Dépôt: <nom> » doit désigner un seul dépôt admis et configuré dans Optio."
                 end)
              + " Ce commentaire n'est posté qu'une fois.")}]) as $rejections
| ([$d.create_reviews[]?
    | . as $r
    | (open_pr($P; $r.prNumber)) as $p
    | select($p != null)
    | (sha8($p.head.sha)) as $sha
    | {prNumber: $r.prNumber, prUrl: $r.prUrl, sha8: $sha,
       name: ("[REVUE PR-" + ($r.prNumber | tostring) + " " + $sha + "]")}]) as $cand_reviews
| ([$d.create_fixes[]?
    | . as $f
    | (open_pr($P; $f.prNumber)) as $p
    | select($p != null)
    | {prNumber: $f.prNumber, prUrl: $f.prUrl, name: $f.name,
       attempt: ($f.attempt // 1)}]) as $cand_fixes
| ([$d.create_reviews[]?, $d.create_fixes[]?
    | . as $a
    | (open_pr($P; $a.prNumber)) as $p
    | select($p == null)
    | {id: ("PR-" + ($a.prNumber | tostring)),
       reason: "PR fermée ou mergée"}]) as $skip_closed_pr
| ($retries[0]) as $R
| ($resumes[0].eligible[0:$resume_places]) as $cand_resumes
| ($free - $review_retries - ($cand_resumes | length) - ($cand_reviews | length) - ($cand_fixes | length)
   | if . < 0 then 0 else . end) as $after_reviews
# PLT-607 : une ancienne tâche code/frontier (clé payante de la passerelle) n est jamais
# reprise : la clé `optio` n admet plus code/frontier et aucun travail ne bascule vers
# l API payante. Le ticket repart par une nouvelle tâche sur l abonnement.
| ([$R.eligible[] | select(.kind == "ticket") | . as $e
    | select(any($T[]; ((.id | tostring) == ($e.id | tostring))
        and ((.metadata.agentOptions.claudeModel // "") == "code/frontier")))
    | {id: .name, reason: "reprise code/frontier écartée : clé payante retirée, abonnement à la place"}]) as $skip_opus_retries
| ([$skip_opus_retries[] | .id]) as $skip_opus_retry_names
| ([$R.eligible[] | select(.kind == "ticket")
    | select(.name as $n | ($skip_opus_retry_names | index($n)) == null)]
   | .[0:$after_reviews]) as $ticket_retries
| ($after_reviews - ($ticket_retries | length)) as $task_places
| (([$R.eligible[] | select(.kind != "ticket")] | .[0:$review_retries]) + $ticket_retries) as $retryable
# PLT-580 : les vérifications RUNTIME passent avant les tickets sur les places restantes ; un ticket
# vérifié ne reçoit pas en plus une tâche de code.
| ([$verifications[0][] | select(.name as $n | ($names | index($n)) == null)] | .[0:$task_places]) as $verifs
| ([$verifs[] | .identifier]) as $verif_ids
| ($task_places - ($verifs | length)) as $task_places
| ([$T[]
    | select(is_active and is_main)
    | select(((.title // "") | test("^\\[(REVUE|CORRIGE) PR-[0-9]+")))
    | . as $w
    | ((title_pr_number) // (.prNumber // null)) as $n
    | select($n != null)
    | (open_pr($P; $n)) as $p
    | select($p == null)
    | {id: (.id | tostring), name: ($w.title // ""), prNumber: $n,
       reason: "PR fermée ou mergée"}] + $canceled_tickets[0]) as $cancels
# Optio ne sort jamais seul une tâche de « needs_attention ». Trois cas sont
# sans objet : une revue, correction ou reprise de PR terminée (elle n'ouvre
# jamais de PR) et une tâche de ce dépôt dont la PR est fermée ou mergée. Les
# tâches mergées sans PR détectée passent par les clôtures. Tout autre motif reste.
| ([$T[]
    | select(((.state // "") | lc) == "needs_attention")
    | . as $w
    | (title_pr_number) as $tn
    | (if ((.title // "") | startswith("[REPRISE ")) then
         (if ((.errorMessage // "") | test("did not open a pull request"))
          then {prNumber: null, reason: "reprise de PR terminée : aucune PR attendue"}
          else empty end)
       elif $tn != null and is_main then
         (if ((.errorMessage // "") | test("did not open a pull request"))
          then {prNumber: $tn, reason: "revue ou correction terminée : aucune PR attendue"}
          else empty end)
       elif ($closed_foreign[0] | index($w.id | tostring)) != null then
         {prNumber: ($w.prNumber // null), reason: "PR fermée ou mergée"}
       elif $tn == null and (((.repoUrl // "") | norm) == ($repo | norm))
            and ((.prNumber // 0) | tostring) != "0"
            and open_pr($P; .prNumber) == null then
         {prNumber: .prNumber, reason: "PR fermée ou mergée"}
       else empty end)
    | {id: ($w.id | tostring), name: ($w.title // ""), prNumber: .prNumber,
       reason: .reason, requires_state: "needs_attention"}]) as $stale
| ([$cand_tasks[], $cand_reviews[], $cand_fixes[]
    | . as $c
    | select(.name as $n | ($names | index($n)) != null)
    | {id: .name, reason: ("travail existant : " + .name)}]) as $skip_existing
| {
    verifications: $verifs,
    verdicts: $verdicts[0],
    tasks: ([$cand_tasks[] | . as $c | select(.name as $n | ($names | index($n)) == null)
             | select(.identifier as $i | ($verif_ids | index($i)) == null)]
            | .[0:$task_places]),
    reviews: [$cand_reviews[] | . as $c | select(.name as $n | ($names | index($n)) == null)],
    fixes: [$cand_fixes[] | . as $c | select(.name as $n | ($names | index($n)) == null)],
    resumes: [$cand_resumes[] | . as $c | select(.name as $n | ($names | index($n)) == null)
              | {name, identifier, repo, repoUrl, prNumber, prUrl, sha8}],
    closures: $closures[0],
    notices: ($notices[0] + $rejections + ($stale_notices[0] // []) + $verify_notices[0]),
    retries: [$retryable[] | {id, name, kind, prNumber, sha8, retryCount: .count, ceiling}],
    cancellations: (($stale + ([$cancels[] | select(.id as $i | all($stale[]; .id != $i))]))
                    | map(select(.id as $i | all($closures[0][]; .taskId != $i)))),
    skipped: ((($d.skipped // []) | map({id: (.id // ""), reason: (.reason // "")}))
              + $skip_existing + $skip_closed_pr + $R.skipped + $resumes[0].skipped
              + $skip_opus_retries
              + ($resumes[0].ready | map({id: (.repo + "#" + (.prNumber | tostring)),
                                          reason: "PR prête : le merge attend Paul ou le script de merge"})))
  }
JQ
  jq -n --slurpfile decision "$work_dir/decision.json" \
    --slurpfile linear "$work_dir/linear.json" \
    --slurpfile tasks "$work_dir/tasks.json" \
    --slurpfile pulls "$work_dir/pulls.json" \
    --slurpfile retries "$work_dir/retries.json" \
    --slurpfile resumes "$work_dir/resumes.json" \
    --slurpfile closures "$work_dir/closures.json" \
    --slurpfile notices "$work_dir/notices.json" \
    --slurpfile stale_notices "$work_dir/stale-notices.json" \
    --slurpfile verifications "$work_dir/verifications.json" \
    --slurpfile verify_notices "$work_dir/verify-notices.json" \
    --slurpfile verdicts "$work_dir/verdicts.json" \
    --slurpfile closed_foreign "$work_dir/closed-foreign.json" \
    --slurpfile canceled_tickets "$work_dir/canceled-tickets.json" \
    --argjson resume_places "$resume_places" \
    --argjson free "$free_places" \
    --argjson review_retries "$review_retries" \
    --arg repo "$repo_url" \
    "$jq_program" >"$work_dir/plan.json" || {
    warn "the plan could not be built"
    errors=$((errors + 1))
      return 1
  }
  return 0
}

# Les prompts sont ajoutés après le plan : les consignes ne sont téléchargées
# que lorsqu'il y a une création à faire. Un dépôt sans merge reçoit la
# consigne qui interdit le merge, pour la tâche de ticket comme pour la reprise.
build_prompts() {
  jq --arg code "$code_instruction" \
    --arg other "$other_consigne" \
    --arg nomerge "$nomerge_consigne" \
    --arg rev "$review_consigne" \
    --arg corr "$correction_consigne" \
    --arg suffix "$consigne_suffix" \
    --arg resume "$resume_consigne" \
    --arg resumenomerge "$resume_nomerge_consigne" \
    --arg verif "$verify_consigne" \
    --argjson pi_admissions "$pi_admissions" \
    --arg main_repo "$(basename "${repo_url%.git}" | tr '[:upper:]' '[:lower:]')" \
    --arg repo_base "${repo_url%/*}" \
    --argjson pi_roles "$pi_roles" \
    --argjson low "$LOW_RISK_JSON" \
    --arg lowc "$lowrisk_consigne" \
    --argjson no_merge "$no_merge_json" '
    # PLT-639 : clause faible risque, ajoutée après la consigne sans merge de son dépôt.
    def low_clause($repo; $pr):
      ($repo | ascii_downcase) as $r
      | if $lowc == "" or $low[$r] == null or ($no_merge | index($r)) == null then ""
        else "\n\n" + ($lowc | gsub("\\bN\\b(?![^ ,.;:)])"; $pr)
                     | split("CHEMINS-AUTORISES") | join($low[$r].allow | join(", "))
                     | split("pulls/N/") | join("pulls/" + $pr + "/")
                     | split("REPO") | join($repo))
        end;
    .resumes |= map(. as $s
      | (if (($no_merge | index((($s.repo // "") | ascii_downcase))) != null)
         then $resumenomerge else $resume end) as $consigne
      | .prompt = ($consigne | gsub("\\bN\\b(?![^ ,.;:)])"; ($s.prNumber | tostring))
                   | split("IDENTIFIANT") | join($s.identifier)
                   | split("REPO") | join($s.repo))
                  + low_clause($s.repo // ""; ($s.prNumber | tostring)))
    | .verifications |= map(. as $v
      # PLT-684 : la verification d une PR de depot admis sur Pi tourne sur Pi, dans ce depot, avec le
      # role post-merge-verifier (lecture seule ; sans acces suffisant, le verdict est NOT_PROVEN).
      | (($v.prUrl | sub("^https://github\\.com/[^/]+/"; "") | split("/")[0]) // "") as $pr_repo
      | (($v.prUrl | ascii_downcase | startswith(($repo_base | ascii_downcase) + "/"))) as $own
      | (if $own and ($pi_roles | index("post-merge-verifier")) != null
         then ($pi_admissions[$pr_repo | ascii_downcase] // null) else null end) as $pi
      | (if $pi == null or $pr_repo == "" then {}
         else {repo: ($pr_repo | ascii_downcase), repoUrl: ($repo_base + "/" + $pr_repo), main: false,
               agentType: "pi", pi: $pi, role: "post-merge-verifier"} end) as $on_pi
      | . + $on_pi
      | .prompt = (if $pi == null then "" else "Rôle Pi : post-merge-verifier (lecture seule)\n" end
                   + $v.identifier + "\n" + ($v.url // "") + "\n\n<ticket>\n"
                   + ($v.description // "") + "\n</ticket>\n\nPR mergée : " + $v.prUrl + "\n\n"
                   + ($verif | split("IDENTIFIANT") | join($v.identifier))))
    | .tasks |= map(. as $t
      # PLT-607 : un ticket agent:claude ou agent:opus reste sur Claude Code (abonnement).
      | (if $t.model == "text/strong" then ($pi_admissions[($t.repo | ascii_downcase)] // null)
         else null end) as $pi
      | ($pi != null or ($no_merge | index(($t.repo | ascii_downcase))) != null) as $pr_only
      | (if $pr_only then $nomerge
         elif $t.main then $code
         else $other end) as $consigne
      | . + (if $pi == null then {} else {agentType: "pi", pi: $pi} end)
      | .prompt = ($t.identifier + "\n" + ($t.url // "") + "\n\n<ticket>\n"
                   + ($t.description // "") + "\n</ticket>\n\n"
                   + (if $t.main and ($pr_only | not)
                      then ($consigne | split("(IDENTIFIANT)") | join("(" + $t.identifier + ")"))
                      else ($consigne | split("IDENTIFIANT") | join($t.identifier)
                            | split("REPO") | join($t.repo))
                      end)
                   + (if $pr_only then low_clause($t.repo; "<numéro de ta PR>") else "" end)))
    | .reviews |= map(. as $r
      | .prompt = (($rev | gsub("\\bN\\b"; ($r.prNumber | tostring))) + "\n\n" + $suffix))
    | .fixes |= map(. as $f
      | ($pi_admissions[$main_repo] // null) as $pi
      | . + (if $pi == null then {} else {agentType: "pi", pi: $pi} end)
      | .prompt = (($corr | gsub("\\bN\\b"; ($f.prNumber | tostring))) + "\n\n" + $suffix))
  ' "$work_dir/plan.json" >"$work_dir/plan.tmp"
  mv "$work_dir/plan.tmp" "$work_dir/plan.json"
}

plan_count() {
  jq -r "[.tasks, .reviews, .fixes, .resumes, .verifications | length] | add" "$work_dir/plan.json"
}

# Toute action à créer, reprises et annulations comprises.
plan_count_all() {
  jq -r '[.tasks, .reviews, .fixes, .resumes, .verifications, .retries, .cancellations, .closures]
         | map(if type == "array" then length else 0 end) | add' \
    "$work_dir/plan.json"
}

remove_from_plan() {
  local section=$1 name=$2
  # A task title is not bounded to Linux's per-argument limit (128 KiB). Keep
  # it in a temporary file instead of passing it to jq as --arg.
  printf '%s' "$name" >"$work_dir/remove-plan-name"
  jq --arg s "$section" --rawfile n "$work_dir/remove-plan-name" \
    '.[$s] |= map(select(.name != $n))' \
    "$work_dir/plan.json" >"$work_dir/plan.tmp"
  mv "$work_dir/plan.tmp" "$work_dir/plan.json"
}

# PLT-639 : la consigne REVUE merge. Un dépôt principal sans merge LLM ne reçoit ni revue ni
# relance de revue.
drop_no_merge_reviews() {
  local main="${repo_url%/}"
  main="${main%.git}"
  main="${main##*/}"
  is_no_merge_repo "$main" || return 0
  jq --arg reason "dépôt principal sans merge LLM : aucune revue qui mergerait (PLT-639)" '
    .skipped += ([.reviews[]?, (.retries[]? | select(.kind == "review"))]
                 | map({id: .name, reason: $reason}))
    | .reviews = [] | .retries = [(.retries // [])[] | select(.kind != "review")]' \
    "$work_dir/plan.json" >"$work_dir/plan.tmp"
  mv "$work_dir/plan.tmp" "$work_dir/plan.json"
}

add_skip() {
  # Keep potentially long ticket/work names out of argv (Linux caps one arg
  # at 128 KiB). jq reads them through temporary files instead.
  printf '%s' "$1" >"$work_dir/add-skip-id"
  printf '%s' "$2" >"$work_dir/add-skip-reason"
  jq --rawfile id "$work_dir/add-skip-id" --rawfile reason "$work_dir/add-skip-reason" \
    '.skipped += [{id: $id, reason: $reason}]' \
    "$work_dir/plan.json" >"$work_dir/plan.tmp"
  mv "$work_dir/plan.tmp" "$work_dir/plan.json"
}

# --- écritures ----------------------------------------------------------------

refresh_task_names() {
  if ! http_request GET "$api_url/api/tasks?limit=$TASKS_LIMIT" "$work_dir/optio-headers"; then
    api_error "Optio" "$HTTP_ERROR"
    return 1
  fi
  task_names="$(jq -c '[if type == "array" then .[]
                             elif (.tasks? | type) == "array" then .tasks[]
                             else empty end | (.title // "")]' "$HTTP_BODY")"
  return 0
}

# L'état réel des travaux est relu avant une reprise : la tâche peut avoir
# changé entre la lecture initiale et l'application du plan.
refresh_task_states() {
  if ! http_request GET "$api_url/api/tasks?limit=$TASKS_LIMIT" "$work_dir/optio-headers"; then
    api_error "Optio" "$HTTP_ERROR"
    return 1
  fi
  if ! jq -e . "$HTTP_BODY" >/dev/null 2>&1; then
    api_error "Optio" "the response is not JSON"
    return 1
  fi
  jq 'if type == "array" then . elif (.tasks? | type) == "array" then .tasks else [] end' \
    "$HTTP_BODY" >"$work_dir/tasks-now.json"
  return 0
}

# Une reprise n'a lieu que si la tâche est toujours en échec, encore utile et
# sous son plafond. La raison du refus est écrite sur la sortie standard ; le
# code de retour vaut 0 quand la reprise est refusée.
retry_blocked_reason() {
  local entry=$1 id task state number kind sha ceiling count own
  id="$(jq -r '.id' <<<"$entry")"
  kind="$(jq -r '.kind' <<<"$entry")"
  ceiling="$(jq -r '.ceiling' <<<"$entry")"
  task="$(jq -c --arg id "$id" '[.[] | select((.id | tostring) == $id)] | .[0] // empty' \
    "$work_dir/tasks-now.json")"
  if [ -z "$task" ]; then
    printf '%s' "la tâche n'existe plus"
    return 0
  fi
  # PLT-639 : /retry rejoue la consigne enregistrée, qui peut ordonner un merge.
  if [ "$kind" = ticket ] && jq -e --argjson admit "$pi_admit_json" '
      ((.repoUrl // "") | ascii_downcase | sub("/+$"; "") | sub("\\.git$"; "") | split("/") | last) as $r
      | .agentType != "pi" and ($admit | index($r)) != null' <<<"$task" >/dev/null; then
    printf '%s' "$NO_RETRY_REASON"
    return 0
  fi
  state="$(jq -r '(.state // "") | ascii_downcase' <<<"$task")"
  if [ "$state" != "failed" ]; then
    printf '%s' "la tâche n'est plus en échec"
    return 0
  fi
  if [ "$kind" = "ticket" ]; then
    number="$(jq -r '(.prNumber // null) | if . == null or . == 0 then "" else tostring end' <<<"$task")"
    own="$(jq -r --arg main "$repo_url" '
      def norm: (ascii_downcase | sub("/+$"; "") | sub("\\.git$"; "") | sub("/+$"; ""));
      ((.repoUrl // "") | norm) as $u | $u == "" or $u == ($main | norm)' <<<"$task")"
    if [ -n "$number" ] && [ "$own" = true ]; then
      if pr_is_open "$number"; then
        printf '%s' "la tâche a déjà une PR ouverte"
      else
        printf '%s' "PR fermée ou mergée"
      fi
      return 0
    fi
    if [ -n "$number" ] || [ -n "$(jq -r '.prUrl // ""' <<<"$task")" ]; then
      printf '%s' "la tâche a déjà une PR"
      return 0
    fi
  else
    number="$(jq -r '.prNumber' <<<"$entry")"
    sha="$(jq -r '.sha8 // ""' <<<"$entry")"
    if ! pr_is_open "$number"; then
      printf '%s' "PR fermée ou mergée"
      return 0
    fi
    if [ -n "$sha" ] && ! jq -e --arg n "$number" --arg sha "$sha" \
      'any(.[]; (.number | tostring) == $n and (((.head.sha // "") | .[0:8]) == $sha))' \
      "$work_dir/pulls.json" >/dev/null; then
      printf '%s' "la PR a une nouvelle tête"
      return 0
    fi
  fi
  count="$(jq -r '(.retryCount // 0) | if type == "number" then . else 0 end' <<<"$task")"
  if [ "$count" -ge "$ceiling" ]; then
    printf '%s' "reprise au plafond"
    return 0
  fi
  return 1
}

create_task() {
  local name=$1 prompt=$2 model=$3 repo=$4 agent_type=$5 native=false
  # PLT-773 : les tâches Pi de ticket sont natives ; une revue ou une correction ne l'est
  # jamais. PLT-915 : une tâche Claude Code de ticket d'un dépôt qui n'est pas le dépôt
  # principal est native aussi : Optio reprend seul sa PR rouge ou en conflit, le dispatch
  # n'y crée pas de REPRISE (il ferait doublon). Celle du dépôt principal ne l'est pas :
  # sa PR a la voie de correction du dispatch ([CORRIGE PR-N]), que la reprise native
  # doublerait.
  if [ "${6:-}" = tasks ] && is_native_resume_repo "$repo" &&
    { [ "$agent_type" = pi ] || ! is_main_repo "$repo"; }; then native=true; fi
  jq -n --arg title "$name" --arg prompt "$prompt" --arg repo "$repo" \
    --arg model "$model" --arg agent "$agent_type" --arg credential "$pi_credential_id" \
    --argjson native "$native" \
    '{title: $title, prompt: $prompt, repoUrl: $repo, agentType: $agent,
      autoMerge: false, autoResume: $native}
     # PLT-607 : sonnet / opus = abonnement Claude. Une tâche de l organisation (owner
     # workspace) ne reçoit ni la connexion privée de la passerelle ni les secrets de
     # Paul : Optio y injecte le jeton d abonnement (CLAUDE_AUTH_MODE global oauth-token).
     # Pi et text/strong restent à Paul (owner me) : la passerelle et le credential Pi
     # sont privés (invalid_gateway_binding sinon, agent-harness#170).
     + {owner: (if $agent != "pi" and ($model == "sonnet" or $model == "opus")
                then "workspace" else "me" end)}
     + (if $agent == "pi" then {maxRetries: 0,
          metadata: {agentOptions: {piModel: $model, credential: ("secret:" + $credential)}}}
        else {metadata: {agentOptions: {claudeModel: $model,
                                        claudeContextWindow: "200k",
                                        claudeEffort: "medium"}}} end)' \
    >"$work_dir/create.json"
  if ! http_request POST "$api_url/api/tasks" "$work_dir/optio-headers" "$work_dir/create.json"; then
    api_error "Optio" "$HTTP_ERROR"
    return 1
  fi
  return 0
}

post_action() {
  # post_action <chemin> <identifiant>
  local path=$1 id=$2
  printf '%s' '{}' >"$work_dir/empty.json"
  if ! http_request POST "$api_url/api/tasks/$id/$path" "$work_dir/optio-headers" "$work_dir/empty.json"; then
    api_error "Optio" "$HTTP_ERROR"
    return 1
  fi
  return 0
}

# L'état réel des PR est relu avant les créations de revue et de correction.
recheck_pr_candidates() {
  local section entry number
  for section in reviews fixes; do
    jq -c ".${section}[]" "$work_dir/plan.json" >"$work_dir/recheck.ndjson"
    while IFS= read -r entry; do
      [ -n "$entry" ] || continue
      number="$(jq -r '.prNumber' <<<"$entry")"
      if ! pr_is_open "$number"; then
        remove_from_plan "$section" "$(jq -r '.name' <<<"$entry")"
        add_skip "PR-$number" "PR fermée ou mergée"
      fi
    done <"$work_dir/recheck.ndjson"
  done
  # Une PR d'un autre dépôt sortie de la liste d'Optio n'est plus reprise.
  jq -n --slurpfile prs "$work_dir/open-prs.json" --slurpfile plan "$work_dir/plan.json" '
    [$prs[0][] | .url] as $open
    | $plan[0]
    | [.resumes[] | select(.prUrl as $u | ($open | index($u)) == null)] as $gone
    | .resumes -= $gone
    | .skipped += [$gone[] | {id: .name, reason: "PR fermée ou mergée"}]' \
    >"$work_dir/plan.tmp"
  mv "$work_dir/plan.tmp" "$work_dir/plan.json"
}

# Linear d'abord, puis l'annulation : une écriture refusée laisse la tâche en
# place pour le passage suivant. Le commentaire précède le changement d'état.
apply_closure() {
  local entry=$1 id
  id="$(jq -r '.taskId' <<<"$entry")"
  refresh_task_states || return 1
  jq -e --arg id "$id" \
    'any(.[]; (.id | tostring) == $id and ((.state // "") | ascii_downcase) == "needs_attention")' \
    "$work_dir/tasks-now.json" >/dev/null || return 1
  if [ "$(jq -r '.comment // ""' <<<"$entry")" != "" ]; then
    linear_comment "$(jq -r '.issueId' <<<"$entry")" "$(jq -r '.comment' <<<"$entry")" || return 1
  fi
  post_action cancel "$id"
}

# Le ticket dont la tâche vient d'être créée passe à « In Progress » (état de type
# started). Il sort ainsi de la requête d'entrée (backlog, unstarted) : plus de
# double prise, et le tableau montre l'état réel. Une écriture refusée est
# comptée et n'arrête rien : la tâche existe déjà.
start_ticket() {
  local identifier=$1 ids
  ids="$(jq -r --arg id "$identifier" '
    ((.data.issues.nodes // []) | map(select(.identifier == $id)) | .[0] // {}) as $i
    | ([($i.team.states.nodes // [])[] | select(.type == "started")]
       | (map(select(.name == "In Progress")) + .) | .[0].id // "") as $state
    | if ($i.id // "") != "" and $state != "" then $i.id + " " + $state else empty end' \
    "$work_dir/linear.json" 2>/dev/null)" || return 0
  [ -n "$ids" ] || return 0
  jq -n --arg id "${ids% *}" --arg state "${ids#* }" '{
    query: "mutation OptioStart($id: String!, $stateId: String!) { issueUpdate(id: $id, input: {stateId: $stateId}) { success } }",
    variables: {id: $id, stateId: $state}}' >"$work_dir/linear-write.json"
  if ! linear_send "$work_dir/linear-write.json"; then
    warn "ticket $identifier : passage à In Progress refusé, la tâche existe"
  fi
}

linear_comment() {
  jq -n --arg issue "$1" --arg body "$2" '{
    query: "mutation OptioNote($issueId: String!, $body: String!) { commentCreate(input: {issueId: $issueId, body: $body}) { success } }",
    variables: {issueId: $issue, body: $body}}' >"$work_dir/linear-write.json"
  linear_send "$work_dir/linear-write.json"
}

apply_followups() {
  local entry
  jq -c '.closures[]' "$work_dir/plan.json" >"$work_dir/apply-closures.ndjson"
  while IFS= read -r entry; do
    [ -n "$entry" ] || continue
    if apply_closure "$entry"; then
      closed=$((closed + 1))
    else
      remove_from_plan closures "$(jq -r '.name' <<<"$entry")"
      add_skip "$(jq -r '.name' <<<"$entry")" "clôture non faite : état changé ou écriture refusée"
    fi
  done <"$work_dir/apply-closures.ndjson"
  apply_verdicts
  jq -c '.notices[]' "$work_dir/plan.json" >"$work_dir/apply-notices.ndjson"
  while IFS= read -r entry; do
    [ -n "$entry" ] || continue
    if linear_comment "$(jq -r '.issueId' <<<"$entry")" "$(jq -r '.body' <<<"$entry")"; then
      notices=$((notices + 1))
    fi
  done <"$work_dir/apply-notices.ndjson"
}

# PLT-580 : le verdict d'une tâche de vérification. Commentaire d'abord ; une écriture refusée laisse
# la tâche en place pour le passage suivant. La tâche restée en needs_attention est ensuite annulée.
apply_verdicts() {
  local entry id state
  jq -c '.verdicts[]?' "$work_dir/plan.json" >"$work_dir/apply-verdicts.ndjson"
  while IFS= read -r entry; do
    [ -n "$entry" ] || continue
    id="$(jq -r '.taskId' <<<"$entry")"
    if [ "$(jq -r '.comment // ""' <<<"$entry")" != "" ]; then
      linear_comment "$(jq -r '.issueId' <<<"$entry")" "$(jq -r '.comment' <<<"$entry")" || continue
      notices=$((notices + 1))
      if [ "$(jq -r '.done' <<<"$entry")" = true ]; then
        jq -n --argjson e "$entry" '{
          query: "mutation OptioDone($id: String!, $stateId: String!) { issueUpdate(id: $id, input: {stateId: $stateId}) { success } }",
          variables: {id: $e.issueId, stateId: $e.stateId}}' >"$work_dir/linear-write.json"
        if linear_send "$work_dir/linear-write.json"; then closed=$((closed + 1)); fi
      fi
      if [ "$(jq -r '.labelId // ""' <<<"$entry")" != "" ]; then
        jq -n --argjson e "$entry" '{
          query: "mutation OptioFlag($id: String!, $labelId: String!) { issueAddLabel(id: $id, labelId: $labelId) { success } }",
          variables: {id: $e.issueId, labelId: $e.labelId}}' >"$work_dir/linear-write.json"
        linear_send "$work_dir/linear-write.json" || true
      fi
    fi
    state="$(jq -r '.state' <<<"$entry")"
    if [ "$state" = needs_attention ]; then
      post_action cancel "$id" || true
    fi
  done <"$work_dir/apply-verdicts.ndjson"
}

# PLT-659 : la liste des PR ouvertes est lue en début de passage, et celle d'Optio peut avoir
# du retard ; une PR peut être mergée entre-temps ([CORRIGE PR-2324 1] créée à 13:00, PR
# mergée à 12:59). Une revue, une correction ou une reprise relit donc l'état en direct de sa
# PR (API Optio, lu sur GitHub) juste avant sa création. Vrai seulement si la PR est dite
# fermée ou mergée ; une lecture impossible ne retient rien (les règles habituelles valent).
pr_gone_now() {
  local section=$1 entry=$2 url
  case "$section" in reviews | fixes | resumes) ;; *) return 1 ;; esac
  url="$(jq -r '.prUrl // ""' <<<"$entry")"
  [ -n "$url" ] || return 1
  live_status "$url" || return 1
  jq -es 'length == 1 and (.[0].prState | type == "string") and .[0].prState != "open"' \
    "$HTTP_BODY" >/dev/null 2>&1
}

# Une création ou une reprise refusée par l'API est comptée et n'arrête pas les
# suivantes ; une lecture impossible arrête le passage.
apply_creations() {
  # apply_creations <section> ; le compteur est tenu par l'appelant.
  local section=$1 entry name prompt model repo agent_type
  applied=0
  jq -c ".${section}[]" "$work_dir/plan.json" >"$work_dir/apply-$section.ndjson"
  while IFS= read -r entry; do
    [ -n "$entry" ] || continue
    name="$(jq -r '.name' <<<"$entry")"
    prompt="$(jq -r '.prompt' <<<"$entry")"
    model="$(jq -r '.model // "text/strong"' <<<"$entry")"
    repo="$(jq -r --arg main "$repo_url" '.repoUrl // $main' <<<"$entry")"
    agent_type="$(jq -r '.agentType // "claude-code"' <<<"$entry")"
    if ! refresh_task_names; then return 1; fi
    if jq -e --arg n "$name" 'index($n) != null' <<<"$task_names" >/dev/null; then
      remove_from_plan "$section" "$name"
      add_skip "$name" "travail existant : $name"
      continue
    fi
    if pr_gone_now "$section" "$entry"; then
      remove_from_plan "$section" "$name"
      add_skip "$name" "PR fermée ou mergée (relue juste avant la création)"
      continue
    fi
    if ! create_task "$name" "$prompt" "$model" "$repo" "$agent_type" "$section"; then
      remove_from_plan "$section" "$name"
      add_skip "$name" "création refusée par Optio : $HTTP_ERROR"
      continue
    fi
    applied=$((applied + 1))
    if [ "$section" = tasks ]; then
      start_ticket "$(jq -r '.identifier // ""' <<<"$entry")"
    fi
  done <"$work_dir/apply-$section.ndjson"
  return 0
}

apply_retries() {
  # apply_retries <filtre jq sur la reprise>
  local filter=$1 entry name id reason
  jq -c ".retries[] | select($filter)" "$work_dir/plan.json" >"$work_dir/apply-retries.ndjson"
  while IFS= read -r entry; do
    [ -n "$entry" ] || continue
    id="$(jq -r '.id' <<<"$entry")"
    name="$(jq -r '.name' <<<"$entry")"
    if ! refresh_task_states; then return 1; fi
    reason=""
    if reason="$(retry_blocked_reason "$entry")"; then
      remove_from_plan retries "$name"
      add_skip "$name" "$reason"
      continue
    fi
    if ! post_action retry "$id"; then
      remove_from_plan retries "$name"
      add_skip "$name" "reprise refusée par Optio : $HTTP_ERROR"
      continue
    fi
    retried=$((retried + 1))
  done <"$work_dir/apply-retries.ndjson"
  return 0
}

apply_plan() {
  local entry name id

  # L'état réel des PR est relu juste avant les écritures.
  if [ "$(plan_count_all)" != "0" ]; then
    if ! fetch_pr_state; then return 1; fi
    recheck_pr_candidates
  fi

  # Revues et corrections d'abord, puis les tickets.
  apply_retries '.kind != "ticket"' || return 1
  apply_creations reviews || return 1
  reviews_created=$applied
  apply_creations fixes || return 1
  fixes_created=$applied
  apply_creations resumes || return 1
  resumed=$applied
  apply_creations verifications || return 1
  verified=$applied
  apply_retries '.kind == "ticket"' || return 1
  apply_creations tasks || return 1
  created=$applied

  # Annulations : travaux d'une PR fermée ou mergée, attentes sans objet.
  jq -c '.cancellations[]' "$work_dir/plan.json" >"$work_dir/apply-cancellations.ndjson"
  while IFS= read -r entry; do
    [ -n "$entry" ] || continue
    id="$(jq -r '.id' <<<"$entry")"
    if [ "$(jq -r '.requires_state // ""' <<<"$entry")" = "needs_attention" ]; then
      if ! refresh_task_states; then return 1; fi
      if ! jq -e --arg id "$id" \
        'any(.[]; (.id | tostring) == $id and ((.state // "") | ascii_downcase) == "needs_attention")' \
        "$work_dir/tasks-now.json" >/dev/null; then
        name="$(jq -r '.name' <<<"$entry")"
        remove_from_plan cancellations "$name"
        add_skip "$name" "la tâche n'attend plus d'intervention"
        continue
      fi
    fi
    if [ "$(jq -r '.identifier // ""' <<<"$entry")" != "" ] && ! canceled_ticket_still_valid "$entry"; then
      name="$(jq -r '.name' <<<"$entry")"
      remove_from_plan cancellations "$name"
      add_skip "$name" "ticket rouvert ou illisible avant annulation"
      continue
    fi
    if ! post_action cancel "$id"; then continue; fi
    cancelled=$((cancelled + 1))
  done <"$work_dir/apply-cancellations.ndjson"

  apply_followups
  return 0
}

# --- sortie -------------------------------------------------------------------

emit_output() {
  local plan="$work_dir/plan.json"
  if [ ! -f "$plan" ]; then
    jq -n --argjson apply "$apply_mode" \
      '{mode: (if $apply then "apply" else "dry-run" end), apply: $apply,
        tasks: [], reviews: [], fixes: [], resumes: [], closures: [], notices: [],
        verifications: [], verdicts: [],
        retries: [], cancellations: [],
        skipped: []}' >"$plan"
  fi
  skipped="$(jq '.skipped | length' "$plan")"
  jq -c --argjson apply "$apply_mode" --argjson breaker "$pi_breaker_suspended" \
    --argjson merges "$pi_merge_decisions" '
    {mode: (if $apply then "apply" else "dry-run" end), apply: $apply,
     tasks: .tasks, reviews: .reviews, fixes: .fixes, resumes: .resumes,
     verifications: .verifications, verdicts: .verdicts,
     closures: .closures, notices: .notices, retries: .retries,
     cancellations: .cancellations, skipped: .skipped,
     pi_breaker: $breaker, pi_merge: $merges}
  ' "$plan"
  jq --compact-output -n --argjson tickets_read "$tickets_read" --argjson created "$created" \
    --argjson reviews "$reviews_created" --argjson fixes "$fixes_created" \
    --argjson retried "$retried" --argjson cancelled "$cancelled" \
    --argjson skipped "$skipped" --argjson errors "$errors" \
    --argjson resumed "$resumed" --argjson closed "$closed" --argjson notices "$notices" \
    --argjson verified "$verified" \
    '{tickets_read: $tickets_read, created: $created, reviews: $reviews,
      fixes: $fixes, retried: $retried, cancelled: $cancelled,
      skipped: $skipped, errors: $errors, resumed: $resumed, closed: $closed,
      notices: $notices, verified: $verified}'
}

# --- coupe-circuit Pi (PLT-691) ------------------------------------------------

# Les trois fichiers du coupe-circuit : le dossier donné, sinon celui du script, sinon main.
# Résultat dans pi_breaker_path ; un fichier manquant ou illisible est un refus (échec fermé).
resolve_pi_breaker() {
  local f dir=""
  pi_breaker_path=""
  if [ -n "$pi_breaker_dir" ]; then
    dir=$pi_breaker_dir
  elif [ -f "$script_dir/pi-breaker.sh" ] && [ -f "$script_dir/pi-breaker-policy.json" ] \
    && [ -f "$script_dir/pi-breaker-lifts.json" ]; then
    dir=$script_dir
  fi
  if [ -z "$dir" ]; then
    dir="$work_dir/breaker"
    mkdir -p "$dir"
    for f in "${BREAKER_FILES[@]}"; do
      download_to "$GITHUB_RAW_BASE/scripts/optio/$f" "$dir/$f" || return 1
    done
  fi
  for f in "${BREAKER_FILES[@]}"; do
    [ -r "$dir/$f" ] || return 1
  done
  pi_breaker_path=$dir
}

# Événements du coupe-circuit : les tâches Pi des dépôts admis, lues dans /api/tasks. Un échec
# fonctionnel, un 429 non reconnu, une panne d'infrastructure ou un quota reconnu ; un succès est
# une tâche terminée dont la PR est lue « mergée » (pr_confirm_merged, état d'Optio, non déclaré par le
# worker). Une tâche en attente (needs_attention) compte comme un échec fonctionnel.
pi_breaker_events() {
  jq -c --argjson admit "$pi_admit_json" --arg nopr "$NO_PR_PATTERN" --arg suffix "$VERIFY_SUFFIX" --arg base "${repo_url%/*}" \
    --slurpfile policy "$pi_breaker_path/pi-breaker-policy.json" "$quota_module"'
    def ts: ((. // "") | tostring | sub("\\.[0-9]+Z$"; "Z")) as $t
      | if ($t | test("\\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\\z")) then $t else null end;
    # Un marqueur stderr seul ne suffit pas : la décision de Paul nomme la tâche et sa création.
    # Format relevé le 2026-12-12 (GET Optio) sur 6f3d9628… et ebb3d47b… : errorMessage vaut exactement
    # « Exit code: 78\n\nAgent stderr (last 8 KB):\n{"type":"factory_pi_rejected","reason":"invalid_gateway_binding"} »,
    # sans retour final ; createdAt porte des millisecondes, retirées par ts. Tout écart reste un échec.
    def adjudicated_rejection($repo; $message):
      . as $task
      | (($task.prUrl // "") == "")
        and any($policy[0].admission_rejections[]?;
            .repo == $repo and .task_id == $task.id and .created_at == ($task.createdAt | ts))
        and ($message | split("\n\nAgent stderr (last 8 KB):\n")
          | length == 2 and .[0] == "Exit code: 78"
            and ((try (.[1] | fromjson) catch null)
              == {type: "factory_pi_rejected", reason: "invalid_gateway_binding"}));
    [.[] | select((.agentType // "") == "pi")
     | ((.repoUrl // "") | sub("/+$"; "") | sub("\\.git$"; "") | split("/") | last // "" | ascii_downcase) as $repo
     | select($admit | index($repo) != null)
     | ((.state // "") | ascii_downcase) as $st
     # Une verification RUNTIME sans PR peut etre annulee plus loin dans le passage :
     # seul son echec franc compte, jamais son attente.
     | select(((.title // "") | contains($suffix) | not) or $st == "failed")
     | ((.errorMessage // "") | tostring) as $m
     | (($m | split("Agent stderr")[0]) // "") as $head
     | ((.completedAt // .updatedAt // .startedAt) | ts) as $t
     | (if $st == "failed" or $st == "needs_attention" then
          # PLT-750 : une cause Pi inconnue reste « quota_unrecognized ».
          (if ($m | quota_pi_anchored) then "quota"
           elif ($head | test("\\b429\\b")) then "quota_unrecognized"
           elif ($head | test("Timed out waiting for pod|Pod needs recovery|Pod is recovering")) then "infra"
           elif ($m | test("error_max_turns")) then "budget"
           elif ($head | test($nopr)) then "no_pr"
           elif $st == "failed" and adjudicated_rejection($repo; $m) then "admission_rejected"
           else "functional_failure" end)
        elif $st == "completed"
             and ((.prUrl // "") | tostring | ascii_downcase
                  | startswith(($base | ascii_downcase) + "/" + $repo + "/pull/")) then "success"
        else null end) as $kind
     | select($kind != null and $t != null and ((.id // "") | tostring | length) > 0)
     | {repo: $repo, task_id: (.id | tostring), finished_at: $t, kind: $kind,
        source: (if $kind == "success" then "optio-merged" else "optio-state" end), detail: $st}
       + (if $kind == "success" then {pr_url: (.prUrl | tostring)} else {} end)]' \
    "$work_dir/tasks.json"
}

# Ne garde un succès que si la PR est mergée selon Optio (20 lectures au plus par passage) ;
# un succès non confirmé n'existe pas : il ne coupe aucune série d'échecs.
pr_confirm_merged() {
  local in=$1 out=$2 entry reads=0
  : >"$work_dir/breaker-confirmed.ndjson"
  while IFS= read -r entry; do
    [ -n "$entry" ] || continue
    if [ "$(jq -r '.kind' <<<"$entry")" = success ]; then
      reads=$((reads + 1))
      [ "$reads" -le 20 ] || continue
      pr_status "$(jq -r '.pr_url' <<<"$entry")" || continue
      [ "$(jq -r '.prState' "$work_dir/pr-status.json")" = merged ] || continue
    fi
    jq -c 'del(.pr_url)' <<<"$entry" >>"$work_dir/breaker-confirmed.ndjson"
  done < <(jq -c '.[]' "$in")
  jq -s '.' "$work_dir/breaker-confirmed.ndjson" >"$out"
}

# Retire de l'admission Pi les dépôts que pi-breaker.sh suspend ; ne jamais en ajouter. Toute
# erreur (fichier, politique, événement, sortie illisible) désactive Pi pour le passage.
apply_pi_breaker() {
  pi_breaker_suspended='{}'
  [ "$pi_admissions" != '{}' ] || return 0
  local now allowed name reason
  if ! resolve_pi_breaker; then
    disable_pi "the Pi circuit breaker files are not readable"
    return 0
  fi
  now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  if ! pi_breaker_events >"$work_dir/breaker-raw.json" 2>/dev/null \
    || ! pr_confirm_merged "$work_dir/breaker-raw.json" "$work_dir/breaker-events.json"; then
    disable_pi "the Pi circuit breaker events could not be built"
    return 0
  fi
  printf '{"schema":1,"suspended":{}}\n' >"$work_dir/breaker-state.json"
  if ! bash "$pi_breaker_path/pi-breaker.sh" evaluate --events "$work_dir/breaker-events.json" \
    --now "$now" --state "$work_dir/breaker-state.json" --lifts "$pi_breaker_path/pi-breaker-lifts.json" \
    --policy "$pi_breaker_path/pi-breaker-policy.json" >"$work_dir/breaker-next.json" 2>"$work_dir/breaker-err"; then
    disable_pi "the Pi circuit breaker refused its input ($(tr '\n' ' ' <"$work_dir/breaker-err" | cut -c1-200))"
    return 0
  fi
  jq -c 'keys' <<<"$pi_admissions" >"$work_dir/breaker-admit.json"
  if ! allowed="$(bash "$pi_breaker_path/pi-breaker.sh" filter --admit "$work_dir/breaker-admit.json" \
    --state "$work_dir/breaker-next.json" 2>/dev/null)" || ! jq -e 'type == "array"' <<<"$allowed" >/dev/null; then
    disable_pi "the Pi circuit breaker filter failed"
    return 0
  fi
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    reason="$(jq -r --arg n "$name" '.suspended[$n] | "\(.rule): \(.reason)"' "$work_dir/breaker-next.json")"
    warn "Pi circuit breaker: $name is suspended ($reason), its new tasks stay on Claude Code"
    pi_breaker_suspended="$(jq -c --arg n "$name" --slurpfile s "$work_dir/breaker-next.json" \
      '. + {($n): ($s[0].suspended[$n] | {since, rule, reason, tasks})}' <<<"$pi_breaker_suspended")"
    pi_admissions="$(jq -c --arg n "$name" 'del(.[$n])' <<<"$pi_admissions")"
  done < <(jq -r --argjson allowed "$allowed" 'keys[] | select(. as $k | $allowed | index($k) == null)' <<<"$pi_admissions")
  pi_breaker_ok=true
  return 0
}

# --- décision de merge Pi, essai seul (PLT-676) -----------------------------------

# Jeton de lecture GitHub (TRIAGE_GITHUB_READ_TOKEN, alias GITHUB_READ_TOKEN) : jamais en
# argument, seulement vers api.github.com (curl ne suit aucune redirection), format validé.
read_github_token() {
  local t="${TRIAGE_GITHUB_READ_TOKEN:-${GITHUB_READ_TOKEN:-}}"
  [[ "$t" =~ ^[A-Za-z0-9_-]+$ ]] || return 1
  write_headers "$work_dir/github-read-headers" \
    "Accept: application/vnd.github+json" "User-Agent: kube-ops-optio-dispatch" \
    "Authorization: Bearer $t"
}

# gh_pages <url> <sortie> [clé] : toutes les pages ; sans clé, des tableaux concaténés ; avec clé,
# l'objet {total_count, <clé>: [...]}. Page pleine à la dernière page autorisée : refus.
gh_pages() {
  local url=$1 out=$2 key=${3:-} page=1 sep='?' n
  [[ "$url" == *\?* ]] && sep='&'
  : >"$work_dir/pages.ndjson"
  while [ "$page" -le "$MAX_PAGES" ]; do
    http_request GET "$url${sep}per_page=$PER_PAGE&page=$page" "$work_dir/github-read-headers" || return 1
    jq -e . "$HTTP_BODY" >/dev/null 2>&1 || return 1
    jq -c . "$HTTP_BODY" >>"$work_dir/pages.ndjson"
    if [ -n "$key" ]; then
      n="$(jq --arg k "$key" '.[$k] | length' "$HTTP_BODY")"
    else
      n="$(jq 'length' "$HTTP_BODY")"
    fi
    [ "$n" -ge "$PER_PAGE" ] || break
    page=$((page + 1))
  done
  [ "$page" -le "$MAX_PAGES" ] || return 1
  if [ -n "$key" ]; then
    jq -s --arg k "$key" '{total_count: (.[0].total_count), ($k): (map(.[$k]) | add)}' \
      "$work_dir/pages.ndjson" >"$out"
  else
    jq -s 'add // []' "$work_dir/pages.ndjson" >"$out"
  fi
}

# Une entrée du registre : {repo, pr, head, review_task_id, base_sha, envelope_sha256, envelope_nonce}.
# Sans registre, sans jeton ou sans entrée, aucune décision (échec fermé). Jamais --apply ici : le
# merge reste décidé par pi-merge-policy.json et par une PR d'activation séparée.
plan_pi_merges() {
  pi_merge_decisions='[]'
  [ -n "$pi_merge_registry" ] || return 0
  [ "$pi_admit_json" != '[]' ] || return 0
  # Échec fermé : sans coupe-circuit évalué à ce passage, aucune décision.
  if [ "$pi_breaker_ok" != true ]; then
    warn "the Pi circuit breaker was not evaluated: no Pi merge decision for this pass"
    return 0
  fi
  # pi-merge.sh et ses fichiers voisins : le dossier du script, sans repli réseau.
  if [ ! -f "$script_dir/pi-merge.sh" ] || [ ! -f "$script_dir/pi-merge-policy.json" ]; then
    warn "pi-merge.sh is not next to dispatch.sh: no Pi merge decision for this pass"
    return 0
  fi
  if ! jq -e 'type == "array" and all(.[]; (.repo | type == "string") and (.pr | type == "number")
      and (.head | type == "string") and (.review_task_id | type == "string")
      and (.base_sha | type == "string") and (.envelope_sha256 | type == "string")
      and (.envelope_nonce | type == "string")
      and (.expires_at | type == "string" and test("\\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\\z")))' "$pi_merge_registry" >/dev/null 2>&1; then
    warn "the Pi merge registry is unreadable: no merge decision for this pass"
    errors=$((errors + 1))
    return 0
  fi
  if ! read_github_token; then
    warn "no valid GitHub read token (TRIAGE_GITHUB_READ_TOKEN): no Pi merge decision for this pass"
    return 0
  fi
  local entry repo pr head owner base api dir out rc
  owner="${repo_url%/}"
  owner="${owner%/*}"
  owner="${owner##*/}"
  while IFS= read -r entry; do
    [ -n "$entry" ] || continue
    repo="$(jq -r '.repo | ascii_downcase' <<<"$entry")"
    pr="$(jq -r '.pr' <<<"$entry")"
    head="$(jq -r '.head' <<<"$entry")"
    jq -e --arg r "$repo" 'index($r) != null' <<<"$pi_admit_json" >/dev/null || continue
    # Une entrée expirée est ignorée (horloge du dispatcher).
    [ "$(jq -r '.expires_at' <<<"$entry")" \> "$(date -u +%Y-%m-%dT%H:%M:%SZ)" ] || continue
    # Seul un dépôt encore admis pour ce passage est jugé ; un dépôt suspendu est refusé, tout autre est ignoré.
    if ! jq -e --arg r "$repo" 'has($r)' <<<"$pi_admissions" >/dev/null \
      && ! jq -e --arg r "$repo" 'has($r)' <<<"$pi_breaker_suspended" >/dev/null; then
      continue
    fi
    if jq -e --arg r "$repo" 'has($r)' <<<"$pi_breaker_suspended" >/dev/null; then
      pi_merge_decisions="$(jq -c --arg r "$repo" --argjson p "$pr" \
        '. + [{repo: $r, pr: $p, decision: "refuse", reasons: [{code: "breaker_suspended"}]}]' <<<"$pi_merge_decisions")"
      continue
    fi
    [[ "$repo" =~ ^[a-z0-9][a-z0-9._-]*$ ]] && [[ "$head" =~ ^[0-9a-f]{40}$ ]] && [[ "$pr" =~ ^[0-9]+$ ]] || continue
    api="https://api.github.com/repos/$owner/$repo"
    dir="$work_dir/merge-$repo-$pr"
    mkdir -p "$dir"
    if ! http_request GET "$api/pulls/$pr" "$work_dir/github-read-headers"; then
      api_error "GitHub" "pull $repo#$pr: $HTTP_ERROR"
      continue
    fi
    cp "$HTTP_BODY" "$dir/pull.json"
    # L'entrée est liée à la tête courante : une autre tête, l'entrée est ignorée.
    [ "$(jq -r '.head.sha // ""' "$dir/pull.json")" = "$head" ] || continue
    base="$(jq -r '.base.ref // "main"' "$dir/pull.json")"
    [[ "$base" =~ ^[A-Za-z0-9._/-]+$ ]] || continue
    if ! { gh_pages "$api/pulls/$pr/files" "$dir/files.json" \
      && gh_pages "$api/pulls/$pr/reviews" "$dir/reviews.json" \
      && gh_pages "$api/commits/$head/check-runs" "$dir/checks.json" check_runs; }; then
      api_error "GitHub" "pull $repo#$pr: incomplete listing"
      continue
    fi
    # rules/branches : 403 d'un dépôt privé sans protection serveur, lu comme « aucune règle » ; toute autre erreur arrête.
    if http_request GET "$api/rules/branches/$base" "$work_dir/github-read-headers"; then
      cp "$HTTP_BODY" "$dir/rules.json"
    elif [ "$HTTP_CODE" = 403 ] && jq -e '(.message // "") | test("Upgrade to GitHub Pro|make this repository public")' \
      "$HTTP_BODY" >/dev/null 2>&1; then
      echo '[]' >"$dir/rules.json"
    else
      api_error "GitHub" "rules $repo: $HTTP_ERROR"
      continue
    fi
    if ! http_request GET "$api/git/trees/$head?recursive=1" "$work_dir/github-read-headers" \
      || ! jq -e '.truncated == false' "$HTTP_BODY" >/dev/null 2>&1; then
      api_error "GitHub" "tree $repo@$head unreadable or truncated"
      continue
    fi
    cp "$HTTP_BODY" "$dir/tree.json"
    out="$dir/decision.json"
    rc=0
    bash "$script_dir/pi-merge.sh" --repo "$owner/$repo" --release "$pi_release" \
      --pull "$dir/pull.json" --files "$dir/files.json" --reviews "$dir/reviews.json" \
      --checks "$dir/checks.json" --rules "$dir/rules.json" --tree "$dir/tree.json" \
      --head-sha "$head" --review-task-id "$(jq -r '.review_task_id' <<<"$entry")" \
      --base-sha "$(jq -r '.base_sha' <<<"$entry")" \
      --envelope-sha256 "$(jq -r '.envelope_sha256' <<<"$entry")" \
      --envelope-nonce "$(jq -r '.envelope_nonce' <<<"$entry")" >"$out" 2>/dev/null || rc=$?
    if [ "$rc" -gt 1 ] || ! jq -e '.decision' "$out" >/dev/null 2>&1; then
      warn "pi-merge.sh failed for $repo#$pr (code $rc): no decision"
      errors=$((errors + 1))
      continue
    fi
    pi_merge_decisions="$(jq -c --argjson d "$(jq -c . "$out")" '. + [$d]' <<<"$pi_merge_decisions")"
  done < <(jq -c '.[]' "$pi_merge_registry")
}


main() {
  parse_args "$@"
  load_no_merge_repos
  load_pi_release
  check_environment
  work_dir="$(mktemp -d)"
  trap 'rm -rf "$work_dir"' EXIT
  acquire_lock

  # PLT-750 : sans le module jq partagé, aucun verdict de quota (garde, reprise, sélecteur).
  if ! resolve_quota_module; then
    warn "the shared quota module could not be read: $QUOTA_MODULE_PATH"
    emit_output
    return 1
  fi

  if ! fetch_linear; then
    emit_output
    return 1
  fi
  if ! fetch_optio_tasks; then
    emit_output
    return 1
  fi
  find_stale_tasks
  # Optional runtime evidence is best-effort observability; missing or stale
  # records never gate explicit Pi admission or subsequent real tasks.
  check_pi_evidence
  apply_pi_breaker
  plan_pi_merges
  fetch_optio_repos
  if ! fetch_pr_state; then
    emit_output
    return 1
  fi
  if ! plan_resumes; then
    emit_output
    return 1
  fi
  check_scope_refusals
  if ! plan_retries; then
    emit_output
    return 1
  fi
  drop_scope_refusals
  add_review_blocks
  count_places
  mark_next_tranches
  if ! run_decision; then
    emit_output
    return 1
  fi
  plan_followups
  plan_stale_notices
  plan_verifications
  plan_canceled_tickets
  collect_closed_foreign
  if ! build_plan; then
    emit_output
    return 1
  fi
  drop_no_merge_reviews
  if [ -n "$quota_reason" ]; then
    add_skip "quota" "$quota_reason"
  fi
  if [ "$(plan_count)" != "0" ]; then
    if ! load_instructions; then
      emit_output
      return 1
    fi
    if [ -z "$resume_consigne" ] && [ "$(jq '.resumes | length' "$work_dir/plan.json")" != "0" ]; then
      warn "the instructions do not hold the resume passage: no pull request is resumed"
      errors=$((errors + 1))
      jq '.resumes = []' "$work_dir/plan.json" >"$work_dir/plan.tmp"
      mv "$work_dir/plan.tmp" "$work_dir/plan.json"
    fi
    if [ -z "$verify_consigne" ] && [ "$(jq '.verifications | length' "$work_dir/plan.json")" != "0" ]; then
      warn "the instructions do not hold the verification passage: no verification task is created"
      errors=$((errors + 1))
      jq '.verifications = []' "$work_dir/plan.json" >"$work_dir/plan.tmp"
      mv "$work_dir/plan.tmp" "$work_dir/plan.json"
    fi
    # Une tâche Pi ou d'un dépôt PR-only a besoin de sa consigne.
    if [ -z "$nomerge_consigne" ] && [ "$(jq --argjson no_merge "$no_merge_json" \
      --argjson pi "$pi_admissions" \
      '[.tasks[] | select(((.repo // "") | ascii_downcase) as $r
         | ($no_merge | index($r)) != null or $pi[$r] != null)] | length' \
      "$work_dir/plan.json")" != "0" ]; then
      warn "the instructions do not hold the no-merge passage: no ticket task is created"
      errors=$((errors + 1))
      jq --argjson no_merge "$no_merge_json" --argjson pi "$pi_admissions" \
        '.tasks |= map(select(((.repo // "") | ascii_downcase) as $r
           | ($no_merge | index($r)) == null and $pi[$r] == null))' \
        "$work_dir/plan.json" >"$work_dir/plan.tmp"
      mv "$work_dir/plan.tmp" "$work_dir/plan.json"
    fi
    if [ -z "$resume_nomerge_consigne" ] && [ "$(jq --argjson no_merge "$no_merge_json" \
      '[.resumes[] | select((((.repo // "") | ascii_downcase) as $r
         | ($no_merge | index($r)) != null))] | length' \
      "$work_dir/plan.json")" != "0" ]; then
      warn "the instructions do not hold the no-merge resume passage: no pull request is resumed"
      errors=$((errors + 1))
      jq --argjson no_merge "$no_merge_json" \
        '.resumes |= map(select((((.repo // "") | ascii_downcase) as $r
           | ($no_merge | index($r))) == null))' \
        "$work_dir/plan.json" >"$work_dir/plan.tmp"
      mv "$work_dir/plan.tmp" "$work_dir/plan.json"
    fi
    build_prompts
  fi
  apply_quota_caps
  if [ "$apply_mode" = true ]; then
    if ! apply_plan; then
      emit_output
      return 1
    fi
  fi
  emit_output
  if [ "$errors" -gt 0 ]; then
    return 1
  fi
  return 0
}

main "$@"
