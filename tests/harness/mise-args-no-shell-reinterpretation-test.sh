#!/usr/bin/env bash
# Non-régression (PLT-941) : les tâches mise de kube-ops qui reçoivent des arguments ne les
# réinterprètent pas par le shell. Équivalent, pour mise, du test de homelab-infra.
# Fixtures 100 % synthétiques : faux scripts du dépôt dans un répertoire temporaire ; le mise.toml de
# travail ne contient que les sections [tasks.*] testées, extraites telles quelles du dépôt.
# Un argument contenant `;`, `&&`, `>`, `$(...)`, des guillemets, `:::` ou `-x` arrive tel quel au script.
# Les tâches à arguments libres (app-test, verify-delivery, oke-bootstrap, post-merge-verify) restent en
# just : mise lit `:::` et les options avant la tâche.
# shellcheck disable=SC2016 # métacaractères littéraux voulus
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp"' EXIT
mkdir -p "$tmp/work/scripts"

tested_tasks=(runtime-smoke investigate status-app diagnose-app argo-orphan-inventory argo-orphan-compare)
: >"$tmp/work/mise.toml"
for task in "${tested_tasks[@]}"; do
  # La section commence à [tasks.NAME] et finit à la ligne vide suivante.
  awk -v header="[tasks.${task}]" '
    $0 == header { on = 1 }
    on && $0 == "" { on = 0 }
    on { print }
  ' "$repo_root/mise.toml" >>"$tmp/work/mise.toml"
  printf '\n' >>"$tmp/work/mise.toml"
  grep -q "^\[tasks.${task}\]\$" "$tmp/work/mise.toml" || {
    echo "FAIL - tâche absente du mise.toml : $task" >&2
    exit 1
  }
done

# Garde de couverture : toute tâche du mise.toml qui déclare des arguments (`usage =`) doit être testée ici.
declared=$(awk '/^\[tasks\./ { gsub(/^\[tasks\.|\]$/, ""); gsub(/"/, ""); name = $0 } /^usage = / { print name }' "$repo_root/mise.toml")
for task in $declared; do
  case " ${tested_tasks[*]} " in
    *" $task "*) ;;
    *)
      echo "FAIL - la tâche $task déclare des arguments (usage) sans cas dans ce test" >&2
      exit 1
      ;;
  esac
done

# Tâche sentinelle : si un argument parvient à enchaîner une autre tâche (`:::`), elle laisse une trace.
cat >>"$tmp/work/mise.toml" <<'TOML'
[tasks.sentinel]
run = "touch INJECTED_SENTINEL"
TOML

# Faux scripts : chacun enregistre ses arguments (un par ligne) et la variable OUTPUT.
for s in investigate status-app diagnose-app argo-orphan-inventory runtime-smoke; do
  cat >"$tmp/work/scripts/$s.sh" <<'MOCK'
#!/usr/bin/env bash
{ printf 'OUTPUT=%s\n' "${OUTPUT-}"; printf '%s\n' "$@"; } >"${RECORD:?}"
MOCK
done
cat >"$tmp/work/scripts/github-queued-runs-check.sh" <<'MOCK'
#!/usr/bin/env bash
printf 'QUEUE-LINE-1\nQUEUE-LINE-2\n'
MOCK
chmod +x "$tmp"/work/scripts/*.sh

mise_bin="$repo_root/bin/mise"
"$mise_bin" --version >/dev/null 2>&1 || mise_bin="$(command -v mise)"
export RECORD="$tmp/record"
export MISE_TRUSTED_CONFIG_PATHS="$tmp/work" MISE_AUTO_INSTALL=false MISE_AUTO_UPDATE=false
# Les arguments passent toujours après `--` : sans lui, mise lit `:::` et les options avant la tâche.
run_mise() {
  local task="$1"
  shift
  (cd "$tmp/work" && "$mise_bin" run "$task" -- "$@")
}

fail=0
check() { # check NAME EXPECTED_RECORD_CONTENT
  local name="$1" expected="$2"
  if [[ "$(cat "$RECORD")" != "$expected" ]]; then
    echo "FAIL - $name : reçu : $(tr '\n' '|' <"$RECORD")" >&2
    fail=1
  elif compgen -G "$tmp/work/INJECTED*" >/dev/null || [[ -e "$tmp/x" ]]; then
    echo "FAIL - $name : un métacaractère shell a été exécuté" >&2
    fail=1
  else
    echo "ok   - $name"
  fi
  rm -f "$RECORD" "$tmp/x" "$tmp"/work/INJECTED*
}

payload1='a; touch INJECTED1'
payload2='&& touch INJECTED2'
payload3="> $tmp/x"
payload4='$(touch INJECTED4)'
payload5='a b "c" '"'d'"

run_mise investigate "$payload1" "$payload2" "$payload3" >/dev/null
check "investigate : métacaractères transmis littéralement" "OUTPUT=
app
$payload1
--cluster
$payload2
$payload3"

run_mise investigate ':::' >/dev/null
check "investigate : ':::' transmis littéralement" "OUTPUT=
app
:::
--cluster
homelab
summary"

run_mise investigate -x "$payload4" "$payload5" >/dev/null
check "investigate : option et guillemets transmis littéralement" "OUTPUT=
app
-x
--cluster
$payload4
$payload5"

run_mise status-app "$payload4" "$payload2" >/dev/null
check "status-app : arguments littéraux" "OUTPUT=
$payload4
$payload2"

run_mise diagnose-app ':::' -x >/dev/null
check "diagnose-app : ':::' et option transmis littéralement" "OUTPUT=
:::
-x"

run_mise argo-orphan-inventory "$payload4" >/dev/null
check "argo-orphan-inventory : argument littéral" "OUTPUT=
--output
$payload4"

run_mise argo-orphan-compare "$payload1" "$payload3" >/dev/null
check "argo-orphan-compare : arguments littéraux" "OUTPUT=
--compare
$payload1
--output
$payload3"

# runtime-smoke : OUTPUT arrive littéral au script ; la valeur hostile ne prend pas la branche `full`.
out="$(run_mise runtime-smoke "$payload4; full")"
check "runtime-smoke : OUTPUT littéral" "OUTPUT=$payload4; full"
if [[ "$out" == *QUEUE-LINE-2* ]]; then
  echo "FAIL - runtime-smoke : une valeur hostile a pris la branche full" >&2
  fail=1
else
  echo "ok   - runtime-smoke : valeur hostile sans effet sur la branche full"
fi

out="$(run_mise runtime-smoke full)"
[[ "$out" == *QUEUE-LINE-2* ]] || {
  echo "FAIL - runtime-smoke full : la branche full n'est plus prise" >&2
  fail=1
}
rm -f "$RECORD"

if [[ "$fail" -ne 0 ]]; then
  exit 1
fi
echo "MISE_ARGS_TEST=PASS"
