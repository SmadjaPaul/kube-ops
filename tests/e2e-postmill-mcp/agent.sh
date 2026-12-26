#!/usr/bin/env bash
# PLT-1084 : l'agent de Postmill utilise un outil, puis repond. Vrai agent, vraie memoire et vrai fournisseur de
# l'image, vraie configuration agentgateway, faux MiniMax qui refuse un resultat d'outil orphelin (erreur 2013).
# Avec et sans patch-agent.cjs : si l'image d'origine reussit, l'amont a corrige, retirer le correctif.
# Hors du banc : base Postgres, budget de Postmill, navigateur. Reseau sans Internet, cles inventees. Exige Docker, yq, openssl.
set -euo pipefail
cd "$(dirname "$0")/../.."
here=$PWD/tests/e2e-postmill-mcp
app=$PWD/k8s/applications/catalog/postmill
llm=k8s/applications/platform/agentgateway/resources.yaml
mkdir -p "$HOME/.cache/kube-ops"
work=$(mktemp -d "$HOME/.cache/kube-ops/postmill-agent.XXXXXX")
image() { grep -oE "$1[^\" ]+@sha256:[0-9a-f]{64}" "$2" | head -1; }
postmill=$(image 'ghcr.io/postmill-ai/postmill-app:' "$app/deployment.yaml")
gateway=$(image 'cr.agentgateway.dev/agentgateway:' $llm)
adapter=/app/apps/backend/dist/libraries/providers/openai-compatible/src/v1/ai.adapter.js
net=agt-$(openssl rand -hex 4)
cleanup() {
  docker ps -aq --filter "name=^$net-" | xargs -r docker rm -fv >/dev/null 2>&1 || true
  docker network rm "$net" >/dev/null 2>&1 || true
  rm -rf "$work" || true
}
trap cleanup EXIT
ko() { echo "POSTMILL_AGENT=FAIL $*" >&2; exit 1; }

mkdir -p "$work/patched" "$work/llm"
chmod 777 "$work/patched"
grep -qF "\"/patch/patch-agent.cjs\", \"$adapter\", \"/patched/openai-compatible-adapter.js\"" "$app/deployment.yaml" ||
  ko "commande de patch-agent changee"
patch() { # <source> <sortie>
  docker run --rm --network none --read-only --user 1000:1000 --cap-drop ALL -v "$app:/patch:ro" \
    -v "$work/patched:/patched" --entrypoint node "$postmill" /patch/patch-agent.cjs "$1" "/patched/$2" 2>/dev/null
}
docker pull -q "$postmill" >/dev/null
[ "$(patch "$adapter" adapter.js)" = "PATCH_AGENT=applique" ] || ko "correctif non applique"
grep -q '^PATCH_AGENT=ECHEC' <<<"$(patch "${adapter%/*}/metadata.js" autre.js)" || ko "code change non signale"
echo "OK correctif applique sur l'image, code change signale"

key=$(openssl rand -hex 24)
yq 'select(.kind == "ConfigMap" and .metadata.name == "agentgateway-config") | .data["config.yaml"]' $llm |
  sed 's#https://api.minimax.io/v1#http://minimax:8080/v1#g' >"$work/llm/config.yaml"
grep -oE '\$\{?[A-Z][A-Z0-9_]+' "$work/llm/config.yaml" | tr -d '${' | sort -u |
  while read -r name; do echo "$name=$(openssl rand -hex 24)"; done | grep -v '^POSTMILL_AGENTGATEWAY_KEY=' >"$work/llm.env"
echo "POSTMILL_AGENTGATEWAY_KEY=$key" >>"$work/llm.env"
chmod a+rx "$work"
chmod -R a+rX "$work/llm"
docker network create --internal "$net" >/dev/null
docker run -d --name "$net-minimax" --network "$net" --network-alias minimax -v "$here/agent-minimax.cjs:/faux.cjs:ro" \
  --entrypoint node "$postmill" /faux.cjs >/dev/null 2>&1
docker run -d --name "$net-gw" --network "$net" --network-alias agentgateway --env-file "$work/llm.env" --read-only \
  --tmpfs /data:mode=1777 --tmpfs /tmp:mode=1777 --user 1000:1000 -w /data -v "$work/llm:/config:ro" "$gateway" -f /config/config.yaml >/dev/null

agent() { # [montage] : deux tours de conversation ; une ligne « TOUR n sous-agent=… reponse=… erreur=… » par tour, puis « JSON <format recu> »
  docker run --rm --name "$net-client" --network "$net" -e "CLE=$key" -v "$here/agent-client.cjs:/client.cjs:ro" "$@" \
    --entrypoint node "$postmill" /client.cjs 2>/dev/null | grep -E '^(TOUR|JSON) ' || true
}
attendu=$'TOUR 1 sous-agent=TEXTE-DU-SOUS-AGENT reponse=REPONSE-FINALE erreur=\nTOUR 2 sous-agent=TEXTE-DU-SOUS-AGENT reponse=REPONSE-FINALE erreur='
out=$(agent -v "$work/patched/adapter.js:$adapter:ro")
json=$(sed -n 's/^JSON //p' <<<"$out")
[ "$(grep '^TOUR ' <<<"$out")" = "$attendu" ] || ko "avec le correctif : ${out:0:600}"
echo "OK avec le correctif : le sous-agent et l'agent repondent, deux tours"
out=$(agent)
[ "$(grep '^TOUR ' <<<"$out")" = "$attendu" ] && ko "l'image d'origine reussit : retirer patch-agent.cjs"
grep -q 'TOUR 1 .*(2013)' <<<"$out" || ko "sans le correctif, erreur 2013 attendue, obtenu : ${out:0:600}"
echo "OK temoin : sans le correctif, erreur 2013"
# Le correctif change aussi le chemin des reponses JSON : le modele doit recevoir la meme demande qu'avant.
[ "$json" = '{"type":"json_object"}' ] || ko "JSON avec le correctif : $json"
[ "$json" = "$(sed -n 's/^JSON //p' <<<"$out")" ] || ko "JSON change : $(sed -n 's/^JSON //p' <<<"$out")"
echo "OK JSON sans schema : meme demande au modele avec et sans le correctif"
echo "POSTMILL_AGENT=PASS"
