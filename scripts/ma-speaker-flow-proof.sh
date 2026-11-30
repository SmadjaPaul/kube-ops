#!/usr/bin/env bash
# Preuve RUNTIME : Music Assistant (namespace music-assistant) atteint les
# enceintes du VLAN Media (Chromecast / Android TV) et Cilium laisse passer les
# flux de controle Cast 8008, 8009, 8443 (PRD-125, reste de PRD-88).
# Usage : bash scripts/ma-speaker-flow-proof.sh [--speaker IP]... [--ports P,P]
#         [--provider chromecast|sonos|all] [--last N] [--namespace NS]
# Etat vu (Git) : IP des enceintes (reconcile/desired.json), CIDR et ports admis
# (networkpolicy.yaml). Runtime : `scripts/kubectl-ro.sh hubble observe --output json`
# (identite agent, relais Hubble de kube-system) ; le JSON est demande car le CLI sort
# par defaut en `compact` (texte) illisible ici. Lecture seule : aucun jeton, aucune
# ecriture, aucun port fixe. Sortie : CHECK ma-speaker-{policy,control,drops,return}
# PASS|FAIL|BLOCKED <raison> puis MA_SPEAKER_PROOF=PASS|FAIL|BLOCKED (code 0, 1, 2).
# Le flux de retour prouve que l'enceinte repond vers le namespace (SNAT non compare).
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/kube-read.sh
source "$HERE/lib/kube-read.sh"
KRO=${KUBECTL_RO_SCRIPT:-$HERE/kubectl-ro.sh}
APP_DIR=${MA_APP_DIR:-$(cd "$HERE/.." && pwd)/k8s/applications/automation/music-assistant}
DESIRED="$APP_DIR/reconcile/desired.json"
POLICY="$APP_DIR/networkpolicy.yaml"
NS=music-assistant
PROVIDER=chromecast
PORTS=8008,8009,8443
LAST=200
SPEAKERS=()

usage() { echo "usage: ma-speaker-flow-proof.sh [--speaker IP]... [--ports P,P] [--provider chromecast|sonos|all] [--last N] [--namespace NS]" >&2; exit 2; }
die() { echo "ma-speaker-flow-proof: $*" >&2; echo "MA_SPEAKER_PROOF=BLOCKED"; exit 2; }

while [ "$#" -gt 0 ]; do
  case "$1" in
    --speaker) [ "$#" -ge 2 ] || usage; SPEAKERS+=("$2"); shift 2 ;;
    --ports) [ "$#" -ge 2 ] || usage; PORTS="$2"; shift 2 ;;
    --provider) [ "$#" -ge 2 ] || usage; PROVIDER="$2"; shift 2 ;;
    --last) [ "$#" -ge 2 ] || usage; LAST="$2"; shift 2 ;;
    --namespace) [ "$#" -ge 2 ] || usage; NS="$2"; shift 2 ;;
    *) usage ;;
  esac
done

[[ $LAST =~ ^[0-9]{1,4}$ ]] && [ "$LAST" -ge 1 ] && [ "$LAST" -le 1000 ] || die "--last doit etre un entier de 1 a 1000"
[[ $NS =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || die "--namespace invalide: $NS"
[[ $PROVIDER =~ ^[a-z]+$ ]] || die "--provider invalide: $PROVIDER"
IFS=',' read -r -a PORT_LIST <<<"$PORTS"
[ "${#PORT_LIST[@]}" -gt 0 ] || die "--ports vide"
for p in "${PORT_LIST[@]}"; do
  [[ $p =~ ^[0-9]{1,5}$ ]] && [ "$p" -ge 1 ] && [ "$p" -le 65535 ] || die "--ports invalide: $p"
done
for t in jq yq python3; do command -v "$t" >/dev/null || die "$t absent"; done
[ -r "$DESIRED" ] || die "desired.json absent: $DESIRED"
[ -r "$POLICY" ] || die "networkpolicy.yaml absent: $POLICY"

work="$(mktemp -d "${TMPDIR:-/tmp}/ma-speaker-flow.XXXXXX")"
trap 'rm -rf "$work"' EXIT
kro_session_begin "$work" # un seul preflight pour toutes les lectures Hubble

# --- etat voulu : les enceintes declarees ------------------------------------------
jq -e . "$DESIRED" >/dev/null 2>&1 || die "desired.json illisible: $DESIRED"
if [ "${#SPEAKERS[@]}" -eq 0 ]; then
  mapfile -t SPEAKERS < <(jq -r --arg p "$PROVIDER" '[ .providers[]? | select($p == "all" or .domain == $p) | .values.manual_discovery_ip_addresses[]? ] | .[]' "$DESIRED")
fi
[ "${#SPEAKERS[@]}" -gt 0 ] || die "aucune enceinte declaree pour le fournisseur $PROVIDER"
yq -o=json -I=0 '.spec.egress // []' "$POLICY" >"$work/egress.json" 2>/dev/null || die "networkpolicy.yaml illisible: $POLICY"

# Ports de sortie admis pour une IP (politique Cilium : egress.toCIDR).
admitted_ports() { # <ip>
  python3 -I - "$work/egress.json" "$1" 2>/dev/null <<'PY' || true
import ipaddress, json, sys
rules = json.load(open(sys.argv[1]))
ip = ipaddress.ip_address(sys.argv[2])
ports = {str(p["port"]) for r in rules
         if any(ip in ipaddress.ip_network(c) for c in r.get("toCIDR", []))
         for tp in r.get("toPorts", []) for p in tp.get("ports", [])}
print(",".join(sorted(ports)))
PY
}

# --- runtime : flux Hubble ---------------------------------------------------------
OBS_RAW=""
OBS_RC=0
observe() { # <filtres hubble> : remplit OBS_RAW / OBS_RC (stderr laisse a l'appelant)
  OBS_RC=0
  OBS_RAW=$(bash "$KRO" hubble observe "$@") || OBS_RC=$?
}

# Resume des flux : verdict, ports, noeud. Cles normalisees en minuscules sans tirets bas ; le CLI sort un document JSON par flux.
JQ_SUMMARY='
def norm: if type == "object" then to_entries | map({((.key|ascii_downcase|gsub("_";""))): (.value|norm)}) | add
           elif type == "array" then map(norm) else . end;
def fl:
  if type == "array" then .
  elif type == "object" then (norm | if (.flows|type)=="array" then .flows elif (.flow|type)=="object" then [.flow] else [.] end)
  else [] end;
def v: (.verdict // .policyverdict // "") | tostring | ascii_upcase | sub("^VERDICT_"; "");
def dport: (if (.destination|type)=="object" then (.destination.port // "") else "" end) | tostring;
def dnode: (.nodename // "") | tostring;
map(fl) | add // [] | map(norm) | . as $f
| { fwd: [$f[] | select(v == "FORWARDED")], drop: [$f[] | select(v == "DROPPED")] }
| [ (.fwd|length), (.drop|length),
    ([.fwd[] | dport] | map(select(. != "")) | unique | join(",")),
    ([.fwd[] | dnode] | map(select(. != "")) | unique | join(",")) ] | @tsv'

# Une sortie illisible (compact, erreur) ne prouve aucun flux : BLOCKED. Une sortie
# vide = aucun flux observe : 0 flux DROPPED pour une requete filtree par verdict.
summarize() { # : 0 si la sortie JSON a ete analysee, 1 sinon
  local line
  FWD=0 DROP=0 FWD_PORTS="" FWD_NODES=""
  if line=$(jq -rs "$JQ_SUMMARY" <<<"$OBS_RAW" 2>/dev/null) && [ -n "$line" ]; then
    IFS=$'\t' read -r FWD DROP FWD_PORTS FWD_NODES <<<"$line"
    FWD=${FWD:-0}
    DROP=${DROP:-0}
    return 0
  fi
  return 1
}

worst=0
add_check() { # <id> <PASS|FAIL|BLOCKED> <raison>
  echo "CHECK $1 $2 $3"
  case "$2" in
    FAIL) worst=1 ;;
    BLOCKED) [ "$worst" -eq 1 ] || worst=2 ;;
  esac
}

on_ports() { # ports vus qui font partie des ports de controle demandes
  local seen=$1 p out=""
  IFS=',' read -r -a seen_list <<<"$seen"
  for p in "${seen_list[@]}"; do
    case ",$PORTS," in *",$p,"*) out="${out:+$out,}$p" ;; esac
  done
  printf '%s' "$out"
}

for ip in "${SPEAKERS[@]}"; do
  # 1. etat voulu : l'enceinte et les ports de controle sont-ils admis ?
  adm=$(admitted_ports "$ip")
  missing=""
  for p in "${PORT_LIST[@]}"; do
    case ",$adm," in *",$p,"*) ;; *) missing="${missing:+$missing,}$p" ;; esac
  done
  if [ -z "$adm" ]; then
    add_check ma-speaker-policy FAIL "$ip hors des CIDR admis en sortie"
  elif [ -n "$missing" ]; then
    add_check ma-speaker-policy FAIL "$ip : ports de controle non admis ($missing)"
  else
    add_check ma-speaker-policy PASS "$ip admis en sortie ($PORTS)"
  fi

  # 2. drops : la politique ne doit rien refuser vers cette enceinte
  drop_total=0
  observe --from-namespace "$NS" --to-ip "$ip" --verdict DROPPED --last "$LAST" --output json
  if [ "$OBS_RC" -ne 0 ]; then
    add_check ma-speaker-drops BLOCKED "acces Hubble refuse (rc=$OBS_RC)"
  elif ! summarize; then
    add_check ma-speaker-drops BLOCKED "sortie Hubble illisible (ni JSON ni verdict)"
  else
    drop_total=$DROP
    if [ "$DROP" -gt 0 ]; then
      add_check ma-speaker-drops FAIL "$DROP flux DROPPED vers $ip (POLICY_DENIED)"
    else
      add_check ma-speaker-drops PASS "0 flux DROPPED vers $ip"
    fi
  fi

  # 3. controle : Music Assistant -> enceinte, verdict FORWARDED
  observe --from-namespace "$NS" --to-ip "$ip" --verdict FORWARDED --last "$LAST" --print-node-name --output json
  if [ "$OBS_RC" -ne 0 ]; then
    add_check ma-speaker-control BLOCKED "acces Hubble refuse (rc=$OBS_RC)"
  elif ! summarize; then
    add_check ma-speaker-control BLOCKED "sortie Hubble illisible (ni JSON ni verdict)"
  else
    hit=$(on_ports "$FWD_PORTS")
    node_note=""
    if [ -n "$FWD_NODES" ]; then node_note=", noeud $FWD_NODES"; fi
    if [ -n "$hit" ]; then
      add_check ma-speaker-control PASS "$FWD flux FORWARDED vers $ip ($hit$node_note)"
    elif [ "$FWD" -gt 0 ]; then
      add_check ma-speaker-control PASS "$FWD flux FORWARDED vers $ip (port non attribue)"
    elif [ "$drop_total" -gt 0 ]; then
      add_check ma-speaker-control FAIL "aucun flux FORWARDED vers $ip, $drop_total flux DROPPED"
    else
      add_check ma-speaker-control BLOCKED "aucun flux FORWARDED vers $ip (jouer une piste pour alimenter Hubble)"
    fi
  fi

  # 4. retour : l'enceinte repond a Music Assistant (l'adresse source n'est pas comparee)
  observe --from-ip "$ip" --to-namespace "$NS" --last "$LAST" --output json
  if [ "$OBS_RC" -ne 0 ]; then
    add_check ma-speaker-return BLOCKED "acces Hubble refuse (rc=$OBS_RC)"
  elif ! summarize; then
    add_check ma-speaker-return BLOCKED "sortie Hubble illisible (ni JSON ni verdict)"
  else
    if [ "$FWD" -gt 0 ]; then
      add_check ma-speaker-return PASS "$FWD flux de retour depuis $ip (l'enceinte a repondu)"
    elif [ "$DROP" -gt 0 ]; then
      add_check ma-speaker-return FAIL "$DROP flux de retour DROPPED depuis $ip"
    else
      add_check ma-speaker-return BLOCKED "aucun flux de retour observe depuis $ip"
    fi
  fi
done

case "$worst" in
  0) echo "MA_SPEAKER_PROOF=PASS" ;;
  1) echo "MA_SPEAKER_PROOF=FAIL" ;;
  *) echo "MA_SPEAKER_PROOF=BLOCKED" ;;
esac
exit "$worst"
