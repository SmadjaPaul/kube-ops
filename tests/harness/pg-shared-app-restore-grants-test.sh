#!/usr/bin/env bash
# PLT-1005 : la restauration par dump vers un serveur neuf garde les données et les droits quand
# le dump cite un rôle (orilue_src_miniflux) absent de ce serveur.
#
# Le test joue le vrai script scripts/pg-shared-app-restore-proof.sh --mode dump --execute. Un faux
# cluster remplace kubectl : le Cluster devient un PostgreSQL jetable (initdb, socket Unix, aucun
# port), chaque Job exécute son corps contre ces serveurs. Données fictives, aucun accès cluster.
#
# Prérequis : binaires serveur PostgreSQL (PG_BINDIR, sinon pg_config, sinon /usr/lib/postgresql),
# jq, yq et l'extension postgres_fdw (contrib). Absents = FAIL, jamais un test sauté.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
fail() {
  echo "PG_SHARED_RESTORE_GRANTS=FAIL $*" >&2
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
command -v jq >/dev/null 2>&1 || fail "reason=jq_missing"
command -v yq >/dev/null 2>&1 || fail "reason=yq_missing"

# Les témoins négatifs comparent les messages de PostgreSQL : un poste en français les traduit.
unset LC_ALL
export LC_MESSAGES=C

# /tmp en dur : le chemin d'une socket Unix est limité à ~100 caractères.
work="$(mktemp -d /tmp/pgr.XXXXXX)"
# initdb refuse root : sous root, les serveurs tournent en `nobody`.
as_pg=()
if [ "$(id -u)" = 0 ]; then
  as_pg=(setpriv --reuid=nobody --regid=nogroup --clear-groups)
  chmod 755 "$work"
fi
export REAL_BINDIR="$bindir" WORK_ROOT="$work" AS_PG="${as_pg[*]:-}"

stop_servers() {
  local data
  for data in "$work"/*/data "$work"/*/restore/data; do
    [ -d "$data" ] || continue
    # shellcheck disable=SC2086  # AS_PG est une liste de mots
    $AS_PG "$REAL_BINDIR/pg_ctl" -D "$data" -m immediate stop >/dev/null 2>&1 || true
  done
}
trap 'stop_servers; rm -rf "$work"' EXIT
trap 'exit 130' INT TERM

# start_server <répertoire> : PostgreSQL jetable, superutilisateur `postgres`, socket seule.
cat >"$work/start-server.sh" <<'EOF'
set -euo pipefail
dir="$1"
mkdir -p "$dir/sock" "$dir/data"
[ -z "$AS_PG" ] || chown -R nobody:nogroup "$dir"
cd "$dir"
$AS_PG "$REAL_BINDIR/initdb" -D "$dir/data" -U postgres -A trust --no-sync >"$dir/initdb.log"
$AS_PG "$REAL_BINDIR/pg_ctl" -D "$dir/data" -w -l "$dir/data/server.log" \
  -o "-k $dir/sock -c listen_addresses= -c fsync=off" start >/dev/null
EOF

# Faux cluster : `get`/`logs` pour kubectl-ro, `apply`/`delete` pour le binaire d'écriture.
cat >"$work/kube.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
state="$WORK_ROOT/$CASE"
su_psql() { "$REAL_BINDIR/psql" -X -q -v ON_ERROR_STOP=1 -h "$state/restore/sock" -U postgres "$@"; }
case "$1" in
  get)
    case "$2" in
      --raw) echo '{}' ;;
      job/*)
        rc=$(cat "$state/${2#job/}.rc")
        if [ "$rc" = 0 ]; then echo '{"status":{"succeeded":1}}'; else echo '{"status":{"failed":1}}'; fi
        ;;
      cluster.*) echo '{"status":{"conditions":[{"type":"Ready","status":"True"}]}}' ;;
      pvc) ;;
      *) exit 1 ;;
    esac
    ;;
  logs) cat "$state/${2#job/}.log" ;;
  delete) ;;
  apply)
    manifest="$3"
    if [ "$(yq -r .kind "$manifest")" = Cluster ]; then
      cp "$manifest" "$state/cluster.yaml"
      bash "$WORK_ROOT/start-server.sh" "$state/restore"
      # Ordre CNPG : initdb, postInitSQL (superutilisateur), puis rôle propriétaire et base.
      if [ "$DROP_POST_INIT" = 0 ]; then
        yq -r '.spec.bootstrap.initdb.postInitSQL // [] | .[]' "$manifest" |
          while IFS= read -r sql; do su_psql -c "$sql"; done
      fi
      owner=$(yq -r .spec.bootstrap.initdb.owner "$manifest")
      db=$(yq -r .spec.bootstrap.initdb.database "$manifest")
      su_psql -c "create role \"$owner\" login"
      su_psql -c "create database \"$db\" owner \"$owner\""
      # postInitApplicationSQL : superutilisateur, dans la base applicative.
      if [ "$DROP_POST_INIT" = 0 ]; then
        yq -r '.spec.bootstrap.initdb.postInitApplicationSQL // [] | .[]' "$manifest" |
          while IFS= read -r sql; do su_psql -d "$db" -c "$sql"; done
      fi
    else
      name=$(yq -r .metadata.name "$manifest")
      # Les noms de Service deviennent les sockets des deux serveurs.
      map() { sed -e "s#pg-shared-rw\.src\.svc#$WORK_ROOT/source/sock#g" -e "s#pg-shared-restore-t1-rw\.drill-drill\.svc#$state/restore/sock#g"; }
      body=$(yq -r '.spec.template.spec.containers[0].args[0]' "$manifest" | map)
      host=$(yq -r '.spec.template.spec.containers[0].env[] | select(.name == "PGHOST") | .value' "$manifest" | map)
      user=$(yq -r '.spec.template.spec.containers[0].env[] | select(.name == "PGUSER") | .value' "$manifest")
      rc=0
      PATH="$REAL_BINDIR:$PATH" PGHOST="$host" PGUSER="$user" PGPASSWORD=unused DST_PASSWORD=unused \
        bash -ec "$body" >"$state/$name.log" 2>&1 || rc=$?
      echo "$rc" >"$state/$name.rc"
    fi
    ;;
  *) exit 1 ;;
esac
EOF
chmod 755 "$work/kube.sh"

# --- source fictive : les droits de orilue-database.yaml, plus un second rôle lecteur
bash "$work/start-server.sh" "$work/source"
src() { "$bindir/psql" -X -q -v ON_ERROR_STOP=1 -h "$work/source/sock" "$@"; }
src -U postgres -c 'create role miniflux login' \
  -c 'create role orilue_src_miniflux nologin' -c 'create role rapport_lecture nologin' \
  -c 'create role politique_seule nologin' \
  -c 'create database miniflux owner miniflux' -c 'create database temoin owner miniflux'
src -U miniflux -d miniflux <<'SQL'
create table entries (id bigint primary key, feed_id bigint, published_at timestamptz, title text, url text, content text);
insert into entries select n, 1, now(), 'titre fictif ' || n, 'https://example.invalid/' || n, 'corps fictif'
  from generate_series(1, 3) n;
create table feeds (id bigint primary key);
grant usage on schema public to orilue_src_miniflux;
grant select (id, feed_id, published_at, title, url) on table entries to orilue_src_miniflux;
grant select on table feeds to rapport_lecture;
-- politique_seule n'a aucun GRANT : seule la politique RLS la cite.
alter table feeds enable row level security;
create policy lecture_fictive on feeds for select to politique_seule using (true);
SQL

# PLT-1018 : base du rôle orilue comme en production, extension et USAGE posés en superutilisateur.
src -U postgres -c 'create role orilue login' \
  -c 'create database orilue owner orilue' -c 'create database temoin_orilue owner orilue'
src -U postgres -d orilue -c 'create extension postgres_fdw' \
  -c 'grant usage on foreign data wrapper postgres_fdw to orilue'
src -U orilue -d orilue <<'SQL'
create server miniflux foreign data wrapper postgres_fdw options (host 'exemple.invalid', dbname 'miniflux');
create table articles (id bigint primary key, titre text);
comment on table articles is 'commentaire fictif';
insert into articles select n, 'article fictif ' || n from generate_series(1, 3) n;
SQL

# run_case <nom> <1 = ignorer postInit*SQL> [<base> <témoin>] : joue le drill, sortie dans
# $work/<nom>/out. Le rôle de connexion porte le nom de la base.
run_case() {
  local app="${3:-miniflux}" other="${4:-temoin}"
  mkdir -p "$work/$1"
  CASE="$1" DROP_POST_INIT="$2" \
    PG_PROOF_RO_BIN="$work/kube.sh" PG_PROOF_WRITE_BIN="$work/kube.sh" \
    PG_PROOF_IMAGE="postgres@sha256:0000" PG_PROOF_DB_SECRET=fictif PG_PROOF_DB_USER="$app" \
    bash "$repo_root/scripts/pg-shared-app-restore-proof.sh" --mode dump --app "$app" \
    --other-db "$other" --source-namespace src --namespace drill-drill --id t1 \
    --execute --confirm I-APPROVE-PG-SHARED-APP-RESTORE-DRILL >"$work/$1/out" 2>&1
}

# --- témoin négatif : sans les rôles, le même dump échoue (le test sait voir le défaut)
if run_case sans-roles 1; then fail "reason=negative_control_passed"; fi
grep -qF 'role "orilue_src_miniflux" does not exist' "$work/sans-roles/pg-proof-dump-t1.log" ||
  fail "reason=negative_control_wrong_error"
# Arrête seulement le serveur restauré de ce cas ; la source sert au cas nominal.
# shellcheck disable=SC2086  # AS_PG est une liste de mots
$AS_PG "$bindir/pg_ctl" -D "$work/sans-roles/restore/data" -m immediate stop >/dev/null

# --- cas nominal
run_case nominal 0 || {
  cat "$work/nominal/out" "$work/nominal/"*.log >&2
  fail "reason=drill_failed"
}
grep -q '^STATUS=PASS ' "$work/nominal/out" || fail "reason=status_not_pass"

dst() { "$bindir/psql" -X -At -v ON_ERROR_STOP=1 -h "$work/nominal/restore/sock" -U postgres -d miniflux -c "$1"; }
# eq <libellé> <SQL> <attendu>
eq() {
  local got
  got="$(dst "$2")"
  [ "$got" = "$3" ] || fail "reason=$1 got=$got want=$3"
}
eq data "select string_agg(id || ':' || title, ',' order by id) from entries" \
  "1:titre fictif 1,2:titre fictif 2,3:titre fictif 3"
eq roles_nologin "select string_agg(rolname || ':' || rolcanlogin::text, ',' order by rolname) from pg_roles where rolname in ('orilue_src_miniflux','politique_seule','rapport_lecture')" \
  "orilue_src_miniflux:false,politique_seule:false,rapport_lecture:false"
eq schema_usage "select count(*) from pg_namespace n, aclexplode(n.nspacl) a where n.nspname = 'public' and a.grantee = 'orilue_src_miniflux'::regrole and a.privilege_type = 'USAGE'" 1
eq columns "select string_agg(attname, ',' order by attname) from pg_attribute where attrelid = 'entries'::regclass and attnum > 0 and has_column_privilege('orilue_src_miniflux', attrelid, attnum, 'select')" \
  "feed_id,id,published_at,title,url"
eq no_table_select "select has_table_privilege('orilue_src_miniflux', 'entries', 'select') or has_table_privilege('orilue_src_miniflux', 'feeds', 'select')" f
eq second_role "select has_table_privilege('rapport_lecture', 'feeds', 'select')" t

eq rls_policy "select array_to_string(roles, ',') from pg_policies where tablename = 'feeds' and policyname = 'lecture_fictive'" politique_seule

# --- orilue (PLT-1018), témoin négatif : cible neuve sans l'extension. --no-comments ne masque
# pas cette erreur de pg_restore.
if run_case orilue-cible-neuve 1 orilue temoin_orilue; then fail "reason=orilue_negative_control_passed"; fi
grep -qF 'permission denied to create extension "postgres_fdw"' "$work/orilue-cible-neuve/pg-proof-dump-t1.log" ||
  fail "reason=orilue_negative_control_wrong_error"

# --- orilue : le dump rejoue GRANT USAGE sur le FDW, sous un rôle qui n'en est pas propriétaire.
# PostgreSQL n'en fait pas une erreur quand ce rôle a déjà le droit (posé par postInitApplicationSQL) :
# le cas nominal ci-dessous le prouve, code 0 et aucune ligne « error: ». Sans cette ligne dans le
# dump, il ne prouverait rien.
"$bindir/pg_dump" -Fc -h "$work/source/sock" -U orilue -d orilue | "$bindir/pg_restore" -f - >"$work/orilue.sql"
grep -qE '^GRANT .* ON FOREIGN DATA WRAPPER postgres_fdw TO orilue;' "$work/orilue.sql" ||
  fail "reason=orilue_dump_without_fdw_grant"

# --- orilue, cas nominal : COMMENT ON EXTENSION ne fait plus sortir pg_restore en code 1
run_case orilue 0 orilue temoin_orilue || {
  cat "$work/orilue/out" "$work/orilue/"*.log >&2
  fail "reason=orilue_drill_failed"
}
grep -q '^STATUS=PASS ' "$work/orilue/out" || fail "reason=orilue_status_not_pass"
if grep -q 'error:' "$work/orilue/pg-proof-dump-t1.log"; then fail "reason=orilue_restore_error"; fi
dst() { "$bindir/psql" -X -At -v ON_ERROR_STOP=1 -h "$work/orilue/restore/sock" -U postgres -d orilue -c "$1"; }
eq orilue_data "select string_agg(id || ':' || titre, ',' order by id) from articles" \
  "1:article fictif 1,2:article fictif 2,3:article fictif 3"
eq orilue_server "select srvname || ':' || srvowner::regrole from pg_foreign_server" miniflux:orilue
eq orilue_fdw_usage "select has_foreign_data_wrapper_privilege('orilue', 'postgres_fdw', 'usage')" t
# Limite documentée dans le runbook : les commentaires SQL ne sont pas restaurés.
eq orilue_no_comment "select obj_description('articles'::regclass, 'pg_class') is null" t

# --- orilue à deux propriétaires (PLT-1179) : la restauration manuelle du runbook garde propriétaires,
# droits et RLS ; l'ancienne commande, avec --no-owner --role, change le propriétaire.
src -U postgres -c 'create role orilue_owner nologin' -c 'create role orilue_runtime nologin'
src -U postgres -d orilue <<'SQL'
create schema orilue authorization orilue_owner;
set role orilue_owner;
create table orilue.private_record (id int primary key);
insert into orilue.private_record values (1), (2);
alter table orilue.private_record enable row level security;
alter table orilue.private_record force row level security;
grant usage on schema orilue to orilue_runtime;
grant select on orilue.private_record to orilue_runtime;
SQL
"$bindir/pg_dump" -Fc -h "$work/source/sock" -U postgres -d orilue -f "$work/orilue-superuser.dump"
target="$work/orilue/restore/sock"
"$bindir/psql" -X -q -v ON_ERROR_STOP=1 -h "$target" -U postgres -c 'create role orilue_owner nologin' \
  -c 'create role orilue_runtime nologin' -c 'create database ancienne owner orilue' -c 'create database neuve owner orilue'
"$bindir/pg_restore" --no-owner --no-comments --role=orilue -h "$target" -U postgres -d ancienne \
  "$work/orilue-superuser.dump" >/dev/null 2>&1 || true
"$bindir/pg_restore" --exit-on-error -h "$target" -U postgres -d neuve "$work/orilue-superuser.dump" ||
  fail "reason=orilue_two_owners_restore"
dst() { "$bindir/psql" -X -At -v ON_ERROR_STOP=1 -h "$target" -U postgres -d "$dst_db" -c "$1"; }
owner="select relowner::regrole from pg_class where oid = 'orilue.private_record'::regclass"
dst_db=ancienne
eq orilue_old_command_changes_owner "$owner" orilue
dst_db=neuve
eq orilue_owner "$owner" orilue_owner
eq orilue_rows "select count(*) from orilue.private_record" 2
eq orilue_rls "select relrowsecurity and relforcerowsecurity from pg_class where oid = 'orilue.private_record'::regclass" t
eq orilue_runtime "select has_table_privilege('orilue_runtime', 'orilue.private_record', 'select') and not has_table_privilege('orilue', 'orilue.private_record', 'select')" t
eq orilue_other_owner "select relowner::regrole from pg_class where oid = 'articles'::regclass" orilue

echo "PG_SHARED_RESTORE_GRANTS=PASS server=$("$bindir/postgres" --version | awk '{print $3}')"
