#!/usr/bin/env bash
# Releve en lecture seule des connexions sortantes des runners CI vers 10.0.0.0/8 (PLT-1031, homelab).
#
# Hubble garde ses evenements dans un tampon circulaire en memoire, commun a tout le noeud : une seule
# lecture ne couvre que quelques instants. Ce script lit donc en boucle, dedoublonne par uuid, puis regroupe
# par namespace, scale set, destination, port, verdict et politiques qui autorisent. Une ligne sans
# regle propre au scale set est a expliquer avant tout retrait. La colonne port donne `icmp4/TYPE` pour un message ICMP et `-` pour un flux sans protocole lu.
#
# Usage : bash scripts/arc-runner-flows.sh [MINUTES] [INTERVALLE_S]     (defaut 60 et 10)
#   MINUTES : duree totale du releve ; INTERVALLE_S : pause entre deux lectures.
#   KUBECTL_RO_SCRIPT=<chemin> remplace scripts/kubectl-ro.sh (tests seulement).
#
# Lecture continue : bash scripts/arc-runner-flows.sh --follow 127.0.0.1:PORT [MINUTES]   (1 a 240, defaut 60)
#   Pour un tampon plus court qu'une lecture. scripts/kubectl-ro.sh refuse `--follow` : ce mode ne passe pas par lui
#   et n'ouvre aucun acces. Le tunnel local vers hubble-relay est ouvert avant, par un agent admin mandate
#   (docs/runbooks/arc-runners-network.md). PARTIAL si des evenements sont perdus, si le flux est coupe ou si le poste s'endort.
# Droits du premier mode : identite agent-operator de scripts/kubectl-ro.sh. Ouvre un port-forward vers hubble-relay ;
# aucun exec, aucun objet cree ou modifie dans le cluster.
# Sortie : COVERAGE par lecture sur stderr ; tableau TSV et FLOW_SURVEY=... sur stdout.
# PARTIAL : une lecture a echoue, a atteint 1000 lignes, a signale des evenements perdus ou un noeud indisponible,
# ou le tampon est plus court que l'intervalle :
# l'absence d'un flux n'est alors pas une preuve. Codes : 0 COMPLETE, 1 PARTIAL, 2 usage.
set -euo pipefail
filters=(--type policy-verdict --traffic-direction egress --to-ip 10.0.0.0/8 --output jsonpb)
follow=""
if [[ ${1:-} == --follow ]]; then
  follow=${2:-}; minutes=${3:-60}
  [[ $follow =~ ^127\.0\.0\.1:[0-9]{1,5}$ && $minutes =~ ^[0-9]{1,3}$ ]] && ((10#$minutes >= 1 && 10#$minutes <= 240)) ||
    { echo "usage: arc-runner-flows.sh --follow 127.0.0.1:PORT [MINUTES 1-240]" >&2; exit 2; }
  command -v hubble >/dev/null || { echo "ERROR: hubble CLI missing" >&2; exit 2; }
  set --
fi
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
[[ -n $follow ]] || minutes=${1:-60}; every=${2:-10}
[[ $minutes =~ ^[0-9]+$ && $every =~ ^[1-9][0-9]*$ ]] || { echo "usage: arc-runner-flows.sh [MINUTES] [INTERVALLE_S]" >&2; exit 2; }
# shellcheck source=scripts/lib/kube-read.sh
. "$here/lib/kube-read.sh"
from=()
for ns in arc-runners arc-runners-agent-harness arc-runners-atlas arc-runners-devices arc-runners-ha-config \
  arc-runners-kube-ops arc-runners-kube-ops-pr arc-runners-orilue arc-runners-website; do from+=(--from-namespace "$ns"); done
tmp=$(mktemp -d); pid=""; trap '[[ -z $pid ]] || kill "$pid" 2>/dev/null || true; rm -rf "$tmp"' EXIT
table() { # flux JSON (un par ligne) dans $tmp/all
  printf 'count\tnamespace\tscale_set\tdestination\tport\tverdict\tallowed_by\n'
  jq -rs 'unique_by(.uuid) | map({
      ns: .source.namespace,
      set: ([.source.labels[]? | select(test("actions.github.com/scale-set-name=")) | sub(".*="; "")] | first // "-"),
      dst: (if (.destination.namespace // "") != "" then .destination.namespace + "/" + (.destination.workloads[0].name // .destination.pod_name // "-")
            else .IP.destination + " " + ([.destination.labels[]? | select(startswith("reserved:"))] | join(",")) end),
      port: (.l4 // {} | if (.TCP // .UDP) then ((.TCP // .UDP).destination_port // "-" | tostring)
             elif .ICMPv4 then "icmp4/\(.ICMPv4.type // 0)" elif .ICMPv6 then "icmp6/\(.ICMPv6.type // 0)" else "-" end),
      verdict: .verdict,
      by: ([.egress_allowed_by[]?, .egress_denied_by[]? | .name] | unique | join(",") | if . == "" then "-" else . end)})
    | group_by(.)[] | [length, .[0].ns, .[0].set, .[0].dst, .[0].port, .[0].verdict, .[0].by] | @tsv' "$tmp/all" | sort -rn
}
# Les pertes arrivent en lignes sans `.flow` : les compter dans les deux modes.
lost_in() { jq -s '[.[] | .lost_events // empty | (.num_events_lost // 1 | tonumber)] | add // 0' "$1"; }
nodes_in() { jq -s '[.[] | .node_status // empty | select((.state_change // "") | test("UNAVAILABLE|GONE|ERROR"))] | length' "$1"; }
if [[ -n $follow ]]; then
  # Une seule connexion, sans environnement ni fichier de configuration : rien ne change le serveur ou les filtres.
  hub() { env -i PATH="$PATH" HOME="$tmp" hubble --server "$follow" "$@"; }
  hub status >/dev/null 2>"$tmp/err" || { echo "ERROR: no hubble-relay on $follow: $(tail -1 "$tmp/err" | cut -c1-160)" >&2; exit 2; }
  : >"$tmp/raw"; cuts=0; stalls=0; start=$(date +%s); seen=$start; tick=${ARC_FLOWS_TICK:-5}
  end=$((start + ${ARC_FLOWS_SECONDS:-$((10#$minutes * 60))}))
  while (($(date +%s) < end)); do
    if [[ -z $pid ]]; then
      env -i PATH="$PATH" HOME="$tmp" hubble --server "$follow" observe --follow "${from[@]}" "${filters[@]}" >>"$tmp/raw" 2>>"$tmp/err" &
      pid=$!; echo "FOLLOW=STARTED cuts=$cuts" >&2
    fi
    sleep "$tick"; now=$(date +%s)
    # Un ecart entre deux tours : poste endormi, flux non lu pendant ce temps.
    ((now - seen <= tick + 30)) || { stalls=$((stalls + 1)); echo "FOLLOW=STALLED seconds=$((now - seen))" >&2; }
    seen=$now
    if ! kill -0 "$pid" 2>/dev/null; then
      wait "$pid" 2>/dev/null || true; pid=""; cuts=$((cuts + 1))
      echo >>"$tmp/raw" # une ligne coupee ne doit pas avaler la premiere de la reprise
      echo "FOLLOW=CUT n=$cuts $(tail -1 "$tmp/err" | cut -c1-160)" >&2
    fi
  done
  if [[ -n $pid ]]; then kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; pid=""; fi
  hub status >/dev/null 2>&1 || cuts=$((cuts + 1)) # tunnel mort sans que le flux le dise
  jq -cR 'fromjson? // empty' "$tmp/raw" >"$tmp/ok"
  jq -c 'select(.flow != null) | .flow' "$tmp/ok" >"$tmp/all"
  lost=$(lost_in "$tmp/ok")
  nodes=$(nodes_in "$tmp/ok")
  table
  state=COMPLETE; ((cuts == 0 && stalls == 0 && lost == 0 && nodes == 0)) || state=PARTIAL
  echo "FLOW_SURVEY=$state mode=follow flows=$(wc -l <"$tmp/all" | tr -d ' ') cuts=$cuts stalls=$stalls lost_events=$lost node_errors=$nodes duration_s=$(($(date +%s) - start))"
  [[ $state == COMPLETE ]]; exit
fi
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
  if ! kro hubble observe "${from[@]}" "${filters[@]}" --last 1000 >"$tmp/one" 2>"$tmp/err"; then
    bad=$((bad + 1)); echo "READ=FAIL n=$reads $(tail -1 "$tmp/err" | cut -c1-160)" >&2
  elif (( $(wc -l <"$tmp/one") >= 1000 )); then bad=$((bad + 1)); echo "READ=TRUNCATED n=$reads" >&2; fi
  jq -c 'select(.flow != null) | .flow' "$tmp/one" >>"$tmp/all" 2>/dev/null || bad=$((bad + 1))
  lost=$(lost_in "$tmp/one" 2>/dev/null) || lost=unknown; nodes=$(nodes_in "$tmp/one" 2>/dev/null) || nodes=unknown
  [[ $lost == 0 && $nodes == 0 ]] || { bad=$((bad + 1)); echo "READ=LOST n=$reads lost_events=$lost node_errors=$nodes" >&2; }
  if [[ -z $cover ]]; then bad=$((bad + 1))
  else
    [[ -n $min_cover && $min_cover -le $cover ]] || min_cover=$cover
    (( gap <= cover )) || bad=$((bad + 1))
  fi
  echo "COVERAGE n=$reads buffer_seconds=${cover:-unknown} gap_seconds=$gap" >&2
  (( $(date +%s) < end )) || break
  sleep "$every"
done
table
state=COMPLETE; (( bad == 0 )) || state=PARTIAL
echo "FLOW_SURVEY=$state reads=$reads incidents=$bad duration_s=$(($(date +%s) - start)) min_buffer_s=${min_cover:-unknown}"
[[ $state == COMPLETE ]]
