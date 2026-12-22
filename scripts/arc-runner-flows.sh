#!/usr/bin/env bash
# Releve en lecture seule des connexions sortantes des runners CI vers 10.0.0.0/8 (PLT-1031, homelab).
#
# Hubble garde ses evenements dans un tampon circulaire en memoire, commun a tout le noeud : une seule
# lecture ne couvre que quelques instants. Ce script lit donc en boucle, dedoublonne par uuid, puis regroupe
# par namespace, scale set, destination, port, verdict et politiques qui autorisent. Une ligne dont la seule
# politique est `clusterwide-dns-kubeapi` est un besoin sans regle precise.
#
# Usage : bash scripts/arc-runner-flows.sh [MINUTES] [INTERVALLE_S]     (defaut 60 et 10)
#   MINUTES : duree totale du releve ; INTERVALLE_S : pause entre deux lectures.
#   KUBECTL_RO_SCRIPT=<chemin> remplace scripts/kubectl-ro.sh (tests seulement).
# Droits : identite agent-operator de scripts/kubectl-ro.sh. Ouvre un port-forward vers hubble-relay ;
# aucun exec, aucun objet cree ou modifie dans le cluster.
# Sortie : COVERAGE par lecture sur stderr ; tableau TSV et FLOW_SURVEY=... sur stdout.
# PARTIAL : une lecture a echoue, a atteint 1000 lignes, ou le tampon est plus court que l'intervalle :
# l'absence d'un flux n'est alors pas une preuve. Codes : 0 COMPLETE, 1 PARTIAL, 2 usage.
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
minutes=${1:-60}; every=${2:-10}
[[ $minutes =~ ^[0-9]+$ && $every =~ ^[1-9][0-9]*$ ]] || { echo "usage: arc-runner-flows.sh [MINUTES] [INTERVALLE_S]" >&2; exit 2; }
# shellcheck source=scripts/lib/kube-read.sh
. "$here/lib/kube-read.sh"
from=()
for ns in arc-runners arc-runners-agent-harness arc-runners-atlas arc-runners-ha-config \
  arc-runners-kube-ops arc-runners-kube-ops-pr arc-runners-website; do from+=(--from-namespace "$ns"); done
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
kro_session_begin "$tmp" # un seul preflight par session, renouvele a son expiration
: >"$tmp/all"; reads=0; bad=0; min_cover=""
start=$(date +%s); end=$((start + minutes * 60)); last=$start
while :; do
  reads=$((reads + 1)); now=$(date +%s); gap=$((now - last)); last=$now
  # Couverture reelle = taille du tampon / debit : « Current/Max Flows: 4,095/4,095 », « Flows/s: 41.2 ».
  kro hubble status >"$tmp/status" 2>/dev/null || : >"$tmp/status"
  size=$(tr -d , <"$tmp/status" | sed -nE 's#.*Max Flows: *[0-9]+/([0-9]+).*#\1#p')
  rate=$(tr -d , <"$tmp/status" | sed -nE 's#.*Flows/s: *([0-9.]+).*#\1#p')
  cover=$(awk -v m="${size:-0}" -v r="${rate:-0}" 'BEGIN {if (m > 0 && r > 0) printf "%d", m / r}')
  if ! kro hubble observe "${from[@]}" --type policy-verdict --traffic-direction egress --to-ip 10.0.0.0/8 --last 1000 --output jsonpb >"$tmp/one" 2>"$tmp/err"; then
    bad=$((bad + 1)); echo "READ=FAIL n=$reads $(tail -1 "$tmp/err" | cut -c1-160)" >&2
  elif (( $(wc -l <"$tmp/one") >= 1000 )); then bad=$((bad + 1)); echo "READ=TRUNCATED n=$reads" >&2; fi
  jq -c 'select(.flow != null) | .flow' "$tmp/one" >>"$tmp/all" 2>/dev/null || bad=$((bad + 1))
  if [[ -z $cover ]]; then bad=$((bad + 1))
  else
    [[ -n $min_cover && $min_cover -le $cover ]] || min_cover=$cover
    (( gap <= cover )) || bad=$((bad + 1))
  fi
  echo "COVERAGE n=$reads buffer_seconds=${cover:-unknown} gap_seconds=$gap" >&2
  (( $(date +%s) < end )) || break
  sleep "$every"
done
printf 'count\tnamespace\tscale_set\tdestination\tport\tverdict\tallowed_by\n'
jq -rs 'unique_by(.uuid) | map({
    ns: .source.namespace,
    set: ([.source.labels[]? | select(test("actions.github.com/scale-set-name=")) | sub(".*="; "")] | first // "-"),
    dst: (if (.destination.namespace // "") != "" then .destination.namespace + "/" + (.destination.workloads[0].name // .destination.pod_name // "-")
          else .IP.destination + " " + ([.destination.labels[]? | select(startswith("reserved:"))] | join(",")) end),
    port: ((.l4.TCP // .l4.UDP // {}).destination_port // "-" | tostring),
    verdict: .verdict,
    by: ([.egress_allowed_by[]?, .egress_denied_by[]? | .name] | unique | join(",") | if . == "" then "-" else . end)})
  | group_by(.)[] | [length, .[0].ns, .[0].set, .[0].dst, .[0].port, .[0].verdict, .[0].by] | @tsv' "$tmp/all" | sort -rn
state=COMPLETE; (( bad == 0 )) || state=PARTIAL
echo "FLOW_SURVEY=$state reads=$reads incidents=$bad duration_s=$(($(date +%s) - start)) min_buffer_s=${min_cover:-unknown}"
[[ $state == COMPLETE ]]
