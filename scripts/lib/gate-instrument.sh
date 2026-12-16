#!/usr/bin/env bash
# PLT-867 : instrumentation des tests de la porte.
#
# Un test publie ses mesures sur stdout ; scripts/run-checks-parallel.mjs les compte et les publie :
#   GATE_CASES=<n>          nombre de cas mesures (obligatoire avec des durees) ;
#   GATE_CASE <nom> <ms>    duree d'un cas (facultatif, repetable).
# Un test qui ne publie rien reste jouable (cas inconnus). Usage :
#   source "$repo_root/scripts/lib/gate-instrument.sh"
#   gate_case_begin "1. file vide"   # ouvre un cas : le precedent est publie
#   gate_case_end                     # ferme et publie le dernier cas ouvert
#   gate_cases                        # ferme le cas ouvert, publie les cas depuis son dernier appel
# Un cas compte des son ouverture (le dernier ouvert compte aussi) ; la porte
# refuse un compteur qui ne vaut pas les durees publiees. Aucune ecriture ni acces cluster.

# Horloge en millisecondes : EPOCHREALTIME (bash >= 5.0), sinon date +%s%N
# (GNU), sinon perl Time::HiRes (macOS, bash 3.2), sinon les secondes
# (granularite degradee).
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
    '' | *N)
      if command -v perl >/dev/null 2>&1 && ns="$(perl -MTime::HiRes=time -e 'printf "%d\n", time()*1000' 2>/dev/null)" && [ -n "$ns" ]; then
        printf '%s\n' "$ns"
      else
        printf '%s000\n' "$(date +%s)"
      fi
      ;;
    *) printf '%s\n' "$(( ns / 1000000 ))" ;;
  esac
}

# gate_case_begin <nom> : ouvre un cas ; le cas precedent, s'il existe, est
# publie avec sa duree. Le cas compte des son ouverture : le dernier cas
# ouvert compte comme les autres.
gate_case_begin() {
  local now
  now="$(gate_now_ms)"
  if [ -n "${_GATE_CASE_NAME:-}" ]; then
    printf 'GATE_CASE %s %s\n' "$_GATE_CASE_NAME" "$(( now - _GATE_CASE_START ))"
  fi
  _GATE_CASE_NAME="${1:-}"
  _GATE_CASE_START="$now"
  [ -n "$_GATE_CASE_NAME" ] || return 0
  _GATE_CASES=$(( ${_GATE_CASES:-0} + 1 ))
}

gate_case_end() {
  local now
  [ -n "${_GATE_CASE_NAME:-}" ] || return 0
  now="$(gate_now_ms)"
  printf 'GATE_CASE %s %s\n' "$_GATE_CASE_NAME" "$(( now - _GATE_CASE_START ))"
  _GATE_CASE_NAME=""
}

gate_cases() {
  gate_case_end; printf 'GATE_CASES=%s\n' "${_GATE_CASES:-0}"; _GATE_CASES=0
}
