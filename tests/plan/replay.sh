#!/usr/bin/env bash
# Rejeu de commits reels : le garde doit detecter ce qu'il doit detecter.
#   b9a307f7 (retrait d'un PVC Retain sans Prune=false)      -> BLOCK (rc 3)
#   e63fc72e (retrait d'un PVC proteges par Delete=false seul) -> BLOCK (rc 3)
#   35326c66 (documentation seule)                             -> PASS  (rc 0)
# Exige le depot complet (fetch-depth 0). Niveau de preuve : STATIC.
#
# Un rc 2 (BLOCKED, « rendu impossible ») n'est pas un verdict du plan : c'est un echec de
# rendu, le plus souvent un chart Helm injoignable (reseau). Ces echecs sont transitoires :
# le calcul est relance avant de conclure. Les verdicts attendus (0 PASS, 3 BLOCK) restent
# verifies tels quels : seul un rendu impossible est reessaye, jamais un verdict.
#
# Trois budgets : un incident reseau temporaire (5xx, timeout) est rejoue plus longtemps
# qu'une erreur de configuration, qui ne partira pas ; un asset de release GitHub non
# servi (« 618 jwt:expired ») a un budget encore plus long, comme dans
# scripts/lib/render-cache.sh (PLT-607) : le CDN GitHub peut degrader plusieurs minutes
# d'affilee.
set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
PY=${PLAN_PYTHON:-python3}
OUT=${REPLAY_OUT:-$(mktemp -d)}
mkdir -p "$OUT"
fail=0

# Les racines Atlantis ont ete retirees de roots.txt (PLT-46), mais le rejeu de
# e63fc72e doit encore les rendre : roots de rejeu = roots.txt + racines retirees.
REPLAY_ROOTS="$OUT/replay-roots.txt"
{ cat "$ROOT/scripts/plan/roots.txt"; echo "k8s/poc/atlantis-plan-only"; echo "k8s/poc/atlantis-apps"; } >"$REPLAY_ROOTS"

# Nombre de calculs par commit quand le rendu est impossible (2 = rc du plan).
REPLAY_ATTEMPTS=${REPLAY_ATTEMPTS:-3}
case "$REPLAY_ATTEMPTS" in (''|*[!0-9]*) REPLAY_ATTEMPTS=3 ;; esac
[ "$REPLAY_ATTEMPTS" -ge 1 ] || REPLAY_ATTEMPTS=1
# Pause entre deux tentatives (secondes).
REPLAY_RETRY_SLEEP=${REPLAY_RETRY_SLEEP:-10}
# Meme chose pour un incident reseau temporaire : plus de tentatives, pause plus longue
# (le CDN GitHub peut degrader plusieurs minutes d'affilee).
REPLAY_TRANSIENT_ATTEMPTS=${REPLAY_TRANSIENT_ATTEMPTS:-6}
case "$REPLAY_TRANSIENT_ATTEMPTS" in (''|*[!0-9]*) REPLAY_TRANSIENT_ATTEMPTS=6 ;; esac
[ "$REPLAY_TRANSIENT_ATTEMPTS" -ge 1 ] || REPLAY_TRANSIENT_ATTEMPTS=1
REPLAY_TRANSIENT_SLEEP=${REPLAY_TRANSIENT_SLEEP:-30}
# Et pour un asset de release GitHub non servi (« 618 jwt:expired ») : le budget le plus
# long. Le 2026-11-30, le CDN GitHub a degrade plusieurs minutes d'affilee pendant le
# rejeu de b9a307f7 : les six tentatives du budget transitoire n'y suffisaient pas.
REPLAY_ASSET_ATTEMPTS=${REPLAY_ASSET_ATTEMPTS:-12}
case "$REPLAY_ASSET_ATTEMPTS" in (''|*[!0-9]*) REPLAY_ASSET_ATTEMPTS=12 ;; esac
[ "$REPLAY_ASSET_ATTEMPTS" -ge 1 ] || REPLAY_ASSET_ATTEMPTS=1
REPLAY_ASSET_SLEEP=${REPLAY_ASSET_SLEEP:-30}

# Incident reseau temporaire sur le telechargement d'un chart : l'asset GitHub renvoie
# « 618 jwt:expired », ou une erreur 5xx / timeout. Mots-cles repris de
# scripts/lib/render-cache.sh (PLT-652), ou le CDN GitHub en est absent.
_transient_render_failure() { # <sortie du plan> : vrai si l'echec est un incident reseau
  local out=$1
  [ -s "$out" ] || return 1
  grep -qiE '618 jwt:expired|429 Too Many Requests|500 Internal Server Error|502 Bad Gateway|503 Service Unavailable|504 Gateway Timeout|TLS handshake timeout|i/o timeout|connection reset by peer|connection refused|unexpected EOF|no such host' "$out"
}

# Asset de release GitHub non servi (PLT-607) : « 618 jwt:expired », ou une URL de
# release que kustomize ne sait pas telecharger. Meme contrat que
# scripts/lib/render-cache.sh : cette forme est reconnue avant l'incident reseau
# generique, car son budget de rejeu est plus long.
_release_asset_render_failure() { # <sortie du plan> : vrai si l'asset de release est en cause
  local out=$1
  [ -s "$out" ] || return 1
  grep -qE "618 jwt:expired|accumulating resources from 'https://github\.com/[^']+/releases/download/[^']+': URL is a git repository" "$out"
}

replay() {
  local commit=$1 want=$2 label=$3
  local rc attempt=1 budget pause
  while :; do
    "$PY" "$ROOT/scripts/plan/plan_diff.py" pr --repo "$ROOT" --roots "$REPLAY_ROOTS" \
      --base-ref "$commit^" --head-ref "$commit" \
      --json "$OUT/$commit.json" --md "$OUT/$commit.md" >"$OUT/$commit.stdout" 2>&1
    rc=$?
    # rc 2 : rendu impossible (chart injoignable, reseau). Ce n'est pas un verdict du
    # plan, on reessaie ; un verdict (0 ou 3) sort de la boucle tel quel.
    [ "$rc" -eq 2 ] || break
    # Budget : l'asset de release GitHub d'abord (le plus long, le CDN peut degrader
    # plusieurs minutes), puis l'incident reseau temporaire, puis le budget court.
    if _release_asset_render_failure "$OUT/$commit.stdout"; then
      budget=$REPLAY_ASSET_ATTEMPTS
      pause=$REPLAY_ASSET_SLEEP
    elif _transient_render_failure "$OUT/$commit.stdout"; then
      budget=$REPLAY_TRANSIENT_ATTEMPTS
      pause=$REPLAY_TRANSIENT_SLEEP
    else
      budget=$REPLAY_ATTEMPTS
      pause=$REPLAY_RETRY_SLEEP
    fi
    if [ "$attempt" -ge "$budget" ]; then
      break
    fi
    attempt=$((attempt + 1))
    echo "REPLAY $commit $label : rendu impossible (rc=2), tentative $attempt/$budget"
    sleep "$pause"
  done
  if [ "$rc" -eq "$want" ]; then
    echo "REPLAY $commit $label : PASS (rc=$rc attendu $want)"
  else
    echo "REPLAY $commit $label : FAIL (rc=$rc, attendu $want)"
    tail -20 "$OUT/$commit.stdout"
    fail=1
  fi
}

replay b9a307f7 3 "retrait PVC Retain sans protection"
replay e63fc72e 3 "retrait PVC Delete=false seul"
replay 35326c66 0 "documentation seule"

# Le rejeu b9a307f7 doit nommer le PVC retire, pas seulement echouer.
if grep -q "audiobookrequest-config" "$OUT/b9a307f7.md" 2>/dev/null; then
  echo "REPLAY b9a307f7 nomme audiobookrequest-config : PASS"
else
  echo "REPLAY b9a307f7 nomme audiobookrequest-config : FAIL"
  fail=1
fi
if grep -q "atlantis-pilot-data" "$OUT/e63fc72e.md" 2>/dev/null; then
  echo "REPLAY e63fc72e nomme atlantis-pilot-data : PASS"
else
  echo "REPLAY e63fc72e nomme atlantis-pilot-data : FAIL"
  fail=1
fi

# L'etape suivante du job (« Plan base to head ») lance le plan sans budget de rejeu : un
# incident transitoire du CDN GitHub y suffit a rendre le job rouge.
[ -n "${GITHUB_ENV:-}" ] && [ -n "${PLAN_PYTHON:-}" ] &&
  printf 'PLAN_PYTHON_REAL=%s\nPLAN_PYTHON=%s\n' "$PLAN_PYTHON" "$ROOT/tests/plan/plan-retry.sh" >>"$GITHUB_ENV"
exit "$fail"
