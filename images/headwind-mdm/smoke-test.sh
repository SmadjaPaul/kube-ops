#!/usr/bin/env bash
# PRD-196 : démarre l'image construite, avec une base vide et les contraintes du Deployment, puis
# vérifie que les valeurs par défaut de l'amont sont remplacées. Usage : smoke-test.sh <image>.
# Valeurs jetables, tirées à chaque essai. Lancé par la CI, jamais contre un serveur réel.
set -euo pipefail

image=${1:?usage: smoke-test.sh <image>}
postgres=postgres:18-alpine@sha256:160c9d77c84f677c94b26bd4756374f9e5a482a2d225b727776e4d8ad864bf58
name="hmdm-smoke-$$"
db_password=$(openssl rand -hex 16)
admin_password=$(openssl rand -hex 16)
cookies=$(mktemp)

cleanup() {
    rc=$?
    [ "$rc" = 0 ] || docker logs --tail 150 "$name-app" || true
    docker rm -f "$name-app" "$name-db" >/dev/null 2>&1 || true
    docker network rm "$name" >/dev/null 2>&1 || true
    rm -f "$cookies"
}
trap cleanup EXIT
fail() { echo "HEADWIND_SMOKE=FAIL $1" >&2; exit 1; }

docker network create "$name" >/dev/null
docker run -d --name "$name-db" --network "$name" -e POSTGRES_USER=headwind \
    -e POSTGRES_DB=headwind -e "POSTGRES_PASSWORD=$db_password" "$postgres" >/dev/null
for _ in $(seq 60); do
    docker exec "$name-db" pg_isready -q -h 127.0.0.1 -U headwind && break
    sleep 2
done

tmpfs=()
for dir in /tmp /var/lib/headwind /usr/local/tomcat/conf/Catalina/localhost \
    /usr/local/tomcat/work /usr/local/tomcat/temp /usr/local/tomcat/logs; do
    tmpfs+=(--tmpfs "$dir:uid=1000,gid=1000")
done
docker run -d --name "$name-app" --network "$name" -p 127.0.0.1:18080:8080 \
    --read-only --cap-drop ALL --security-opt no-new-privileges --user 1000:1000 "${tmpfs[@]}" \
    -e "PGHOST=$name-db" -e PGDATABASE=headwind -e PGUSER=headwind -e "PGPASSWORD=$db_password" \
    -e PGSSLMODE=disable -e BASE_URL=https://mdm.example.test \
    -e "HEADWIND_ADMIN_PASSWORD=$admin_password" "$image" >/dev/null

wait_ready() {
    for _ in $(seq 60); do
        docker exec "$name-app" /opt/hmdm/ready.sh >/dev/null 2>&1 && return 0
        sleep 5
    done
    fail "le serveur n'est pas prêt ou accepte encore admin/admin"
}
md5_upper() { printf '%s' "$1" | md5sum | cut -c1-32 | tr 'a-f' 'A-F'; }
login() {
    sleep 2 # l'amont refuse tout essai dans la seconde qui suit un échec
    curl -sS --max-time 15 -c "$cookies" -H 'Content-Type: application/json' \
        -d "{\"login\":\"admin\",\"password\":\"$(md5_upper "$1")\"}" \
        http://127.0.0.1:18080/rest/public/auth/login
}
sql() { docker exec "$name-db" psql -U headwind -d headwind -tAc "$1"; }
expect() { [ "$(sql "$1")" = "$2" ] || fail "$3"; }

wait_ready
[[ $(login admin) == *'"status":"ERROR"'* ]] || fail 'admin/admin accepté'
[[ $(login "$admin_password") == *'"status":"OK"'* ]] || fail 'mot de passe configuré refusé'
push=$(curl -sS --max-time 15 -b "$cookies" -H 'Content-Type: application/json' \
    -d '{"messageType":"reboot","broadcast":true}' http://127.0.0.1:18080/rest/private/push)
[[ $push == *'error.permission.denied'* ]] || fail "commande à distance non refusée : $push"

expect "SELECT count(*) FROM users" 1 'comptes inattendus'
expect "SELECT count(*) FROM configurations WHERE apppermissions <> 'ASKALL' OR NOT rundefaultlauncher" 0 'configuration permissive'
expect "SELECT count(*) FROM configurations WHERE password = '12345678'" 0 'mot de passe appareil amont conservé'
for key in $(sql 'SELECT qrcodekey FROM configurations'); do
    ! docker exec "$name-app" grep -qF "$key" /opt/hmdm/hmdm_init.en.sql || fail 'clé QR amont conservée'
done
expect "SELECT bool_or(createnewdevices) FROM settings" f 'création automatique active'
names=$(docker exec "$name-app" sh -c 'tr "\0" "\n" </proc/1/environ | cut -d= -f1')
grep -qx PGHOST <<<"$names" || fail 'environnement de Tomcat illisible'
! grep -qxE 'HEADWIND_ADMIN_PASSWORD|PGPASSWORD' <<<"$names" || fail 'un secret reste dans Tomcat'
docker exec "$name-app" test ! -e /tmp/init.sql || fail 'init.sql non supprimé'

# Redémarrage sur une base déjà initialisée : le script n'est pas rejoué.
docker restart "$name-app" >/dev/null
wait_ready
[[ $(login "$admin_password") == *'"status":"OK"'* ]] || fail 'mot de passe perdu au redémarrage'
echo 'HEADWIND_SMOKE=PASS'
