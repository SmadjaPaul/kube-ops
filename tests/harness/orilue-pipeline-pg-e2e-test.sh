#!/usr/bin/env bash
# PLT-1004 : execute le pipeline Orilue livre sur un PostgreSQL 18 jetable, donnees fictives.
#
# Rien n'est recopie ni reecrit : le SQL (ConfigMap `orilue-sql`), la commande et l'image du CronJob,
# les variables de l'ExternalSecret et le script de droits `grant-source` sont extraits des manifestes.
# Le conteneur n'a pas de reseau (`--network none`) ; le nom du service de production pointe vers
# 127.0.0.1 dans son /etc/hosts, et la panne source le repointe vers une adresse injoignable.
#
# Attendus (job = commande du CronJob) :
#   chargement        job OK ; landing = fenetre de 90 j de la source (futur compris, 200 j exclu) ;
#                     mart = fenetre [now-90j, now], sans le futur.
#   rejeu             job OK ; landing et mart.miniflux_daily identiques, aucun doublon.
#   correction        job OK ; titre et feed_id corriges en amont repris dans landing et mart.
#   suppression       job OK ; ligne supprimee en amont absente de landing ; ligne gelee hors fenetre
#                     conservee et absente du mart.
#   redatation        job OK ; une ligne gelee redatee dans la fenetre existe une seule fois.
#   panne-source      job KO (connexion) ; landing intacte, `extracted_at` compris ; puis reprise OK.
#   colonne-disparue  job KO (colonne absente) ; landing intacte ; puis reprise OK.
#   redatation-hors-fenetre  job OK ; un article redaté avant les 90 j reste dans landing (PLT-1181).
#   base-recreee      job KO (base source recréée) ; landing intacte (PLT-1181).
#   ecriture-refusee  INSERT, UPDATE, DELETE, TRUNCATE sur la source : refuses ; source intacte.
#   lecture-refusee   colonne `content` et table `users` : refusees, en direct et par postgres_fdw.
# Autotest : chaque SQL casse ci-dessous doit faire echouer le cas annonce.
#
# Docker, yq ou l'image absents : ECHEC (exit 1), jamais de saut. Joue par le workflow v1-contract,
# hors de `mise run check` (les agents sans Docker y echoueraient) :
#   bash tests/harness/orilue-pipeline-pg-e2e-test.sh
# shellcheck disable=SC2016 # les `$` entre apostrophes sont evalues dans le conteneur
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$repo_root"
pipeline=k8s/applications/platform/orilue/pipeline.yaml
eso=k8s/applications/platform/orilue/externalsecret.yaml
database=k8s/infrastructure/database/pg-shared-homelab/orilue-database.yaml

die() {
  echo "ORILUE_PG_E2E=FAIL $*" >&2
  exit 1
}

command -v yq >/dev/null || die "reason=yq_missing"
command -v docker >/dev/null || die "reason=postgresql_unavailable detail=docker_missing"
docker info >/dev/null 2>&1 || die "reason=postgresql_unavailable detail=docker_daemon_unreachable"

tmp="$(mktemp -d "${TMPDIR:-/tmp}/orilue-pg.XXXXXX")"
container=""
cleanup() {
  [ -z "$container" ] || docker rm -f "$container" >/dev/null 2>&1 || true
  rm -rf "$tmp"
}
trap cleanup EXIT

# --- Extraction des manifestes ---------------------------------------------------------------------
job_spec='select(.kind == "CronJob") | .spec.jobTemplate.spec.template.spec.containers[0]'
image="$(yq -r "$job_spec | .image" "$pipeline")"
job_command="$(yq -r "$job_spec | .args[0]" "$pipeline")"
grant_script="$(yq -r 'select(.kind == "Job") | .spec.template.spec.containers[] | select(.name == "grant-source") | .args[0]' "$database")"
pg_host="$(yq -r 'select(.kind == "ExternalSecret") | .spec.target.template.data.PGHOST' "$eso")"
mkdir "$tmp/sql" "$tmp/delivered"
for f in extract transform; do
  yq -r "select(.kind == \"ConfigMap\" and .metadata.name == \"orilue-sql\") | .data[\"$f.sql\"]" \
    "$pipeline" >"$tmp/delivered/$f.sql"
  grep -q '[A-Z]' "$tmp/delivered/$f.sql" || die "reason=empty_sql file=$f.sql"
done
[[ "$image" == *postgresql:18.*@sha256:* ]] || die "reason=unexpected_image image=$image"
[ -n "$grant_script" ] && [ -n "$pg_host" ] || die "reason=manifest_extraction"

# Variables du job : celles de l'ExternalSecret, mots de passe fictifs.
src_password=fictif-source
job_env=()
while IFS= read -r line; do job_env+=(-e "$line"); done < <(
  yq -r 'select(.kind == "ExternalSecret") | .spec.target.template.data | to_entries | .[] | select(.key != "PGPASSWORD" and .key != "SRC_PASSWORD") | .key + "=" + .value' "$eso")
# PGHOSTADDR : psql joint la base locale meme quand /etc/hosts simule la panne de la source ;
# le backend postgres_fdw, lui, resout le nom.
job_env+=(-e PGHOSTADDR=127.0.0.1 -e PGPASSWORD=fictif-orilue -e "SRC_PASSWORD=$src_password")

# --- Serveur jetable -------------------------------------------------------------------------------
chmod 755 "$tmp" "$tmp/sql"
for attempt in 1 2 3; do
  docker image inspect "$image" >/dev/null 2>&1 && break
  docker pull -q "$image" >/dev/null && break
  [ "$attempt" = 3 ] && die "reason=postgresql_unavailable detail=image_pull image=$image"
  sleep 5
done
container="$(docker run -d --network none --add-host "$pg_host:127.0.0.1" -v "$tmp/sql:/sql:ro" \
  "$image" sleep 900)" || die "reason=postgresql_unavailable detail=container_start"

docker exec "$container" sh -ec '
  initdb -D /tmp/pg -U postgres --auth=trust >/dev/null
  openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=jetable \
    -keyout /tmp/pg/server.key -out /tmp/pg/server.crt 2>/dev/null
  chmod 600 /tmp/pg/server.key
  printf "local all all trust\nhostssl all all 127.0.0.1/32 scram-sha-256\n" >/tmp/pg/pg_hba.conf
  pg_ctl -D /tmp/pg -w -l /tmp/pg.log -o "-c ssl=on -c listen_addresses=127.0.0.1 -c unix_socket_directories=/tmp" start >/dev/null
' || die "reason=postgresql_unavailable detail=server_start"

admin() { # <base> : SQL sur l'entree standard, superuser local
  docker exec -i "$container" psql -h /tmp -U postgres -d "$1" -v ON_ERROR_STOP=1 -qtA
}
[[ "$(admin postgres <<<'SHOW server_version_num;')" == 18* ]] || die "reason=not_postgresql_18"

# --- Aides des cas ---------------------------------------------------------------------------------
case_id=setup
fail() {
  echo "ORILUE_PG_E2E case=$case_id FAIL $*" >&2
  exit 1
}
ok() { echo "ORILUE_PG_E2E case=$case_id PASS"; }
expect() { # <quoi> <attendu> <obtenu>
  [ "$2" = "$3" ] || fail "$1 : attendu [$2], obtenu [$3]"
}
source_sql() { admin miniflux || fail "preparation source"; }
target_sql() { admin orilue || fail "preparation orilue"; }
query() { admin orilue <<<"$1" 2>&1 || true; }

run_job() { # -> job_rc, job_out
  job_rc=0
  job_out="$(docker exec "${job_env[@]}" "$container" sh -ec "$job_command" 2>&1)" || job_rc=$?
}
job_ok() {
  run_job
  [ "$job_rc" = 0 ] || fail "le job devait reussir (exit $job_rc) : $job_out"
}
job_ko() { # <motif attendu dans l'erreur>
  run_job
  [ "$job_rc" != 0 ] || fail "le job devait echouer"
  grep -qiE "$1" <<<"$job_out" || fail "echec pour une autre raison que [$1] : $job_out"
}

landing() {
  query "SELECT coalesce(string_agg(format('%s:%s:%s', id, feed_id, title), ',' ORDER BY id, title), '') FROM landing.miniflux_entries;"
}
landing_raw() { # toutes les colonnes, extracted_at et synced_at compris : prouve que rien n'a ete reecrit
  query "SELECT coalesce(string_agg(l::text, E'\n' ORDER BY l.id, l.title), '') FROM landing.miniflux_entries l;
    SELECT s::text FROM landing.source_state s ORDER BY source_id;"
}
landing_data() { # sans extracted_at : identite d'un rejeu
  query "SELECT coalesce(string_agg(format('%s|%s|%s|%s|%s|%s', id, feed_id, published_at, title, url, source_id), E'\n' ORDER BY id, title), '') FROM landing.miniflux_entries;"
}
daily() { # feed:total des entrees sur 90 jours
  query "SELECT coalesce(string_agg(feed_id || ':' || n, ',' ORDER BY feed_id), '') FROM (SELECT feed_id, sum(entries_90d) AS n FROM mart.miniflux_daily GROUP BY feed_id) t;"
}
freshness() { query "SELECT coalesce(string_agg(source_id || ':' || rows, ',' ORDER BY source_id), '') FROM mart.source_freshness;"; }

grant_source() { # le script livre du Job PostSync, joue comme proprietaire de la base miniflux
  docker exec -e "PGHOST=$pg_host" -e PGHOSTADDR=127.0.0.1 -e PGDATABASE=miniflux -e PGSSLMODE=require \
    -e PGUSER=miniflux -e PGPASSWORD=fictif-miniflux "$container" sh -ec "$grant_script" >/dev/null 2>&1 ||
    fail "script grant-source livre en echec"
}

source_address() { # <ip> : adresse du nom de production dans le /etc/hosts du conteneur
  docker exec -u 0 "$container" sh -ec 'sed "s/^.*[[:space:]]$2\$/$1 $2/" /etc/hosts >/tmp/hosts && cat /tmp/hosts >/etc/hosts' \
    sh "$1" "$pg_host" || fail "ecriture de /etc/hosts"
}

reset_databases() {
  source_address 127.0.0.1
  admin postgres <<SQL >/dev/null 2>&1 || fail "creation des bases"
DROP DATABASE IF EXISTS orilue WITH (FORCE);
DROP DATABASE IF EXISTS miniflux WITH (FORCE);
DROP ROLE IF EXISTS orilue, orilue_src_miniflux, miniflux;
CREATE ROLE miniflux LOGIN PASSWORD 'fictif-miniflux';
CREATE ROLE orilue LOGIN PASSWORD 'fictif-orilue';
CREATE ROLE orilue_src_miniflux LOGIN PASSWORD '$src_password';
CREATE DATABASE miniflux OWNER miniflux;
CREATE DATABASE orilue OWNER orilue;
SQL
  # Comme la CR Database : extension installee par un superuser, usage donne a orilue.
  target_sql <<<'CREATE EXTENSION postgres_fdw; GRANT USAGE ON FOREIGN DATA WRAPPER postgres_fdw TO orilue;'
  source_sql <<'SQL'
SET ROLE miniflux;
CREATE TABLE public.entries (id bigint PRIMARY KEY, feed_id bigint NOT NULL, published_at timestamptz NOT NULL,
  title text NOT NULL, url text NOT NULL, content text NOT NULL DEFAULT 'contenu fictif non projete');
CREATE TABLE public.users (id bigint PRIMARY KEY, username text NOT NULL);
INSERT INTO public.users VALUES (1, 'personne-fictive');
INSERT INTO public.entries (id, feed_id, published_at, title, url) VALUES
  (1, 10, now() - interval '1 day',    'un',     'https://exemple.invalid/1'),
  (2, 10, now() - interval '2 days',   'deux',   'https://exemple.invalid/2'),
  (3, 20, now() - interval '10 days',  'trois',  'https://exemple.invalid/3'),
  (4, 20, now() - interval '200 days', 'quatre', 'https://exemple.invalid/4'),
  (5, 20, now() + interval '2 days',   'futur',  'https://exemple.invalid/5');
SQL
  grant_source
}

as_orilue() { # <sql> : connexion du job (variables de l'ExternalSecret)
  docker exec "${job_env[@]}" "$container" psql -v ON_ERROR_STOP=1 -qtA -c "$1" 2>&1
}
denied_as_source() { # <sql> <erreur attendue> : connexion directe du role source
  local out
  out="$(docker exec -e PGPASSWORD="$src_password" "$container" \
    psql "host=$pg_host hostaddr=127.0.0.1 dbname=miniflux user=orilue_src_miniflux sslmode=require" \
    -v ON_ERROR_STOP=1 -qtA -c "$1" 2>&1)" && fail "accepte pour le role source : $1"
  grep -q "$2" <<<"$out" || fail "refus inattendu ($1) : $out"
}

use_delivered_sql() {
  cp "$tmp/delivered/"*.sql "$tmp/sql/"
  chmod 644 "$tmp/sql/"*.sql
}

suite() {
  case_id=chargement
  reset_databases
  job_ok
  expect landing "1:10:un,2:10:deux,3:20:trois,5:20:futur" "$(landing)"
  expect mart.miniflux_daily "10:2,20:1" "$(daily)"
  expect mart.source_freshness "miniflux:4" "$(freshness)"
  ok

  case_id=rejeu
  local data days
  data="$(landing_data)"
  days="$(query 'SELECT * FROM mart.miniflux_daily ORDER BY 1, 2;')"
  job_ok
  expect landing "$data" "$(landing_data)"
  expect mart.miniflux_daily "$days" "$(query 'SELECT * FROM mart.miniflux_daily ORDER BY 1, 2;')"
  ok

  case_id=correction
  source_sql <<<"UPDATE public.entries SET title = 'un corrige' WHERE id = 1; UPDATE public.entries SET feed_id = 20 WHERE id = 2;"
  job_ok
  expect landing "1:10:un corrige,2:20:deux,3:20:trois,5:20:futur" "$(landing)"
  expect mart.miniflux_daily "10:1,20:2" "$(daily)"
  ok

  case_id=suppression
  # Ligne gelee : extraite jadis, sortie de la fenetre, disparue de la source.
  target_sql <<<"INSERT INTO landing.miniflux_entries VALUES (6, 10, now() - interval '120 days', 'gelee', 'https://exemple.invalid/6', 'miniflux', now() - interval '30 days');"
  source_sql <<<'DELETE FROM public.entries WHERE id = 3;'
  job_ok
  expect landing "1:10:un corrige,2:20:deux,5:20:futur,6:10:gelee" "$(landing)"
  expect mart.miniflux_daily "10:1,20:1" "$(daily)"
  ok

  case_id=redatation
  target_sql <<<"INSERT INTO landing.miniflux_entries VALUES (4, 20, now() - interval '200 days', 'quatre', 'https://exemple.invalid/4', 'miniflux', now() - interval '110 days');"
  source_sql <<<"UPDATE public.entries SET published_at = now() - interval '5 days' WHERE id = 4;"
  job_ok
  expect landing "1:10:un corrige,2:20:deux,4:20:quatre,5:20:futur,6:10:gelee" "$(landing)"
  expect mart.miniflux_daily "10:1,20:2" "$(daily)"
  ok

  case_id=panne-source
  local before mart_before
  before="$(landing_raw)"
  mart_before="$(daily)"
  source_address 192.0.2.1
  job_ko 'could not connect to server "miniflux"'
  expect landing "$before" "$(landing_raw)"
  expect mart.miniflux_daily "$mart_before" "$(daily)"
  source_address 127.0.0.1
  job_ok
  ok

  case_id=colonne-disparue
  before="$(landing_raw)"
  source_sql <<<'ALTER TABLE public.entries DROP COLUMN url;'
  job_ko 'column "?url"? does not exist'
  expect landing "$before" "$(landing_raw)"
  source_sql <<<"ALTER TABLE public.entries ADD COLUMN url text NOT NULL DEFAULT 'https://exemple.invalid/retablie';"
  grant_source
  job_ok
  ok

  case_id=redatation-hors-fenetre
  source_sql <<<"UPDATE public.entries SET published_at = now() - interval '200 days' WHERE id = 5;"
  job_ok
  expect landing "1:10:un corrige,2:20:deux,4:20:quatre,5:20:futur,6:10:gelee" "$(landing)"
  expect mart.miniflux_daily "10:1,20:2" "$(daily)"
  job_ok
  expect landing "1:10:un corrige,2:20:deux,4:20:quatre,5:20:futur,6:10:gelee" "$(landing)"
  ok

  case_id=ecriture-refusee
  local statement out rows
  rows="$(admin miniflux <<<'SELECT e::text FROM public.entries e ORDER BY id;')"
  for statement in \
    "INSERT INTO fdw.miniflux_entries (id) VALUES (99)" \
    "UPDATE fdw.miniflux_entries SET title = 'ecrit'" \
    "DELETE FROM fdw.miniflux_entries" \
    "TRUNCATE fdw.miniflux_entries"; do
    out="$(as_orilue "$statement;")" && fail "ecriture acceptee par postgres_fdw : $statement"
    grep -q 'permission denied for table entries' <<<"$out" || fail "refus inattendu ($statement) : $out"
  done
  for statement in \
    "INSERT INTO public.entries (id) VALUES (99)" \
    "UPDATE public.entries SET title = 'ecrit'" \
    "DELETE FROM public.entries" \
    "TRUNCATE public.entries"; do
    denied_as_source "$statement" 'permission denied for table entries'
  done
  expect source "$rows" "$(admin miniflux <<<'SELECT e::text FROM public.entries e ORDER BY id;')"
  ok

  case_id=lecture-refusee
  denied_as_source 'SELECT content FROM public.entries' 'permission denied for table entries'
  denied_as_source 'SELECT * FROM public.entries' 'permission denied for table entries'
  denied_as_source 'SELECT username FROM public.users' 'permission denied for table users'
  target_sql <<'SQL'
SET ROLE orilue;
CREATE FOREIGN TABLE fdw.interdit_colonne (content text) SERVER miniflux OPTIONS (schema_name 'public', table_name 'entries');
CREATE FOREIGN TABLE fdw.interdit_table (username text) SERVER miniflux OPTIONS (schema_name 'public', table_name 'users');
SQL
  out="$(as_orilue 'SELECT content FROM fdw.interdit_colonne;')" && fail "colonne content lue : $out"
  grep -q 'permission denied for table entries' <<<"$out" || fail "refus inattendu (colonne) : $out"
  out="$(as_orilue 'SELECT username FROM fdw.interdit_table;')" && fail "table users lue : $out"
  grep -q 'permission denied for table users' <<<"$out" || fail "refus inattendu (table) : $out"
  ok

  case_id=base-recreee
  before="$(landing_raw)"
  admin postgres <<<'DROP DATABASE miniflux WITH (FORCE); CREATE DATABASE miniflux OWNER miniflux;' >/dev/null || fail "recreation"
  source_sql <<'SQL'
SET ROLE miniflux;
CREATE TABLE public.entries (id bigint PRIMARY KEY, feed_id bigint NOT NULL, published_at timestamptz NOT NULL,
  title text NOT NULL, url text NOT NULL);
-- Memes identifiants qu'avant, autres articles : ils ne doivent rien ecraser.
INSERT INTO public.entries VALUES (1, 30, now(), 'neuf', 'https://exemple.invalid/neuf'),
  (6, 30, now(), 'neuf six', 'https://exemple.invalid/neuf6');
SQL
  grant_source
  job_ko 'base source miniflux recreee'
  expect landing "$before" "$(landing_raw)"
  ok
}

# --- SQL livre -------------------------------------------------------------------------------------
use_delivered_sql
(suite) || die "reason=delivered_sql"

# --- Autotest : un SQL casse doit faire echouer le cas annonce -------------------------------------
mutant() { # <cas attendu> <fichier> <expression sed>
  local expected="$1" file="$2" expression="$3" out
  use_delivered_sql
  sed -i "$expression" "$tmp/sql/$file"
  cmp -s "$tmp/sql/$file" "$tmp/delivered/$file" && die "reason=mutant_noop expression=$expression"
  out="$(suite 2>&1)" && die "reason=mutant_accepted expression=$expression"
  grep -q "case=$expected FAIL" <<<"$out" || die "reason=mutant_wrong_case expected=$expected expression=$expression output=$out"
  echo "ORILUE_PG_E2E mutant refused_by=$expected file=$file"
}
mutant chargement extract.sql 's/^CREATE USER MAPPING.*$/SELECT syntaxe cassee;/'
mutant chargement transform.sql 's/ AND published_at <= now()//'
mutant rejeu extract.sql '/^DELETE FROM landing/d'
mutant redatation extract.sql 's/^\(DELETE FROM landing.*90 days'\''\) OR id IN .*;$/\1;/'
mutant redatation-hors-fenetre extract.sql 's/^\(CREATE TEMP TABLE incoming AS .*90 days'\''\) OR id IN .*;$/\1;/'
mutant panne-source extract.sql '/^BEGIN;$/d'
mutant base-recreee extract.sql 's/s\.identity <> i\.identity/false/'

echo "ORILUE_PG_E2E=PASS"
