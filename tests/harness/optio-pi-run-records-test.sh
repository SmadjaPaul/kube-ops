#!/usr/bin/env bash
# PLT-980 : scripts/optio/pi-run-records.sh contre un faux curl. Aucun réseau, aucun
# cluster, aucune écriture dans le dépôt.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
script="$repo_root/scripts/optio/pi-run-records.sh"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/pi-run-records-test.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

fail() {
  echo "PI_RUN_RECORDS=FAIL $*" >&2
  exit 1
}

mkdir -p "$tmp/bin" "$tmp/api"
cat >"$tmp/bin/curl" <<'FAKE'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"$FAKE_DIR/calls.log"
out="" url=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out=$2; shift 2 ;;
    -m | -w | -H) shift 2 ;;
    -*) shift ;;
    *) url=$1; shift ;;
  esac
done
case "$url" in
  */logs\?search=FACTORY_PI_RECORD\&limit=100) id="${url%/logs*}"; file="$FAKE_DIR/logs-${id##*/}.json" ;;
  */api/tasks\?limit=200) file="$FAKE_DIR/tasks.json" ;;
  *) file=/nonexistent ;;
esac
if [ -f "$file" ]; then cp "$file" "$out"; printf 200; else : >"$out"; printf 500; fi
FAKE
chmod +x "$tmp/bin/curl"

RC=0
run() {
  RC=0
  : >"$tmp/api/calls.log"
  env -u OPTIO_API_URL -u OPTIO_WORKSPACE_ID PATH="$tmp/bin:$PATH" FAKE_DIR="$tmp/api" \
    OPTIO_API_TOKEN=fixture-token bash "$script" "$@" >"$tmp/out" 2>"$tmp/err" || RC=$?
}
expect() { # <filtre jq sur la liste des événements> <message>
  jq -es "$1" "$tmp/out" >/dev/null || fail "$2: $(cat "$tmp/out" "$tmp/err")"
}
summary() { jq -Rce 'fromjson? | objects' "$tmp/err"; }

# record <tâche> <caractère hexadécimal de l'event_id> <heure> [filtre jq]
record() {
  jq -cn --arg task "$1" --arg x "$2" --arg at "2026-12-20T$3:00:00.000Z" '{
    schema: "factory-event.v1", event_id: ($x * 64), type: "task.completed", occurred_at: $at, observed_at: $at,
    source: "optio", actor: {kind: "agent", id: "pi-runner"},
    correlation: {ticket: "PLT-1", task_id: $task, repo: "demo", branch: "optio/x", session_id: "s1"},
    model: {source: "minimax_subscription", model: "code/standard", capability: "code/standard"},
    usage: {input_tokens: 10, output_tokens: 2, cache_read_tokens: 0, cache_write_tokens: 0},
    cost: {amount_usd: 0.4, basis: "imputed_subscription", estimate: true},
    attrs: {harness: "pi", outcome: "completed", turns: 7, skills: ["memory"], corrections: 1, failure_cause: null,
      tool_calls: 9, tool_errors: 2, session_mode: "new", run_id: $task, role: "repo-worker"}} | '"${4:-.}"
}
logs() { # <tâche>, une ligne de journal par ligne de stdin
  jq -Rn '{logs: [inputs | {content: .}]}' >"$tmp/api/logs-$1.json"
}
failed='.type = "task.failed" | .attrs.outcome = "error_max_turns" | .attrs.failure_cause = "max_turns"'

now="$(date -u +%Y-%m-%dT%H:%M:%S.000Z)"
jq -n --arg now "$now" '{tasks: [
  {id: "t-merged", agentType: "pi", prState: "merged", updatedAt: $now},
  {id: "t-closed", agentType: "pi", prState: "closed", updatedAt: $now},
  {id: "t-retry", agentType: "pi", prState: "merged", updatedAt: $now},
  {id: "t-hostile", agentType: "pi", updatedAt: $now},
  {id: "t-silent", agentType: "pi", updatedAt: $now},
  {id: "t-claude", agentType: "claude-code", updatedAt: $now},
  {id: "t-old", agentType: "pi", updatedAt: "2020-01-01T00:00:00.000Z"},
  {id: "../secret", agentType: "pi", updatedAt: $now}]}' >"$tmp/api/tasks.json"

{ echo 'du texte'; echo "FACTORY_PI_RECORD=$(record t-merged a 10)"; } | logs t-merged
echo "FACTORY_PI_RECORD=$(record t-closed b 11)" | logs t-closed
# Un échec, puis deux fois le même run réussi : l'échec reste, le rejeu le plus récent gagne.
{
  echo "FACTORY_PI_RECORD=$(record t-retry c 12 "$failed")"
  echo "FACTORY_PI_RECORD=$(record t-retry d 14 '.attrs.turns = 9')"
  echo "FACTORY_PI_RECORD=$(record t-retry d 13)"
} | logs t-retry
# Lignes écrites par un agent : sept refusées, une nettoyée, une citée et donc ignorée.
{
  echo 'FACTORY_PI_RECORD={LEAK'
  echo "FACTORY_PI_RECORD=$(record t-merged a 23 '.attrs.turns = 999')"
  echo "FACTORY_PI_RECORD=$(record t-hostile 1 15 '.attrs.outcome = "pr_merged"')"
  echo "FACTORY_PI_RECORD=$(record t-hostile 2 15 "$failed | .attrs.failure_cause = \"LEAK texte\"")"
  echo "FACTORY_PI_RECORD=$(record t-hostile 3 15 '.usage.input_tokens = "LEAK"')"
  echo "FACTORY_PI_RECORD=$(record t-hostile 4 15 '.event_id += "\n"')"
  echo "FACTORY_PI_RECORD=$(record t-hostile 5 15 '.type = "task.failed"')"
  echo "FACTORY_PI_RECORD=$(record t-hostile a 15 '.prompt = "LEAK" | .attrs.note = "LEAK" | .correlation.branch = "LEAK x"
    | .attrs.skills = ["memory", "LEAK x", 3] | .cost.estimate = false')"
  echo "cité : FACTORY_PI_RECORD=$(record t-hostile 6 15)"
} | logs t-hostile
logs t-silent </dev/null

run
[ "$RC" -eq 0 ] || fail "exit $RC: $(cat "$tmp/err")"
expect 'length == 5' "nombre d'événements"
expect '[.[].occurred_at] | . == sort' "ordre"
expect 'any(.[]; .correlation.task_id == "t-merged" and .attrs.outcome == "pr_merged" and .attrs.turns == 7)' "PR mergée"
expect 'any(.[]; .correlation.task_id == "t-closed" and .attrs.outcome == "pr_refused")' "PR fermée"
expect '[.[] | select(.correlation.task_id == "t-retry") | [.attrs.outcome, .attrs.failure_cause, .attrs.turns]]
  == [["error_max_turns", "max_turns", 7], ["pr_merged", null, 9]]' "échec gardé et rejeu dédoublonné"
expect '.[] | select(.correlation.task_id == "t-hostile")
  | .cost.estimate == true and .attrs.skills == ["memory"] and (.correlation | has("branch") | not) and .attrs.outcome == "completed"' \
  "ligne nettoyée"
[ "$(summary)" = '{"tasks":5,"records":5,"rejected":7,"unread_logs":0,"full_logs":0,"list_truncated":false}' ] ||
  fail "compte rendu: $(cat "$tmp/err")"
if grep -q LEAK "$tmp/out" "$tmp/err"; then fail "du texte d'agent sort"; fi
if grep -q fixture-token "$tmp/api/calls.log" "$tmp/out" "$tmp/err"; then fail "le jeton sort"; fi
if grep -Eq 't-claude|t-old|secret' "$tmp/api/calls.log"; then fail "tâche hors périmètre lue"; fi

# Journal illisible : le reste sort, avec le code 3.
rm "$tmp/api/logs-t-silent.json"
run
[ "$RC" -eq 3 ] || fail "journal illisible: exit $RC"
expect 'length == 5' "événements perdus par un journal illisible"
logs t-silent </dev/null

# Journal plein, puis liste pleine qui n'atteint pas le début de la période.
seq 100 | logs t-silent
run
[ "$RC" -eq 3 ] || fail "journal plein: exit $RC"
jq -n --arg now "$now" '[range(200) | {id: "c-\(.)", agentType: "claude-code", updatedAt: $now}]' >"$tmp/api/tasks.json"
run
[ "$RC" -eq 3 ] || fail "liste pleine: exit $RC"
[ "$(summary | jq .list_truncated)" = true ] || fail "liste pleine non signalée"

# Erreurs : liste absente ou mal formée, usage, jeton absent.
echo '{}' >"$tmp/api/tasks.json"
run
[ "$RC" -eq 1 ] || fail "liste mal formée: exit $RC"
rm "$tmp/api/tasks.json"
run
[ "$RC" -eq 1 ] || fail "liste absente: exit $RC"
run --hours 0
[ "$RC" -eq 2 ] || fail "--hours 0: exit $RC"
RC=0
env -u OPTIO_API_TOKEN bash "$script" >/dev/null 2>&1 || RC=$?
[ "$RC" -eq 2 ] || fail "jeton absent: exit $RC"

echo "PI_RUN_RECORDS=PASS"
