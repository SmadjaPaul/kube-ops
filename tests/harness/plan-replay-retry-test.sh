#!/usr/bin/env bash
# Le rejeu du plan (tests/plan/replay.sh) ne doit pas confondre un echec de rendu
# transitoire (rc 2 : « rendu impossible », chart Helm injoignable) et un verdict du plan.
# Le rejeu relance le calcul quand le rendu echoue, et echoue toujours quand le rendu
# reste impossible. Un asset de release GitHub non servi (« 618 jwt:expired ») a un
# budget propre, plus long que l'incident reseau generique : le CDN GitHub peut
# degrader plusieurs minutes d'affilee. Ce test rejoue le script avec un faux
# plan_diff.py : aucun reseau, aucun kustomize, aucune ecriture dans le depot.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/plan-replay-retry.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

mkdir -p "$tmp/repo/tests/plan" "$tmp/repo/scripts/plan"
cp "$repo_root/tests/plan/replay.sh" "$tmp/repo/tests/plan/replay.sh"
: >"$tmp/repo/scripts/plan/roots.txt"

# Faux plan_diff.py : le verdict est commande par FAKE_PLAN_MODE.
#   transient           : premier calcul en rc 2 (rendu impossible), suivants au verdict attendu.
#   persistent          : toujours rc 2 (rendu impossible qui dure).
#   network             : rc 2 sur incident reseau temporaire generique (chart en 5xx)
#                         pendant les FAKE_PLAN_NETWORK_FAILURES premiers calculs, puis verdict.
#   network-persistent  : toujours rc 2 sur incident reseau temporaire generique.
#   asset               : rc 2 sur un asset de release GitHub non servi (« 618 jwt:expired »)
#                         pendant les FAKE_PLAN_NETWORK_FAILURES premiers calculs, puis verdict.
#   asset-persistent    : toujours rc 2 sur un asset de release GitHub non servi.
cat >"$tmp/repo/scripts/plan/plan_diff.py" <<'PY'
import os
import sys

EXPECTED = {"b9a307f7": 3, "e63fc72e": 3, "35326c66": 0}

args = sys.argv[1:]
md = args[args.index("--md") + 1]
head = args[args.index("--head-ref") + 1]
counter = md + ".count"
count = int(open(counter).read().strip()) + 1 if os.path.exists(counter) else 1
with open(counter, "w", encoding="utf-8") as fh:
    fh.write(str(count))
short = next((c for c in EXPECTED if head.startswith(c)), head)
mode = os.environ.get("FAKE_PLAN_MODE", "transient")
network_failures = int(os.environ.get("FAKE_PLAN_NETWORK_FAILURES", "0"))
# Incident reseau generique : le depot du chart repond en 5xx.
network_error = (
    "Error: failed to fetch https://cloudnative-pg.github.io/charts/index.yaml :"
    " 503 Service Unavailable\n"
)
# Asset de release GitHub non servi : le CDN GitHub renvoie « 618 jwt:expired ».
asset_error = (
    "Error: failed to fetch https://github.com/kubernetes-sigs/external-dns/releases/download/"
    "external-dns-helm-chart-1.22.0/external-dns-1.22.0.tgz : 618 jwt:expired\n"
)
if mode == "persistent" or (mode == "transient" and count == 1):
    sys.stderr.write("helm: chart injoignable\n")
    sys.exit(2)
if mode in ("network-persistent", "asset-persistent") or (
    mode in ("network", "asset") and count <= network_failures
):
    sys.stderr.write(asset_error if mode.startswith("asset") else network_error)
    sys.exit(2)
with open(md, "w", encoding="utf-8") as fh:
    if short == "b9a307f7":
        fh.write("| - | PersistentVolumeClaim app/audiobookrequest-config |")
    elif short == "e63fc72e":
        fh.write("| - | PersistentVolumeClaim atlantis/atlantis-pilot-data |")
sys.exit(EXPECTED.get(short, 0))
PY

run_replay() {
  local mode=$1 failures=${2:-0}
  local out="$tmp/out-$mode"
  mkdir -p "$out"
  set +e
  FAKE_PLAN_MODE="$mode" FAKE_PLAN_NETWORK_FAILURES="$failures" PLAN_PYTHON=python3 REPLAY_OUT="$out" \
    REPLAY_ATTEMPTS=3 REPLAY_RETRY_SLEEP=0 REPLAY_TRANSIENT_ATTEMPTS=6 REPLAY_TRANSIENT_SLEEP=0 \
    REPLAY_ASSET_SLEEP=0 \
    bash "$tmp/repo/tests/plan/replay.sh" >"$out/log" 2>&1
  replay_rc=$?
  set -e
  replay_log="$out/log"
  replay_out="$out"
}

# Un echec de rendu transitoire ne doit pas faire echouer le rejeu : le calcul est rejoue.
run_replay transient
[[ "$replay_rc" -eq 0 ]] || {
  cat "$replay_log" >&2
  echo "expected the replay to pass after a transient render failure" >&2
  exit 1
}
grep -q 'REPLAY b9a307f7 .*: PASS' "$replay_log" || { cat "$replay_log" >&2; exit 1; }
grep -q 'rendu impossible (rc=2)' "$replay_log" || { cat "$replay_log" >&2; exit 1; }
# Un seul echec de rendu par commit : le calcul est rejoue une fois, pas plus.
[[ "$(cat "$replay_out/b9a307f7.md.count")" == "2" ]] || { cat "$replay_log" >&2; exit 1; }
[[ "$(cat "$replay_out/35326c66.md.count")" == "2" ]] || { cat "$replay_log" >&2; exit 1; }

# Un rendu qui reste impossible doit toujours faire echouer le rejeu (fail-closed).
run_replay persistent
[[ "$replay_rc" -eq 1 ]] || {
  cat "$replay_log" >&2
  echo "expected the replay to fail when the render stays impossible" >&2
  exit 1
}
grep -q 'REPLAY b9a307f7 .*: FAIL (rc=2, attendu 3)' "$replay_log" || { cat "$replay_log" >&2; exit 1; }
# Les tentatives sont bornees : trois calculs, pas une boucle infinie.
[[ "$(cat "$replay_out/b9a307f7.md.count")" == "3" ]] || { cat "$replay_log" >&2; exit 1; }

# Un incident reseau temporaire sur l'asset GitHub (« 618 jwt:expired ») survit au budget
# court : le CDN GitHub peut degrader plusieurs minutes, le rejeu attend la reprise.
run_replay network 4
[[ "$replay_rc" -eq 0 ]] || {
  cat "$replay_log" >&2
  echo "expected the replay to survive a temporary network incident on the chart download" >&2
  exit 1
}
grep -q 'REPLAY b9a307f7 .*: PASS' "$replay_log" || { cat "$replay_log" >&2; exit 1; }
# Quatre echecs de rendu incidents, puis un calcul qui aboutit.
[[ "$(cat "$replay_out/b9a307f7.md.count")" == "5" ]] || { cat "$replay_log" >&2; exit 1; }

# Un incident reseau qui dure reste borne et fait echouer le rejeu (fail-closed).
run_replay network-persistent
[[ "$replay_rc" -eq 1 ]] || {
  cat "$replay_log" >&2
  echo "expected the replay to fail when the network incident lasts" >&2
  exit 1
}
# Les tentatives sont bornees : six calculs, pas une boucle infinie.
[[ "$(cat "$replay_out/b9a307f7.md.count")" == "6" ]] || { cat "$replay_log" >&2; exit 1; }

# Un asset de release GitHub non servi (« 618 jwt:expired ») survit au budget court de
# l'incident reseau generique : le CDN GitHub peut degrader plusieurs minutes d'affilee
# (le 2026-11-30, le rejeu b9a307f7 a echoue apres six tentatives pendant que le CDN
# repondait encore « 618 jwt:expired »). Le budget de l'asset est donc plus long.
run_replay asset 8
[[ "$replay_rc" -eq 0 ]] || {
  cat "$replay_log" >&2
  echo "expected the replay to survive a GitHub release asset incident longer than the generic budget" >&2
  exit 1
}
grep -q 'REPLAY b9a307f7 .*: PASS' "$replay_log" || { cat "$replay_log" >&2; exit 1; }
# Huit echecs de rendu sur l'asset, puis un calcul qui aboutit.
[[ "$(cat "$replay_out/b9a307f7.md.count")" == "9" ]] || { cat "$replay_log" >&2; exit 1; }

# Un incident du CDN qui dure reste borne et fait echouer le rejeu (fail-closed).
run_replay asset-persistent
[[ "$replay_rc" -eq 1 ]] || {
  cat "$replay_log" >&2
  echo "expected the replay to fail when the release asset incident lasts" >&2
  exit 1
}
# Les tentatives sont bornees : le budget de l'asset (douze calculs), pas une boucle infinie.
[[ "$(cat "$replay_out/b9a307f7.md.count")" == "12" ]] || { cat "$replay_log" >&2; exit 1; }

# Le wrapper du plan (tests/plan/plan-retry.sh) rejoue le calcul quand le rendu est
# impossible sur un incident transitoire : sans lui l'etape « Plan base to head » rend rouge.
wrapper_rc=0
FAKE_PLAN_MODE=asset FAKE_PLAN_NETWORK_FAILURES=2 PLAN_PYTHON_REAL=python3 PLAN_RETRY_SLEEP=0 \
  bash "$repo_root/tests/plan/plan-retry.sh" "$tmp/repo/scripts/plan/plan_diff.py" pr --md "$tmp/plan.md" \
  --head-ref 35326c66 >"$tmp/wrapper.log" 2>&1 || wrapper_rc=$?
[[ "$wrapper_rc" -eq 0 && "$(cat "$tmp/plan.md.count")" == "3" ]] || { cat "$tmp/wrapper.log" >&2; echo "expected the plan wrapper to survive a transient CDN incident and replay it twice" >&2; exit 1; }
# Un incident durable : le wrapper rend son rc 2 (rendu impossible), sans boucle infinie.
FAKE_PLAN_MODE=asset-persistent PLAN_PYTHON_REAL=python3 PLAN_RETRY_SLEEP=0 bash "$repo_root/tests/plan/plan-retry.sh" "$tmp/repo/scripts/plan/plan_diff.py" pr --md "$tmp/plan2.md" --head-ref 35326c66 >"$tmp/wrapper2.log" 2>&1 || wrapper_rc=$?
[[ "$wrapper_rc" -eq 2 && "$(cat "$tmp/plan2.md.count")" == "6" ]] || { cat "$tmp/wrapper2.log" >&2; echo "expected the plan wrapper to stop on a durable render failure" >&2; exit 1; }
# Le wrapper sert meme quand le rejeu des commits reels est saute.
grep -qF 'PLAN_PYTHON_REAL="$PLAN_PYTHON" bash tests/plan/plan-retry.sh scripts/plan/plan_diff.py pr' "$repo_root/.github/workflows/stateful-plan.yaml" || { echo "expected the plan step to run through the retry wrapper" >&2; exit 1; }
echo "plan wrapper retry: PASS (incident transitoire rejoue, wrapper utilise par l'etape du plan)"

echo "plan replay retry: PASS (echec de rendu transitoire rejoue, incident reseau patient, asset de release GitHub patient, rendu impossible durable toujours en echec)"
