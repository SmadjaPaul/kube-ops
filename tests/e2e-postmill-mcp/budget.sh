# shellcheck shell=bash disable=SC2154 # source par run.sh, qui definit work, net, start, sql (ia.sh), api, pm, jwt
# PLT-1084 : la limite de jetons de la cle `postmill`. Vrai Agentgateway, configuration du depot, limite
# abaissee a 100 jetons POUR L'ESSAI ; vrai Postmill. Fournisseurs de modele SIMULES (budget-sim.js) : aucun
# appel payant en CI. Ne prouve ni la production, ni Cilium, ni le compte de jetons du vrai MiniMax.
src=k8s/applications/platform/agentgateway/resources.yaml
limite='.llm.policies.apiKey.keys[] | select(.metadata.name == "postmill")'

depot() { yq 'select(.kind == "ConfigMap" and .metadata.name == "agentgateway-config") | .data["config.yaml"]' "$src"; }

budget_front() { # avant Postmill : son adresse doit etre connue pour llm.smadja.dev ; remplit `extra`
  local ip
  mkdir -p "$work/tls" "$work/agw"
  openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=llm.smadja.dev -addext 'subjectAltName=DNS:llm.smadja.dev' \
    -keyout "$work/tls/key.pem" -out "$work/tls/cert.pem" 2>/dev/null
  openssl rand -hex 24 >"$work/llm-1" # la cle 1 d'ia.sh
  openssl rand -hex 24 >"$work/optio-key"
  chmod -R a+rX "$work"
  docker network create --internal "$net-llm" >/dev/null
  start sim --user 1000:1000 -v "$PWD/tests/e2e-postmill-mcp:/banc:ro" -v "$work/tls:/tls:ro" \
    --entrypoint node "$postmill" /banc/budget-sim.js
  docker network connect --alias sim "$net-llm" "$net-sim"
  ip=$(docker inspect -f "{{(index .NetworkSettings.Networks \"$net\").IPAddress}}" "$net-sim")
  # Comme en production : llm.smadja.dev resout vers une adresse privee admise une a une par le filtre SSRF.
  # ANTHROPIC_BASE_URL et add-host : aucun appel ne peut sortir vers Anthropic, il arrive au simulateur.
  extra=(--add-host "llm.smadja.dev:$ip" --add-host api.anthropic.com:127.0.0.1 -e "SSRF_ALLOWED_PRIVATE_CIDRS=$ip/32"
    -e NODE_EXTRA_CA_CERTS=/tls/cert.pem -e ANTHROPIC_BASE_URL=http://sim:8080/v1 -v "$work/tls/cert.pem:/tls/cert.pem:ro")
}

gateway_config() { # <nom> <filtre yq applique a la configuration du depot>
  mkdir -p "$work/agw/$1"
  depot | yq "$2" | sed 's#https://api.minimax.io/v1#http://sim:8080/v1#g' >"$work/agw/$1/config.yaml"
  chmod -R a+rX "$work/agw/$1"
}

gateway_up() { # <configuration> <volume de donnees> [cle postmill]
  local image name
  image=$(image 'cr.agentgateway.dev/agentgateway:' "$src")
  docker rm -f "$net-agw" >/dev/null 2>&1 || true
  grep -oE '\$\{?[A-Z][A-Z0-9_]+' "$work/agw/$1/config.yaml" | tr -d '${' | sort -u |
    while read -r name; do
      case $name in
        POSTMILL_AGENTGATEWAY_KEY) echo "$name=${3:-$(cat "$work/llm-1")}" ;;
        OPTIO_AGENTGATEWAY_KEY) echo "$name=$(cat "$work/optio-key")" ;;
        *) echo "$name=$(printf '%s' "$name$net" | sha256sum | cut -c1-48)" ;; # stable d'un redemarrage a l'autre
      esac
    done >"$work/agw.env"
  [ -d "$work/agw/data-$2" ] || { mkdir "$work/agw/data-$2"; chmod 777 "$work/agw/data-$2"; }
  docker run -d --name "$net-agw" --network "$net-llm" --network-alias agentgateway --env-file "$work/agw.env" \
    --read-only --tmpfs /tmp:mode=1777 --user 1000:1000 -w /data -v "$work/agw/data-$2:/data" \
    -v "$work/agw/$1:/config:ro" "$image" -f /config/config.yaml >/dev/null
  gateway_wait
}
gateway_wait() {
  for _ in $(seq 30); do ask text/fast pas-une-cle 2>/dev/null | grep -q '^401 ' && return; sleep 1; done
  echo "FAIL passerelle injoignable"; docker logs --tail 20 "$net-agw" 2>&1 | cut -c1-300; exit 1
}
ask() { docker exec "$net-sim" node /banc/budget-sim.js ask "$@"; }          # <modele> <cle> [flux|lent|sans-usage]
pm_ask() { ask "${2:-text/fast}" "$(cat "$work/llm-1")" "${1:-}"; }           # [mode] [modele]
sim_count() { docker logs "$net-sim" 2>&1 | grep -c "^$1" || true; }          # <debut de ligne>
expect() { # <description> <code> <reponse>
  [ "${3%% *}" = "$2" ] || {
    echo "FAIL $1 : attendu $2, obtenu ${3:0:300}"; docker logs --tail 15 "$net-agw" 2>&1 | cut -c1-300; exit 1; }
  echo "OK $1 -> $2"
}

budget_passerelle() {
  local r avant retry reste modele i pids=()
  echo "== Limite de la cle postmill (vraie passerelle, fournisseur simule)"
  depot | yq -e "[$limite | .budgets[] | select(.limit.unit == \"Tokens\" and .limit.amount == 2000000
    and .window.rolling == \"24h\" and .onBudgetExceeded == \"Block\")] | length == 1" >/dev/null ||
    { echo "FAIL le depot ne porte plus la limite Block 2 000 000 jetons / 24h de la cle postmill"; exit 1; }
  echo "OK limite du depot : 2 000 000 jetons, 24h, Block"
  # Fenetre fixe de 24 h calee sur minuit UTC : ne pas la traverser pendant l'essai.
  reste=$((86400 - $(date -u +%s) % 86400))
  [ "$reste" -gt 600 ] || sleep $((reste + 2))
  # Seul le montant change. Sans `budgets`, rien n'est cree : l'essai echoue.
  gateway_config petite "($limite | .budgets[].limit.amount) = 100"

  gateway_up petite a
  avant=$(sim_count 'APPEL minimax')
  r=$(pm_ask); expect "1re requete (max_tokens 100000 : pas d'estimation avant l'appel)" 200 "$r"
  r=$(pm_ask); expect "2e requete (60 < 100 : admise, elle depasse : 120)" 200 "$r"
  r=$(pm_ask); expect "3e requete (120 >= 100 : entree ET sortie comptees)" 429 "$r"
  echo "     ${r:0:300}"
  grep -q '"code":"budget_exceeded"' <<<"$r" || { echo "FAIL refus sans code budget_exceeded"; exit 1; }
  retry=$(cut -d' ' -f2 <<<"$r"); reste=$((86400 - $(date -u +%s) % 86400))
  [ $((retry - reste)) -ge -5 ] && [ $((retry - reste)) -le 60 ] ||
    { echo "FAIL Retry-After $retry s, minuit UTC dans $reste s"; exit 1; }
  echo "OK Retry-After $retry s = minuit UTC : fenetre fixe, pas glissante"
  for modele in text/strong text/fast; do r=$(pm_ask '' $modele); expect "toute la cle postmill bloquee ($modele)" 429 "$r"; done
  [ $(($(sim_count 'APPEL minimax') - avant)) -eq 2 ] || { echo "FAIL une requete refusee a atteint le fournisseur"; exit 1; }
  echo "OK refus sans appel au fournisseur"
  r=$(ask text/fast "$(cat "$work/optio-key")"); expect "autre cle (optio) non touchee" 200 "$r"
  docker restart "$net-agw" >/dev/null; gateway_wait
  r=$(pm_ask); expect "apres docker restart" 429 "$r"
  docker stop "$net-agw" >/dev/null; gateway_up petite a
  r=$(pm_ask); expect "apres conteneur neuf sur le meme volume (Recreate)" 429 "$r"
  i=$(openssl rand -hex 24); gateway_up petite a "$i"
  r=$(ask text/fast "$i"); expect "cle postmill renouvelee : le compteur repart de zero" 200 "$r"

  gateway_up petite parallele
  for i in 1 2 3 4 5; do pm_ask lent >"$work/par-$i" & pids+=($!); done
  wait "${pids[@]}"
  for i in 1 2 3 4 5; do expect "requete simultanee $i (compteur a 0, limite 100)" 200 "$(cat "$work/par-$i")"; done
  r=$(pm_ask); expect "apres la rafale (300 pour 100)" 429 "$r"

  gateway_up petite flux
  r=$(pm_ask flux); expect "flux 1" 200 "$r"
  r=$(pm_ask flux); expect "flux 2" 200 "$r"
  r=$(pm_ask flux); expect "flux 3 : les flux sont comptes" 429 "$r"

  gateway_up petite muet
  for i in 1 2 3 4; do r=$(pm_ask sans-usage); expect "fournisseur muet sur l'usage, requete $i : NON comptee" 200 "$r"; done

  gateway_up petite tue
  r=$(pm_ask); expect "avant arret brutal 1" 200 "$r"
  r=$(pm_ask); expect "avant arret brutal 2" 200 "$r"
  sleep 8 # ecriture en base toutes les 5 s
  docker kill "$net-agw" >/dev/null; docker start "$net-agw" >/dev/null; gateway_wait
  r=$(pm_ask); expect "apres SIGKILL, 8 s apres la derniere requete" 429 "$r"
  gateway_up petite tue-vite
  pm_ask >/dev/null; pm_ask >/dev/null
  docker kill "$net-agw" >/dev/null; docker start "$net-agw" >/dev/null; gateway_wait
  r=$(pm_ask); echo "OBSERVE SIGKILL juste apres la derniere requete (non verifie, depend de l'ecriture) -> ${r%% *}"

  # Controle : la meme sequence sans la limite ne refuse jamais, donc les refus ci-dessus viennent d'elle.
  gateway_config sans "del($limite | .budgets)"
  gateway_up sans sans
  for i in 1 2 3 4; do r=$(pm_ask); expect "controle sans limite, requete $i" 200 "$r"; done
}

brief() { # une demande de texte reelle de Postmill (« Daily Brief ») ; « code corps »
  docker exec "$net-valkey" valkey-cli flushall >/dev/null # le resultat est garde jusqu'a minuit
  api -m 200 -H "auth: $jwt" -X POST -w '\n%{http_code}' "$pm/api/dashboard/brief?timezone=UTC" |
    awk 'NR > 1 { body = body prev } { prev = $0 } END { print prev, body }'
}
governance() { # <fallbackProvider en JSON>
  local code
  code=$(api -H "auth: $jwt" -X PUT -o "$work/gov" -w '%{http_code}' "$pm/api/admin/ai-settings/governance" -d "{\"fallbackProvider\":$1}")
  [ "$code" = 200 ] || { echo "FAIL reglage de repli refuse ($code) : $(head -c 300 "$work/gov")"; exit 1; }
}
refuse() { # <description> <nombre d'appels Anthropic attendu> <reponse>
  grep -q '^502 ' <<<"$3" && [ "$(sim_count 'APPEL anthropic')" = "$2" ] || { echo "FAIL $1 : ${3:0:300}"; exit 1; }
  echo "OK $1"
}

budget_postmill() {
  local r avant n i debut
  echo "== Ce que voit Postmill quand la passerelle refuse (vrai Postmill, fournisseurs simules)"
  attendre AJOUTE_PRINCIPAL
  sql 'update "User" set "isSuperAdmin"=true' >/dev/null
  gateway_up petite postmill
  r=$(brief); echo "     1 ${r:0:300}"
  grep -q '^20[01] .*reponse-minimax-simulee' <<<"$r" || {
    echo "FAIL demande avant la limite"; docker logs --tail 30 "$net-postmill" 2>&1 | cut -c1-300; docker logs --tail 15 "$net-sim"; exit 1; }
  r=$(brief); echo "     2 ${r:0:300}"
  grep -q '^20[01] ' <<<"$r" || { echo "FAIL 2e demande"; exit 1; }
  avant=$(sim_count PASSERELLE) n=$(sim_count 'APPEL anthropic') debut=$(date +%s)
  r=$(brief); echo "     3 (limite atteinte) ${r:0:600}"
  echo "OBSERVE $(($(sim_count PASSERELLE) - avant)) tentative(s) sur la passerelle en $(($(date +%s) - debut)) s"
  grep -q '^502 .*"kind":"rate_limit"' <<<"$r" || { echo "FAIL forme du refus cote Postmill"; docker logs --tail 30 "$net-postmill" 2>&1 | cut -c1-300; exit 1; }
  refuse "reglage d'origine : message d'erreur, aucune bascule" "$n" "$r"

  api -X PUT -H "auth: $jwt" -o /dev/null "$pm/api/settings/ai/config/anthropic" \
    -d "{\"credentials\":{\"apiKey\":\"sim-$(openssl rand -hex 16)\"}}"
  check "Anthropic saisi, non principal" '([.providers[] | select(.isActive) | .identifier] == ["openai-compatible"])
    and any(.providers[]; .identifier == "anthropic" and .isConfigured)'
  r=$(brief); echo "     4 (cle Anthropic saisie) ${r:0:300}"
  refuse "une cle Anthropic seule ne fait pas basculer" "$n" "$r"

  governance '"anthropic"'
  r=$(brief); echo "     5 (repli = anthropic) ${r:0:300}"
  grep -q '^20[01] .*reponse-anthropic-simulee' <<<"$r" || { echo "FAIL bascule non observee"; docker logs --tail 30 "$net-postmill" 2>&1 | cut -c1-300; exit 1; }
  [ "$(sim_count 'APPEL anthropic')" -gt "$n" ] || { echo "FAIL Anthropic non appele"; exit 1; }
  echo "OK BASCULE : repli = anthropic, la demande refusee part chez Anthropic, sans erreur affichee"

  n=$(sim_count 'APPEL anthropic')
  api -X PUT -H "auth: $jwt" -o /dev/null "$pm/api/settings/ai/config/anthropic" -d '{"enabled":false}'
  r=$(brief); echo "     6 (repli regle, Anthropic desactive) ${r:0:300}"
  refuse "coupure 1 : fournisseur Anthropic desactive" "$n" "$r"
  api -X PUT -H "auth: $jwt" -o /dev/null "$pm/api/settings/ai/config/anthropic" -d '{"enabled":true}'
  governance null
  r=$(brief); echo "     7 (repli retire) ${r:0:300}"
  refuse "coupure 2 : repli retire" "$n" "$r"

  for i in 1 2 3 4 5 6; do r=$(brief); echo "OBSERVE refus repete $i : ${r:0:260}"; done
  # Le chat de l'interface repond en flux, statut 200 : le refus y arrive comme evenement RUN_ERROR.
  r=$(api -m 200 -H "auth: $jwt" -w ' code=%{http_code}' "$pm/api/copilot/chat" -d '{"method":"agent/run","params":{"agentId":"default"},
    "body":{"threadId":"banc","runId":"banc","messages":[{"id":"1","role":"user","content":"ok"}],"tools":[],"context":[],"state":{},"forwardedProps":{}}}' || true)
  grep -q '"type":"RUN_ERROR".*budget exceeded' <<<"$r" || { echo "FAIL chat au refus : ${r:0:900}"; exit 1; }
  echo "OK chat au refus : RUN_ERROR « budget exceeded »"
  echo "OBSERVE appels recus par les simulateurs : minimax=$(sim_count 'APPEL minimax') anthropic=$(sim_count 'APPEL anthropic') inattendus=$(sim_count 'APPEL inattendu')"
}
