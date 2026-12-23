#!/usr/bin/env bash
# Banc d'essai jetable (PLT-1075) : vrai Postmill, vrai agentgateway, route claude-cloud du depot.
# Aucun secret : cles creees sur place, detruites avec la machine. Exige Docker (jamais sur le Mac).
set -euo pipefail
cd "$(dirname "$0")/../.."
here=tests/e2e-postmill-mcp work=$(mktemp -d)
image() { grep -oE "$1[^\" ]+@sha256:[0-9a-f]{64}" "$2" | head -1; }
postmill=$(image 'ghcr.io/postmill-ai/postmill-app:' k8s/applications/catalog/postmill/deployment.yaml)
gateway=$(image 'cr.agentgateway.dev/agentgateway:' k8s/applications/platform/mcp-gateway/deployment.yaml)
site=https://postmill.example.test
docker network create banc >/dev/null
docker run -d --name pg --network banc -e POSTGRES_PASSWORD=banc -e POSTGRES_DB=postmill postgres:17-alpine >/dev/null
docker run -d --name valkey --network banc valkey/valkey:9-alpine >/dev/null
until docker exec pg pg_isready -q -d postmill; do sleep 1; done
docker run -d --name postmill --network banc -p 127.0.0.1:5000:5000 \
  -e MAIN_URL=$site -e FRONTEND_URL=$site -e NEXT_PUBLIC_BACKEND_URL=$site/api -e BACKEND_INTERNAL_URL=http://localhost:3000 \
  -e DATABASE_URL=postgresql://postgres:banc@pg:5432/postmill -e REDIS_URL=redis://valkey:6379/0 -e IS_GENERAL=true \
  -e DISABLE_REGISTRATION=false -e STORAGE_PROVIDER=local -e UPLOAD_DIRECTORY=/uploads --tmpfs /uploads:mode=1777 \
  -e "JWT_SECRET=$(openssl rand -hex 32)" -e "ENCRYPTION_KEY=$(openssl rand -hex 32)" "$postmill" >/dev/null
for _ in $(seq 90); do curl -fsS -m 5 -o /dev/null http://127.0.0.1:5000/api/health/live 2>/dev/null && break; sleep 4; done
curl -fsS http://127.0.0.1:5000/api/health/live || { docker logs --tail 60 postmill; exit 1; }
echo
api() { curl -sS -m 60 -H "Origin: $site" -H 'Content-Type: application/json' "$@"; }
api -D "$work/h" -o "$work/register" http://127.0.0.1:5000/api/auth/register \
  -d "{\"provider\":\"LOCAL\",\"email\":\"banc@example.com\",\"password\":\"$(openssl rand -hex 16)Aa1!\",\"company\":\"banc\",\"name\":\"banc\"}"
jwt=$(sed -n 's/^[Ss]et-[Cc]ookie: auth=\([^;]*\).*/\1/p' "$work/h" | tr -d '\r')
[ -n "$jwt" ] || { echo "inscription refusee"; cat "$work/register"; docker logs --tail 40 postmill; exit 1; }
api -H "auth: $jwt" -o "$work/key" http://127.0.0.1:5000/api/user/api-keys -d '{"name":"banc"}'
pmkey=$(jq -r '.plaintext // empty' "$work/key")
[ -n "$pmkey" ] || { echo "cle refusee"; cat "$work/key"; exit 1; }
for d in engineering-argo:token engineering-optio:token rhdh:token postmill:api-key; do
  mkdir -p "$work/secrets/${d%%:*}"; printf 'inutilise' > "$work/secrets/${d%%:*}/${d##*:}"
done
printf '%s' "$pmkey" > "$work/secrets/postmill/api-key"
entry=$(openssl rand -hex 24)
hash=$(printf '%s' "$entry" | sha256sum | cut -d' ' -f1)
start_gateway() { # <port> [--strict]
  python3 $here/render_gateway.py k8s/applications/platform/mcp-gateway/config.yaml "$work/gw-$1.yaml" "$hash" "${@:2}"
  chmod -R a+rX "$work"
  docker run -d --name "gw-$1" --network banc -p "127.0.0.1:$1:3000" -v "$work/gw-$1.yaml:/config/config.yaml:ro" \
    -v "${secrets:-$work/secrets}:/secrets:ro" "$gateway" -f /config/config.yaml >/dev/null
  for _ in $(seq 30); do curl -s -o /dev/null -m 2 "http://127.0.0.1:$1/" && return; sleep 1; done
  docker logs "gw-$1"; return 1
}
rc=0
echo "== Postmill direct"; BENCH_KEY=$pmkey python3 $here/check.py direct http://127.0.0.1:5000/api/mcp || rc=1
start_gateway 3001 --strict
echo "== Passerelle, Postmill seul, pannes visibles"; BENCH_KEY=$entry python3 $here/check.py gateway http://127.0.0.1:3001/claude-cloud/mcp || rc=1
start_gateway 3002
echo "== Passerelle, configuration du depot"; BENCH_KEY=$entry python3 $here/check.py gateway http://127.0.0.1:3002/claude-cloud/mcp || rc=1
mkdir -p "$work/faux"; cp -R "$work/secrets/." "$work/faux/"
printf 'pas une cle postmill' > "$work/faux/postmill/api-key"; chmod -R a+rX "$work"
for m in "3003 --strict" 3004; do
  # shellcheck disable=SC2086
  secrets=$work/faux start_gateway $m
  echo "== Cle invalide ($m) : sans --strict, la panne doit rester invisible pour l'appelant"
  curl -sS -m 30 "http://127.0.0.1:${m%% *}/claude-cloud/mcp" -H "Authorization: Bearer $entry" -H 'Content-Type: application/json' \
    -H 'Accept: application/json, text/event-stream' -d '{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}' | cut -c1-500; echo
done
echo "== Adaptateur Bluesky compile"
docker exec postmill sh -c 'grep -rlE "agentFetch" /app --include="*.js" 2>/dev/null | grep -v "/node_modules/\.cache" | head -20' | tee "$work/js"
while read -r f; do echo "-- $f"; docker exec postmill grep -n -A9 'agentFetch = ' "$f" | cut -c1-300 | head -14; done < "$work/js"
docker exec postmill sh -c 'ps -eo args 2>/dev/null | grep -i node | head; id' || true
echo "== Gardes"; BENCH_KEY=$entry python3 $here/check.py guards http://127.0.0.1:3001/claude-cloud/mcp || rc=1
for g in gw-3001 gw-3003 gw-3004; do echo "== Journaux $g"; docker logs "$g" 2>&1 | grep -E '"level":"(warn|error)"|"mcp' | cut -c1-700 | tail -6; done
echo "== Journaux Postmill"; docker logs postmill 2>&1 | grep -iE 'mcp|warn|error' | cut -c1-400 | tail -30
exit $rc
