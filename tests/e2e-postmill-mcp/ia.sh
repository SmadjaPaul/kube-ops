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

attente() { # le conteneur register-ai-attente du Deployment, lance avant l'inscription et jamais relance
  local boucle
  boucle=$(grep -A3 -- '- name: register-ai-attente' k8s/applications/catalog/postmill/deployment.yaml |
    sed -n 's/^ *command: //p' | jq -r '.[2]')
  [[ "$boucle" == *"register-ai.cjs --attente"* ]] || { echo "FAIL commande de register-ai-attente introuvable"; exit 1; }
  DATABASE_URL=postgresql://postgres:banc@pg:5432/postmill ENCRYPTION_KEY=$enckey LLM_API_KEY=$(cat "$work/llm-1") \
    start attente --read-only --user 1000:1000 --cap-drop ALL --security-opt no-new-privileges \
    -e DATABASE_URL -e ENCRYPTION_KEY -e LLM_API_KEY -v "$PWD/k8s/applications/catalog/postmill:/patch:ro" \
    --entrypoint sh "$postmill" -c "$boucle"
  attendre SANS_ORGANISATION
  # Rythme de la boucle livree, sans attendre : 29 essais espaces d'une minute, puis dix minutes.
  local rythme
  rythme=$(timeout 5 sh -c "sleep() { echo \$1; }; ${boucle//node \/patch\/register-ai.cjs --attente/false}" 2>/dev/null | head -32 | uniq -c | xargs || true)
  [ "$rythme" = "29 60 3 600" ] || { echo "FAIL rythme de l'attente : $rythme"; exit 1; }
  echo "OK rythme de l'attente : chaque minute, puis toutes les dix minutes"
  # Arret pendant une tentative bloquee : le signal doit etre suivi sans attendre la fin de node.
  local debut fin
  docker run -d --name "$net-arret" --entrypoint sh "$postmill" \
    -c "${boucle//node \/patch\/register-ai.cjs --attente/sleep 60}" >/dev/null
  sleep 2; debut=$(date +%s); docker stop -t 20 "$net-arret" >/dev/null; fin=$(date +%s)
  [ $((fin - debut)) -lt 10 ] || { echo "FAIL arret trop lent pendant une tentative"; exit 1; }
  echo "OK arret immediat pendant une tentative"
}
attendre() { # <code> : le conteneur d'attente l'a journalise (il reessaie chaque minute)
  for _ in $(seq 30); do docker logs "$net-attente" 2>&1 | grep -qx "POSTMILL_IA=$1" && { echo "OK attente $1"; return; }; sleep 4; done
  echo "FAIL attente : $1 jamais obtenu"; docker logs --tail 5 "$net-attente" 2>&1 | cut -c1-200; exit 1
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
  attendre AJOUTE_PRINCIPAL # sans redemarrage, une fois l'organisation creee
  check "lu par Postmill : principal quand il n'y en a aucun" "$ours"' | .isConfigured and .isActive'
  api -H "auth: $jwt" "$pm/api/settings/ai/defaults" | jq -e '[.categories[] | select(.category == "high-reasoning")
    | .providerId == "openai-compatible" and .model == "text/strong"] == [true]' >/dev/null ||
    { echo "FAIL modele de raisonnement par defaut"; api -H "auth: $jwt" "$pm/api/settings/ai/defaults" | head -c 600; exit 1; }
  echo "OK modele fort par defaut"
  [ "$(docker inspect -f '{{.State.Running}} {{.RestartCount}}' "$net-attente")" = "true 0" ] || { echo "FAIL attente arretee"; exit 1; }
  docker stop -t 10 "$net-attente" >/dev/null
  [ "$(docker inspect -f '{{.State.ExitCode}}' "$net-attente")" = 0 ] || { echo "FAIL attente mal arretee"; exit 1; }
  echo "OK attente en sommeil, puis arret propre"

  # Un client, meme plus ancien, ne recoit jamais la cle ; sans marque, le script ne choisit pas.
  sql "insert into \"Organization\"(id,name,\"createdAt\",\"updatedAt\") values ('client','client','2000-01-01',now())" >/dev/null
  ia 1 INCHANGE
  # Attaque : le client recopie chez lui toute la ligne, marque comprise. Elle ne vaut rien dans son organisation.
  sql "create temp table t as select * from \"AIOrgProviderConfig\" where identifier='openai-compatible';
    update t set id='vol', \"organizationId\"='client'; insert into \"AIOrgProviderConfig\" select * from t;
    delete from \"AIOrgProviderConfig\" where id<>'vol'" >/dev/null
  avant=$(rows openai-compatible)
  [ -n "$avant" ] || { echo "FAIL attaque non posee"; exit 1; }
  ia 2 PLUSIEURS_ORGANISATIONS
  [ "$(rows openai-compatible)" = "$avant" ] || { echo "FAIL cle donnee au client"; exit 1; }
  echo "OK marque recopiee par un client : refusee"
  sql 'delete from "AIOrgProviderConfig"' >/dev/null
  ia 1 PLUSIEURS_ORGANISATIONS
  [ -z "$(rows openai-compatible)" ] || { echo "FAIL cle donnee au hasard"; exit 1; }
  sql "delete from \"Organization\" where id='client'" >/dev/null
  # Seule organisation restante, creee apres le premier compte : celle d'un client, donc refusee.
  sql "update \"Organization\" set \"createdAt\"=\"createdAt\" + interval '1 day'" >/dev/null
  ia 1 ORGANISATION_NON_RECONNUE
  [ -z "$(rows openai-compatible)" ] || { echo "FAIL cle donnee a la derniere organisation"; exit 1; }
  sql "update \"Organization\" set \"createdAt\"=\"createdAt\" - interval '1 day'" >/dev/null

  # Choix deja enregistre pour un fournisseur absent : remplace, sinon Postmill demande un modele refuse.
  sql "delete from \"OrgDefaultModel\"; insert into \"OrgDefaultModel\"(id,\"organizationId\",domain,category,\"providerId\",model,\"updatedAt\")
    select 'ancien',id,'ai','high-reasoning','anthropic','ancien-modele',now() from \"Organization\"" >/dev/null
  ia 1 AJOUTE_PRINCIPAL
  api -H "auth: $jwt" "$pm/api/settings/ai/defaults" | jq -ce '.categories[] | select(.category == "high-reasoning")
    | select(.providerId == "openai-compatible" and .model == "text/strong") | {providerId, model}' ||
    { echo "FAIL modele d'un fournisseur absent"; api -H "auth: $jwt" "$pm/api/settings/ai/defaults" | head -c 600; exit 1; }
  echo "OK choix mort remplace, modele fort servi"

  # Remise a zero propre au banc, pour la suite.
  sql 'delete from "AIOrgProviderConfig"; delete from "OrgDefaultModel"' >/dev/null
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
  modeles
  ia 2 CLE_MISE_A_JOUR
  same_key 2
  [ "$(rows anthropic)" = "$avant" ] || { echo "FAIL fournisseur Anthropic modifie"; exit 1; }
  echo "OK Anthropic intact"
  personnes_scenario

  api -X PUT -H "auth: $jwt" -o /dev/null "$pm/api/settings/ai/config/openai-compatible" \
    -d '{"credentials":{"apiKey":"saisie-a-la-main","baseURL":"https://example.com/v1"}}'
  avant=$(rows openai-compatible)
  ia 3 REGLAGE_MANUEL
  [ "$(rows openai-compatible)" = "$avant" ] || { echo "FAIL reglage manuel modifie"; exit 1; }
  echo "OK reglage manuel intact"
}
