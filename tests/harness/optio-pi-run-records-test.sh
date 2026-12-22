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
    -m | -w | -H | --noproxy) shift 2 ;;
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
    correlation: {ticket: "PLT-1", task_id: $task, repo: "demo", branch: "optio/task-\($task)", session_id: "s1"},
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
  {id: "t-merged", agentType: "pi", prState: "merged", updatedAt: $now, ticketExternalId: "PRD-7",
    title: "[PLT-9] titre", repoUrl: "https://github.com/x/vrai.git"},
  {id: "t-closed", agentType: "pi", prState: "closed", updatedAt: $now, ticketExternalId: 42, title: "[PLT-9] titre"},
  {id: "t-retry", agentType: "pi", prState: "merged", updatedAt: $now},
  {id: "t-hostile", agentType: "pi", updatedAt: $now},
  {id: "t-silent", agentType: "pi", updatedAt: $now},
  {id: "t-claude", agentType: "claude-code", updatedAt: $now},
  {id: "t-old", agentType: "pi", updatedAt: "2020-01-01T00:00:00.000Z"},
  {id: "../secret", agentType: "pi", updatedAt: $now}]}' >"$tmp/api/tasks.json"

{ echo 'du texte'; echo "FACTORY_PI_RECORD=$(record t-merged a 10)"; } | logs t-merged
echo "FACTORY_PI_RECORD=$(record t-closed b 11)" | logs t-closed
# Un échec, un run réussi, puis deux fois le même run réussi : l'échec reste, le rejeu le
# plus récent gagne et lui seul porte la PR.
{
  echo "FACTORY_PI_RECORD=$(record t-retry c 12 "$failed")"
  echo "FACTORY_PI_RECORD=$(record t-retry d 14 '.attrs.turns = 9')"
  echo "FACTORY_PI_RECORD=$(record t-retry d 13)"
  # Même heure d'événement, lu plus tôt : l'ordre des lignes ne compte pas, `observed_at` départage.
  echo "FACTORY_PI_RECORD=$(record t-retry d 14 '.attrs.turns = 8 | .observed_at = "2026-12-20T13:59:00.000Z"')"
  echo "FACTORY_PI_RECORD=$(record t-retry e 12)"
} | logs t-retry
# Lignes écrites par un agent : treize refusées, deux nettoyées, une citée et donc ignorée.
# Les faux jetons sont assemblés ici pour ne pas ressembler à un secret dans Git.
digest="$(printf 'c%.0s' {1..64})"
gh_token="gh""p_LEAK0123456789"
sk_token="s""k-leak-0123456789"
{
  echo 'FACTORY_PI_RECORD={LEAK'
  echo "FACTORY_PI_RECORD=$(record t-merged a 23 '.attrs.turns = 999')"
  echo "FACTORY_PI_RECORD=$(record t-hostile 1 15 '.attrs.outcome = "pr_merged"')"
  echo "FACTORY_PI_RECORD=$(record t-hostile 2 15 "$failed | .attrs.failure_cause = \"LEAK texte\"")"
  echo "FACTORY_PI_RECORD=$(record t-hostile 3 15 '.usage.input_tokens = "LEAK"')"
  echo "FACTORY_PI_RECORD=$(record t-hostile 4 15 '.event_id += "\n"')"
  echo "FACTORY_PI_RECORD=$(record t-hostile 5 15 '.type = "task.failed"')"
  echo "FACTORY_PI_RECORD=$(record t-hostile a 15 '.prompt = "LEAK" | .attrs.note = "LEAK" | .correlation.branch = "LEAK/x"
    | .correlation.repo = "LEAK" | .correlation.session_id = "LEAK x" | .attrs.bundle_ref = "LEAK x"
    | .attrs.skills = ["memory", "LEAK x", 3] | .cost.estimate = false')"
  echo "FACTORY_PI_RECORD=$(record t-hostile 7 15 '.cost.amount_usd = 100.01')"
  echo "FACTORY_PI_RECORD=$(record t-hostile 8 15 '.cost.amount_usd = "LEAK"')"
  echo "FACTORY_PI_RECORD=$(record t-hostile 9 15 ".attrs.bundle_ref = \"ghcr.io/x/${gh_token,,}@sha256:$digest\"")"
  echo "FACTORY_PI_RECORD=$(record t-hostile b 15 ".correlation.session_id = \"x_$gh_token\"")"
  echo "FACTORY_PI_RECORD=$(record t-hostile c 15 ".attrs.skills = [\"$sk_token\"]")"
  # Un jeton dans un champ que le script retire fait aussi refuser la ligne.
  echo "FACTORY_PI_RECORD=$(record t-hostile e 15 ".prompt = \"$gh_token\"")"
  echo "FACTORY_PI_RECORD=$(record t-hostile d 15 '.attrs.run_id = "t-merged"')"
  echo "cité : FACTORY_PI_RECORD=$(record t-hostile 6 15)"
} | logs t-hostile
logs t-silent </dev/null

run
[ "$RC" -eq 0 ] || fail "exit $RC: $(cat "$tmp/err")"
expect 'length == 7' "nombre d'événements"
expect '[.[].occurred_at] | . == sort' "ordre"
expect 'any(.[]; .correlation.task_id == "t-merged" and .correlation.repo == "vrai"
  and .correlation.ticket == "PRD-7" and .correlation.branch == "optio/task-t-merged" and .attrs.outcome == "pr_merged" and .attrs.turns == 7)' "PR mergée"
expect 'any(.[]; .correlation.task_id == "t-closed" and .correlation.ticket == "PLT-9"
  and (.correlation | has("repo") | not) and .attrs.outcome == "pr_refused")' "PR fermée"
expect '[.[] | select(.correlation.task_id == "t-retry") | [.attrs.outcome, .attrs.failure_cause, .attrs.turns]]
  == [["error_max_turns", "max_turns", 7], ["completed", null, 7], ["pr_merged", null, 9]]' "échec gardé et rejeu dédoublonné"
expect '[.[] | select(.correlation.task_id == "t-hostile")] | length == 2
  and (.[0].attrs | .outcome == "error_max_turns" and .failure_cause == "runner_exception")
  and (.[1] | .cost.estimate == true and .attrs.skills == ["memory"] and .attrs.outcome == "completed"
    and (.attrs | has("bundle_ref") | not) and (.correlation | keys == ["task_id"]))' \
  "ligne nettoyée"
[ "$(summary)" = '{"tasks":5,"records":7,"prs":3,"rejected":13,"unread_logs":0,"full_logs":0,"list_truncated":false}' ] ||
  fail "compte rendu: $(cat "$tmp/err")"
if grep -qi leak "$tmp/out" "$tmp/err"; then fail "du texte d'agent sort"; fi
if grep -q fixture-token "$tmp/api/calls.log" "$tmp/out" "$tmp/err"; then fail "le jeton sort"; fi
if grep -Eq 't-claude|t-old|secret' "$tmp/api/calls.log"; then fail "tâche hors périmètre lue"; fi

# Journal illisible : le reste sort, avec le code 3.
rm "$tmp/api/logs-t-silent.json"
run
[ "$RC" -eq 3 ] || fail "journal illisible: exit $RC"
expect 'length == 7' "événements perdus par un journal illisible"
logs t-silent </dev/null

# Journal plein, puis liste pleine qui n'atteint pas le début de la période.
seq 100 | logs t-silent
run
[ "$RC" -eq 3 ] || fail "journal plein: exit $RC"
jq -n --arg now "$now" '[range(200) | {id: "c-\(.)", agentType: "claude-code", updatedAt: $now}]' >"$tmp/api/tasks.json"
run
[ "$RC" -eq 3 ] || fail "liste pleine: exit $RC"
[ "$(summary | jq .list_truncated)" = true ] || fail "liste pleine non signalée"
# Liste pleine qui remonte assez loin : complète ; avec une tâche sans date, on ne peut pas le savoir.
jq '.[0].updatedAt = "2020-01-01T00:00:00Z"' "$tmp/api/tasks.json" >"$tmp/api/t" && mv "$tmp/api/t" "$tmp/api/tasks.json"
run
[ "$RC" -eq 0 ] || fail "liste pleine et complète: exit $RC"
jq 'del(.[1].updatedAt)' "$tmp/api/tasks.json" >"$tmp/api/t" && mv "$tmp/api/t" "$tmp/api/tasks.json"
run
[ "$RC" -eq 3 ] || fail "liste pleine avec une tâche sans date: exit $RC"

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

# Le jeton ne part vers aucun autre hôte : refus avant tout appel. Un port-forward local passe.
for url in https://api.example.com http://optio-api.optio.svc.cluster.local:4000.example.com \
  http://127.0.0.1:4000@example.com http://127.0.0.1.example.com:4000 http://optio-api.optio.svc.cluster.local:4000/x; do
  run --api-url "$url"
  [ "$RC" -eq 2 ] || fail "hôte non admis $url: exit $RC"
  [ ! -s "$tmp/api/calls.log" ] || fail "appel vers un hôte non admis: $url"
done
run --api-url http://127.0.0.1:4000
[ "$RC" -eq 1 ] && [ -s "$tmp/api/calls.log" ] || fail "port-forward local refusé: exit $RC"
RC=0
: >"$tmp/api/calls.log"
env OPTIO_API_URL=https://api.example.com PATH="$tmp/bin:$PATH" FAKE_DIR="$tmp/api" OPTIO_API_TOKEN=fixture-token \
  bash "$script" >/dev/null 2>&1 || RC=$?
[ "$RC" -eq 2 ] && [ ! -s "$tmp/api/calls.log" ] || fail "OPTIO_API_URL non admise: exit $RC"

# bundle_ref : seule une image nommée par son condensat sort ; toute autre forme est retirée.
jq -n --arg now "$now" '{tasks: [{id: "t-bundle", agentType: "pi", updatedAt: $now}]}' >"$tmp/api/tasks.json"
bundle() { # <valeur>, affiche le champ rendu ou null
  echo "FACTORY_PI_RECORD=$(record t-bundle a 15 ".attrs.bundle_ref = \"$1\"")" | logs t-bundle
  run
  [ "$RC" -eq 0 ] || fail "bundle_ref $1: exit $RC"
  jq -r '.attrs.bundle_ref' "$tmp/out"
}
for ref in "ghcr.io/x/bundles@sha256:$digest" "registre.example:5000/x/bundles:v1@sha256:$digest"; do
  [ "$(bundle "$ref")" = "$ref" ] || fail "bundle_ref valide retirée: $ref"
done
# Aucun appel ne lit ~/.curlrc ni ne passe par un proxy.
if grep -Ev '^-q .*--noproxy \* ' "$tmp/api/calls.log"; then fail "appel sans -q ou sans --noproxy"; fi
for ref in ghcr.io/x/bundles:latest "ghcr.io/x/bundles@sha256:${digest%?}" "ghcr.io/x/bundles@sha256:${digest}0" \
  "texte ghcr.io/x/bundles@sha256:$digest" "sha256:$digest"; do
  [ "$(bundle "$ref")" = null ] || fail "bundle_ref acceptée: $ref"
done

echo "PI_RUN_RECORDS=PASS"
