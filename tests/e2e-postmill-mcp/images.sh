#!/usr/bin/env bash
# PLT-1084 : une image depuis Postmill, de bout en bout. Vrai Postmill avec le correctif monte comme dans le
# Deployment, vrai register-ai, vraie configuration agentgateway, faux MiniMax. Reseau sans Internet et cles
# inventees : rien ne sort. Un faux frontal repond a llm.smadja.dev, api.openai.com et api.minimax.io et note qui
# recoit la cle. Exige Docker, yq, jq, openssl.
set -euo pipefail
cd "$(dirname "$0")/../.."
here=tests/e2e-postmill-mcp
# Sous $HOME : sur macOS, Docker (Colima) ne monte pas le repertoire temporaire du systeme.
mkdir -p "$HOME/.cache/kube-ops"
work=$(mktemp -d "$HOME/.cache/kube-ops/postmill-images.XXXXXX")
app=k8s/applications/catalog/postmill
image() { grep -oE "$1[^\" ]+@sha256:[0-9a-f]{64}" "$2" | head -1; }
postmill=$(image 'ghcr.io/postmill-ai/postmill-app:' $app/deployment.yaml)
valkey=$(image 'valkey/valkey:' $app/valkey.yaml)
llm=k8s/applications/platform/agentgateway/resources.yaml
gateway=$(image 'cr.agentgateway.dev/agentgateway:' $llm)
postgres=postgres:17-alpine@sha256:84962f84a57fd2e6333de040999ad81cb6497e10bbf428579955fec06c5db325
meta=/app/apps/backend/dist/libraries/providers/openai-compatible/src/v1/metadata.js
net=img-$(openssl rand -hex 4)
cleanup() {
  docker ps -aq --filter "name=^$net-" | xargs -r docker rm -fv >/dev/null 2>&1 || true
  docker network rm "$net" >/dev/null 2>&1 || true
  rm -rf "$work" || true
}
trap cleanup EXIT
start() { docker run -d --name "$net-$1" --network "$net" --network-alias "$1" "${@:2}" >/dev/null; }
sql() { docker exec "$net-pg" psql -U postgres -d postmill -Atc "$1"; }
ko() { echo "POSTMILL_IMAGES=FAIL $*" >&2; docker logs --tail 30 "$net-postmill" 2>&1 | grep -iE 'error|warn' | cut -c1-300 | tail -8 >&2; exit 1; }

# Le correctif, comme l'initContainer patch-images ; et son refus visible d'un code qui a change.
mkdir -p "$work/patched" "$work/ca" "$work/llm" "$work/banc"
chmod 777 "$work/patched" "$work/banc"
grep -qF "\"/patch/patch-images.cjs\", \"$meta\", \"/patched/openai-compatible-metadata.js\"" $app/deployment.yaml ||
  ko "commande de patch-images changee"
patch() { # <source dans le conteneur> <sortie>
  docker run --rm --network none --read-only --user 1000:1000 --cap-drop ALL -v "$PWD/$app:/patch:ro" \
    -v "$work/patched:/patched" --entrypoint sh "$postmill" -c "$1 && node /patch/patch-images.cjs \$SRC /patched/$2"
}
docker pull -q "$postmill" >/dev/null
[ "$(patch "SRC=$meta" openai-compatible-metadata.js)" = "PATCH_IMAGES=applique" ] || ko "correctif non applique"
grep -q '^PATCH_IMAGES=ECHEC' <<<"$(patch "SRC=/patched/openai-compatible-metadata.js" deux.js)" || ko "code change non signale"
echo "OK correctif applique sur l'image, code change signale"

# Comme en production, avec le correctif de l'agent : il change aussi le chemin du texte simple.
docker run --rm --network none --read-only --user 1000:1000 --cap-drop ALL -v "$PWD/$app:/patch:ro" -v "$work/patched:/patched" \
  --entrypoint node "$postmill" /patch/patch-agent.cjs "${meta%/*}/ai.adapter.js" /patched/adapter.js | grep -qx PATCH_AGENT=applique ||
  ko "correctif de l'agent non applique"

# Autorite jetable : Postmill croit parler en HTTPS a llm.smadja.dev.
(
  cd "$work/ca"
  openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=banc-ca -keyout ca.key -out ca.pem 2>/dev/null
  openssl req -newkey rsa:2048 -nodes -subj /CN=llm.smadja.dev -keyout tls.key -out tls.csr 2>/dev/null
  printf 'subjectAltName=DNS:llm.smadja.dev,DNS:api.openai.com,DNS:api.minimax.io\nbasicConstraints=CA:FALSE\n' >ext
  openssl x509 -req -in tls.csr -CA ca.pem -CAkey ca.key -CAcreateserial -days 1 -extfile ext -out tls.pem 2>/dev/null
  chmod 644 ./*
)
openssl rand -hex 24 >"$work/llm-key"
yq 'select(.kind == "ConfigMap" and .metadata.name == "agentgateway-config") | .data["config.yaml"]' $llm |
  sed 's#https://api.minimax.io/v1#http://minimax:8080/v1#g' >"$work/llm/config.yaml"
grep -oE '\$\{?[A-Z][A-Z0-9_]+' "$work/llm/config.yaml" | tr -d '${' | sort -u |
  while read -r name; do echo "$name=$(openssl rand -hex 24)"; done | grep -v '^POSTMILL_AGENTGATEWAY_KEY=' >"$work/llm.env"
echo "POSTMILL_AGENTGATEWAY_KEY=$(cat "$work/llm-key")" >>"$work/llm.env"
chmod a+rx "$work" # pas -R : patched/ porte des fichiers de l'utilisateur 1000
chmod -R a+rX "$work/llm"

# Meme adresse que la VIP de Gateway/internal, seule adresse privee admise par le filtre SSRF de Postmill.
docker network create --internal --subnet 10.0.20.0/24 "$net" >/dev/null
start front --ip 10.0.20.192 --network-alias llm.smadja.dev --network-alias api.openai.com \
  --network-alias api.minimax.io --network-alias minimax --user 0 -e "KEY_SHA=$(tr -d '\n' <"$work/llm-key" | openssl dgst -sha256 -r | cut -d' ' -f1)" \
  -v "$work/ca:/ca:ro" -v "$PWD/$here/images-front.cjs:/front.cjs:ro" --entrypoint node "$postmill" /front.cjs
start agentgateway --env-file "$work/llm.env" --read-only --tmpfs /data:mode=1777 --tmpfs /tmp:mode=1777 \
  --user 1000:1000 -w /data -v "$work/llm:/config:ro" "$gateway" -f /config/config.yaml
start pg -e POSTGRES_PASSWORD=banc -e POSTGRES_DB=postmill "$postgres"
start valkey "$valkey"
for _ in $(seq 60); do docker exec "$net-pg" pg_isready -q -h 127.0.0.1 -d postmill && break; sleep 1; done
enckey=$(openssl rand -hex 32)
jwtsecret=$(openssl rand -hex 32)
cidr=$(sed -n 's/.*name: SSRF_ALLOWED_PRIVATE_CIDRS, value: \([^ }]*\).*/\1/p' $app/deployment.yaml)

# Migrations et backend de l'image, sans le frontal Next ni nginx : une machine de 2 Gio ne tient pas les trois.
boot='node /app/tools/db/migrate-deploy-safe.mjs --no-baseline && exec node --experimental-require-module /app/apps/backend/dist/apps/backend/src/main.js'
start_postmill() { # [montage du correctif]
  docker rm -fv "$net-postmill" >/dev/null 2>&1 || true
  start postmill -e MAIN_URL=https://postmill.example.test -e FRONTEND_URL=https://postmill.example.test \
    -e NEXT_PUBLIC_BACKEND_URL=https://postmill.example.test/api -e BACKEND_INTERNAL_URL=http://localhost:3000 \
    -e DATABASE_URL=postgresql://postgres:banc@pg:5432/postmill -e REDIS_URL=redis://valkey:6379/0 -e IS_GENERAL=true \
    -e DISABLE_REGISTRATION=false -e API_LIMIT=100000 -e STORAGE_PROVIDER=local -e UPLOAD_DIRECTORY=/uploads \
    --tmpfs /uploads:mode=1777 -e "SSRF_ALLOWED_PRIVATE_CIDRS=$cidr" -e NODE_EXTRA_CA_CERTS=/ca/ca.pem \
    -v "$work/ca/ca.pem:/ca/ca.pem:ro" -e "JWT_SECRET=$jwtsecret" -e "ENCRYPTION_KEY=$enckey" \
    -v "$PWD/$here/images-client.cjs:/client.cjs:ro" -v "$work/banc:/banc" "$@" \
    --entrypoint sh "$postmill" -c "$boot"
  for _ in $(seq 90); do
    client health >/dev/null 2>&1 && return
    [ "$(docker inspect -f '{{.State.Running}}' "$net-postmill")" = true ] || break
    sleep 4
  done
  ko "Postmill ne demarre pas"
}
client() { docker exec "$net-postmill" node /client.cjs "$@"; }
ia() { # <code attendu> : l'initContainer register-ai
  local out
  out=$(docker run --rm --network "$net" --read-only --user 1000:1000 --cap-drop ALL \
    -e DATABASE_URL=postgresql://postgres:banc@pg:5432/postmill -e "ENCRYPTION_KEY=$enckey" \
    -e "LLM_API_KEY=$(cat "$work/llm-key")" -v "$PWD/$app:/patch:ro" --entrypoint node "$postmill" /patch/register-ai.cjs 2>&1 |
    grep -v '^WARNING: The requested image') # hors amd64 : avertissement de Docker, pas du script
  [ "$out" = "POSTMILL_IA=$1" ] || ko "register-ai : attendu $1, obtenu ${out:0:200}"
}
default() { sql "select \"providerId\"||'/'||coalesce(model,'') from \"OrgDefaultModel\" where domain='media' and category='text-to-image'"; }

start_postmill -v "$work/patched/openai-compatible-metadata.js:$meta:ro" -v "$work/patched/adapter.js:${meta%/*}/ai.adapter.js:ro"
client register >/dev/null || ko "inscription"
ia AJOUTE_PRINCIPAL
[ "$(default)" = openai-compatible/chatgpt-image-latest ] || ko "defaut : $(default)"
ia INCHANGE
echo "OK defaut text-to-image pose, idempotent"

files() { sql "select count(*) from \"File\" where \"deletedAt\" is null"; }
avant=$(files)
out=$(client mcp generateImageTool '{"prompt":"un phare"}') || ko "generateImageTool : $out"
jq -e '.id and (.path | test("\\.(jpe?g|png|webp)$"))' <<<"$out" >/dev/null || ko "generateImageTool : ${out:0:300}"
[ "$(files)" -eq $((avant + 1)) ] || ko "image absente de la mediatheque"
client fetch "$(jq -r .path <<<"$out")" || ko "fichier illisible"
echo "OK generateImageTool par MCP : image rangee dans la mediatheque"
client editor || ko "generation par l'interface"
echo "OK generation par la route de l'interface (/media/generate-image)"
grep -q texte-simule <<<"$(client text)" || ko "texte"
echo "OK texte inchange"

# Destinations : la cle n'est partie que vers llm.smadja.dev, et le releve voit bien une autre destination.
hosts() { docker logs "$net-front" 2>&1 | sed -n 's/^CLE //p' | sort -u | tr '\n' ' '; }
[ "$(hosts)" = "llm.smadja.dev " ] || ko "la cle est partie vers : $(hosts)"
grep -qE '^HOTE api\.(openai|minimax)' <<<"$(docker logs "$net-front" 2>&1)" && ko "Postmill a appele un fournisseur direct"
grep -q '^IMAGE MiniMax-H3-Image b64_json' <<<"$(docker logs "$net-front" 2>&1)" || ko "amont image absent"
client leak "$(cat "$work/llm-key")"
[ "$(hosts)" = "api.openai.com llm.smadja.dev " ] || ko "temoin : une cle envoyee a api.openai.com n'est pas vue"
echo "OK cle vers llm.smadja.dev seulement ; temoin api.openai.com detecte"
for t in AIOrgProviderConfig MediaProviderConfig; do
  [ "$(sql "select count(*) from \"$t\" where identifier='openai'")" = 0 ] || ko "fournisseur openai cree ($t)"
done
echo "OK aucun fournisseur openai"

# Choix manuels : jamais remplaces.
sql "update \"OrgDefaultModel\" set \"providerId\"='autre', model='choisi' where domain='media'" >/dev/null
ia INCHANGE
[ "$(default)" = autre/choisi ] || ko "choix manuel remplace : $(default)"
sql "delete from \"OrgDefaultModel\" where domain='media'; insert into \"MediaProviderConfig\"(id,\"organizationId\",identifier,enabled,\"updatedAt\")
  select 'manuel',id,'fal',true,now() from \"Organization\"" >/dev/null
ia INCHANGE
[ -z "$(default)" ] || ko "defaut pose malgre un media configure a la main"
sql "delete from \"MediaProviderConfig\" where id='manuel'; update \"AIOrgProviderConfig\" set \"isActive\"=false" >/dev/null
ia INCHANGE
[ -z "$(default)" ] || ko "defaut pose alors que le fournisseur n'est pas principal"
sql "update \"AIOrgProviderConfig\" set \"isActive\"=true" >/dev/null
ia INCHANGE
[ "$(default)" = openai-compatible/chatgpt-image-latest ] || ko "defaut absent non pose"
echo "OK choix manuels gardes"

# Retour arriere : la PR annulee, le defaut reste en base, sans le correctif.
start_postmill
out=$(client mcp generateImageTool '{"prompt":"un phare"}') && ko "image sans correctif : ${out:0:200}"
grep -q 'No default configured for category: text-to-image' <<<"$out" || ko "erreur attendue, obtenu : ${out:0:300}"
grep -q texte-simule <<<"$(client text)" || ko "texte apres retour arriere"
echo "OK retour arriere : erreur claire pour l'image, texte servi"
echo "POSTMILL_IMAGES=PASS"

bash $here/agent.sh
