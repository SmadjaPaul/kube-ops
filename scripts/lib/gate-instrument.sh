#!/usr/bin/env bash
# PLT-867 : instrumentation des tests de la porte.
#
# Un test publie ses mesures sur sa sortie standard ; le lanceur de la porte
# (scripts/run-checks-parallel.mjs) les lit dans le journal du test, les compte
# et les publie dans le bilan consolide et dans le manifeste JSON de la porte :
#   GATE_CASES=<n>          nombre de cas mesures par le test (facultatif) ;
#   GATE_CASE <nom> <ms>    duree d'un cas (facultatif, repetable).
# Un test qui ne publie rien reste jouable : la porte compte ses cas comme
# inconnus. Un test bash source ce fichier :
#   source "$repo_root/scripts/lib/gate-instrument.sh"
#   gate_case_begin "1. file vide"   # ouvre un cas : le precedent est publie
#   gate_case_end                     # ferme et publie le dernier cas ouvert
#   gate_cases                        # publie le nombre de cas mesures
# Aucune ecriture, aucun reseau, aucun acces cluster.

# Horloge en millisecondes : EPOCHREALTIME (bash >= 5.0), sinon date +%s%N
# (GNU), sinon les secondes (bash 3.2 de macOS, granularite degradee).
gate_now_ms() {
  local now sec frac ns
  now="${EPOCHREALTIME:-}"
  if [[ "$now" == *.* ]]; then
    sec="${now%%.*}"
    frac="${now#*.}"
    frac="${frac}000"
    printf '%s\n' "$(( sec * 1000 + 10#${frac:0:3} ))"
    return 0
  fi
  ns="$(date +%s%N 2>/dev/null || true)"
  case "$ns" in
    '' | *N) printf '%s000\n' "$(date +%s)" ;;
    *) printf '%s\n' "$(( ns / 1000000 ))" ;;
  esac
}

# gate_case_begin <nom> : ouvre un cas ; le cas precedent, s'il existe, est
# publie avec sa duree.
gate_case_begin() {
  local now
  now="$(gate_now_ms)"
  if [ -n "${_GATE_CASE_NAME:-}" ]; then
    printf 'GATE_CASE %s %s\n' "$_GATE_CASE_NAME" "$(( now - _GATE_CASE_START ))"
    _GATE_CASES=$(( ${_GATE_CASES:-0} + 1 ))
  fi
  _GATE_CASE_NAME="${1:-}"
  _GATE_CASE_START="$now"
}

# gate_case_end : publie le dernier cas ouvert.
gate_case_end() {
  local now
  [ -n "${_GATE_CASE_NAME:-}" ] || return 0
  now="$(gate_now_ms)"
  printf 'GATE_CASE %s %s\n' "$_GATE_CASE_NAME" "$(( now - _GATE_CASE_START ))"
  _GATE_CASES=$(( ${_GATE_CASES:-0} + 1 ))
  _GATE_CASE_NAME=""
}

# gate_cases : publie le nombre de cas mesures (le nombre vient de la mesure).
gate_cases() {
  printf 'GATE_CASES=%s\n' "${_GATE_CASES:-0}"
}
