#!/usr/bin/env bash
# PLT-1085 : l'atelier video tel que le depot le deploie (rendu kustomize : conteneurs d'init,
# ConfigMap, chemins montes, utilisateur, systeme de fichiers en lecture seule), interroge en direct
# puis derriere le vrai agentgateway et la route claude-cloud du depot.
# Exige Docker (machine GitHub, jamais sur le Mac).
# Aucun secret : jetons tires au hasard, jamais affiches, detruits a la sortie.
# Sans image tirable (privee et illisible par la CI) : NOT_TESTED et code 2, jamais un succes.
set -euo pipefail
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
app=k8s/applications/catalog/atelier-video
net=banc-$(openssl rand -hex 4)
# shellcheck disable=SC2329 # appelee par trap
cleanup() {
  docker ps -aq --filter "name=^$net-" | xargs -r docker rm -fv >/dev/null 2>&1 || true
  docker volume ls -q --filter "name=^$net-" | xargs -r docker volume rm >/dev/null 2>&1 || true
  docker network rm "$net" >/dev/null 2>&1 || true
  rm -rf "$work" || true
}
trap cleanup EXIT
not_tested() {
  echo "::warning title=Atelier video::ATELIER_E2E=NOT_TESTED $1"
  echo "ATELIER_E2E=NOT_TESTED $1" >>"${GITHUB_STEP_SUMMARY:-/dev/null}"
  exit 2
}
fail() {
  echo "ATELIER_E2E=FAIL $1" >&2
  for c in atelier passerelle; do { docker logs "$net-$c" 2>&1 | tail -30; } || true; done
  exit 1
}

kubectl kustomize "$app" >"$work/rendu.yaml"
yq -o=json 'select(.kind == "Deployment")' "$work/rendu.yaml" >"$work/deploiement.json"
yq -o=json 'select(.kind == "Job")' "$work/rendu.yaml" >"$work/job.json"
manifeste=deploiement
pod() { jq -r ".spec.template.spec | $1" "$work/$manifeste.json"; }
image=$(pod '.containers[0].image')
docker pull -q "$image" >/dev/null 2>&1 || not_tested "image illisible par la CI de kube-ops"

# Volumes du pod : ConfigMap et secrets en dossiers, le reste en volumes jetables.
mkdir "$work/init" "$work/jetons" "$work/secrets"
for fichier in $(yq -r 'select(.kind == "ConfigMap") | .data | keys | .[]' "$work/rendu.yaml"); do
  F=$fichier yq -r 'select(.kind == "ConfigMap" and (.data | has(strenv(F)))) | .data[strenv(F)]' "$work/rendu.yaml" >"$work/init/$fichier"
done
(umask 077 && openssl rand -hex 32 | tr -d '\n' >"$work/jeton")
for volume in jetons secrets; do
  for item in $(pod ".volumes[] | select(.name == \"$volume\") | .secret.items[] | .key + \":\" + .path"); do
    if [ "${item%%:*}" = jeton ]; then
      cp "$work/jeton" "$work/$volume/${item#*:}"
    else
      openssl rand -hex 24 >"$work/$volume/${item#*:}"
    fi
  done
done
chmod -R a+rX "$work"
chmod a+r "$work/jeton" "$work"/jetons/*
uid=$(pod '.securityContext.runAsUser') gid=$(pod '.securityContext.fsGroup')
for volume in donnees modeles config; do
  docker volume create "$net-$volume" >/dev/null
  # Ce que fait fsGroup sur le cluster : le volume appartient au groupe du pod.
  docker run --rm --user 0 -v "$net-$volume:/v" --entrypoint chown "$image" "$uid:$gid" /v
done

# Options docker d'un conteneur du pod, lues dans le manifeste. Ecrit le tableau `opts`.
options() { # <expression jq du conteneur>
  local nom chemin lecture ligne
  opts=(--user "$uid:$(pod '.securityContext.runAsGroup')")
  [ "$(pod "$1.securityContext.readOnlyRootFilesystem")" = true ] || fail "racine inscriptible : $1"
  opts+=(--read-only --cap-drop ALL --security-opt no-new-privileges)
  while IFS=$'\t' read -r nom chemin lecture; do
    case "$nom" in
      # Comme l emptyDir du pod : docker monte en noexec par defaut, et la voix off charge une bibliotheque de /tmp.
      tmp) opts+=(--tmpfs "$chemin:mode=1777,exec") ;;
      modele) opts+=(-v "$work/init:$chemin:ro") ;;
      init | jetons | secrets) opts+=(-v "$work/$nom:$chemin:ro") ;;
      *)
        if [ "$lecture" = true ]; then lecture=:ro; else lecture=; fi
        opts+=(-v "$net-$nom:$chemin$lecture")
        ;;
    esac
  done < <(pod "$1.volumeMounts[] | [.name, .mountPath, (.readOnly // false)] | @tsv")
  while IFS= read -r ligne; do
    [ -z "$ligne" ] || opts+=(-e "$ligne")
  done < <(pod "$1.env // [] | .[] | .name + \"=\" + .value")
}

init() { # [date de fin de delegation] : joue les conteneurs d'init dans l'ordre du manifeste
  local i commande
  for i in $(pod '.initContainers | keys | .[]'); do
    options ".initContainers[$i]"
    mapfile -t commande < <(pod ".initContainers[$i].command[]")
    docker run --rm "${opts[@]}" ${1:+-e "DELEGATION_EXPIRE_LE=$1"} --entrypoint "${commande[0]}" \
      "$image" "${commande[@]:1}" || fail "init $(pod ".initContainers[$i].name")"
  done
}

demarrer() {
  docker rm -f "$net-atelier" >/dev/null 2>&1 || true
  options '.containers[0]'
  docker run -d --name "$net-atelier" --network "$net" --network-alias atelier-video.atelier-video.svc.cluster.local \
    -p 127.0.0.1::8000 "${opts[@]}" "$image" >/dev/null
  serveur=http://$(docker port "$net-atelier" 8000/tcp | head -1)
  for _ in $(seq 60); do curl -fsS -m 2 -o /dev/null "$serveur/sante" 2>/dev/null && return; sleep 2; done
  fail "sante"
}

# Jeton lu dans un fichier : il n'apparait ni dans les arguments ni dans le journal.
(umask 077 && printf 'Authorization: Bearer %s\n' "$(cat "$work/jeton")" >"$work/entete")
entetes=(-H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' -H 'MCP-Protocol-Version: 2025-06-18'
  -H 'Host: atelier-video.atelier-video.svc.cluster.local:8000')
rpc() { # <methode> <params json> : corps JSON de la reponse du serveur
  curl -sS -m 90 "${entetes[@]}" -H @"$work/entete" \
    -d "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"$1\",\"params\":$2}" "$serveur/mcp" |
    sed -n -e 's/^data: //' -e '/^{/p'
}
etat() { docker run --rm -v "$net-donnees:/d:ro" --entrypoint cat "$image" /d/acces-paul.json | jq -r ".$1"; }

docker network create "$net" >/dev/null
manifeste=job
options ".containers[0]"
mapfile -t commande < <(pod ".containers[0].command[]")
docker run --rm "${opts[@]}" --entrypoint "${commande[0]}" "$image" "${commande[@]:1}" || fail "Job du modele"
manifeste=deploiement
echo "modele telecharge par le Job, sans secret : PASS"
init
demarrer
echo "sante : PASS"

code=$(curl -s -o /dev/null -w '%{http_code}' -m 10 "${entetes[@]}" \
  -d '{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}' "$serveur/mcp")
[ "$code" = 401 ] || fail "sans jeton : $code"
echo "401 sans jeton : PASS"

# Le serveur en propose plus ; la liste fermee est celle de la passerelle (PR de la route).
obtenus=$(rpc tools/list '{}' | jq -r '.result.tools[].name')
for outil_attendu in creer_production lister_productions importer monter lire_montage corriger \
  revenir_a previsualiser lister_versions exporter deposer_dans_postmill \
  creer_voix_off poser_voix_off lister_medias_postmill importer_depuis_postmill; do
  grep -qx "$outil_attendu" <<<"$obtenus" || fail "outil absent : $outil_attendu"
done
echo "quinze outils presents : PASS"

# La passerelle du depot : liste fermee, `publier` absent et refuse. La suite passe par elle.
gateway=$(grep -oE 'cr.agentgateway.dev/agentgateway:[^" ]+@sha256:[0-9a-f]{64}' k8s/applications/platform/mcp-gateway/deployment.yaml | head -1)
mkdir -p "$work/amont/atelier"
cp "$work/jeton" "$work/amont/atelier/jeton"
cle=$(openssl rand -hex 24)
python3 tests/e2e-postmill-mcp/render_gateway.py k8s/applications/platform/mcp-gateway/config.yaml "$work/passerelle.yaml" \
  "$(printf '%s' "$cle" | sha256sum | cut -d' ' -f1)" --atelier
chmod -R a+rX "$work/amont" "$work/passerelle.yaml"
docker run -d --name "$net-passerelle" --network "$net" -p 127.0.0.1::3000 -v "$work/passerelle.yaml:/config/config.yaml:ro" \
  -v "$work/amont:/secrets:ro" "$gateway" -f /config/config.yaml >/dev/null
passerelle=http://$(docker port "$net-passerelle" 3000/tcp | head -1)/claude-cloud/mcp
for _ in $(seq 30); do curl -s -o /dev/null -m 2 "$passerelle" && break; sleep 1; done
(umask 077 && printf 'Authorization: Bearer %s\n' "$cle" >"$work/entete-passerelle")
rpc() {
  curl -sS -m 90 -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' \
    -H 'MCP-Protocol-Version: 2025-06-18' -H @"$work/entete-passerelle" \
    -d "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"$1\",\"params\":$2}" "$passerelle" |
    sed -n -e 's/^data: //' -e '/^{/p'
}
attendus=$(printf 'video_%s\n' creer_production lister_productions importer monter lire_montage corriger \
  revenir_a previsualiser lister_versions exporter deposer_dans_postmill \
  creer_voix_off poser_voix_off lister_medias_postmill importer_depuis_postmill | sort)
obtenus=$(rpc tools/list '{}' | jq -r '.result.tools[].name' | sort)
[ "$obtenus" = "$attendus" ] || fail "outils par la passerelle : $obtenus"
echo "passerelle, quinze outils, publier absent : PASS"
outil() { rpc tools/call "{\"name\":\"video_$1\",\"arguments\":$2}"; }
for exclu in publier preparer_publication etat_publication demander_approbation; do
  outil "$exclu" '{"publication_id":"pub_banc"}' | jq -e '.error != null or .result.isError == true' >/dev/null ||
    fail "$exclu non refuse"
done
echo "passerelle, quatre outils exclus refuses : PASS"

production=$(outil creer_production '{"titre":"Banc"}' | jq -er '.result.structuredContent.production_id') ||
  fail "creer_production"
echo "creer_production : PASS"

# Les quatre outils de D-2026-12-24-08, appeles par la passerelle.
# Sans Postmill sur ce banc : on prouve que l'appel atteint l'atelier, pas la liste ni l'import.
for appel in 'lister_medias_postmill {}' \
  "importer_depuis_postmill {\"production_id\":\"$production\",\"media_id\":\"inconnu\"}"; do
  jq -e '.error == null and .result.isError == true' <<<"$(outil "${appel%% *}" "${appel#* }")" >/dev/null ||
    fail "${appel%% *} : pas de reponse de l'atelier"
  echo "${appel%% *} : appel transmis, effet NOT_TESTED (aucun Postmill)"
done

long() { # <outil> <arguments> : rappelle le meme outil tant que le travail est en cours
  local reponse
  for _ in $(seq 60); do
    reponse=$(outil "$1" "$2")
    if [ "$(jq -r '.result.structuredContent.etat // empty' <<<"$reponse")" != en_cours ]; then
      jq -ec 'select(.error == null and .result.isError != true) | .result.structuredContent' <<<"$reponse" && return
      echo "$1 : $reponse" >&2
      return 1
    fi
    sleep 5
  done
  return 1
}
voix=$(long creer_voix_off '{"texte":"Bonjour. Ceci est un essai de la voix off de l atelier."}' | jq -er .fichier) ||
  fail "creer_voix_off"
echo "creer_voix_off, fichier cree : PASS"
# poser_voix_off exige un montage : la voix sert de parole a une video de banc.
docker exec "$net-atelier" ffmpeg -nostdin -loglevel error -f lavfi -i color=c=black:s=320x240:r=25 \
  -i "/donnees/racine/$voix" -shortest -c:v mpeg4 -c:a aac /donnees/depot/paul/banc.mp4 || fail "video de banc"
long importer "{\"production_id\":\"$production\",\"chemin\":\"banc.mp4\"}" >/dev/null || fail "importer"
version=$(long monter "{\"production_id\":\"$production\"}" | jq -er .version) || fail "monter"
posee=$(long poser_voix_off "{\"production_id\":\"$production\",\"fichier\":\"$voix\",\"version_attendue\":$version}" |
  jq -er .version) || fail "poser_voix_off"
[ "$posee" -gt "$version" ] || fail "poser_voix_off : aucune nouvelle version"
echo "poser_voix_off, nouvelle version : PASS"
# Sans la passerelle : la delegation enregistree par l'atelier ne permet pas de publier.
docker exec -i "$net-atelier" python3 - <tests/e2e-postmill-mcp/droits_atelier.py >"$work/droits"
grep -qx DROITS=PASS "$work/droits" || fail "droits de la delegation"
publication=$(sed -n 's/^PUBLICATION=//p' "$work/droits")
# `inconnue` ne prouverait rien : la publication existe, le refus doit etre celui d'une decision humaine.
refus=$(curl -sS -m 90 "${entetes[@]}" -H @"$work/entete" "$serveur/mcp" \
  -d "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"publier\",\"arguments\":{\"publication_id\":\"$publication\"}}}" |
  sed -n -e 's/^data: //' -e '/^{/p')
jq -e '.result.isError == true and (.result.content[0].text | contains("humaine"))' <<<"$refus" >/dev/null ||
  fail "publier accepte ou refuse pour une autre raison : $refus"
echo "atelier seul, vrai appel de publier refuse, decision humaine : PASS"
echo "atelier seul, publication refusee par la delegation : PASS"
presente() { grep -q "$production" <<<"$(outil lister_productions '{}')"; }

espace=$(etat workspace_id) delegation=$(etat delegation_id)
init
demarrer
[ "$(etat workspace_id)" = "$espace" ] && [ "$(etat delegation_id)" = "$delegation" ] || fail "redemarrage : acces change"
presente || fail "redemarrage : production perdue"
echo "redemarrage, meme acces et memes donnees : PASS"

init 2029-12-31T00:00:00.000Z
demarrer
[ "$(etat workspace_id)" = "$espace" ] || fail "renouvellement : espace change"
[ "$(etat delegation_id)" != "$delegation" ] || fail "renouvellement : delegation inchangee"
presente || fail "renouvellement : production perdue"
echo "renouvellement dans le meme espace : PASS"
echo "ATELIER_E2E=PASS" | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"
