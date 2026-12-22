#!/usr/bin/env bash
# Vérifie l'image dérivée contre son image de base, avec une base PostgreSQL jetable et les
# un conteneur restreint (UID 1000, aucune capability) :
# base -> dérivée -> base, sur les mêmes données. Usage : smoke-test.sh <image>.
# Valeurs jetables, tirées à chaque essai. Lancé par la CI, jamais contre un serveur réel.
set -euo pipefail

image=${1:?usage: smoke-test.sh <image>}
dir=$(cd "$(dirname "$0")" && pwd)
base=$(awk '$1 == "FROM" {print $2; exit}' "$dir/Dockerfile")
want=$(awk -F= '$1 == "ENV NODE_VERSION" {print $2}' "$dir/Dockerfile")
postgres=ghcr.io/cloudnative-pg/postgresql:18.4-standard-trixie@sha256:ebf3919504d7523a63e8e2fee9b051211de714644b36469275558c624afd50ec
name="sparkyfitness-smoke-$$"
db_password=$(openssl rand -hex 16)
user_password="Aa1-$(openssl rand -hex 16)"
work=$(mktemp -d)

cleanup() {
    rc=$?
    if [ "$rc" != 0 ] && docker inspect "$name-app" >/dev/null 2>&1; then
        docker logs --tail 80 "$name-app" >&2 || true
    fi
    docker rm -f "$name-app" "$name-db" >/dev/null 2>&1 || true
    docker network rm "$name" >/dev/null 2>&1 || true
    rm -rf "$work"
}
trap cleanup EXIT
fail() { echo "SPARKYFITNESS_SMOKE=FAIL $1" >&2; exit 1; }
pass() { echo "CHECK $1 PASS${2:+ $2}"; }
in_image() { docker run --rm --network none --read-only --cap-drop ALL --user 1000:1000 --entrypoint sh "$@"; }

docker pull -q "$base" >/dev/null

# 1. Version, ABI, et rien d'autre de changé.
base_node=$(in_image "$base" -c 'node -p process.versions.node')
if [ "$(printf '%s\n%s\n' "$want" "$base_node" | sort -V | head -1)" = "$want" ]; then
    fail "IMAGE_DERIVEE_INUTILE : l'amont embarque déjà Node $base_node ; reprendre l'image amont"
fi
[ "$(in_image "$image" -c 'node -p process.versions.node')" = "$want" ] || fail "Node n'est pas $want"
abi='node -p "[process.versions.modules, process.versions.napi, process.arch].join()"'
[ "$(in_image "$image" -c "$abi")" = "$(in_image "$base" -c "$abi")" ] || fail "ABI Node différente de l'amont"
pass node "$base_node -> $want, ABI $(in_image "$image" -c "$abi")"

run_config() { docker image inspect "$1" --format '{{json .Config.Entrypoint}} {{json .Config.Cmd}} {{json .Config.User}} {{json .Config.WorkingDir}}'; }
[ "$(run_config "$image")" = "$(run_config "$base")" ] || fail "entrypoint, commande ou utilisateur modifiés"
pass entrypoint "$(run_config "$image")"

# Somme de chaque fichier de l'image : seul le binaire Node peut différer.
sums() {
    docker run --rm --network none --entrypoint sh "$1" -c \
        'find / -xdev -type f ! -path "/proc/*" ! -path "/sys/*" ! -path "/dev/*" ! -path /etc/hosts ! -path /etc/hostname ! -path /etc/resolv.conf -exec sha256sum {} +' \
        | sort -k2 >"$2"
}
sums "$base" "$work/base.sum"
sums "$image" "$work/image.sum"
[ -s "$work/base.sum" ] || fail "aucune somme lue dans l'image de base"
changed=$(diff "$work/base.sum" "$work/image.sum" | awk '/^[<>]/ {print $3}' | sort -u || true)
[ "$changed" = /usr/local/bin/node ] || fail "fichiers modifiés : $changed"
pass contenu "$(wc -l <"$work/image.sum") fichiers, seul /usr/local/bin/node change"

# 2. Chaque module natif que l'amont charge ici se charge aussi, sans root (l'image en contient
# aussi pour d'autres systèmes et architectures, que l'amont ne charge pas non plus).
# shellcheck disable=SC2016 # évalué par le Node de l'image.
probe='const {execFileSync, execSync} = require("child_process");
const found = execSync("find / -xdev -name \"*.node\" -type f 2>/dev/null || true").toString().trim().split("\n");
for (const f of found.sort()) {
  try { execFileSync(process.execPath, ["-e", "process.dlopen({exports: {}}, process.argv[1])", f], {stdio: "ignore"}); console.log(f); } catch {}
}'
# shellcheck disable=SC2016 # $1 est lu par le shell de l'image.
in_image "$base" -c 'node -e "$1"' sh "$probe" >"$work/base.modules"
# shellcheck disable=SC2016
in_image "$image" -c 'node -e "$1"' sh "$probe" >"$work/image.modules"
grep -q sharp "$work/base.modules" || fail "aucun module sharp chargé par l'amont"
diff "$work/base.modules" "$work/image.modules" || fail "modules natifs chargés différents"
pass modules-natifs "$(sed 's#.*/##' "$work/image.modules" | paste -sd' ')"

# 3. Démarrage réel.
docker network create "$name" >/dev/null
docker run -d --name "$name-db" --network "$name" --entrypoint bash -e "PW=$db_password" "$postgres" -c '
    set -e
    export PGDATA=/tmp/pgdata
    initdb -U postgres --auth-host=scram-sha-256 --pwfile=<(printf %s "$PW") >/dev/null
    echo "host all all all scram-sha-256" >>"$PGDATA/pg_hba.conf"
    exec postgres -c listen_addresses="*" -c unix_socket_directories=/tmp' >/dev/null
sql() { docker exec "$name-db" psql -h /tmp -U postgres -d "${2:-sparkyfitness}" -tAc "$1"; }
for _ in $(seq 60); do sql 'select 1' postgres >/dev/null 2>&1 && break; sleep 1; done
sql 'CREATE DATABASE sparkyfitness' postgres >/dev/null

start() { # <image>
    docker rm -f "$name-app" >/dev/null 2>&1 || true
    docker run -d --name "$name-app" --network "$name" -p 127.0.0.1::3010 \
        --cap-drop ALL --security-opt no-new-privileges --user 1000:1000 --memory 1g \
        --tmpfs /app/SparkyFitnessServer/uploads:uid=1000,gid=1000 --tmpfs /app/SparkyFitnessServer/backup:uid=1000,gid=1000 \
        --tmpfs /app/SparkyFitnessServer/temp_uploads:uid=1000,gid=1000 \
        -e "SPARKY_FITNESS_DB_HOST=$name-db" -e SPARKY_FITNESS_DB_PORT=5432 -e SPARKY_FITNESS_DB_NAME=sparkyfitness \
        -e SPARKY_FITNESS_DB_USER=postgres -e "SPARKY_FITNESS_DB_PASSWORD=$db_password" \
        -e SPARKY_FITNESS_APP_DB_USER=sparky_app -e "SPARKY_FITNESS_APP_DB_PASSWORD=$app_password" \
        -e "SPARKY_FITNESS_API_ENCRYPTION_KEY=$key" -e "BETTER_AUTH_SECRET=$auth_secret" \
        -e SPARKY_FITNESS_FRONTEND_URL=http://127.0.0.1:8080 "$1" >/dev/null
    url="http://$(docker port "$name-app" 3010/tcp | head -1)"
    for _ in $(seq 90); do
        curl -fsS --max-time 4 "$url/api/health" >/dev/null 2>&1 && return 0
        [ "$(docker inspect -f '{{.State.Running}}' "$name-app")" = true ] || break
        sleep 2
    done
    fail "l'application ne répond pas ($1)"
}
auth_secret=$(openssl rand -hex 32)
app_password=$(openssl rand -hex 16)
key=$(openssl rand -hex 32)
schema() { docker exec "$name-db" pg_dump -h /tmp -U postgres --schema-only --restrict-key=smoke sparkyfitness; }
migrations() { sql 'select count(*), max(name) from system.schema_migrations'; }
post() { curl -sS --max-time 15 -o "$work/body" -w '%{http_code}' -H 'Content-Type: application/json' -H 'Origin: http://127.0.0.1:8080' -d "$2" "$url/api/auth/$1"; }
login() { post sign-in/email "{\"email\":\"smoke@example.test\",\"password\":\"$1\"}"; }

start "$base"
code=$(post sign-up/email "{\"name\":\"Smoke\",\"email\":\"smoke@example.test\",\"password\":\"$user_password\"}")
[[ "$code" = 20[01] ]] || fail "création du compte d'essai : HTTP $code $(head -c 300 "$work/body")"
before=$(migrations)
schema >"$work/before.sql"

start "$image"
[ "$(docker exec "$name-app" sh -c 'tr "\0" " " </proc/$(pgrep -o node)/cmdline | cut -d" " -f1; id -u' | paste -sd' ')" = "node 1000" ] \
    || fail "processus Node absent ou mauvais utilisateur"
[ "$(migrations)" = "$before" ] || fail "migrations modifiées : $before -> $(migrations)"
schema | cmp -s - "$work/before.sql" || fail "schéma modifié"
pass migrations "$before, schéma identique"

code=$(login "$user_password"); [[ "$code" = 20[01] ]] || fail "connexion JSON : HTTP $code"
code=$(login wrong-password); [ "$code" = 401 ] || fail "mauvais mot de passe : HTTP $code au lieu de 401"
code=$(post sign-in/email '{"email":'); [ "$code" = 400 ] || fail "JSON invalide : HTTP $code au lieu de 400"
curl -fsS --max-time 4 "$url/api/health" >/dev/null || fail "l'application ne répond plus après les requêtes JSON"
pass requetes-json "200, 401, 400"

# 4. Retour arrière : l'image amont repart sur les mêmes données.
start "$base"
code=$(login "$user_password"); [[ "$code" = 20[01] ]] || fail "connexion après retour arrière : HTTP $code"
[ "$(migrations)" = "$before" ] || fail "migrations modifiées par le retour arrière"
pass retour-arriere
echo "SPARKYFITNESS_SMOKE=PASS"
