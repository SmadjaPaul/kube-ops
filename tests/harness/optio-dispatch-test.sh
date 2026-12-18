#!/usr/bin/env bash
# PLT-527 : tests de scripts/optio/dispatch.sh.
#
# Le script est l'orchestrateur sans LLM : il lit Linear et l'API Optio, décide
# avec scripts/optio/select-actions.sh, relit l'état réel des PR sur GitHub et
# crée les tâches de ticket, de revue et de correction. Ce test le joue hors
# réseau : un faux curl dans le PATH sert des fixtures locales, et les
# requêtes envoyées sont inspectées.
#
# Cas couverts : file vide (aucune écriture) ; un ticket (une création en
# --apply, aucune sans) ; label agent:opus (modèle code/frontier) ; ticket
# assigné (aucun travail) ; second passage (aucun doublon) ; PR fermée ou mergée
# (aucune revue, aucune correction, annulation des travaux encore actifs) ;
# nouvelle tête de PR (nouvelle revue) ; tâche échouée (une reprise, puis le
# plafond, puis une tâche qui a changé entre deux lectures) ; erreur d'API
# (code de retour non nul, erreur comptée dans le compte rendu, y compris au
# téléchargement du script de sélection) ; consignes recopiées depuis
# docs/operations/optio-intake.md ; secret jamais dans la sortie ni dans la
# ligne de commande ; un seul passage à la fois ; jq 1.6. PLT-542 : places,
# plusieurs dépôts, PR d'un autre dépôt, reprises après la limite du forfait.
# PLT-652 : verdict OPTIO_VERIF lu dans une entrée de journal multiligne.
#
# Lecture seule, aucun accès cluster, aucun appel réseau. Autonome : mktemp,
# aucune écriture dans le dépôt.
# Les programmes jq sont entre apostrophes : leurs $variables sont à jq.
# shellcheck disable=SC2016
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
script="$repo_root/scripts/optio/dispatch.sh"
test_file="$repo_root/tests/harness/optio-dispatch-test.sh"
fixture_dir="$repo_root/tests/fixtures/optio-dispatch"
bash_list="$repo_root/scripts/check-bash-tests.list"
intake="$repo_root/docs/operations/optio-intake.md"

# PLT-867 : chaque section publie sa duree ; la porte en fait son bilan.
# shellcheck source=../../scripts/lib/gate-instrument.sh
# shellcheck disable=SC1091
source "$repo_root/scripts/lib/gate-instrument.sh"

command -v jq >/dev/null || { echo "OPTIO_DISPATCH=BLOCKED reason=jq_required"; exit 2; }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
# Horloge fixe : le même instant de référence donne le libellé du reset et sa date
# UTC, attendues au même moment dans les motifs.
weekly_reset="$(python3 -c 'from datetime import datetime, timedelta, timezone; d=datetime.now(timezone.utc)+timedelta(days=1); m=("Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"); print(f"{m[d.month-1]} {d.day}, 5am|{d.year:04d}-{d.month:02d}-{d.day:02d} 05:00 UTC")')"
weekly_reset_label="${weekly_reset%%|*}"
weekly_reset_utc="${weekly_reset#*|}"
weekly_stale_reset_label="$(python3 -c 'from datetime import datetime, timedelta, timezone; d=datetime.now(timezone.utc)+timedelta(days=1)-timedelta(days=7); m=("Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"); print(f"{m[d.month-1]} {d.day}, 5am")')"
weekly_post_reset_probe="$(python3 -c 'from datetime import datetime, timedelta, timezone; n=datetime.now(timezone.utc); r=n.replace(minute=0, second=0, microsecond=0); f=r-timedelta(hours=7); m=("Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"); hour=r.hour % 12 or 12; period="am" if r.hour < 12 else "pm"; failed=f.strftime("%Y-%m-%dT%H:%M:%SZ"); print(f"{m[r.month-1]} {r.day}, {hour}{period}|{failed}")')"
weekly_post_reset_probe_label="${weekly_post_reset_probe%%|*}"
weekly_post_reset_probe_failure="${weekly_post_reset_probe#*|}"
weekly_reset_error="You've hit your weekly limit · resets $weekly_reset_label (UTC)"

fail() {
  echo "OPTIO_DISPATCH=FAIL $*" >&2
  exit 1
}

[[ -f "$script" ]] || fail "reason=missing_script path=$script"
[[ -r "$intake" ]] || fail "reason=missing_intake path=$intake"

# Le test doit tourner dans la porte locale canonique.
grep -qx 'tests/harness/optio-dispatch-test.sh' "$bash_list" ||
  fail "reason=not_listed file=scripts/check-bash-tests.list"

# Le travail de commande n'a ni dépôt cloné ni authentification GitHub : le
# script ne doit appeler que curl, jamais gh, wget ni un shell réseau.
source_text=$(cat -- "$script") || fail "reason=script_read_failed"
forbidden_client=0
while IFS= read -r source_line; do
  [[ "$source_line" =~ ^[[:space:]]*# ]] && continue
  if [[ "$source_line" =~ (^|[^[:alnum:]_])(gh|wget|nc|ncat|ssh|scp)([^[:alnum:]_]|$) ]]; then
    forbidden_client=1
    break
  fi
done <<<"$source_text"
if ((forbidden_client)); then
  fail "reason=forbidden_client_detected"
fi

# jq 1.6 lève une erreur « capture requires a match » quand l'entrée ne
# correspond pas à l'expression régulière ; jq 1.7 renvoie un résultat vide.
# Ce shim rejoue le comportement de jq 1.6 : la décision du script doit être
# la même avec les deux versions.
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

# Le faux curl sert des fixtures locales : routes.tsv associe une méthode, un
# fragment d'URL et un fichier de réponse. Il journalise les requêtes
# (calls.log), les corps envoyés (body.N) et les en-têtes sous forme d'empreinte
# (headers.log) : le test vérifie ainsi qu'aucun secret ne passe en argument.
make_fake_curl() {
  local bin_dir=$1
  mkdir -p "$bin_dir"
  cat >"$bin_dir/curl" <<'FAKE'
#!/usr/bin/env bash
set -uo pipefail
dir="${OPTIO_DISPATCH_FAKE_DIR:?fake dir}"
printf '%s\n' "$*" >>"$dir/argv.log"

method=GET
out=""
writeout=""
body=""
url=""
args=("$@")
i=0
while [ "$i" -lt "${#args[@]}" ]; do
  a="${args[$i]}"
  case "$a" in
    -o) out="${args[$((i + 1))]:-}"; i=$((i + 2));;
    -w) writeout="${args[$((i + 1))]:-}"; i=$((i + 2));;
    -X) method="${args[$((i + 1))]:-}"; i=$((i + 2));;
    -H)
      h="${args[$((i + 1))]:-}"
      case "$h" in
        @*)
          hfile="${h#@}"
          # Comme curl : un fichier d'en-têtes illisible fait échouer l'appel.
          if [ ! -r "$hfile" ]; then
            echo "curl: option -H: error encountered when reading a file" >&2
            exit 26
          fi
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
    --data-binary | --data | -d) body="${args[$((i + 1))]:-}"; i=$((i + 2));;
    -*) i=$((i + 1));;
    *) url="$a"; i=$((i + 1));;
  esac
done

body_content=""
if [ -n "$body" ]; then
  case "$body" in
    @*) [ -r "${body#@}" ] && body_content="$(cat "${body#@}")";;
    *) body_content="$body";;
  esac
fi

body_index=$(( $(cat "$dir/body.count" 2>/dev/null || echo 0) + 1 ))
printf '%s' "$body_index" >"$dir/body.count"
[ -n "$body_content" ] && printf '%s' "$body_content" >"$dir/body.$body_index"
printf '%s\t%s\t%s\n' "$method" "$url" "$body_index" >>"$dir/calls.log"

# Une route peut porter un quatrième champ : le fichier servi à partir de la
# deuxième lecture. L'état du travail change ainsi entre deux lectures.
reads=0
if [ "$method" = "GET" ]; then
  case "$url" in
    *"/api/tasks?"*)
      reads="$(cat "$dir/tasks.reads" 2>/dev/null || echo 0)"
      reads=$((reads + 1))
      printf '%s' "$reads" >"$dir/tasks.reads"
      ;;
  esac
fi

response=""
next_response=""
status=200
while read -r rmethod rneedle rfile rnext; do
  [ -n "${rmethod:-}" ] || continue
  case "$rmethod" in \#*) continue;; esac
  [ "$rmethod" = "$method" ] || continue
  case "$url" in
    *"$rneedle"*) response="$rfile"; next_response="$rnext"; break;;
  esac
done <"$dir/routes.tsv"

# Les requêtes Linear partagent une URL : le nom de l'opération les distingue.
case "$body_content" in
  *OptioFollowUp*) response="linear-followup.json" ;;
  *OptioVerify*) response="linear-verify.json" ;;
  *OptioStale*) response="linear-stale.json" ;;
  *OptioTranche*) response="linear-tranche.json" ;;
  *OptioCanceled*)
    response="linear-canceled.json"
    reads="$(cat "$dir/canceled.reads" 2>/dev/null || echo 0)"
    reads=$((reads + 1))
    printf '%s' "$reads" >"$dir/canceled.reads"
    next_response="linear-canceled-latest.json" ;;

  *OptioRetry*)
    response="linear-retry.json"
    # Sans fixture, chaque ticket demandé est encore à travailler.
    if [ ! -f "$dir/$response" ]; then
      response="linear-retry-default.json"
      printf '%s' "$body_content" | jq '{data: {issues: {nodes: [
        .variables.filter.or[] | (if has("and") then (.and | add) else . end)
        | .team.key.eq as $k | .number.in[]
        | {identifier: "\($k)-\(.)", state: {type: "started", name: "In Progress"},
           labels: {nodes: [{name: "wip:optio"}]}}]}}}' >"$dir/$response"
    fi
    # Un faux Linear applique le filtre à ses tickets, comme observé le 29/11 : dans un
    # élément de « or », les clés voisines s'additionnent (union) ; seul « and » les
    # croise. 50 tickets au plus, les plus récents d'abord. linear-leak.json : des
    # tickets non demandés, ajoutés à la première réponse.
    if [ -f "$dir/linear-universe.json" ]; then
      response="linear-retry-universe.json"
      leak='[]'
      if [ -f "$dir/linear-leak.json" ] && [ ! -f "$dir/leak.done" ]; then
        leak="$(cat "$dir/linear-leak.json")"
        : >"$dir/leak.done"
      fi
      printf '%s' "$body_content" | jq --slurpfile all "$dir/linear-universe.json" --argjson leak "$leak" '
        def leaf($t):
          to_entries[]
          | if .key == "team" then ($t.identifier | split("-")[0]) == .value.key.eq
            elif .key == "number" then
              (($t.identifier | split("-")[1] | tonumber) as $n | .value.in | index($n)) != null
            else error("filtre non simulé : " + .key) end;
        def element($t):
          if has("and") then all(.and[]; all(leaf($t); .)) else any(leaf($t); .) end;
        .variables.filter as $f
        | [$all[0][] | . as $t | select(any($f.or[]; element($t)))]
        | sort_by(.identifier | split("-")[1] | tonumber) | reverse | .[0:50]
        | {data: {issues: {nodes: (. + $leak)}}}' >"$dir/$response"
    fi
    ;;
  *OptioNote* | *OptioDone* | *OptioFlag*) response="linear-write.json" ;;
esac

serve=""
if [ -n "$response" ] && [ -f "$dir/$response" ]; then
  serve="$dir/$response"
  [ -f "$dir/$response.status" ] && status="$(cat "$dir/$response.status")"
fi
if [ -n "$next_response" ] && [ "$reads" -gt 1 ] && [ -f "$dir/$next_response" ]; then
  serve="$dir/$next_response"
  status=200
fi
# La liste des travaux est mutée par les créations : le relecture avant chaque
# création doit voir la tâche déjà créée.
if [ "$method" = "GET" ] && [ -f "$dir/state-tasks.json" ]; then
  case "$url" in
    */api/tasks\?limit=*) serve="$dir/state-tasks.json";;
  esac
fi

if [ -n "$serve" ]; then
  if [ -n "$out" ]; then cp "$serve" "$out"; else cat "$serve"; fi
else
  [ -n "$out" ] && : >"$out"
  status=404
fi

if [ "$method" = "POST" ]; then
  case "$url" in
    */api/tasks)
      title="$(printf '%s' "$body_content" | jq -r '.title // empty' 2>/dev/null)"
      if [ -n "$title" ]; then
        if [ -f "$dir/state-tasks.json" ]; then
          jq --arg t "$title" '. + [{id: "gen", title: $t, state: "queued",
            prUrl: "", prNumber: null, prChecksStatus: "", retryCount: 0}]' \
            "$dir/state-tasks.json" >"$dir/state-tasks.tmp" &&
            mv "$dir/state-tasks.tmp" "$dir/state-tasks.json"
        else
          jq -n --arg t "$title" '[{id: "gen", title: $t, state: "queued",
            prUrl: "", prNumber: null, prChecksStatus: "", retryCount: 0}]' \
            >"$dir/state-tasks.json"
        fi
      fi
      ;;
  esac
fi

if [ -n "$writeout" ]; then
  printf '%s' "$writeout" | sed "s/%{http_code}/$status/g"
fi
FAKE
  chmod +x "$bin_dir/curl"
}

# --- helpers -----------------------------------------------------------------

# setup_case <nom> <fixture linear> <fixture travaux> <fixture pulls>
setup_case() {
  local name=$1 linear_fixture=$2 tasks_fixture=$3 pulls_fixture=$4
  local next_tasks=${5:-}
  local dir="$tmp/$name"
  mkdir -p "$dir/bin"
  cp "$fixture_dir/$linear_fixture" "$dir/linear.json"
  cp "$fixture_dir/$tasks_fixture" "$dir/optio-tasks.json"
  if [ -n "$next_tasks" ]; then
    cp "$fixture_dir/$next_tasks" "$dir/$next_tasks"
  fi
  cp "$fixture_dir/$pulls_fixture" "$dir/github-pulls.json"
  cp "$fixture_dir/optio-created.json" "$dir/optio-created.json"
  cp "$fixture_dir/optio-retry.json" "$dir/optio-retry.json"
  cp "$fixture_dir/optio-cancel.json" "$dir/optio-cancel.json"
  cp "$fixture_dir/api-error.json" "$dir/api-error.json"
  cp "$fixture_dir/optio-repos.json" "$dir/optio-repos.json"
  cp "$fixture_dir/optio-events-empty.json" "$dir/optio-events.json"
  printf '{"total_count":0,"check_runs":[]}\n' >"$dir/github-check-runs.json"
  printf '{"statuses":[]}\n' >"$dir/github-status.json"
  printf '[]\n' >"$dir/github-reviews.json"
  printf '[]\n' >"$dir/github-comments.json"
  : >"$dir/calls.log"
  : >"$dir/argv.log"
  : >"$dir/headers.log"
  cp "$intake" "$dir/intake.md"
  # Aucune PR dans la liste d'Optio : le dépôt principal est relu sur GitHub.
  printf '{"pullRequests":[]}\n' >"$dir/optio-prs.json"
  printf '{"data":{"issues":{"nodes":[]}}}\n' >"$dir/linear-followup.json"
  printf '{"data":{"issues":{"nodes":[]}}}\n' >"$dir/linear-verify.json"
  printf '{"data":{"issues":{"nodes":[]}}}\n' >"$dir/linear-stale.json"
  printf '{"data":{"issues":{"nodes":[]}}}\n' >"$dir/linear-canceled.json"
  # Les routes sont ordonnées : /retry et /cancel avant /api/tasks.
  {
    printf '%s\n' 'POST https://api.linear.app/graphql linear.json'
    printf '%s\n' 'GET /reviews?per_page= github-reviews.json'
    printf '%s\n' 'GET /comments?per_page= github-comments.json'
    printf '%s\n' 'GET https://api.github.com/repos/smadjapaul/kube-ops/pulls github-pulls.json'
    printf '%s\n' 'GET /check-runs?per_page= github-check-runs.json'
    printf '%s\n' 'GET /status?per_page= github-status.json'
    printf '%s\n' 'GET /main/docs/operations/optio-intake.md intake.md'
    printf '%s\n' 'GET /api/pull-requests optio-prs.json'
    printf '%s\n' 'POST /retry optio-retry.json'
    printf '%s\n' 'POST /cancel optio-cancel.json'
    printf '%s\n' 'GET /events optio-events.json'
    printf '%s\n' 'GET /api/repos optio-repos.json'
    printf 'GET /api/tasks?limit=1000 optio-tasks.json %s\n' "$next_tasks"
    printf '%s\n' 'POST /api/tasks optio-created.json'
  } >"$dir/routes.tsv"
  make_fake_curl "$dir/bin"
  printf '%s' "$dir"
}

# Empreinte de l'état du dépôt : le test ne doit rien y écrire.
repo_snapshot() {
  {
    find "$repo_root/scripts/optio" "$repo_root/tests/harness" "$repo_root/tests/fixtures" \
      "$repo_root/scripts/check-bash-tests.list" -type f -exec sha256sum {} + 2>/dev/null | sort
  } | sha256sum | cut -d" " -f1
}

snapshot_before="$(repo_snapshot)"

RC=0
run_dispatch() {
  local dir=$1
  shift
  local args=()
  if [ "${1:-}" = "--no-instructions" ]; then
    shift
  else
    args=(--instructions "$intake")
  fi
  RC=0
  PATH="$dir/bin:$PATH" \
    OPTIO_DISPATCH_FAKE_DIR="$dir" \
    OPTIO_DISPATCH_LOCK_FILE="$dir/dispatch.lock" \
    LINEAR_INTAKE_KEY="fake-linear-key" \
    OPTIO_API_TOKEN="fake-optio-token" \
    OPTIO_API_URL="http://optio-api.test:4000" \
    OPTIO_WORKSPACE_ID="fake-workspace" \
    bash "$script" "${args[@]}" "$@" >"$dir/out" 2>"$dir/err" || RC=$?
}

expect_rc() {
  local dir=$1 want=$2 name=$3
  [[ "$RC" == "$want" ]] ||
    fail "reason=unexpected_rc case=$name want=$want got=$RC err=$(tr '\n' ' ' <"$dir/err")"
}

summary_of() {
  tail -n 1 "$1/out"
}

actions_of() {
  head -n 1 "$1/out"
}

expect_counter() {
  local dir=$1 key=$2 want=$3 name=$4
  local got
  got="$(jq -r --arg key "$key" '.[$key] // "absent"' <<<"$(summary_of "$dir")")"
  [[ "$got" == "$want" ]] ||
    fail "reason=unexpected_counter case=$name key=$key want=$want got=$got summary=$(summary_of "$dir")"
}

# Nombre d'appels POST dont l'URL se termine par le fragment donné : une
# création (/api/tasks) ne se confond pas avec une annulation
# (/api/tasks/<id>/cancel).
count_posts() {
  local dir=$1 needle=$2
  awk -v n="$needle" '$1 == "POST" && $2 ~ (n "$") { c++ } END { print c + 0 }' "$dir/calls.log"
}

expect_posts() {
  local dir=$1 needle=$2 want=$3 name=$4
  local got
  got="$(count_posts "$dir" "$needle")"
  [[ "$got" == "$want" ]] ||
    fail "reason=unexpected_posts case=$name needle=$needle want=$want got=$got"
}

# Corps de la nième requête POST dont l'URL contient le fragment donné.
body_of() {
  local dir=$1 needle=$2 occurrence=${3:-1}
  local index
  index="$(awk -v n="$needle" -v o="$occurrence" \
    '$1 == "POST" && $2 ~ (n "$") { c++; if (c == o) { print $3; exit } }' "$dir/calls.log")"
  [[ -n "$index" && -f "$dir/body.$index" ]] ||
    fail "reason=missing_body case=$dir needle=$needle occurrence=$occurrence"
  cat "$dir/body.$index"
}

expect_output_shape() {
  local dir=$1 name=$2
  local lines
  lines="$(wc -l <"$dir/out" | tr -d ' ')"
  [[ "$lines" == "2" ]] ||
    fail "reason=unexpected_output_lines case=$name want=2 got=$lines"
  jq -e 'keys == ["cancelled", "closed", "created", "errors", "fixes", "notices", "resumed", "retried", "reviews", "skipped", "tickets_read", "verified"]' \
    <<<"$(summary_of "$dir")" >/dev/null ||
    fail "reason=unexpected_summary_keys case=$name summary=$(summary_of "$dir")"
  jq -e 'has("tasks") and has("reviews") and has("fixes") and has("retries") and has("resumes") and has("closures") and has("notices") and has("cancellations") and has("skipped") and has("verifications") and has("verdicts")' \
    <<<"$(actions_of "$dir")" >/dev/null ||
    fail "reason=unexpected_actions_keys case=$name actions=$(actions_of "$dir")"
}

cases=0

# --- 1. file vide : aucune écriture ------------------------------------------
gate_case_begin "1. file vide : aucune écriture"

dir="$(setup_case empty linear-empty.json optio-tasks-empty.json github-pulls-empty.json)"
run_dispatch "$dir"
expect_rc "$dir" 0 empty
expect_output_shape "$dir" empty
expect_counter "$dir" tickets_read 0 empty
expect_counter "$dir" created 0 empty
expect_counter "$dir" errors 0 empty
expect_posts "$dir" "/api/tasks" 0 empty
expect_posts "$dir" "/retry" 0 empty
expect_posts "$dir" "/cancel" 0 empty
cases=$((cases + 1))

# --- 2. un ticket : aucune écriture sans --apply ------------------------------
gate_case_begin "2. un ticket : aucune écriture sans --apply"

dir="$(setup_case one-ticket linear-one-ticket.json optio-tasks-empty.json github-pulls-empty.json)"
run_dispatch "$dir"
expect_rc "$dir" 0 one-ticket
expect_output_shape "$dir" one-ticket
expect_counter "$dir" tickets_read 1 one-ticket
expect_counter "$dir" created 0 one-ticket
expect_posts "$dir" "/api/tasks" 0 one-ticket
jq -e '.tasks | length == 1' <<<"$(actions_of "$dir")" >/dev/null ||
  fail "reason=missing_planned_task case=one-ticket actions=$(actions_of "$dir")"
jq -e '.tasks[0].identifier == "PLT-900"' <<<"$(actions_of "$dir")" >/dev/null ||
  fail "reason=unexpected_planned_task case=one-ticket actions=$(actions_of "$dir")"
cases=$((cases + 1))

# --- 2 bis. labels agent:opus / agent:claude : abonnement Claude ----------------
gate_case_begin "2 bis. labels agent:opus / agent:claude : abonnement Claude"

# PLT-607 : agent:opus et agent:claude créent une tâche de l'organisation (owner workspace,
# jeton d'abonnement injecté par Optio), sans credential ni connexion privée ; Opus seulement
# avec agent:opus. Une variable OPTIO_FRONTIER_CREDENTIAL_ID restée dans l'environnement
# n'a plus d'effet : aucune clé payante n'est choisie.
for setup in "agent:opus|opus" "agent:claude|sonnet"; do
  IFS='|' read -r label want <<<"$setup"
  dir="$(setup_case "sub-$want" linear-one-ticket-opus.json optio-tasks-empty.json github-pulls-empty.json)"
  jq --arg l "$label" '.data.issues.nodes[0].labels.nodes |= map(if .name == "agent:opus" then .name = $l else . end)' \
    "$dir/linear.json" >"$dir/linear.tmp" && mv "$dir/linear.tmp" "$dir/linear.json"
  OPTIO_FRONTIER_CREDENTIAL_ID=00000000-0000-4000-8000-000000000007 run_dispatch "$dir" --apply
  expect_rc "$dir" 0 "sub-$want"
  expect_counter "$dir" created 1 "sub-$want"
  body="$(body_of "$dir" "/api/tasks")"
  jq -e --arg want "$want" '.owner == "workspace" and .agentType == "claude-code"
    and .metadata.agentOptions == {claudeModel: $want, claudeContextWindow: "200k", claudeEffort: "medium"}
    and (has("settings") | not)' <<<"$body" >/dev/null ||
    fail "reason=unexpected_subscription_payload case=sub-$want body=$body"
  cases=$((cases + 1))
done

# PLT-607 : le ticket agent:opus n'est plus retenu faute de credential : il prend sa place.
dir="$(setup_case opus-and-text linear-opus-and-text.json optio-tasks-empty.json github-pulls-empty.json)"
OPTIO_FRONTIER_CREDENTIAL_ID="" run_dispatch "$dir" --apply --slots 1
expect_rc "$dir" 0 opus-and-text
expect_counter "$dir" created 1 opus-and-text
body="$(body_of "$dir" "/api/tasks")"
jq -e '(.title | startswith("[PLT-900]")) and .metadata.agentOptions.claudeModel == "opus"' <<<"$body" >/dev/null ||
  fail "reason=opus_lost_the_place case=opus-and-text body=$body"
cases=$((cases + 1))

# PLT-607 : une ancienne tâche code/frontier (clé payante) n'est jamais reprise, credential ou non.
for fixture in optio-tasks-failed-opus.json optio-tasks-failed-opus-credential.json; do
  dir="$(setup_case opus-retry linear-empty.json "$fixture" github-pulls-empty.json)"
  OPTIO_FRONTIER_CREDENTIAL_ID=00000000-0000-4000-8000-000000000007 run_dispatch "$dir" --apply
  expect_rc "$dir" 0 opus-retry
  expect_counter "$dir" retried 0 opus-retry
  expect_posts "$dir" "/retry" 0 opus-retry
  jq -e '.skipped | any(.reason | test("code/frontier"))' <<<"$(actions_of "$dir")" >/dev/null ||
    fail "reason=missing_frontier_retry_skip case=opus-retry fixture=$fixture actions=$(actions_of "$dir")"
  cases=$((cases + 1))
done

# --- 2 ter. ticket assigné : aucun travail ------------------------------------
gate_case_begin "2 ter. ticket assigné : aucun travail"

dir="$(setup_case assigned linear-assigned-ticket.json optio-tasks-empty.json github-pulls-empty.json)"
run_dispatch "$dir" --apply
expect_rc "$dir" 0 assigned
expect_counter "$dir" created 0 assigned
expect_posts "$dir" "/api/tasks" 0 assigned
jq -e '.skipped[0].reason | test("assign")' <<<"$(actions_of "$dir")" >/dev/null ||
  fail "reason=unexpected_skip_reason case=assigned actions=$(actions_of "$dir")"
cases=$((cases + 1))

# --- 3. un ticket : une création en --apply -----------------------------------
gate_case_begin "3. un ticket : une création en --apply"

dir="$(setup_case one-ticket-apply linear-one-ticket.json optio-tasks-empty.json github-pulls-empty.json)"
run_dispatch "$dir" --apply
expect_rc "$dir" 0 one-ticket-apply
expect_output_shape "$dir" one-ticket-apply
expect_counter "$dir" created 1 one-ticket-apply
expect_posts "$dir" "/api/tasks" 1 one-ticket-apply
body="$(body_of "$dir" "/api/tasks")"
jq -e '.title == "[PLT-900] Reprise du graphique de latence"' <<<"$body" >/dev/null ||
  fail "reason=unexpected_created_title case=one-ticket-apply body=$body"
jq -e '.owner == "me" and .autoMerge == false and .autoResume == false' <<<"$body" >/dev/null ||
  fail "reason=unexpected_created_flags case=one-ticket-apply body=$body"
jq -e '.metadata.agentOptions.claudeModel == "text/strong"
  and .metadata.agentOptions.claudeContextWindow == "200k"
  and .metadata.agentOptions.claudeEffort == "medium"
  and (.metadata.agentOptions | has("credential") | not)' <<<"$body" >/dev/null ||
  fail "reason=unexpected_created_options case=one-ticket-apply body=$body"
# La consigne de code est recopiée depuis docs/operations/optio-intake.md.
grep -Fq "Livre une seule PR dont le titre finit par (PLT-900)." <<<"$body" ||
  fail "reason=missing_code_consigne case=one-ticket-apply"
grep -Fq "Ne lance jamais la suite complète" <<<"$body" ||
  fail "reason=missing_code_consigne_tail case=one-ticket-apply"
grep -Fq "<ticket>" <<<"$body" || fail "reason=missing_ticket_marker case=one-ticket-apply"
cases=$((cases + 1))


# PLT-584 : la tâche créée fait passer le ticket à « In Progress » (une seule écriture, état started).
dir="$(setup_case start-ticket linear-one-ticket-team.json optio-tasks-empty.json github-pulls-empty.json)"
run_dispatch "$dir" --apply
expect_rc "$dir" 0 start-ticket
expect_counter "$dir" created 1 start-ticket
expect_counter "$dir" errors 0 start-ticket
[[ "$({ grep -l -- 'mutation OptioStart' "$dir"/body.[0-9]* 2>/dev/null || true; } | wc -l | tr -d ' ')" == "1" ]] ||
  fail "reason=start_mutation_count case=start-ticket"
grep -l 'mutation OptioStart' "$dir"/body.[0-9]* | xargs grep -Fq '"stateId": "st-progress"' ||
  fail "reason=start_state case=start-ticket"
grep -l 'mutation OptioStart' "$dir"/body.[0-9]* | xargs grep -Fq '"id": "uuid-900"' ||
  fail "reason=start_issue case=start-ticket"
cases=$((cases + 1))

dir="$(setup_case start-ticket-dry linear-one-ticket-team.json optio-tasks-empty.json github-pulls-empty.json)"
run_dispatch "$dir"
[[ "$({ grep -l -- 'mutation OptioStart' "$dir"/body.[0-9]* 2>/dev/null || true; } | wc -l | tr -d ' ')" == "0" ]] ||
  fail "reason=start_in_dry_run case=start-ticket-dry"
cases=$((cases + 1))

dir="$(setup_case start-ticket-none linear-one-ticket.json optio-tasks-empty.json github-pulls-empty.json)"
run_dispatch "$dir" --apply
expect_counter "$dir" created 1 start-ticket-none
[[ "$({ grep -l -- 'mutation OptioStart' "$dir"/body.[0-9]* 2>/dev/null || true; } | wc -l | tr -d ' ')" == "0" ]] ||
  fail "reason=start_without_team case=start-ticket-none"
cases=$((cases + 1))
# --- 4. second passage : aucun doublon ----------------------------------------
gate_case_begin "4. second passage : aucun doublon"

dir="$(setup_case second-pass linear-one-ticket.json optio-tasks-empty.json github-pulls-empty.json)"
run_dispatch "$dir" --apply
expect_rc "$dir" 0 second-pass-first
expect_counter "$dir" created 1 second-pass-first
run_dispatch "$dir" --apply
expect_rc "$dir" 0 second-pass
expect_counter "$dir" created 0 second-pass
expect_counter "$dir" skipped 1 second-pass
expect_posts "$dir" "/api/tasks" 1 second-pass
jq -e '.skipped[0].reason | test("travail existant")' <<<"$(actions_of "$dir")" >/dev/null ||
  fail "reason=unexpected_skip_reason case=second-pass actions=$(actions_of "$dir")"
cases=$((cases + 1))

# --- 5. PR fermée ou mergée : aucune revue, aucune correction ------------------
gate_case_begin "5. PR fermée ou mergée : aucune revue, aucune correction"

dir="$(setup_case pr-closed linear-empty.json optio-tasks-pr-failing.json github-pulls-empty.json)"
run_dispatch "$dir" --apply
expect_rc "$dir" 0 pr-closed
expect_counter "$dir" created 0 pr-closed
expect_counter "$dir" fixes 0 pr-closed
expect_counter "$dir" reviews 0 pr-closed
expect_posts "$dir" "/api/tasks" 0 pr-closed
# La PR fermée ne parvient pas au sélecteur : ni action, ni écart.
expect_counter "$dir" skipped 0 pr-closed
cases=$((cases + 1))

# --- 6. PR fermée ou mergée : annulation des travaux encore actifs -------------
gate_case_begin "6. PR fermée ou mergée : annulation des travaux encore actifs"

dir="$(setup_case pr-closed-active linear-empty.json optio-tasks-pr-closed-active.json github-pulls-empty.json)"
run_dispatch "$dir" --apply
expect_rc "$dir" 0 pr-closed-active
expect_counter "$dir" cancelled 2 pr-closed-active
expect_counter "$dir" created 0 pr-closed-active
expect_posts "$dir" "/api/tasks" 0 pr-closed-active
expect_posts "$dir" "/cancel" 2 pr-closed-active
cases=$((cases + 1))

# --- 6 bis. travaux déjà annulés (graphie de l'API) : aucune ré-annulation ----
gate_case_begin "6 bis. travaux déjà annulés (graphie de l'API) : aucune ré-annulation"

dir="$(setup_case pr-closed-cancelled linear-empty.json optio-tasks-pr-closed-cancelled.json github-pulls-empty.json)"
run_dispatch "$dir" --apply
expect_rc "$dir" 0 pr-closed-cancelled
expect_counter "$dir" cancelled 0 pr-closed-cancelled
expect_counter "$dir" errors 0 pr-closed-cancelled
expect_posts "$dir" "/cancel" 0 pr-closed-cancelled
cases=$((cases + 1))

# --- 6 ter. attentes sans objet : annulées ; les autres restent ----------------
gate_case_begin "6 ter. attentes sans objet : annulées ; les autres restent"

dir="$(setup_case attention linear-empty.json optio-tasks-attention.json github-pulls-new-head.json)"
run_dispatch "$dir" --apply
expect_rc "$dir" 0 attention
expect_counter "$dir" cancelled 2 attention
expect_posts "$dir" "/cancel" 2 attention
for id in attention-1 attention-4; do
  grep -q "/api/tasks/$id/cancel" "$dir/calls.log" || fail "reason=missing_cancel case=attention id=$id"
done
cases=$((cases + 1))

# --- 6 quater. la tâche a repris entre deux lectures : aucune annulation -------
gate_case_begin "6 quater. la tâche a repris entre deux lectures : aucune annulation"

dir="$(setup_case attention-moved linear-empty.json optio-tasks-attention.json github-pulls-new-head.json optio-tasks-attention-moved.json)"
run_dispatch "$dir" --apply
expect_rc "$dir" 0 attention-moved
expect_counter "$dir" cancelled 0 attention-moved
expect_posts "$dir" "/cancel" 0 attention-moved
cases=$((cases + 1))

# --- 6 quinquies. des PR fermées ne bloquent pas la revue d'une PR ouverte ----
gate_case_begin "6 quinquies. des PR fermées ne bloquent pas la revue d'une PR ouverte"

dir="$(setup_case review-cap linear-empty.json optio-tasks-review-cap.json github-pulls-new-head.json)"
run_dispatch "$dir" --apply
expect_rc "$dir" 0 review-cap
expect_counter "$dir" reviews 1 review-cap
expect_counter "$dir" skipped 0 review-cap
cases=$((cases + 1))

# --- 7. nouvelle tête : nouvelle revue ----------------------------------------
gate_case_begin "7. nouvelle tête : nouvelle revue"

dir="$(setup_case new-head linear-empty.json optio-tasks-review-old-head.json github-pulls-new-head.json)"
run_dispatch "$dir" --apply
expect_rc "$dir" 0 new-head
expect_counter "$dir" reviews 1 new-head
expect_posts "$dir" "/api/tasks" 1 new-head
body="$(body_of "$dir" "/api/tasks")"
jq -e '.title == "[REVUE PR-42 bbbb2222]"' <<<"$body" >/dev/null ||
  fail "reason=unexpected_review_name case=new-head body=$body"
grep -Fq "You are the code reviewer of exactly ONE pull request: PR #42." <<<"$body" ||
  fail "reason=missing_review_consigne case=new-head"
grep -Fq "Never run the full test suite and never start a background command" <<<"$body" ||
  fail "reason=missing_review_suffix case=new-head"
grep -Fq "PR #N" <<<"$body" && fail "reason=unreplaced_placeholder case=new-head"
cases=$((cases + 1))

# --- 7 bis. PLT-659 : PR mergée entre la lecture et la création : aucune tâche ----
gate_case_begin "7 bis. PLT-659 : PR mergée entre la lecture et la création : aucune tâche"

# [CORRIGE PR-2324 1] était créée à 13:00 alors que la PR venait d'être mergée : l'état en
# direct de la PR est relu juste avant chaque création de revue, correction ou reprise.
dir="$(setup_case merged-before-create linear-empty.json optio-tasks-review-old-head.json github-pulls-new-head.json)"
printf '{"prState":"merged","checksStatus":"passing","reviewStatus":"none","mergeable":null,"headSha":"bbbb2222"}\n' \
  >"$dir/optio-pr-status.json"
{ printf '%s\n' 'GET /api/pull-requests/status optio-pr-status.json'; cat "$dir/routes.tsv"; } >"$dir/routes.tmp"
mv "$dir/routes.tmp" "$dir/routes.tsv"
run_dispatch "$dir" --apply
expect_rc "$dir" 0 merged-before-create
expect_counter "$dir" reviews 0 merged-before-create
expect_counter "$dir" errors 0 merged-before-create
expect_posts "$dir" "/api/tasks" 0 merged-before-create
jq -e '.skipped | any(.reason | test("relue juste avant la création"))' <<<"$(actions_of "$dir")" >/dev/null ||
  fail "reason=missing_live_recheck_skip case=merged-before-create actions=$(actions_of "$dir")"
# Ouverte en direct : la revue est créée.
sed -i.bak 's/"prState":"merged"/"prState":"open"/' "$dir/optio-pr-status.json"
rm -f "$dir/state-tasks.json" "$dir/tasks.reads"
run_dispatch "$dir" --apply
expect_counter "$dir" reviews 1 open-before-create
cases=$((cases + 1))

# --- 8. même tête : pas de nouvelle revue -------------------------------------
gate_case_begin "8. même tête : pas de nouvelle revue"

dir="$(setup_case same-head linear-empty.json optio-tasks-review-old-head.json github-pulls-old-head.json)"
run_dispatch "$dir" --apply
expect_rc "$dir" 0 same-head
expect_counter "$dir" reviews 0 same-head
expect_posts "$dir" "/api/tasks" 0 same-head
# La tête est connue du sélecteur : la revue existante ne prend aucune place.
expect_counter "$dir" skipped 0 same-head
cases=$((cases + 1))

# --- 9. tâche échouée : une reprise --------------------------------------------
gate_case_begin "9. tâche échouée : une reprise"

dir="$(setup_case failed linear-empty.json optio-tasks-failed.json github-pulls-empty.json)"
run_dispatch "$dir" --apply
expect_rc "$dir" 0 failed
expect_counter "$dir" retried 1 failed
expect_posts "$dir" "/retry" 1 failed
body="$(body_of "$dir" "/retry")"
jq -e 'type == "object"' <<<"$body" >/dev/null ||
  fail "reason=unexpected_retry_body case=failed body=$body"
cases=$((cases + 1))

# --- 10. tâche échouée : plafond de reprise ------------------------------------
gate_case_begin "10. tâche échouée : plafond de reprise"

dir="$(setup_case failed-ceiling linear-empty.json optio-tasks-failed-ceiling.json github-pulls-empty.json)"
run_dispatch "$dir" --apply
expect_rc "$dir" 0 failed-ceiling
expect_counter "$dir" retried 0 failed-ceiling
expect_posts "$dir" "/retry" 0 failed-ceiling
jq -e '.skipped[0].reason | test("plafond")' <<<"$(actions_of "$dir")" >/dev/null ||
  fail "reason=unexpected_skip_reason case=failed-ceiling actions=$(actions_of "$dir")"
cases=$((cases + 1))

# --- 11. tâche échouée avec PR : pas de reprise -------------------------------
gate_case_begin "11. tâche échouée avec PR : pas de reprise"

dir="$(setup_case failed-with-pr linear-empty.json optio-tasks-failed-with-pr.json github-pulls-empty.json)"
run_dispatch "$dir" --apply
expect_rc "$dir" 0 failed-with-pr
expect_counter "$dir" retried 0 failed-with-pr
expect_posts "$dir" "/retry" 0 failed-with-pr
cases=$((cases + 1))

# --- 11 bis. la tâche échouée a changé depuis la lecture ------------------------
gate_case_begin "11 bis. la tâche échouée a changé depuis la lecture"

# La tâche a une PR depuis la lecture initiale et la PR est fermée : la
# reprise est refusée, l'état réel des PR a été relu.
dir="$(setup_case failed-pr-appeared linear-empty.json optio-tasks-failed.json github-pulls-empty.json optio-tasks-failed-with-pr.json)"
run_dispatch "$dir" --apply
expect_rc "$dir" 0 failed-pr-appeared
expect_counter "$dir" retried 0 failed-pr-appeared
expect_posts "$dir" "/retry" 0 failed-pr-appeared
jq -e '.skipped[0].reason | test("PR")' <<<"$(actions_of "$dir")" >/dev/null ||
  fail "reason=unexpected_skip_reason case=failed-pr-appeared actions=$(actions_of "$dir")"
cases=$((cases + 1))

# La tâche n'est plus en échec : la reprise est refusée.
dir="$(setup_case failed-recovered linear-empty.json optio-tasks-failed.json github-pulls-empty.json optio-tasks-running.json)"
run_dispatch "$dir" --apply
expect_rc "$dir" 0 failed-recovered
expect_counter "$dir" retried 0 failed-recovered
expect_posts "$dir" "/retry" 0 failed-recovered
jq -e '.skipped[0].reason | test("échec")' <<<"$(actions_of "$dir")" >/dev/null ||
  fail "reason=unexpected_skip_reason case=failed-recovered actions=$(actions_of "$dir")"
cases=$((cases + 1))

# --- 12. consignes téléchargées depuis la branche main -------------------------
gate_case_begin "12. consignes téléchargées depuis la branche main"

dir="$(setup_case downloaded linear-one-ticket.json optio-tasks-empty.json github-pulls-empty.json)"
run_dispatch "$dir" --no-instructions --apply
expect_rc "$dir" 0 downloaded
expect_counter "$dir" created 1 downloaded
body="$(body_of "$dir" "/api/tasks")"
grep -Fq "Livre une seule PR dont le titre finit par (PLT-900)." <<<"$body" ||
  fail "reason=missing_downloaded_consigne case=downloaded"
cases=$((cases + 1))

# --- 13. erreur d'API : code de retour non nul --------------------------------
gate_case_begin "13. erreur d'API : code de retour non nul"

dir="$(setup_case api-error linear-one-ticket.json optio-tasks-empty.json github-pulls-empty.json)"
printf '500\n' >"$dir/linear.json.status"
run_dispatch "$dir" --apply
[[ "$RC" != "0" ]] || fail "reason=unexpected_rc case=api-error got=0"
expect_counter "$dir" errors 1 api-error
expect_posts "$dir" "/api/tasks" 0 api-error
cases=$((cases + 1))

dir="$(setup_case api-error-tasks linear-one-ticket.json optio-tasks-empty.json github-pulls-empty.json)"
printf '503\n' >"$dir/optio-tasks.json.status"
run_dispatch "$dir" --apply
[[ "$RC" != "0" ]] || fail "reason=unexpected_rc case=api-error-tasks got=0"
expect_counter "$dir" errors 1 api-error-tasks
expect_posts "$dir" "/api/tasks" 0 api-error-tasks
cases=$((cases + 1))

# --- 13 bis. le script de sélection est introuvable : l'erreur est comptée ------
gate_case_begin "13 bis. le script de sélection est introuvable : l'erreur est comptée"

# Le script de sélection est téléchargé depuis main quand le fichier demandé est
# absent. Le téléchargement échoue ici (aucune route ne sert l'URL de main) :
# l'erreur d'API est rapportée une fois, avec sa cause, et elle est comptée
# dans le compte rendu. Une erreur ne passe jamais en silence.

dir="$(setup_case selection-download-error linear-one-ticket.json optio-tasks-empty.json github-pulls-empty.json)"
run_dispatch "$dir" --apply --select-actions "$dir/absent-select-actions.sh"
[[ "$RC" != "0" ]] || fail "reason=unexpected_rc case=selection-download-error got=0"
expect_counter "$dir" errors 1 selection-download-error
expect_posts "$dir" "/api/tasks" 0 selection-download-error
api_errors="$(grep -c 'API error (' "$dir/err" || true)"
[[ "$api_errors" == "1" ]] ||
  fail "reason=unexpected_api_error_count case=selection-download-error want=1 got=$api_errors err=$(tr '\n' ' ' <"$dir/err")"
cases=$((cases + 1))

# --- 13 ter. le script de sélection demandé est utilisé ------------------------
gate_case_begin "13 ter. le script de sélection demandé est utilisé"

dir="$(setup_case selection-file linear-one-ticket.json optio-tasks-empty.json github-pulls-empty.json)"
run_dispatch "$dir" --apply --select-actions "$repo_root/scripts/optio/select-actions.sh"
expect_rc "$dir" 0 selection-file
expect_counter "$dir" created 1 selection-file
expect_counter "$dir" errors 0 selection-file
# Le fichier demandé est utilisé tel quel : rien n'est téléchargé.
if grep -Fq "raw.githubusercontent.com" "$dir/calls.log"; then
  fail "reason=unexpected_download case=selection-file calls=$(tr '\n' ' ' <"$dir/calls.log")"
fi
cases=$((cases + 1))

# --- 14. secret : jamais dans la sortie ni dans la ligne de commande ------------
gate_case_begin "14. secret : jamais dans la sortie ni dans la ligne de commande"

dir="$(setup_case secrets linear-one-ticket.json optio-tasks-empty.json github-pulls-empty.json)"
run_dispatch "$dir" --apply
expect_rc "$dir" 0 secrets
for secret in fake-linear-key fake-optio-token fake-workspace; do
  if grep -Fq "$secret" "$dir/out" "$dir/err"; then
    fail "reason=secret_in_output case=secrets secret=$secret"
  fi
  if grep -Fq "$secret" "$dir/argv.log"; then
    fail "reason=secret_in_argv case=secrets secret=$secret"
  fi
done
# Les secrets sont dans les en-têtes, jamais dans la ligne de commande.
linear_hash="$(printf '%s' "fake-linear-key" | sha256sum | cut -d' ' -f1)"
optio_hash="$(printf '%s' "Bearer fake-optio-token" | sha256sum | cut -d' ' -f1)"
workspace_hash="$(printf '%s' "fake-workspace" | sha256sum | cut -d' ' -f1)"
grep -Fq "Authorization	$linear_hash" "$dir/headers.log" ||
  fail "reason=missing_linear_header case=secrets headers=$(cat "$dir/headers.log")"
grep -Fq "Authorization	$optio_hash" "$dir/headers.log" ||
  fail "reason=missing_optio_header case=secrets headers=$(cat "$dir/headers.log")"
grep -Fq "x-workspace-id	$workspace_hash" "$dir/headers.log" ||
  fail "reason=missing_workspace_header case=secrets headers=$(cat "$dir/headers.log")"
cases=$((cases + 1))

# --- 15. un seul passage à la fois --------------------------------------------
gate_case_begin "15. un seul passage à la fois"

if command -v flock >/dev/null; then
  dir="$(setup_case lock linear-empty.json optio-tasks-empty.json github-pulls-empty.json)"
  exec 8>"$dir/dispatch.lock"
  flock -n 8 || fail "reason=cannot_hold_lock case=lock"
  run_dispatch "$dir"
  expect_rc "$dir" 3 lock
  exec 8>&-
  cases=$((cases + 1))
fi

# --- 16. usage ----------------------------------------------------------------
gate_case_begin "16. usage"

dir="$(setup_case usage linear-empty.json optio-tasks-empty.json github-pulls-empty.json)"
RC=0
bash "$script" --help >/dev/null 2>&1 || RC=$?
[[ "$RC" == "0" ]] || fail "reason=unexpected_rc case=help got=$RC"
RC=0
bash "$script" --unknown-flag >/dev/null 2>&1 || RC=$?
[[ "$RC" == "2" ]] || fail "reason=unexpected_rc case=unknown-flag got=$RC"
RC=0
env -u LINEAR_INTAKE_KEY -u LINEAR_API_KEY PATH="$dir/bin:$PATH" \
  OPTIO_DISPATCH_FAKE_DIR="$dir" OPTIO_API_TOKEN="fake-optio-token" \
  bash "$script" --instructions "$intake" >/dev/null 2>&1 || RC=$?
[[ "$RC" == "2" ]] || fail "reason=unexpected_rc case=missing-linear-key got=$RC"
cases=$((cases + 1))

# --- 17. jq 1.6 : la même décision --------------------------------------------
gate_case_begin "17. jq 1.6 : la même décision"

dir="$(setup_case jq16 linear-one-ticket.json optio-tasks-empty.json github-pulls-empty.json)"
RC=0
PATH="$jq16_bin:$dir/bin:$PATH" \
  OPTIO_DISPATCH_FAKE_DIR="$dir" \
  OPTIO_DISPATCH_LOCK_FILE="$dir/dispatch.lock" \
  LINEAR_INTAKE_KEY="fake-linear-key" \
  OPTIO_API_TOKEN="fake-optio-token" \
  OPTIO_API_URL="http://optio-api.test:4000" \
  OPTIO_WORKSPACE_ID="fake-workspace" \
  bash "$script" --instructions "$intake" --apply >"$dir/out" 2>"$dir/err" || RC=$?
[[ "$RC" == "0" ]] || fail "reason=unexpected_rc case=jq16 got=$RC err=$(tr '\n' ' ' <"$dir/err")"
expect_counter "$dir" created 1 jq16
expect_counter "$dir" tickets_read 1 jq16
cases=$((cases + 1))

# --- 18. PLT-542 : plusieurs dépôts et places ---------------------------------
gate_case_begin "18. PLT-542 : plusieurs dépôts et places"

# Travaux fabriqués pour un cas : write_tasks <dossier> <programme jq>.
KUBE="https://github.com/smadjapaul/kube-ops"
HARNESS="https://github.com/smadjapaul/agent-harness"
write_tasks() {
  jq -n --arg kube "$KUBE" --arg harness "$HARNESS" --arg weekly_error "${3:-}" '
    def task($id; $title; $state): {id: $id, title: $title, state: $state, repoUrl: $kube,
      prUrl: "", prNumber: null, prChecksStatus: "", retryCount: 0};
    def with_pr($n): . + {prNumber: $n, prUrl: (.repoUrl + "/pull/" + ($n | tostring)),
      prChecksStatus: "passing"};
    '"$2" >"$1/optio-tasks.json"
}

# Un ticket du dépôt demandé, à la place du ticket kube-ops de la fixture.
set_repo() {
  jq --arg repo "$2" '.data.issues.nodes[0].description |= gsub("Dépôt: kube-ops"; "Dépôt: " + $repo)' \
    "$1/linear.json" >"$1/linear.tmp"
  mv "$1/linear.tmp" "$1/linear.json"
  grep -Fq "Dépôt: $2" "$1/linear.json" || fail "reason=fixture_without_repo_line case=$1"
}

# Dix PR en attente ne prennent aucune place : la revue passe, puis le ticket.
dir="$(setup_case waiting-prs linear-one-ticket.json optio-tasks-empty.json github-pulls-new-head.json)"
write_tasks "$dir" '[range(1; 11) as $i | task("w\($i)"; "[PLT-\(800 + $i)] travail"; "pr_opened") | with_pr(100 + $i)]
  + [task("w42"; "[PLT-842] travail"; "pr_opened") | with_pr(42)]'
run_dispatch "$dir" --apply
expect_rc "$dir" 0 waiting-prs
expect_counter "$dir" reviews 1 waiting-prs
expect_counter "$dir" created 1 waiting-prs
jq -e '.title | startswith("[REVUE PR-42 ")' <<<"$(body_of "$dir" "/api/tasks" 1)" >/dev/null ||
  fail "reason=review_not_first case=waiting-prs"
cases=$((cases + 1))

# PLT-533 : tâche du ticket finie sans PR (needs_attention) : nouvelle tentative sous un
# nom distinct ; deux tentatives finies sans PR (hors quota) : plus rien.
dir="$(setup_case bounded-retry linear-one-ticket.json optio-tasks-empty.json github-pulls-empty.json)"
write_tasks "$dir" '[task("d1"; "[PLT-900] Reprise du graphique de latence"; "needs_attention")
  + {errorMessage: "Agent completed successfully but did not open a pull request. Agent stderr: token=SECRET"}]'
run_dispatch "$dir" --apply
expect_rc "$dir" 0 bounded-retry
expect_counter "$dir" created 1 bounded-retry
jq -e '.title == "[PLT-900] Reprise du graphique de latence (tentative 2)"' \
  <<<"$(body_of "$dir" "/api/tasks" 1)" >/dev/null ||
  fail "reason=missing_second_attempt case=bounded-retry body=$(body_of "$dir" "/api/tasks" 1)"
dir="$(setup_case bounded-retry-ceiling linear-one-ticket.json optio-tasks-empty.json github-pulls-empty.json)"
write_tasks "$dir" '[task("d1"; "[PLT-900] Reprise du graphique de latence"; "needs_attention"),
  task("d2"; "[PLT-900] Reprise du graphique de latence (tentative 2)"; "failed")
  + {agentType: "pi", errorMessage: "exit 1", retryCount: 2}]'
run_dispatch "$dir" --apply
expect_counter "$dir" created 0 bounded-retry-ceiling
jq -e 'any(.skipped[]; .reason | startswith("tentatives épuisées"))' <<<"$(actions_of "$dir")" >/dev/null ||
  fail "reason=missing_ceiling case=bounded-retry-ceiling actions=$(actions_of "$dir")"
# Une tâche dont la PR est fermée ou mergée (retirée de la sélection) n'est pas « finie sans PR ».
dir="$(setup_case bounded-retry-had-pr linear-one-ticket.json optio-tasks-empty.json github-pulls-empty.json)"
write_tasks "$dir" '[task("d1"; "[PLT-900] Reprise du graphique de latence"; "needs_attention") | with_pr(77)]'
run_dispatch "$dir" --apply
expect_counter "$dir" created 0 bounded-retry-had-pr
cases=$((cases + 1))

# Une seule place libre (deux agents en cours sur trois) : la revue, pas le ticket.
dir="$(setup_case one-place linear-one-ticket.json optio-tasks-empty.json github-pulls-new-head.json)"
write_tasks "$dir" '[range(1; 3) as $i | task("r\($i)"; "[PLT-\(800 + $i)] travail"; "running")]
  + [task("w42"; "[PLT-842] travail"; "pr_opened") | with_pr(42)]'
run_dispatch "$dir" --apply
expect_rc "$dir" 0 one-place
expect_counter "$dir" reviews 1 one-place
expect_counter "$dir" created 0 one-place
cases=$((cases + 1))

# Un ticket d'un autre dépôt : son URL et la consigne de merge.
dir="$(setup_case other-repo linear-one-ticket.json optio-tasks-empty.json github-pulls-empty.json)"
set_repo "$dir" agent-harness
run_dispatch "$dir" --apply
expect_rc "$dir" 0 other-repo
expect_counter "$dir" created 1 other-repo
body="$(body_of "$dir" "/api/tasks")"
jq -e --arg repo "$HARNESS" '.repoUrl == $repo' <<<"$body" >/dev/null ||
  fail "reason=unexpected_repo_url case=other-repo body=$body"
for expected in "Livre une seule PR dans le dépôt agent-harness" "(PLT-900)" "gh pr merge --squash" \
  "Fixes PLT-900" "homelab-infra et ha-config" ".github/"; do
  grep -Fq -- "$expected" <<<"$body" || fail "reason=missing_merge_consigne case=other-repo text=$expected"
done
grep -Fq "Ne merge pas." <<<"$body" && fail "reason=kube_ops_consigne case=other-repo"
cases=$((cases + 1))

# PLT-915 : le dispatch ne crée plus de tâche de reprise de PR (PLT-915). La reprise d'une PR
# d'un autre dépôt est celle d'Optio (autoResume) : la tâche qui l'ouvre doit donc porter le
# drapeau, sans quoi sa PR resterait ouverte en CI rouge ou en conflit. La tâche du dépôt
# principal garde autoResume à false : sa PR a la voie de correction du dispatch.
dir="$(setup_case native-foreign-claude linear-one-ticket.json optio-tasks-empty.json github-pulls-empty.json)"
set_repo "$dir" agent-harness
run_dispatch "$dir" --apply
expect_rc "$dir" 0 native-foreign-claude
expect_counter "$dir" created 1 native-foreign-claude
jq -e '.agentType == "claude-code" and .autoResume == true' \
  <<<"$(body_of "$dir" "/api/tasks")" >/dev/null ||
  fail "reason=foreign_claude_task_not_native case=native-foreign-claude body=$(body_of "$dir" "/api/tasks")"
cases=$((cases + 1))
dir="$(setup_case native-main-claude linear-one-ticket.json optio-tasks-empty.json github-pulls-empty.json)"
run_dispatch "$dir" --apply
expect_rc "$dir" 0 native-main-claude
expect_counter "$dir" created 1 native-main-claude
jq -e '.autoResume == false' <<<"$(body_of "$dir" "/api/tasks")" >/dev/null ||
  fail "reason=main_claude_task_native case=native-main-claude body=$(body_of "$dir" "/api/tasks")"
cases=$((cases + 1))
# Un dépôt hors de la liste de reprise native n'a pas de reprise : la tâche n'est pas native.
dir="$(setup_case native-outside-list linear-one-ticket.json optio-tasks-empty.json github-pulls-empty.json)"
set_repo "$dir" agent-harness
OPTIO_NATIVE_RESUME_REPOS="kube-ops" run_dispatch "$dir" --apply
expect_rc "$dir" 0 native-outside-list
expect_counter "$dir" created 1 native-outside-list
jq -e '.autoResume == false' <<<"$(body_of "$dir" "/api/tasks")" >/dev/null ||
  fail "reason=outside_list_task_native case=native-outside-list body=$(body_of "$dir" "/api/tasks")"
cases=$((cases + 1))

# Le fichier de release reprend la forme de ticket_context.py --factory-repos.
pi_release_fixture() {
  jq -n --arg image "ghcr.io/test/worker@sha256:$(printf '%064d' 1)" \
    --arg bundle "ghcr.io/test/bundle@sha256:$(printf '%064d' 2)" \
    --arg repo "$1" '
    {owner: "SmadjaPaul", repos: [
      {name: "agent-harness", factory_profile: "harness", factory_merge: "policy", entrypoint: "README.md"},
      {name: "Atlas", factory_profile: "atlas", factory_merge: "pr-only", entrypoint: "AGENTS.md"}
    ], pi: {image: $image, bundles: {harness: $bundle, atlas: $bundle}, admit: [$repo]}}'
}

dir="$(setup_case pi-plan linear-one-ticket.json optio-tasks-empty.json github-pulls-empty.json)"
set_repo "$dir" Atlas
pi_release_fixture Atlas >"$dir/release.json"
run_dispatch "$dir" --pi-release "$dir/release.json"
expect_rc "$dir" 0 pi-plan
expect_posts "$dir" "/api/tasks" 0 pi-plan
jq -e '.tasks[0] | .agentType == "pi" and .pi.profile == "atlas" and
  .pi.entrypoint == "AGENTS.md" and
  (.pi.bundle | startswith("ghcr.io/test/bundle@sha256:")) and (.prompt | contains("tu ne merges pas"))' \
  <<<"$(actions_of "$dir")" >/dev/null || fail "reason=invalid_pi_plan"
# PLT-607 : un ticket agent:claude d'un dépôt admis sur Pi reste sur Claude Code (abonnement).
dir="$(setup_case pi-plan-claude linear-one-ticket-opus.json optio-tasks-empty.json github-pulls-empty.json)"
jq '.data.issues.nodes[0].labels.nodes |= map(if .name == "agent:opus" then .name = "agent:claude" else . end)' \
  "$dir/linear.json" >"$dir/linear.tmp" && mv "$dir/linear.tmp" "$dir/linear.json"
set_repo "$dir" Atlas
pi_release_fixture Atlas >"$dir/release.json"
run_dispatch "$dir" --pi-release "$dir/release.json"
expect_rc "$dir" 0 pi-plan-claude
jq -e '.tasks[0] | .model == "sonnet" and (has("agentType") | not) and (.prompt | contains("tu ne merges pas"))' \
  <<<"$(actions_of "$dir")" >/dev/null || fail "reason=claude_label_sent_to_pi actions=$(actions_of "$dir")"
cases=$((cases + 1))
# Une admission publiée sur le chemin réservé peut traiter un vrai ticket sans canari artificiel par image.
expect_claude_fallback() {
  local dir=$1 name=$2
  expect_rc "$dir" 1 "$name"
  expect_posts "$dir" "/api/tasks" 1 "$name"
  expect_counter "$dir" created 1 "$name"
  jq -e '.agentType == "claude-code" and (.metadata.agentOptions | has("claudeModel"))
    and (.metadata.agentOptions | has("credential") | not) and (has("maxRetries") | not)' \
    <<<"$(body_of "$dir" "/api/tasks")" >/dev/null || fail "reason=no_claude_fallback case=$name"
}
# Une admission sans identifiant de credential ne peut pas lancer Pi.
reset_creations() {
  rm -f "$1/state-tasks.json"
  : >"$1/calls.log"
}
run_dispatch "$dir" --apply --pi-release "$dir/release.json"
expect_claude_fallback "$dir" pi-unproven
grep -Fq 'requires OPTIO_PI_CREDENTIAL_ID' "$dir/err" || fail "reason=pi_not_blocked"
jq -e '.prompt | contains("tu ne merges pas")' <<<"$(body_of "$dir" "/api/tasks")" >/dev/null ||
  fail "reason=pr_only_lost case=pi-unproven"
cases=$((cases + 1))

dir="$(setup_case pi-apply linear-one-ticket.json optio-tasks-empty.json github-pulls-empty.json)"
set_repo "$dir" agent-harness
pi_release_fixture agent-harness >"$dir/release.json"
OPTIO_PI_CREDENTIAL_ID="" run_dispatch "$dir" --apply --pi-release "$dir/release.json"
expect_claude_fallback "$dir" pi-credential-missing
reset_creations "$dir"
OPTIO_PI_CREDENTIAL_ID=00000000-0000-4000-8000-000000000002 \
  run_dispatch "$dir" --apply --pi-release "$dir/release.json"
expect_rc "$dir" 0 pi-apply
expect_counter "$dir" created 1 pi-apply
jq -e '
  .agentType == "pi" and .owner == "me" and .maxRetries == 0
  and .autoMerge == false and .autoResume == true
  and (.prompt | contains("tu ne merges pas"))
  and .metadata.agentOptions == {
    piModel: "text/strong", credential: "secret:00000000-0000-4000-8000-000000000002"
  } and (has("podSecrets") | not)' <<<"$(body_of "$dir" "/api/tasks")" >/dev/null ||
  fail "reason=invalid_pi_api_payload"
cases=$((cases + 1))

# PLT-681 : une tâche Pi en échec d'un dépôt admis en Pi est reprise (une tâche Claude Code ne l'est pas).
reset_creations "$dir"
write_tasks "$dir" '[task("pi1"; "[PLT-900] reproduction"; "failed") + {agentType: "pi", repoUrl: $harness}]'
OPTIO_PI_CREDENTIAL_ID=00000000-0000-4000-8000-000000000002 \
  run_dispatch "$dir" --apply --pi-release "$dir/release.json"
expect_rc "$dir" 0 pi-admitted-retry
expect_counter "$dir" retried 1 pi-admitted-retry
expect_posts "$dir" "/retry" 1 pi-admitted-retry
cases=$((cases + 1))

# PLT-671 : admission initiale bornée sans canari ; la première preuve vient d'une tâche réelle.
dir="$(setup_case pi-initial-admission linear-one-ticket.json optio-tasks-empty.json github-pulls-empty.json)"
set_repo "$dir" agent-harness
pi_release_fixture agent-harness | jq '.pi.admit = ["agent-harness"]' >"$dir/release.json"
OPTIO_PI_CREDENTIAL_ID=00000000-0000-4000-8000-000000000002 \
  run_dispatch "$dir" --apply --pi-release "$dir/release.json"
expect_rc "$dir" 0 pi-initial-admission
expect_counter "$dir" created 1 pi-initial-admission
jq -e '.agentType == "pi" and .owner == "me" and .maxRetries == 0 and .autoMerge == false and .autoResume == true' \
  <<<"$(body_of "$dir" "/api/tasks")" >/dev/null || fail "reason=admission_still_requires_canary"
# PLT-773 : coupe-circuit, la liste vide crée de nouveau les tâches sans reprise native.
reset_creations "$dir"
OPTIO_NATIVE_RESUME_REPOS="" OPTIO_PI_CREDENTIAL_ID=00000000-0000-4000-8000-000000000002 \
  run_dispatch "$dir" --apply --pi-release "$dir/release.json"
jq -e '.autoResume == false' <<<"$(body_of "$dir" "/api/tasks")" >/dev/null ||
  fail "reason=native_resume_breaker_ignored"
reset_creations "$dir"
# L'absence de pi.evidence ne limite pas le nombre de tâches réelles suivantes.
reset_creations "$dir"
OPTIO_PI_CREDENTIAL_ID=00000000-0000-4000-8000-000000000002 \
  run_dispatch "$dir" --apply --pi-release "$dir/release.json"
expect_rc "$dir" 0 pi-admission-without-observed-evidence
jq -e '.agentType == "pi" and .maxRetries == 0 and .autoMerge == false and .autoResume == true' \
  <<<"$(body_of "$dir" "/api/tasks")" >/dev/null || fail "reason=missing_evidence_gated_later_task"
cases=$((cases + 1))
# Une preuve inscrite après le suivi réel est relue à chaque passage ultérieur.
printf 'GET /api/tasks/00000000-0000-4000-8000-000000000001/logs?search=FACTORY_PI_EVIDENCE&limit=100 evidence.json\n' >>"$dir/routes.tsv"
printf 'GET /api/tasks/00000000-0000-4000-8000-000000000001 proof.json\n' >>"$dir/routes.tsv"
jq '.pi.evidence = {optio: "0.26.12", image: .pi.image,
  task: "00000000-0000-4000-8000-000000000001"}' "$dir/release.json" >"$dir/release.tmp"
mv "$dir/release.tmp" "$dir/release.json"
jq -n --arg repo "$HARNESS" '{task: {id: "00000000-0000-4000-8000-000000000001",
  type: "repo-task", repoUrl: $repo, agentType: "pi", state: "completed",
  prUrl: ($repo | sub("\\.git$"; "") | . + "/pull/107")}}' >"$dir/proof.json"
jq -n --arg bundle "$(jq -r '.pi.bundles.harness' "$dir/release.json")" '
  {logs: [{content: ("FACTORY_PI_EVIDENCE=" + ({type: "factory_run", status: "completed",
    run_id: "00000000-0000-4000-8000-000000000001", profile: "harness", bundle_ref: $bundle} | tojson))}]}' \
  >"$dir/evidence.json"
reset_creations "$dir"
OPTIO_PI_CREDENTIAL_ID=00000000-0000-4000-8000-000000000002 \
  run_dispatch "$dir" --apply --pi-release "$dir/release.json"
expect_rc "$dir" 0 pi-runtime-evidence
grep -Fq '/api/tasks/00000000-0000-4000-8000-000000000001' "$dir/calls.log" ||
  fail "reason=real_task_record_not_checked"
grep -Fq '/logs?search=FACTORY_PI_EVIDENCE&limit=100' "$dir/calls.log" ||
  fail "reason=real_task_evidence_not_checked"
cases=$((cases + 1))
# Une version de preuve historique ne bloque pas la tâche : elle est signalée comme stale.
jq '.pi.evidence.optio = "0.26.4"' "$dir/release.json" >"$dir/release.tmp"
mv "$dir/release.tmp" "$dir/release.json"
reset_creations "$dir"
OPTIO_PI_CREDENTIAL_ID=00000000-0000-4000-8000-000000000002 \
  run_dispatch "$dir" --apply --pi-release "$dir/release.json"
expect_rc "$dir" 0 pi-stale-evidence-observability
jq -e '.agentType == "pi"' <<<"$(body_of "$dir" "/api/tasks")" >/dev/null ||
  fail "reason=stale_observability_gated_pi"
grep -Fq 'Pi runtime evidence is malformed or stale for agent-harness; admission unchanged' "$dir/err" ||
  fail "reason=stale_evidence_not_reported"
cases=$((cases + 1))

# Une observation malformée n'entre jamais dans le contrat d'admission.
for malformed_evidence in '42' '["invalid"]' 'true' '{"agent-harness":{"optio":"0.26.12","task":42}}'; do
  pi_release_fixture agent-harness | jq --argjson malformed "$malformed_evidence" '
    .pi.evidence = $malformed
    | if (.pi.evidence | type) == "object" then .pi.evidence["agent-harness"].image = .pi.image else . end
  ' >"$dir/release.json"
  reset_creations "$dir"
  OPTIO_PI_CREDENTIAL_ID=00000000-0000-4000-8000-000000000002 \
    run_dispatch "$dir" --apply --pi-release "$dir/release.json"
  expect_rc "$dir" 0 pi-malformed-evidence-observability
  expect_counter "$dir" created 1 pi-malformed-evidence-observability
  jq -e '.agentType == "pi" and .autoMerge == false' <<<"$(body_of "$dir" "/api/tasks")" >/dev/null ||
    fail "reason=malformed_observability_gated_pi"
  grep -Fq 'Pi runtime evidence is malformed or stale for agent-harness; admission unchanged' "$dir/err" ||
    fail "reason=malformed_evidence_not_reported"
  cases=$((cases + 1))
done

# Admission vide : aucune tâche Pi, aucun échec de dispatch.
dir="$(setup_case pi-admit-empty linear-one-ticket.json optio-tasks-empty.json github-pulls-empty.json)"
set_repo "$dir" agent-harness
pi_release_fixture agent-harness | jq '.pi.admit = []' >"$dir/release.json"
OPTIO_PI_CREDENTIAL_ID=00000000-0000-4000-8000-000000000002 \
  run_dispatch "$dir" --apply --pi-release "$dir/release.json"
expect_rc "$dir" 0 pi-admit-empty
expect_counter "$dir" created 1 pi-admit-empty
expect_counter "$dir" errors 0 pi-admit-empty
jq -e '.agentType == "claude-code"' <<<"$(body_of "$dir" "/api/tasks")" >/dev/null ||
  fail "reason=empty_admit_not_claude"
cases=$((cases + 1))

dir="$(setup_case pi-invalid-release linear-one-ticket.json optio-tasks-empty.json github-pulls-empty.json)"
pi_release_fixture agent-harness | jq '.pi.bundles.harness = "ghcr.io/test/bundle:latest"' >"$dir/release.json"
run_dispatch "$dir" --pi-release "$dir/release.json"
expect_rc "$dir" 2 pi-invalid-release
pi_release_fixture agent-harness | jq '.repos[0].entrypoint = "../README.md"' >"$dir/release.json"
run_dispatch "$dir" --pi-release "$dir/release.json"
expect_rc "$dir" 2 pi-invalid-entrypoint
expect_posts "$dir" "/api/tasks" 0 pi-invalid-release
cases=$((cases + 1))

dir="$(setup_case atlas-rollback linear-one-ticket.json optio-tasks-empty.json github-pulls-empty.json)"
set_repo "$dir" Atlas
run_dispatch "$dir" --apply
expect_rc "$dir" 0 atlas-rollback
jq -e '.agentType == "claude-code" and (.prompt | contains("tu ne merges pas")) and
  (.prompt | contains("gh pr merge") | not)' <<<"$(body_of "$dir" "/api/tasks")" >/dev/null ||
  fail "reason=invalid_atlas_claude_payload"
cases=$((cases + 1))

# PLT-681 : une tâche Pi en échec suit les plafonds de reprise de Claude Code.
dir="$(setup_case pi-retry linear-one-ticket.json optio-tasks-empty.json github-pulls-empty.json)"
write_tasks "$dir" '[task("pi1"; "[PLT-900] reproduction"; "failed") | .agentType = "pi"]'
run_dispatch "$dir" --apply
expect_rc "$dir" 0 pi-retry
expect_counter "$dir" retried 1 pi-retry
expect_posts "$dir" "/retry" 1 pi-retry
cases=$((cases + 1))

dir="$(setup_case pi-retry-ceiling linear-one-ticket.json optio-tasks-empty.json github-pulls-empty.json)"
write_tasks "$dir" '[task("pi1"; "[PLT-900] reproduction"; "failed") | .agentType = "pi" | .retryCount = 5]'
run_dispatch "$dir" --apply
expect_rc "$dir" 0 pi-retry-ceiling
expect_counter "$dir" retried 0 pi-retry-ceiling
expect_posts "$dir" "/retry" 0 pi-retry-ceiling
jq -e 'any(.skipped[]; .reason | contains("plafond"))' <<<"$(actions_of "$dir")" >/dev/null ||
  fail "reason=pi_retry_ceiling_missing actions=$(actions_of "$dir")"
cases=$((cases + 1))

# Le ticket kube-ops garde sa consigne, sans merge.
dir="$(setup_case kube-consigne linear-one-ticket.json optio-tasks-empty.json github-pulls-empty.json)"
run_dispatch "$dir" --apply
body="$(body_of "$dir" "/api/tasks")"
jq -e --arg repo "$KUBE" '.repoUrl == $repo' <<<"$body" >/dev/null ||
  fail "reason=unexpected_repo_url case=kube-consigne body=$body"
grep -Fq "Ne merge pas." <<<"$body" || fail "reason=missing_no_merge case=kube-consigne"
grep -Fq "gh pr merge --squash" <<<"$body" && fail "reason=merge_consigne case=kube-consigne"
cases=$((cases + 1))

# Dépôt absent d'Optio : écart, aucune création.
dir="$(setup_case unconfigured linear-one-ticket.json optio-tasks-empty.json github-pulls-empty.json)"
set_repo "$dir" website
run_dispatch "$dir" --apply
expect_rc "$dir" 0 unconfigured
expect_posts "$dir" "/api/tasks" 0 unconfigured
jq -e '.skipped[0].reason == "dépôt non configuré dans Optio : website"' <<<"$(actions_of "$dir")" >/dev/null ||
  fail "reason=unexpected_skip_reason case=unconfigured actions=$(actions_of "$dir")"
cases=$((cases + 1))

# Liste des dépôts illisible : aucun ticket, la revue continue, erreur comptée.
dir="$(setup_case repos-error linear-one-ticket.json optio-tasks-empty.json github-pulls-new-head.json)"
write_tasks "$dir" '[task("w42"; "[PLT-842] travail"; "pr_opened") | with_pr(42)]'
printf '500\n' >"$dir/optio-repos.json.status"
run_dispatch "$dir" --apply
expect_rc "$dir" 1 repos-error
expect_counter "$dir" errors 1 repos-error
expect_counter "$dir" created 0 repos-error
expect_counter "$dir" reviews 1 repos-error
cases=$((cases + 1))

# Les PR d'un autre dépôt : ni revue, ni correction, ni annulation, même quand
# le numéro existe (ou n'existe pas) dans kube-ops.
dir="$(setup_case foreign-pr linear-empty.json optio-tasks-empty.json github-pulls-new-head.json)"
write_tasks "$dir" '[
  (task("f1"; "[PLT-851] site"; "pr_opened") + {repoUrl: $harness} | with_pr(42)),
  (task("f2"; "[PLT-852] site"; "pr_opened") + {repoUrl: $harness} | with_pr(77) | .prChecksStatus = "failing"),
  (task("f3"; "[PLT-853] site"; "needs_attention") + {repoUrl: $harness} | with_pr(78)),
  (task("f4"; "[REVUE PR-79]"; "running") + {repoUrl: $harness}),
  (task("f5"; "[CORRIGE PR-80 1]"; "needs_attention")
   + {repoUrl: $harness, errorMessage: "Agent did not open a pull request"})]'
run_dispatch "$dir" --apply
expect_rc "$dir" 0 foreign-pr
expect_posts "$dir" "/api/tasks" 0 foreign-pr
expect_posts "$dir" "/cancel" 0 foreign-pr
expect_posts "$dir" "/retry" 0 foreign-pr
cases=$((cases + 1))

# Revue arrêtée par la limite du forfait : reprise, sous plafond et après délai.
failed_review='[task("w42"; "[PLT-842] travail"; "pr_opened") | with_pr(42),
  task("rv"; "[REVUE PR-42 bbbb2222]"; "failed")
  + {errorMessage: "API Error: 429 usage limit exceeded", completedAt: "2026-01-01T00:00:00.000Z"}]'

history() {
  jq -n --argjson n "$2" '{events: [range(0; $n) | {trigger: "user_retry"}]}' >"$1/optio-events.json"
}

dir="$(setup_case review-limit linear-empty.json optio-tasks-empty.json github-pulls-new-head.json)"
write_tasks "$dir" "$failed_review"
history "$dir" 5
run_dispatch "$dir" --apply
expect_rc "$dir" 0 review-limit
expect_counter "$dir" retried 1 review-limit
expect_counter "$dir" reviews 0 review-limit
grep -q "/api/tasks/rv/retry" "$dir/calls.log" || fail "reason=missing_retry case=review-limit"
cases=$((cases + 1))

dir="$(setup_case review-limit-ceiling linear-empty.json optio-tasks-empty.json github-pulls-new-head.json)"
write_tasks "$dir" "$failed_review"
history "$dir" 6
run_dispatch "$dir" --apply
expect_counter "$dir" retried 0 review-limit-ceiling
jq -e '.skipped[0].reason | test("plafond")' <<<"$(actions_of "$dir")" >/dev/null ||
  fail "reason=unexpected_skip_reason case=review-limit-ceiling actions=$(actions_of "$dir")"
cases=$((cases + 1))

dir="$(setup_case review-limit-wait linear-empty.json optio-tasks-empty.json github-pulls-new-head.json)"
write_tasks "$dir" "$failed_review | .[1].completedAt = (now | floor | todate)"
run_dispatch "$dir" --apply
expect_counter "$dir" retried 0 review-limit-wait
jq -e '.skipped[0].reason | test("reprise en attente")' <<<"$(actions_of "$dir")" >/dev/null ||
  fail "reason=unexpected_skip_reason case=review-limit-wait actions=$(actions_of "$dir")"
cases=$((cases + 1))

# Une limite hebdomadaire attend le reset fourni par le modèle, même si le délai horaire est passé.
dir="$(setup_case review-weekly-limit-wait linear-empty.json optio-tasks-empty.json github-pulls-new-head.json)"
write_tasks "$dir" "$failed_review | .[1].errorMessage = \$weekly_error | .[1].completedAt = (now - 7200 | floor | todate)" "$weekly_reset_error"
run_dispatch "$dir" --apply
expect_counter "$dir" retried 0 review-weekly-limit-wait
jq -e '.skipped[0].reason | test("reprise en attente.*limite du forfait.*reset réel")' <<<"$(actions_of "$dir")" >/dev/null ||
  fail "reason=unexpected_skip_reason case=review-weekly-limit-wait actions=$(actions_of "$dir")"
cases=$((cases + 1))

# Un reset hebdomadaire non reconnu produit une ligne et conserve l'attente de sept jours.
dir="$(setup_case review-weekly-unknown-format linear-empty.json optio-tasks-empty.json github-pulls-new-head.json)"
write_tasks "$dir" "$failed_review | .[1].errorMessage = \"You've hit your weekly limit resets 2026-12-11T05:00:00Z\" | .[1].completedAt = (now - 7200 | floor | todate)"
run_dispatch "$dir" --apply
expect_counter "$dir" retried 0 review-weekly-unknown-format
jq -e '.skipped[0].reason
  | test("reprise en attente : limite du forfait, date de reset illisible : attente conservatrice de 7 jours")' \
  <<<"$(actions_of "$dir")" >/dev/null ||
  fail "reason=unexpected_skip_reason case=review-weekly-unknown-format actions=$(actions_of "$dir")"
cases=$((cases + 1))

# Un autre échec de revue, ou une ancienne tête : pas de reprise.
dir="$(setup_case review-other-error linear-empty.json optio-tasks-empty.json github-pulls-new-head.json)"
write_tasks "$dir" "$failed_review | .[1].errorMessage = \"Exit code: 1\""
run_dispatch "$dir" --apply
expect_posts "$dir" "/retry" 0 review-other-error
cases=$((cases + 1))

dir="$(setup_case review-old-sha linear-empty.json optio-tasks-empty.json github-pulls-old-head.json)"
write_tasks "$dir" "$failed_review"
run_dispatch "$dir" --apply
expect_posts "$dir" "/retry" 0 review-old-sha
expect_counter "$dir" reviews 1 review-old-sha
cases=$((cases + 1))

# retryCount reste à 0 dans Optio : le plafond vient de l'historique.
dir="$(setup_case ticket-history-ceiling linear-empty.json optio-tasks-failed.json github-pulls-empty.json)"
history "$dir" 2
run_dispatch "$dir" --apply
expect_posts "$dir" "/retry" 0 ticket-history-ceiling
jq -e '.skipped[0].reason | test("plafond")' <<<"$(actions_of "$dir")" >/dev/null ||
  fail "reason=unexpected_skip_reason case=ticket-history-ceiling actions=$(actions_of "$dir")"
cases=$((cases + 1))

dir="$(setup_case history-error linear-empty.json optio-tasks-failed.json github-pulls-empty.json)"
printf '500\n' >"$dir/optio-events.json.status"
run_dispatch "$dir" --apply
expect_rc "$dir" 1 history-error
expect_posts "$dir" "/retry" 0 history-error
cases=$((cases + 1))

# Les reprises prennent des places : revue d'abord, ni ticket repris ni nouveau.
dir="$(setup_case retry-places linear-one-ticket.json optio-tasks-empty.json github-pulls-new-head.json)"
write_tasks "$dir" "$failed_review + [task(\"tk\"; \"[PLT-860] échec\"; \"failed\")]"
run_dispatch "$dir" --apply --slots 1
expect_rc "$dir" 0 retry-places
expect_counter "$dir" retried 1 retry-places
expect_counter "$dir" created 0 retry-places
grep -q "/api/tasks/rv/retry" "$dir/calls.log" || fail "reason=missing_retry case=retry-places"
run_dispatch "$dir" --apply --slots 2
expect_counter "$dir" retried 2 retry-places-two
expect_counter "$dir" created 0 retry-places-two
cases=$((cases + 1))

# jq 1.6 : reprises et autre dépôt, même décision.
dir="$(setup_case jq16-multi linear-one-ticket.json optio-tasks-empty.json github-pulls-new-head.json)"
set_repo "$dir" agent-harness
write_tasks "$dir" "$failed_review"
cp "$jq16_bin/jq" "$dir/bin/jq"
run_dispatch "$dir" --apply
expect_rc "$dir" 0 jq16-multi
expect_counter "$dir" retried 1 jq16-multi
expect_counter "$dir" created 1 jq16-multi
cases=$((cases + 1))

# --- 18 bis. PLT-603 : garde quota ---------------------------------------------
gate_case_begin "18 bis. PLT-603 : garde quota"

# quota_case <nom> <âge de l'échec en s> [travaux ajoutés] : un ticket à prendre et une
# tâche en échec sur le quota ; l'horodatage est relatif à maintenant.
QUOTA_ERROR='API Error: Request rejected (429) · The Token Plan usage limit has been reached.'
quota_case() {
  local d
  d="$(setup_case "$1" linear-one-ticket.json optio-tasks-empty.json github-pulls-empty.json)"
  write_tasks "$d" "def ago(\$s): now - \$s | floor | todate;
    [task(\"q1\"; \"[PLT-801] travail\"; \"failed\") + {errorMessage: \"$QUOTA_ERROR\", completedAt: ago($2)}]
    + [${3:-}]"
  printf '%s' "$d"
}

# check_quota <nom> <créations attendues> <reprises attendues>
check_quota() {
  run_dispatch "$dir" --apply
  expect_rc "$dir" 0 "$1"
  expect_counter "$dir" created "$2" "$1"
  expect_counter "$dir" retried "$3" "$1"
  expect_posts "$dir" "/api/tasks" "$2" "$1"
  expect_posts "$dir" "/retry" "$3" "$1"
}

quota_skip() {
  jq -e --arg text "$1" 'any(.skipped[]; .id == "quota" and (.reason | test($text)))' \
    <<<"$(actions_of "$dir")" >/dev/null || fail "reason=missing_quota_skip text=$1 actions=$(actions_of "$dir")"
}

no_quota_skip() {
  jq -e 'all(.skipped[]; .id != "quota")' <<<"$(actions_of "$dir")" >/dev/null ||
    fail "reason=unexpected_quota_skip actions=$(actions_of "$dir")"
}

# Échec récent : ni création, ni reprise d'une tâche pourtant éligible.
older='task("q0"; "[PLT-800] travail"; "failed") + {errorMessage: "'"$QUOTA_ERROR"'", completedAt: ago(7200)}'
dir="$(quota_case quota-empty 300 "$older")"
check_quota quota-empty 0 0
quota_skip "quota du modèle vide"
cases=$((cases + 1))

# Le message exact observé est reconnu par la garde globale de quota.
dir="$(quota_case quota-weekly 7200)"
jq --arg weekly_error "$weekly_reset_error" '.[0].errorMessage = $weekly_error' "$dir/optio-tasks.json" >"$dir/tasks.tmp"
mv "$dir/tasks.tmp" "$dir/optio-tasks.json"
check_quota quota-weekly 0 0
quota_skip "quota hebdomadaire : reset à $weekly_reset_utc"
cases=$((cases + 1))

# Un libellé de reset déjà passé et incohérent ne prouve pas une nouvelle récurrence.
# PLT-750 : la garde par réserve et la reprise ont chacune leur délai : la garde
# retient la réserve (7 jours), la reprise attend le délai de repli sans repartir.
dir="$(quota_case quota-weekly-past-reset 7200)"
jq --arg weekly_error "You've hit your weekly limit · resets $weekly_stale_reset_label (UTC)" \
  '.[0].errorMessage = $weekly_error' "$dir/optio-tasks.json" >"$dir/tasks.tmp"
mv "$dir/tasks.tmp" "$dir/optio-tasks.json"
check_quota quota-weekly-past-reset 0 0
quota_skip "quota hebdomadaire : date de reset illisible, attente conservatrice de 7 jours"
jq -e '.skipped[] | select(.id == "[PLT-801] travail") | .reason
  | test("reprise en attente : limite du forfait, date de reset illisible : attente conservatrice de 7 jours")' \
  <<<"$(actions_of "$dir")" >/dev/null ||
  fail "reason=unexpected_skip_reason case=quota-weekly-past-reset actions=$(actions_of "$dir")"
cases=$((cases + 1))

# Une erreur courte plus récente ne doit pas masquer un blocage weekly encore actif dans le pool.
recent='task("q2"; "[PLT-803] court"; "failed") + {errorMessage: "'"$QUOTA_ERROR"'", completedAt: ago(600)}'
dir="$(quota_case quota-weekly-transient 7200 "$recent")"
jq --arg weekly_error "$weekly_reset_error" '.[0].errorMessage = $weekly_error' "$dir/optio-tasks.json" >"$dir/tasks.tmp"
mv "$dir/tasks.tmp" "$dir/optio-tasks.json"
check_quota quota-weekly-transient 0 0
quota_skip "quota hebdomadaire : reset à"
cases=$((cases + 1))

# Après un reset connu, la garde autorise un seul essai pendant la fenêtre mémoire;
# la reprise de la tâche en échec consomme cet essai et un nouveau ticket reste plafonné.
dir="$(quota_case quota-weekly-post-reset-probe 7200)"
jq --arg weekly_error "You've hit your weekly limit · resets $weekly_post_reset_probe_label (UTC)" \
  --arg failed_at "$weekly_post_reset_probe_failure" '.[0].errorMessage = $weekly_error | .[0].completedAt = $failed_at' \
  "$dir/optio-tasks.json" >"$dir/tasks.tmp"
mv "$dir/tasks.tmp" "$dir/optio-tasks.json"
check_quota quota-weekly-post-reset-probe 0 1
quota_skip "un seul lancement"
cases=$((cases + 1))

# Le délai passé : un seul lancement, même avec une reprise et un ticket éligibles.
dir="$(quota_case quota-probe 2400 "$older")"
check_quota quota-probe 0 1
quota_skip "un seul lancement"
cases=$((cases + 1))

# Essai en cours (en file, ou en route depuis peu) : rien de plus.
for probe in '{state: "queued"}' '{state: "running", startedAt: ago(120)}'; do
  dir="$(quota_case "quota-flight-$cases" 2400 "task(\"p1\"; \"[PLT-802] essai\"; \"x\") + $probe")"
  check_quota quota-flight 0 0
  quota_skip "essai est en cours"
  cases=$((cases + 1))
done

# Un agent lancé avant l'échec ne compte pas comme essai.
dir="$(quota_case quota-before 2400 'task("p1"; "[PLT-802] ancien"; "running") + {startedAt: ago(7200)}')"
check_quota quota-before 1 0
cases=$((cases + 1))

# Preuve du retour du quota : un agent lancé après l'échec aboutit ou tient 15 min.
for proof in '{state: "running", startedAt: ago(1200)}' '{state: "completed", startedAt: ago(600)}'; do
  dir="$(quota_case "quota-back-$cases" 2400 "task(\"p1\"; \"[PLT-802] essai\"; \"x\") + $proof, $older")"
  check_quota quota-back 1 1
  no_quota_skip
  cases=$((cases + 1))
done

# Fail-safe : échec oublié après 6 h, date illisible ou future, annulation, ou 429
# présent seulement dans stderr : la file n'est pas bloquée.
dir="$(quota_case quota-forgotten 22000)"
check_quota quota-forgotten 1 1
no_quota_skip
for variant in '.completedAt = "pas une date"' '.completedAt = (now + 3600 | floor | todate)' \
  '.state = "cancelled"' '.errorMessage = "Exit code: 1\n\nAgent stderr (last 8 KB):\nrejected (429) usage limit"'; do
  dir="$(quota_case "quota-ignored-$cases" 300)"
  jq ".[0] |= ($variant)" "$dir/optio-tasks.json" >"$dir/tasks.tmp"
  mv "$dir/tasks.tmp" "$dir/optio-tasks.json"
  run_dispatch "$dir" --apply
  expect_counter "$dir" created 1 "quota-ignored: $variant"
  no_quota_skip
  cases=$((cases + 1))
done

# Le budget de la passerelle (429) bloque aussi ; les revues attendent comme le reste.
dir="$(quota_case quota-gateway 300)"
jq '.[0].errorMessage = "API Error: Request rejected (429) · budget exceeded"' "$dir/optio-tasks.json" >"$dir/tasks.tmp"
mv "$dir/tasks.tmp" "$dir/optio-tasks.json"
jq '. + [{id: "r1", title: "[PLT-803] travail", state: "pr_opened", repoUrl: .[0].repoUrl, prNumber: 42,
  prUrl: (.[0].repoUrl + "/pull/42"), prChecksStatus: "passing"}]' "$dir/optio-tasks.json" >"$dir/tasks.tmp"
mv "$dir/tasks.tmp" "$dir/optio-tasks.json"
cp "$fixture_dir/github-pulls-old-head.json" "$dir/github-pulls.json"
check_quota quota-gateway 0 0
expect_counter "$dir" reviews 0 quota-gateway
cases=$((cases + 1))

# PLT-680 : la cause du runner Pi (« rate_limited: gateway 429 ») vaut comme le quota
# Claude Code : même délai, même plafond. Le runner l'écrit après « Agent stderr » :
# la cause est lue dans le message entier, la fin de stderr n'est jamais lue.
pi_quota() { # <dossier> : le premier travail est l'échec de quota du runner Pi
  jq '.[0].errorMessage = "Exit code: 1\n\nAgent stderr (last 8 KB):\nPi run aborted: rate_limited: gateway 429"
      | .[0].agentType = "pi"' "$1/optio-tasks.json" >"$1/tasks.tmp"
  mv "$1/tasks.tmp" "$1/optio-tasks.json"
}

# Échec récent : la file est bloquée, comme pour le quota Claude Code.
dir="$(quota_case quota-pi-cause 300)"
pi_quota "$dir"
check_quota quota-pi-cause 0 0
quota_skip "quota du modèle vide"
cases=$((cases + 1))

# Le délai passé : un seul lancement à la fois, comme pour le quota Claude Code.
dir="$(quota_case quota-pi-probe 2400 "$older")"
pi_quota "$dir"
check_quota quota-pi-probe 0 1
quota_skip "un seul lancement"
cases=$((cases + 1))

# Un échec de quota du runner Pi plus ancien que la fenêtre du forfait est oublié :
# la file repart, et la tâche Pi est reprise comme une tâche Claude Code (PLT-681).
dir="$(quota_case quota-pi-forgotten 22000)"
pi_quota "$dir"
check_quota quota-pi-forgotten 1 1
no_quota_skip
cases=$((cases + 1))

# Deux échecs de quota du runner Pi ne fatiguent pas le ticket : la dernière tâche est reprise
# (PLT-681), sous le plafond du quota Claude Code.
dir="$(setup_case quota-pi-attempts linear-one-ticket.json optio-tasks-empty.json github-pulls-empty.json)"
write_tasks "$dir" 'def ago($s): now - $s | floor | todate;
  [task("p1"; "[PLT-900] Reprise du graphique de latence"; "failed")
   + {agentType: "pi", completedAt: ago(7200),
      errorMessage: "Exit code: 1\n\nAgent stderr (last 8 KB):\nPi run aborted: rate_limited: gateway 429"},
   task("p2"; "[PLT-900] Reprise du graphique de latence (tentative 2)"; "failed")
   + {agentType: "pi", completedAt: ago(3600),
      errorMessage: "Exit code: 1\n\nAgent stderr (last 8 KB):\nPi run aborted: rate_limited: gateway 429"}]'
run_dispatch "$dir" --apply
expect_rc "$dir" 0 quota-pi-attempts
expect_counter "$dir" created 0 quota-pi-attempts
expect_counter "$dir" retried 1 quota-pi-attempts
cases=$((cases + 1))

# PLT-680 : message réel d'Optio (plusieurs milliers de caractères) : la cause fermée est
# lue à la fin d'une pile stderr de 8 Ko, et un « 429 » ou « usage limit » présent
# seulement dans cette pile ne bloque pas la file.
dir="$(quota_case quota-pi-long 300)"
jq '.[0].agentType = "pi" | .[0].errorMessage = ("Pi run aborted\n\nAgent stderr (last 8 KB):\n"
      + ("{\"event\":\"otel_flush_warning\",\"message\":\"abandon\"}\n" * 150)
      + "{\"event\":\"pi_runner_error\",\"message\":\"rate_limited: gateway 429 (usage limit)\"}")' \
  "$dir/optio-tasks.json" >"$dir/tasks.tmp"
mv "$dir/tasks.tmp" "$dir/optio-tasks.json"
[[ "$(jq '.[0].errorMessage | length' "$dir/optio-tasks.json")" -gt 5000 ]] || fail "reason=short_fixture case=quota-pi-long"
check_quota quota-pi-long 0 0
quota_skip "quota du modèle vide"
cases=$((cases + 1))

dir="$(quota_case quota-pi-long-noise 300)"
jq '.[0].agentType = "pi" | .[0].errorMessage = ("Pi run aborted\n\nAgent stderr (last 8 KB):\n"
      + ("usage limit rejected (429) gateway 429\n" * 200))' "$dir/optio-tasks.json" >"$dir/tasks.tmp"
mv "$dir/tasks.tmp" "$dir/optio-tasks.json"
# PLT-750 : la reprise reconnaît la même cause que la sélection et la garde par réserve.
# Un « usage limit » qui n'existe que dans stderr n'est pas une cause : la tâche est
# reprise comme tout échec fonctionnel (la garde ne retient pas la file).
check_quota quota-pi-long-noise 1 1
no_quota_skip
cases=$((cases + 1))

# PLT-680 : la cause Pi n'est lue qu'en tête du message ou sur la dernière ligne de stderr.
# Un grep ou un test qui l'affiche avant un autre échec ne bloque pas la file.
# PLT-750 : la reprise reconnaît la même cause que la sélection : l'écho n'est pas
# une cause, la tâche est reprise.
noise="scripts/optio/dispatch.sh:readonly PI_QUOTA_CAUSE='rate_limited: gateway 429'
rate_limited: gateway 429 (usage limit)
{\"event\":\"pi_runner_error\",\"message\":\"rate_limited: gateway 429 (usage limit)\"}"
for last in 'error: test failed' '{"event":"pi_runner_error","message":"Pi run did not complete"}'; do
  dir="$(quota_case "quota-pi-echo-$cases" 300)"
  jq --arg m "Pi run aborted

Agent stderr (last 8 KB):
$noise
$last" '.[0].agentType = "pi" | .[0].errorMessage = $m' "$dir/optio-tasks.json" >"$dir/tasks.tmp"
  mv "$dir/tasks.tmp" "$dir/optio-tasks.json"
  check_quota "quota-pi-echo $last" 1 1
  no_quota_skip
  cases=$((cases + 1))
done
# Formes réelles : errorMessage égal à la cause (Optio la garde) ou dernière ligne structurée.
for message in 'rate_limited: gateway 429 (usage limit)' 'Pi run aborted

Agent stderr (last 8 KB):
{"event":"pi_runner_error","message":"rate_limited: gateway 429 (usage limit)"}
'; do
  dir="$(quota_case "quota-pi-real-$cases" 300)"
  jq --arg m "$message" '.[0].agentType = "pi" | .[0].errorMessage = $m' "$dir/optio-tasks.json" >"$dir/tasks.tmp"
  mv "$dir/tasks.tmp" "$dir/optio-tasks.json"
  check_quota quota-pi-real 0 0
  quota_skip "quota du modèle vide"
  cases=$((cases + 1))
done

# PLT-671 (agent-harness#170) : le code de cause Pi « quota_exhausted » vaut comme le quota,
# aux mêmes endroits ancrés (tête du message, dernière ligne de stderr) ; ailleurs, rien.
for message in 'quota_exhausted: gateway token allowance or provider quota exhausted' 'Pi run aborted: quota_exhausted: gateway token allowance or provider quota exhausted' 'Pi run aborted

Agent stderr (last 8 KB):
{"event":"pi_runner_error","message":"quota_exhausted: gateway token allowance or provider quota exhausted"}
'; do
  dir="$(quota_case "quota-pi-exhausted-$cases" 300)"
  jq --arg m "$message" '.[0].agentType = "pi" | .[0].errorMessage = $m' "$dir/optio-tasks.json" >"$dir/tasks.tmp"
  mv "$dir/tasks.tmp" "$dir/optio-tasks.json"
  check_quota quota-pi-exhausted 0 0
  quota_skip "quota du modèle vide"
  cases=$((cases + 1))
done
dir="$(quota_case "quota-pi-exhausted-echo" 300)"
jq --arg m 'Pi run aborted

Agent stderr (last 8 KB):
quota_exhausted: gateway token allowance or provider quota exhausted
error: test failed' '.[0].agentType = "pi" | .[0].errorMessage = $m' "$dir/optio-tasks.json" >"$dir/tasks.tmp"
mv "$dir/tasks.tmp" "$dir/optio-tasks.json"
# Échec ordinaire : la file repart et la tâche est reprise comme tout échec fonctionnel.
check_quota quota-pi-exhausted-echo 1 1
no_quota_skip
cases=$((cases + 1))

# PLT-659 : garde quota par réserve. Un quota d'abonnement Claude vide (tâche Sonnet ou Opus en
# échec 429) ne retient plus les tickets MiniMax de la passerelle, et inversement. Aucun ticket
# ne change de réserve : le ticket agent:opus attend son quota, il ne part pas sur MiniMax.
pool_case() { # <nom> <modèle de la tâche en échec>
  local d
  d="$(setup_case "$1" linear-opus-and-text.json optio-tasks-empty.json github-pulls-empty.json)"
  write_tasks "$d" "def ago(\$s): now - \$s | floor | todate;
    [task(\"q1\"; \"[PLT-801] travail\"; \"failed\") + {errorMessage: \"$QUOTA_ERROR\", completedAt: ago(300),
      metadata: {agentOptions: {claudeModel: \"$2\"}}}]"
  printf '%s' "$d"
}
for setup in "opus|PLT-901|text/strong|abonnement" "text/strong|PLT-900|opus|passerelle"; do
  IFS='|' read -r failed want model pool <<<"$setup"
  dir="$(pool_case "quota-pool-$pool" "$failed")"
  run_dispatch "$dir" --apply
  expect_rc "$dir" 0 "quota-pool-$pool"
  expect_counter "$dir" created 1 "quota-pool-$pool"
  expect_posts "$dir" "/api/tasks" 1 "quota-pool-$pool"
  body="$(body_of "$dir" "/api/tasks")"
  jq -e --arg id "$want" --arg model "$model" '(.title | startswith("[" + $id + "]"))
    and .metadata.agentOptions.claudeModel == $model' <<<"$body" >/dev/null ||
    fail "reason=wrong_pool_created case=quota-pool-$pool body=$body"
  quota_skip "$pool : quota du modèle vide"
  cases=$((cases + 1))
done
# Les deux réserves vides : rien n'est lancé.
dir="$(pool_case quota-pool-both opus)"
jq '. + [.[0] | .id = "q2" | .metadata.agentOptions.claudeModel = "text/strong"]' "$dir/optio-tasks.json" >"$dir/tasks.tmp"
mv "$dir/tasks.tmp" "$dir/optio-tasks.json"
run_dispatch "$dir" --apply
expect_rc "$dir" 0 quota-pool-both
expect_counter "$dir" created 0 quota-pool-both
expect_posts "$dir" "/api/tasks" 0 quota-pool-both
cases=$((cases + 1))

# --- 19. PLT-560 : reprises de PR, clôtures, pannes de pod, appels GitHub -----
gate_case_begin "19. PLT-560 : reprises de PR, clôtures, pannes de pod, appels GitHub"

# add_route <dossier> <fragment> <fichier> : la route passe devant les autres.
add_route() {
  printf 'GET %s %s\n' "$2" "$3" | cat - "$1/routes.tsv" >"$1/routes.tmp"
  mv "$1/routes.tmp" "$1/routes.tsv"
}

# open_pr <dossier> <numéro> <titre> <brouillon> : une PR ouverte d'agent-harness.
open_pr() {
  jq --arg repo "$HARNESS" --argjson n "$2" --arg title "$3" --argjson draft "$4" \
    '.pullRequests += [{number: $n, title: $title, draft: $draft,
       url: ("https://github.com/SmadjaPaul/agent-harness/pull/" + ($n | tostring)),
       headSha: "cccc3333dddd", createdAt: "2026-01-01T01:10:00Z",
       repo: {repoUrl: $repo}}]' "$1/optio-prs.json" >"$1/optio-prs.tmp"
  mv "$1/optio-prs.tmp" "$1/optio-prs.json"
}

# status_of <dossier> <numéro> <état> <checks> [mergeable]
status_of() {
  jq -n --arg state "$3" --arg checks "$4" --argjson mergeable "${5:-true}" \
    '{prState: $state, checksStatus: $checks, mergeable: $mergeable, headSha: "cccc3333dddd"}' \
    >"$1/status-$2.json"
  add_route "$1" "agent-harness%2Fpull%2F$2" "status-$2.json"
}

# harness_tasks <dossier> <programme jq> : travaux d'agent-harness.
harness_tasks() {
  write_tasks "$1" 'def h($id; $title; $state): task($id; $title; $state)
    + {repoUrl: $harness, createdAt: "2026-01-01T01:00:00.000Z",
       completedAt: "2026-01-01T01:30:00.000Z"};
    def own($n): . + {prNumber: $n,
      prUrl: ("https://github.com/SmadjaPaul/agent-harness/pull/" + ($n | tostring))};
    def nopr: . + {errorMessage: "Agent completed successfully but did not open a pull request."};
    '"$2"
}

# followup <dossier> <état du ticket> <linkKind|none> [commentaire] [numéro de PR]
followup() {
  jq -n --arg state "$2" --arg kind "$3" --arg comment "${4:-}" --argjson n "${5:-99}" '
    {data: {issues: {nodes: [{id: "uuid-552", identifier: "PLT-552", state: {type: $state},
      team: {states: {nodes: [{id: "st-review", name: "In Review", type: "started"},
        {id: "st-done", name: "Done", type: "completed"}]}},
      attachments: {nodes: [{url: ("https://github.com/SmadjaPaul/agent-harness/pull/" + ($n | tostring)),
        title: "feat: travail (PLT-552)", createdAt: "2026-01-01T01:10:00.000Z",
        metadata: (if $kind == "none" then {} else {linkKind: $kind} end)}]},
      comments: {nodes: (if $comment == "" then [] else [{body: $comment}] end)}}]}}}' \
    >"$1/linear-followup.json"
  printf '{"data":{"commentCreate":{"success":true},"issueUpdate":{"success":true}}}\n' \
    >"$1/linear-write.json"
}

count_bodies() {
  { grep -l -- "$2" "$1"/body.[0-9]* 2>/dev/null || true; } | wc -l | tr -d ' '
}

expect_writes() {
  local dir=$1 notes=$2 dones=$3 name=$4
  [[ "$(count_bodies "$dir" 'mutation OptioNote')" == "$notes" ]] ||
    fail "reason=unexpected_comments case=$name want=$notes"
  [[ "$(count_bodies "$dir" 'mutation OptioDone')" == "$dones" ]] ||
    fail "reason=unexpected_done case=$name want=$dones"
}

new_case() {
  setup_case "$1" linear-empty.json optio-tasks-empty.json github-pulls-empty.json
}

pr98='[h("o1"; "[PLT-552] travail"; "pr_opened") | own(98)]'

# PR verte restée ouverte : une tâche de reprise, dans le dépôt de la PR.
dir="$(new_case resume)"
harness_tasks "$dir" "$pr98"
open_pr "$dir" 98 "feat: travail (PLT-552)" false
status_of "$dir" 98 open passing
run_dispatch "$dir"
expect_rc "$dir" 0 resume-dry
expect_posts "$dir" "/api/tasks" 0 resume-dry
jq -e '.resumes[0].name == "[REPRISE agent-harness#98 cccc3333 1]"' <<<"$(actions_of "$dir")" >/dev/null ||
  fail "reason=missing_planned_resume actions=$(actions_of "$dir")"
run_dispatch "$dir" --apply
expect_rc "$dir" 0 resume
expect_output_shape "$dir" resume
expect_counter "$dir" resumed 1 resume
expect_posts "$dir" "/api/tasks" 1 resume
body="$(body_of "$dir" "/api/tasks")"
jq -e --arg repo "$HARNESS" '.repoUrl == $repo' <<<"$body" >/dev/null ||
  fail "reason=unexpected_resume_repo body=$body"
grep -Fq "la PR #98 du dépôt agent-harness (ticket PLT-552)" <<<"$body" ||
  fail "reason=missing_resume_consigne body=$body"
grep -Fq "gh pr merge 98 --squash" <<<"$body" || fail "reason=missing_resume_merge body=$body"
grep -Fq "gh pr view 98 --json" <<<"$body" || fail "reason=missing_resume_view body=$body"
for kept in "N'utilise jamais --admin" "N'ouvre aucune autre PR"; do
  grep -Fq "$kept" <<<"$body" || fail "reason=mangled_resume_consigne text=$kept"
done
grep -Eq 'IDENTIFIANT|REPO|PR #N' <<<"$body" && fail "reason=unreplaced_placeholder case=resume"
run_dispatch "$dir" --apply
expect_counter "$dir" resumed 0 resume-active
expect_posts "$dir" "/api/tasks" 1 resume-active
cases=$((cases + 1))

# PLT-639 (D-2026-12-01-01) : dans un dépôt admis sur Pi, aucune tâche LLM ne reçoit la consigne
# REPRISE qui merge, même si l'admission est retirée pour ce passage (preuve absente). La reprise
# reçoit la consigne sans merge et la clause faible risque : merge seulement d'une PR verte dont
# tous les fichiers sont dans la liste d'autorisation, avec une trace ; sinon « Merge réservé ».
pi_harness_release() {
  jq -n --arg image "ghcr.io/test/worker@sha256:$(printf '%064d' 1)" \
    --arg bundle "ghcr.io/test/bundle@sha256:$(printf '%064d' 2)" --arg admit "${2:-agent-harness}" \
    --argjson roles "${3:-[]}" '
    {owner: "SmadjaPaul", repos: [
      {name: "agent-harness", factory_profile: "harness", factory_merge: "policy", entrypoint: "README.md"},
      {name: "kube-ops", factory_profile: "harness", factory_merge: "policy", entrypoint: "AGENTS.md"}
    ], pi: {image: $image, bundles: {harness: $bundle}, admit: [$admit], roles: $roles}}' >"$1/release.json"
}
low_risk_prompt='(.prompt | contains("tu ne merges pas")) and (.prompt | contains("Exception faible risque"))
  and (.prompt | contains("docs/factory-usage-report.md")) and (.prompt | contains("docs/factory-dora.md") | not) and (.prompt | contains("docs/**") | not)
  and (.prompt | contains("README.md compris")) and (.prompt | contains("CHEMINS-") | not)
  and (.prompt | contains("gh api --paginate repos/SmadjaPaul/agent-harness/pulls/98/files"))
  and (.prompt | contains(".previous_filename")) and (.prompt | contains("ni added ni modified"))
  and (.prompt | contains("si sa description porte"))
  and (.prompt | contains("aucun check publié"))
  and (.prompt | contains("gh pr merge 98 --squash --match-head-commit"))
  and (.prompt | contains("Merge réservé à Paul : changement sensible"))
  and (.prompt | contains("gh pr merge 98 --squash --match-head-commit (tête relue)") | not)'
dir="$(new_case resume-pi-green)"
harness_tasks "$dir" "$pr98"
open_pr "$dir" 98 "feat: travail (PLT-552)" false
status_of "$dir" 98 open passing
pi_harness_release "$dir"
run_dispatch "$dir" --pi-release "$dir/release.json"
expect_rc "$dir" 0 resume-pi-green
jq -e ".resumes[0].name == \"[REPRISE agent-harness#98 cccc3333 1]\" and (.resumes[0] | $low_risk_prompt)" \
  <<<"$(actions_of "$dir")" >/dev/null ||
  fail "reason=pi_green_not_low_risk actions=$(actions_of "$dir")"
# Même PR, réservée par sa description : aucune reprise.
jq '.pullRequests[0].body = "Merge réservé à Paul : changement sensible"' "$dir/optio-prs.json" >"$dir/optio-prs.tmp"
mv "$dir/optio-prs.tmp" "$dir/optio-prs.json"
run_dispatch "$dir" --pi-release "$dir/release.json"
jq -e '.resumes == []' <<<"$(actions_of "$dir")" >/dev/null ||
  fail "reason=pi_reserved_resumed actions=$(actions_of "$dir")"
cases=$((cases + 1))
dir="$(new_case resume-pi-red)"
harness_tasks "$dir" "$pr98"
open_pr "$dir" 98 "feat: travail (PLT-552)" false
status_of "$dir" 98 open failing
pi_harness_release "$dir"
run_dispatch "$dir" --pi-release "$dir/release.json"
expect_rc "$dir" 0 resume-pi-red
jq -e ".resumes[0].name == \"[REPRISE agent-harness#98 cccc3333 1]\" and (.resumes[0] | $low_risk_prompt)" \
  <<<"$(actions_of "$dir")" >/dev/null ||
  fail "reason=pi_resume_may_merge actions=$(actions_of "$dir")"
cases=$((cases + 1))
# /retry rejoue la consigne enregistrée : une tâche de ticket Claude Code d'un dépôt admis sur Pi
# n'est jamais relancée, en essai comme en écriture (admission retirée faute de preuve), et
# son ticket est prévenu.
dir="$(setup_case pi-claude-no-retry linear-one-ticket.json optio-tasks-empty.json github-pulls-empty.json)"
write_tasks "$dir" '[task("c1"; "[PLT-900] reproduction"; "failed")
  + {repoUrl: "https://github.com/SmadjaPaul/agent-harness", agentType: "claude-code"}]'
pi_harness_release "$dir"
run_dispatch "$dir" --pi-release "$dir/release.json"
jq -e '(.retries == []) and any(.skipped[]; .reason | contains("relance refusée"))' \
  <<<"$(actions_of "$dir")" >/dev/null || fail "reason=pi_claude_retried actions=$(actions_of "$dir")"
run_dispatch "$dir" --apply --pi-release "$dir/release.json"
expect_counter "$dir" retried 0 pi-claude-no-retry
expect_posts "$dir" "/retry" 0 pi-claude-no-retry
cases=$((cases + 1))
# Dépôt principal sans merge LLM : ni revue ni relance de revue (la consigne REVUE merge).
dir="$(setup_case no-merge-main-review linear-empty.json optio-tasks-review-cap.json github-pulls-new-head.json)"
pi_harness_release "$dir" kube-ops
run_dispatch "$dir" --pi-release "$dir/release.json"
jq -e '(.reviews == []) and any(.skipped[]; .reason | contains("dépôt principal sans merge LLM"))' \
  <<<"$(actions_of "$dir")" >/dev/null || fail "reason=no_merge_main_reviewed actions=$(actions_of "$dir")"
cases=$((cases + 1))
dir="$(setup_case no-merge-main-review-retry linear-empty.json optio-tasks-empty.json github-pulls-new-head.json)"
write_tasks "$dir" '[task("w42"; "[PLT-842] travail"; "pr_opened") | with_pr(42),
  task("rv"; "[REVUE PR-42 bbbb2222]"; "failed")
  + {errorMessage: "API Error: 429 usage limit exceeded", completedAt: "2026-01-01T00:00:00.000Z"}]'
jq -n '{events: []}' >"$dir/optio-events.json"
pi_harness_release "$dir" kube-ops
run_dispatch "$dir" --pi-release "$dir/release.json"
jq -e '[.retries[] | select(.kind == "review")] == []' <<<"$(actions_of "$dir")" >/dev/null ||
  fail "reason=no_merge_main_review_retried actions=$(actions_of "$dir")"
cases=$((cases + 1))

# Checks en échec ou conflit : reprise. Checks en attente ou brouillon : rien.
for variant in "failing true 1" "pending false 1" "pending true 0"; do
  read -r checks mergeable want <<<"$variant"
  dir="$(new_case "resume-$checks-$mergeable")"
  harness_tasks "$dir" "$pr98"
  open_pr "$dir" 98 "feat: travail (PLT-552)" false
  status_of "$dir" 98 open "$checks" "$mergeable"
  run_dispatch "$dir" --apply
  expect_counter "$dir" resumed "$want" "resume-$checks-$mergeable"
done
# PLT-773 : tâche autoResume. Optio reprend seul la CI rouge et le conflit (aucune REPRISE) ;
# une PR verte garde la reprise du dispatch (PLT-639).
for variant in "failing true 0" "pending false 0" "passing true 1"; do
  read -r checks mergeable want <<<"$variant"
  dir="$(new_case "native-$checks-$mergeable")"
  harness_tasks "$dir" '[h("o1"; "[PLT-552] travail"; "pr_opened") | own(98) | .autoResume = true]'
  open_pr "$dir" 98 "feat: travail (PLT-552)" false
  status_of "$dir" 98 open "$checks" "$mergeable"
  run_dispatch "$dir" --apply
  expect_counter "$dir" resumed "$want" "native-$checks-$mergeable"
  if [ "$want" = 0 ]; then
    jq -e 'any(.skipped[]; .reason | contains("reprise native Optio"))' <<<"$(actions_of "$dir")" \
      >/dev/null || fail "reason=missing_native_skip case=native-$checks-$mergeable"
  fi
  # M3 : la REPRISE créée par le dispatch n'est jamais autoResume.
  if [ "$want" = 1 ]; then
    jq -e '.autoResume == false' <<<"$(body_of "$dir" "/api/tasks")" >/dev/null ||
      fail "reason=resume_task_is_native"
  fi
done
# Demande de changement sur tâche native : Optio reprend, aucune REPRISE.
dir="$(new_case native-changes-requested)"
harness_tasks "$dir" '[h("o1"; "[PLT-552] travail"; "pr_opened") | own(98) | .autoResume = true]'
open_pr "$dir" 98 "feat: travail (PLT-552)" false
status_of "$dir" 98 open passing true
jq '.reviewStatus = "changes_requested"' "$dir/status-98.json" >"$dir/s.tmp" && mv "$dir/s.tmp" "$dir/status-98.json"
run_dispatch "$dir" --apply
expect_counter "$dir" resumed 0 native-changes-requested
# Coupe-circuit du job vidé : une tâche autoResume déjà créée reste réservée à Optio ; aucune reprise concurrente.
dir="$(new_case native-breaker-resume)"
harness_tasks "$dir" '[h("o1"; "[PLT-552] travail"; "pr_opened") | own(98) | .autoResume = true]'
open_pr "$dir" 98 "feat: travail (PLT-552)" false
status_of "$dir" 98 open failing true
OPTIO_NATIVE_RESUME_REPOS="" run_dispatch "$dir" --apply
expect_counter "$dir" resumed 0 native-breaker-resume
jq -e 'any(.skipped[]; .reason | contains("reprise native Optio"))' <<<"$(actions_of "$dir")" \
  >/dev/null || fail "reason=missing_native_owner_after_breaker"
# Dépôt non natif (tâche sans autoResume) : la REPRISE sur CI rouge est conservée (cas resume-failing-true).
cases=$((cases + 1))
dir="$(new_case resume-draft)"
harness_tasks "$dir" "$pr98"
open_pr "$dir" 98 "feat: travail (PLT-552)" true
run_dispatch "$dir" --apply
expect_counter "$dir" resumed 0 resume-draft
dir="$(new_case resume-ticket-running)"
harness_tasks "$dir" "$pr98 + [h(\"o2\"; \"[PLT-552] travail\"; \"running\")]"
open_pr "$dir" 98 "feat: travail (PLT-552)" false
run_dispatch "$dir" --apply
expect_counter "$dir" resumed 0 resume-ticket-running
dir="$(new_case resume-no-place)"
harness_tasks "$dir" "$pr98"
open_pr "$dir" 98 "feat: travail (PLT-552)" false
status_of "$dir" 98 open passing
run_dispatch "$dir" --apply --slots 0
expect_counter "$dir" resumed 0 resume-no-place
cases=$((cases + 1))

# Une reprise terminée sur la même tête : PR laissée ouverte, signalée une fois.
tried="$pr98 + [h(\"p1\"; \"[REPRISE agent-harness#98 cccc3333 1]\"; \"cancelled\")]"
dir="$(new_case resume-same-head)"
harness_tasks "$dir" "$tried"
open_pr "$dir" 98 "feat: travail (PLT-552)" false
followup "$dir" started closes
run_dispatch "$dir" --apply
expect_rc "$dir" 0 resume-same-head
expect_counter "$dir" resumed 0 resume-same-head
expect_counter "$dir" notices 1 resume-same-head
expect_writes "$dir" 1 0 resume-same-head
dir="$(new_case resume-noticed)"
harness_tasks "$dir" "$tried"
open_pr "$dir" 98 "feat: travail (PLT-552)" false
followup "$dir" started closes "optio-dispatch, blocage agent-harness#98 cccc3333 : déjà dit"
run_dispatch "$dir" --apply
expect_counter "$dir" notices 0 resume-noticed
expect_writes "$dir" 0 0 resume-noticed
cases=$((cases + 1))

# Nouvelle tête : deuxième reprise ; trois reprises : plafond.
dir="$(new_case resume-new-head)"
harness_tasks "$dir" "$pr98 + [h(\"p1\"; \"[REPRISE agent-harness#98 aaaa1111 1]\"; \"cancelled\")]"
open_pr "$dir" 98 "feat: travail (PLT-552)" false
status_of "$dir" 98 open passing
run_dispatch "$dir" --apply
jq -e '.resumes[0].name == "[REPRISE agent-harness#98 cccc3333 2]"' <<<"$(actions_of "$dir")" >/dev/null ||
  fail "reason=missing_second_resume actions=$(actions_of "$dir")"
dir="$(new_case resume-ceiling)"
harness_tasks "$dir" "$pr98 + [range(1; 4) as \$k
  | h(\"p\\(\$k)\"; \"[REPRISE agent-harness#98 aaaa111\\(\$k) \\(\$k)]\"; \"cancelled\")]"
open_pr "$dir" 98 "feat: travail (PLT-552)" false
followup "$dir" started closes
run_dispatch "$dir" --apply
expect_counter "$dir" resumed 0 resume-ceiling
expect_counter "$dir" notices 1 resume-ceiling
jq -e 'any(.skipped[]; .reason | test("plafond"))' <<<"$(actions_of "$dir")" >/dev/null ||
  fail "reason=missing_resume_ceiling actions=$(actions_of "$dir")"
# Reprise terminée sans PR : elle quitte la file des interventions.
dir="$(new_case resume-done)"
harness_tasks "$dir" '[h("p1"; "[REPRISE agent-harness#98 cccc3333 1]"; "needs_attention") | nopr]'
run_dispatch "$dir" --apply
expect_counter "$dir" cancelled 1 resume-done
cases=$((cases + 1))

# PR non enregistrée par la tâche : reconnue par le ticket et la date.
for variant in "inside 2026-01-01T01:30:00.000Z 1" "outside 2026-01-01T00:00:00.000Z 0"; do
  read -r label end want <<<"$variant"
  dir="$(new_case "resume-title-$label")"
  harness_tasks "$dir" "[h(\"o1\"; \"[PLT-552] travail\"; \"needs_attention\") | nopr
    | .createdAt = \"2026-01-01T00:00:00.000Z\" | .completedAt = \"$end\"]"
  open_pr "$dir" 98 "[PLT-552] travail" false
  status_of "$dir" 98 open passing
  run_dispatch "$dir" --apply
  expect_counter "$dir" resumed "$want" "resume-title-$label"
done
cases=$((cases + 1))

# Consigne REPRISE absente : aucune reprise, erreur comptée.
dir="$(new_case resume-no-consigne)"
harness_tasks "$dir" "$pr98"
open_pr "$dir" 98 "feat: travail (PLT-552)" false
status_of "$dir" 98 open passing
sed 's/^Consigne REPRISE :$/Consigne ABSENTE :/' "$intake" >"$dir/intake-old.md"
run_dispatch "$dir" --apply --instructions "$dir/intake-old.md"
expect_rc "$dir" 1 resume-no-consigne
expect_posts "$dir" "/api/tasks" 0 resume-no-consigne
cases=$((cases + 1))

# PR mergée, aucune PR détectée : preuve puis annulation ; le triage seul clôt (PLT-533).
merged_task='[h("m1"; "[PLT-552] travail"; "needs_attention") | nopr]'
merged_case() {
  local d
  d="$(new_case "$1")"
  harness_tasks "$d" "$merged_task"
  followup "$d" "$2" "$3"
  status_of "$d" 99 "${4:-merged}" passing
  printf '%s' "$d"
}
dir="$(merged_case closure started closes)"
run_dispatch "$dir"
expect_writes "$dir" 0 0 closure-dry
expect_posts "$dir" "/cancel" 0 closure-dry
jq -e '(.closures | length) == 1 and (.closures[0] | has("done") | not)' <<<"$(actions_of "$dir")" >/dev/null ||
  fail "reason=missing_planned_closure actions=$(actions_of "$dir") err=$(tr '\n' ' ' <"$dir/err")"
run_dispatch "$dir" --apply
expect_rc "$dir" 0 closure
expect_counter "$dir" closed 1 closure
# Le lien « closes » de Linear ne suffit pas : aucune clôture par le dispatch.
expect_writes "$dir" 1 0 closure
expect_posts "$dir" "/cancel" 1 closure
grep -l 'mutation OptioNote' "$dir"/body.[0-9]* | xargs grep -Fq 'le triage relit la PR' ||
  fail "reason=missing_triage_handoff case=closure"
grep -l 'mutation OptioNote' "$dir"/body.[0-9]* | xargs grep -Fq 'agent-harness/pull/99 est mergée' ||
  fail "reason=missing_proof case=closure"
# Les écritures Linear précèdent l'annulation.
[[ "$(grep -nE '/m1/cancel' "$dir/calls.log" | cut -d: -f1)" -gt \
  "$(grep -n 'api.linear.app' "$dir/calls.log" | tail -n 1 | cut -d: -f1)" ]] ||
  fail "reason=cancel_before_linear case=closure"
cases=$((cases + 1))

# Même ticket, passage suivant du triage : GitHub lie la PR à la tâche annulée, le ticket est clos (PLT-533).
PYTHONDONTWRITEBYTECODE=1 python3 - "$repo_root/tests/harness/optio-triage-test.py" "$dir/linear-followup.json" \
  "$(grep -l 'mutation OptioNote' "$dir"/body.[0-9]*)" <<'PY' || fail "reason=triage_after_dispatch case=closure"
import importlib.util, json, sys, unittest

spec = importlib.util.spec_from_file_location("triage_test", sys.argv[1])
t = importlib.util.module_from_spec(spec)
spec.loader.exec_module(t)


class AfterDispatch(t.TriageTest):
    def runTest(self):
        found = json.load(open(sys.argv[2]))["data"]["issues"]["nodes"][0]
        note = json.load(open(sys.argv[3]))["variables"]
        self.assertEqual("uuid-552", note["issueId"])
        ticket = t.issue("PLT-552", state="started", labels=["wip:optio"], attachments=found["attachments"],
                         comments={"nodes": [{"body": note["body"], "createdAt": t.OLD}]})
        head = {"sha": "cccc3333dddd", "ref": "optio/task-m1", "repo": {"full_name": "SmadjaPaul/agent-harness"}}
        world = t.World([ticket], prs={"99": "merged"}, head=head["sha"],
                        tasks=[{"id": "m1", "title": "[PLT-552] travail", "state": "cancelled"}],
                        github={"99": {"body": "Fixes PLT-552", "head": head,
                                       "user": {"login": "homelab-optio-factory[bot]"}}})
        self.assertEqual(0, self.run_pass(world))
        self.assertEqual(["commentCreate", "issueUpdate"], self.names(world))
        self.assertEqual("PLT-done", world.writes[-1][1]["input"]["stateId"])


sys.exit(not unittest.TextTestRunner().run(AfterDispatch()).wasSuccessful())
PY
cases=$((cases + 1))

dir="$(merged_case closure-part-of started contributes)"
run_dispatch "$dir" --apply
expect_writes "$dir" 1 0 closure-part-of
expect_posts "$dir" "/cancel" 1 closure-part-of
# La lecture de suivi croise elle aussi équipe et numéro.
followup_body="$(grep -l 'query OptioFollowUp' "$dir"/body.[0-9]* | head -n 1)"
jq -e '.variables.filter == {"or": [{"and": [{team: {key: {eq: "PLT"}}}, {number: {in: [552]}}]}]}' \
  "$followup_body" >/dev/null || fail "reason=followup_filter_not_and body=$(cat "$followup_body")"
# Une ligne « Fixes » lisible ne change rien : le dispatch ne relit pas la PR et ne clôt pas.
dir="$(merged_case closure-body-fixes started none)"
jq -n '{body: "Fixes PLT-552"}' >"$dir/github-pr.json"
add_route "$dir" "api.github.com/repos/SmadjaPaul/agent-harness/pulls/99" github-pr.json
run_dispatch "$dir" --apply
expect_rc "$dir" 0 closure-body-fixes
expect_writes "$dir" 1 0 closure-body-fixes
grep -q "repos/SmadjaPaul/agent-harness/pulls/99" "$dir/calls.log" &&
  fail "reason=unexpected_pr_read case=closure-body-fixes"
dir="$(merged_case closure-finished completed closes)"
run_dispatch "$dir" --apply
expect_writes "$dir" 0 0 closure-finished
expect_posts "$dir" "/cancel" 1 closure-finished
cases=$((cases + 1))

# PR encore ouverte, PR antérieure à la tâche ou Linear en échec : la tâche reste.
dir="$(merged_case closure-open started closes open)"
run_dispatch "$dir" --apply
expect_writes "$dir" 0 0 closure-open
expect_posts "$dir" "/cancel" 0 closure-open
dir="$(merged_case closure-old started closes)"
harness_tasks "$dir" "$merged_task | .[0].createdAt = \"2026-02-01T00:00:00.000Z\""
run_dispatch "$dir" --apply
expect_posts "$dir" "/cancel" 0 closure-old
dir="$(merged_case closure-write-error started closes)"
printf '{"errors":[{"message":"no"}]}\n' >"$dir/linear-write.json"
run_dispatch "$dir" --apply
expect_rc "$dir" 1 closure-write-error
expect_counter "$dir" closed 0 closure-write-error
expect_posts "$dir" "/cancel" 0 closure-write-error
dir="$(merged_case closure-read-error started closes)"
set_repo_ticket="$(cat "$fixture_dir/linear-one-ticket.json")"
printf '%s\n' "$set_repo_ticket" >"$dir/linear.json"
printf '{"errors":[{"message":"no"}]}\n' >"$dir/linear-followup.json"
run_dispatch "$dir" --apply
expect_rc "$dir" 1 closure-read-error
expect_counter "$dir" created 1 closure-read-error
expect_posts "$dir" "/cancel" 0 closure-read-error
cases=$((cases + 1))

# Panne de pod : reprise différée, plafonnée, signalée au plafond.
pod='[h("k1"; "[PLT-552] travail"; "failed") + {errorMessage: "Pod needs recovery; its persistent workspace is retained"}]'
for variant in "old 0 1 0" "recent 0 0 0" "wait-timeout 5 1 0" "ceiling 6 0 1"; do
  read -r label events want noted <<<"$variant"
  dir="$(new_case "pod-$label")"
  harness_tasks "$dir" "$pod"
  case "$label" in
    recent) harness_tasks "$dir" "$pod | .[0].completedAt = (now - 600 | floor | todate)" ;;
    wait-timeout) harness_tasks "$dir" "$pod | .[0].errorMessage = \"Timed out waiting for pod abc\"" ;;
  esac
  history "$dir" "$events"
  followup "$dir" started closes
  run_dispatch "$dir" --apply
  expect_rc "$dir" 0 "pod-$label"
  expect_counter "$dir" retried "$want" "pod-$label"
  expect_counter "$dir" notices "$noted" "pod-$label"
done
# La revue de kube-ops arrêtée par une panne de pod est reprise elle aussi.
dir="$(setup_case pod-review linear-empty.json optio-tasks-empty.json github-pulls-new-head.json)"
write_tasks "$dir" "$failed_review | .[1].errorMessage = \"Timed out waiting for pod abc\""
run_dispatch "$dir" --apply
expect_counter "$dir" retried 1 pod-review
# Une tâche en échec avec une PR ouverte : la PR est reprise, pas la tâche.
dir="$(new_case pod-with-pr)"
harness_tasks "$dir" "$pod"
open_pr "$dir" 98 "[PLT-552] travail" false
status_of "$dir" 98 open passing
run_dispatch "$dir" --apply
expect_counter "$dir" retried 0 pod-with-pr
expect_counter "$dir" resumed 1 pod-with-pr
cases=$((cases + 1))

# La liste d'Optio fait foi pour kube-ops : aucun appel à l'API GitHub.
dir="$(setup_case optio-pulls linear-one-ticket.json optio-tasks-empty.json github-pulls-empty.json)"
write_tasks "$dir" '[task("w42"; "[PLT-842] travail"; "pr_opened") | with_pr(42)]'
jq -n --arg repo "$KUBE" '{pullRequests: [{number: 42, title: "t", draft: false,
  url: ($repo + "/pull/42"), headSha: "bbbb2222ffff", createdAt: "2026-01-01T00:00:00Z",
  repo: {repoUrl: $repo}}]}' >"$dir/optio-prs.json"
run_dispatch "$dir" --no-instructions --apply
expect_rc "$dir" 0 optio-pulls
expect_counter "$dir" reviews 1 optio-pulls
expect_counter "$dir" created 1 optio-pulls
grep -q "api.github.com" "$dir/calls.log" &&
  fail "reason=anonymous_github_call calls=$(tr '\n' ' ' <"$dir/calls.log")"
# Liste d'Optio illisible : repli sur GitHub, erreur comptée.
printf '500\n' >"$dir/optio-prs.json.status"
rm -f "$dir/state-tasks.json"
run_dispatch "$dir"
expect_rc "$dir" 1 optio-pulls-error
grep -q "api.github.com/repos/smadjapaul/kube-ops/pulls" "$dir/calls.log" ||
  fail "reason=missing_github_fallback"
cases=$((cases + 1))

# jq 1.6 : reprise et clôture, même décision.
dir="$(merged_case jq16-closure started closes)"
cp "$jq16_bin/jq" "$dir/bin/jq"
run_dispatch "$dir" --apply
expect_rc "$dir" 0 jq16-closure
expect_counter "$dir" closed 1 jq16-closure
cases=$((cases + 1))

# --- 21. PLT-573 : le dépôt website refuse le merge par un agent -------------
gate_case_begin "21. PLT-573 : le dépôt website refuse le merge par un agent"

WEBSITE="https://github.com/smadjapaul/website"

# Le dépôt website fait partie des dépôts configurés dans Optio.
website_repos() {
  jq --arg w "$WEBSITE" '.repos += [{id: "repo-4", repoUrl: $w, fullName: "smadjapaul/website"}]' \
    "$1/optio-repos.json" >"$1/optio-repos.tmp"
  mv "$1/optio-repos.tmp" "$1/optio-repos.json"
}

# Travaux du dépôt website : une tâche de ticket et sa PR.
website_tasks() {
  jq -n --arg website "$WEBSITE" '
    def task($id; $title; $state): {id: $id, title: $title, state: $state,
      repoUrl: $website, prUrl: "", prNumber: null, prChecksStatus: "", retryCount: 0,
      createdAt: "2026-01-01T01:00:00.000Z", completedAt: "2026-01-01T01:30:00.000Z"};
    def own($n): . + {prNumber: $n,
      prUrl: ("https://github.com/smadjapaul/website/pull/" + ($n | tostring))};
    '"$2" >"$1/optio-tasks.json"
}

# PR ouverte du dépôt website, dans la liste d'Optio.
open_website_pr() {
  jq --arg repo "$WEBSITE" --argjson n "$2" --arg title "$3" --argjson draft "$4" \
    '.pullRequests += [{number: $n, title: $title, draft: $draft,
       url: ("https://github.com/SmadjaPaul/website/pull/" + ($n | tostring)),
       headSha: "cccc3333dddd", createdAt: "2026-01-01T01:10:00Z",
       repo: {repoUrl: $repo}}]' "$1/optio-prs.json" >"$1/optio-prs.tmp"
  mv "$1/optio-prs.tmp" "$1/optio-prs.json"
}

# État d'une PR du dépôt website : la route qui le sert passe devant les autres.
website_status() {
  jq -n --arg state "$3" --arg checks "$4" --argjson mergeable "${5:-true}" \
    '{prState: $state, checksStatus: $checks, mergeable: $mergeable, headSha: "cccc3333dddd"}' \
    >"$1/status-website-$2.json"
  add_route "$1" "website%2Fpull%2F$2" "status-website-$2.json"
}

# Un ticket du dépôt website : la consigne ouvre la PR, la rend verte et ne
# merge pas.
dir="$(setup_case website-ticket linear-one-ticket.json optio-tasks-empty.json github-pulls-empty.json)"
set_repo "$dir" website
website_repos "$dir"
run_dispatch "$dir" --apply
expect_rc "$dir" 0 website-ticket
expect_counter "$dir" created 1 website-ticket
expect_counter "$dir" errors 0 website-ticket
body="$(body_of "$dir" "/api/tasks")"
jq -e --arg repo "$WEBSITE" '.repoUrl == $repo' <<<"$body" >/dev/null ||
  fail "reason=unexpected_repo_url case=website-ticket body=$body"
grep -Fq "tu ne merges pas" <<<"$body" ||
  fail "reason=missing_no_merge_consigne case=website-ticket"
grep -Fq "gh pr merge" <<<"$body" &&
  fail "reason=merge_consigne case=website-ticket"
cases=$((cases + 1))

# Une PR verte du dépôt website n'est pas reprise : le ticket attend le merge
# d'un humain, et un seul commentaire le dit.
dir="$(new_case website-green)"
website_tasks "$dir" '[task("w98"; "[PLT-552] travail"; "pr_opened") | own(98)]'
open_website_pr "$dir" 98 "feat: travail (PLT-552)" false
website_status "$dir" 98 open passing
followup "$dir" started none
run_dispatch "$dir" --apply
expect_rc "$dir" 0 website-green
expect_counter "$dir" resumed 0 website-green
expect_counter "$dir" notices 1 website-green
expect_posts "$dir" "/api/tasks" 0 website-green
expect_writes "$dir" 1 0 website-green
grep -l 'mutation OptioNote' "$dir"/body.[0-9]* | xargs grep -Fq "PR prête, merge attendu" ||
  fail "reason=missing_ready_comment case=website-green"
grep -l 'mutation OptioNote' "$dir"/body.[0-9]* | xargs grep -Fq "website/pull/98" ||
  fail "reason=missing_ready_link case=website-green"
# Le passage en essai dit pourquoi la PR n'est pas reprise.
jq -e 'any(.skipped[]; .reason | test("merge attend Paul ou le script de merge"))' <<<"$(actions_of "$dir")" >/dev/null ||
  fail "reason=missing_ready_skip case=website-green actions=$(actions_of "$dir")"
cases=$((cases + 1))

# Le commentaire n'est écrit qu'une fois : le passage suivant se tait.
dir="$(new_case website-green-once)"
website_tasks "$dir" '[task("w98"; "[PLT-552] travail"; "pr_opened") | own(98)]'
open_website_pr "$dir" 98 "feat: travail (PLT-552)" false
website_status "$dir" 98 open passing
followup "$dir" started none "optio-dispatch, PR prête, merge attendu : website#98"
run_dispatch "$dir" --apply
expect_rc "$dir" 0 website-green-once
expect_counter "$dir" notices 0 website-green-once
expect_writes "$dir" 0 0 website-green-once
cases=$((cases + 1))

# CI en échec : une reprise, dont la consigne ne merge pas.
dir="$(new_case website-red)"
website_tasks "$dir" '[task("w98"; "[PLT-552] travail"; "pr_opened") | own(98)]'
open_website_pr "$dir" 98 "feat: travail (PLT-552)" false
website_status "$dir" 98 open failing
followup "$dir" started none
run_dispatch "$dir" --apply
expect_rc "$dir" 0 website-red
expect_counter "$dir" resumed 1 website-red
expect_counter "$dir" notices 0 website-red
body="$(body_of "$dir" "/api/tasks")"
grep -Fq "tu ne merges pas" <<<"$body" ||
  fail "reason=missing_no_merge_resume case=website-red"
grep -Fq "gh pr merge" <<<"$body" &&
  fail "reason=merge_consigne case=website-red"
cases=$((cases + 1))

# Conflit : une reprise, elle aussi sans merge.
dir="$(new_case website-conflict)"
website_tasks "$dir" '[task("w98"; "[PLT-552] travail"; "pr_opened") | own(98)]'
open_website_pr "$dir" 98 "feat: travail (PLT-552)" false
website_status "$dir" 98 open passing false
followup "$dir" started none
run_dispatch "$dir" --apply
expect_rc "$dir" 0 website-conflict
expect_counter "$dir" resumed 1 website-conflict
expect_counter "$dir" notices 0 website-conflict
cases=$((cases + 1))

# Consigne sans merge absente : aucune tâche, aucune reprise, erreur comptée.
dir="$(setup_case website-no-consigne linear-one-ticket.json optio-tasks-empty.json github-pulls-empty.json)"
set_repo "$dir" website
website_repos "$dir"
sed 's/^Consigne SANS-MERGE :$/Consigne ABSENTE :/' "$intake" >"$dir/intake-old.md"
run_dispatch "$dir" --apply --instructions "$dir/intake-old.md"
expect_rc "$dir" 1 website-no-consigne
expect_posts "$dir" "/api/tasks" 0 website-no-consigne
cases=$((cases + 1))

# Consigne de reprise sans merge absente : la reprise est écartée.
dir="$(new_case website-no-resume-consigne)"
website_tasks "$dir" '[task("w98"; "[PLT-552] travail"; "pr_opened") | own(98)]'
open_website_pr "$dir" 98 "feat: travail (PLT-552)" false
website_status "$dir" 98 open failing
followup "$dir" started none
sed 's/^Consigne REPRISE-SANS-MERGE :$/Consigne ABSENTE :/' "$intake" >"$dir/intake-old.md"
run_dispatch "$dir" --apply --instructions "$dir/intake-old.md"
expect_rc "$dir" 1 website-no-resume-consigne
expect_posts "$dir" "/api/tasks" 0 website-no-resume-consigne
cases=$((cases + 1))

# --- 19b. PLT-542 : le rejet d'un ticket est visible dans Linear --------------
gate_case_begin "19b. PLT-542 : le rejet d'un ticket est visible dans Linear"

# reject_case <nom> <description> [commentaire déjà posé] : un ticket kube-ops
# dont la description est donnée ; la fixture de base sert les écritures Linear.
reject_case() {
  local d
  d="$(setup_case "$1" linear-one-ticket.json optio-tasks-empty.json github-pulls-empty.json)"
  jq --arg desc "$2" --arg c "${3:-}" \
    '.data.issues.nodes[0].id = "uuid-900"
     | .data.issues.nodes[0].description = $desc
     | .data.issues.nodes[0].comments = {nodes: (if $c == "" then [] else [{body: $c}] end)}' \
    "$d/linear.json" >"$d/linear.tmp"
  mv "$d/linear.tmp" "$d/linear.json"
  printf '{"data":{"commentCreate":{"success":true}}}\n' >"$d/linear-write.json"
  printf '%s' "$d"
}

# Corps de la première écriture de commentaire Linear.
note_of() {
  grep -l 'mutation OptioNote' "$1"/body.[0-9]* | head -n 1 | xargs cat
}

# La description demande un apply sur le serveur. Essai : rien n'est écrit, le commentaire
# est seulement prévu. Exécution : un commentaire, avec la règle et le terme, sans extrait.
apply_desc=$'Lancer tofu apply sur Proxmox avec hote.tf.\n\nDépôt: kube-ops\n'
marker='optio-dispatch, écarté : zone interdite (apply Proxmox ou Talos)'
dir="$(reject_case reject-apply "$apply_desc")"
run_dispatch "$dir"
expect_rc "$dir" 0 reject-apply-dry
expect_writes "$dir" 0 0 reject-apply-dry
jq -e '.tasks == [] and (.notices | length) == 1
  and (.notices[0].body | contains("zone interdite (apply Proxmox ou Talos)"))' \
  <<<"$(actions_of "$dir")" >/dev/null ||
  fail "reason=missing_planned_rejection actions=$(actions_of "$dir")"
run_dispatch "$dir" --apply
expect_rc "$dir" 0 reject-apply
expect_counter "$dir" notices 1 reject-apply
expect_counter "$dir" created 0 reject-apply
expect_writes "$dir" 1 0 reject-apply
note="$(note_of "$dir")"
grep -Fq "$marker" <<<"$note" || fail "reason=missing_rejection_marker case=reject-apply"
grep -Fq "hote.tf" <<<"$note" && fail "reason=ticket_content_in_comment case=reject-apply"
jq -e '.variables.issueId == "uuid-900"' <<<"$note" >/dev/null ||
  fail "reason=wrong_issue case=reject-apply"
cases=$((cases + 1))

# Idempotence : le marqueur déjà posé empêche tout nouveau commentaire.
dir="$(reject_case reject-once "$apply_desc" "$marker. déjà dit")"
run_dispatch "$dir" --apply
expect_rc "$dir" 0 reject-once
expect_counter "$dir" notices 0 reject-once
expect_writes "$dir" 0 0 reject-once
jq -e '.notices == []' <<<"$(actions_of "$dir")" >/dev/null ||
  fail "reason=rejection_replanned actions=$(actions_of "$dir")"
cases=$((cases + 1))

# Un autre motif n'est pas couvert par un ancien marqueur.
dir="$(reject_case reject-other "$apply_desc" \
  'optio-dispatch, écarté : zone interdite (des secrets). déjà dit')"
run_dispatch "$dir" --apply
expect_counter "$dir" notices 1 reject-other
cases=$((cases + 1))

# Dépôt non admis dans Optio : commentaire avec le nom du dépôt.
dir="$(reject_case reject-repo $'Un changement.\n\nDépôt: website\n')"
run_dispatch "$dir" --apply
expect_counter "$dir" notices 1 reject-repo
grep -Fq "dépôt non admis (website)" <<<"$(note_of "$dir")" ||
  fail "reason=missing_repo_rule case=reject-repo"
cases=$((cases + 1))

# Un ticket assigné ne reçoit aucun commentaire de rejet.
dir="$(reject_case reject-assigned $'Ajouter une garde de secrets.\n\nDépôt: kube-ops\n')"
jq '.data.issues.nodes[0].assignee = {id: "u1", name: "Paul"}' "$dir/linear.json" >"$dir/linear.tmp"
mv "$dir/linear.tmp" "$dir/linear.json"
run_dispatch "$dir" --apply
expect_counter "$dir" notices 0 reject-assigned
expect_writes "$dir" 0 0 reject-assigned
cases=$((cases + 1))

# --- 22. PLT-603 : budget par tâche --------------------------------------------
gate_case_begin "22. PLT-603 : budget par tâche"

MAX_TURNS='Agent reported an error result (error_max_turns)'
turns_first='[task("m1"; "[PLT-552] travail"; "failed") + {errorMessage: "'"$MAX_TURNS"'",
  completedAt: "2026-01-01T01:30:00.000Z"}]'
turns_task='[task("m1"; "[PLT-552] travail"; "failed") + {errorMessage: "'"$MAX_TURNS"'",
  completedAt: "2026-01-01T01:30:00.000Z", retryCount: 1}]'

# Natif d'abord (D-2026-12-17-01) : le premier budget épuisé est relancé une fois.
dir="$(new_case turns-first)"
write_tasks "$dir" "$turns_first"
followup "$dir" started none
run_dispatch "$dir" --apply
expect_rc "$dir" 0 turns-first
expect_counter "$dir" retried 1 turns-first
cases=$((cases + 1))

# Tâche déjà relancée une fois et arrêtée par le budget : plus de relance, un seul commentaire.
dir="$(new_case turns-ticket)"
write_tasks "$dir" "$turns_task"
followup "$dir" started none
run_dispatch "$dir" --apply
expect_rc "$dir" 0 turns-ticket
expect_counter "$dir" retried 0 turns-ticket
expect_posts "$dir" "/retry" 0 turns-ticket
expect_counter "$dir" notices 1 turns-ticket
grep -Fq "épuisé deux fois" <<<"$(note_of "$dir")" || fail "reason=missing_turns_note"
jq -e 'any(.skipped[]; .reason | test("error_max_turns"))' <<<"$(actions_of "$dir")" >/dev/null ||
  fail "reason=missing_turns_skip actions=$(actions_of "$dir")"
dir="$(new_case turns-noticed)"
write_tasks "$dir" "$turns_task"
followup "$dir" started none "optio-dispatch, blocage PLT-552 m1 : déjà dit"
run_dispatch "$dir" --apply
expect_counter "$dir" retried 0 turns-noticed
expect_counter "$dir" notices 0 turns-noticed
cases=$((cases + 1))

# Une reprise de PR arrêtée par le budget n'est pas recréée sur la même tête.
dir="$(new_case turns-resume)"
harness_tasks "$dir" "$pr98 + [h(\"p1\"; \"[REPRISE agent-harness#98 cccc3333 1]\"; \"failed\")
  + {errorMessage: \"$MAX_TURNS\"}]"
open_pr "$dir" 98 "feat: travail (PLT-552)" false
followup "$dir" started closes
run_dispatch "$dir" --apply
expect_counter "$dir" resumed 0 turns-resume
expect_posts "$dir" "/api/tasks" 0 turns-resume
expect_counter "$dir" notices 1 turns-resume
cases=$((cases + 1))

# PR d'un autre dépôt laissée en brouillon : ni reprise ni silence.
dir="$(new_case draft-other-repo)"
harness_tasks "$dir" "$pr98"
open_pr "$dir" 98 "feat: travail (PLT-552)" true
followup "$dir" started closes
run_dispatch "$dir" --apply
expect_counter "$dir" resumed 0 draft-other-repo
expect_counter "$dir" notices 1 draft-other-repo
grep -Fq "PR en brouillon" <<<"$(note_of "$dir")" || fail "reason=missing_draft_note"
cases=$((cases + 1))

# PR kube-ops en brouillon, checks verts : aucune revue ; ticket prévenu une fois
# quand la tâche est finie, silence tant qu'elle travaille ou après une revue.
main_pr='task("d1"; "[PLT-552] travail"; "pr_opened") + {prNumber: 42,
  prUrl: "https://github.com/SmadjaPaul/kube-ops/pull/42", prChecksStatus: "passing"}'
draft_case() {
  local d
  d="$(new_case "$1")"
  write_tasks "$d" "$2"
  jq '.[0].draft = true' "$fixture_dir/github-pulls-old-head.json" >"$d/github-pulls.json"
  followup "$d" started none
  printf '%s' "$d"
}
dir="$(draft_case draft-idle "[$main_pr]")"
run_dispatch "$dir" --apply
expect_rc "$dir" 0 draft-idle
expect_counter "$dir" reviews 0 draft-idle
expect_counter "$dir" notices 1 draft-idle
grep -Fq "PR laissée en brouillon" <<<"$(note_of "$dir")" || fail "reason=missing_main_draft_note"
dir="$(draft_case draft-running "[$main_pr + {state: \"running\"}]")"
run_dispatch "$dir" --apply
expect_counter "$dir" reviews 0 draft-running
expect_counter "$dir" notices 0 draft-running
dir="$(draft_case draft-reviewed "[$main_pr, task(\"r1\"; \"[REVUE PR-42 aaaa1111]\"; \"completed\")]")"
run_dispatch "$dir" --apply
expect_counter "$dir" reviews 0 draft-reviewed
expect_counter "$dir" notices 0 draft-reviewed
cases=$((cases + 1))

# D-2026-11-30-05 : les consignes qui peuvent merger réservent le merge à Paul ; la
# consigne de code ouvre la PR sur un chemin réservé et la laisse en brouillon.
for case_ in '/puis :/,/ouvre pas de PR\./|ouvre la PR. Son merge est réservé à Paul' \
  '/puis :/,/ouvre pas de PR\./|la PR reste en brouillon à la fin, sans gh pr ready' \
  '/^ *Consigne REVUE :/,/^ *>>>/|changes an agent guard rail' \
  '/^ *Consigne REVUE :/,/^ *>>>/|carries a MANDAT' \
  '/^ *Consigne REVUE :/,/^ *>>>/|its merge is reserved for Paul, whatever the checks say: never merge it' \
  '/^ *Consigne CORRECTION :/,/^ *>>>/|never run gh pr ready or gh pr merge' \
  '/^Consigne AUTRE-DEPOT :/,/^>>>/|un garde-fou d'"'"'agent ou un MANDAT' \
  '/^Consigne REPRISE :/,/^>>>/|un garde-fou d'"'"'agent ou un MANDAT'; do
  text="$(sed -n "${case_%%|*}p" "$intake" | tr '\n' ' ' | tr -s ' ')"
  grep -Fq "${case_#*|}" <<<"$text" || fail "reason=missing_owner_merge_consigne passage=${case_%%|*}"
done
cases=$((cases + 1))

# Aucune phrase de la consigne de code ne demande « gh pr ready » sans l'exception réservée.
ready_sentences="$(awk '/puis :$/ && !seen { on = 1; seen = 1 } on { print } on && /ouvre pas de PR\./ { exit }' "$intake" |
  tr '\n' ' ' | tr -s ' ' |
  sed 's/\. /.\n/g' | grep -F 'gh pr ready' | grep -vF 'sans gh pr ready' || true)"
[[ -n "$ready_sentences" ]] || fail "reason=ready_sentence_not_found"
if grep -vF 'sauf chemin réservé' <<<"$ready_sentences" >&2; then
  fail "reason=ready_without_reserved_exception"
fi
cases=$((cases + 1))

# Chaque consigne de code porte le budget, la PR brouillon et la limite de sous-agents.
for passage in '/puis :/,/ouvre pas de PR\./' '/^Consigne AUTRE-DEPOT :/,/^>>>/' '/^Consigne SANS-MERGE :/,/^>>>/'; do
  text="$(sed -n "${passage}p" "$intake" | tr '\n' ' ' | tr -s ' ')"
  for wanted in "400 requêtes au modèle au plus" "gh pr create --draft" "gh pr ready" "Sous-agents : 2 au plus"; do
    grep -Fq "$wanted" <<<"$text" || fail "reason=missing_budget_consigne passage=$passage text=$wanted"
  done
  grep -Fq 'pr_scope_preflight && git push' <<<"$text" || fail "reason=missing_preflight_push passage=$passage"
  grep -Fq 'pr_scope_preflight && gh pr create --draft' <<<"$text" || fail "reason=missing_preflight_create passage=$passage"
  grep -Fq 'Au-dessus de 400 lignes ou 15 fichiers, le préflight avertit' <<<"$text" || fail "reason=missing_preflight_limits passage=$passage"
  grep -Fq 'Taille justifiée : <explication>' <<<"$text" || fail "reason=missing_preflight_justification passage=$passage"
  grep -Fq 'Au-dessus de 1500 lignes ou 50 fichiers, ou de 4500 lignes exclues (PR_SCOPE=FAIL), ne lance pas l' <<<"$text" || fail "reason=missing_preflight_hard_cap passage=$passage"
  if grep -Fq 'Dès le premier commit' <<<"$text"; then
    fail "reason=contradictory_first_commit_instruction passage=$passage"
  fi
done
cases=$((cases + 1))

# --- 19 bis. vérification RUNTIME (PLT-580) ------------------------------------
gate_case_begin "19 bis. vérification RUNTIME (PLT-580)"

PR2100="https://github.com/SmadjaPaul/kube-ops/pull/2100"
RESTE="optio-triage [abc] (J3|2|started|) merge à vérifier $PR2100 : PR mergée (tête 1234abcd). Reste : preuve RUNTIME du critère de fin (la PR est « Part of »). Ticket remis en Todo pour jugement."

# verify_issue <dossier> <labels JSON> <commentaires du ticket>...
verify_issue() {
  local dir=$1 labels=$2
  shift 2
  printf '%s\n' "$@" | jq -R . | jq -s --argjson labels "$labels" '
    {data: {issues: {nodes: [{id: "uuid-560", identifier: "PLT-560",
      title: "KEDA : première requête à froid et RAM libérée",
      description: "Dépôt: kube-ops\n\nCritère de fin : preuve RUNTIME.",
      url: "https://linear.app/boule/issue/PLT-560",
      team: {states: {nodes: [{id: "st-todo", name: "Todo", type: "unstarted"},
                              {id: "st-done", name: "Done", type: "completed"}]},
             labels: {nodes: [{id: "lab-op", name: "Needs-operator"}]}},
      labels: {nodes: ($labels | map({name: .}))}, assignee: null,
      comments: {nodes: (map({body: ., createdAt: "2026-11-29T15:00:00.000Z"}))}}]}}}' \
    >"$dir/linear-verify.json"
  printf '{"data":{"commentCreate":{"success":true},"issueUpdate":{"success":true},"issueAddLabel":{"success":true}}}\n' \
    >"$dir/linear-write.json"
}

merged_pr() {
  printf '{"prState":"%s","checksStatus":"passing","mergeable":true,"headSha":"1234abcd5678"}\n' "$2" >"$1/status-2100.json"
  add_route "$1" "kube-ops%2Fpull%2F2100" "status-2100.json"
}

# Création : une tâche au nom distinct, la consigne et le ticket dans le prompt, pas de seconde tâche.
dir="$(new_case verify-create)"
verify_issue "$dir" '["exec:local"]' "$RESTE"
merged_pr "$dir" merged
run_dispatch "$dir"
expect_rc "$dir" 0 verify-dry
expect_posts "$dir" "/api/tasks" 0 verify-dry
jq -e '.verifications | length == 1 and .[0].name == "[PLT-560] vérification RUNTIME"' <<<"$(actions_of "$dir")" >/dev/null ||
  fail "reason=missing_planned_verification actions=$(actions_of "$dir")"
run_dispatch "$dir" --apply
expect_rc "$dir" 0 verify-create
expect_output_shape "$dir" verify-create
expect_counter "$dir" verified 1 verify-create
expect_counter "$dir" created 0 verify-create
expect_posts "$dir" "/api/tasks" 1 verify-create
body="$(body_of "$dir" "/api/tasks")"
jq -e '.title == "[PLT-560] vérification RUNTIME" and .autoMerge == false' <<<"$body" >/dev/null ||
  fail "reason=unexpected_verification_task body=$body"
for kept in "Vérifie UNE chose : le critère de fin du ticket PLT-560" "Critère de fin : preuve RUNTIME." "OPTIO_VERIF=" \
  "Lecture seule" "$PR2100"; do
  grep -Fq "$kept" <<<"$body" || fail "reason=mangled_verification_prompt text=$kept"
done
grep -Eq 'IDENTIFIANT|REPO' <<<"$body" && fail "reason=unreplaced_placeholder case=verify-create"
run_dispatch "$dir" --apply
expect_counter "$dir" verified 0 verify-again
expect_posts "$dir" "/api/tasks" 1 verify-again
cases=$((cases + 1))

# Pas de vérification : PR encore ouverte, label d'attente, aucune place, ligne de triage absente.
dir="$(new_case verify-pr-open)"
verify_issue "$dir" '[]' "$RESTE"
merged_pr "$dir" open
run_dispatch "$dir" --apply
expect_counter "$dir" verified 0 verify-pr-open
dir="$(new_case verify-needs-operator)"
verify_issue "$dir" '["Needs-operator"]' "$RESTE"
merged_pr "$dir" merged
run_dispatch "$dir" --apply
expect_counter "$dir" verified 0 verify-needs-operator
dir="$(new_case verify-no-place)"
verify_issue "$dir" '[]' "$RESTE"
merged_pr "$dir" merged
run_dispatch "$dir" --apply --slots 0
expect_counter "$dir" verified 0 verify-no-place
dir="$(new_case verify-no-remainder)"
verify_issue "$dir" '[]' "optio-triage [abc] autre commentaire"
merged_pr "$dir" merged
run_dispatch "$dir" --apply
expect_counter "$dir" verified 0 verify-no-remainder
cases=$((cases + 1))

# Idempotence : active, terminée depuis moins de 24 h, ou 3 tâches déjà faites ; une tâche ancienne n'empêche pas la suivante.
vtasks() {
  write_tasks "$1" 'def v($id; $state; $done): task($id; "[PLT-560] vérification RUNTIME"; $state)
    + {createdAt: "2026-01-01T01:00:00.000Z", completedAt: $done};
    '"$2"
}
old="2026-01-01T02:00:00.000Z"
for variant in 'running||0' 'completed|now|0' 'needs_attention|now|0' 'completed|old|1' 'cancelled|old|1'; do
  IFS='|' read -r state when want <<<"$variant"
  dir="$(new_case "verify-$state-$when")"
  verify_issue "$dir" '[]' "$RESTE"
  merged_pr "$dir" merged
  if [ "$when" = now ]; then stamp="$(date -u +%Y-%m-%dT%H:%M:%S.000Z)"; else stamp="$old"; fi
  vtasks "$dir" "[v(\"v1\"; \"$state\"; \"$stamp\")]"
  run_dispatch "$dir" --apply
  expect_counter "$dir" verified "$want" "verify-$state-$when"
done
dir="$(new_case verify-three)"
verify_issue "$dir" '[]' "$RESTE"
merged_pr "$dir" merged
vtasks "$dir" "[v(\"v1\"; \"cancelled\"; \"$old\"), v(\"v2\"; \"cancelled\"; \"$old\"), v(\"v3\"; \"cancelled\"; \"$old\")]"
run_dispatch "$dir" --apply
expect_counter "$dir" verified 0 verify-three
dir="$(new_case verify-other-active)"
verify_issue "$dir" '[]' "$RESTE"
merged_pr "$dir" merged
write_tasks "$dir" '[task("o1"; "[PLT-560] KEDA : première requête"; "running")]'
run_dispatch "$dir" --apply
expect_counter "$dir" verified 0 verify-other-active
cases=$((cases + 1))

# Verdict : la ligne OPTIO_VERIF des journaux est postée dans Linear, une seule fois.
verdict_case() {
  local name=$1 content=$2 state=${3:-completed}
  local dir
  dir="$(new_case "$name")"
  verify_issue "$dir" '[]' "$RESTE"
  merged_pr "$dir" merged
  vtasks "$dir" "[v(\"verif-12345678\"; \"$state\"; \"$(date -u +%Y-%m-%dT%H:%M:%S.000Z)\")]"
  jq -n --arg c "$content" '{logs: [{content: "prompt : OPTIO_VERIF={\"verdict\":\"<proven>\"}"}, {content: $c}]}' >"$dir/verif-logs.json"
  add_route "$dir" "/api/tasks/verif-12345678/logs" "verif-logs.json"
  printf '%s' "$dir"
}
note_text() { body_of "$1" "/graphql" 1 >/dev/null 2>&1 || true; grep -l 'mutation OptioNote' "$1"/body.[0-9]* | head -1 | xargs cat; }

dir="$(verdict_case verdict-proven 'OPTIO_VERIF={"verdict":"proven","comment":"Première requête à froid 3,2 s, RAM libérée 410 Mi."}')"
run_dispatch "$dir" --apply
expect_rc "$dir" 0 verdict-proven
expect_counter "$dir" notices 1 verdict-proven
expect_counter "$dir" closed 1 verdict-proven
expect_counter "$dir" verified 0 verdict-proven
expect_writes "$dir" 1 1 verdict-proven
note="$(note_text "$dir")"
grep -Fq "optio-dispatch, preuve RUNTIME verif-12" <<<"$note" || fail "reason=missing_verdict_marker note=$note"
grep -Fq "Preuve RUNTIME : Première requête à froid 3,2 s" <<<"$note" || fail "reason=missing_verdict_text note=$note"
grep -Fq 'st-done' "$(grep -l 'mutation OptioDone' "$dir"/body.[0-9]*)" || fail "reason=missing_done_state"
# Le commentaire existe déjà : rien de plus.
verify_issue "$dir" '[]' "$RESTE" "optio-dispatch, preuve RUNTIME verif-12 : Preuve RUNTIME : déjà dit"
rm -f "$dir"/body.[0-9]*
run_dispatch "$dir" --apply
expect_counter "$dir" notices 0 verdict-posted
expect_writes "$dir" 0 0 verdict-posted
cases=$((cases + 1))

dir="$(verdict_case verdict-not-proven 'OPTIO_VERIF={"verdict":"not_proven","comment":"Série absente dans Prometheus."}')"
run_dispatch "$dir" --apply
expect_counter "$dir" notices 1 verdict-not-proven
expect_counter "$dir" closed 0 verdict-not-proven
expect_writes "$dir" 1 0 verdict-not-proven
grep -Fq "Preuve RUNTIME non faite : Série absente" <<<"$(note_text "$dir")" || fail "reason=missing_not_proven_text"
dir="$(verdict_case verdict-operator 'OPTIO_VERIF={"verdict":"needs_operator","comment":"Accès Grafana absent du pod."}')"
run_dispatch "$dir" --apply
expect_writes "$dir" 1 0 verdict-operator
[[ "$(count_bodies "$dir" 'mutation OptioFlag')" == 1 ]] || fail "reason=missing_needs_operator_label"
dir="$(verdict_case verdict-none 'rien à lire')"
run_dispatch "$dir" --apply
expect_writes "$dir" 1 0 verdict-none
grep -Fq "sans verdict lisible" <<<"$(note_text "$dir")" || fail "reason=missing_no_verdict_text"
# PLT-652 : le verdict est dans une ligne de l'entrée de journal, pas dans
# l'entrée entière : le texte qui précède ou suit la ligne OPTIO_VERIF= ne
# doit pas le faire disparaître.
dir="$(verdict_case verdict-multiline $'démarrage de la tâche\nOPTIO_VERIF={"verdict":"proven","comment":"Verdict lu dans un journal multiligne."}\nfin du journal')"
run_dispatch "$dir" --apply
expect_rc "$dir" 0 verdict-multiline
expect_counter "$dir" notices 1 verdict-multiline
expect_counter "$dir" closed 1 verdict-multiline
expect_writes "$dir" 1 1 verdict-multiline
grep -Fq "Preuve RUNTIME : Verdict lu dans un journal multiligne." <<<"$(note_text "$dir")" ||
  fail "reason=missing_multiline_verdict_text"
cases=$((cases + 1))
# Entrée multiligne sans ligne de verdict : aucun verdict, le ticket reste ouvert.
dir="$(verdict_case verdict-multiline-none $'journal de la tâche\naucune ligne de verdict\nfin du journal')"
run_dispatch "$dir" --apply
expect_rc "$dir" 0 verdict-multiline-none
expect_counter "$dir" notices 1 verdict-multiline-none
expect_counter "$dir" closed 0 verdict-multiline-none
expect_writes "$dir" 1 0 verdict-multiline-none
grep -Fq "sans verdict lisible" <<<"$(note_text "$dir")" || fail "reason=missing_no_verdict_text"
cases=$((cases + 1))
# Le marqueur peut être précédé de texte sur sa ligne (préfixe de rôle) : ce cas
# était lu avant PLT-652 et doit le rester.
dir="$(verdict_case verdict-prefixed 'assistant : OPTIO_VERIF={"verdict":"proven","comment":"Verdict après un préfixe de rôle."}')"
run_dispatch "$dir" --apply
expect_rc "$dir" 0 verdict-prefixed
expect_counter "$dir" notices 1 verdict-prefixed
expect_counter "$dir" closed 1 verdict-prefixed
expect_writes "$dir" 1 1 verdict-prefixed
grep -Fq "Preuve RUNTIME : Verdict après un préfixe de rôle." <<<"$(note_text "$dir")" ||
  fail "reason=missing_prefixed_verdict_text"
cases=$((cases + 1))
# needs_attention faute de PR : le verdict est posté puis la tâche est annulée.
dir="$(verdict_case verdict-attention 'OPTIO_VERIF={"verdict":"proven","comment":"ok"}' needs_attention)"
run_dispatch "$dir" --apply
expect_writes "$dir" 1 1 verdict-attention
expect_posts "$dir" "/cancel" 1 verdict-attention
cases=$((cases + 1))

# PLT-659 : un vérificateur sans accès ne pose ni Needs-operator ni Done, et n'est pas relancé.
dir="$(verdict_case verdict-no-access 'OPTIO_VERIF={"verdict":"no_access","comment":"homelab-infra en 404 depuis le pod."}')"
run_dispatch "$dir" --apply
expect_rc "$dir" 0 verdict-no-access
expect_writes "$dir" 1 0 verdict-no-access
[[ "$(count_bodies "$dir" 'mutation OptioFlag')" == 0 ]] || fail "reason=needs_operator_without_access"
grep -Fq "Vérificateur sans accès, preuve ni faite ni réfutée : homelab-infra en 404" <<<"$(note_text "$dir")" ||
  fail "reason=missing_no_access_text"
# Un seul verdict sans accès laisse une tentative ; deux depuis le dernier reste arrêtent ; un nouveau reste rouvre.
for variant in '1|16|1' '2|16|0' '2|10|1'; do
  IFS='|' read -r count hour want <<<"$variant"
  dir="$(new_case "verify-no-access-$count-$hour")"
  said="optio-dispatch, preuve RUNTIME verif-12 : Vérificateur sans accès, preuve ni faite ni réfutée : x"
  if [ "$count" = 2 ]; then verify_issue "$dir" '[]' "$RESTE" "$said" "$said"; else verify_issue "$dir" '[]' "$RESTE" "$said"; fi
  jq --arg at "2026-11-29T$hour:00:00.000Z" '.data.issues.nodes[0].comments.nodes[1:][].createdAt = $at' \
    "$dir/linear-verify.json" >"$dir/verify.tmp"
  mv "$dir/verify.tmp" "$dir/linear-verify.json"
  merged_pr "$dir" merged
  vtasks "$dir" "[v(\"verif-12345678\"; \"cancelled\"; \"$old\")]"
  run_dispatch "$dir" --apply
  expect_counter "$dir" verified "$want" "verify-no-access-$count-$hour"
done
cases=$((cases + 1))

# PLT-659 : critère STATIC ou CI, PR d'un autre dépôt configuré : la tâche tourne dans ce dépôt, même pour un
# ticket de 300 Ko. Niveau RUNTIME, double niveau, dépôt non configuré ou autre propriétaire : kube-ops.
foreign_verify() { # <nom> <texte du ticket> <propriétaire/dépôt de la PR> <dépôt attendu>
  local dir
  dir="$(new_case "$1")"
  verify_issue "$dir" '["exec:local"]' "${RESTE//SmadjaPaul\/kube-ops/$3}"
  jq --arg add "$2" '.data.issues.nodes[0].description = ("Texte long. " * 25000) + "\n" + $add' \
    "$dir/linear-verify.json" >"$dir/verify.tmp"
  mv "$dir/verify.tmp" "$dir/linear-verify.json"
  printf '{"prState":"merged","checksStatus":"passing","headSha":"1234abcd5678"}\n' >"$dir/status-2100.json"
  add_route "$dir" "%2Fpull%2F2100" "status-2100.json"
  run_dispatch "$dir"
  expect_rc "$dir" 0 "$1"
  jq -es --arg want "https://github.com/smadjapaul/$4" '.[0].verifications
    | length == 1 and (.[0].repoUrl | ascii_downcase) == $want' "$dir/out" >/dev/null ||
    fail "reason=wrong_verification_repo case=$1 got=$(jq -s -c '[.[0].verifications[]? | .repoUrl]' "$dir/out")"
}
foreign_verify verify-static-foreign $'## Fin\nNiveau: STATIC\nExécutant: factory' SmadjaPaul/agent-harness agent-harness
foreign_verify verify-ci-foreign '**Niveau :** CI' SmadjaPaul/agent-harness agent-harness
foreign_verify verify-nbsp-foreign $'Niveau\xc2\xa0: STATIC' SmadjaPaul/agent-harness agent-harness
foreign_verify verify-runtime-foreign 'Niveau: RUNTIME' SmadjaPaul/agent-harness kube-ops
foreign_verify verify-mixed-foreign $'Niveau: CI\nNiveau: STATIC' SmadjaPaul/agent-harness kube-ops
foreign_verify verify-static-unconfigured 'Niveau: STATIC' SmadjaPaul/homelab-infra kube-ops
foreign_verify verify-static-owner 'Niveau: STATIC' evil/agent-harness kube-ops
cases=$((cases + 1))

# PLT-659 (PLT-706) : un ticket annulé ou doublon arrête sa tâche active, sans PR enregistrée. Ticket Done ou
# ouvert, tâche créée après l'annulation, tâche en attente ou locale : rien.
canceled_case() { # <nom> <type d'état> <canceledAt JSON> <état de la tâche> <annulations attendues> [modif jq de la tâche]
  local dir
  dir="$(new_case "$1")"
  write_tasks "$dir" '[task("t706"; "[PLT-706] " + ("titre long " * 25000); "'"$4"'")
    + {createdAt: "2026-12-02T14:30:32.290Z"} '"${6:-}"', task("t9"; "[PLT-9] autre"; "running")
    + {createdAt: "2026-12-02T14:30:32.290Z"}]'
  jq -n --arg type "$2" --argjson at "$3" '{data: {issues: {nodes: [
    {identifier: "PLT-706", canceledAt: $at, state: {type: $type}},
    {identifier: "PLT-9", canceledAt: null, state: {type: "started"}}]}}}' >"$dir/linear-canceled.json"
  # The apply path rereads Linear immediately before cancelling. Keep the
  # ticket state unchanged here; dedicated cases below override this fixture
  # to cover reopen and read-error races.
  cp "$dir/linear-canceled.json" "$dir/linear-canceled-latest.json"
  run_dispatch "$dir" --apply
  expect_rc "$dir" 0 "$1"
  planned="$(jq -r --arg id t706 'any(.cancellations[]?; .id == $id)' <<<"$(actions_of "$dir")")"
  [ "$planned" = "$([ "$5" -eq 1 ] && echo true || echo false)" ] ||
    fail "reason=unexpected_cancel_plan case=$1 expected=$5 planned=$planned summary=$(summary_of "$dir")"
  expect_posts "$dir" "/api/tasks/t706/cancel" "$5" "$1"
  expect_posts "$dir" "/cancel" "$5" "$1"
}
at='"2026-12-02T15:29:44.566Z"'
canceled_case canceled-running canceled "$at" running 1
canceled_case canceled-duplicate duplicate "$at" queued 1
canceled_case canceled-done completed null running 0
canceled_case canceled-open started null running 0
canceled_case canceled-no-date canceled null running 0
canceled_case canceled-pr-opened canceled "$at" pr_opened 0
canceled_case canceled-local canceled "$at" running 0 '+ {runTarget: "local"}'
canceled_case canceled-before-task canceled '"2026-12-02T14:00:00.000Z"' running 0
cases=$((cases + 1))

# Le ticket peut être rouvert entre la planification et l'annulation.
dir="$(new_case canceled-reopened)"
write_tasks "$dir" '[task("t706"; "[PLT-706] travail"; "running") + {createdAt: "2026-12-02T14:30:32Z"}]'
printf '%s\n' '{"data":{"issues":{"nodes":[{"identifier":"PLT-706","canceledAt":"2026-12-02T15:29:44Z","state":{"type":"canceled"}}]}}}' >"$dir/linear-canceled.json"
printf '%s\n' '{"data":{"issues":{"nodes":[{"identifier":"PLT-706","canceledAt":null,"state":{"type":"started"}}]}}}' >"$dir/linear-canceled-latest.json"
run_dispatch "$dir" --apply
expect_rc "$dir" 0 canceled-reopened
expect_posts "$dir" "/api/tasks/t706/cancel" 0 canceled-reopened
cases=$((cases + 1))

# Un second état Linear illisible ne permet pas l'annulation.
dir="$(new_case canceled-recheck-error)"
write_tasks "$dir" '[task("t706"; "[PLT-706] travail"; "running") + {createdAt: "2026-12-02T14:30:32Z"}]'
printf '%s\n' '{"data":{"issues":{"nodes":[{"identifier":"PLT-706","canceledAt":"2026-12-02T15:29:44Z","state":{"type":"canceled"}}]}}}' >"$dir/linear-canceled.json"
printf '%s\n' '{"errors":[{"message":"unavailable"}]}' >"$dir/linear-canceled-latest.json"
run_dispatch "$dir" --apply
expect_posts "$dir" "/api/tasks/t706/cancel" 0 canceled-recheck-error
cases=$((cases + 1))

# --- reprise d'une tâche de ticket : le ticket doit rester à travailler ---------
gate_case_begin "reprise d'une tâche de ticket : le ticket doit rester à travailler"

# retry_case <nom> <titre de la tâche> <expression jq appliquée au ticket PLT-900>
retry_case() {
  local dir
  dir="$(setup_case "$1" linear-empty.json optio-tasks-failed.json github-pulls-empty.json)"
  jq --arg t "$2" '.[0].title = $t' "$dir/optio-tasks.json" >"$dir/tasks.tmp"
  mv "$dir/tasks.tmp" "$dir/optio-tasks.json"
  jq -n '{identifier: "PLT-900", state: {type: "started", name: "In Progress"},
    labels: {nodes: [{name: "wip:optio"}]}, assignee: null} | '"$3"'
    | {data: {issues: {nodes: [.]}}}' >"$dir/linear-retry.json"
  printf '%s' "$dir"
}

check_retry() {
  local name=$1 dir=$2 want=$3 reason=${4:-}
  run_dispatch "$dir" --apply
  expect_rc "$dir" 0 "$name"
  expect_counter "$dir" retried "$want" "$name"
  expect_posts "$dir" "/retry" "$want" "$name"
  if [ -n "$reason" ]; then
    jq -e --arg r "$reason : pas de reprise" 'any(.skipped[]; .reason == $r)' \
      <<<"$(actions_of "$dir")" >/dev/null ||
      fail "reason=missing_ticket_skip case=$name actions=$(actions_of "$dir")"
    # Aucune lecture d'historique ni aucun commentaire pour un ticket écarté.
    grep -q '/events' "$dir/calls.log" && fail "reason=history_read case=$name"
    [[ "$(count_bodies "$dir" 'mutation OptioNote')" == 0 ]] ||
      fail "reason=comment_posted case=$name"
  fi
  cases=$((cases + 1))
}

code='[PLT-900] reproduction'
verify='[PLT-900] vérification RUNTIME'
todo='.state = {type: "unstarted", name: "Todo"}'
blocked='.inverseRelations = {nodes: [{type: "blocks", issue: {identifier: "PLT-901", state: {type: "unstarted"}}}]}'

check_retry retry-in-progress "$(retry_case retry-in-progress "$code" '.')" 1
check_retry retry-todo "$(retry_case retry-todo "$code" "$todo")" 1
check_retry retry-done "$(retry_case retry-done "$code" '.state = {type: "completed", name: "Done"}')" \
  0 'ticket Linear Done'
check_retry retry-archived-todo \
  "$(retry_case retry-archived-todo "$code" "$todo | .archivedAt = \"2026-11-29T00:00:00Z\"")" \
  0 'ticket Linear archivé'
dir="$(retry_case retry-archived-duplicate "$code" \
  '.state = {type: "duplicate", name: "Duplicate"} | .archivedAt = "2026-12-03T00:00:00Z"')"
check_retry retry-archived-duplicate "$dir" 0 'ticket Linear archivé'
retry_request="$(grep -l 'query OptioRetry' "$dir"/body.[0-9]* || true)"
[[ -n "$retry_request" ]] || fail "reason=missing_retry_query case=retry-archived-duplicate"
jq -e '.query | contains("includeArchived: true")' "$retry_request" >/dev/null ||
  fail "reason=archived_retry_query_not_inclusive case=retry-archived-duplicate"
jq -e '.query | contains("archivedAt")' "$retry_request" >/dev/null ||
  fail "reason=archived_timestamp_not_selected case=retry-archived-duplicate"
check_retry retry-canceled \
  "$(retry_case retry-canceled "$code" '.state = {type: "canceled", name: "Canceled"}')" \
  0 'ticket Linear Canceled'
check_retry retry-review "$(retry_case retry-review "$code" '.state.name = "In Review"')" \
  0 'ticket Linear In Review'
check_retry retry-released "$(retry_case retry-released "$code" "$todo | .labels.nodes = []")" \
  0 'ticket Linear sans le label wip:optio'
check_retry retry-blocked "$(retry_case retry-blocked "$code" "$todo | $blocked")" \
  0 'ticket Linear bloqué par PLT-901'
check_retry retry-unblocked \
  "$(retry_case retry-unblocked "$code" "$blocked"' | .inverseRelations.nodes[0].issue.state.type = "completed"')" 1
check_retry retry-waiting \
  "$(retry_case retry-waiting "$code" '.labels.nodes += [{name: "Needs-operator"}]')" \
  0 'ticket Linear en attente (label)'
check_retry retry-assigned "$(retry_case retry-assigned "$code" '.assignee = {id: "u"}')" \
  0 'ticket Linear assigné'
check_retry retry-unknown "$(retry_case retry-unknown "$code" '.identifier = "PLT-1"')" \
  0 'ticket absent du résultat Linear'
check_retry retry-verify "$(retry_case retry-verify "$verify" "$todo | .labels.nodes = []")" 1
check_retry retry-verify-blocked \
  "$(retry_case retry-verify-blocked "$verify" "$todo | .labels.nodes = [] | $blocked")" \
  0 'ticket Linear bloqué par PLT-901'
check_retry retry-verify-started \
  "$(retry_case retry-verify-started "$verify" '.labels.nodes = []')" 0 'ticket Linear In Progress'

# Linear en erreur : aucune reprise, erreur comptée.
dir="$(retry_case retry-linear-error "$code" '.')"
printf '500\n' >"$dir/linear-retry.json.status"
run_dispatch "$dir" --apply
expect_rc "$dir" 1 retry-linear-error
expect_counter "$dir" retried 0 retry-linear-error
expect_posts "$dir" "/retry" 0 retry-linear-error
cases=$((cases + 1))

# --- 19 bis. PLT-580 : refus du seul check pr-scope-check ---------------------
gate_case_begin "19 bis. PLT-580 : refus du seul check pr-scope-check"

# check_runs <dossier> <programme jq> : les checks de la tête de la PR 42.
check_runs() {
  jq -n 'def run($id; $name; $conclusion): {id: $id, name: $name, conclusion: $conclusion,
      status: (if $conclusion == null then "in_progress" else "completed" end)};
    ('"$2"') as $r | {total_count: ($r | length), check_runs: $r}' >"$1/github-check-runs.json"
}

scope_red='run(1; "pr-scope-check"; "failure")'

# scope_case <nom> <checks> <corrections> <revues> <avis> [filtre du travail]
scope_case() {
  local name=$1
  dir="$(setup_case "$name" linear-empty.json optio-tasks-empty.json github-pulls-new-head.json)"
  write_tasks "$dir" "[task(\"s1\"; \"[PLT-552] travail\"; \"pr_opened\") | with_pr(42)
    | .prChecksStatus = \"failing\" | ${6:-.}]"
  followup "$dir" started none "" 42
  check_runs "$dir" "$2"
  run_dispatch "$dir" --apply
  expect_rc "$dir" 0 "$name"
  expect_counter "$dir" fixes "$3" "$name"
  expect_counter "$dir" reviews "$4" "$name"
  expect_counter "$dir" notices "$5" "$name"
  expect_posts "$dir" "/api/tasks" "$(($3 + $4))" "$name"
  cases=$((cases + 1))
}

scope_case scope-only "[$scope_red, run(2; \"v1-contract\"; \"success\")]" 0 0 1
grep -hq 'pr-scope-check refusé' "$dir"/body.* || fail "reason=missing_scope_notice"
scope_case scope-conflict "[$scope_red]" 0 0 1 '.conflicts = true'
scope_case scope-others-running "[$scope_red, run(2; \"v1-contract\"; null)]" 0 0 1
scope_case scope-running "[run(1; \"pr-scope-check\"; null)]" 0 0 0
scope_case scope-and-other "[$scope_red, run(2; \"v1-contract\"; \"failure\")]" 1 0 0
scope_case scope-absent '[run(2; "v1-contract"; "failure")]' 1 0 0
# Un contrôle annulé puis rejoué ne masque pas le refus de périmètre ; un dernier
# passage annulé, ou un échec suivi d'un succès, reste « other ».
wi() { printf 'run(%s; "workflow-integrity"; "%s")' "$1" "$2"; }
scope_case scope-cancelled-rerun "[$scope_red, $(wi 2 cancelled), $(wi 3 success)]" 0 0 1
scope_case scope-cancelled-last "[$scope_red, $(wi 2 success), $(wi 3 cancelled)]" 1 0 0
scope_case scope-failure-kept "[$scope_red, $(wi 2 failure), $(wi 3 success)]" 1 0 0
scope_case scope-cancelled-other-name "[$scope_red, $(wi 2 cancelled), run(3; \"v1-contract\"; \"success\")]" 1 0 0
scope_case scope-green-only '[run(1; "pr-scope-check"; "success"), run(2; "v1-contract"; "success")]' 1 0 0
# Description corrigée : le nouveau passage est vert, l'ancien échec reste sur la tête.
scope_case scope-cleared "[$scope_red, run(3; \"pr-scope-check\"; \"success\")]" 0 1 0

# Un statut de commit en échec n'est pas le périmètre : la correction reste.
dir="$(setup_case scope-status linear-empty.json optio-tasks-pr-failing.json github-pulls-new-head.json)"
check_runs "$dir" "[$scope_red]"
printf '{"statuses":[{"context":"autre","state":"failure"}]}\n' >"$dir/github-status.json"
run_dispatch "$dir" --apply
expect_counter "$dir" fixes 1 scope-status
cases=$((cases + 1))

# Checks illisibles (quota GitHub anonyme) : rien n'est créé, sans erreur.
dir="$(setup_case scope-unreadable linear-empty.json optio-tasks-pr-failing.json github-pulls-new-head.json)"
printf '403\n' >"$dir/github-check-runs.json.status"
run_dispatch "$dir" --apply
expect_rc "$dir" 0 scope-unreadable
expect_counter "$dir" fixes 0 scope-unreadable
expect_posts "$dir" "/api/tasks" 0 scope-unreadable
cases=$((cases + 1))

# Une correction ou une revue arrêtée par le forfait n'est pas reprise sur une PR refusée.
for variant in "refused 0 $scope_red" 'other 1 run(2; "v1-contract"; "failure")'; do
  read -r label want run <<<"$variant"
  for kind in "CORRIGE PR-42 1" "REVUE PR-42 bbbb2222"; do
    name="scope-retry-$label-${kind%% *}"
    dir="$(setup_case "$name" linear-empty.json optio-tasks-empty.json github-pulls-new-head.json)"
    write_tasks "$dir" "[task(\"s1\"; \"[PLT-552] travail\"; \"pr_opened\") | with_pr(42) | .prChecksStatus = \"failing\",
      task(\"sr\"; \"[$kind]\"; \"failed\")
        + {errorMessage: \"API Error: 429 usage limit exceeded\", completedAt: \"2026-01-01T00:00:00.000Z\"}]"
    check_runs "$dir" "[$run]"
    run_dispatch "$dir" --apply
    expect_counter "$dir" retried "$want" "$name"
    expect_posts "$dir" "/retry" "$want" "$name"
    cases=$((cases + 1))
  done
done

# Brouillon refusé par le seul périmètre, tâche finie : un seul avis sur le ticket.
dir="$(setup_case scope-draft-one-notice linear-empty.json optio-tasks-empty.json github-pulls-new-head.json)"
jq 'map(.draft = true)' "$dir/github-pulls.json" >"$dir/pulls.tmp"
mv "$dir/pulls.tmp" "$dir/github-pulls.json"
write_tasks "$dir" "[task(\"s1\"; \"[PLT-552] travail\"; \"pr_opened\") | with_pr(42) | .prChecksStatus = \"failing\"]"
followup "$dir" started none "" 42
check_runs "$dir" "[$scope_red]"
run_dispatch "$dir" --apply
expect_rc "$dir" 0 scope-draft-one-notice
expect_counter "$dir" notices 1 scope-draft-one-notice
expect_posts "$dir" "/api/tasks" 0 scope-draft-one-notice
grep -hq 'PR laissée en brouillon' "$dir"/body.* || fail "reason=missing_single_draft_notice"
cases=$((cases + 1))

# PLT-542 : une PR mise en brouillon par la revue de sa tête actuelle reçoit une correction.
# refused_case <nom> <checks> <corrections> <brouillon> [tâches en plus] [tête relue]
refused_case() {
  local name=$1
  dir="$(setup_case "$name" linear-empty.json optio-tasks-empty.json github-pulls-new-head.json)"
  jq --argjson draft "$4" 'map(.draft = $draft)' "$dir/github-pulls.json" >"$dir/pulls.tmp"
  mv "$dir/pulls.tmp" "$dir/github-pulls.json"
  write_tasks "$dir" "[task(\"s1\"; \"[PLT-552] travail\"; \"pr_opened\") | with_pr(42)
    | .prChecksStatus = \"passing\",
    task(\"sr\"; \"[REVUE PR-42 ${6:-bbbb2222}]\"; \"needs_attention\")
      + {createdAt: \"2026-11-30T03:20:00.000Z\"} ${5:-}]"
  followup "$dir" started none "" 42
  check_runs "$dir" "$2"
  run_dispatch "$dir" --apply
  expect_rc "$dir" 0 "$name"
  expect_counter "$dir" fixes "$3" "$name"
  expect_counter "$dir" reviews 0 "$name"
  cases=$((cases + 1))
}

green='[run(1; "pr-scope-check"; "success"), run(2; "v1-contract"; "success")]'
# fix_at <numéro> <heure> : une correction terminée, créée à cette heure.
fix_at() {
  printf ', task("c%s"; "[CORRIGE PR-42 %s]"; "completed") + {createdAt: "2026-11-30T%s:00.000Z"}' \
    "$1" "$1" "$2"
}
refused_case refused-draft "$green" 1 true
refused_case refused-ready "$green" 0 false
# PLT-603 : une correction finie sans résultat sur la même tête en appelle une autre (3 au plus).
refused_case refused-already-fixed "$green" 1 true "$(fix_at 1 04:00)"
refused_case refused-after-older-fix "$green" 1 true "$(fix_at 1 02:00)"
refused_case refused-ceiling "$green" 0 true "$(fix_at 1 01:00)$(fix_at 2 01:30)$(fix_at 3 02:00)"
refused_case refused-scope "[$scope_red]" 0 true
# Brouillon sans revue de la tête actuelle : travail inachevé, pas un refus.
refused_case refused-stale-head "$green" 0 true "" cccc3333

# PR retirée par Paul (brouillon qu'il a revu) : aucune correction, même avec la revue finie,
# un autre check en échec ou le check de périmètre pas encore rejoué.
# owner_case <nom> <revues JSON ou « 403 »> <checks> <corrections>
owner_case() {
  local name=$1
  dir="$(setup_case "$name" linear-empty.json optio-tasks-empty.json github-pulls-new-head.json)"
  jq 'map(.draft = true)' "$dir/github-pulls.json" >"$dir/pulls.tmp"
  mv "$dir/pulls.tmp" "$dir/github-pulls.json"
  if [ "$2" = 403 ]; then
    printf '403\n' >"$dir/github-reviews.json.status"
  else
    printf '%s\n' "$2" >"$dir/github-reviews.json"
  fi
  write_tasks "$dir" "[task(\"s1\"; \"[PLT-552] travail\"; \"pr_opened\") | with_pr(42)
    | .prChecksStatus = \"passing\",
    task(\"sr\"; \"[REVUE PR-42 bbbb2222]\"; \"needs_attention\")
      + {createdAt: \"2026-11-30T03:20:00.000Z\"}]"
  followup "$dir" started none "" 42
  check_runs "$dir" "$3"
  run_dispatch "$dir" --apply
  expect_rc "$dir" 0 "$name"
  expect_counter "$dir" fixes "$4" "$name"
  expect_counter "$dir" reviews 0 "$name"
  cases=$((cases + 1))
}
paul() { printf '[{"user":{"login":"SmadjaPaul"},"state":"%s"}]' "$1"; }
other_red='[run(1; "pr-scope-check"; "success"), run(2; "v1-contract"; "failure")]'
owner_case owner-changes-green "$(paul CHANGES_REQUESTED)" "$green" 0
owner_case owner-changes-other-red "$(paul CHANGES_REQUESTED)" "$other_red" 0
owner_case owner-approved-draft "$(paul APPROVED)" "$other_red" 0
owner_case owner-dismissed "$(paul DISMISSED)" "$green" 0
owner_case owner-unreadable 403 "$green" 0
owner_case owner-comment-only "$(paul COMMENTED)" "$green" 1
owner_case other-reviewer '[{"user":{"login":"someone"},"state":"CHANGES_REQUESTED"}]' "$green" 1

# Le filtre Linear croise équipe et numéro (« and ») : plus de 50 tickets dans
# l'équipe, deux équipes, un ticket demandé non rendu.
universe_ticket='def ticket($id): {identifier: $id, state: {type: "started", name: "In Progress"},
  labels: {nodes: [{name: "wip:optio"}]}, assignee: null};'

skipped_unread() {
  jq -e --arg id "$2" 'any(.skipped[]; .id == $id
    and .reason == "ticket absent du résultat Linear : pas de reprise")' \
    <<<"$(actions_of "$1")" >/dev/null
}

dir="$(setup_case retry-two-teams linear-empty.json optio-tasks-empty.json github-pulls-empty.json)"
write_tasks "$dir" '[("PLT-483", "PLT-600", "PRD-483", "PLT-999") as $id
  | task($id; "[" + $id + "] reproduction"; "failed")]'
jq -n "$universe_ticket"' [ticket("PLT-483"), ticket("PRD-483"), ticket("PRD-600"),
  (range(556; 607) | ticket("PLT-\(.)"))]' >"$dir/linear-universe.json"
run_dispatch "$dir" --apply --slots 10
expect_rc "$dir" 0 retry-two-teams
for id in PLT-483 PLT-600 PRD-483; do
  grep -q "/api/tasks/$id/retry" "$dir/calls.log" ||
    fail "reason=missing_retry case=retry-two-teams id=$id actions=$(actions_of "$dir")"
done
expect_posts "$dir" "/retry" 3 retry-two-teams
skipped_unread "$dir" "[PLT-999] reproduction" ||
  fail "reason=missing_unread_skip case=retry-two-teams actions=$(actions_of "$dir")"
cases=$((cases + 1))

# Deux lots (51 tickets). PLT-1050, demandé par le second, n'est pas rendu par lui ;
# le premier le rend sans l'avoir demandé : cette réponse n'autorise aucune reprise.
dir="$(setup_case retry-unrequested linear-empty.json optio-tasks-empty.json github-pulls-empty.json)"
write_tasks "$dir" '[range(1000; 1051) | task("t\(.)"; "[PLT-\(.)] reproduction"; "failed")]'
jq -n "$universe_ticket"' [range(1000; 1050) | ticket("PLT-\(.)")]' >"$dir/linear-universe.json"
jq -n "$universe_ticket"' [ticket("PLT-1050")]' >"$dir/linear-leak.json"
run_dispatch "$dir" --apply --slots 60
expect_rc "$dir" 0 retry-unrequested
[[ "$(count_bodies "$dir" 'query OptioRetry')" == 2 ]] ||
  fail "reason=unexpected_batches case=retry-unrequested"
expect_posts "$dir" "/retry" 50 retry-unrequested
grep -q "/api/tasks/t1050/retry" "$dir/calls.log" &&
  fail "reason=unrequested_ticket_authorized_retry case=retry-unrequested"
skipped_unread "$dir" "[PLT-1050] reproduction" ||
  fail "reason=missing_unread_skip case=retry-unrequested actions=$(actions_of "$dir")"
cases=$((cases + 1))

# --- 19 ter. PLT-603 : aucune tâche sans issue ----------------------------------
gate_case_begin "19 ter. PLT-603 : aucune tâche sans issue"

kube_sha=bbbb222233334444555566667777888899990000
# live <dossier> <programme jq> : l'état en direct de la PR 42 selon l'API Optio.
live() {
  jq -n --arg sha "$kube_sha" '{prState: "open", checksStatus: "passing", mergeable: true, headSha: $sha}
    | '"$2" >"$1/live-42.json"
  add_route "$1" "kube-ops%2Fpull%2F42" live-42.json
}
# pr42 <dossier> <brouillon> [travaux en plus]
pr42() {
  jq --argjson draft "$2" 'map(.draft = $draft)' "$1/github-pulls.json" >"$1/pulls.tmp"
  mv "$1/pulls.tmp" "$1/github-pulls.json"
  write_tasks "$1" "[task(\"s1\"; \"[PLT-552] travail\"; \"pr_opened\") | with_pr(42)
    | .prChecksStatus = \"failing\" ${3:-}]"
}
new_pr42() {
  setup_case "$1" linear-empty.json optio-tasks-empty.json github-pulls-new-head.json
}

# « failing » ancien sur une PR verte : pas de correction, la revue part, aucun appel anonyme.
dir="$(new_pr42 live-green)"
pr42 "$dir" false
live "$dir" .
check_runs "$dir" "[$scope_red]"
run_dispatch "$dir" --apply
expect_rc "$dir" 0 live-green
expect_counter "$dir" fixes 0 live-green
expect_counter "$dir" reviews 1 live-green
grep -Eq 'check-runs|/reviews\?' "$dir/calls.log" && fail "reason=anonymous_read case=live-green"
grep -Fq "at most 30 model requests" <<<"$(body_of "$dir" "/api/tasks")" ||
  fail "reason=missing_review_budget case=live-green"
cases=$((cases + 1))

# Conflit, état inconnu, autre tête, check rouge, brouillon ou réponse vide : la correction reste.
for variant in '.mergeable = false' '.mergeable = null' '.headSha = "cccc"' \
  '.checksStatus = "failing"' '.checksStatus = "pending"' empty draft; do
  dir="$(new_pr42 "live-kept-$cases")"
  if [ "$variant" = draft ]; then
    pr42 "$dir" true
    live "$dir" .
  else
    pr42 "$dir" false
    live "$dir" "$variant"
  fi
  check_runs "$dir" '[run(2; "v1-contract"; "failure")]'
  run_dispatch "$dir" --apply
  expect_rc "$dir" 0 "live-kept $variant"
  expect_counter "$dir" fixes 1 "live-kept $variant"
  expect_counter "$dir" errors 0 "live-kept $variant"
  cases=$((cases + 1))
done

# PR verte : la reprise d'une correction est retirée, celle d'une revue reste.
for variant in "CORRIGE PR-42 1:0" "REVUE PR-42 bbbb2222:1"; do
  dir="$(new_pr42 "live-retry-$cases")"
  pr42 "$dir" false ", task(\"sr\"; \"[${variant%:*}]\"; \"failed\")
    + {errorMessage: \"API Error: 429 usage limit exceeded\", completedAt: \"2026-01-01T00:00:00.000Z\"}"
  live "$dir" .
  run_dispatch "$dir" --apply
  expect_posts "$dir" "/retry" "${variant#*:}" "live-retry $variant"
  cases=$((cases + 1))
done

# Les revues ne sont lues que si le verdict autoriserait une action.
dir="$(new_pr42 reviews-not-read)"
pr42 "$dir" true
check_runs "$dir" "[$scope_red]"
run_dispatch "$dir" --apply
expect_posts "$dir" "/api/tasks" 0 reviews-not-read
grep -q '/reviews?' "$dir/calls.log" && fail "reason=useless_review_read"
cases=$((cases + 1))

# Réponse 200 vide de GitHub : illisible, rien n'est créé.
for file in github-reviews.json github-check-runs.json github-status.json; do
  dir="$(new_pr42 "empty-$file")"
  pr42 "$dir" true
  check_runs "$dir" "[$scope_red]"
  [ "$file" != github-reviews.json ] || check_runs "$dir" '[run(2; "v1-contract"; "failure")]'
  : >"$dir/$file"
  run_dispatch "$dir" --apply
  expect_rc "$dir" 0 "empty-$file"
  expect_posts "$dir" "/api/tasks" 0 "empty-$file"
  cases=$((cases + 1))
done

# Merge réservé à Paul (ligne de la description) : une PR verte n'est pas reprise, son ticket est
# prévenu ; un conflit est repris. Texte long, vide ou absent : reprise. PLT-659 : un check rouge
# d'une PR réservée dont les noms sont illisibles (dépôt privé, aucun jeton) n'est plus repris ;
# le ticket est prévenu (avant : reprise, jusqu'à 3 par PR sur une PR qui attendait Paul).
long='("Texte sans la ligne attendue. Merge réservé à Paul : cité en cours de ligne. " * 4000) + ("\nligne" * 4000)'
for variant in 'passing true "Fait.\n**Merge réservé à Paul** : racine OpenTofu\nSuite"|0 1' \
  'passing true "Merge réservé à Paul : .justfile\r\n"|0 1' \
  "passing true $long + \"\\nMerge réservé à Paul : MANDAT\"|0 1" \
  'failing true "Merge réservé à Paul : .justfile"|0 1' \
  'passing false "Merge réservé à Paul : .justfile"|1 0' \
  "passing true $long|1 0" 'passing true ""|1 0' 'passing true null|1 0'; do
  read -r checks mergeable body <<<"${variant%|*}"
  read -r want notes <<<"${variant##*|}"
  dir="$(new_case "resume-reserved-$cases")"
  harness_tasks "$dir" "$pr98"
  open_pr "$dir" 98 "feat: travail (PLT-552)" false
  jq ".pullRequests[0].body = ($body)" "$dir/optio-prs.json" >"$dir/optio-prs.tmp"
  mv "$dir/optio-prs.tmp" "$dir/optio-prs.json"
  status_of "$dir" 98 open "$checks" "$mergeable"
  followup "$dir" started closes "" 98
  run_dispatch "$dir" --apply
  expect_rc "$dir" 0 "resume-reserved $cases"
  expect_counter "$dir" resumed "$want" "resume-reserved $cases"
  expect_counter "$dir" notices "$notes" "resume-reserved $cases"
  cases=$((cases + 1))
done

# PLT-659 : PR réservée, check rouge, checks lus avec le jeton de lecture. Seule une porte
# d'approbation de Paul (policy-check : approbation de Paul absente) en échec : aucune reprise,
# le ticket est prévenu. Un autre check rouge (semgrep) : la reprise corrige la PR.
for variant in '[run(1; "policy-check"; "failure"), run(2; "tests"; "success")]|0|1|owner' \
  '[run(1; "policy-check"; "failure"), run(2; "semgrep"; "failure")]|1|0|real' \
  '[run(1; "pr-scope-check"; "failure"), run(2; "policy-check"; "failure")]|0|1|both-gates'; do
  IFS='|' read -r runs want notes label <<<"$variant"
  dir="$(new_case "resume-gate-$label")"
  harness_tasks "$dir" "$pr98"
  open_pr "$dir" 98 "feat: travail (PLT-552)" false
  jq '.pullRequests[0].body = "Merge réservé à Paul : hooks"' "$dir/optio-prs.json" >"$dir/optio-prs.tmp"
  mv "$dir/optio-prs.tmp" "$dir/optio-prs.json"
  printf '{"prState":"open","checksStatus":"failing","mergeable":true,"headSha":"%s"}\n' \
    "$(printf 'c%.0s' {1..40})" >"$dir/status-98.json"
  add_route "$dir" "agent-harness%2Fpull%2F98" "status-98.json"
  check_runs "$dir" "$runs"
  followup "$dir" started closes "" 98
  TRIAGE_GITHUB_READ_TOKEN='read-token-659' run_dispatch "$dir" --apply
  expect_rc "$dir" 0 "resume-gate-$label"
  expect_counter "$dir" resumed "$want" "resume-gate-$label"
  expect_counter "$dir" notices "$notes" "resume-gate-$label"
  grep -q "agent-harness/commits/$(printf 'c%.0s' {1..40})/check-runs" "$dir/calls.log" ||
    fail "reason=gate_checks_not_read case=resume-gate-$label"
  if [ "$notes" = 1 ]; then
    grep -l 'mutation OptioNote' "$dir"/body.[0-9]* | xargs grep -Fq "approbation de Paul" ||
      fail "reason=missing_owner_gate_notice case=resume-gate-$label"
  fi
  cases=$((cases + 1))
done

# --- 19 quater. PLT-603 : revue bloquante sur PR verte --------------------------
gate_case_begin "19 quater. PLT-603 : revue bloquante sur PR verte"

green_runs='[run(1; "pr-scope-check"; "success"), run(2; "v1-contract"; "success")]'
rerun_runs="[run(1; \"pr-scope-check\"; \"success\"), $(wi 2 cancelled), $(wi 3 success)]"
quota_fix=', task("c1"; "[CORRIGE PR-42 1]"; "failed")
  + {errorMessage: "API Error: 429 usage limit exceeded", completedAt: "2026-01-01T00:00:00.000Z",
     createdAt: "2026-11-30T04:00:00.000Z"}'
done_review=', task("sr"; "[REVUE PR-42 bbbb2222]"; "needs_attention") + {createdAt: "2026-11-30T03:20:00.000Z"}'

# panel <dossier> <numéro> <dépôt> <programme jq> : le panneau des PR d'Optio.
panel() {
  jq -n --arg url "https://github.com/smadjapaul/$3/pull/$2" \
    '{items: [{facts: ({url: $url, lastPushAt: "2026-11-30T05:00:00Z", reviews: [], comments: []} | '"$4"')}]}' \
    >"$1/inbox.json"
  add_route "$1" /api/pr-inbox inbox.json
}
asked() { printf '.reviews = [{author: "%s", state: "changes_requested", submittedAt: "2026-11-30T%s:00Z"}]' "$1" "$2"; }
# blocking_case <nom> <brouillon> <failing|passing> <live|-> <checks> <tâches en plus>
blocking_case() {
  dir="$(new_pr42 "$1")"
  pr42 "$dir" "$2" "| .prChecksStatus = \"$3\" $6"
  [ "$4" = - ] || live "$dir" "$4"
  check_runs "$dir" "$5"
  followup "$dir" started none "" 42
  eval "${7:-}"
  run_dispatch "$dir" --apply
  expect_rc "$dir" 0 "$1"
  cases=$((cases + 1))
}

# Brouillon refusé par sa revue, checks verts : la correction part, sa consigne ne s'arrête pas au vert.
blocking_case blocked-draft true passing . "$green_runs" "$done_review"
expect_counter "$dir" fixes 1 blocked-draft
grep -Fq "Green checks never clear a blocking review" <<<"$(body_of "$dir" "/api/tasks")" ||
  fail "reason=missing_blocking_consigne case=blocked-draft"
# PLT-682 : la correction d'un dépôt admis en Pi part en Pi ; sans admission, elle reste sur Claude Code.
dir="$(new_pr42 pi-fix)"
pr42 "$dir" true "| .prChecksStatus = \"passing\" $done_review"
live "$dir" .
check_runs "$dir" "$green_runs"
followup "$dir" started none "" 42
pi_release_fixture agent-harness | jq '.repos += [{name: "kube-ops", factory_profile: "harness", factory_merge: "policy", entrypoint: "AGENTS.md"}]
  | .pi.admit = ["kube-ops"]' >"$dir/release.json"
run_dispatch "$dir" --pi-release "$dir/release.json"
expect_rc "$dir" 0 pi-fix
jq -e '.fixes | length == 1 and (.[0].agentType == "pi") and (.[0].pi.profile == "harness")' \
  <<<"$(actions_of "$dir")" >/dev/null ||
  fail "reason=pi_fix_not_pi actions=$(actions_of "$dir")"
run_dispatch "$dir"
jq -e '.fixes | length == 1 and (.[0] | has("agentType") | not)' <<<"$(actions_of "$dir")" >/dev/null ||
  fail "reason=claude_fix_has_agent_type actions=$(actions_of "$dir")"
cases=$((cases + 1))
# Même brouillon, correction arrêtée par le quota : elle est reprise, sauf si Paul l'a revu.
blocking_case blocked-draft-retry true passing . "$green_runs" "$done_review $quota_fix"
expect_posts "$dir" "/retry" 1 blocked-draft-retry
dir="$(new_pr42 blocked-draft-owner)"
pr42 "$dir" true "| .prChecksStatus = \"passing\" $done_review $quota_fix"
printf '%s\n' "$(paul CHANGES_REQUESTED)" >"$dir/github-reviews.json"
check_runs "$dir" "$green_runs"
run_dispatch "$dir" --apply
expect_posts "$dir" "/retry" 0 blocked-draft-owner
expect_posts "$dir" "/api/tasks" 0 blocked-draft-owner
cases=$((cases + 1))
# PR prête, verte, revue « request changes » : ni la correction ni sa reprise ne sont retirées.
changes='.reviewStatus = "changes_requested"'
blocking_case blocked-ready false failing "$changes" "$green_runs" ""
expect_counter "$dir" fixes 1 blocked-ready
blocking_case blocked-ready-retry false failing "$changes" "$green_runs" "$quota_fix"
expect_posts "$dir" "/retry" 1 blocked-ready-retry

# Check annulé puis rejoué : Optio dit « failing », GitHub est vert. Aucune correction.
blocking_case rerun-green false failing '.checksStatus = "failing"' "$rerun_runs" ""
expect_counter "$dir" fixes 0 rerun-green
expect_counter "$dir" reviews 1 rerun-green
for variant in "$changes" '.mergeable = false'; do
  blocking_case "rerun-kept-$cases" false failing "$variant | .checksStatus = \"failing\"" "$rerun_runs" ""
  expect_counter "$dir" fixes 1 "rerun-kept $variant"
done
dir="$(new_pr42 rerun-status)"
pr42 "$dir" false
live "$dir" '.checksStatus = "failing"'
check_runs "$dir" "$rerun_runs"
printf '{"statuses":[{"context":"autre","state":"failure"}]}\n' >"$dir/github-status.json"
run_dispatch "$dir" --apply
expect_counter "$dir" fixes 1 rerun-status
cases=$((cases + 1))

# Revue finie sur la tête, PR prête toujours ouverte : un avis, une seule fois.
blocking_case review-stuck false passing - "$green_runs" "$done_review"
expect_counter "$dir" notices 1 review-stuck
expect_posts "$dir" "/api/tasks" 0 review-stuck
grep -hq 'revue terminée sur la tête actuelle sans merge' "$dir"/body.* || fail "reason=missing_review_notice"
followup "$dir" started none "optio-dispatch, blocage PLT-552 revue #42 bbbb2222 : déjà dit" 42
run_dispatch "$dir" --apply
expect_counter "$dir" notices 0 review-stuck-once
turns=', task("sr"; "[REVUE PR-42 bbbb2222]"; "failed") + {errorMessage: "error_max_turns"}'
blocking_case review-turns false passing - "$green_runs" "$turns"
expect_counter "$dir" notices 1 review-turns
# Reprise de la revue attendue, revue ou correction en cours, autre tête, checks rouges : aucun avis.
for extra in \
  ', task("sr"; "[REVUE PR-42 bbbb2222]"; "failed") + {errorMessage: "API Error: 429 usage limit exceeded", completedAt: "2026-01-01T00:00:00.000Z"}' \
  ', task("sr"; "[REVUE PR-42 bbbb2222]"; "running")' \
  "$done_review, task(\"c1\"; \"[CORRIGE PR-42 1]\"; \"running\")" \
  ', task("sr"; "[REVUE PR-42 cccc3333]"; "needs_attention")'; do
  blocking_case "review-quiet-$cases" false passing - "$green_runs" "$extra"
  expect_counter "$dir" notices 0 "review-quiet $cases"
done
blocking_case review-quiet-red false failing - '[run(2; "v1-contract"; "failure")]' "$done_review"
expect_counter "$dir" notices 0 review-quiet-red

# Autres dépôts : PR verte avec demande de changement, merge réservé compris : reprise.
dir="$(new_case resume-changes-reserved)"
harness_tasks "$dir" "$pr98"
open_pr "$dir" 98 "feat: travail (PLT-552)" false
jq '.pullRequests[0].body = "Merge réservé à Paul : hooks"' "$dir/optio-prs.json" >"$dir/optio-prs.tmp"
mv "$dir/optio-prs.tmp" "$dir/optio-prs.json"
status_of "$dir" 98 open passing
jq "$changes" "$dir/status-98.json" >"$dir/status.tmp" && mv "$dir/status.tmp" "$dir/status-98.json"
run_dispatch "$dir" --apply
expect_counter "$dir" resumed 1 resume-changes-reserved
grep -Fq "conflit ou revue bloquante" <<<"$(body_of "$dir" "/api/tasks")" ||
  fail "reason=missing_blocking_resume case=resume-changes-reserved"
cases=$((cases + 1))
dir="$(new_case website-changes)"
website_repos "$dir"
website_tasks "$dir" '[task("w98"; "[PLT-552] travail"; "pr_opened") | own(98)]'
open_website_pr "$dir" 98 "feat: travail (PLT-552)" false
website_status "$dir" 98 open passing
jq "$changes" "$dir/status-website-98.json" >"$dir/status.tmp" &&
  mv "$dir/status.tmp" "$dir/status-website-98.json"
run_dispatch "$dir" --apply
expect_counter "$dir" resumed 1 website-changes
body="$(body_of "$dir" "/api/tasks")"
grep -Fq "tu ne merges pas" <<<"$body" || fail "reason=missing_no_merge_resume case=website-changes"
grep -Fq "revue bloquante" <<<"$body" || fail "reason=missing_blocking_resume case=website-changes"
cases=$((cases + 1))

# --- 19 quinquies. PLT-603 : aucun refus sans suite ----------------------------
gate_case_begin "19 quinquies. PLT-603 : aucun refus sans suite"

verdict() { printf '[{"user":{"login":"%s"},"body":"%s défaut"}]\n' "$2" "$3" >"$1/github-comments.json"
  add_route "$1" '/comments?per_page=' github-comments.json; }
done_fix() { printf ', task("c%s"; "[CORRIGE PR-42 %s]"; "completed")' "$1" "$1"; }
three_fixes="$(done_fix 1)$(done_fix 2)$(done_fix 3)"
turns_fix=', task("c1"; "[CORRIGE PR-42 1]"; "failed") + {errorMessage: "error_max_turns"}'

# Brouillon refusé, correction finie sans résultat : la suivante ; au plafond, un seul avis.
blocking_case again-turns true passing - "$green_runs" "$done_review $turns_fix"
expect_counter "$dir" fixes 1 again-turns
expect_counter "$dir" notices 0 again-turns
blocking_case again-ceiling true passing - "$green_runs" "$done_review $three_fixes"
expect_counter "$dir" fixes 0 again-ceiling
expect_counter "$dir" notices 1 again-ceiling
grep -hq 'non levé après 3 corrections' "$dir"/body.* || fail "reason=missing_ceiling_notice"
# Tête changée, brouillon sans suite ; correction en attente d'une intervention : un avis.
blocking_case again-new-head true passing - "$green_runs" \
  "$(done_fix 1), task(\"sr\"; \"[REVUE PR-42 cccc3333]\"; \"needs_attention\")"
expect_counter "$dir" notices 1 again-new-head
blocking_case again-stuck true passing - "$green_runs" \
  "$done_review, task(\"c1\"; \"[CORRIGE PR-42 1]\"; \"needs_attention\")"
expect_counter "$dir" fixes 0 again-stuck
expect_counter "$dir" notices 1 again-stuck

# Demande de changement sur une PR prête dite verte : correction, aucune revue ni reprise de revue.
trusted_panel='panel "$dir" 42 kube-ops "$(asked SmadjaPaul 06:00)"'
blocking_case changes-passing false passing "$changes" "$green_runs" "" "$trusted_panel"
expect_counter "$dir" fixes 1 changes-passing
expect_counter "$dir" reviews 0 changes-passing
quota_review=', task("sr"; "[REVUE PR-42 bbbb2222]"; "failed")
  + {errorMessage: "API Error: 429 usage limit exceeded", completedAt: "2026-01-01T00:00:00.000Z"}'
blocking_case changes-review-retry false passing "$changes" "$green_runs" "$quota_review" "$trusted_panel"
expect_posts "$dir" "/retry" 0 changes-review-retry
blocking_case changes-ceiling false passing "$changes" "$green_runs" "$three_fixes" "$trusted_panel"
expect_counter "$dir" reviews 0 changes-ceiling
expect_counter "$dir" fixes 0 changes-ceiling
expect_counter "$dir" notices 1 changes-ceiling

# Verdict écrit en commentaire après la revue de la tête : factory ou Paul seulement.
for variant in 'homelab-optio-factory[bot]|**[CHANGES REQUESTED]** **[MERGE RÉSERVÉ À PAUL]**|1|0' \
  'SmadjaPaul|**[CHANGES REQUESTED]**|1|0' 'intrus|**[CHANGES REQUESTED]**|0|1' \
  'homelab-optio-factory[bot]|**[MERGE RÉSERVÉ À PAUL]**|1|0' \
  'homelab-optio-factory[bot]|**[MERGE RÉSERVÉ À PAUL]** sans défaut bloquant|0|1'; do
  IFS='|' read -r author mark want notes <<<"$variant"
  dir="$(new_pr42 "verdict-$cases")"
  pr42 "$dir" false "| .prChecksStatus = \"passing\" $done_review"
  verdict "$dir" "$author" "$mark"
  check_runs "$dir" "$green_runs"
  live "$dir" .
  followup "$dir" started none "" 42
  run_dispatch "$dir" --apply
  expect_counter "$dir" fixes "$want" "verdict $variant"
  expect_counter "$dir" notices "$notes" "verdict $variant"
  cases=$((cases + 1))
done

# Reprises illisibles (Linear) : aucun avis qui affirmerait que rien n'est prévu.
dir="$(new_pr42 unread-retries)"
pr42 "$dir" false "| .prChecksStatus = \"passing\" $quota_review"
printf '{"errors":[{"message":"x"}]}\n' >"$dir/linear-retry.json"
write_tasks "$dir" "[task(\"s1\"; \"[PLT-552] travail\"; \"pr_opened\") | with_pr(42) $quota_review,
  task(\"t9\"; \"[PLT-999] autre\"; \"failed\")]"
followup "$dir" started none "" 42
run_dispatch "$dir" --apply
expect_counter "$dir" notices 0 unread-retries
cases=$((cases + 1))

# Autre dépôt, brouillon : repris sur la demande d'un autre que Paul seulement.
inbox() {
  jq -n --arg author "$2" '{items: [{facts: {url: "https://github.com/SmadjaPaul/agent-harness/pull/98",
    reviews: [{author: $author, state: "changes_requested"}]}}]}' >"$1/inbox.json"
  add_route "$1" /api/pr-inbox inbox.json
}
for variant in 'relecteur 1' 'SmadjaPaul 0' '- 0'; do
  read -r author want <<<"$variant"
  dir="$(new_case "draft-changes-$cases")"
  harness_tasks "$dir" "$pr98"
  open_pr "$dir" 98 "feat: travail (PLT-552)" true
  status_of "$dir" 98 open passing
  jq "$changes" "$dir/status-98.json" >"$dir/status.tmp" && mv "$dir/status.tmp" "$dir/status-98.json"
  [ "$author" = - ] || inbox "$dir" "$author"
  run_dispatch "$dir" --apply
  expect_counter "$dir" resumed "$want" "draft-changes $author"
  expect_counter "$dir" errors 0 "draft-changes $author"
  cases=$((cases + 1))
done

# PR verte réservée : le verdict en commentaire d'un dépôt public est repris ; sur un dépôt
# privé il n'est pas lu, et l'avis le dit.
dir="$(new_case ready-unread)"
website_repos "$dir"
website_tasks "$dir" '[task("w98"; "[PLT-552] travail"; "pr_opened") | own(98)]'
open_website_pr "$dir" 98 "feat: travail (PLT-552)" false
website_status "$dir" 98 open passing
followup "$dir" started none
run_dispatch "$dir" --apply
grep -hq 'Commentaires de la PR non lus' "$dir"/body.* || fail "reason=missing_unread_warning"
grep -q '/issues/' "$dir/calls.log" && fail "reason=private_comment_read"
cases=$((cases + 1))
provider=https://github.com/smadjapaul/terraform-provider-polyfin
for variant in '**[CHANGES REQUESTED]** 1' '**[APPROVED]** 0'; do
  want="${variant##* }"
  mark="${variant% *}"
  dir="$(new_case "public-verdict-$cases")"
  write_tasks "$dir" "[task(\"p\"; \"[PLT-552] travail\"; \"pr_opened\") + {repoUrl: \"$provider\", prNumber: 98,
    prUrl: \"$provider/pull/98\", createdAt: \"2026-01-01T01:00:00.000Z\"}]"
  jq --arg repo "$provider" '.pullRequests += [{number: 98, title: "t (PLT-552)", draft: false,
    url: ($repo + "/pull/98"), headSha: "cccc3333dddd", createdAt: "2026-01-01T01:10:00Z",
    body: "Merge réservé à Paul : MANDAT", repo: {repoUrl: $repo}}]' "$dir/optio-prs.json" >"$dir/prs.tmp"
  mv "$dir/prs.tmp" "$dir/optio-prs.json"
  jq -n '{prState: "open", checksStatus: "passing", mergeable: true, headSha: "cccc3333dddd"}' >"$dir/tf.json"
  add_route "$dir" "terraform-provider-polyfin%2Fpull%2F98" tf.json
  verdict "$dir" SmadjaPaul "$mark"
  followup "$dir" started none "" 98
  run_dispatch "$dir" --apply
  expect_counter "$dir" resumed "$want" "public-verdict $mark"
  cases=$((cases + 1))
done

# --- 19 sexies. PLT-603 : auteurs, demandes dépassées et lectures bornées -------
gate_case_begin "19 sexies. PLT-603 : auteurs, demandes dépassées et lectures bornées"

fix_after=', task("c1"; "[CORRIGE PR-42 1]"; "completed") + {createdAt: "2026-11-30T04:30:00.000Z"}'

# nom | auteur | heure de la demande | tâches | corrections | avis | texte de l'avis
for variant in "foreign|intrus|06:00||0|1|d un tiers" \
  "trusted|homelab-optio-factory[bot]|06:00||1|0|" \
  "bare-login|homelab-optio-factory|06:00||0|1|d un tiers" \
  "unfixed|SmadjaPaul|04:00||1|0|" \
  "stale|SmadjaPaul|04:00|$fix_after|0|1|antérieure à la tête corrigée" \
  "not-pushed|SmadjaPaul|06:00|$fix_after|1|0|"; do
  IFS='|' read -r name author at extra want notes text <<<"$(tr '\n' ' ' <<<"$variant")"
  dir="$(new_pr42 "request-$name")"
  pr42 "$dir" false "| .prChecksStatus = \"passing\" $extra"
  panel "$dir" 42 kube-ops "$(asked "$author" "$at")"
  live "$dir" "$changes"
  check_runs "$dir" "$green_runs"
  followup "$dir" started none "" 42
  run_dispatch "$dir" --apply
  expect_rc "$dir" 0 "request-$name"
  expect_counter "$dir" fixes "$want" "request-$name"
  expect_counter "$dir" reviews 0 "request-$name"
  expect_counter "$dir" notices "$notes" "request-$name"
  [ -z "${text% }" ] || grep -hq "${text% }" "$dir"/body.* || fail "reason=missing_notice case=request-$name"
  cases=$((cases + 1))
done

# Ancien avis réservé avec défaut, refus dépassé, verdict illisible, panneau sans avis.
reviewed_case() {
  dir="$(new_pr42 "$1")"
  pr42 "$dir" false "| .prChecksStatus = \"passing\" $done_review"
  check_runs "$dir" "$green_runs"
  live "$dir" .
  followup "$dir" started none "" 42
}
old='[{"user":{"login":"SmadjaPaul"},"body":"**[MERGE RÉSERVÉ À PAUL]**\nDéfaut : x","created_at":"2026-11-30T06:00:00Z"}]'
reviewed_case old-reserved
printf '%s\n' "$old" >"$dir/github-comments.json"
run_dispatch "$dir" --apply
expect_counter "$dir" fixes 1 old-reserved
cases=$((cases + 1))
# M2 : l'avis réservé nu, que la consigne de main fait poster sans défaut, ne refuse rien.
for variant in "clean-bare|J ai vérifié le diff et les tests." "clean-none|Aucun défaut bloquant." \
  "clean-list|Défauts : aucun." "clean-english|No blocking defect found."; do
  reviewed_case "${variant%%|*}"
  jq -n --arg text "${variant#*|}" '[{user: {login: "SmadjaPaul"},
    body: ("**[MERGE RÉSERVÉ À PAUL]**\n" + $text), created_at: "2026-11-30T06:00:00Z"}]' >"$dir/github-comments.json"
  add_route "$dir" '/comments?per_page=' github-comments.json
  run_dispatch "$dir" --apply
  expect_counter "$dir" fixes 0 "${variant%%|*}"
  cases=$((cases + 1))
done
# Aucun défaut sur un point, un défaut sur un autre : le refus tient.
reviewed_case mixed-defect
jq -n '[{user: {login: "SmadjaPaul"}, created_at: "2026-11-30T06:00:00Z",
  body: "**[MERGE RÉSERVÉ À PAUL]**\nAucun défaut de style.\n- Défaut : le test ne tourne pas."}]' >"$dir/github-comments.json"
add_route "$dir" '/comments?per_page=' github-comments.json
run_dispatch "$dir" --apply
expect_counter "$dir" fixes 1 mixed-defect
cases=$((cases + 1))

reviewed_case comments-unreadable
printf '403\n' >"$dir/github-comments.json.status"
run_dispatch "$dir" --apply
expect_rc "$dir" 0 comments-unreadable
expect_posts "$dir" "/api/tasks" 0 comments-unreadable
expect_counter "$dir" notices 0 comments-unreadable
cases=$((cases + 1))
reviewed_case no-trusted-comment
panel "$dir" 42 kube-ops '.comments = [{author: "intrus", at: "2026-11-30T06:00:00Z"}]'
run_dispatch "$dir" --apply
grep -q '/issues/42/comments' "$dir/calls.log" && fail "reason=useless_comment_read"
expect_counter "$dir" notices 1 no-trusted-comment
cases=$((cases + 1))

# Huit PR prêtes revues : deux lectures au plus par passage sur le dépôt principal.
dir="$(new_pr42 comment-budget)"
jq '[range(41; 49) as $n | .[0] | .number = $n]' "$dir/github-pulls.json" >"$dir/pulls.tmp"
mv "$dir/pulls.tmp" "$dir/github-pulls.json"
write_tasks "$dir" '[range(41; 49) as $n
  | (task("s\($n)"; "[PLT-\($n)] travail"; "pr_opened") | with_pr($n)),
    task("r\($n)"; "[REVUE PR-\($n) bbbb2222]"; "needs_attention")]'
run_dispatch "$dir" --apply
expect_rc "$dir" 0 comment-budget
[[ "$(grep -c '/comments?per_page=' "$dir/calls.log")" == 2 ]] || fail "reason=comment_budget"
expect_posts "$dir" "/api/tasks" 0 comment-budget
cases=$((cases + 1))

# Dépôt public, PR verte réservée : refus antérieur à la tête signalé sans reprise ; illisible :
# ni reprise ni avis ; demande d un tiers : avis, aucune reprise.
provider_case() {
  dir="$(new_case "$1")"
  write_tasks "$dir" "[task(\"p\"; \"[PLT-552] travail\"; \"pr_opened\") + {repoUrl: \"$provider\", prNumber: 98,
    prUrl: \"$provider/pull/98\", createdAt: \"2026-01-01T01:00:00.000Z\"}]"
  jq --arg repo "$provider" '.pullRequests += [{number: 98, title: "t (PLT-552)", draft: false,
    url: ($repo + "/pull/98"), headSha: "cccc3333dddd", createdAt: "2026-01-01T01:10:00Z",
    body: "Merge réservé à Paul : MANDAT", repo: {repoUrl: $repo}}]' "$dir/optio-prs.json" >"$dir/prs.tmp"
  mv "$dir/prs.tmp" "$dir/optio-prs.json"
  jq -n "{prState: \"open\", checksStatus: \"passing\", mergeable: true, headSha: \"cccc3333dddd\"} | $2" >"$dir/tf.json"
  add_route "$dir" "terraform-provider-polyfin%2Fpull%2F98" tf.json
  followup "$dir" started none "" 98
}
provider_case provider-stale .
panel "$dir" 98 terraform-provider-polyfin '.comments = [{author: "SmadjaPaul", at: "2026-11-30T04:00:00Z"}]'
printf '[{"user":{"login":"SmadjaPaul"},"body":"**[CHANGES REQUESTED]** x","created_at":"2026-11-30T04:00:00Z"}]\n' \
  >"$dir/github-comments.json"
run_dispatch "$dir" --apply
expect_counter "$dir" resumed 0 provider-stale
expect_counter "$dir" notices 1 provider-stale
grep -hq 'précède la tête actuelle' "$dir"/body.* || fail "reason=missing_stale_warning"
cases=$((cases + 1))
provider_case provider-unreadable .
printf '403\n' >"$dir/github-comments.json.status"
run_dispatch "$dir" --apply
expect_counter "$dir" resumed 0 provider-unreadable
expect_counter "$dir" notices 0 provider-unreadable
cases=$((cases + 1))
provider_case provider-foreign "$changes"
panel "$dir" 98 terraform-provider-polyfin "$(asked intrus 06:00)"
run_dispatch "$dir" --apply
expect_counter "$dir" resumed 0 provider-foreign
expect_counter "$dir" notices 1 provider-foreign
grep -hq 'Un tiers demande un changement' "$dir"/body.* || fail "reason=missing_foreign_warning"
cases=$((cases + 1))

# L1 : le panneau Optio rend l'App sans « [bot] » ni type. Ce nom nu ne dicte rien, mais il
# fait lire les commentaires : GitHub y donne le nom exact, avec « [bot] ».
reviewed_case bare-reader
panel "$dir" 42 kube-ops '.comments = [{author: "homelab-optio-factory", at: "2026-11-30T06:00:00Z"}]'
verdict "$dir" 'homelab-optio-factory[bot]' '**[CHANGES REQUESTED]**'
run_dispatch "$dir" --apply
expect_counter "$dir" fixes 1 bare-reader
cases=$((cases + 1))

# --- 19 septies. PLT-603 : ni famine ni correction perdue ----------------------
gate_case_begin "19 septies. PLT-603 : ni famine ni correction perdue"

# Trois PR de fournisseur réservées et un refus en commentaire sur kube-ops : la correction part.
reviewed_case starved
verdict "$dir" SmadjaPaul '**[CHANGES REQUESTED]**'
write_tasks "$dir" "[task(\"s1\"; \"[PLT-552] travail\"; \"pr_opened\") | with_pr(42) $done_review]
  + [range(96; 99) as \$n | task(\"p\\(\$n)\"; \"[PLT-\\(\$n)] travail\"; \"pr_opened\")
     + {repoUrl: \"$provider\", prNumber: \$n, prUrl: \"$provider/pull/\\(\$n)\",
        createdAt: \"2026-01-01T01:00:00.000Z\"}]"
for n in 96 97 98; do
  jq --arg repo "$provider" --argjson n "$n" '.pullRequests += [{number: $n, title: "t", draft: false,
    url: ($repo + "/pull/\($n)"), headSha: "cccc3333dddd", createdAt: "2026-01-01T01:10:00Z",
    body: "Merge réservé à Paul : MANDAT", repo: {repoUrl: $repo}}]' "$dir/optio-prs.json" >"$dir/prs.tmp"
  mv "$dir/prs.tmp" "$dir/optio-prs.json"
  jq -n '{prState: "open", checksStatus: "passing", mergeable: true, headSha: "cccc3333dddd"}' \
    >"$dir/tf$n.json"
  add_route "$dir" "terraform-provider-polyfin%2Fpull%2F$n" "tf$n.json"
done
run_dispatch "$dir" --apply
expect_rc "$dir" 0 starved
expect_counter "$dir" fixes 1 starved
[[ "$(grep -c 'terraform-provider-polyfin/issues/.*/comments' "$dir/calls.log")" == 1 ]] ||
  fail "reason=provider_budget case=starved"
cases=$((cases + 1))

# Demande écartée (tiers, dépassée, auteurs illisibles) : check rouge et conflit restent corrigés ;
# PR verte : aucune revue.
red_runs='[run(1; "pr-scope-check"; "success"), run(2; "v1-contract"; "failure")]'
for who in 'intrus|04:00|' "SmadjaPaul|04:00|$fix_after" '-|-|'; do
  IFS='|' read -r author at extra <<<"$(tr '\n' ' ' <<<"$who")"
  for state in 'failing|red|1' 'conflict|green|1' 'passing|green|0'; do
    IFS='|' read -r checks runs want <<<"$state"
    dir="$(new_pr42 "aside-$cases")"
    filter="| .prChecksStatus = \"$checks\""
    [ "$checks" != conflict ] || filter='| .prChecksStatus = "passing" | .conflicts = true'
    pr42 "$dir" false "$filter ${extra% }"
    [ "$author" = - ] || panel "$dir" 42 kube-ops "$(asked "$author" "$at")"
    live "$dir" "$changes"
    [ "$checks" != conflict ] || live "$dir" "$changes | .mergeable = false"
    [ "$runs" != red ] || live "$dir" "$changes | .checksStatus = \"failing\""
    if [ "$runs" = red ]; then check_runs "$dir" "$red_runs"; else check_runs "$dir" "$green_runs"; fi
    followup "$dir" started none "" 42
    run_dispatch "$dir" --apply
    expect_rc "$dir" 0 "aside $author $checks"
    expect_counter "$dir" fixes "$want" "aside $author $checks"
    expect_counter "$dir" reviews 0 "aside $author $checks"
    cases=$((cases + 1))
  done
done

# Auteurs illisibles sur un autre dépôt public, PR verte : la demande ne dicte aucune reprise.
provider_case provider-unknown "$changes"
run_dispatch "$dir" --apply
expect_rc "$dir" 0 provider-unknown
expect_counter "$dir" resumed 0 provider-unknown
cases=$((cases + 1))
# Même demande, check rouge : la correction n'est pas perdue.
provider_case provider-unknown-red "$changes | .checksStatus = \"failing\""
run_dispatch "$dir" --apply
expect_counter "$dir" resumed 1 provider-unknown-red
cases=$((cases + 1))
# Une demande d'un tiers ne masque pas le refus en commentaire de Paul sur une tête revue.
reviewed_case foreign-and-refusal
panel "$dir" 42 kube-ops "$(asked intrus 06:00)"' | .comments = [{author: "SmadjaPaul", at: "2026-11-30T06:00:00Z"}]'
live "$dir" "$changes"
verdict "$dir" SmadjaPaul '**[CHANGES REQUESTED]**'
run_dispatch "$dir" --apply
expect_counter "$dir" fixes 1 foreign-and-refusal
expect_counter "$dir" reviews 0 foreign-and-refusal
cases=$((cases + 1))

# Panneau mal formé : le passage continue.
reviewed_case broken-panel
printf '{"items":[null,"x",{"facts":"y"},{"facts":{"url":1,"reviews":["z",{"author":2}],"comments":3}}]}\n' \
  >"$dir/inbox.json"
add_route "$dir" /api/pr-inbox inbox.json
run_dispatch "$dir" --apply
expect_rc "$dir" 0 broken-panel
cases=$((cases + 1))

# kube-ops : refus antérieur à la tête, revue de la tête finie sans avis plus récent : corrigé.
reviewed_case old-refusal
panel "$dir" 42 kube-ops '.comments = [{author: "SmadjaPaul", at: "2026-11-30T04:00:00Z"}]'
printf '[{"user":{"login":"SmadjaPaul"},"body":"**[CHANGES REQUESTED]** x","created_at":"2026-11-30T04:00:00Z"}]\n' \
  >"$dir/github-comments.json"
run_dispatch "$dir" --apply
expect_counter "$dir" fixes 1 old-refusal
cases=$((cases + 1))

# Un premier avis « merge attendu » ne masque pas l'avertissement suivant.
provider_case warning-after-ready .
followup "$dir" started none "optio-dispatch, PR prête, merge attendu : terraform-provider-polyfin#98 : déjà dit" 98
panel "$dir" 98 terraform-provider-polyfin '.comments = [{author: "SmadjaPaul", at: "2026-11-30T04:00:00Z"}]'
printf '[{"user":{"login":"SmadjaPaul"},"body":"**[CHANGES REQUESTED]** x","created_at":"2026-11-30T04:00:00Z"}]\n' \
  >"$dir/github-comments.json"
run_dispatch "$dir" --apply
expect_counter "$dir" notices 1 warning-after-ready
cases=$((cases + 1))

# --- 23. PLT-651 : une tâche figée libère sa place et laisse un avis -----------
gate_case_begin "23. PLT-651 : une tâche figée libère sa place et laisse un avis"

# Deux tickets : PLT-900 a une tâche, PLT-901 est un candidat à une place.
stale_case() {
  local d
  d="$(setup_case "$1" linear-empty.json optio-tasks-empty.json github-pulls-empty.json)"
  jq -n '{data: {issues: {nodes: [
    {id: "uuid-900", identifier: "PLT-900", title: "Reprise du graphique de latence",
     description: "Reprise du graphique de latence.\n\nDépôt: kube-ops\n",
     priority: 1, createdAt: "2026-01-01T00:00:00.000Z",
     url: "https://linear.app/boule/issue/PLT-900",
     labels: {nodes: [{name: "wip:optio"}]}, assignee: null, relations: {nodes: []}},
    {id: "uuid-901", identifier: "PLT-901", title: "Reprise du graphique de latence",
     description: "Reprise du graphique de latence.\n\nDépôt: kube-ops\n",
     priority: 1, createdAt: "2026-01-01T00:00:00.000Z",
     url: "https://linear.app/boule/issue/PLT-901",
     labels: {nodes: [{name: "wip:optio"}]}, assignee: null, relations: {nodes: []}}
  ]}}}' >"$d/linear.json"
  printf '{"data":{"commentCreate":{"success":true}}}\n' >"$d/linear-write.json"
  printf '%s' "$d"
}

# Le ticket de la tâche figée, avec ses commentaires.
stale_ticket() {
  local dir=$1 comment=${2:-}
  jq -n --arg comment "$comment" '{data: {issues: {nodes: [
    {id: "uuid-900", identifier: "PLT-900", state: {type: "started"},
     comments: {nodes: (if $comment == "" then [] else [{body: $comment}] end)}}]}}}' \
    >"$dir/linear-stale.json"
}

# Une tâche de PLT-900, sans activité depuis <durée> secondes (démarrée 2 jours avant).
stale_task() {
  write_tasks "$1" "def ago(\$s): now - \$s | floor | todate;
    [task(\"s1\"; \"[PLT-900] travail\"; \"${3:-running}\")
     + {startedAt: ago(172800), lastActivityAt: ago($2)}]"
}

# La tâche figée ne prend plus de place : PLT-901 reçoit une tâche, et PLT-900
# reçoit un avis unique. Sans --apply, l'avis est seulement prévu.
dir="$(stale_case stale-dry)"
stale_task "$dir" 14400
stale_ticket "$dir"
run_dispatch "$dir" --slots 1
expect_rc "$dir" 0 stale-dry
jq -e '(.tasks | length) == 1 and .tasks[0].identifier == "PLT-901"' <<<"$(actions_of "$dir")" >/dev/null ||
  fail "reason=missing_freed_place actions=$(actions_of "$dir")"
jq -e '.notices | length == 1' <<<"$(actions_of "$dir")" >/dev/null ||
  fail "reason=missing_planned_notice actions=$(actions_of "$dir")"
expect_writes "$dir" 0 0 stale-dry
cases=$((cases + 1))

dir="$(stale_case stale-apply)"
stale_task "$dir" 14400
stale_ticket "$dir"
run_dispatch "$dir" --apply --slots 1
expect_rc "$dir" 0 stale-apply
expect_counter "$dir" created 1 stale-apply
expect_counter "$dir" notices 1 stale-apply
# La tâche figée n'est ni annulée ni relancée : le geste reste humain.
expect_counter "$dir" cancelled 0 stale-apply
expect_counter "$dir" retried 0 stale-apply
expect_posts "$dir" "/cancel" 0 stale-apply
expect_posts "$dir" "/retry" 0 stale-apply
body="$(body_of "$dir" "/api/tasks")"
jq -e '.title == "[PLT-901] Reprise du graphique de latence"' <<<"$body" >/dev/null ||
  fail "reason=unexpected_created_title case=stale-apply body=$body"
note="$(note_of "$dir")"
grep -Fq "optio-dispatch, tâche figée" <<<"$note" || fail "reason=missing_stale_marker case=stale-apply"
grep -Fq "PLT-900" <<<"$note" || fail "reason=missing_stale_ticket case=stale-apply"
grep -Fq "s1" <<<"$note" || fail "reason=missing_stale_task case=stale-apply"
grep -Fq "running" <<<"$note" || fail "reason=missing_stale_state case=stale-apply"
grep -Fq "4 h" <<<"$note" || fail "reason=missing_stale_age case=stale-apply"
cases=$((cases + 1))

# Une tâche jeune garde sa place : aucun autre ticket n'est pris, aucun avis.
dir="$(stale_case stale-young)"
stale_task "$dir" 600
stale_ticket "$dir"
run_dispatch "$dir" --apply --slots 1
expect_rc "$dir" 0 stale-young
expect_counter "$dir" created 0 stale-young
expect_counter "$dir" notices 0 stale-young
expect_posts "$dir" "/api/tasks" 0 stale-young
expect_writes "$dir" 0 0 stale-young
cases=$((cases + 1))

# L'avis déjà posé sur le ticket fait taire le passage ; la place reste libérée.
dir="$(stale_case stale-noticed)"
stale_task "$dir" 14400
stale_ticket "$dir" 'optio-dispatch, tâche figée : PLT-900, tâche s1 (running). déjà dit'
run_dispatch "$dir" --apply --slots 1
expect_rc "$dir" 0 stale-noticed
expect_counter "$dir" notices 0 stale-noticed
expect_counter "$dir" created 1 stale-noticed
expect_writes "$dir" 0 0 stale-noticed
jq -e '.notices == []' <<<"$(actions_of "$dir")" >/dev/null ||
  fail "reason=stale_replanned actions=$(actions_of "$dir")"
cases=$((cases + 1))

# Deux tâches figées du même ticket : un seul avis, qui cite les deux.
dir="$(stale_case stale-twice)"
write_tasks "$dir" 'def ago($s): now - $s | floor | todate;
  [task("s1"; "[PLT-900] travail"; "running") + {lastActivityAt: ago(14400)},
   task("s2"; "[PLT-900] autre travail"; "running") + {lastActivityAt: ago(18000)}]'
stale_ticket "$dir"
run_dispatch "$dir" --apply --slots 1
expect_rc "$dir" 0 stale-twice
expect_counter "$dir" notices 1 stale-twice
note="$(note_of "$dir")"
grep -Fq "s1" <<<"$note" || fail "reason=missing_first_stale_task case=stale-twice"
grep -Fq "s2" <<<"$note" || fail "reason=missing_second_stale_task case=stale-twice"
cases=$((cases + 1))

# Une tâche sans date lisible garde sa place : rien n'est daté, rien n'est dit.
# Un avis sur la première tâche ne fait pas taire la seconde.
dir="$(stale_case stale-second)"
write_tasks "$dir" 'def ago($s): now - $s | floor | todate;
  [task("s1"; "[PLT-900] travail"; "running") + {lastActivityAt: ago(14400)},
   task("s2"; "[PLT-900] autre travail"; "running") + {lastActivityAt: ago(18000)}]'
stale_ticket "$dir" 'optio-dispatch, tâche figée : PLT-900, tâche s1 (running) déjà dit'
run_dispatch "$dir" --apply --slots 1
expect_counter "$dir" notices 1 stale-second
note="$(note_of "$dir")"
grep -Fq "tâche s2 (" <<<"$note" || fail "reason=missing_second_notice case=stale-second"
grep -Fq "tâche s1 (" <<<"$note" && fail "reason=repeated_notice case=stale-second"
cases=$((cases + 1))

# Jamais figée : tâche ancienne mais vivante, en file, en préparation, locale, sans activité
# lisible, ou activité datée du futur. La place reste prise, sans avis.
for variant in 'alive|running|{lastActivityAt: ago(60)}' 'pending|pending|{lastActivityAt: ago(90000)}' \
  'queued|queued|{lastActivityAt: ago(90000)}' 'provisioning|provisioning|{lastActivityAt: ago(90000)}' \
  'local|running|{lastActivityAt: ago(90000), runTarget: "local"}' 'no-activity|running|{}' \
  'unreadable|running|{lastActivityAt: "hier"}' 'future|running|{lastActivityAt: ago(-90000)}'; do
  IFS='|' read -r name state extra <<<"$variant"
  dir="$(stale_case "stale-never-$name")"
  write_tasks "$dir" "def ago(\$s): now - \$s | floor | todate;
    [task(\"s1\"; \"[PLT-900] travail\"; \"$state\") + {startedAt: ago(172800)} + $extra]"
  stale_ticket "$dir"
  run_dispatch "$dir" --apply --slots 1
  expect_rc "$dir" 0 "stale-never-$name"
  expect_counter "$dir" created 0 "stale-never-$name"
  expect_counter "$dir" notices 0 "stale-never-$name"
  cases=$((cases + 1))
done

# Plafond : quel que soit le nombre de tâches figées, aucune création au-delà de places + 2.
# 1 place : 2 figées laissent une création, 3 figées (places + 2 actives) n en laissent aucune.
for variant in 2:1 3:0 10:0; do
  count="${variant%:*}" want="${variant#*:}"
  dir="$(stale_case "stale-cap-$count")"
  write_tasks "$dir" "def ago(\$s): now - \$s | floor | todate;
    [range($count) | task(\"s\\(.)\"; \"[PLT-900] travail \\(.)\"; \"running\") + {lastActivityAt: ago(14400)}]"
  stale_ticket "$dir"
  run_dispatch "$dir" --apply --slots 1
  expect_rc "$dir" 0 "stale-cap-$count"
  expect_counter "$dir" created "$want" "stale-cap-$count"
  cases=$((cases + 1))
done

dir="$(stale_case stale-undated)"
write_tasks "$dir" '[task("s1"; "[PLT-900] travail"; "running")]'
stale_ticket "$dir"
run_dispatch "$dir" --apply --slots 1
expect_rc "$dir" 0 stale-undated
expect_counter "$dir" created 0 stale-undated
expect_counter "$dir" notices 0 stale-undated
cases=$((cases + 1))

# --- 24. défauts du 01/12 (D1 à D5) -------------------------------------------
gate_case_begin "24. défauts du 01/12 (D1 à D5)"

# D1 : GitHub dit mergeable=false. Un check annulé puis vert (« cleared ») ou une PR verte déjà
# revue ne doit pas masquer le conflit : la correction part, aucune revue.
cleared_runs='[run(1; "pr-scope-check"; "failure"), run(2; "pr-scope-check"; "success"), run(3; "v1-contract"; "success")]'
for variant in "cleared|failing|$cleared_runs" "reviewed|passing|$green_runs"; do
  IFS='|' read -r name checks runs <<<"$variant"
  dir="$(new_pr42 "conflict-$name")"
  pr42 "$dir" false "| .prChecksStatus = \"$checks\" $done_review"
  live "$dir" '.mergeable = false'
  check_runs "$dir" "$runs"
  followup "$dir" started none "" 42
  run_dispatch "$dir" --apply
  expect_rc "$dir" 0 "conflict-$name"
  expect_counter "$dir" fixes 1 "conflict-$name"
  expect_counter "$dir" reviews 0 "conflict-$name"
  expect_counter "$dir" notices 0 "conflict-$name"
  cases=$((cases + 1))
done
# mergeable inconnu (GitHub calcule encore) : pas de conflit inventé.
dir="$(new_pr42 conflict-unknown)"
pr42 "$dir" false '| .prChecksStatus = "passing"'
live "$dir" '.mergeable = null'
check_runs "$dir" "$green_runs"
followup "$dir" started none "" 42
run_dispatch "$dir" --apply
expect_counter "$dir" fixes 0 conflict-unknown
cases=$((cases + 1))

# D2 : une revue reprise n'est pas relancée tant qu'une correction de la PR est active.
dir="$(new_pr42 retry-review-busy)"
pr42 "$dir" false "| .prChecksStatus = \"passing\" $quota_review, task(\"c1\"; \"[CORRIGE PR-42 1]\"; \"running\")"
check_runs "$dir" "$green_runs"
followup "$dir" started none "" 42
run_dispatch "$dir" --apply
expect_posts "$dir" "/retry" 0 retry-review-busy
expect_counter "$dir" reviews 0 retry-review-busy
cases=$((cases + 1))

# D5 : seul un check non requis (stateful-plan, indicatif) est rouge : aucune correction.
advisory_runs='[run(1; "pr-scope-check"; "success"), run(2; "stateful-plan"; "failure"), run(3; "v1-contract"; "success")]'
for variant in "advisory|0|$advisory_runs" \
  "required|1|[run(1; \"pr-scope-check\"; \"success\"), run(2; \"stateful-plan\"; \"failure\"), run(3; \"v1-contract\"; \"failure\")]" \
  "security|1|[run(1; \"pr-scope-check\"; \"success\"), run(2; \"gitleaks\"; \"failure\")]"; do
  IFS='|' read -r name want runs <<<"$variant"
  dir="$(new_pr42 "d5-$name")"
  pr42 "$dir" false '| .prChecksStatus = "failing"'
  live "$dir" '.checksStatus = "failing"'
  check_runs "$dir" "$runs"
  followup "$dir" started none "" 42
  run_dispatch "$dir" --apply
  expect_rc "$dir" 0 "d5-$name"
  expect_counter "$dir" fixes "$want" "d5-$name"
  cases=$((cases + 1))
done

# D3 : pas de vérification quand le critère exige le Mac ou une fenêtre non échue.
criterion() { # <dossier> <texte ajouté au ticket> <date du commentaire du triage>
  jq --arg add "$2" --arg at "$3" '.data.issues.nodes[0].description += "\n" + $add
    | .data.issues.nodes[0].comments.nodes |= map(.createdAt = $at)' "$1/linear-verify.json" >"$1/verify.tmp"
  mv "$1/verify.tmp" "$1/linear-verify.json"
}
recent="$(jq -rn 'now - 3600 | floor | todate')"
for variant in "mac|0|RUNTIME, qui exige le Mac (kubectl-ro.sh).|2026-11-29T15:00:00.000Z" \
  "from-mac|0|Mesure RUNTIME depuis le Mac.|2026-11-29T15:00:00.000Z" \
  "window-open|0|Mesure 24 h après la synchronisation Argo.|$recent" \
  "days-open|0|Relire 3 jours après le merge.|$recent" \
  "upper|0|Exige le MAC d administration.|2026-11-29T15:00:00.000Z" \
  "sentence|0|Depuis le Mac, relever la valeur.|$recent" \
  "window-due|1|Mesure 24 h après la synchronisation Argo.|2026-11-29T15:00:00.000Z" \
  "no-constraint|1|Adresse MAC vue dans le journal.|$recent"; do
  IFS='|' read -r name want text at <<<"$variant"
  dir="$(new_case "d3-$name")"
  verify_issue "$dir" '["exec:local"]' "$RESTE"
  criterion "$dir" "$text" "$at"
  merged_pr "$dir" merged
  run_dispatch "$dir" --apply
  expect_rc "$dir" 0 "d3-$name"
  expect_counter "$dir" verified "$want" "d3-$name"
  # Un ticket écarté reçoit un avis, un ticket pris n en reçoit pas.
  expect_counter "$dir" notices "$((1 - want))" "d3-$name"
  cases=$((cases + 1))
done
# L avis n est posté qu une fois.
dir="$(new_case d3-once)"
verify_issue "$dir" '["exec:local"]' "$RESTE" "optio-dispatch, preuve RUNTIME : pas de tâche (exige le Mac). déjà dit"
criterion "$dir" "Mesure depuis le Mac." 2026-11-29T15:00:00.000Z
merged_pr "$dir" merged
run_dispatch "$dir" --apply
expect_counter "$dir" verified 0 d3-once
expect_counter "$dir" notices 0 d3-once
cases=$((cases + 1))

# D4a : tâche « needs_attention » d'un autre dépôt dont la PR est mergée ou fermée : annulée.
# PR ouverte ou état illisible : conservée.
for variant in merged:1 closed:1 open:0 unreadable:0; do
  state="${variant%:*}" want="${variant#*:}"
  dir="$(new_case "d4a-$state")"
  harness_tasks "$dir" '[h("h98"; "[PLT-552] travail"; "needs_attention") | own(98)]'
  [ "$state" = unreadable ] || status_of "$dir" 98 "$state" passing
  followup "$dir" started none
  run_dispatch "$dir" --apply
  expect_posts "$dir" "/cancel" "$want" "d4a-$state"
  cases=$((cases + 1))
done

# D4b : une reprise a fini sur cette tête, puis la base a avancé : le conflit est repris,
# après le délai et dans la limite de 3 reprises. PR verte : toujours pas.
for variant in conflict-old:false:old:1 clean-old:true:old:0 conflict-recent:false:recent:0; do
  IFS=: read -r name mergeable when want <<<"$variant"
  dir="$(new_case "d4b-$name")"
  if [ "$when" = recent ]; then stamp="$(date -u +%Y-%m-%dT%H:%M:%S.000Z)"; else stamp=2026-01-01T03:00:00.000Z; fi
  harness_tasks "$dir" '[(h("h98"; "[PLT-552] travail"; "pr_opened") | own(98)),
    (h("r1"; "[REPRISE agent-harness#98 cccc3333 1]"; "completed") + {completedAt: "'"$stamp"'"})]'
  open_pr "$dir" 98 "feat: travail (PLT-552)" false
  status_of "$dir" 98 open passing "$mergeable"
  followup "$dir" started none
  run_dispatch "$dir" --apply
  expect_rc "$dir" 0 "d4b-$name"
  expect_counter "$dir" resumed "$want" "d4b-$name"
  cases=$((cases + 1))
done

# D4b : un brouillon en conflit n est jamais repris par cette règle (il peut être au propriétaire).
dir="$(new_case d4b-draft)"
harness_tasks "$dir" '[(h("h98"; "[PLT-552] travail"; "pr_opened") | own(98)),
  (h("r1"; "[REPRISE agent-harness#98 cccc3333 1]"; "completed") + {completedAt: "2026-01-01T03:00:00.000Z"})]'
open_pr "$dir" 98 "feat: travail (PLT-552)" true
status_of "$dir" 98 open passing false
followup "$dir" started none
run_dispatch "$dir" --apply
expect_rc "$dir" 0 d4b-draft
expect_counter "$dir" resumed 0 d4b-draft
cases=$((cases + 1))

# --- 19 ter. coupe-circuit Pi, décision de merge en essai, vérification sur Pi ----------
gate_case_begin "19 ter. coupe-circuit Pi, décision de merge en essai, vérification sur Pi"
# PLT-691 : le dispatcher recalcule la suspension à chaque passage depuis les tâches Pi d'Optio
# (pi-breaker.sh, état vide, levées lues dans un fichier GitOps) ; PLT-676 : appel de pi-merge.sh
# sans --apply ; PLT-684 : la vérification RUNTIME d'une PR d'un dépôt admis tourne sur Pi.

# breaker_dir <dossier> <levées JSON> : une copie du coupe-circuit avec ces levées.
breaker_dir() {
  mkdir -p "$1/breaker"
  cp "$repo_root/scripts/optio/pi-breaker.sh" "$repo_root/scripts/optio/pi-breaker-policy.json" "$1/breaker/"
  printf '%s\n' "$2" >"$1/breaker/pi-breaker-lifts.json"
}

# breaker_case <nom> <tâches> : le ticket PLT-900 d'agent-harness, admis sur Pi, et ces tâches.
breaker_case() {
  local d
  d="$(setup_case "$1" linear-one-ticket.json optio-tasks-empty.json github-pulls-empty.json)"
  set_repo "$d" agent-harness
  pi_harness_release "$d"
  harness_tasks "$d" "$2"
  breaker_dir "$d" '{"schema":1,"lifts":[]}'
  printf '%s' "$d"
}

pif='agentType: "pi", errorMessage: "error: test failed"'
f1='h("f1"; "[PLT-777] a"; "failed") + {'"$pif"', completedAt: "2026-01-01T02:00:00.000Z"}'
f2='h("f2"; "[PLT-778] b"; "failed") + {'"$pif"', completedAt: "2026-01-01T04:00:00.000Z"}'
s1='(h("s1"; "[PLT-779] c"; "completed") | own(5)) + {agentType: "pi", completedAt: "2026-01-01T03:00:00.000Z"}'

expect_suspended() { # <dossier> <nom> <règle|none>
  if [ "$3" = none ]; then
    jq -e '.pi_breaker == {}' <<<"$(actions_of "$1")" >/dev/null ||
      fail "reason=unexpected_suspension case=$2 actions=$(actions_of "$1")"
    jq -e '.tasks[0].agentType == "pi"' <<<"$(actions_of "$1")" >/dev/null ||
      fail "reason=pi_lost_without_rule case=$2 actions=$(actions_of "$1")"
  else
    jq -e --arg r "$3" '.pi_breaker["agent-harness"].rule == $r' <<<"$(actions_of "$1")" >/dev/null ||
      fail "reason=missing_suspension case=$2 rule=$3 actions=$(actions_of "$1")"
    jq -e '(.tasks[0].agentType // "claude-code") != "pi" and (.tasks[0].pi == null)' <<<"$(actions_of "$1")" >/dev/null ||
      fail "reason=suspended_repo_still_on_pi case=$2 actions=$(actions_of "$1")"
  fi
}

dir="$(breaker_case breaker-consecutive "[$f1, $f2]")"
run_dispatch "$dir" --pi-release "$dir/release.json" --pi-breaker-dir "$dir/breaker"
expect_rc "$dir" 0 breaker-consecutive
expect_suspended "$dir" breaker-consecutive consecutive
cases=$((cases + 1))

# Seuls les rejets historiques approuvés par dépôt, tâche et date de création sont neutres.
rejection='def reject($id; $created; $finished):
  h($id; "[PLT-685] admission Pi"; "failed")
  + {agentType: "pi", createdAt: $created, completedAt: $finished,
     errorMessage: "Exit code: 78\n\nAgent stderr (last 8 KB):\n{\"type\":\"factory_pi_rejected\",\"reason\":\"invalid_gateway_binding\"}"};'
historical="$rejection"'[
  reject("6f3d9628-700c-480e-9689-a9be0b3f82cf"; "2026-12-01T23:22:04.729Z"; "2026-12-01T23:22:47.907Z"),
  reject("ebb3d47b-8473-48f3-9a17-64d52bcf22d9"; "2026-12-01T23:24:04.584Z"; "2026-12-01T23:24:07.073Z")]'
dir="$(breaker_case breaker-admission-rejected "$historical")"
run_dispatch "$dir" --pi-release "$dir/release.json" --pi-breaker-dir "$dir/breaker"
expect_rc "$dir" 0 breaker-admission-rejected
expect_suspended "$dir" breaker-admission-rejected none
cases=$((cases + 1))

for mismatch in \
  'map(.id += "-other")' \
  'map(.createdAt = "2026-12-01T23:00:00Z")' \
  'map(.errorMessage = "error: test failed")' \
  'map(.errorMessage |= sub("Exit code: 78"; "Exit code: 1"))' \
  'map(.createdAt = (.createdAt | sub(":04\\."; ":05.")))' \
  'map(.errorMessage |= sub("invalid_gateway_binding"; "other_reason"))' \
  'map(.errorMessage |= sub("\\}$"; ",\"extra\":1}"))' \
  'map(.errorMessage += "\nautre ligne stderr")'; do
  dir="$(breaker_case breaker-admission-mismatch "$historical | $mismatch")"
  run_dispatch "$dir" --pi-release "$dir/release.json" --pi-breaker-dir "$dir/breaker"
  expect_rc "$dir" 0 breaker-admission-mismatch
  expect_suspended "$dir" breaker-admission-mismatch consecutive
  cases=$((cases + 1))
done

dir="$(breaker_case breaker-admission-other-incident "$historical + [($f1), ($f2)]")"
run_dispatch "$dir" --pi-release "$dir/release.json" --pi-breaker-dir "$dir/breaker"
expect_rc "$dir" 0 breaker-admission-other-incident
expect_suspended "$dir" breaker-admission-other-incident consecutive
jq -e '.pi_breaker["agent-harness"].tasks == ["f1", "f2"]' <<<"$(actions_of "$dir")" >/dev/null ||
  fail "reason=wrong_tasks_after_admission_reclassification"
cases=$((cases + 1))

# Un seul échec : aucune suspension. Un succès entre deux échecs coupe la série.
dir="$(breaker_case breaker-single "[$f1]")"
run_dispatch "$dir" --pi-release "$dir/release.json" --pi-breaker-dir "$dir/breaker"
expect_rc "$dir" 0 breaker-single
expect_suspended "$dir" breaker-single none
dir="$(breaker_case breaker-success-between "[$f1, $s1, $f2]")"
status_of "$dir" 5 merged passing
run_dispatch "$dir" --pi-release "$dir/release.json" --pi-breaker-dir "$dir/breaker"
expect_rc "$dir" 0 breaker-success-between
expect_suspended "$dir" breaker-success-between none
cases=$((cases + 1))

# Un succès dont la PR n'est pas mergée ne coupe pas la série ; une tâche en attente est un échec.
dir="$(breaker_case breaker-success-unmerged "[$f1, $s1, $f2]")"
status_of "$dir" 5 open passing
run_dispatch "$dir" --pi-release "$dir/release.json" --pi-breaker-dir "$dir/breaker"
expect_rc "$dir" 0 breaker-success-unmerged
expect_suspended "$dir" breaker-success-unmerged consecutive
dir="$(breaker_case breaker-attention '[h("n1"; "[PLT-777] a"; "needs_attention") + {agentType: "pi", completedAt: "2026-01-01T02:00:00.000Z"}, '"$f2"']')"
run_dispatch "$dir" --pi-release "$dir/release.json" --pi-breaker-dir "$dir/breaker"
expect_rc "$dir" 0 breaker-attention
expect_suspended "$dir" breaker-attention consecutive

# Une PR d'un autre dépôt ne vaut pas succès ; une vérification en attente ne compte pas comme échec.
dir="$(breaker_case breaker-success-foreign "[$f1, $s1, $f2]")"
jq '.[1].prUrl = "https://github.com/SmadjaPaul/kube-ops/pull/5"' "$dir/optio-tasks.json" >"$dir/t.tmp" && mv "$dir/t.tmp" "$dir/optio-tasks.json"
status_of "$dir" 5 merged passing
run_dispatch "$dir" --pi-release "$dir/release.json" --pi-breaker-dir "$dir/breaker"
expect_rc "$dir" 0 breaker-success-foreign
expect_suspended "$dir" breaker-success-foreign consecutive
dir="$(breaker_case breaker-verify-attention '[range(1; 3) as $i | h("v\($i)"; "[PLT-77\($i)] vérification RUNTIME"; "needs_attention")
  + {agentType: "pi", completedAt: "2026-01-01T0\($i):00:00.000Z"}]')"
run_dispatch "$dir" --pi-release "$dir/release.json" --pi-breaker-dir "$dir/breaker"
expect_rc "$dir" 0 breaker-verify-attention
jq -e '.pi_breaker == {}' <<<"$(actions_of "$dir")" >/dev/null || fail "reason=verification_attention_counted"

# Un 429 non reconnu suspend aussitôt ; la cause reconnue du runner Pi est neutre.
dir="$(breaker_case breaker-immediate '[h("f1"; "[PLT-777] a"; "failed") + {agentType: "pi", errorMessage: "HTTP 429 too many requests", completedAt: "2026-01-01T02:00:00.000Z"}]')"
run_dispatch "$dir" --pi-release "$dir/release.json" --pi-breaker-dir "$dir/breaker"
expect_rc "$dir" 0 breaker-immediate
expect_suspended "$dir" breaker-immediate immediate
dir="$(breaker_case breaker-neutral '[range(1; 5) as $i | h("q\($i)"; "[PLT-77\($i)] a"; "failed")
  + {agentType: "pi", completedAt: "2026-01-01T0\($i):00:00.000Z",
     errorMessage: "Exit code: 1\n\nAgent stderr (last 8 KB):\nPi run aborted: rate_limited: gateway 429"}]')"
run_dispatch "$dir" --pi-release "$dir/release.json" --pi-breaker-dir "$dir/breaker"
expect_rc "$dir" 0 breaker-neutral
jq -e '.pi_breaker == {}' <<<"$(actions_of "$dir")" >/dev/null || fail "reason=quota_counted_as_failure"
cases=$((cases + 1))

# Reprise : seule une levée d'un login autorisé, passée, postérieure aux échecs, lève la suspension.
lift() { printf '{"schema":1,"lifts":[{"repo":"agent-harness","at":"%s","by":"%s"}]}' "$1" "$2"; }
dir="$(breaker_case breaker-lift "[$f1, $f2]")"
breaker_dir "$dir" "$(lift 2026-06-01T00:00:00Z SmadjaPaul)"
run_dispatch "$dir" --pi-release "$dir/release.json" --pi-breaker-dir "$dir/breaker"
expect_rc "$dir" 0 breaker-lift
expect_suspended "$dir" breaker-lift none
for bad in "2026-06-01T00:00:00Z someone-else" "2999-01-01T00:00:00Z SmadjaPaul" "2026-01-01T01:00:00Z SmadjaPaul"; do
  dir="$(breaker_case breaker-lift-refused "[$f1, $f2]")"
  # shellcheck disable=SC2086
  breaker_dir "$dir" "$(lift $bad)"
  run_dispatch "$dir" --pi-release "$dir/release.json" --pi-breaker-dir "$dir/breaker"
  expect_rc "$dir" 0 breaker-lift-refused
  expect_suspended "$dir" "breaker-lift-refused($bad)" consecutive
done
cases=$((cases + 1))

# Échec fermé : politique cassée ou levées absentes, Pi est désactivé pour le passage et l'erreur comptée.
dir="$(breaker_case breaker-bad-policy "[$f1]")"
printf '{}\n' >"$dir/breaker/pi-breaker-policy.json"
run_dispatch "$dir" --pi-release "$dir/release.json" --pi-breaker-dir "$dir/breaker"
expect_rc "$dir" 1 breaker-bad-policy
jq -e '(.tasks[0].agentType // "claude-code") != "pi"' <<<"$(actions_of "$dir")" >/dev/null ||
  fail "reason=pi_kept_with_broken_policy"
dir="$(breaker_case breaker-no-lifts "[$f1]")"
rm "$dir/breaker/pi-breaker-lifts.json"
run_dispatch "$dir" --pi-release "$dir/release.json" --pi-breaker-dir "$dir/breaker"
expect_rc "$dir" 1 breaker-no-lifts
jq -e '(.tasks[0].agentType // "claude-code") != "pi"' <<<"$(actions_of "$dir")" >/dev/null ||
  fail "reason=pi_kept_without_lifts"
cases=$((cases + 1))

# Le fichier de levées livré est valide : seul Paul y écrit, par une PR qu'il merge.
jq -e '.schema == 1 and (.lifts | type == "array") and all(.lifts[]; .by == "SmadjaPaul")' \
  "$repo_root/scripts/optio/pi-breaker-lifts.json" >/dev/null || fail "reason=shipped_lifts_invalid"
cases=$((cases + 1))

# --- décision de merge Pi : essai seul, registre, jeton de lecture --------------------
gate_case_begin "décision de merge Pi : essai seul, registre, jeton de lecture"

SECRET_TOKEN='SECRET-READ-TOKEN-abc123'
HEAD40=$(printf 'a%.0s' {1..40})
OTHER40=$(printf 'b%.0s' {1..40})
registry() { # <dossier> <tête> <expire>
  jq -n --arg head "$2" --arg exp "$3" --arg base "$(printf 'c%.0s' {1..40})" \
    --arg sha "$(printf 'd%.0s' {1..64})" --arg nonce "$(printf 'e%.0s' {1..32})" \
    '[{repo: "agent-harness", pr: 5, head: $head, base_sha: $base, review_task_id: "r1",
       envelope_sha256: $sha, envelope_nonce: $nonce, expires_at: $exp}]' >"$1/registry.json"
}
merge_run() { # <dossier> : essai avec le jeton factice
  TRIAGE_GITHUB_READ_TOKEN="$SECRET_TOKEN" run_dispatch "$1" --pi-release "$1/release.json" \
    --pi-breaker-dir "$1/breaker" --pi-merge-registry "$1/registry.json"
}
no_secret_leak() {
  if grep -Fq "SECRET-" "$1/out" "$1/err" "$1/argv.log" "$1/calls.log"; then
    fail "reason=secret_leaked case=$2"
  fi
}

# Sans jeton : aucune décision, et le journal le dit.
dir="$(breaker_case merge-no-token "[]")"
registry "$dir" "$HEAD40" 2999-01-01T00:00:00Z
run_dispatch "$dir" --pi-release "$dir/release.json" --pi-breaker-dir "$dir/breaker" --pi-merge-registry "$dir/registry.json"
expect_rc "$dir" 0 merge-no-token
jq -e '.pi_merge == []' <<<"$(actions_of "$dir")" >/dev/null || fail "reason=merge_without_token"
grep -Fq "no valid GitHub read token" "$dir/err" || fail "reason=missing_token_notice"

# Coupe-circuit en échec : aucune décision de merge, même avec un registre valide.
dir="$(breaker_case merge-breaker-down "[]")"
registry "$dir" "$HEAD40" 2999-01-01T00:00:00Z
printf '{}\n' >"$dir/breaker/pi-breaker-policy.json"
merge_run "$dir"
expect_rc "$dir" 1 merge-breaker-down
jq -e '.pi_merge == []' <<<"$(actions_of "$dir")" >/dev/null || fail "reason=merge_with_breaker_down"

# Entrée expirée : ignorée. Dépôt suspendu : refusé sans lecture GitHub.
dir="$(breaker_case merge-expired "[]")"
registry "$dir" "$HEAD40" 2000-01-01T00:00:00Z
merge_run "$dir"
expect_rc "$dir" 0 merge-expired
jq -e '.pi_merge == []' <<<"$(actions_of "$dir")" >/dev/null || fail "reason=expired_entry_used"
no_secret_leak "$dir" merge-expired
dir="$(breaker_case merge-suspended "[$f1, $f2]")"
registry "$dir" "$HEAD40" 2999-01-01T00:00:00Z
merge_run "$dir"
expect_rc "$dir" 0 merge-suspended
jq -e '.pi_merge | length == 1 and .[0].decision == "refuse" and .[0].reasons[0].code == "breaker_suspended"' \
  <<<"$(actions_of "$dir")" >/dev/null || fail "reason=suspended_repo_judged actions=$(actions_of "$dir")"
no_secret_leak "$dir" merge-suspended

# Tête différente de celle du registre : entrée ignorée ; registre illisible : erreur comptée.
dir="$(breaker_case merge-head-moved "[]")"
registry "$dir" "$HEAD40" 2999-01-01T00:00:00Z
jq -n --arg h "$OTHER40" '{state: "open", number: 5, head: {sha: $h}, base: {ref: "main"}}' >"$dir/pull5.json"
add_route "$dir" "/repos/smadjapaul/agent-harness/pulls/5" pull5.json
merge_run "$dir"
expect_rc "$dir" 0 merge-head-moved
jq -e '.pi_merge == []' <<<"$(actions_of "$dir")" >/dev/null || fail "reason=moved_head_used"
no_secret_leak "$dir" merge-head-moved
dir="$(breaker_case merge-bad-registry "[]")"
printf '[{"repo":"agent-harness"}]\n' >"$dir/registry.json"
merge_run "$dir"
expect_rc "$dir" 1 merge-bad-registry
jq -e '.pi_merge == []' <<<"$(actions_of "$dir")" >/dev/null || fail "reason=bad_registry_used"

# Chemin complet : pi-merge.sh est appelé sans --apply et refuse (aucun relecteur déclaré).
dir="$(breaker_case merge-refused "[]")"
registry "$dir" "$HEAD40" 2999-01-01T00:00:00Z
jq -n --arg h "$HEAD40" '{state: "open", number: 5, draft: false, merged: false, mergeable: true,
  mergeable_state: "clean", changed_files: 0, head: {sha: $h, ref: "optio/x", repo: {full_name: "SmadjaPaul/agent-harness"}},
  base: {ref: "main"}, user: {login: "homelab-optio-factory[bot]"}}' >"$dir/pull5.json"
add_route "$dir" "/repos/smadjapaul/agent-harness/pulls/5" pull5.json
printf '[]\n' >"$dir/m-files.json"
printf '[]\n' >"$dir/m-rules.json"
printf '{"total_count":0,"check_runs":[]}\n' >"$dir/m-checks.json"
jq -n --arg h "$HEAD40" '{sha: $h, truncated: false, tree: []}' >"$dir/m-tree.json"
add_route "$dir" "/repos/smadjapaul/agent-harness/pulls/5/files" m-files.json
add_route "$dir" "/repos/smadjapaul/agent-harness/pulls/5/reviews" github-reviews.json
add_route "$dir" "/commits/$HEAD40/check-runs" m-checks.json
add_route "$dir" "/rules/branches/main" m-rules.json
add_route "$dir" "/git/trees/$HEAD40" m-tree.json
optio_copy="$dir/optio-copy"
mkdir -p "$optio_copy"
cp "$repo_root"/scripts/optio/* "$optio_copy/"
cp "$optio_copy/pi-merge.sh" "$optio_copy/pi-merge-real.sh"
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >>"%s/merge-args.log"\nexec bash "$(dirname "$0")/pi-merge-real.sh" "$@"\n' "$dir" >"$optio_copy/pi-merge.sh"
real_script=$script
script="$optio_copy/dispatch.sh"
merge_run "$dir"
script=$real_script
[ -s "$dir/merge-args.log" ] || fail "reason=pi_merge_not_called"
grep -q -- '--apply' "$dir/merge-args.log" && fail "reason=apply_flag_sent"
expect_rc "$dir" 0 merge-refused
jq -e '.pi_merge | length == 1 and .[0].decision == "refuse"' <<<"$(actions_of "$dir")" >/dev/null ||
  fail "reason=merge_not_refused actions=$(actions_of "$dir") err=$(cat "$dir/err")"
expect_posts "$dir" "/merge" 0 merge-refused
no_secret_leak "$dir" merge-refused
cases=$((cases + 1))

# --- vérification RUNTIME sur Pi (PLT-684) ---------------------------------------------
gate_case_begin "vérification RUNTIME sur Pi (PLT-684)"

PR12="https://github.com/SmadjaPaul/agent-harness/pull/12"
dir="$(breaker_case verify-pi "[]")"
pi_harness_release "$dir" agent-harness '["post-merge-verifier"]'
verify_issue "$dir" '["exec:local"]' "optio-triage [abc] (J3|2|started|) merge à vérifier $PR12 : PR mergée (tête 1234abcd). Reste : preuve RUNTIME du critère de fin."
printf '{"prState":"merged","checksStatus":"passing","mergeable":true,"headSha":"1234abcd5678"}\n' >"$dir/status-12.json"
add_route "$dir" "agent-harness%2Fpull%2F12" "status-12.json"
run_dispatch "$dir" --pi-release "$dir/release.json" --pi-breaker-dir "$dir/breaker"
expect_rc "$dir" 0 verify-pi
jq -e --arg repo "$HARNESS" '.verifications | length == 1 and .[0].agentType == "pi"
  and .[0].role == "post-merge-verifier" and .[0].repoUrl == $repo and (.[0].pi.profile == "harness")
  and (.[0].prompt | startswith("Rôle Pi : post-merge-verifier"))' <<<"$(actions_of "$dir")" >/dev/null ||
  fail "reason=verification_not_on_pi actions=$(actions_of "$dir")"
# Rôle non admis par la release : la vérification reste sur Claude Code.
dir="$(breaker_case verify-pi-norole "[]")"
verify_issue "$dir" '["exec:local"]' "optio-triage [abc] (J3|2|started|) merge à vérifier $PR12 : PR mergée (tête 1234abcd). Reste : preuve RUNTIME du critère de fin."
printf '{"prState":"merged","checksStatus":"passing","mergeable":true,"headSha":"1234abcd5678"}\n' >"$dir/status-12.json"
add_route "$dir" "agent-harness%2Fpull%2F12" "status-12.json"
run_dispatch "$dir" --pi-release "$dir/release.json" --pi-breaker-dir "$dir/breaker"
expect_rc "$dir" 0 verify-pi-norole
jq -e '.verifications | length == 1 and (.[0].agentType // "claude-code") == "claude-code" and (.[0].role == null)' \
  <<<"$(actions_of "$dir")" >/dev/null || fail "reason=verification_on_pi_without_role actions=$(actions_of "$dir")"
# Dépôt suspendu par le coupe-circuit : la vérification reste sur Claude Code.
dir="$(breaker_case verify-pi-suspended "[$f1, $f2]")"
pi_harness_release "$dir" agent-harness '["post-merge-verifier"]'
verify_issue "$dir" '["exec:local"]' "optio-triage [abc] (J3|2|started|) merge à vérifier $PR12 : PR mergée (tête 1234abcd). Reste : preuve RUNTIME du critère de fin."
printf '{"prState":"merged","checksStatus":"passing","mergeable":true,"headSha":"1234abcd5678"}\n' >"$dir/status-12.json"
add_route "$dir" "agent-harness%2Fpull%2F12" "status-12.json"
run_dispatch "$dir" --pi-release "$dir/release.json" --pi-breaker-dir "$dir/breaker"
expect_rc "$dir" 0 verify-pi-suspended
jq -e '.verifications | length == 1 and (.[0].agentType // "claude-code") == "claude-code" and (.[0].role == null)' \
  <<<"$(actions_of "$dir")" >/dev/null || fail "reason=suspended_verification_on_pi actions=$(actions_of "$dir")"
# PR d'un dépôt non admis (kube-ops) : inchangé.
dir="$(breaker_case verify-claude "[]")"
verify_issue "$dir" '["exec:local"]' "$RESTE"
merged_pr "$dir" merged
run_dispatch "$dir" --pi-release "$dir/release.json" --pi-breaker-dir "$dir/breaker"
expect_rc "$dir" 0 verify-claude
jq -e '.verifications | length == 1 and (.[0].agentType // "claude-code") == "claude-code" and (.[0].role == null)' \
  <<<"$(actions_of "$dir")" >/dev/null || fail "reason=claude_verification_changed actions=$(actions_of "$dir")"
cases=$((cases + 1))

# --- PLT-642 : tranche suivante après une PR mergée « Part of » avec « Reste : » ---
gate_case_begin "PLT-642 : tranche suivante après une PR mergée « Part of » avec « Reste : »"

# tranche_case <nom> <corps de la PR> <mergée> [état Linear] [label] [PR jointe en plus] [label relu] [assigné relu] [page suivante]
tranche_case() {
  local dir fresh_label fresh_assignee fresh_more extra_repo
  fresh_label="${7:-wip:optio}"
  [[ "$fresh_label" != "__none__" ]] || fresh_label=""
  fresh_assignee="${8:-}"
  fresh_more="${9:-false}"
  extra_repo="${10:-kube-ops}"
  dir="$(new_case "$1")"
  jq -n --arg label "${5:-wip:optio}" '{data: {issues: {nodes: [{id: "uuid-642", identifier: "PLT-642", title: "Suite",
    description: "Dépôt: kube-ops", priority: 1, createdAt: "2026-01-01T00:00:00.000Z",
    labels: {nodes: [{name: "wip:optio"}, {name: $label}]}}]}}}' >"$dir/linear.json"
  jq -n --arg state "${4:-unstarted}" --arg extra "${6:-}" --arg extra_repo "$extra_repo" --arg fresh_label "$fresh_label" \
    --arg fresh_assignee "$fresh_assignee" --argjson fresh_more "$fresh_more" '{data: {issues: {nodes: [{id: "uuid-642",
    state: {type: $state}, assignee: (if $fresh_assignee == "" then null else {id: $fresh_assignee} end),
    labels: {nodes: (if $fresh_label == "" then [] else [{name: $fresh_label}] end)},
    attachments: {nodes: ([{url: "https://github.com/SmadjaPaul/kube-ops/pull/440"}]
      + (if $extra == "" then [] else [{url: ("https://github.com/SmadjaPaul/" + $extra_repo + "/pull/" + $extra)}] end)),
      pageInfo: {hasNextPage: $fresh_more}}}]}}}' >"$dir/linear-tranche.json"
  write_tasks "$dir" '[task("t1"; "[PLT-642] Suite"; "completed")
    + {prNumber: 440, prUrl: "https://github.com/SmadjaPaul/kube-ops/pull/440"}]'
  jq -n --arg body "$2" --argjson merged "$3" '{merged: $merged, body: $body}' >"$dir/pr-440.json"
  add_route "$dir" "api.github.com/repos/smadjapaul/kube-ops/pulls/440" pr-440.json
  printf '%s' "$dir"
}

partial=$'Part of PLT-642\n\n## Reste\n\n- Reste : la suite'
dir="$(tranche_case tranche "$partial" true)"
run_dispatch "$dir" --apply
expect_rc "$dir" 0 tranche
expect_posts "$dir" "/api/tasks" 1 tranche
jq -e '.title == "[PLT-642] Suite (tranche 2)"' <<<"$(body_of "$dir" "/api/tasks")" >/dev/null ||
  fail "reason=unexpected_tranche_title body=$(body_of "$dir" "/api/tasks")"
cases=$((cases + 1))

# Refus : « Fixes », pas de « Reste : », PR non mergée, ticket en cours, autre claim,
# deuxième PR jointe illisible ou attachments paginés (échec fermé).
while IFS='|' read -r name body merged state label extra fresh_label fresh_assignee fresh_more; do
  dir="$(tranche_case "$name" "$(printf '%b' "$body")" "$merged" "$state" "$label" "$extra" "$fresh_label" "$fresh_assignee" "$fresh_more")"
  run_dispatch "$dir" --apply
  expect_rc "$dir" 0 "$name"
  expect_posts "$dir" "/api/tasks" 0 "$name"
  cases=$((cases + 1))
done <<'CASES'
tranche-fixes|Fixes PLT-642\nPart of PLT-642\nReste : rien|true|unstarted|wip:optio|
tranche-no-rest|Part of PLT-642|true|unstarted|wip:optio|
tranche-unmerged|Part of PLT-642\nReste : la suite|false|unstarted|wip:optio|
tranche-started|Part of PLT-642\nReste : la suite|true|started|wip:optio|
tranche-claimed|Part of PLT-642\nReste : la suite|true|unstarted|wip:claude|
tranche-other-pr|Part of PLT-642\nReste : la suite|true|unstarted|wip:optio|441
tranche-label-raced|Part of PLT-642\nReste : la suite|true|unstarted|wip:optio||wip:claude|
tranche-label-removed|Part of PLT-642\nReste : la suite|true|unstarted|wip:optio||__none__|
tranche-assignee-raced|Part of PLT-642\nReste : la suite|true|unstarted|wip:optio||wip:optio|user-42
tranche-attachments-unread|Part of PLT-642\nReste : la suite|true|unstarted|wip:optio||wip:optio||true
CASES

# Une PR jointe dans un dépôt privé sans jeton de lecture est refusée avant
# l'appel GitHub et ne peut pas laisser passer la tranche.
dir="$(tranche_case tranche-private-attachment-no-token "$partial" true unstarted wip:optio 441 wip:optio "" false private-repo)"
run_dispatch "$dir" --apply
expect_rc "$dir" 0 tranche-private-attachment-no-token
expect_posts "$dir" "/api/tasks" 0 tranche-private-attachment-no-token
if grep -Fq "/repos/smadjapaul/private-repo/pulls/441" "$dir/calls.log"; then
  fail "reason=private_attachment_requested_without_token"
fi
grep -Fq "PR de private-repo illisible sans TRIAGE_GITHUB_READ_TOKEN" "$dir/err" ||
  fail "reason=private_tranche_refused_without_reason"
cases=$((cases + 1))

# Un dépôt public est lisible sans jeton, mais une réponse HTTP en échec ferme
# également la tranche après la lecture de la première PR valide.
dir="$(tranche_case tranche-attachment-read-failure "$partial" true unstarted wip:optio 441 wip:optio)"
jq -n '{message: "Not Found"}' >"$dir/pr-441.json"
printf '404' >"$dir/pr-441.json.status"
add_route "$dir" "api.github.com/repos/smadjapaul/kube-ops/pulls/441" pr-441.json
run_dispatch "$dir" --apply
expect_rc "$dir" 0 tranche-attachment-read-failure
expect_posts "$dir" "/api/tasks" 0 tranche-attachment-read-failure
grep -Fq "/repos/smadjapaul/kube-ops/pulls/441" "$dir/calls.log" ||
  fail "reason=attachment_read_failure_not_exercised"
cases=$((cases + 1))

# --- 20. le script n'écrit pas dans le dépôt ----------------------------------
gate_case_begin "20. le script n'écrit pas dans le dépôt"

snapshot_after="$(repo_snapshot)"

# L'état du dépôt est comparé avant et après : un test qui laisserait une
# trace (fichier créé, contenu modifié) est en échec.
if [[ "$snapshot_after" != "$snapshot_before" ]]; then
  fail "reason=repository_modified_by_test"
fi
cases=$((cases + 1))

if command -v shellcheck >/dev/null; then
  shellcheck -s bash "$script" "$test_file" || fail "reason=shellcheck_failed"
fi

gate_case_end
gate_cases

echo "OPTIO_DISPATCH=PASS cases=$cases"
