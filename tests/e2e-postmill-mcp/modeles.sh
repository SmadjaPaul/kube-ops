# shellcheck shell=bash disable=SC2154 # source par run.sh, qui definit work, net, start, sql (ia.sh)
# PLT-1084 : ce que la cle enregistree dans Postmill ouvre vraiment. Vrai Agentgateway, vraie configuration du
# depot, sur un reseau sans Internet et avec des cles inventees : aucun fournisseur n'est contacte.
# Prouve l'identite et les modeles admis. Ne prouve pas une reponse de modele, ni Cilium, ni le budget.

modeles() { # a jouer quand la cle 1 est enregistree par register-ai
  local src=k8s/applications/platform/agentgateway/resources.yaml image name out
  echo "== Modeles ouverts par la cle enregistree dans Postmill"
  image=$(image 'cr.agentgateway.dev/agentgateway:' "$src")
  mkdir -p "$work/llm"
  yq 'select(.kind == "ConfigMap" and .metadata.name == "agentgateway-config") | .data["config.yaml"]' "$src" >"$work/llm/config.yaml"
  grep -oE '\$\{?[A-Z][A-Z0-9_]+' "$work/llm/config.yaml" | tr -d '${' | sort -u |
    while read -r name; do echo "$name=$(openssl rand -hex 24)"; done | grep -v '^POSTMILL_AGENTGATEWAY_KEY=' >"$work/llm.env"
  echo "POSTMILL_AGENTGATEWAY_KEY=$(cat "$work/llm-1")" >>"$work/llm.env"
  chmod -R a+rX "$work/llm"
  docker network create --internal "$net-llm" >/dev/null
  docker run -d --name "$net-agentgateway" --network "$net-llm" --network-alias agentgateway --env-file "$work/llm.env" \
    --read-only --tmpfs /data:mode=1777 --tmpfs /tmp:mode=1777 --user 1000:1000 -w /data \
    -v "$work/llm:/config:ro" "$image" -f /config/config.yaml >/dev/null
  docker network connect "$net-llm" "$net-postmill"
  # Depuis le conteneur Postmill, avec la cle relue dans sa base et dechiffree par son propre service.
  out=$(sql "select credentials from \"AIOrgProviderConfig\" where identifier='openai-compatible'" |
    docker exec -i "$net-postmill" node -e '
      const { AuthService } = require("/app/apps/backend/dist/libraries/helpers/src/auth/auth.service.js");
      const key = JSON.parse(AuthService.fixedDecryption(require("node:fs").readFileSync(0, "utf8").trim())).apiKey;
      const ask = async (model, bearer) => {
        const headers = { "content-type": "application/json", ...(bearer && { authorization: "Bearer " + bearer }) };
        const body = JSON.stringify({ model, max_tokens: 5, messages: [{ role: "user", content: "ok" }] });
        for (let i = 0; i < 30; i++) {
          try {
            const url = "http://agentgateway:4000/v1/chat/completions";
            return (await fetch(url, { method: "POST", headers, body, signal: AbortSignal.timeout(30000) })).status;
          } catch { await new Promise((r) => setTimeout(r, 1000)); }
        }
        return "injoignable";
      };
      (async () => {
        console.log("fast", await ask("text/fast", key));
        console.log("strong", await ask("text/strong", key));
        console.log("rakazo", await ask("personal/rakazo", key));
        console.log("inconnu", await ask("inexistant", key));
        console.log("mauvaise-cle", await ask("text/fast", "pas-une-cle"));
        console.log("sans-cle", await ask("text/fast"));
      })();')
  echo "$out"
  # Admis : la passerelle essaie le fournisseur, injoignable ici (5xx). Refuse : 4xx avant tout envoi.
  for name in 'fast 5..' 'strong 5..' 'rakazo 4..' 'inconnu 4..' 'mauvaise-cle 401' 'sans-cle 401'; do
    grep -qxE "$name" <<<"$out" || {
      echo "FAIL attendu : $name"; docker logs --tail 20 "$net-agentgateway" 2>&1 | cut -c1-300; exit 1; }
  done
  echo "OK text/fast et text/strong admis, tout le reste refuse"
}
