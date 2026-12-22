#!/usr/bin/env bash
# PLT-637 / PLT-603 : rapport comparable du coût par livraison de la factory.
#
# Pourquoi : la dépense de la factory se mesurait à la main (lecture tâche par
# tâche). Ce script relit la liste des tâches de l'API Optio (celle de
# scripts/optio/factory-report.sh) et rend, avec les mêmes règles chaque jour
# ou chaque semaine, un rapport Markdown comparable d'une période à l'autre :
# - jetons, requêtes, coût imputé et dépense réelle sont SÉPARÉS : une valeur
#   absente vaut « inconnu », jamais zéro ; la dépense réelle n'a aucune source
#   dans l'API et le dit ;
# - Pi et Claude Code sont distingués (agentType) ;
# - la part de la dépense sans PR mergée, les conflits de PR, les CI en échec,
#   les vérifications annulées et les coupures de quota ont chacune une ligne.
# Déterministe, lecture seule (GET), sans modèle. Aucun nouveau service : le
# script se lance comme factory-report.sh, par le même travail planifié Optio.
#
# Usage :
#   bash scripts/factory-cost-report.sh [--hours N] [--input FILE]
#                                       [--api-url URL] [--requests] [--dump FILE]
# --hours N     période en heures (168 par défaut, une semaine ; 24 pour un jour) ;
# --input FILE  liste de tâches JSON locale (tableau ou {"tasks": [...]}) ;
# --requests    lit le journal de chaque tâche de la période pour compter les
#               requêtes au modèle (« num_turns ») ; sans lui : inconnu.
# --dump FILE   écrit la liste de tâches lue (une seule collecte) : factory-report.sh
#               --weekly --input FILE rend ensuite le bilan PLT-642 sans relire l'API ;
# Environnement : OPTIO_REPORT_TOKEN (jeton dédié au reporting, prioritaire) ou
# OPTIO_API_TOKEN, OPTIO_API_URL, OPTIO_WORKSPACE_ID (comme factory-report.sh ;
# le jeton ne passe jamais en argument).
# Codes de retour : 0 succès, 1 erreur de lecture ou de données, 2 usage.
set -euo pipefail

readonly DEFAULT_API_URL="http://optio-api.optio.svc.cluster.local:4000"
# Le jeton Optio ne part que vers le service du cluster (nom complet, ou nom court dans le namespace optio)
# ou vers un port-forward local.
readonly API_URL_ALLOWED='^http://(optio-api(\.optio\.svc\.cluster\.local)?:4000|(127\.0\.0\.1|localhost):[0-9]{1,5})$'
readonly TASK_LIMIT=200

hours=168
input_file=""
api_url_override=""
requests=false
dump_file=""
work_dir=""

warn() { echo "factory-cost-report: $*" >&2; }
die_usage() {
  warn "$*"
  echo "usage: factory-cost-report.sh [--hours N] [--input FILE] [--api-url URL] [--requests] [--dump FILE]" >&2
  exit 2
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --hours) [ "$#" -ge 2 ] || die_usage "--hours needs a number"; hours=$2; shift 2 ;;
    --input) [ "$#" -ge 2 ] || die_usage "--input needs a file"; input_file=$2; shift 2 ;;
    --api-url) [ "$#" -ge 2 ] || die_usage "--api-url needs an url"; api_url_override=$2; shift 2 ;;
    --requests) requests=true; shift ;;
    --dump) [ "$#" -ge 2 ] || die_usage "--dump needs a file"; dump_file=$2; shift 2 ;;
    -h | --help) echo "usage: factory-cost-report.sh [--hours N] [--input FILE] [--api-url URL] [--requests] [--dump FILE]"; exit 0 ;;
    *) die_usage "unknown argument: $1" ;;
  esac
done
case "$hours" in '' | *[!0-9]*) die_usage "--hours must be a non-negative integer" ;; esac
command -v jq >/dev/null || { warn "jq is required"; exit 2; }

# Une lecture en GET ; les en-têtes (jeton) passent par un fichier en mode 600.
http_get() {
  local url=$1 out=$2 code
  # API Optio, en http : ni ~/.curlrc (-q, en premier) ni proxy, qui lirait le jeton.
  if ! code="$(curl -q --noproxy '*' -sS -o "$out" -w '%{http_code}' -H "@$work_dir/headers" "$url" 2>/dev/null)"; then
    warn "the Optio API is unreachable"
    return 1
  fi
  [[ "$code" =~ ^2[0-9][0-9]$ ]] || { warn "the Optio API answered HTTP $code"; return 1; }
  jq -e . "$out" >/dev/null 2>&1 || { warn "the Optio API did not answer JSON"; return 1; }
}

fetch_requests() {
  local ids=$1 id turns unread=0
  : >"$work_dir/requests.ndjson"
  while IFS= read -r id; do
    [ -n "$id" ] || continue
    turns=null
    if http_get "$api_url/api/tasks/$id/logs?search=num_turns&limit=5" "$work_dir/log.json"; then
      turns="$(jq -r '[.logs[]? | (.content // "" | tostring)
                     | scan("\"num_turns\"[[:space:]]*:[[:space:]]*([0-9]+)")
                     | .[0] | tonumber] | (max // "null")' "$work_dir/log.json" 2>/dev/null || echo null)"
    else
      unread=$((unread + 1))
    fi
    jq -cn --arg id "$id" --argjson turns "${turns:-null}" '{($id): $turns}' >>"$work_dir/requests.ndjson"
  done <<<"$ids"
  [ "$unread" -eq 0 ] || warn "$unread journaux illisibles : requêtes inconnues"
  jq -s 'add // {}' "$work_dir/requests.ndjson"
}

IFS= read -r -d '' jq_program <<'JQ' || true
def txt: if . == null then "" elif type == "string" then . else tostring end;
def num: if type == "number" then . elif type == "string" and test("^-?[0-9]+(\\.[0-9]+)?$") then tonumber else null end;
def iso_epoch: (if type == "string" then . else "" end) | sub("\\.[0-9]+"; "") | sub("\\+00:00$"; "Z") | (try fromdateiso8601 catch null);
def fmt: if . == null then "inconnu" else tostring end;
def usd: if . == null then "inconnu" else "$" + (((. * 100 | round) / 100) | tostring) end;
def pct($a; $b): if $b == 0 then "n/a" else ((($a * 1000 / $b | round) / 10) | tostring) + " %" end;
def sum: if length == 0 then null else add end;

# Une tâche : une seule classe, la première qui correspond.
def klass:
  (.title | ascii_downcase) as $t | (.reason | ascii_downcase) as $r
  | if .merged then "mergée"
    elif ($t | test("vérification runtime")) and .state == "cancelled" then "vérification annulée"
    elif ($t | test("vérification runtime")) then "vérification sans merge"
    elif (.conflict or .checks == "conflicts" or ($r | test("conflict"))) then "conflit de PR"
    elif (.checks == "failing" or ($r | test("ci_failing|checks failing"))) then "CI en échec"
    elif (.prState == "closed") then "PR fermée sans merge"
    elif ($r | test("usage limit|rate limit|(^|[^0-9])429([^0-9]|$)|too many requests")) then "quota"
    else "autre sans PR mergée" end;

def norm:
  . as $x
  | ($x.updatedAt // $x.createdAt // "" | txt | iso_epoch) as $epoch
  | {id: ($x.id // "" | txt), title: ($x.title // $x.name // "" | txt),
     state: ($x.state // "" | txt | ascii_downcase),
     prState: ($x.prState // "" | txt | ascii_downcase),
     merged: (($x.prState // "" | txt | ascii_downcase) == "merged"),
     checks: ($x.prChecksStatus // "" | txt | ascii_downcase),
     conflict: (($x.conflicts // false | txt) == "true"),
     reason: ($x.errorMessage // "" | txt | split("Agent stderr")[0] // "" | .[0:300]),
     agent: (($x.agentType // "" | txt) as $a | if $a == "" then "inconnu" else $a end),
     inTok: ($x.inputTokens | num), outTok: ($x.outputTokens | num),
     cache: ($x.cacheReadTokens | num), cost: ($x.costUsd | num),
     tokAny: ((($x.inputTokens | num) // 0) + (($x.outputTokens | num) // 0)),
     requests: ($requests[($x.id // "" | txt)] // null), epoch: $epoch};

(if type == "array" then . elif (type == "object" and (.tasks? | type) == "array") then .tasks else [] end) as $raw
| (now) as $now | ($now - ($hours * 3600)) as $since
| [$raw[] | norm | select(.epoch == null or .epoch >= $since)
   | . + {cost: (if .cost == 0 and .tokAny > 0 then null else .cost end), klass: klass, tok: (if .inTok == null or .outTok == null then null else .inTok + .outTok end)}] as $rows
| ([$rows[] | select(.epoch == null)] | length) as $undated
| ([$rows[].agent] | unique) as $agents
| def agg($set):
    {tasks: ($set | length), merged: ([$set[] | select(.merged)] | length),
     tok: ([$set[] | .tok | select(. != null)] | sum),
     cache: ([$set[] | .cache | select(. != null)] | sum),
     req: ([$set[] | .requests | select(. != null)] | sum),
     cost: ([$set[] | .cost | select(. != null)] | sum),
     noCost: ([$set[] | select(.cost == null)] | length),
     noTok: ([$set[] | select(.tok == null)] | length),
     noReq: ([$set[] | select(.requests == null)] | length),
     noCache: ([$set[] | select(.cache == null)] | length)};
  def part($v; $n; f): if $v == null then "inconnu" elif $n == 0 then ($v | f) else ("≥ " + ($v | f) + " (" + ($n | tostring) + " inconnues)") end;
  def per($n; $m; $u): if $m == 0 or $n == null or $u > 0 then null else ($n / $m) end;
  def perf($n; $m; $u; f): if $m == 0 then "n/a" elif $n == null or $u > 0 then "inconnu" else ($n / $m | f) end;
  ([$agents[] as $a | {agent: $a} + agg([$rows[] | select(.agent == $a)])]) as $by
| (agg($rows)) as $all
| ["# Coût par livraison de la factory — " + ($hours | tostring) + " h", "",
   "Période : " + ($since | todate) + " → " + ($now | todate),
   "Source : " + $source, "",
   "Unités séparées : les jetons (entrée + sortie, cache lu à part), les requêtes (tours de l'agent), le coût imputé (costUsd d'Optio, tarif de la passerelle, pas une facture) et la dépense réelle. Une valeur absente vaut « inconnu », jamais zéro.", "",
   "## Par agent", "",
   "| Agent | Tâches | PR mergées | Jetons | Cache lu | Requêtes | Coût imputé | Jetons / PR mergée | Requêtes / PR mergée | Coût imputé total / PR mergée |",
   "|---|---|---|---|---|---|---|---|---|---|"]
  + ([$by[] | "| " + .agent + " | " + (.tasks | tostring) + " | " + (.merged | tostring)
      + " | " + part(.tok; .noTok; tostring) + " | " + part(.cache; .noCache; tostring) + " | " + part(.req; .noReq; tostring)
      + " | " + part(.cost; .noCost; usd)
      + " | " + perf(.tok; .merged; .noTok; round | tostring)
      + " | " + perf(.req; .merged; .noReq; . * 10 | round / 10 | tostring)
      + " | " + perf(.cost; .merged; .noCost; usd) + " |"])
  + ["", "Tâches sans jetons : " + ($all.noTok | tostring) + ", sans coût : " + ($all.noCost | tostring)
     + ". Un coût imputé à 0 pour une tâche qui a des jetons (Pi) est compté non mesuré (inconnu). « ≥ X (n inconnues) » : somme partielle ; les ratios par PR sont alors « inconnu ». Tâches à date illisible (gardées dans la période) : " + ($undated | tostring) + ".",
     "Dépense réelle (facture du fournisseur) : inconnue, aucune source dans l'API Optio ; à lire chez le fournisseur.", "",
     "## Part de la dépense sans PR mergée", "",
     "| Agent | Coût imputé | Dont sans PR mergée | Part | Tâches sans PR mergée |",
     "|---|---|---|---|---|"]
  + ([$agents[] as $a
      | ([$rows[] | select(.agent == $a)]) as $s
      | ([$s[] | select(.merged | not)]) as $n
      | ([$s[] | .cost | select(. != null)] | sum) as $c
      | ([$s[] | select(.cost == null)] | length) as $uc
      | ([$n[] | .cost | select(. != null)] | sum) as $cn
      | ([$n[] | select(.cost == null)] | length) as $ucn
      | "| " + $a + " | " + part($c; $uc; usd) + " | " + part($cn; $ucn; usd) + " | "
        + (if $c == null or $cn == null or $uc > 0 then "inconnu" else pct($cn; $c) end)
        + " | " + ($n | length | tostring) + " |"])
  + ["", "## Où va la dépense sans PR mergée", "",
     "| Classe | Tâches | Coût imputé | Part du coût imputé total |", "|---|---|---|---|"]
  + ([$rows[] | select(.merged | not)] | group_by(.klass)
     | map({k: .[0].klass, n: length, c: ([.[] | .cost | select(. != null)] | sum),
            u: ([.[] | select(.cost == null)] | length)})
     | sort_by(-(.c // 0))
     | map("| " + .k + " | " + (.n | tostring) + " | " + part(.c; .u; usd) + " | "
           + (if .c == null or .u > 0 or $all.cost == null or $all.noCost > 0 then "inconnu" else pct(.c; $all.cost) end) + " |"))
  + [""]
| join("\n")
JQ

main() {
  local tasks_file source requests_json='{}' api_url token ws
  if [ -n "$input_file" ]; then
    [ -r "$input_file" ] || die_usage "cannot read --input file: $input_file"
    tasks_file=$input_file
    source="fichier local"
  else
    token="${OPTIO_REPORT_TOKEN:-${OPTIO_API_TOKEN:-}}"
    [ -n "$token" ] || die_usage "OPTIO_REPORT_TOKEN or OPTIO_API_TOKEN is required"
    ws="${OPTIO_WORKSPACE_ID:-}"
    api_url="${api_url_override:-${OPTIO_API_URL:-$DEFAULT_API_URL}}"
    [[ "$api_url" =~ $API_URL_ALLOWED ]] ||
      die_usage "the API URL must be the in-cluster Optio service or http://127.0.0.1:<port>"
    work_dir="$(mktemp -d)"
    trap 'rm -rf "$work_dir"' EXIT
    (umask 077 && : >"$work_dir/headers")
    {
      printf 'Authorization: Bearer %s\n' "$token"
      printf 'Content-Type: application/json\n'
      if [ -n "$ws" ]; then printf 'x-workspace-id: %s\n' "$ws"; fi
    } >>"$work_dir/headers"
    http_get "$api_url/api/tasks?limit=$TASK_LIMIT" "$work_dir/tasks.json" || return 1
    tasks_file="$work_dir/tasks.json"
    if [ -n "$dump_file" ]; then (umask 077 && cp "$tasks_file" "$dump_file"); fi
    source="API Optio — GET /api/tasks?limit=$TASK_LIMIT (lecture seule)"
    if [ "$requests" = true ]; then
      requests_json="$(fetch_requests "$(jq -r --argjson h "$hours" '
        (if type == "array" then . else .tasks end)[] | select(.id != null) | .id | tostring' "$tasks_file")")" || return 1
    fi
  fi
  jq -e 'type == "array" or (type == "object" and (.tasks? | type) == "array")' "$tasks_file" >/dev/null 2>&1 ||
    { warn "the task list is neither an array nor an object with a tasks array"; return 1; }
  jq -r --argjson hours "$hours" --argjson requests "$requests_json" --arg source "$source" "$jq_program" "$tasks_file"
}

main
