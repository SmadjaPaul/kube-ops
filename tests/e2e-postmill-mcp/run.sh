#!/usr/bin/env bash
# Banc d'essai jetable (PLT-1075) : vrai Postmill, vrai agentgateway, route claude-cloud du depot.
# `run.sh isolation` : etancheite entre organisations et roles (PLT-1087), Postmill seul.
# `run.sh budget` : limite de jetons de la cle postmill et refus vu par Postmill (PLT-1084, budget.sh).
# Sans argument, joue aussi la route Rakazo de Postmill (PLT-1085, rakazo.py).
# Aucun secret : cles creees sur place, detruites a la sortie. Exige Docker (jamais sur le Mac).
set -euo pipefail
cd "$(dirname "$0")/../.."
here=tests/e2e-postmill-mcp work=$(mktemp -d)
image() { grep -oE "$1[^\" ]+@sha256:[0-9a-f]{64}" "$2" | head -1; }
postmill=$(image 'ghcr.io/postmill-ai/postmill-app:' k8s/applications/catalog/postmill/deployment.yaml)
valkey=$(image 'valkey/valkey:' k8s/applications/catalog/postmill/valkey.yaml)
gateway=$(image 'cr.agentgateway.dev/agentgateway:' k8s/applications/platform/mcp-gateway/deployment.yaml)
postgres=postgres:17-alpine@sha256:84962f84a57fd2e6333de040999ad81cb6497e10bbf428579955fec06c5db325
site=https://postmill.example.test

# Noms propres a cette execution, ports choisis par Docker, tout est retire a la sortie.
net=banc-$(openssl rand -hex 4)
# shellcheck disable=SC2329 # appelee par trap
cleanup() {
  docker ps -aq --filter "name=^$net-" | xargs -r docker rm -fv >/dev/null 2>&1 || true
  docker network rm "$net-llm" "$net" >/dev/null 2>&1 || true
  rm -rf "$work" || true
}
trap cleanup EXIT
start() { docker run -d --name "$net-$1" --network "$net" --network-alias "$1" "${@:2}" >/dev/null; } # <nom> <args>
url() { echo "http://$(docker port "$net-$1" "$2/tcp" | head -1)"; }                                  # <nom> <port>

docker network create "$net" >/dev/null
start pg -e POSTGRES_PASSWORD=banc -e POSTGRES_DB=postmill "$postgres"
start valkey "$valkey"
for _ in $(seq 60); do docker exec "$net-pg" pg_isready -q -h 127.0.0.1 -d postmill && break; sleep 1; done
enckey=$(openssl rand -hex 32)
# shellcheck source=tests/e2e-postmill-mcp/ia.sh
. $here/ia.sh
# shellcheck source=tests/e2e-postmill-mcp/personnes.sh
. $here/personnes.sh
# shellcheck source=tests/e2e-postmill-mcp/modeles.sh
. $here/modeles.sh
ia 1 BASE_NON_MIGREE # avant le premier demarrage de Postmill
extra=()
if [ "${1:-}" = budget ]; then
  # shellcheck source=tests/e2e-postmill-mcp/budget.sh
  . $here/budget.sh
  budget_front
  budget_passerelle
fi
# Banc d'isolation seul : identifiants LinkedIn factices pour pouvoir programmer (2030), aucun appel a LinkedIn.
start postmill -p 127.0.0.1::5000 ${extra[@]+"${extra[@]}"} \
  -e MAIN_URL=$site -e FRONTEND_URL=$site -e NEXT_PUBLIC_BACKEND_URL=$site/api -e BACKEND_INTERNAL_URL=http://localhost:3000 \
  -e DATABASE_URL=postgresql://postgres:banc@pg:5432/postmill -e REDIS_URL=redis://valkey:6379/0 -e IS_GENERAL=true \
  -e DISABLE_REGISTRATION=false -e API_LIMIT=100000 -e STORAGE_PROVIDER=local -e UPLOAD_DIRECTORY=/uploads --tmpfs /uploads:mode=1777 \
  -e "LINKEDIN_CLIENT_ID=${1:+factice}" -e "LINKEDIN_CLIENT_SECRET=${1:+factice}" \
  -e "JWT_SECRET=$(openssl rand -hex 32)" -e "ENCRYPTION_KEY=$enckey" "$postmill"
pm=$(url postmill 5000)
for _ in $(seq 90); do curl -fsS -m 5 -o /dev/null "$pm/api/health/live" 2>/dev/null && break; sleep 4; done
curl -fsS "$pm/api/health/live" || { docker logs --tail 60 "$net-postmill"; exit 1; }
echo

if [ "${1:-}" = isolation ]; then
  SITE=$site PG_CONTAINER=$net-pg python3 $here/isolation.py "$pm/api"
  exit
fi

api() { curl -sS -m 60 -H "Origin: $site" -H 'Content-Type: application/json' "$@"; }
ia 1 SANS_ORGANISATION
attente
api -D "$work/h" -o "$work/register" "$pm/api/auth/register" \
  -d "{\"provider\":\"LOCAL\",\"email\":\"banc@example.com\",\"password\":\"$(openssl rand -hex 16)Aa1!\",\"company\":\"banc\",\"name\":\"banc\"}"
jwt=$(sed -n 's/^[Ss]et-[Cc]ookie: auth=\([^;]*\).*/\1/p' "$work/h" | tr -d '\r')
[ -n "$jwt" ] || { echo "inscription refusee"; docker logs --tail 40 "$net-postmill"; exit 1; }
if [ "${1:-}" = budget ]; then budget_postmill; exit; fi
api -H "auth: $jwt" -o "$work/key" "$pm/api/user/api-keys" -d '{"name":"banc"}'
pmkey=$(jq -r '.plaintext // empty' "$work/key")
[ -n "$pmkey" ] || { echo "cle refusee"; exit 1; }

for d in engineering-argo:token engineering-optio:token rhdh:token postmill:api-key atelier:jeton; do
  mkdir -p "$work/secrets/${d%%:*}"; printf 'inutilise' > "$work/secrets/${d%%:*}/${d##*:}"
done
printf '%s' "$pmkey" > "$work/secrets/postmill/api-key"
cp -R "$work/secrets" "$work/faux"; printf 'pas une cle postmill' > "$work/faux/postmill/api-key"
entry=$(openssl rand -hex 24)
hash=$(printf '%s' "$entry" | sha256sum | cut -d' ' -f1)

start_gateway() { # <nom> <dossier des secrets> [--strict] ; adresse dans $gw
  python3 $here/render_gateway.py k8s/applications/platform/mcp-gateway/config.yaml "$work/$1.yaml" "$hash" "${@:3}"
  chmod -R a+rX "$work"
  start "$1" -p 127.0.0.1::3000 -v "$work/$1.yaml:/config/config.yaml:ro" -v "$2:/secrets:ro" "$gateway" -f /config/config.yaml
  gw=$(url "$1" 3000)/claude-cloud/mcp
  for _ in $(seq 30); do curl -s -o /dev/null -m 2 "$gw" && return; sleep 1; done
  docker logs "$net-$1"; return 1
}

rc=0
ia_scenario
echo "== Postmill direct"; BENCH_KEY=$pmkey python3 $here/check.py direct "$pm/api/mcp" || rc=1
start_gateway strict "$work/secrets" --strict
echo "== Passerelle, Postmill seul, pannes visibles"; BENCH_KEY=$entry python3 $here/check.py gateway "$gw" || rc=1
echo "== Gardes"; BENCH_KEY=$entry python3 $here/check.py guards "$gw" || rc=1
# Temoin des images vectorielles (PLT-1075) : il note chaque requete. Il doit repondre a Postmill avant et apres
# les rendus, et ne rien recevoir d'autre que ces deux essais.
start temoin --entrypoint node "$postmill" -e \
  'require("http").createServer((q, r) => { console.log("REQ " + q.url); r.end() }).listen(8000)'
joindre() {
  for _ in $(seq 30); do
    docker exec "$net-postmill" node -e \
      'fetch("http://temoin:8000/joignable").then((r) => process.exit(r.ok ? 0 : 1), () => process.exit(1))' && return
    sleep 1
  done
  return 1
}
joindre || { echo "temoin injoignable"; rc=1; }
echo "== Visuel, campagne et refus (PLT-1075)"; BENCH_KEY=$entry PM_URL=$pm python3 $here/check.py compose "$gw" || rc=1
joindre || { echo "temoin injoignable apres les rendus"; rc=1; }
seen=$(docker logs "$net-temoin" 2>&1)
probes=$(grep -c '^REQ /joignable$' <<<"$seen" || true)
others=$(grep '^REQ ' <<<"$seen" | grep -vc '^REQ /joignable$' || true)
if [ "$probes" -ge 2 ] && [ "$others" -eq 0 ]; then
  echo "BANC_TEMOIN=PASS essais=$probes autres_requetes=$others"
else
  echo "BANC_TEMOIN=FAIL essais=$probes autres_requetes=$others"; rc=1
fi
start_gateway depot "$work/secrets"
echo "== Passerelle, configuration du depot"; BENCH_KEY=$entry python3 $here/check.py gateway "$gw" || rc=1
start_gateway faux "$work/faux" --strict
echo "== Cle Postmill invalide"; BENCH_KEY=$entry python3 $here/check.py badkey "$gw" || rc=1

# Route de l'agent personnel Rakazo : amont factice, emetteur OAuth de test, sa propre passerelle (PLT-1085).
echo "== Route paul-agent-postmill"; python3 $here/rakazo.py "$gateway" k8s/applications/platform/mcp-gateway/config.yaml || rc=1

if [ $rc -ne 0 ]; then # diagnostic seulement : une absence de journal ne change pas le resultat
  for c in strict depot faux postmill; do
    echo "== Journaux $c"; { docker logs "$net-$c" 2>&1 | grep -iE 'warn|error|mcp' | cut -c1-700 | tail -20; } || true
  done
fi
exit $rc
