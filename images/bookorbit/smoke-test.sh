#!/usr/bin/env bash
# Vérifie l'image dérivée contre son image de base, avec une base PostgreSQL jetable et les
# contraintes du Deployment (UID 2501, racine en lecture seule, aucune capability) :
# base -> dérivée -> base, sur les mêmes données. Usage : smoke-test.sh <image>.
# Valeurs jetables, tirées à chaque essai. Lancé par la CI, jamais contre un serveur réel.
set -euo pipefail

image=${1:?usage: smoke-test.sh <image>}
dir=$(cd "$(dirname "$0")" && pwd)
base=$(awk '$1 == "FROM" {print $2; exit}' "$dir/Dockerfile")
want=$(awk -F= '$1 == "ENV NODE_VERSION" {print $2}' "$dir/Dockerfile")
postgres=ghcr.io/cloudnative-pg/postgresql:18.4-standard-trixie@sha256:ebf3919504d7523a63e8e2fee9b051211de714644b36469275558c624afd50ec
name="bookorbit-smoke-$$"
db_password=$(openssl rand -hex 16)
setup_token=$(openssl rand -hex 32)
user_password="Aa1-$(openssl rand -hex 16)"
work=$(mktemp -d)

cleanup() {
    rc=$?
    if [ "$rc" != 0 ] && docker inspect "$name-app" >/dev/null 2>&1; then
        docker logs --tail 80 "$name-app" >&2 || true
    fi
    docker rm -f "$name-app" "$name-db" >/dev/null 2>&1 || true
    docker volume rm "$name" >/dev/null 2>&1 || true
    docker network rm "$name" >/dev/null 2>&1 || true
    rm -rf "$work"
}
trap cleanup EXIT
fail() { echo "BOOKORBIT_SMOKE=FAIL $1" >&2; exit 1; }
pass() { echo "CHECK $1 PASS${2:+ $2}"; }
in_image() { docker run --rm --network none --read-only --cap-drop ALL --user 2501:2501 --entrypoint sh "$@"; }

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

# 2. Chaque module natif se charge, sans root.
modules=$(in_image "$image" -c 'find / -xdev -name "*.node" -type f 2>/dev/null || true')
[ -n "$modules" ] || fail "aucun module natif trouvé"
while IFS= read -r module; do
    # shellcheck disable=SC2016 # $1 est lu par le shell de l'image.
    in_image "$image" -c 'node -e "process.dlopen({exports: {}}, process.argv[1])" "$1"' sh "$module" \
        || fail "module natif illisible : $module"
    pass module-natif "${module##*/}"
done <<<"$modules"

# 3. Démarrage réel.
docker network create "$name" >/dev/null
docker volume create "$name" >/dev/null
docker run --rm --user 0 --network none -v "$name:/appdata" --entrypoint chown "$base" 2501:2501 /appdata
docker run -d --name "$name-db" --network "$name" --entrypoint bash -e "PW=$db_password" "$postgres" -c '
    set -e
    export PGDATA=/tmp/pgdata
    initdb -U postgres --auth-host=scram-sha-256 --pwfile=<(printf %s "$PW") >/dev/null
    echo "host all all all scram-sha-256" >>"$PGDATA/pg_hba.conf"
    exec postgres -c listen_addresses="*" -c unix_socket_directories=/tmp' >/dev/null
sql() { docker exec "$name-db" psql -h /tmp -U postgres -d "${2:-bookorbit}" -tAc "$1"; }
for _ in $(seq 60); do sql 'select 1' postgres >/dev/null 2>&1 && break; sleep 1; done
sql 'CREATE DATABASE bookorbit' postgres >/dev/null

start() { # <image>
    docker rm -f "$name-app" >/dev/null 2>&1 || true
    docker run -d --name "$name-app" --network "$name" -p 127.0.0.1::3000 \
        --read-only --cap-drop ALL --security-opt no-new-privileges --user 2501:2501 --memory 1g \
        --tmpfs /tmp --tmpfs /data:uid=2501,gid=2501 -v "$name:/appdata" \
        -e PUID=2501 -e PGID=2501 -e BOOKORBIT_FIX_PERMISSIONS=false \
        -e APP_DATA_PATH=/appdata -e BOOK_DOCK_PATH=/data/book-dock -e LIBRARY_BROWSE_ROOT=/data \
        -e APP_URL=http://127.0.0.1 -e CLIENT_URL=http://127.0.0.1 \
        -e "POSTGRES_HOST=$name-db" -e POSTGRES_USER=postgres -e "POSTGRES_PASSWORD=$db_password" -e POSTGRES_DB=bookorbit \
        -e "JWT_SECRET=$jwt" -e "SETUP_BOOTSTRAP_TOKEN=$setup_token" \
        -e "PODCAST_ENCRYPTION_KEY=$key" -e "BOOK_REQUEST_ENCRYPTION_KEY=$key" -e "AI_ENCRYPTION_KEY=$key" "$1" >/dev/null
    url="http://$(docker port "$name-app" 3000/tcp | head -1)"
    for _ in $(seq 90); do
        curl -fsS --max-time 4 "$url/api/v1/health" >/dev/null 2>&1 && return 0
        [ "$(docker inspect -f '{{.State.Running}}' "$name-app")" = true ] || break
        sleep 2
    done
    fail "l'application ne répond pas ($1)"
}
jwt=$(openssl rand -hex 32)
key=$(openssl rand -hex 32)
schema() { docker exec "$name-db" pg_dump -h /tmp -U postgres --schema-only --restrict-key=smoke bookorbit; }
migrations() { sql 'select count(*), max(created_at) from drizzle.__drizzle_migrations'; }
post() { curl -sS --max-time 15 -o "$work/body" -w '%{http_code}' -H 'Content-Type: application/json' -H "X-Setup-Token: $setup_token" -d "$2" "$url/api/v1/auth/$1"; }
login() { post login "{\"username\":\"smoke\",\"password\":\"$1\"}"; }

start "$base"
code=$(post setup "{\"username\":\"smoke\",\"name\":\"Smoke\",\"email\":\"smoke@example.test\",\"password\":\"$user_password\"}")
[[ "$code" = 20[01] ]] || fail "création du compte d'essai : HTTP $code $(head -c 300 "$work/body")"
before=$(migrations)
schema >"$work/before.sql"

start "$image"
[ "$(docker exec "$name-app" sh -c 'tr "\0" " " </proc/$(pgrep -o node)/cmdline | cut -d" " -f1; id -u' | paste -sd' ')" = "node 2501" ] \
    || fail "processus Node absent ou mauvais utilisateur"
[ "$(migrations)" = "$before" ] || fail "migrations modifiées : $before -> $(migrations)"
schema | cmp -s - "$work/before.sql" || fail "schéma modifié"
pass migrations "$before, schéma identique"

curl -fsS --max-time 15 -H 'Accept: text/html' -o "$work/login.html" "$url/login"
grep -qi '<div id=' "$work/login.html" || fail "page de connexion absente"
pass page-connexion
code=$(login "$user_password"); [[ "$code" = 20[01] ]] || fail "connexion JSON : HTTP $code"
code=$(login wrong-password); [ "$code" = 401 ] || fail "mauvais mot de passe : HTTP $code au lieu de 401"
code=$(post login '{"username":'); [ "$code" = 400 ] || fail "JSON invalide : HTTP $code au lieu de 400"
curl -fsS --max-time 4 "$url/api/v1/health" >/dev/null || fail "l'application ne répond plus après les requêtes JSON"
pass requetes-json "200, 401, 400"

# 4. Retour arrière : l'image amont repart sur les mêmes données.
start "$base"
code=$(login "$user_password"); [[ "$code" = 20[01] ]] || fail "connexion après retour arrière : HTTP $code"
[ "$(migrations)" = "$before" ] || fail "migrations modifiées par le retour arrière"
pass retour-arriere
echo "BOOKORBIT_SMOKE=PASS"
