#!/usr/bin/env bash
# PLT-540 : rapport Optio sans modèle de ce que chaque tâche a fait et de ce
# qu'elle demande.
#
# Pourquoi : la vue « Needs you » d'Optio affiche un titre et un motif
# générique, jamais le résultat du travail. Paul ne voit pas ce que font les
# agents. Ce script relit la liste des tâches de l'API Optio et rend un rapport
# Markdown : une ligne par tâche (état, ticket, PR, motif, résumé du résultat,
# tokens, coût) et, en tête, les compteurs et la liste des tâches qui
# demandent une intervention.
#
# Le rapport est déterministe : aucun modèle n'intervient, le script ne fait
# que relire des champs. Sans modèle, pas de résumé inventé : ce qui n'est pas
# dans l'API n'est pas dans le rapport.
#
# PLT-637 : le rapport sait aussi ce que la factory a dépensé par ticket.
# L'option --by-ticket ajoute deux tableaux : par ticket (exécutions,
# tentatives en échec comprises, requêtes au modèle, jetons, coût) et par type
# d'agent (la comparaison Pi contre Claude Code). L'option --requests lit le
# journal de chaque tâche de la période : l'agent y écrit le nombre de
# requêtes au modèle, sous la forme "num_turns".
#
# PLT-642 : le bilan hebdomadaire. L'option --weekly rend, sur sept jours par
# défaut, ce qui a bloqué la factory : les échecs par cause (quota, budget de
# requêtes, pod en panne, outil absent, agent arrêté sans PR, délai dépassé,
# accès refusé, PR bloquée), les tickets clos sur preuve (une PR mergée) et les
# tickets revenus (une tâche réussie puis une tâche en échec, ou une reprise
# « tentative N »). Une cause récurrente donne un seul ticket à ouvrir. Le
# bilan est déterministe comme le rapport : aucun modèle, chaque cause est
# reconnue par un motif fixe, dans un ordre fixe ; ce qui n'est pas dans l'API
# n'est pas dans le bilan.
#
# Usage :
#   bash scripts/optio/factory-report.sh [--hours N] [--input FILE]
#                                         [--api-url URL] [--by-ticket]
#                                         [--requests] [--weekly]
#
# Entrées :
#   --hours N       période couverte par le rapport, en heures (24 par
#                   défaut). Une tâche appartient à la période quand sa
#                   dernière activité connue (updatedAt, sinon createdAt) est
#                   postérieure au début de la période ; une tâche sans
#                   horodatage lisible est conservée (son activité est
#                   inconnue, pas absente).
#   --input FILE    liste de tâches JSON locale, au lieu de l'API (tests,
#                   relecture hors réseau). Deux formes acceptées : un
#                   tableau de tâches, ou un objet {"tasks": [...]}.
#   --api-url URL   base de l'API Optio
#                   (défaut : http://optio-api.optio.svc.cluster.local:4000).
#   --by-ticket    ajoute les tableaux par ticket et par type d'agent ;
#   --requests     lit le journal de chaque tâche de la période pour compter
#                   les requêtes au modèle (impose --by-ticket) ;
#   --weekly       rend le bilan hebdomadaire des blocages (168 h par
#                   défaut) au lieu du rapport par tâche ; incompatible avec
#                   --by-ticket et --requests.
#
# Environnement (identique à dispatch.sh) :
#   OPTIO_API_TOKEN      jeton de l'API Optio (en-tête Authorization: Bearer) ;
#   OPTIO_API_URL        base de l'API Optio ;
#   OPTIO_WORKSPACE_ID   espace de travail (en-tête x-workspace-id, facultatif).
#
# Sortie : le rapport Markdown sur stdout. Une requête Optio, en lecture :
# GET /api/tasks?limit=200. Avec --requests, une lecture de plus par tâche de
# la période : GET /api/tasks/<id>/logs. Avec --weekly, y compris sur --input,
# deux lectures GitHub par PR ouverte aux checks rouges (PR puis check-runs),
# avec TRIAGE_GITHUB_READ_TOKEN s'il est défini, sinon sans jeton (dépôts
# publics). Aucune écriture, aucune valeur de jeton affichée.
#
# Codes de retour : 0 succès, 1 erreur de lecture ou de données, 2 usage ou
# configuration.
set -euo pipefail

readonly DEFAULT_API_URL="http://optio-api.optio.svc.cluster.local:4000"
# Le jeton Optio ne part que vers le service du cluster (nom complet) ou vers un port-forward local.
readonly API_URL_ALLOWED='^http://(optio-api\.optio\.svc\.cluster\.local:4000|(127\.0\.0\.1|localhost):[0-9]{1,5})$'
readonly DEFAULT_HOURS=24
readonly WEEKLY_HOURS=168
readonly TASK_LIMIT=200
# PLT-642 : le seuil de récurrence est celui d'optio-triage (RECURRING_MIN) :
# une cause vue ce nombre de fois sur sept jours va dans un ticket unique.
readonly RECURRING_MIN=3
# PLT-642 : mêmes listes que dispatch.sh. Une PR dont seuls les checks
# d'approbation sont rouges attend Paul : ce n'est pas une PR bloquée.
readonly OWNER_GATE_CHECKS='["policy-check", "pr-scope-check"]'
readonly ADVISORY_CHECKS='["stateful-plan"]'
readonly SUMMARY_MAX=120
readonly TITLE_MAX=60

hours=$DEFAULT_HOURS
hours_given=false
input_file=""
api_url_override=""
by_ticket=false
requests=false
weekly=false

optio_token=""
workspace_id=""
api_url=$DEFAULT_API_URL
work_dir=""

usage() {
  cat <<'USAGE'
usage: optio/factory-report.sh [--hours N] [--input FILE] [--api-url URL]
                               [--by-ticket] [--requests] [--weekly]

  --hours N       période du rapport, en heures (24 par défaut, 168 avec
                  --weekly)
  --input FILE    liste de tâches JSON locale, au lieu de l'API
  --api-url URL   base de l'API Optio
  --by-ticket     ajoute les tableaux par ticket et par type d'agent
  --requests      lit les journaux pour compter les requêtes au modèle
                  (impose --by-ticket)
  --weekly        rend le bilan hebdomadaire des blocages
USAGE
}

warn() {
  echo "optio-factory-report: $*" >&2
}

die_usage() {
  warn "$*"
  usage >&2
  exit 2
}

# --- entrées -----------------------------------------------------------------

parse_args() {
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --hours)
        [ "$#" -ge 2 ] || die_usage "--hours needs a number"
        hours=$2
        hours_given=true
        shift 2
        ;;
      --input)
        [ "$#" -ge 2 ] || die_usage "--input needs a file"
        input_file=$2
        shift 2
        ;;
      --api-url)
        [ "$#" -ge 2 ] || die_usage "--api-url needs an url"
        api_url_override=$2
        shift 2
        ;;
      --by-ticket)
        by_ticket=true
        shift
        ;;
      --requests)
        requests=true
        # Les requêtes ne sont lues que pour les tableaux par ticket : sans
        # eux, la lecture des journaux serait inutile.
        by_ticket=true
        shift
        ;;
      --weekly)
        weekly=true
        shift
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
  case "$hours" in
    '' | *[!0-9]*) die_usage "--hours must be a non-negative integer" ;;
  esac
  # Le bilan hebdomadaire porte sur une semaine ; le rapport par tâche sur
  # une journée. La période demandée reste prioritaire.
  if [ "$weekly" = true ] && [ "$hours_given" = false ]; then
    hours=$WEEKLY_HOURS
  fi
  # Le bilan hebdomadaire a ses propres tableaux : les options du rapport par
  # ticket n'y ont pas de place.
  if [ "$weekly" = true ] && [ "$by_ticket" = true ]; then
    die_usage "--weekly cannot be combined with --by-ticket or --requests"
  fi
  api_url="${api_url_override:-${OPTIO_API_URL:-$DEFAULT_API_URL}}"
  # OPTIO_API_URL n'est contrôlée qu'avant un appel : --input se lit hors réseau.
  [ -z "$api_url_override" ] || check_api_url
}

check_api_url() {
  [[ "$api_url" =~ $API_URL_ALLOWED ]] ||
    die_usage "the API URL must be the in-cluster Optio service or http://127.0.0.1:<port>"
}

# Le jeton n'est demandé que pour l'appel API : une liste locale se lit sans
# aucune variable d'environnement.
check_api_environment() {
  optio_token="${OPTIO_API_TOKEN:-}"
  [ -n "$optio_token" ] || die_usage "OPTIO_API_TOKEN is required"
  workspace_id="${OPTIO_WORKSPACE_ID:-}"
  check_api_url
}

# --- lecture -----------------------------------------------------------------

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

# Une lecture, en GET : le code HTTP et le JSON sont contrôlés.
http_get() {
  local url=$1 out=$2 err="$work_dir/http-error" code
  : >"$err"
  # API Optio, en http : ni ~/.curlrc (-q, en premier) ni proxy, qui lirait le jeton.
  if ! code="$(curl -q --noproxy '*' -sS -m 20 -o "$out" -w '%{http_code}' \
    -H "@$work_dir/optio-headers" \
    "$url" 2>"$err")"; then
    warn "the Optio API is unreachable: $(tr '\n' ' ' <"$err" | cut -c1-200)"
    return 1
  fi
  if ! [[ "$code" =~ ^2[0-9][0-9]$ ]]; then
    warn "the Optio API answered HTTP $code"
    return 1
  fi
  if ! jq -e . "$out" >/dev/null 2>&1; then
    warn "the Optio API did not answer JSON"
    return 1
  fi
  return 0
}

# Une seule requête, en lecture : la liste des tâches.
fetch_tasks() {
  write_headers "$work_dir/optio-headers" \
    "Authorization: Bearer $optio_token" \
    "Content-Type: application/json"
  if [ -n "$workspace_id" ]; then
    printf 'x-workspace-id: %s\n' "$workspace_id" >>"$work_dir/optio-headers"
  fi
  http_get "$api_url/api/tasks?limit=$TASK_LIMIT" "$work_dir/tasks.json" || return 1
  return 0
}

# Les identifiants des tâches de la période : les journaux ne se lisent que
# pour elles.
task_ids_in_period() {
  local file=$1
  jq -r --argjson hours "$hours" '
    (if type == "array" then .
     elif (type == "object" and (.tasks? | type) == "array") then .tasks
     else [] end) as $raw
    | (now - ($hours * 3600)) as $since
    | [$raw[]
       | ((.updatedAt? // "") | tostring) as $updated
       | ((.createdAt? // "") | tostring) as $created
       | (if $updated != "" then $updated else $created end) as $activity
       | ($activity | sub("\\.[0-9]+"; "") | sub("\\+00:00$"; "Z")
          | (try fromdateiso8601 catch null)) as $epoch
       | select(($epoch == null) or ($epoch >= $since))
       | (.id? // empty) | tostring]
    | join("\n")' "$file"
}

# Les requêtes au modèle : l'agent écrit le nombre de tours dans son journal.
# Un journal sans cette trace, une lecture en échec ou un agent qui ne l'écrit
# pas (Pi) laissent la requête inconnue. La sortie est la table
# {"identifiant de tâche": requêtes}.
fetch_requests() {
  local ids=$1 id turns unread=0
  : >"$work_dir/requests.ndjson"
  while IFS= read -r id; do
    [ -n "$id" ] || continue
    turns=null
    if http_get "$api_url/api/tasks/$id/logs?search=num_turns&limit=5" "$work_dir/log.json" 2>"$work_dir/log-error"; then
      turns="$(jq -r '[.logs[]? | (.content // "" | tostring)
                     | scan("\"num_turns\"[[:space:]]*:[[:space:]]*([0-9]+)")
                     | .[0] | tonumber] | (max // "null")' \
        "$work_dir/log.json" 2>/dev/null || echo null)"
    else
      unread=$((unread + 1))
    fi
    jq -cn --arg id "$id" --argjson turns "${turns:-null}" \
      '{($id): $turns}' >>"$work_dir/requests.ndjson"
  done <<<"$ids"
  [ "$unread" -eq 0 ] || warn "$unread journaux illisibles : requêtes inconnues"
  jq -s 'add // {}' "$work_dir/requests.ndjson"
}

github_get() {
  local url=$1 out=$2 code
  code="$(curl -sS -m 20 -o "$out" -w '%{http_code}' \
    -H "@$work_dir/github-headers" "$url" 2>/dev/null)" || return 1
  [[ "$code" =~ ^2[0-9][0-9]$ ]] && jq -e . "$out" >/dev/null 2>&1
}

# La table {"URL de PR": "owner-gate" | "real" | "unread"} des PR de la période
# non mergées, sans conflit, aux checks rouges. Une lecture en échec donne
# « unread » : le bilan sort quand même et le dit.
fetch_owner_gates() {
  local file=$1 urls url base sha verdict
  urls="$(jq -r --arg ids "$(task_ids_in_period "$file")" '
    (if type == "array" then . else .tasks end) as $tasks
    | ($ids | split("\n")) as $kept
    | [$tasks[] | select(.prState == "merged") | .prUrl] as $merged
    | [$tasks[]
       | select(((.id // "") | tostring) as $id | $kept | index($id) != null)
       | select(.prChecksStatus == "failing" and .prState != "closed" and .conflicts != true)
       | select((.errorMessage // "" | tostring | test("conflict"; "i")) | not)
       | .prUrl | strings | select(. as $u | $merged | index($u) == null)]
    | unique[]' "$file")" || return 1
  write_headers "$work_dir/github-headers" "Accept: application/vnd.github+json"
  if [ -n "${TRIAGE_GITHUB_READ_TOKEN:-}" ]; then
    printf 'Authorization: Bearer %s\n' "$TRIAGE_GITHUB_READ_TOKEN" >>"$work_dir/github-headers"
  fi
  : >"$work_dir/gates.ndjson"
  while IFS= read -r url; do
    [[ "$url" =~ ^https://github\.com/[Ss]madja[Pp]aul/([A-Za-z0-9._-]+)/pull/([0-9]+)$ ]] || continue
    base="https://api.github.com/repos/smadjapaul/${BASH_REMATCH[1]}"
    verdict=unread
    if github_get "$base/pulls/${BASH_REMATCH[2]}" "$work_dir/pr.json" &&
      sha="$(jq -r '.head.sha // ""' "$work_dir/pr.json")" &&
      [[ "$sha" =~ ^[0-9a-f]{7,40}$ ]] &&
      github_get "$base/commits/$sha/check-runs?per_page=100" "$work_dir/checks.json"; then
      # Le même verdict que owner_gate_verdict de dispatch.sh.
      verdict="$(jq -r --argjson gates "$OWNER_GATE_CHECKS" --argjson advisory "$ADVISORY_CHECKS" '
        def red: .conclusion as $c
          | ["failure", "timed_out", "cancelled", "action_required", "startup_failure", "stale"] | index($c) != null;
        if (.check_runs | type) != "array" or .total_count > (.check_runs | length) then "unread"
        else .check_runs as $all
          | [$all[] | . as $r | select(red)
             | select((.conclusion == "cancelled" and any($all[]; .name == $r.name and .id > $r.id)) | not)
             | select(.name as $n | $advisory | index($n) == null)
             | .name] as $red
          | if ($red | length) == 0 then "real"
            elif all($red[]; . as $n | $gates | index($n) != null) then "owner-gate"
            else "real" end
        end' "$work_dir/checks.json" 2>/dev/null)" || verdict=unread
    fi
    jq -cn --arg url "$url" --arg verdict "${verdict:-unread}" '{($url): $verdict}' >>"$work_dir/gates.ndjson"
  done <<<"$urls"
  jq -s 'add // {}' "$work_dir/gates.ndjson"
}

# Une liste de tâches est un tableau, ou un objet qui porte un tableau
# "tasks" : c'est la forme de l'API. Toute autre forme est une erreur, pas une
# liste vide.
check_task_list() {
  local file=$1
  if ! jq -e . "$file" >/dev/null 2>&1; then
    warn "the task list is not JSON: $file"
    return 1
  fi
  if ! jq -e 'if type == "array" then true
              elif (type == "object" and (.tasks? | type) == "array") then true
              else false end' "$file" >/dev/null 2>&1; then
    warn "the task list is neither an array nor an object with a tasks array: $file"
    return 1
  fi
  return 0
}

# --- rapport -----------------------------------------------------------------

# Le rapport est rendu par jq : les champs sont lus tels quels, un champ absent
# s'affiche « inconnu », jamais zéro. Aucun résumé n'est inventé.
IFS= read -r -d '' jq_program <<'JQ' || true
def lc:
  ascii_downcase;

def norm_text:
  if . == null then ""
  elif type == "string" then .
  else tostring end;

def one_line:
  gsub("[\r\n\t]+"; " ") | gsub(" {2,}"; " ") | gsub("^ +"; "") | gsub(" +$"; "");

# Une cellule de tableau Markdown : une seule ligne, la barre verticale
# échappée. La barre oblique inverse est doublée d'abord : une barre
# verticale déjà échappée dans la source ne doit pas devenir un séparateur.
def md_cell:
  one_line | split("\\") | join("\\\\") | split("|") | join("\\|");

def trunc($n):
  if (length > $n) then ((.[0:($n - 1)] | gsub(" +$"; "")) + "…") else . end;

def as_int:
  if type == "number" then .
  elif type == "string" and test("^-?[0-9]+$") then tonumber
  else null end;

# Une valeur affichée : une valeur absente vaut « inconnu », jamais zéro.
def fmt:
  if . == null then "inconnu" else tostring end;

def fmt_cost:
  if . == null then "inconnu"
  else "$" + (((. * 10000 | round) / 10000) | tostring) end;

# Un horodatage ISO 8601 en secondes depuis l'époque. Les millisecondes et
# l'offset UTC explicite sont retirés ; une date illisible donne null.
def iso_epoch:
  (if type == "string" then . else "" end)
  | sub("\\.[0-9]+"; "")
  | sub("\\+00:00$"; "Z")
  | (try fromdateiso8601 catch null);

# La première capture d'une expression régulière sur une chaîne. match échoue
# sur une chaîne qui ne correspond pas : le résultat est vide, pas une erreur.
def first_match($re; $s):
  ([try ($s | match($re) | .captures[0].string) catch empty] | .[0]) // "";

# PLT-642 : la tentative d'une tâche : le « (tentative N) » que le dispatcher
# met dans le nom d'une tâche reprise. Une tâche sans reprise vaut 1.
def attempt_of($title):
  ([try ($title | match("\\(tentative ([0-9]+)\\)") | .captures[0].string) catch empty] | .[0]) as $n
  | (if $n == null or $n == "" then 1 else ($n | tonumber) end);

# PLT-642 : les causes et leurs motifs, dans l'ordre d'affichage. Le premier
# motif qui correspond gagne ; un motif qui ne correspond pas laisse la tâche
# « non classée » plutôt qu'une cause inventée. Les motifs reprennent ceux
# d'optio-triage (scripts/optio/triage.py) et y ajoutent des causes qu'il ne
# suit pas : le bilan ne parle pas à la place du ticket des causes récurrentes.
def causes:
  [["quota", "usage limit|weekly limit|(^|[^0-9a-z])429([^0-9a-z]|$)|rate limit|too many requests|\\bquota\\b"],
   ["budget de requêtes", "error_max_turns|\\bbudget\\b|request limit|request budget|turn limit"],
   ["pod en panne", "Timed out waiting for pod|Pod needs recovery|Pod is recovering|\\bpod\\b|container|crash|\\boom\\b|out of memory|evict|imagepullback|terminated"],
   ["model_tool_parse", "(?!)"],
   ["outil absent", "command not found|not installed|no such file|executable not found|unknown command"],
   ["agent arrêté sans PR", "did not open a pull request"],
   ["délai dépassé", "timed? ?out|timeout"],
   ["accès refusé", "permission denied|access denied|\\bforbidden\\b|\\bunauthorized\\b|\\b401\\b|\\b403\\b|token expired|refused"],
   ["PR bloquée", "\\bpr\\b|pull request|merge conflict|\\bconflict\\b|checks? failing|ci_failing|ci failing|blocked|scope hold"]];

# PLT-955 : $parse (resultSummary finit par un appel d'outil MiniMax rendu en texte)
# remplace la cause « agent arrêté sans PR », et elle seule. Dans la table, le motif « (?!) »
# ne correspond à aucun message : la ligne fixe seulement l'ordre d'affichage.
def cause_of($reason; $checks; $conflict; $parse):
  (([causes[] | select(.[1] as $p | ($reason | test($p; "i"))) | .[0]] | .[0])
   // (if ($checks == "failing" or $checks == "conflicts" or $conflict)
       then "PR bloquée" else "non classée" end))
  | if $parse and . == "agent arrêté sans PR" then "model_tool_parse" else . end;

# L'ordre d'affichage des causes : celui de la table, « non classée » en
# dernier.
def cause_rank($cause):
  ([causes[][0]] | index($cause)) as $i
  | (if $cause == "attente humaine" then 98 elif $i == null then 99 else $i end);

# PLT-642 : un échec de la factory. Une revue, une correction ou une
# vérification n'ouvre pas de PR (scripts/optio/triage.py:no_pr_expected) :
# réussie, elle n'est ni un blocage ni un motif de ticket revenu.
def is_failure:
  (((.state == "failed") or (.state == "needs_attention")) and (.noPr | not));

# Le ticket : l'identifiant du fournisseur quand l'API le donne, sinon
# l'identifiant du titre (« [PLT-540] … »).
def ticket_of:
  (if ((.ticketExternalId? // "") | norm_text) != ""
   then (.ticketExternalId | norm_text)
   else first_match("\\[(?<id>[A-Za-z][A-Za-z0-9]*-[0-9]+)\\]";
                    ((.title? // "") | norm_text))
   end);

# La PR : le numéro quand l'API le donne, sinon celui déduit de l'URL.
def pr_of:
  ((.prNumber? // null) | as_int) as $n
  | if ($n != null and $n > 0) then "#" + ($n | tostring)
    else (first_match("/pull/(?<n>[0-9]+)"; ((.prUrl? // "") | norm_text))
          | if . == "" then "" else "#" + . end)
    end;

# Les tokens : le total quand les deux directions sont connues, une seule
# direction sinon, « inconnu » quand aucune ne l'est.
def tokens_of($in; $out):
  if $in == null and $out == null then "inconnu"
  elif $in == null then (($out | tostring) + " (out)")
  elif $out == null then (($in | tostring) + " (in)")
  else ((($in + $out) | tostring)
        + " (in " + ($in | tostring) + " / out " + ($out | tostring) + ")")
  end;

def norm_task:
  . as $t
  | (($t.state? // "") | norm_text | one_line | lc) as $state
  | (($t.updatedAt? // "") | norm_text | one_line) as $updated
  | (($t.createdAt? // "") | norm_text | one_line) as $created
  | (if $updated != "" then $updated elif $created != "" then $created else "" end) as $activity
  | (($t.inputTokens? // null) | as_int) as $in
  | (($t.outputTokens? // null) | as_int) as $out
  | (($t.costUsd? // "") | norm_text | one_line) as $cost
  # PLT-642 : le motif est une catégorie, jamais la fin de stderr : la queue
  # « Agent stderr » est retirée et le motif est tronqué (comme dispatch.sh).
  # split d'une chaîne vide rend un tableau vide : la première part vaut null,
  # jamais une erreur.
  | (((($t.errorMessage? // "") | norm_text | split("Agent stderr")[0]) // "")
     | one_line | .[0:300]) as $reason
  | (($t.resultSummary? // "") | norm_text | one_line) as $summary
  | ($summary | endswith("]<]minimax[>[</invoke>")) as $parse
  | (($t | ticket_of) | one_line) as $ticket
  | (($t | pr_of) | one_line) as $pr
  | (($t.agentType? // "") | norm_text | one_line) as $agent
  | (($t.prState? // "") | norm_text | one_line | lc) as $prstate
  | (($t.prChecksStatus? // "") | norm_text | one_line | lc) as $checks
  | (($t.conflicts? // false) | norm_text | one_line | lc) as $conflict
  | (($t.title? // "") | norm_text | one_line) as $title
  | {
      title: (if $title == "" then "inconnu" else ($title | md_cell) end),
      titleShort: (if $title == "" then "inconnu" else ($title | trunc($title_max) | md_cell) end),
      state: (if $state == "" then "inconnu" else $state end),
      ticket: (if $ticket == "" then "inconnu" else ($ticket | md_cell) end),
      pr: (if $pr == "" then "inconnu" else ($pr | md_cell) end),
      prUrl: (($t.prUrl? // "") | norm_text),
      reason: (if $reason == "" then "inconnu" else ($reason | md_cell) end),
      summary: (if $summary == "" then "inconnu" else ($summary | trunc($summary_max) | md_cell) end),
      tokens: (tokens_of($in; $out)),
      cost: (if $cost == "" then "inconnu" else ("$" + $cost) end),
      activity: (if $activity == "" then "inconnu" else $activity end),
      epoch: ($activity | iso_epoch),
      id: ($t.id? // ""),
      agent: (if $agent == "" then "inconnu" else $agent end),
      prState: (if $prstate == "" then "inconnu" else $prstate end),
      checks: (if $checks == "" then "inconnu" else $checks end),
      conflict: (if $conflict == "true" then true else false end),
      attempt: (attempt_of($title)),
      failed: ($state == "failed"),
      # PLT-642 : une revue, une correction ou une vérification réussie
      # n'ouvre pas de PR (scripts/optio/triage.py:no_pr_expected).
      # PLT-642 : le motif décide : seul « did not open a pull request » exclut.
      noPr: (($state == "needs_attention")
             and ($title | test("^\\[(REVUE|CORRIGE) PR-| vérification RUNTIME"))
             and ((cause_of($reason; $checks; ($conflict == "true"); $parse)) == "agent arrêté sans PR")),
      toolParse: $parse,
      tokensNum: (if $in == null or $out == null then null else ($in + $out) end),
      costNum: (if $cost == "" then null else (try ($cost | tonumber) catch null) end),
      requests: ($requests[($t.id? // "")] // null)
    };

def task_list:
  if type == "array" then .
  elif (type == "object" and (.tasks? | type) == "array") then .tasks
  else [] end;

(task_list) as $raw
| (now) as $now
| ($now - ($hours * 3600)) as $since
| ([$raw[] | norm_task]) as $rows
| ([$rows[] | select((.epoch == null) or (.epoch >= $since))]) as $kept
| ($kept | sort_by([-(.epoch // 0), .title])) as $ordered
| ($ordered | group_by(.state)
   | map({state: .[0].state, count: length})
   | sort_by([-(.count), .state])) as $states
| ([$kept[] | select(.tokens == "inconnu")] | length) as $without_tokens
| ([$ordered[] | select(.state == "needs_attention")]) as $attention
# PLT-637 : ce que la factory a dépensé par ticket et par type d'agent. Les
# exécutions en échec sont comprises dans les totaux ; une valeur absente vaut
# « inconnu », jamais zéro.
| ([$ordered[]
   | {ticket: .ticket, agent: .agent, pr: .pr, prState: .prState, failed: .failed,
      tokens: .tokensNum, cost: .costNum, requests: .requests}]
   | group_by([.ticket, .agent])
   | map({ticket: .[0].ticket, agent: .[0].agent,
          pr: (([.[] | select(.pr != "inconnu") | .pr] | unique | join(", "))
               | if . == "" then "inconnu" else . end),
          prState: (if any(.[]; .prState == "merged") then "merged"
                    else (([.[] | select(.prState != "inconnu") | .prState] | unique | join(", "))
                          | if . == "" then "inconnu" else . end) end),
          runs: length,
          failed: ([.[] | select(.failed)] | length),
          tokens: ([.[] | .tokens | select(. != null)] | add),
          requests: ([.[] | .requests | select(. != null)] | add),
          cost: ([.[] | .cost | select(. != null)] | add)})) as $ticket_groups
| ($ticket_groups | group_by(.agent)
   | map({agent: .[0].agent, tickets: ([.[] | .ticket] | unique | length),
          runs: ([.[] | .runs] | add), failed: ([.[] | .failed] | add),
          tokens: ([.[] | .tokens | select(. != null)] | add),
          requests: ([.[] | .requests | select(. != null)] | add),
          cost: ([.[] | .cost | select(. != null)] | add)})) as $agent_groups
| (if $by_ticket == false then []
   else
     (["", "## Par ticket", "",
       "- Tickets : " + ($ticket_groups | map(.ticket) | unique | length | tostring)
       + " (mergés : " + ($ticket_groups | map(select(.prState == "merged")) | map(.ticket)
                          | unique | length | tostring) + ") — exécutions : "
       + ($ticket_groups | map(.runs) | add | tostring), ""]
      + (if ($ticket_groups | length) == 0
         then ["Aucun ticket sur la période."]
         else ["| Ticket | PR | Agent | Exécutions | Échecs | Requêtes | Tokens | Coût |",
               "|---|---|---|---|---|---|---|---|"]
              + ($ticket_groups
                 | map("| " + .ticket + " | " + .pr + " (" + .prState + ") | " + .agent
                       + " | " + (.runs | tostring) + " | " + (.failed | tostring)
                       + " | " + (.requests | fmt) + " | " + (.tokens | fmt)
                       + " | " + (.cost | fmt_cost) + " |"))
         end)
      + ["", "## Par type d'agent", ""]
      + (if ($agent_groups | length) == 0
         then ["Aucun agent sur la période."]
         else ["| Agent | Tickets | Exécutions | Échecs | Requêtes | Tokens | Coût |",
               "|---|---|---|---|---|---|---|"]
              + ($agent_groups
                 | map("| " + .agent + " | " + (.tickets | tostring) + " | " + (.runs | tostring)
                       + " | " + (.failed | tostring) + " | " + (.requests | fmt)
                       + " | " + (.tokens | fmt) + " | " + (.cost | fmt_cost) + " |"))
         end)
      + (if ($agent_groups | map(select(.agent == "pi")) | length) > 0
         then ["", "Note : l'API n'expose pas les compteurs de cache d'une tâche Pi ; ses jetons peuvent être sous-évalués."]
         else [] end))
   end) as $ticket_lines
| ([
    "# Rapport Optio — " + ($hours | tostring) + " h",
    "",
    "Période : " + ($since | todate) + " → " + ($now | todate),
    "Source : " + $source,
    "",
    "## Résumé",
    "",
    "- Tâches : " + ($kept | length | tostring),
    "- Par état : "
      + (if ($states | length) == 0 then "aucune"
         else ($states | map(.state + " " + (.count | tostring)) | join(", "))
         end),
    "- Sans compte de tokens : " + ($without_tokens | tostring),
    "",
    "## Needs attention",
    ""
  ]
   + (if ($attention | length) == 0
      then ["Aucune tâche en needs_attention."]
      else ($attention
            | map("- " + (if .ticket == "inconnu" then .titleShort else .ticket end)
                  + (if .pr == "inconnu" then "" else " (" + .pr + ")" end)
                  + " — " + .reason))
      end)
   + ["", "## Tâches", ""]
   + (if ($ordered | length) == 0
      then ["Aucune tâche sur la période."]
      else ["| Tâche | État | Ticket | PR | Motif | Résultat | Tokens | Coût | Dernière activité |",
            "|---|---|---|---|---|---|---|---|---|"]
           + ($ordered
              | map("| " + .titleShort + " | " + .state + " | " + .ticket + " | "
                    + .pr + " | " + .reason + " | " + .summary + " | " + .tokens
                    + " | " + .cost + " | " + .activity + " |"))
      end) + $ticket_lines) as $task_lines
# PLT-642 : le bilan hebdomadaire. Un blocage est une tâche en échec, une
# tâche qui attend, une PR dont les checks échouent ou une PR en conflit. Une
# revue, une correction ou une vérification réussie n'en est pas un, ni une
# tâche dont la PR est mergée (ses checks restent « failing » dans l'API).
| ([$rows[] | select(.prState == "merged" and .prUrl != "") | .prUrl]) as $merged_prs
| ([$ordered[]
   | select((.noPr | not)
            and (.prState != "merged")
            and (.prUrl as $u | $merged_prs | index($u) == null)
            and ((.state == "failed") or (.state == "needs_attention")
                 or (.checks == "failing") or (.checks == "conflicts") or .conflict))
   | . + {cause: (cause_of(.reason; .checks; .conflict; .toolParse))}
   | if (.cause == "PR bloquée" and .checks == "failing" and .prState != "closed"
         and (.conflict | not) and (.reason | test("conflict"; "i") | not))
     then ($gates[.prUrl] // "unread") as $verdict
       | if $verdict == "owner-gate" then .cause = "attente humaine"
         else . + {gateUnread: ($verdict == "unread")} end
     else . end]) as $blocked
| ($blocked | group_by(.cause)
   | map({cause: .[0].cause, tasks: length, tickets: ([.[] | .ticket] | unique | sort),
          recurring: (length >= $recurring_min and .[0].cause != "attente humaine")})
   | sort_by(cause_rank(.cause))) as $causes
# Les tickets, groupés : une PR mergée est la preuve qu'un ticket est clos,
# une tâche réussie puis une tâche en échec (ou une reprise) dit qu'un ticket
# est revenu.
| ([$ordered[] | select(.ticket != "inconnu")]
   | group_by(.ticket)
   | map(sort_by([-(.epoch // 0), .title]) as $ts
        | ([$ts[1:][] | select((.state == "completed") or (.prState == "merged"))] | length) as $before
        | ([$ts[] | select(.attempt > 1)] | length) as $resumed
        # PLT-642 : le motif du ticket est celui de son dernier échec, pas
        # celui d'une reprise réussie. Une revue, une correction ou une
        # vérification réussie n'est pas un échec.
        | ([$ts[] | select(.noPr | not)]) as $real
        | ($real | map(select(is_failure)) | .[0].reason) as $reason
        | {ticket: $ts[0].ticket,
           pr: (([$ts[] | select(.prState == "merged") | .pr] | unique) | join(", ")),
           merged: ([$ts[] | select(.prState == "merged")] | length),
           attempts: ($ts | length),
           lastReason: (if $reason == null then $ts[0].reason else $reason end),
           returned: (((($real[0] | is_failure)) and ($before > 0)) or ($resumed > 0))})) as $tickets
| (if $weekly == true then
     (["# Bilan hebdomadaire Optio — " + ($hours | tostring) + " h",
       "",
       "Période : " + ($since | todate) + " → " + ($now | todate),
       "Source : " + $source,
       "",
       "## Résumé",
       "",
       "- Tâches : " + ($kept | length | tostring),
       "- Blocages : " + ($blocked | length | tostring),
       "- Tickets clos sur preuve : " + ([$tickets[] | select(.merged > 0)] | length | tostring),
       "- Tickets sans preuve de merge : " + ([$tickets[] | select(.merged == 0)] | length | tostring),
       "- Tickets revenus : " + ([$tickets[] | select(.returned)] | length | tostring),
       "- Causes récurrentes : " + ([$causes[] | select(.recurring)] | length | tostring)
         + " (un seul ticket)"]
      + (([$blocked[] | select(.gateUnread)] | length) as $n
         | if $n == 0 then []
           else ["- Checks rouges non lus sur GitHub : " + ($n | tostring)
                 + " (comptés « PR bloquée », attente humaine non exclue)"] end)
      + (if ($raw | length) < $task_limit then []
         else ["- Liste tronquée : la limite de " + ($task_limit | tostring)
               + " tâches est atteinte ; la période peut être incomplète, les compteurs sont des minimums"] end)
      + ["",
       "## Blocages par cause",
       ""]
      + (if ($causes | length) == 0
         then ["Aucun blocage sur la période."]
         else ["| Cause | Tâches | Tickets | Récurrente |", "|---|---|---|---|"]
              + ($causes
                 | map("| " + .cause + " | " + (.tasks | tostring) + " | "
                       + (.tickets | join(", ")) + " | "
                       + (if .recurring then "oui" else "non" end) + " |"))
         end)
      + ["", "Une cause récurrente donne un seul ticket : les causes vues "
         + ($recurring_min | tostring) + " fois ou plus sur la période se suivent dans un seul "
         + "ticket, pas un ticket par tâche. Le bilan ne parle pas à la place du ticket "
         + "d'optio-triage : ses motifs, sa population et sa fenêtre sont plus larges.", ""]
      + ["## Blocages", ""]
      + (if ($blocked | length) == 0
         then ["Aucun blocage sur la période."]
         else ($blocked
               | map("- " + (if .ticket == "inconnu" then .titleShort else .ticket end)
                     + (if .pr == "inconnu" then "" else " (" + .pr + ")" end)
                     + " — " + .cause + " — " + .reason))
         end)
      + ["", "## Tickets clos sur preuve", ""]
      + (if ([$tickets[] | select(.merged > 0)] | length) == 0
         then ["Aucun ticket clos sur preuve."]
         else ([$tickets[] | select(.merged > 0)]
               | map("- " + .ticket + (if .pr == "" then "" else " (" + .pr + ")" end)))
         end)
      + ["", "## Tickets sans preuve de merge", ""]
      + (if ([$tickets[] | select(.merged == 0)] | length) == 0
         then ["Aucun ticket sans preuve de merge."]
         else ([$tickets[] | select(.merged == 0)] | map("- " + .ticket))
         end)
      + ["", "## Tickets revenus", ""]
      + (if ([$tickets[] | select(.returned)] | length) == 0
         then ["Aucun ticket revenu."]
         else ([$tickets[] | select(.returned)]
               | map("- " + .ticket + (if .pr == "" then "" else " (" + .pr + ")" end)
                     + " — " + (.attempts | tostring)
                     + (if .attempts == 1 then " tâche, " else " tâches, " end)
                     + "motif : " + .lastReason))
         end))
   else $task_lines end) as $lines
| $lines | join("\n")
JQ

render_report() {
  local file=$1 source=$2 requests_json=$3 gates_json=$4
  if ! jq -r \
    --argjson hours "$hours" \
    --argjson title_max "$TITLE_MAX" \
    --argjson summary_max "$SUMMARY_MAX" \
    --argjson by_ticket "$by_ticket" \
    --argjson weekly "$weekly" \
    --argjson recurring_min "$RECURRING_MIN" \
    --argjson requests "$requests_json" \
    --argjson gates "$gates_json" \
    --argjson task_limit "$TASK_LIMIT" \
    --arg source "$source" \
    "$jq_program" "$file"; then
    warn "the report could not be rendered"
    return 1
  fi
  return 0
}

# --- PLT-773 : observation des reprises natives ------------------------------

# Compteurs tirés des événements de chaque tâche (GET /api/tasks/<id>/events),
# sur la période et sur la période précédente de même durée (référence). Sans
# jeton, la section le dit. Une lecture en échec est comptée, jamais ignorée.
render_observation() {
  local file=$1 id unread=0
  printf '\n## Observation Optio natif (PLT-773)\n\n'
  optio_token="${OPTIO_REPORT_TOKEN:-${OPTIO_API_TOKEN:-}}"
  if [ -z "$optio_token" ]; then
    echo "- Non lu : aucun jeton de l'API Optio."
    return 0
  fi
  if ! [[ "$api_url" =~ $API_URL_ALLOWED ]]; then
    echo "- Non lu : adresse de l'API Optio non admise."
    return 0
  fi
  workspace_id="${OPTIO_WORKSPACE_ID:-}"
  write_headers "$work_dir/optio-headers" "Authorization: Bearer $optio_token"
  [ -z "$workspace_id" ] || printf 'x-workspace-id: %s\n' "$workspace_id" >>"$work_dir/optio-headers"
  : >"$work_dir/events.ndjson"
  while IFS= read -r id; do
    [ -n "$id" ] || continue
    if ! { http_get "$api_url/api/tasks/$id/events" "$work_dir/event.json" 2>/dev/null &&
      jq -c --arg id "$id" '{id: $id, events: (.events // [])}' "$work_dir/event.json" >>"$work_dir/events.ndjson"; }; then
      unread=$((unread + 1))
    fi
  done <<<"$(hours=$((hours * 2)) task_ids_in_period "$file")"
  jq -r --slurpfile ev "$work_dir/events.ndjson" --argjson hours "$hours" --argjson unread "$unread" '
    def epoch: (. // "") | sub("\\.[0-9]+"; "") | sub("\\+00:00$"; "Z") | (try fromdateiso8601 catch null);
    def median: sort | if length == 0 then null else .[(length - 1) / 2 | floor] end;
    (now - $hours * 3600) as $since | (now - $hours * 7200) as $before
    | ($ev | map({key: .id, value: .events}) | from_entries) as $by
    | [(if type == "array" then . else .tasks end)[]
       | {title: (.title // ""), repo: ((.repoUrl // "") | split("/") | last),
          at: (.createdAt | epoch), events: ($by[.id | tostring] // [])}
       # Tâche d implémentation d un ticket : ni revue, ni correction, ni vérification.
       | . + {ticket: (if (.title | test("vérification")) then null
                       else (.title | [match("^\\[([A-Z]+-[0-9]+)\\]").captures[0].string] | first) end)}
       # Intervalles où la tâche occupe un agent.
       | . + {active: (reduce (.events | sort_by(.createdAt))[] as $e ({open: null, done: []};
           if ($e.toState | IN("queued", "provisioning", "running"))
           then .open //= ($e.createdAt | epoch)
           elif .open != null then .done += [[.open, ($e.createdAt | epoch)]] | .open = null
           else . end)
           | .done + (if .open != null then [[.open, now]] else [] end))}] as $tasks
    | [$tasks[].events[] | select((.createdAt | epoch) >= $since) | .trigger] as $t
    | def n($re): [$t[] | select(test($re))] | length;
      def delay($from; $to): [$tasks[] | select(.ticket != null and .at != null and .at >= $from and .at < $to)
          | .at as $at | [.events[] | select(.trigger | IN("pr_detected", "pr_detected_api", "existing_pr_detected")) | .createdAt | epoch] | min
          | select(. != null) | (. - $at) / 60 | floor] | {m: median, k: length};
      ([$tasks[] | select(.ticket != null) | .ticket as $k | .active[] | select(.[1] >= $since)
        | {k: $k, s: .[0], e: .[1]}] | group_by(.k)
        | map(sort_by(.s) | select([range(1; length) as $i | .[$i].s < ([.[:$i][].e] | max)] | any) | .[0].k)) as $dup
    | delay($since; now + 1) as $now | delay($before; $since) as $ref
    | "- Conflits : \(n("^merge_conflicts$|^auto_resume_conflicts$")), CI rouge : \(n("^ci_failing$|^auto_resume_ci")), changements demandés : \(n("^review_changes_requested$|^auto_resume_review$"))",
      "- Reprises natives : \(n("^auto_resume_")), reprises par appel (dispatch ou humain) : \(n("^(user_resume|user_retry|force_restart)$"))",
      "- Tâches de reprise créées par le dispatch : \([$tasks[] | select(.at != null and .at >= $since and (.title | test("^\\[(CORRIGE|REPRISE) ")))] | length)",
      "- PR mergées : \(n("^pr_merged$")), PR fermées : \(n("^pr_closed$"))",
      "- Tickets avec deux tâches actives en même temps : \($dup | length)\(if $dup == [] then "" else " (" + ($dup | join(", ")) + ")" end)",
      "- Délai tâche vers PR, médiane : \($now.m // "inconnu") min sur \($now.k) ; référence : \($ref.m // "inconnu") min sur \($ref.k) ; seuil : 1,5 x la référence",
      "- Événements illisibles : \($unread) tâche(s)"
  ' "$file"
}

# --- entrée principale -------------------------------------------------------

main() {
  parse_args "$@"

  local source tasks_file requests_json='{}' gates_json='{}'
  work_dir="$(mktemp -d)"
  trap 'rm -rf "$work_dir"' EXIT
  if [ -n "$input_file" ]; then
    [ -r "$input_file" ] || die_usage "cannot read --input file: $input_file"
    tasks_file=$input_file
    source="fichier local $(printf '%s' "$input_file" | tr '\n' ' ')"
  else
    check_api_environment
    if ! fetch_tasks; then
      return 1
    fi
    tasks_file="$work_dir/tasks.json"
    source="API Optio — GET /api/tasks?limit=$TASK_LIMIT (lecture seule)"
  fi

  if ! check_task_list "$tasks_file"; then
    return 1
  fi

  # Les journaux ne se lisent que dans le mode API : une liste locale n'a pas
  # de journal, ses requêtes restent inconnues.
  if [ "$requests" = true ] && [ -z "$input_file" ]; then
    requests_json="$(fetch_requests "$(task_ids_in_period "$tasks_file")")" || return 1
  fi

  if [ "$weekly" = true ]; then
    gates_json="$(fetch_owner_gates "$tasks_file")" || return 1
  fi

  render_report "$tasks_file" "$source" "$requests_json" "$gates_json" || return 1
  # La section d observation ne doit jamais faire perdre le bilan.
  [ "$weekly" = false ] || render_observation "$tasks_file" ||
    echo "- Non lu : le calcul de l'observation a échoué."
}

main "$@"
