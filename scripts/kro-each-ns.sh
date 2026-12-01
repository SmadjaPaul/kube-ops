#!/usr/bin/env bash
# PLT-693 : `kubectl-ro.sh get <ressource> -A -o json`, namespace par namespace, optio exclu.
#
# Optio 0.26.4 écrit OPTIO_CREDENTIAL_SECRET en valeur littérale dans la spécification de ses
# pods (namespace optio). L'identité agent-operator perd le rôle `view` cluster-wide au profit
# d'un RoleBinding `view` par namespace, optio exclu (kube-ops#2278) : la lecture `-A` des
# ressources que seul `view` accorde (pods, pvc, workloads, events core...) est alors refusée.
# Ce script donne le même résultat sans droit cluster-wide : il liste les namespaces
# (agent-operator-cluster-read), lit chacun sauf optio, kube-public et kube-node-lease, et
# fusionne les `items` en une List.
# Il n'élargit aucun droit et passe uniquement par scripts/kubectl-ro.sh.
#
# Usage : bash scripts/kro-each-ns.sh <ressource>[,<ressource>...] [options get...]
#   bash scripts/kro-each-ns.sh pods
#   bash scripts/kro-each-ns.sh deploy,sts,ds,cronjob
#   bash scripts/kro-each-ns.sh events --field-selector reason=PolicyViolation
# Sortie : JSON {"apiVersion":"v1","kind":"List","items":[...]} sur stdout, items triés par
# namespace. Échec (code 1, rien sur stdout, namespace nommé sur stderr) si la liste des
# namespaces est vide ou illisible, ou si un namespace est illisible ou rend une sortie sans
# `.items` : même contrat que l'appel `-A` d'origine. Les namespaces en suppression
# (status.phase Terminating) sont ignorés et nommés sur stderr.
# Variables : KUBECTL_RO_SCRIPT (faux wrapper des tests), KUBECTL_RO_CLUSTER (--cluster),
# KRO_EACH_NS_PARALLEL (lectures simultanées, défaut 8). Une session kubectl-ro
# (kro_session_begin) évite une préflight par lecture.
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
RO=${KUBECTL_RO_SCRIPT:-$HERE/kubectl-ro.sh}
# optio : clé en clair (PLT-693). kube-public et kube-node-lease : aucun RoleBinding view
# pour l'agent (hors destinations du projet Argo infrastructure, aucune charge à y lire).
EXCLUDED_NAMESPACES=' optio kube-public kube-node-lease '
PARALLEL=${KRO_EACH_NS_PARALLEL:-8}
[[ "$PARALLEL" =~ ^[1-9][0-9]?$ ]] || { echo "kro-each-ns: KRO_EACH_NS_PARALLEL invalide (1-99)" >&2; exit 64; }
[ "$#" -ge 1 ] || { echo "usage : kro-each-ns.sh <ressource>[,...] [options get...]" >&2; exit 64; }
for a in "$@"; do
  case "$a" in
    -A|--all-namespaces|--all-namespaces=*|--all_namespaces*|-n|-n*|--namespace|--namespace=*|-o|-o*|--output|--output=*)
      echo "kro-each-ns: '$a' interdit (namespace et sortie fixés par le script)" >&2; exit 64 ;;
  esac
done
command -v jq >/dev/null 2>&1 || { echo "kro-each-ns: jq requis" >&2; exit 2; }

ro() {
  if [ -n "${KUBECTL_RO_CLUSTER:-}" ]; then bash "$RO" --cluster "$KUBECTL_RO_CLUSTER" "$@"; else bash "$RO" "$@"; fi
}

work=$(mktemp -d "${TMPDIR:-/tmp}/kro-each-ns.XXXXXX")
trap 'rm -rf "$work"' EXIT

if ! ro get namespaces -o json >"$work/namespaces.json" 2>"$work/namespaces.err"; then
  echo "kro-each-ns: liste des namespaces illisible : $(tr '\n' ' ' <"$work/namespaces.err" | cut -c1-300)" >&2
  exit 1
fi
# Liste vide ou mal formée : échec (un cluster a toujours des namespaces ; une sortie vide
# avec rc=0 ne doit jamais passer pour « aucun objet »).
jq -e '(.items | type == "array") and (.items | length > 0)' "$work/namespaces.json" >/dev/null 2>&1 || {
  echo "kro-each-ns: liste des namespaces vide ou invalide" >&2; exit 1; }
# Un namespace en suppression perd son RoleBinding view avant de disparaître : il est
# ignoré, et nommé sur stderr. Ses objets sont eux-mêmes en cours de suppression.
for ns in $(jq -r '.items[] | select(.status.phase == "Terminating") | .metadata.name' "$work/namespaces.json"); do
  echo "kro-each-ns: $ns ignoré (namespace en suppression)" >&2
done
names=$(jq -r '.items[] | select(.status.phase != "Terminating") | .metadata.name' "$work/namespaces.json" | LC_ALL=C sort) || {
  echo "kro-each-ns: liste des namespaces invalide" >&2; exit 1; }

read_ns() { # read_ns NS ARGS... : écrit <ns>.json, <ns>.err et <ns>.rc
  local ns=$1 rc=0
  shift
  ro get "$@" -n "$ns" -o json >"$work/ns-$ns.json" 2>"$work/ns-$ns.err" || rc=$?
  echo "$rc" >"$work/ns-$ns.rc"
}

running=0
read_list=()
for ns in $names; do
  case "$EXCLUDED_NAMESPACES" in *" $ns "*) continue ;; esac
  read_list+=("$ns")
  read_ns "$ns" "$@" &
  running=$((running + 1))
  if [ "$running" -ge "$PARALLEL" ]; then wait; running=0; fi
done
wait

files=()
for ns in ${read_list[@]+"${read_list[@]}"}; do
  rc=$(cat "$work/ns-$ns.rc" 2>/dev/null || echo 1)
  if [ "$rc" != 0 ]; then
    echo "kro-each-ns: lecture de '$*' dans $ns impossible (rc=$rc) : $(tr '\n' ' ' <"$work/ns-$ns.err" | cut -c1-300)" >&2
    exit 1
  fi
  jq -e '.items | type == "array"' "$work/ns-$ns.json" >/dev/null 2>&1 || {
    echo "kro-each-ns: lecture de '$*' dans $ns : sortie vide ou sans .items (rc=0)" >&2
    exit 1
  }
  files+=("$work/ns-$ns.json")
done

if [ "${#files[@]}" -eq 0 ]; then # optio seul (ou tous en suppression) : rien à lire
  echo '{"apiVersion":"v1","kind":"List","items":[]}'
  exit 0
fi
jq -s '{apiVersion: "v1", kind: "List", items: (map(.items // []) | add // [])}' "${files[@]}" || {
  echo "kro-each-ns: sortie JSON invalide" >&2; exit 1; }
