#!/usr/bin/env bash
# PLT-980 : collecte des enregistrements de run Pi (factory-event.v1).
#
# Le runner Pi (agent-harness, docs/factory-run-records.md) imprime une ligne
# `FACTORY_PI_RECORD=<json>` à la fin de chaque run ; Optio la garde dans le journal
# de la tâche. Ce script relit ces journaux et rend un NDJSON que
# `run_records.py` et `verify_adoption.py --records` d'agent-harness lisent tel quel.
#
# Le journal contient aussi la sortie de l'agent : une ligne n'est donc pas crue.
# Seuls les champs du contrat sortent, validés un à un (listes fermées, motifs,
# entiers), et `task_id` doit être celui de la tâche lue. `repo` et `ticket` viennent
# de la tâche Optio, pas du journal ; `branch` ne sort que si elle est celle de la tâche
# (`optio/task-<id>`), car l'API ne la donne pas. Un préfixe de jeton connu fait
# refuser la ligne. Une ligne refusée est comptée, jamais affichée.
#
# Issue : le dernier run `completed` d'une tâche devient `pr_merged` ou `pr_refused`
# quand Optio donne sa PR mergée ou fermée. Une PR compte donc une fois par tâche.
#
# Usage : bash scripts/optio/pi-run-records.sh [--hours N] [--api-url URL]
#   --hours N   tâches Pi actives depuis N heures (168 par défaut).
#
# Environnement (comme factory-report.sh) : OPTIO_API_TOKEN, OPTIO_API_URL,
# OPTIO_WORKSPACE_ID (facultatif).
#
# Sortie : NDJSON sur stdout, un événement par event_id et par tâche (le plus récent),
# trié par date ; compte rendu JSON sur stderr. Lecture seule, aucun fichier gardé.
# Codes de retour : 0 succès, 1 erreur de lecture, 2 usage ou configuration,
# 3 collecte partielle (les événements lus sont rendus).
set -euo pipefail

readonly DEFAULT_API_URL="http://optio-api.optio.svc.cluster.local:4000"
readonly TASK_LIMIT=200
readonly LOG_LIMIT=100
# Un run réel coûte bien moins ; au-delà, la ligne est refusée.
readonly MAX_USD=100

warn() { echo "pi-run-records: $*" >&2; }
die_usage() {
  warn "$*"
  echo "usage: pi-run-records.sh [--hours N] [--api-url URL]" >&2
  exit 2
}

hours=168
api_url="${OPTIO_API_URL:-$DEFAULT_API_URL}"
while [ $# -gt 0 ]; do
  case "$1" in
    --hours) [ $# -ge 2 ] || die_usage "--hours needs a value"; hours=$2; shift 2 ;;
    --api-url) [ $# -ge 2 ] || die_usage "--api-url needs a value"; api_url=$2; shift 2 ;;
    *) die_usage "unknown argument" ;;
  esac
done
[[ "$hours" =~ ^[1-9][0-9]{0,4}$ ]] || die_usage "--hours must be a positive integer"
# Le jeton ne part que vers le service Optio du cluster ou un port-forward local.
[[ "$api_url" == "$DEFAULT_API_URL" || "$api_url" =~ ^http://(127\.0\.0\.1|localhost):[0-9]{1,5}$ ]] ||
  die_usage "API URL must be the in-cluster Optio service or http://127.0.0.1:<port>"
[ -n "${OPTIO_API_TOKEN:-}" ] || die_usage "OPTIO_API_TOKEN is required"
command -v jq >/dev/null 2>&1 || die_usage "jq is required"

work_dir="$(mktemp -d "${TMPDIR:-/tmp}/pi-run-records.XXXXXX")"
trap 'rm -rf "$work_dir"' EXIT

# Le jeton passe par un fichier en mode 600, jamais en argument.
(
  umask 077
  printf 'Authorization: Bearer %s\n' "$OPTIO_API_TOKEN" >"$work_dir/headers"
  if [ -n "${OPTIO_WORKSPACE_ID:-}" ]; then
    printf 'x-workspace-id: %s\n' "$OPTIO_WORKSPACE_ID" >>"$work_dir/headers"
  fi
)

http_get() {
  local code
  # -q (en premier) ignore ~/.curlrc ; --noproxy : un proxy lirait le jeton, l'adresse étant en http.
  code="$(curl -q -sS --noproxy '*' -m 30 -o "$2" -w '%{http_code}' -H "@$work_dir/headers" "$1" 2>/dev/null)" || return 1
  [[ "$code" =~ ^2[0-9][0-9]$ ]]
}

http_get "$api_url/api/tasks?limit=$TASK_LIMIT" "$work_dir/tasks.json" ||
  { warn "task list unreadable"; exit 1; }

# Tâches Pi de la période, une par ligne : identifiant et état de la PR. Une tâche sans
# date lisible est gardée. `truncated` : la liste est pleine et n'atteint pas le début de la période,
# ou une tâche sans date empêche de le savoir.
jq -c --argjson hours "$hours" --argjson limit "$TASK_LIMIT" '
  def epoch: (. // "" | tostring | sub("\\.[0-9]+"; "") | sub("\\+00:00\\z"; "Z") | fromdateiso8601?) // null;
  (if type == "array" then . else .tasks end)
  | if type != "array" then error("tasks") else . end
  | (now - $hours * 3600) as $since
  | map(. + {at: ((.updatedAt | epoch) // (.createdAt | epoch))}) as $all
  | {truncated: (($all | length) >= $limit and (any($all[]; .at == null) or ([$all[].at] | min) > $since)),
     tasks: [$all[] | select(.agentType == "pi" and (.at == null or .at >= $since))
       | {id: (.id // "" | tostring), pr: (.prState // null),
          repo: ((.repoUrl // "" | tostring | sub("/+\\z"; "") | sub("\\.git\\z"; "") | split("/") | last // "")
            | if test("\\A[A-Za-z0-9][A-Za-z0-9._-]{0,63}\\z") then . else null end),
          ticket: ([(.ticketExternalId // "" | tostring | capture("\\A(?<t>(?:PLT|PRD)-[0-9]{1,7})\\z")?),
            (.title // "" | tostring | capture("\\[(?<t>(?:PLT|PRD)-[0-9]{1,7})\\]")?)] | first | .t?)}
       | select(.id | test("\\A[A-Za-z0-9][A-Za-z0-9._-]{0,63}\\z"))]}
' "$work_dir/tasks.json" >"$work_dir/selection.json" 2>/dev/null ||
  { warn "task list malformed"; exit 1; }

# Une ligne de sortie par ligne FACTORY_PI_RECORD : l'événement reconstruit, ou null.
# shellcheck disable=SC2016
readonly EXTRACT='
  def m($re): if type == "string" and test("\\A(?:" + $re + ")\\z") then . else null end;
  def n: if type == "number" and . >= 0 and . == floor and . <= 9007199254740991 then . else error("count") end;
  def req: if . == null then error("field") else . end;
  def oneof($l): . as $v | if ($l | index([$v])) != null then $v else error("enum") end;
  def compact: with_entries(select(.value != null));
  def id: "[A-Za-z0-9][A-Za-z0-9._:-]{0,63}";
  def when: "[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\\.[0-9]{3}Z";
  def name: "[a-z][a-z0-9-]{0,31}";
  # Liste de agent-harness, factory/harnesses/pi/extensions/failure-cause.mjs ; un code
  # inconnu devient runner_exception, comme chez l emetteur.
  def cause: . as $v | ["no_assistant_message", "not_settled", "aborted", "max_turns", "max_tool_calls",
    "output_truncated", "model_timeout", "quota_exhausted", "gateway_auth", "gateway_unreachable",
    "model_server_error", "model_error", "rate_limited", "output_not_json", "schema_invalid_after_repair",
    "no_assistant_event", "terminated", "killed", "runner_exception"]
    | if index([$v]) != null then $v else "runner_exception" end;
  def no_token: if any(.. | strings; test("(?<![A-Za-z0-9])(?:gh[pousr]_|github_pat_|glpat-|sk-|xox[abeprs]-|AKIA|ASIA|AIza|dp\\.[a-z]+\\.|lin_|npm_|hv[sb]\\.|eyJ)"))
    then error("token") else . end;
  def event:
    .attrs.failure_cause as $cause
    | (.attrs.outcome | oneof(["completed", "error", "error_max_turns"])) as $outcome
    | {
        schema: (.schema | oneof(["factory-event.v1"])),
        event_id: (.event_id | m("[0-9a-f]{64}") | req),
        type: (.type | oneof([if $outcome == "completed" then "task.completed" else "task.failed" end])),
        occurred_at: (.occurred_at | m(when) | req),
        observed_at: (.observed_at | m(when) | req),
        source: (.source | oneof(["optio"])),
        actor: {kind: "agent", id: "pi-runner"},
        correlation: ({
          ticket: $of.ticket,
          task_id: (.correlation.task_id | oneof([$of.id])),
          repo: $of.repo,
          branch: (.correlation.branch | if . == "optio/task-" + $of.id then . else null end),
          session_id: (.correlation.session_id | m(id))
        } | compact),
        model: {
          source: (.model.source | oneof(["claude_subscription", "claude_api", "minimax_subscription"])),
          model: (.model.model | m("[a-z][a-z0-9-]{0,23}(?:/[a-z][a-z0-9-]{0,23})?") | req),
          capability: (.model.capability | oneof(["code/frontier", "text/strong", "code/standard", null]))
        },
        usage: (.usage | {input_tokens: (.input_tokens | n), output_tokens: (.output_tokens | n),
          cache_read_tokens: (.cache_read_tokens | n), cache_write_tokens: (.cache_write_tokens | n)}),
        cost: {
          amount_usd: (.cost.amount_usd | if . == null or (type == "number" and . >= 0 and . <= $max_usd) then . else error("cost") end),
          basis: (.cost.basis | oneof(["imputed_subscription", "api_list_price_estimate"])),
          estimate: true
        },
        attrs: ({
          harness: "pi",
          outcome: $outcome,
          turns: (.attrs.turns | n),
          skills: [.attrs.skills | arrays | .[] | m("[a-z0-9][a-z0-9-]{0,31}") | strings][:24],
          corrections: (.attrs.corrections | n),
          tool_calls: (.attrs.tool_calls | n),
          tool_errors: (.attrs.tool_errors | n),
          session_mode: (.attrs.session_mode | oneof(["new", "resumed"])),
          run_id: (.attrs.run_id | oneof([$of.id, null])),
          role: (.attrs.role | m(name)),
          profile: (.attrs.profile | m(name)),
          bundle_ref: (.attrs.bundle_ref | m("[a-z0-9][a-z0-9._:/-]{0,127}@sha256:[0-9a-f]{64}"))
        } | compact
          | .failure_cause = (if $outcome == "completed" then null else ($cause | cause) end))
      } | no_token;
  .logs | if type != "array" then error("logs") else .[] end
  | .content | strings | select(startswith("FACTORY_PI_RECORD="))
  | (try (ltrimstr("FACTORY_PI_RECORD=") | fromjson | no_token | event) catch null)
'

: >"$work_dir/lines.ndjson"
unread=0
full=0
while IFS= read -r of; do
  task="$(jq -r .id <<<"$of")"
  if ! http_get "$api_url/api/tasks/$task/logs?search=FACTORY_PI_RECORD&limit=$LOG_LIMIT" "$work_dir/log.json" ||
    ! jq -c --argjson of "$of" --argjson max_usd "$MAX_USD" "$EXTRACT" "$work_dir/log.json" >"$work_dir/one.ndjson" 2>/dev/null; then
    unread=$((unread + 1))
    continue
  fi
  cat "$work_dir/one.ndjson" >>"$work_dir/lines.ndjson"
  if [ "$(jq '.logs | length' "$work_dir/log.json")" -ge "$LOG_LIMIT" ]; then full=$((full + 1)); fi
done < <(jq -c '.tasks[]' "$work_dir/selection.json")

# Un event_id et un usage par passage de Pi : une reprise ajoute une ligne. Seul un même
# event_id lu deux fois est dédoublonné (la ligne la plus récente gagne). La tâche
# est dans la clé pour qu'une tâche ne puisse pas remplacer l'événement d'une autre.
jq -cs --slurpfile s "$work_dir/selection.json" '
  ($s[0].tasks | map({(.id): .pr}) | add // {}) as $pr
  | map(objects) | group_by([.correlation.task_id, .event_id]) | map(max_by([.occurred_at, .observed_at]))
  | group_by(.correlation.task_id) | map(
      ({merged: "pr_merged", closed: "pr_refused"}[$pr[.[0].correlation.task_id] // ""]) as $final
      | ([.[] | select(.attrs.outcome == "completed")] | max_by([.occurred_at, .observed_at]) | .event_id?) as $last
      | .[] | if $final != null and .event_id == $last then .attrs.outcome = $final else . end)
  | sort_by(.occurred_at, .event_id) | .[]' "$work_dir/lines.ndjson" >"$work_dir/events.ndjson"
cat "$work_dir/events.ndjson"

summary="$(jq -cn --slurpfile s "$work_dir/selection.json" --slurpfile l "$work_dir/lines.ndjson" \
  --slurpfile e "$work_dir/events.ndjson" --argjson unread "$unread" --argjson full "$full" '
  {tasks: ($s[0].tasks | length), records: ($e | length),
   prs: ([$e[] | select(.attrs.outcome | startswith("pr_")) | .correlation.task_id] | unique | length), rejected: ([$l[] | select(. == null)] | length),
   unread_logs: $unread, full_logs: $full, list_truncated: $s[0].truncated}')"
echo "$summary" >&2
if jq -e '.unread_logs > 0 or .full_logs > 0 or .list_truncated' <<<"$summary" >/dev/null; then
  warn "partial collection"
  exit 3
fi
