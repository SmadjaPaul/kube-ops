#!/usr/bin/env bash
# PLT-1088 : le contrôle des données du troisième essai Postmill suit le mot de passe courant de la copie
# et rend un verdict par cas (CONNECT_FAIL, EMPTY, INCOMPLETE, PASS). Une seule Application le branche.
#
# Le vrai script du Job est joué contre un PostgreSQL jetable (socket Unix, mot de passe exigé). Données
# et mots de passe fictifs, aucun accès cluster. La course du 25/12/2026 est rejouée : le contrôle
# démarre avec le mot de passe de la première copie, puis le Secret change. Journaux et tube pg_dump :
# orilue-restore-drill-logs-test.sh.
#
# Prérequis : binaires serveur PostgreSQL (PG_BINDIR, sinon pg_config, sinon /usr/lib/postgresql),
# kustomize et yq. Absents = FAIL, jamais un test sauté.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
target="$repo_root/k8s/optional/postmill-restore-verify"
export LC_ALL=C
fail() {
  echo "POSTMILL_RESTORE_VERIFY=FAIL $*" >&2
  exit 1
}

bindir="${PG_BINDIR:-}"
if [ -z "$bindir" ] && command -v pg_config >/dev/null 2>&1; then
  bindir="$(pg_config --bindir)"
fi
if [ ! -x "$bindir/initdb" ]; then
  bindir="$(find /usr/lib/postgresql -maxdepth 3 -name initdb 2>/dev/null | sort -V | tail -1)"
  bindir="${bindir%/initdb}"
fi
[ -x "$bindir/initdb" ] || fail "reason=postgresql_server_binaries_missing (PG_BINDIR)"
for cmd in kustomize yq; do command -v "$cmd" >/dev/null 2>&1 || fail "reason=${cmd}_missing"; done

# --- branché une seule fois : seule l'Application de contrôle référence le dossier (rendu et refresh).
users=$(grep -rlF "optional/postmill-restore-verify" "$repo_root/k8s" | grep -v "^$target/" | sed "s|^$repo_root/k8s/||" | sort)
[ "$users" = "applications/platform/postmill-restore-check/argocd-app.yaml
applications/platform/postmill-restore-check/kustomization.yaml" ] || fail "reason=verify_wiring $users"

# /tmp en dur : le chemin d'une socket Unix est limité à ~100 caractères.
work="$(mktemp -d /tmp/pmv.XXXXXX)"
# initdb refuse root : sous root, le serveur tourne en `nobody`.
as_pg=()
if [ "$(id -u)" = 0 ]; then
  as_pg=(setpriv --reuid=nobody --regid=nogroup --clear-groups)
  chmod 755 "$work"
fi
pg() { (cd "$work" && "${as_pg[@]+"${as_pg[@]}"}" "$bindir/$1" "${@:2}"); }
cleanup() {
  [ ! -d "$work/data" ] || pg pg_ctl -D "$work/data" -m immediate stop >/dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT

kustomize build "$target" >"$work/render.yaml"
job() { yq -r "select(.kind == \"Job\") | .spec.template.spec | $1" "$work/render.yaml"; }
# Le mot de passe vient du volume, jamais de l'environnement, et sans subPath (contenu figé).
[ "$(job '[.containers[].env[] | select(.valueFrom != null)] | length')" = 0 ] || fail "reason=password_in_environment"
[ "$(job '.volumes[] | select(.name == "superuser") | .secret | .secretName + " " + (.optional | tostring)')" = "postmill-restore-superuser true" ] ||
  fail "reason=secret_volume"
[ "$(job '.containers[0].volumeMounts[] | select(.name == "superuser") | .mountPath + " " + (.subPath // "none")')" = "/secret none" ] ||
  fail "reason=secret_mount"
# Le délai du script tient dans celui du Job : le verdict sort avant la coupure.
job '.containers[0].args[0]' >"$work/job.src.sh"
# Après une connexion tardive il reste 15 min pour lire, et 10 min de plus pour le démarrage du pod.
connect_s=$(sed -n 's/^ *deadline=$(( $(date +%s) + \([0-9]*\) ))$/\1/p' "$work/job.src.sh")
total_s=$(sed -n 's/^sleep \([0-9]*\) &$/\1/p' "$work/job.src.sh")
job_s=$(yq -r 'select(.kind == "Job") | .spec.activeDeadlineSeconds' "$work/render.yaml")
{ [ -n "$connect_s" ] && [ -n "$total_s" ] && [ $((connect_s + 900)) -le "$total_s" ] && [ $((total_s + 600)) -le "$job_s" ]; } ||
  fail "reason=cut_without_verdict connect_s=$connect_s total_s=$total_s job_s=$job_s"

# Même script, dossier du Secret local et délais courts.
sed -e "s|/secret/|$work/secret/|g" -e "s/+ $connect_s /+ \${WAIT_S:-3} /" -e 's/sleep 10$/sleep 1/' \
  -e 's/+ 600 ))$/+ ${RETRY_S:-60} ))/' \
  -e "s/^sleep $total_s &/sleep \${TOTAL_S:-120} \&/" \
  "$work/job.src.sh" >"$work/job.sh"
{ grep -qF "$work/secret/password" "$work/job.sh" && grep -qF 'WAIT_S' "$work/job.sh" && grep -qF 'RETRY_S' "$work/job.sh" && grep -qF 'TOTAL_S' "$work/job.sh" && grep -qE '^[[:space:]]*sleep 1$' "$work/job.sh"; } ||
  fail "reason=local_script"

mkdir -p "$work/data" "$work/sock" "$work/secret"
[ "${#as_pg[@]}" = 0 ] || chown nobody:nogroup "$work/data" "$work/sock"
start() {
  pg pg_ctl -D "$work/data" -w -l "$work/data/server.log" \
    -o "-k $work/sock -c listen_addresses= -c fsync=off" start >/dev/null
}
stop() { pg pg_ctl -D "$work/data" -m fast stop >/dev/null; }
pg initdb -D "$work/data" -U postgres -A trust --no-sync >/dev/null
start
"$bindir/psql" -X -q -v ON_ERROR_STOP=1 -h "$work/sock" -U postgres -d postgres \
  -c 'create role admin superuser login' -c "alter role postgres password 'fictif-copie-2'"
stop
# `admin` prépare les cas sans mot de passe ; `postgres` doit donner celui de la copie courante.
printf 'local all admin trust\nlocal all all scram-sha-256\n' >"$work/data/pg_hba.conf"
start
sql() { PGOPTIONS="-c client_min_messages=warning" "$bindir/psql" -X -q -v ON_ERROR_STOP=1 -h "$work/sock" -U admin -d postgres "$@"; }

secret() { # $1 mot de passe présenté au contrôle
  echo postgres >"$work/secret/username"
  echo "$1" >"$work/secret/password.new"
  mv "$work/secret/password.new" "$work/secret/password"
}
run() { # $1 script
  : >"$work/end"
  env -u PGUSER -u PGPASSWORD -u PGPASSFILE PATH="$bindir:$PATH" PGHOST="$work/sock" TERMINATION_LOG="$work/end" \
    bash -ec "$(cat "$1")" >"$work/out" 2>&1
}
expect() { # $1 cas, $2 verdict : message de fin et journal
  set -- "$1" "POSTMILL_RESTORE=$2"
  [ "$(tail -1 "$work/out")" = "$2" ] || fail "reason=$1 want=$2 got=$(tail -1 "$work/out")"
  grep -qF "$2 " "$work/end" || fail "reason=$1_termination_message"
  if grep -qE 'fictif|password (auth|supplied)|psql:' "$work/out" "$work/end"; then fail "reason=$1_message_leaked"; fi
}
refused() { # $1 cas, $2 verdict attendu en échec
  if run "$work/job.sh"; then fail "reason=$1_accepted"; fi
  expect "$1" "$2"
}
databases() { # copie complète, sauf ce que les cas retirent ensuite
  local db table
  for db in postmill_relu postmillinngest_relu postmill postmillinngest; do sql -c "drop database if exists $db"; done
  for db in postmill postmillinngest; do
    sql -c "do \$\$ begin if to_regrole('$db') is null then create role $db login; end if; end \$\$"
    sql -c "create database $db owner $db"
  done
  for table in User Organization File ApiKey; do
    sql -d postmill -c "set role postmill; create table \"$table\" (v int); insert into \"$table\" values (1)"
  done
  sql -d postmillinngest -c 'set role postmillinngest; create table runs (v int); insert into runs values (1), (2)'
}
race() { # $1 script : démarre avec l'ancien mot de passe, le Secret change 3 s plus tard
  local rc=0 pid
  databases
  secret fictif-copie-1
  WAIT_S=${2:-60} FROZEN=fictif-copie-1 run "$1" &
  pid=$!
  sleep 3
  kill -0 "$pid" 2>/dev/null || fail "reason=race_ended_before_the_new_secret $(tail -1 "$work/out")"
  secret fictif-copie-2
  wait "$pid" || rc=$?
  return "$rc"
}

# --- la course : le contrôle suit le nouveau mot de passe.
race "$work/job.sh" || fail "reason=race $(tail -1 "$work/out")"
expect race PASS
# Mutation : mot de passe figé au démarrage, comme une variable d'environnement. Même course, échec.
sed "s|PGPASSWORD=\$(cat $work/secret/password)|PGPASSWORD=\$FROZEN|" "$work/job.sh" >"$work/job.frozen.sh"
if cmp -s "$work/job.sh" "$work/job.frozen.sh"; then fail "reason=frozen_mutation_did_not_apply"; fi
if race "$work/job.frozen.sh" 8; then fail "reason=frozen_mutation_not_detected"; fi
expect frozen 'CONNECT_FAIL reason=password_refused'

# --- connexion impossible : une raison par cause, durée bornée.
secret fictif-autre
refused mot_de_passe 'CONNECT_FAIL reason=password_refused'
rm "$work/secret/password"
refused secret_absent 'CONNECT_FAIL reason=secret_missing'
secret fictif-copie-2
stop
refused serveur_absent 'CONNECT_FAIL reason=unreachable'
start

# --- copie remplacée en route : le contrôle repart de zéro, et le verdict ne porte que sur la nouvelle. La
# doublure `$2` s'arrête à son premier appel qui contient `$3` ; la base est alors changée par `$4` et relancée
# (instant de démarrage neuf), puis tout reprend.
paused() { # $1 cas, $2 commande, $3 motif, $4 changement, $5 script ; laisse le contrôle en arrière-plan ($pid)
  local shim="$work/shim-$1"
  databases
  mkdir "$shim"
  cat >"$shim/$2" <<SHIM
#!/usr/bin/env bash
if [ ! -e "$shim/go" ] && [[ "\$*" == *"$3"* ]]; then
  : >"$shim/paused"
  for _ in \$(seq 150); do [ ! -e "$shim/go" ] || break; sleep 0.2; done
fi
exec "$bindir/$2" "\$@"
SHIM
  chmod +x "$shim/$2"
  sed "1i PATH=$shim:\$PATH" "$5" >"$work/job.replaced.sh"
  WAIT_S=${PAUSE_WAIT_S:-60} run "$work/job.replaced.sh" &
  pid=$!
  for _ in $(seq 150); do [ ! -e "$shim/paused" ] || break; sleep 0.2; done
  [ -e "$shim/paused" ] || fail "reason=$1_never_paused"
  "$4"
}
resume() { # $1 cas
  stop
  start
  : >"$work/shim-$1/go"
}
restarted() { # $1 cas : une reprise, et aucun nombre d'avant elle dans le message de fin
  grep -qx 'POSTMILL_RESTORE_RESTART reason=copy_replaced' "$work/out" || fail "reason=$1_no_restart"
  [ "$(grep -o 'postmill_rows=' "$work/end" | wc -l | tr -d ' ')" -le 1 ] || fail "reason=$1_mixed_report"
}
replaced() { # $1 cas, $2 commande, $3 motif, $4 changement, $5 verdict sur la nouvelle copie
  paused "$1" "$2" "$3" "$4" "$work/job.sh"
  resume "$1"
  local rc=0
  wait "$pid" || rc=$?
  if [ "$5" = PASS ]; then [ "$rc" = 0 ] || fail "reason=$1 $(tail -1 "$work/out")"; else [ "$rc" != 0 ] || fail "reason=$1_accepted"; fi
  expect "$1" "$5"
  restarted "$1"
}
lose_database() { sql -c 'drop database postmillinngest'; }
lose_user() { sql -d postmill -c 'truncate "User"'; }
more_rows() { sql -d postmill -c 'insert into "File" values (2), (3)'; }
replaced remplacee_avant_les_bases psql 'from pg_database where' lose_database 'INCOMPLETE reason=database_missing'
replaced remplacee_comptes psql query_to_xml lose_user 'INCOMPLETE reason=key_table_empty'
# La copie change après les comptes de `postmill` : le second contrôle refait tout, avec les nouveaux nombres.
replaced remplacee_entre_les_bases psql 'create database postmillinngest_relu' more_rows PASS
grep -q 'postmill_rows=6 ' "$work/end" || fail "reason=restart_counts_not_redone"
replaced remplacee_pendant_le_dump pg_dump -Fc more_rows PASS
grep -q 'postmill_rows=6 ' "$work/end" || fail "reason=restart_counts_not_redone"

# Témoin négatif : sans la comparaison de copie, le même changement donne un PASS sur les anciens nombres.
sed '/|| restart copy_replaced$/d' "$work/job.sh" >"$work/job.mixed.sh"
if cmp -s "$work/job.sh" "$work/job.mixed.sh"; then fail "reason=mixed_mutation_did_not_apply"; fi
paused melange psql 'create database postmillinngest_relu' more_rows "$work/job.mixed.sh"
resume melange
wait "$pid" || fail "reason=mixed_witness $(tail -1 "$work/out")"
{ grep -q 'postmill_rows=4 ' "$work/end" && ! grep -q POSTMILL_RESTORE_RESTART "$work/out"; } ||
  fail "reason=mixed_mutation_not_detected"

# Témoin négatif : sans la suppression des `_relu`, la reprise sur la même copie échoue.
sed '/drop database if exists \${db}_relu/d;s/^\( *\)for db in postmill postmillinngest; do$/&\n\1  :/' "$work/job.sh" >"$work/job.nodrop.sh"
if cmp -s "$work/job.sh" "$work/job.nodrop.sh"; then fail "reason=nodrop_mutation_did_not_apply"; fi
paused sans_drop psql 'create database postmillinngest_relu' more_rows "$work/job.nodrop.sh"
resume sans_drop
if wait "$pid"; then fail "reason=nodrop_mutation_not_detected"; fi
expect sans_drop 'FAIL reason=create_database_postmill'

# Copie qui ne revient pas : la connexion perdue reste le verdict.
# Délais courts et distincts du délai total (120 s) : la reprise abandonne avant lui, même sur une machine lente.
PAUSE_WAIT_S=20 RETRY_S=5 paused perdue psql query_to_xml more_rows "$work/job.sh"
stop
: >"$work/shim-perdue/go"
if wait "$pid"; then fail "reason=perdue_accepted"; fi
start
grep -qx 'POSTMILL_RESTORE_RESTART reason=lost_unreachable' "$work/out" || fail "reason=perdue_no_restart"
expect perdue 'CONNECT_FAIL reason=lost_unreachable'

# --- délai total : un dump bloqué laisse un verdict, au journal et dans le message de fin.
databases
mkdir "$work/shim-lent"
printf '#!/usr/bin/env bash\nexec sleep 20\n' >"$work/shim-lent/pg_dump"
chmod +x "$work/shim-lent/pg_dump"
sed "1i PATH=$work/shim-lent:\$PATH" "$work/job.sh" >"$work/job.slow.sh"
SECONDS=0
if TOTAL_S=4 run "$work/job.slow.sh"; then fail "reason=dump_bloque_accepted"; fi
[ "$SECONDS" -lt 15 ] || fail "reason=dump_bloque_not_cut after=$SECONDS"
expect dump_bloque 'FAIL reason=timeout'

# --- base vide.
databases
for table in User Organization File ApiKey; do sql -d postmill -c "truncate \"$table\""; done
refused aucune_ligne 'EMPTY reason=no_row_postmill'
databases
sql -d postmillinngest -c 'drop table runs'
refused aucune_table 'EMPTY reason=no_table_postmillinngest'

# --- données incomplètes.
databases
sql -c 'drop database postmillinngest'
refused base_absente 'INCOMPLETE reason=database_missing'
databases
sql -d postmill -c 'drop table "ApiKey"'
refused table_absente 'INCOMPLETE reason=key_table_missing'
databases
sql -d postmill -c 'truncate "User"'
refused table_vide 'INCOMPLETE reason=key_table_empty'
# Une ligne perdue à la relecture : la doublure la retire après pg_restore.
databases
sed "1i PATH=$work/shim2:\$PATH" "$work/job.sh" >"$work/job.lost.sh"
mkdir "$work/shim2"
cat >"$work/shim2/pg_restore" <<SHIM
#!/usr/bin/env bash
"$bindir/pg_restore" "\$@" || exit
"$bindir/psql" -X -q -h "$work/sock" -U admin -d postmill_relu -c 'delete from "File"'
SHIM
chmod +x "$work/shim2/pg_restore"
if run "$work/job.lost.sh"; then fail "reason=ligne_perdue_accepted"; fi
expect ligne_perdue 'INCOMPLETE reason=counts_differ_postmill'

# --- nominal.
databases
run "$work/job.sh" || fail "reason=nominal $(tail -1 "$work/out")"
expect nominal PASS
{ grep -qx 'postmill_rows=4' "$work/out" && grep -qx 'postmillinngest_rows=2' "$work/out"; } || fail "reason=nominal_counts"

echo "POSTMILL_RESTORE_VERIFY=PASS"
