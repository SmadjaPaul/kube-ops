#!/usr/bin/env bash
# Preuve d'une adresse (docs/golden-paths/acces-reseau.md). Lecture seule, sans secret ni cluster.
#   route-proof.sh access HOTE[/chemin][=CODE]...  depuis Internet, même lancé chez soi : 302 vers Access
#   route-proof.sh lan    HOTE[/chemin][=CODE]...  par la Gateway interne : une réponse, hors 404 et 5xx
#   route-proof.sh oidc   CLIENT_ID RETOUR...      Authentik accepte chaque adresse de retour
# `=CODE` remplace l'attendu par ce code HTTP exact. Sortie : 0 PASS, 1 FAIL, 2 usage ou mesure impossible.
set -euo pipefail

INTERNAL_VIP="${INTERNAL_VIP:-10.0.20.192}"
AUTHORIZE="https://auth.smadja.dev/application/o/authorize/"

stop() { echo "ROUTE_PROOF=BLOCKED $*" >&2; exit 2; }
probe() { curl -s -o /dev/null --max-time 40 -w '%{http_code} %{redirect_url}' "$@" || true; }

# Adresse publique lue en DNS sur HTTPS : chez soi, le DNS local donne la Gateway interne.
edge_ip() {
  local ip
  ip="$(curl -sf --max-time 15 -H 'accept: application/dns-json' \
    "https://cloudflare-dns.com/dns-query?name=$1&type=A" |
    jq -r '[.Answer[]? | select(.type == 1) | .data][0] // empty')" || ip=""
  [[ "$ip" =~ ^[0-9]+(\.[0-9]+){3}$ ]] || stop "reason=no_public_address host=$1"
  [[ ! "$ip" =~ ^(10|127|192\.168|172\.(1[6-9]|2[0-9]|3[01]))\. ]] || stop "reason=private_address host=$1"
  printf '%s\n' "$ip"
}

for cmd in curl jq; do command -v "$cmd" >/dev/null || stop "reason=missing_command command=$cmd"; done
mode="${1:-}"
case "$mode" in
  access | lan) [[ $# -ge 2 ]] || stop "reason=usage" ;;
  oidc) [[ $# -ge 3 ]] || stop "reason=usage"; client="$2"; shift ;;
  *) stop "reason=usage modes=access|lan|oidc" ;;
esac
shift

failed=0
for target in "$@"; do
  want=""
  if [[ "$mode" == oidc ]]; then
    answer="$(probe -G --data-urlencode "client_id=$client" --data-urlencode "redirect_uri=$target" \
      -d response_type=code -d scope=openid -d state=route-proof "$AUTHORIZE")"
  else
    if [[ "$target" =~ ^(.*)=([0-9]{3})$ ]]; then target="${BASH_REMATCH[1]}"; want="${BASH_REMATCH[2]}"; fi
    host="${target%%/*}"
    [[ "$host" =~ ^[a-z0-9-]+(\.[a-z0-9-]+)+$ ]] || stop "reason=bad_host target=$target"
    [[ "$target" == */* ]] || target="$target/"
    if [[ "$mode" == lan ]]; then ip="$INTERNAL_VIP"; else ip="$(edge_ip "$host")"; fi
    answer="$(probe --resolve "$host:443:$ip" "https://$target")"
  fi
  code="${answer%% *}" location="${answer#* }" verdict=FAIL
  case "${want:+code}${want:-$mode}" in
    code*) if [[ "$code" == "$want" ]]; then verdict=PASS; fi ;;
    access) if [[ "$code" == 302 && "$location" == https://smadja.cloudflareaccess.com/* ]]; then verdict=PASS; fi ;;
    lan) if [[ "$code" =~ ^[1-4] && "$code" != 404 ]]; then verdict=PASS; fi ;;
    oidc) if [[ "$code" == 302 && "$location" == https://auth.smadja.dev/* ]]; then verdict=PASS; fi ;;
  esac
  [[ "$verdict" == PASS ]] || failed=1
  echo "CHECK $mode $target $verdict $code ${location%%\?*}" # sans les paramètres de la redirection
done
if [[ "$failed" == 1 ]]; then echo "ROUTE_PROOF=FAIL"; exit 1; fi
echo "ROUTE_PROOF=PASS"
