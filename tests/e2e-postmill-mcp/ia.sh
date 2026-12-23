# shellcheck shell=bash disable=SC2154 # source par run.sh, qui definit work, net, postmill, pm, jwt, enckey
# PLT-1084 : rejoue l'initContainer register-ai du Deployment (meme image, commande, utilisateur, racine en
# lecture seule) sur la base du banc, puis fait relire la configuration par Postmill. Aucun appel de modele.

docker pull -q "$postmill" >/dev/null # sinon le telechargement se melange a la sortie verifiee

ia() { # <numero de cle> <code attendu> : une cle par numero, creee sur place comme le generateur ESO
  local out
  grep -qF 'command: ["node", "/patch/register-ai.cjs"]' k8s/applications/catalog/postmill/deployment.yaml ||
    { echo "FAIL commande de l'initContainer register-ai changee"; exit 1; }
  [ -f "$work/llm-$1" ] || openssl rand -hex 24 >"$work/llm-$1"
  out=$(DATABASE_URL=postgresql://postgres:banc@pg:5432/postmill ENCRYPTION_KEY=$enckey LLM_API_KEY=$(cat "$work/llm-$1") \
    docker run --rm --network "$net" --read-only --user 1000:1000 --cap-drop ALL --security-opt no-new-privileges \
    -e DATABASE_URL -e ENCRYPTION_KEY -e LLM_API_KEY -v "$PWD/k8s/applications/catalog/postmill:/patch:ro" \
    --entrypoint node "$postmill" /patch/register-ai.cjs 2>&1) || { echo "FAIL initContainer en echec"; exit 1; }
  # La sortie entiere doit etre le code : ni valeur, ni trace.
  [ "$out" = "POSTMILL_IA=$2" ] || { echo "FAIL attendu $2, obtenu : ${out:0:300}"; exit 1; }
  echo "OK $2"
}

sql() { docker exec "$net-pg" psql -U postgres -d postmill -Atc "$1"; }
rows() { sql "select * from \"AIOrgProviderConfig\" where identifier='$1' order by id"; }
config() { api -H "auth: $jwt" "$pm/api/settings/ai/config"; } # Postmill dechiffre : isConfigured, baseURL
check() { # <description> <filtre jq sur la configuration lue par Postmill>
  config | jq -e "$2" >/dev/null || { echo "FAIL $1"; config | jq -c '[.providers[] | {identifier, enabled, isActive, isConfigured}]'; exit 1; }
  echo "OK $1"
}
same_key() { # <numero> : le chiffrement de l'image, dans le Postmill en marche, relit bien cette cle
  local got
  got=$(sql "select credentials from \"AIOrgProviderConfig\" where identifier='openai-compatible'" |
    docker exec -i "$net-postmill" node -e '
      const { AuthService } = require("/app/apps/backend/dist/libraries/helpers/src/auth/auth.service.js");
      const value = require("node:fs").readFileSync(0, "utf8").trim();
      const key = JSON.parse(AuthService.fixedDecryption(value)).apiKey;
      process.stdout.write(require("node:crypto").createHash("sha256").update(key).digest("hex"));')
  [ "$got" = "$(tr -d '\n' <"$work/llm-$1" | sha256sum | cut -d' ' -f1)" ] || { echo "FAIL cle $1 non relue"; exit 1; }
  echo "OK cle $1 relue par Postmill"
}

ia_scenario() {
  local avant ours='.providers[] | select(.identifier == "openai-compatible")'
  echo "== Fournisseur de modeles (register-ai)"
  api -X PUT -H "auth: $jwt" -o /dev/null "$pm/api/settings/ai/config/anthropic" \
    -d "{\"credentials\":{\"apiKey\":\"$(openssl rand -hex 16)\"}}"
  check "Anthropic saisi a la main, principal" '.providers[] | select(.identifier == "anthropic") | .isActive'
  avant=$(rows anthropic)
  ia 1 AJOUTE
  ia 1 INCHANGE
  [ "$(rows openai-compatible | wc -l)" -eq 1 ] || { echo "FAIL doublon"; exit 1; }
  check "lu par Postmill : ajoute, configure, non principal" "$ours"' | .isConfigured and .enabled and (.isActive | not)
    and .credentials.baseURL == "https://llm.smadja.dev/v1" and .defaultModel == "text/fast" and .reasoningModel == "text/strong"'
  same_key 1
  ia 2 CLE_MISE_A_JOUR
  same_key 2
  [ "$(rows anthropic)" = "$avant" ] || { echo "FAIL fournisseur Anthropic modifie"; exit 1; }
  echo "OK Anthropic intact"

  api -X PUT -H "auth: $jwt" -o /dev/null "$pm/api/settings/ai/config/openai-compatible" \
    -d '{"credentials":{"apiKey":"saisie-a-la-main","baseURL":"https://example.com/v1"}}'
  avant=$(rows openai-compatible)
  ia 3 REGLAGE_MANUEL
  [ "$(rows openai-compatible)" = "$avant" ] || { echo "FAIL reglage manuel modifie"; exit 1; }
  echo "OK reglage manuel intact"

  # Organisation sans aucun fournisseur (remise a zero propre au banc).
  sql 'delete from "AIOrgProviderConfig"; delete from "OrgDefaultModel"' >/dev/null
  ia 2 AJOUTE_PRINCIPAL
  check "lu par Postmill : principal quand il n'y en a aucun" "$ours"' | .isConfigured and .isActive'
  api -H "auth: $jwt" "$pm/api/settings/ai/defaults" | jq -e '[.categories[] | select(.category == "high-reasoning")
    | .providerId == "openai-compatible" and .model == "text/strong"] == [true]' >/dev/null ||
    { echo "FAIL modele de raisonnement par defaut"; api -H "auth: $jwt" "$pm/api/settings/ai/defaults" | head -c 600; exit 1; }
  echo "OK modele fort par defaut"
}
