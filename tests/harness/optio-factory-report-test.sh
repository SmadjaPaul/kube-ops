#!/usr/bin/env bash
# PLT-540 : tests de scripts/optio/factory-report.sh.
#
# Le script rend un rapport Markdown de ce que chaque tâche Optio a fait et de
# ce qu'elle demande : une ligne par tâche (état, ticket, PR, motif, résumé du
# résultat, tokens, coût) et, en tête, les compteurs et la liste des tâches
# needs_attention. Il est déterministe, en lecture seule, sans modèle.
#
# Ce test le joue hors réseau : une liste locale de tâches (--input) et, pour
# le seul cas qui parle à l'API, un faux curl qui sert une fixture et journalise
# les requêtes. Aucun appel réseau, aucun accès cluster.
#
# Cas couverts : usage (--help, option inconnue, --hours invalide, --input
# illisible) ; liste vide ; liste complète (compteurs par état, tâches sans
# compte de tokens, liste needs_attention, ligne par tâche, échappement
# Markdown, résumé tronqué) ; champs absents (« inconnu », jamais zéro) ;
# forme de l'API ({"tasks": [...]}) ; période (tâche récente gardée, tâche
# ancienne écartée, tâche sans horodatage conservée) ; appel API (une seule
# requête GET /api/tasks?limit=200, aucun jeton dans la sortie ni dans la ligne
# de commande, en-têtes présents) ; par ticket (PLT-637 : tableaux par ticket
# et par type d'agent, tentatives en échec comprises) ; requêtes au modèle
# (journal de chaque tâche) ; bilan hebdomadaire (PLT-642 : échecs par cause,
# tickets clos sur preuve, tickets revenus, une cause récurrente donne un seul
# ticket, une revue réussie n'est pas un blocage) ; erreur d'API ; jq 1.6 ;
# le dépôt n'est pas modifié par le test.
set -euo pipefail
unset OPTIO_REPORT_TOKEN OPTIO_API_TOKEN OPTIO_API_URL OPTIO_WORKSPACE_ID

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
script="$repo_root/scripts/optio/factory-report.sh"
test_file="$repo_root/tests/harness/optio-factory-report-test.sh"
fixture_dir="$repo_root/tests/fixtures/optio-factory-report"
bash_list="$repo_root/scripts/check-bash-tests.list"

command -v jq >/dev/null || { echo "OPTIO_FACTORY_REPORT=BLOCKED reason=jq_required"; exit 2; }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

fail() {
  echo "OPTIO_FACTORY_REPORT=FAIL $*" >&2
  exit 1
}

[[ -f "$script" ]] || fail "reason=missing_script path=$script"
[[ -r "$fixture_dir/tasks-empty.json" ]] || fail "reason=missing_fixture path=$fixture_dir"

# Le test doit tourner dans la porte locale canonique.
grep -qx 'tests/harness/optio-factory-report-test.sh' "$bash_list" ||
  fail "reason=not_listed file=scripts/check-bash-tests.list"

# Le rapport est en lecture seule : le script ne doit jamais choisir une autre
# méthode que GET, ni contenir un verbe d'écriture. Le motif suit l'option de
# méthode de curl (--request, --request=) : une option du script qui commence
# par --request ne l'est pas.
if grep -nE '(^|[^-])-X[[:space:]]|--request([=[:space:]]|$)' "$script"; then
  fail "reason=explicit_method_detected"
fi
if grep -nE '(^|[^A-Za-z])(POST|PUT|PATCH|DELETE)([^A-Za-z]|$)' "$script"; then
  fail "reason=write_verb_detected"
fi

# jq 1.6 lève une erreur « capture requires a match » quand l'entrée ne
# correspond pas à l'expression régulière ; jq 1.7 renvoie un résultat vide.
# Ce shim rejoue le comportement de jq 1.6 : le rapport doit être le même avec
# les deux versions.
real_jq="$(command -v jq)"
jq16_bin="$tmp/jq16"
mkdir -p "$jq16_bin"
cat >"$jq16_bin/jq" <<SHIM
#!/usr/bin/env bash
# Émulateur de jq 1.6 : capture/1 échoue quand l'entrée ne correspond pas et
# expose les captures nommées sous .namedCaptures.
set -euo pipefail
override='def capture(\$re): ([match(\$re)] | if length == 0 then error("capture requires a match") else .[0] | {captures: .captures, namedCaptures: (.captures | map({key: .name, value: .string}) | from_entries)} end); '
args=("\$@")
main=0
for arg in "\${args[@]}"; do
  if [ "\$arg" = "--slurpfile" ]; then
    main=1
  fi
done
if ((main)); then
  last=\$((\${#args[@]} - 1))
  args[\$last]="\$override\${args[\$last]}"
fi
exec "$real_jq" "\${args[@]}"
SHIM
chmod +x "$jq16_bin/jq"

# --- faux curl ---------------------------------------------------------------

# Le faux curl sert une fixture locale et journalise la méthode, l'URL, la
# ligne de commande et les en-têtes sous forme d'empreinte : le test vérifie
# ainsi qu'aucun secret ne passe en argument et qu'aucune écriture n'est
# demandée à l'API.
make_fake_curl() {
  local bin_dir=$1
  mkdir -p "$bin_dir"
  cat >"$bin_dir/curl" <<'FAKE'
#!/usr/bin/env bash
set -uo pipefail
dir="${OPTIO_REPORT_FAKE_DIR:?fake dir}"
printf '%s\n' "$*" >>"$dir/argv.log"

method=GET
out=""
writeout=""
url=""
args=("$@")
i=0
while [ "$i" -lt "${#args[@]}" ]; do
  a="${args[$i]}"
  case "$a" in
    -o) out="${args[$((i + 1))]:-}"; i=$((i + 2));;
    -w) writeout="${args[$((i + 1))]:-}"; i=$((i + 2));;
    -X|--request) method="${args[$((i + 1))]:-}"; i=$((i + 2));;
    -H)
      h="${args[$((i + 1))]:-}"
      case "$h" in
        @*)
          hfile="${h#@}"
          if [ -r "$hfile" ]; then
            while IFS= read -r line; do
              [ -n "$line" ] || continue
              hname="${line%%:*}"
              hval="${line#*:}"
              hval="${hval# }"
              printf '%s\t%s\n' "$hname" \
                "$(printf '%s' "$hval" | sha256sum | cut -d' ' -f1)" >>"$dir/headers.log"
            done <"$hfile"
          fi
          ;;
        *)
          printf '%s\t%s\n' "${h%%:*}" \
            "$(printf '%s' "${h#*:}" | sha256sum | cut -d' ' -f1)" >>"$dir/headers.log"
          ;;
      esac
      i=$((i + 2));;
    -*) i=$((i + 1));;
    *) url="$a"; i=$((i + 1));;
  esac
done

printf '%s\t%s\n' "$method" "$url" >>"$dir/calls.log"

status=200
serve=""
if [ -f "$dir/response.json" ]; then
  serve="$dir/response.json"
fi
# Un journal de tâche : logs-<id>.json quand la fixture existe, la liste des
# tâches sinon.
case "$url" in
  */api/tasks/*/logs*)
    log_id="${url#*/api/tasks/}"
    log_id="${log_id%%/logs*}"
    if [ -f "$dir/logs-$log_id.json" ]; then
      serve="$dir/logs-$log_id.json"
    fi
    ;;
esac
if [ -f "$dir/response.status" ]; then
  status="$(cat "$dir/response.status")"
fi
if [ -n "$serve" ] && [ -f "$serve" ]; then
  if [ -n "$out" ]; then cp "$serve" "$out"; else cat "$serve"; fi
else
  [ -n "$out" ] && : >"$out"
  status=404
fi

if [ -n "$writeout" ]; then
  printf '%s' "$writeout" | sed "s/%{http_code}/$status/g"
fi
FAKE
  chmod +x "$bin_dir/curl"
}

# --- helpers -----------------------------------------------------------------

RC=0
run_report() {
  RC=0
  bash "$script" "$@" >"$tmp/out" 2>"$tmp/err" || RC=$?
}

expect_rc() {
  local want=$1 name=$2
  [[ "$RC" == "$want" ]] ||
    fail "reason=unexpected_rc case=$name want=$want got=$RC err=$(tr '\n' ' ' <"$tmp/err")"
}

expect_contains() {
  local needle=$1 name=$2
  grep -Fq -- "$needle" "$tmp/out" ||
    fail "reason=missing_text case=$name needle=$needle out=$(tr '\n' ' ' <"$tmp/out")"
}

expect_missing() {
  local needle=$1 name=$2
  if grep -Fq -- "$needle" "$tmp/out"; then
    fail "reason=unexpected_text case=$name needle=$needle out=$(tr '\n' ' ' <"$tmp/out")"
  fi
}

# La ligne d'un tableau qui contient le texte donné.
row_of() {
  local needle=$1
  grep -F -- "$needle" "$tmp/out" | grep -F '|' | head -n 1
}

# La cellule n-ième (1) d'une ligne de tableau. La barre verticale échappée
# (\|) ne sépare pas deux cellules.
cell_of() {
  local line=$1 index=$2
  printf '%s' "$line" \
    | sed 's/\\|/@PIPE@/g' \
    | awk -F'|' -v i="$index" '{ gsub(/^ +| +$/, "", $(i + 1)); print $(i + 1) }' \
    | sed 's/@PIPE@/|/g'
}

# Empreinte de l'état du dépôt : le test ne doit rien y écrire.
repo_snapshot() {
  {
    git -C "$repo_root" status --porcelain --untracked-files=all
    find "$repo_root/scripts/optio" "$repo_root/tests/harness" "$repo_root/tests/fixtures" \
      "$repo_root/scripts/check-bash-tests.list" -type f -exec sha256sum {} + 2>/dev/null | sort
  } | sha256sum | cut -d" " -f1
}

snapshot_before="$(repo_snapshot)"
cases=0

# --- 1. usage ----------------------------------------------------------------

run_report --help
expect_rc 0 help
expect_contains "usage: optio/factory-report.sh" help
cases=$((cases + 1))

run_report --unknown-flag
expect_rc 2 unknown-flag
cases=$((cases + 1))

run_report --hours abc
expect_rc 2 hours-not-a-number
cases=$((cases + 1))

run_report --hours -1
expect_rc 2 hours-negative
cases=$((cases + 1))

run_report --input "$tmp/absent.json"
expect_rc 2 input-missing
cases=$((cases + 1))

# --- 2. données invalides ----------------------------------------------------

printf 'pas du json\n' >"$tmp/broken.json"
run_report --input "$tmp/broken.json"
expect_rc 1 input-not-json
cases=$((cases + 1))

printf '{"limit": 200}\n' >"$tmp/wrong-shape.json"
run_report --input "$tmp/wrong-shape.json"
expect_rc 1 input-wrong-shape
cases=$((cases + 1))

# --- 3. liste vide -----------------------------------------------------------

run_report --input "$fixture_dir/tasks-empty.json"
expect_rc 0 empty
expect_contains "- Tâches : 0" empty
expect_contains "- Par état : aucune" empty
expect_contains "- Sans compte de tokens : 0" empty
expect_contains "Aucune tâche en needs_attention." empty
expect_contains "Aucune tâche sur la période." empty
cases=$((cases + 1))

# --- 4. liste complète -------------------------------------------------------

run_report --input "$fixture_dir/tasks-full.json" --hours 1000000
expect_rc 0 full
expect_contains "# Rapport Optio — 1000000 h" full
expect_contains "- Tâches : 3" full
expect_contains "- Par état : completed 1, failed 1, needs_attention 1" full
# Une seule tâche n'a aucun compte de tokens.
expect_contains "- Sans compte de tokens : 1" full
# La période est annoncée.
grep -Eq '^Période : [0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z → ' "$tmp/out" ||
  fail "reason=missing_period case=full out=$(tr '\n' ' ' <"$tmp/out")"
# La liste needs_attention porte le motif.
expect_contains "- PLT-541 (#2106) — ci_failing_needs_attention" full
# Une ligne par tâche : état, ticket, PR, motif, résumé, tokens, coût.
row="$(row_of "[PLT-540] Rapport sans modèle")"
[[ -n "$row" ]] || fail "reason=missing_row case=full"
[[ "$(cell_of "$row" 2)" == "completed" ]] ||
  fail "reason=unexpected_state case=full cell=$(cell_of "$row" 2)"
[[ "$(cell_of "$row" 3)" == "PLT-540" ]] ||
  fail "reason=unexpected_ticket case=full cell=$(cell_of "$row" 3)"
[[ "$(cell_of "$row" 4)" == "#2107" ]] ||
  fail "reason=unexpected_pr case=full cell=$(cell_of "$row" 4)"
[[ "$(cell_of "$row" 5)" == "inconnu" ]] ||
  fail "reason=unexpected_reason case=full cell=$(cell_of "$row" 5)"
[[ "$(cell_of "$row" 7)" == "1234 (in 800 / out 434)" ]] ||
  fail "reason=unexpected_tokens case=full cell=$(cell_of "$row" 7)"
[[ "$(cell_of "$row" 8)" == "\$0.4210" ]] ||
  fail "reason=unexpected_cost case=full cell=$(cell_of "$row" 8)"
[[ "$(cell_of "$row" 9)" == "2026-01-01T00:10:00.000Z" ]] ||
  fail "reason=unexpected_activity case=full cell=$(cell_of "$row" 9)"
# La tâche en échec : un motif, un seul sens de tokens.
row="$(row_of "[PLT-542] Corriger le rapport")"
[[ -n "$row" ]] || fail "reason=missing_row case=failed"
[[ "$(cell_of "$row" 2)" == "failed" ]] ||
  fail "reason=unexpected_state case=failed cell=$(cell_of "$row" 2)"
[[ "$(cell_of "$row" 5)" == "agent_crashed" ]] ||
  fail "reason=unexpected_reason case=failed cell=$(cell_of "$row" 5)"
[[ "$(cell_of "$row" 7)" == "800 (in)" ]] ||
  fail "reason=unexpected_tokens case=failed cell=$(cell_of "$row" 7)"
# Le résumé est tronqué et la barre verticale du titre est échappée.
expect_contains "…" full
expect_contains "PLT-542] Corriger le rapport \\| valeurs manquantes" full
cases=$((cases + 1))

# --- 5. champs absents : « inconnu », jamais zéro ----------------------------

run_report --input "$fixture_dir/tasks-missing-fields.json" --hours 1000000
expect_rc 0 missing-fields
expect_contains "- Tâches : 3" missing-fields
expect_contains "- Sans compte de tokens : 3" missing-fields
row="$(row_of "[PLT-543] Une tâche sans compte")"
[[ -n "$row" ]] || fail "reason=missing_row case=missing-fields"
# La tâche sans rien : chaque champ absent vaut « inconnu », pas zéro.
row="$(grep -F -- "| inconnu | inconnu | inconnu | inconnu | inconnu | inconnu | inconnu | inconnu | inconnu |" \
  "$tmp/out" | head -n 1)"
[[ -n "$row" ]] || fail "reason=missing_empty_row case=missing-fields"
for index in 1 2 3 4 5 6 7 8 9; do
  [[ "$(cell_of "$row" "$index")" == "inconnu" ]] ||
    fail "reason=unexpected_cell case=missing-fields index=$index cell=$(cell_of "$row" "$index")"
done
# La tâche qui n'a qu'un état : le reste est inconnu.
row="$(row_of "[PLT-543] Une tâche sans compte")"
[[ "$(cell_of "$row" 2)" == "running" ]] ||
  fail "reason=unexpected_state case=missing-fields cell=$(cell_of "$row" 2)"
# Le ticket est déduit du titre quand l'API ne le donne pas.
[[ "$(cell_of "$row" 3)" == "PLT-543" ]] ||
  fail "reason=unexpected_ticket case=missing-fields cell=$(cell_of "$row" 3)"
for index in 4 5 6 7 8 9; do
  [[ "$(cell_of "$row" "$index")" == "inconnu" ]] ||
    fail "reason=unexpected_cell case=missing-fields index=$index cell=$(cell_of "$row" "$index")"
done
# Aucun zéro ne remplace un champ absent.
if grep -Eq '\| (0|[$]0) ' "$tmp/out"; then
  fail "reason=zero_for_absent_field case=missing-fields out=$(tr '\n' ' ' <"$tmp/out")"
fi
cases=$((cases + 1))

# --- 6. forme de l'API : {"tasks": [...]} ------------------------------------

run_report --input "$fixture_dir/tasks-api-shape.json" --hours 1000000
expect_rc 0 api-shape
expect_contains "- Tâches : 1" api-shape
expect_contains "PLT-544" api-shape
cases=$((cases + 1))

# --- 7. période --------------------------------------------------------------

# Une tâche récente, une tâche ancienne, une tâche sans horodatage.
jq -n '
  (now) as $n
  | [
      {id: "recent", title: "[PLT-900] Tâche récente", state: "completed",
       createdAt: (($n - 3600) | todate), updatedAt: (($n - 3600) | todate)},
      {id: "old", title: "[PLT-901] Tâche ancienne", state: "completed",
       createdAt: (($n - 172800) | todate), updatedAt: (($n - 172800) | todate)},
      {id: "undated", title: "[PLT-902] Tâche sans horodatage", state: "completed"}
    ]' >"$tmp/window.json"

run_report --input "$tmp/window.json"
expect_rc 0 window
expect_contains "- Tâches : 2" window
expect_contains "PLT-900" window
expect_contains "PLT-902" window
expect_missing "PLT-901" window
cases=$((cases + 1))

# --- 8. appel de l'API : une seule lecture, aucun secret --------------------

api_dir="$tmp/api"
mkdir -p "$api_dir/bin"
cp "$fixture_dir/tasks-full.json" "$api_dir/response.json"
: >"$api_dir/calls.log"
: >"$api_dir/argv.log"
: >"$api_dir/headers.log"
make_fake_curl "$api_dir/bin"

RC=0
PATH="$api_dir/bin:$PATH" \
  OPTIO_REPORT_FAKE_DIR="$api_dir" \
  OPTIO_API_TOKEN="fake-optio-token" \
  OPTIO_API_URL="http://optio-api.optio.svc.cluster.local:4000" \
  OPTIO_WORKSPACE_ID="fake-workspace" \
  bash "$script" --hours 1000000 >"$tmp/out" 2>"$tmp/err" || RC=$?
[[ "$RC" == "0" ]] || fail "reason=unexpected_rc case=api got=$RC err=$(tr '\n' ' ' <"$tmp/err")"
grep -Fq "PLT-540" "$tmp/out" || fail "reason=missing_report case=api"
# Une seule requête, en lecture, sur la liste des tâches.
[[ "$(wc -l <"$api_dir/calls.log" | tr -d ' ')" == "1" ]] ||
  fail "reason=unexpected_call_count case=api calls=$(tr '\n' ' ' <"$api_dir/calls.log")"
grep -Fq "GET" "$api_dir/calls.log" || fail "reason=unexpected_method case=api"
grep -Fq "/api/tasks?limit=200" "$api_dir/calls.log" ||
  fail "reason=unexpected_url case=api calls=$(tr '\n' ' ' <"$api_dir/calls.log")"
# Le jeton et l'espace de travail ne sont ni affichés ni passés en argument.
for secret in fake-optio-token fake-workspace; do
  if grep -Fq "$secret" "$tmp/out" "$tmp/err"; then
    fail "reason=secret_in_output case=api secret=$secret"
  fi
  if grep -Fq "$secret" "$api_dir/argv.log"; then
    fail "reason=secret_in_argv case=api secret=$secret"
  fi
done
# Les secrets sont dans les en-têtes, jamais dans la ligne de commande.
optio_hash="$(printf '%s' "Bearer fake-optio-token" | sha256sum | cut -d' ' -f1)"
workspace_hash="$(printf '%s' "fake-workspace" | sha256sum | cut -d' ' -f1)"
grep -Fq "Authorization	$optio_hash" "$api_dir/headers.log" ||
  fail "reason=missing_optio_header case=api headers=$(cat "$api_dir/headers.log")"
grep -Fq "x-workspace-id	$workspace_hash" "$api_dir/headers.log" ||
  fail "reason=missing_workspace_header case=api headers=$(cat "$api_dir/headers.log")"
cases=$((cases + 1))

# --- 8 bis. hôte de l'API ------------------------------------------------------

# Même appel que le travail planifié : aucune adresse donnée ; puis les autres adresses admises.
for url in "" http://127.0.0.1:4000 http://localhost:14000; do
  : >"$api_dir/calls.log"
  RC=0
  PATH="$api_dir/bin:$PATH" OPTIO_REPORT_FAKE_DIR="$api_dir" OPTIO_API_TOKEN="fake-optio-token" OPTIO_API_URL="$url" \
    bash "$script" --hours 1000000 >"$tmp/out" 2>"$tmp/err" || RC=$?
  [[ "$RC" == "0" ]] || fail "reason=unexpected_rc case=api-host url=$url got=$RC"
  grep -Fq "${url:-http://optio-api.optio.svc.cluster.local:4000}/api/tasks" "$api_dir/calls.log" ||
    fail "reason=unexpected_url case=api-host url=$url"
  # Ni ~/.curlrc ni proxy.
  if grep -Ev '^-q --noproxy \* ' "$api_dir/argv.log"; then fail "reason=proxy_not_disabled case=api-host"; fi
done
# Tout autre hôte : code 2, avant le premier appel.
for url in https://api.example.com http://optio-api:4000 http://127.0.0.1.example.com:4000; do
  : >"$api_dir/calls.log"
  RC=0
  PATH="$api_dir/bin:$PATH" OPTIO_REPORT_FAKE_DIR="$api_dir" OPTIO_API_TOKEN="fake-optio-token" OPTIO_API_URL="$url" \
    bash "$script" >"$tmp/out" 2>"$tmp/err" || RC=$?
  [[ "$RC" == "2" ]] || fail "reason=unexpected_rc case=api-refused url=$url got=$RC"
  [[ ! -s "$api_dir/calls.log" ]] || fail "reason=call_before_refusal case=api-refused url=$url"
done
# --input : hors réseau, OPTIO_API_URL ne fait pas échouer ; le bilan hebdomadaire ne l'appelle pas.
printf '[]\n' >"$tmp/empty-tasks.json"
for weekly in "" --weekly; do
  : >"$api_dir/calls.log"
  RC=0
  # shellcheck disable=SC2086
  PATH="$api_dir/bin:$PATH" OPTIO_REPORT_FAKE_DIR="$api_dir" OPTIO_API_TOKEN="fake-optio-token" \
    OPTIO_API_URL="https://api.example.com" \
    bash "$script" $weekly --input "$tmp/empty-tasks.json" >"$tmp/out" 2>"$tmp/err" || RC=$?
  [[ "$RC" == "0" ]] || fail "reason=unexpected_rc case=input-offline weekly=$weekly got=$RC"
  if grep -Fq "api.example.com" "$api_dir/calls.log"; then fail "reason=call_to_refused_host case=input-offline"; fi
done
grep -Fq "adresse de l'API Optio non admise" "$tmp/out" || fail "reason=missing_notice case=input-offline"
# Un --api-url explicite non admis reste refusé, même avec --input.
RC=0
bash "$script" --input "$tmp/empty-tasks.json" --api-url https://api.example.com >"$tmp/out" 2>"$tmp/err" || RC=$?
[[ "$RC" == "2" ]] || fail "reason=unexpected_rc case=input-api-url got=$RC"
cases=$((cases + 1))

# --- 9. erreur d'API ---------------------------------------------------------

printf '500\n' >"$api_dir/response.status"
RC=0
PATH="$api_dir/bin:$PATH" \
  OPTIO_REPORT_FAKE_DIR="$api_dir" \
  OPTIO_API_TOKEN="fake-optio-token" \
  OPTIO_API_URL="http://optio-api.optio.svc.cluster.local:4000" \
  bash "$script" >"$tmp/out" 2>"$tmp/err" || RC=$?
[[ "$RC" != "0" ]] || fail "reason=unexpected_rc case=api-error got=0"
grep -Fq "HTTP 500" "$tmp/err" || fail "reason=missing_error case=api-error err=$(cat "$tmp/err")"
cases=$((cases + 1))

# --- 10. jeton absent --------------------------------------------------------

RC=0
env -u OPTIO_API_TOKEN bash "$script" >"$tmp/out" 2>"$tmp/err" || RC=$?
[[ "$RC" == "2" ]] || fail "reason=unexpected_rc case=missing-token got=$RC"
cases=$((cases + 1))

# --- 11. jq 1.6 : le même rapport ---------------------------------------------

RC=0
PATH="$jq16_bin:$PATH" bash "$script" --input "$fixture_dir/tasks-full.json" \
  --hours 1000000 >"$tmp/out" 2>"$tmp/err" || RC=$?
[[ "$RC" == "0" ]] || fail "reason=unexpected_rc case=jq16 got=$RC err=$(tr '\n' ' ' <"$tmp/err")"
expect_contains "- Tâches : 3" jq16
expect_contains "- Par état : completed 1, failed 1, needs_attention 1" jq16
expect_contains "- PLT-541 (#2106) — ci_failing_needs_attention" jq16
cases=$((cases + 1))

# --- 12. par ticket (PLT-637) ------------------------------------------------

run_report --input "$fixture_dir/tasks-tickets.json" --hours 1000000 --by-ticket
expect_rc 0 by-ticket
expect_contains "## Par ticket" by-ticket
expect_contains "## Par type d'agent" by-ticket
# Deux tickets, un mergé, quatre exécutions.
expect_contains "- Tickets : 2 (mergés : 1) — exécutions : 4" by-ticket
# Une ligne par ticket et par type d'agent : la tentative en échec compte
# dans les exécutions et dans les échecs.
expect_contains "| PLT-637 | #2220 (merged) | claude-code | 2 | 1 | inconnu | 1350 | \$0.471 |" by-ticket
expect_contains "| PLT-637 | #2220 (merged) | pi | 1 | 0 | inconnu | 600 | \$0.0731 |" by-ticket
expect_contains "| PLT-638 | #2221 (open) | claude-code | 1 | 0 | inconnu | inconnu | inconnu |" by-ticket
# Le tableau par type d'agent : la comparaison Pi contre Claude Code.
expect_contains "| claude-code | 2 | 3 | 1 | inconnu | 1350 | \$0.471 |" by-ticket
expect_contains "| pi | 1 | 1 | 0 | inconnu | 600 | \$0.0731 |" by-ticket
# Le cache d'une tâche Pi n'est pas exposé par l'API : la limite est dite.
expect_contains "sous-évalués" by-ticket
cases=$((cases + 1))

# Sans --by-ticket, le rapport reste une ligne par tâche.
run_report --input "$fixture_dir/tasks-tickets.json" --hours 1000000
expect_rc 0 no-by-ticket
expect_missing "## Par ticket" no-by-ticket
cases=$((cases + 1))

# --- 13. requêtes au modèle : le journal de chaque tâche ----------------------

tickets_dir="$tmp/api-tickets"
mkdir -p "$tickets_dir/bin"
cp "$fixture_dir/tasks-tickets.json" "$tickets_dir/response.json"
cat >"$tickets_dir/logs-task-claude.json" <<'JSON'
{"logs": [{"content": "{\"type\":\"result\",\"num_turns\":12,\"total_cost_usd\":0.42}"}]}
JSON
: >"$tickets_dir/calls.log"
: >"$tickets_dir/argv.log"
make_fake_curl "$tickets_dir/bin"

RC=0
PATH="$tickets_dir/bin:$PATH" \
  OPTIO_REPORT_FAKE_DIR="$tickets_dir" \
  OPTIO_API_TOKEN="fake-optio-token" \
  OPTIO_API_URL="http://optio-api.optio.svc.cluster.local:4000" \
  bash "$script" --hours 1000000 --by-ticket --requests >"$tmp/out" 2>"$tmp/err" || RC=$?
[[ "$RC" == "0" ]] || fail "reason=unexpected_rc case=requests got=$RC err=$(tr '\n' ' ' <"$tmp/err")"
# Le journal de chaque tâche de la période est lu, en lecture.
grep -Fq "/api/tasks/task-claude/logs?search=num_turns" "$tickets_dir/calls.log" ||
  fail "reason=missing_logs_call case=requests calls=$(tr '\n' ' ' <"$tickets_dir/calls.log")"
if grep -Eq '(^|[^-])-X[[:space:]]' "$tickets_dir/argv.log"; then
  fail "reason=write_call case=requests argv=$(tr '\n' ' ' <"$tickets_dir/argv.log")"
fi
# Les requêtes au modèle sont lues dans le journal ; une tâche dont le journal
# ne les porte pas garde des requêtes inconnues.
expect_contains "| PLT-637 | #2220 (merged) | claude-code | 2 | 1 | 12 | 1350 | \$0.471 |" requests
expect_contains "| PLT-638 | #2221 (open) | claude-code | 1 | 0 | inconnu | inconnu | inconnu |" requests
cases=$((cases + 1))

# --- 14. --requests avec une liste locale : aucun journal lu -----------------

run_report --input "$fixture_dir/tasks-tickets.json" --hours 1000000 --by-ticket --requests
expect_rc 0 requests-local
expect_contains "| PLT-637 | #2220 (merged) | claude-code | 2 | 1 | inconnu | 1350 | \$0.471 |" requests-local
cases=$((cases + 1))

# --- 15. bilan hebdomadaire (PLT-642) -----------------------------------------

run_report --weekly --input "$fixture_dir/tasks-weekly.json" --hours 1000000
expect_rc 0 weekly
expect_contains "# Bilan hebdomadaire Optio — 1000000 h" weekly
expect_contains "- Tâches : 13" weekly
expect_contains "- Blocages : 12" weekly
expect_contains "- Tickets clos sur preuve : 1" weekly
expect_contains "- Tickets sans preuve de merge : 9" weekly
expect_contains "- Tickets revenus : 2" weekly
# Les causes, dans un ordre fixe : le premier motif qui correspond gagne.
expect_contains "| quota | 2 | PLT-641 | non |" weekly
expect_contains "| budget de requêtes | 1 | PLT-646 | non |" weekly
# Un délai d'attente du pod reste une panne de pod, même quand le motif dit
# « connection refused ».
expect_contains "| pod en panne | 3 | PLT-640, PLT-644 | oui |" weekly
expect_contains "| outil absent | 1 | PLT-643 | non |" weekly
expect_contains "| agent arrêté sans PR | 1 | PLT-648 | non |" weekly
expect_contains "| accès refusé | 1 | PLT-645 | non |" weekly
# Une PR dont les checks échouent et une PR en conflit sont des PR bloquées.
expect_contains "| PR bloquée | 2 | PLT-642, PLT-649 | non |" weekly
expect_contains "| non classée | 1 | PLT-647 | non |" weekly
# Une cause récurrente donne un seul ticket.
expect_contains "Une cause récurrente donne un seul ticket" weekly
expect_contains "- Causes récurrentes : 1 (un seul ticket)" weekly
# Un ticket clos sur preuve : la PR mergée fait preuve.
expect_contains "- PLT-640 (#2230)" weekly
# Un ticket revenu : une réussite puis un échec, ou une reprise.
expect_contains "## Tickets revenus" weekly
expect_contains "- PLT-640 (#2230) — 2 tâches, motif : agent_crashed" weekly
expect_contains "- PLT-641 — 2 tâches, motif : 429 Too Many Requests" weekly
# Le motif publié s'arrête avant la sortie brute de l'agent.
expect_contains "- PLT-647 — non classée — échec inattendu du runner" weekly
expect_missing "Agent stderr" weekly
expect_missing "sortie brute de l'agent" weekly
cases=$((cases + 1))

# La période par défaut du bilan hebdomadaire est une semaine.
run_report --weekly --input "$fixture_dir/tasks-weekly.json"
expect_rc 0 weekly-default
expect_contains "# Bilan hebdomadaire Optio — 168 h" weekly-default
# Le bilan hebdomadaire ne se mélange pas au rapport par tâche.
expect_missing "## Tâches" weekly-default
expect_missing "## Needs attention" weekly-default
cases=$((cases + 1))

# Les options du rapport par ticket ne font pas partie du bilan hebdomadaire.
run_report --weekly --by-ticket --input "$fixture_dir/tasks-weekly.json"
expect_rc 2 weekly-with-by-ticket
cases=$((cases + 1))

# Une revue, une correction ou une vérification réussie n'ouvre pas de PR :
# elle n'est ni un blocage ni un motif de ticket revenu
# (scripts/optio/triage.py:no_pr_expected).
# Une revue qui échoue pour un autre motif reste un blocage : le motif décide.
cat >"$tmp/revue.json" <<'JSON'
[{"id": "r-0", "title": "[PLT-900] Une tâche réussie", "state": "completed",
  "ticketExternalId": "PLT-900", "updatedAt": "2026-11-28T10:00:00.000Z"},
 {"id": "r-4", "title": "[REVUE PR-2224 1]", "state": "needs_attention", "ticketExternalId": "PLT-903", "errorMessage": "429 Too Many Requests", "updatedAt": "2026-11-29T13:00:00.000Z"},
 {"id": "r-1", "title": "[REVUE PR-2223 4a7a5a56]", "state": "needs_attention",
  "ticketExternalId": "PLT-900", "errorMessage": "needs_attention, did not open a pull request",
  "updatedAt": "2026-11-29T10:00:00.000Z"},
 {"id": "r-2", "title": "[CORRIGE PR-2223 1]", "state": "needs_attention",
  "ticketExternalId": "PLT-901", "errorMessage": "needs_attention, did not open a pull request",
  "updatedAt": "2026-11-29T11:00:00.000Z"},
 {"id": "r-3", "title": "[PLT-902] vérification RUNTIME", "state": "needs_attention",
  "ticketExternalId": "PLT-902", "errorMessage": "needs_attention, did not open a pull request",
  "updatedAt": "2026-11-29T12:00:00.000Z"}]
JSON

run_report --weekly --input "$tmp/revue.json" --hours 1000000
expect_rc 0 weekly-revue
expect_contains "- Tâches : 5" weekly-revue
expect_contains "- Blocages : 1" weekly-revue
expect_contains "| quota | 1 | PLT-903 | non |" weekly-revue
expect_contains "- Tickets revenus : 0" weekly-revue
expect_missing "agent arrêté sans PR" weekly-revue
cases=$((cases + 1))

# PLT-955 : un appel d'outil MiniMax rendu en texte dans le résumé n'est pas « sans PR »,
# même pour une revue. Une vérification réussie qui cite le marqueur (p-3) n'est pas un blocage. Données fictives.
cat >"$tmp/tool-parse.json" <<'JSON'
[{"id": "p-1", "title": "[PLT-904] x", "state": "needs_attention", "ticketExternalId": "PLT-904",
  "errorMessage": "needs_attention, did not open a pull request",
  "resultSummary": "Je modifie.\n]<]minimax[>[<invoke name=\"Edit\">x]<]minimax[>[</invoke>\n", "updatedAt": "2026-11-29T10:00:00.000Z"},
 {"id": "p-2", "title": "[REVUE PR-2223 4a7a5a56]", "state": "needs_attention", "ticketExternalId": "PLT-905",
  "errorMessage": "needs_attention, did not open a pull request",
  "resultSummary": "]<]minimax[>[<invoke name=\"Read\">x]<]minimax[>[</invoke>", "updatedAt": "2026-11-29T11:00:00.000Z"},
 {"id": "p-3", "title": "[PLT-906] vérification RUNTIME", "state": "needs_attention", "ticketExternalId": "PLT-906",
  "errorMessage": "needs_attention, did not open a pull request",
  "resultSummary": "Le motif ]<]minimax[>[</invoke> est classé.\nOPTIO_VERIF=PASS", "updatedAt": "2026-11-29T12:00:00.000Z"}]
JSON

run_report --weekly --input "$tmp/tool-parse.json" --hours 1000000
expect_rc 0 weekly-tool-parse
expect_contains "- Blocages : 2" weekly-tool-parse
expect_contains "| model_tool_parse | 2 | PLT-904, PLT-905 | non |" weekly-tool-parse
expect_missing "agent arrêté sans PR" weekly-tool-parse
cases=$((cases + 1))

# Un bilan vide : aucune section ne ment sur une absence.
run_report --weekly --input "$fixture_dir/tasks-empty.json"
expect_rc 0 weekly-empty
expect_contains "- Tâches : 0" weekly-empty
expect_contains "Aucun blocage sur la période." weekly-empty
expect_contains "Aucun ticket clos sur preuve." weekly-empty
expect_contains "Aucun ticket revenu." weekly-empty
cases=$((cases + 1))

# Le même bilan avec jq 1.6.
RC=0
PATH="$jq16_bin:$PATH" bash "$script" --weekly --input "$fixture_dir/tasks-weekly.json" \
  --hours 1000000 >"$tmp/out" 2>"$tmp/err" || RC=$?
[[ "$RC" == "0" ]] || fail "reason=unexpected_rc case=jq16-weekly got=$RC err=$(tr '\n' ' ' <"$tmp/err")"
expect_contains "| quota | 2 | PLT-641 | non |" jq16-weekly
expect_contains "- Tâches : 13" jq16-weekly
# La reprise « (tentative N) » est lue de la même façon par jq 1.6.
expect_contains "- Tickets revenus : 2" jq16-weekly
cases=$((cases + 1))

# PLT-642 : PR mergée exclue, « weekly limit » = quota, attente humaine
# distincte d'une PR bloquée. Le faux curl répond pour GitHub : aucun réseau.
gh_bin="$tmp/gh-bin"
mkdir -p "$gh_bin"
cat >"$gh_bin/curl" <<'FAKE'
#!/usr/bin/env bash
out="" url=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) out=$2; shift 2 ;;
    -w | -H | -m) shift 2 ;;
    -*) shift ;;
    *) url=$1; shift ;;
  esac
done
code=200
red() { printf '{"total_count":1,"check_runs":[{"id":1,"name":"%s","conclusion":"failure"}]}' "$1"; }
case "$url" in
  */pulls/1) echo '{"head":{"sha":"aaaaaaa"}}' >"$out" ;;
  */pulls/2) echo '{"head":{"sha":"bbbbbbb"}}' >"$out" ;;
  */commits/aaaaaaa/*) red policy-check >"$out" ;;
  */commits/bbbbbbb/*) red v1-contract >"$out" ;;
  *) code=404; echo '{}' >"$out" ;;
esac
printf '%s' "$code"
FAKE
chmod +x "$gh_bin/curl"
jq -n '
  def task($n; $state; $pr; $prstate; $msg):
    {id: ("g-" + ($n | tostring)), title: "x", state: $state, ticketExternalId: ("PLT-" + ($n | tostring)),
     prUrl: (if $pr == null then null else "https://github.com/SmadjaPaul/kube-ops/pull/" + ($pr | tostring) end),
     prState: $prstate, prChecksStatus: (if $pr == null then null else "failing" end), errorMessage: $msg};
  [task(1; "pr_opened"; 1; "open"; null),
   task(2; "needs_attention"; 2; "open"; "ci_failing_needs_attention"),
   task(3; "pr_opened"; 3; "open"; null),
   task(4; "completed"; 4; "merged"; null),
   task(5; "needs_attention"; 4; "open"; "ci_failing_needs_attention"),
   task(6; "failed"; null; null; "You\u0027ve hit your weekly limit")]' >"$tmp/gates.json"
RC=0
PATH="$gh_bin:$PATH" bash "$script" --weekly --input "$tmp/gates.json" >"$tmp/out" 2>"$tmp/err" || RC=$?
expect_rc 0 weekly-gates
expect_contains "- Blocages : 4" weekly-gates
expect_contains "| quota | 1 | PLT-6 | non |" weekly-gates
expect_contains "| PR bloquée | 2 | PLT-2, PLT-3 | non |" weekly-gates
expect_contains "| attente humaine | 1 | PLT-1 | non |" weekly-gates
expect_contains "- Checks rouges non lus sur GitHub : 1" weekly-gates
expect_missing "- PLT-5 (#4) — " weekly-gates
expect_missing "Liste tronquée" weekly-gates
cases=$((cases + 1))

# La liste atteint la limite de l'API : le bilan le dit.
jq -n '[range(200) | {id: tostring, title: "x", state: "completed"}]' >"$tmp/full.json"
run_report --weekly --input "$tmp/full.json"
expect_rc 0 weekly-truncated
expect_contains "- Liste tronquée : la limite de 200 tâches est atteinte" weekly-truncated
cases=$((cases + 1))

# Les listes de checks restent celles du dispatch.
for name in OWNER_GATE_CHECKS ADVISORY_CHECKS; do
  [[ "$(grep "^readonly $name=" "$script")" == "$(grep "^readonly $name=" "$repo_root/scripts/optio/dispatch.sh")" ]] ||
    fail "reason=check_list_drift name=$name"
done
cases=$((cases + 1))

# --- PLT-773 : observation des reprises natives (faux curl, aucun réseau) -----

mkdir -p "$tmp/obs-bin"
jq -n '(now - 3600) as $t | def at($s): ($t + $s) | todate;
  [{id: "a", title: "[PLT-1] un", createdAt: at(0)}, {id: "b", title: "[PLT-1] un (2)", createdAt: at(60)},
   {id: "c", title: "[CORRIGE PR-1 1]", createdAt: at(60)}]' >"$tmp/obs.json"
jq -n '(now - 3600) as $t | def e($s; $to; $tr): {createdAt: (($t + $s) | todate), toState: $to, trigger: $tr};
  {events: [e(0; "running"; "worktree_created"), e(600; "pr_opened"; "pr_detected"),
            e(700; "needs_attention"; "merge_conflicts"), e(800; "queued"; "auto_resume_ci-fix")]}' >"$tmp/obs-events.json"
cat >"$tmp/obs-bin/curl" <<SHIM
#!/usr/bin/env bash
while [ \$# -gt 0 ]; do [ "\$1" = -o ] && out=\$2; shift; done
cp "$tmp/obs-events.json" "\$out"; printf 200
SHIM
chmod +x "$tmp/obs-bin/curl"
out="$(PATH="$tmp/obs-bin:$PATH" OPTIO_REPORT_TOKEN=fixture bash "$script" --weekly --input "$tmp/obs.json")" ||
  fail "case=observation reason=exit"
for line in "- Conflits : 3, CI rouge : 3, changements demandés : 0" "- Reprises natives : 3," \
  "- Tâches de reprise créées par le dispatch : 1" "- Tickets avec deux tâches actives en même temps : 1 (PLT-1)" \
  "médiane : 9 min sur 2" "- Événements illisibles : 0 tâche(s)"; do
  grep -qF -- "$line" <<<"$out" || fail "case=observation missing=$line"
done
cases=$((cases + 1))
for trigger in pr_detected_api existing_pr_detected; do
  jq --arg t "$trigger" '(.events[] | select(.trigger == "pr_detected") | .trigger) = $t' "$tmp/obs-events.json" >"$tmp/obs-alt.json"
  out="$(sed "s/obs-events/obs-alt/" "$tmp/obs-bin/curl" >"$tmp/obs-bin/curl.alt" && mkdir -p "$tmp/alt-bin" &&
    install -m 755 "$tmp/obs-bin/curl.alt" "$tmp/alt-bin/curl" &&
    PATH="$tmp/alt-bin:$PATH" OPTIO_REPORT_TOKEN=fixture bash "$script" --weekly --input "$tmp/obs.json")"
  grep -qF -- "médiane : 9 min sur 2" <<<"$out" || fail "case=observation-$trigger"
done
cases=$((cases + 1))
# Un calcul impossible n'enlève pas le bilan.
echo '{"events": [1]}' >"$tmp/obs-events.json"
out="$(PATH="$tmp/obs-bin:$PATH" OPTIO_REPORT_TOKEN=fixture bash "$script" --weekly --input "$tmp/obs.json" 2>/dev/null)" ||
  fail "case=observation-broken reason=exit"
grep -qF -- "- Non lu : le calcul de l'observation a échoué." <<<"$out" || fail "case=observation-broken"
cases=$((cases + 1))
out="$(env -u OPTIO_REPORT_TOKEN -u OPTIO_API_TOKEN bash "$script" --weekly --input "$tmp/obs.json")"
grep -qF -- "- Non lu : aucun jeton" <<<"$out" || fail "case=observation-no-token"
cases=$((cases + 1))

# --- 16. le script n'écrit pas dans le dépôt ----------------------------------

snapshot_after="$(repo_snapshot)"
if [[ "$snapshot_after" != "$snapshot_before" ]]; then
  fail "reason=repository_modified_by_test"
fi
cases=$((cases + 1))

if command -v shellcheck >/dev/null; then
  shellcheck -s bash "$script" "$test_file" || fail "reason=shellcheck_failed"
fi

echo "OPTIO_FACTORY_REPORT=PASS cases=$cases"
