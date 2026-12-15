#!/usr/bin/env bash
# PRD-205 : qualification du jeton MA administrateur (instance `ma-admin-token` du
# registre des echeances). Lecture seule : la seule commande Music Assistant envoyee est
# `auth/me`, OK seulement si role=admin et username=svc-ma-reconcile (`jq`) ; ni creation, ni revocation, ni rotation n'est declenchee. Le jeton
# vient de l'environnement (APP_MA_RECONCILE_TOKEN) : il n'est ni affiche, ni ecrit, ni
# dans l'argv d'un processus (en-tete `Authorization` transmis par l'entree standard de curl, `-H @-` ; `printf` est un builtin). Usage : bash scripts/ma-admin-token-check.sh [URL]
set -euo pipefail

url="${1:-https://music.smadja.dev}"
token="${APP_MA_RECONCILE_TOKEN:-}"
allowed='^(https://music\.smadja\.dev|http://(127\.0\.0\.1|localhost|\[::1\]):[0-9]+)$'  # boucle locale : doublure
[[ "$url" =~ $allowed ]] || { echo "MA_ADMIN_TOKEN=ERROR reason=destination_refusee commands=0"; exit 2; }
[[ -n "$token" ]] || { echo "MA_ADMIN_TOKEN=ERROR reason=jeton_absent commands=0"; exit 2; }
resp="$(printf 'Authorization: Bearer %s\n' "$token" | curl -sS --max-time 20 -w '\n%{http_code}' \
  -X POST -H 'Content-Type: application/json' -H @- \
  --data '{"command":"auth/me","args":{}}' "$url/api")" || {
  echo "MA_ADMIN_TOKEN=ERROR reason=erreur_reseau commands=0"; exit 2; }
code="${resp##*$'\n'}" body="${resp%$'\n'*}"
case "$code" in
  200) [[ "$(printf '%s' "$body" | jq -r '"\(.role):\(.username)"' 2>/dev/null)" == admin:svc-ma-reconcile ]] ||
         { echo "MA_ADMIN_TOKEN=REFUSE reason=pas_admin_svc_ma_reconcile commands=1"; exit 1; }
       echo "MA_ADMIN_TOKEN=OK reason=none commands=1"; exit 0 ;;
  401|403) echo "MA_ADMIN_TOKEN=REFUSE reason=none commands=1"; exit 1 ;;
  *) echo "MA_ADMIN_TOKEN=ERROR reason=erreur_http commands=1"; exit 2 ;;
esac
