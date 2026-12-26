#!/usr/bin/env bash
# PLT-1121 : le relevé de consommation joue le vrai SQL des manifestes sur un PostgreSQL jetable (socket Unix, aucun
# port), avec deux comptes fictifs. Il prouve les totaux, l'identifiant commun aux deux applications et les droits :
# le rôle de l'exportateur obtient des totaux et ne lit aucune table.
#
# Prérequis : binaires serveur PostgreSQL (PG_BINDIR, sinon pg_config, sinon /usr/lib/postgresql) et yq. Absents = FAIL.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../.."
immich=k8s/applications/media/immich/immich-server
shared=k8s/infrastructure/database/pg-shared-homelab
fail() {
  echo "CONSO_PAR_PERSONNE=FAIL $*" >&2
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
command -v yq >/dev/null 2>&1 || fail "reason=yq_missing"
unset LC_ALL
export LC_MESSAGES=C

# /tmp en dur : le chemin d'une socket Unix est limité à ~100 caractères.
work="$(mktemp -d /tmp/conso.XXXXXX)"
as_pg=()
if [ "$(id -u)" = 0 ]; then
  as_pg=(setpriv --reuid=nobody --regid=nogroup --clear-groups)
  chown nobody:nogroup "$work"
fi
pg() { (cd "$work" && ${as_pg[@]+"${as_pg[@]}"} "$@"); }
trap 'pg "$bindir/pg_ctl" -D "$work/data" -m immediate stop >/dev/null 2>&1 || true; rm -rf "$work"' EXIT
trap 'exit 130' INT TERM
pg "$bindir/initdb" -D "$work/data" -U postgres -A trust --no-sync >"$work.log" 2>&1 || { cat "$work.log" >&2; rm -f "$work.log"; fail "reason=initdb"; }
rm -f "$work.log"
pg "$bindir/pg_ctl" -D "$work/data" -w -l "$work/data/server.log" -o "-k $work -c listen_addresses= -c fsync=off" start >/dev/null
sql() { "$bindir/psql" -X -q -tA -v ON_ERROR_STOP=1 -h "$work" "$@"; } # -U <rôle> -d <base>

sql -U postgres -d postgres <<'SQL'
CREATE ROLE cnpg_metrics_exporter LOGIN IN ROLE pg_monitor;
CREATE ROLE immich LOGIN; CREATE ROLE rakazo LOGIN;
CREATE DATABASE immich OWNER immich; CREATE DATABASE rakazo OWNER rakazo;
REVOKE CONNECT ON DATABASE rakazo FROM PUBLIC;
SQL

releve() { yq -r 'select(.kind == "ConfigMap" and .data."releve.sql") | .data."releve.sql"' "$1"; }
queries() { yq -r 'select(.kind == "ConfigMap" and .data.queries) | .data.queries' "$1"; }
# Base neuve : le Job réussit avant la première migration de l'application, et se rejoue.
releve "$immich/conso.yaml" | sql -U immich -d immich
releve "$shared/rakazo-conso.yaml" | sql -U rakazo -d rakazo

# Tables réduites aux colonnes lues, mêmes noms et types que Immich v3.4.3 et Rakazo v0.43.0. Le compte 1 est relié à
# Authentik dans les deux applications (`accountId` : sha256 de ["émetteur","sub"]) ; le compte 2 est local.
sql -U immich -d immich <<'SQL'
CREATE TABLE "user" (id uuid PRIMARY KEY, name text, email text, "oauthId" text);
CREATE TABLE asset (id int PRIMARY KEY, "ownerId" uuid, "createdAt" timestamptz, "deletedAt" timestamptz, "libraryId" uuid);
CREATE TABLE asset_exif ("assetId" int PRIMARY KEY, "fileSizeInByte" bigint);
INSERT INTO "user" VALUES ('00000000-0000-0000-0000-000000000001', 'NOM-UN', 'un@example.test', 'sub-un'),
  ('00000000-0000-0000-0000-000000000002', 'NOM-DEUX', 'deux@example.test', '');
INSERT INTO asset VALUES
  (1, '00000000-0000-0000-0000-000000000001', now() - interval '3 years', NULL, NULL),
  (2, '00000000-0000-0000-0000-000000000001', now(), NULL, NULL),
  (3, '00000000-0000-0000-0000-000000000001', now(), now(), NULL),
  (4, '00000000-0000-0000-0000-000000000001', now(), NULL, '00000000-0000-0000-0000-000000000009'),
  (5, '00000000-0000-0000-0000-000000000002', now(), NULL, NULL);
INSERT INTO asset_exif VALUES (1, 5000000000), (2, 7), (3, 100), (4, 1000), (5, 11);
SQL
sql -U rakazo -d rakazo <<'SQL'
CREATE TABLE account (id text PRIMARY KEY, "accountId" text, "providerId" text, "userId" text);
CREATE TABLE usage_records (id int PRIMARY KEY, "userId" text, "inputTokens" int, "outputTokens" int,
  "cacheReadTokens" int, "cacheWriteTokens" int, "createdAt" timestamp(3));
-- Comme en amont : sans politique pour lui, un autre rôle que le propriétaire ne voit aucune ligne.
ALTER TABLE usage_records ENABLE ROW LEVEL SECURITY;
INSERT INTO account VALUES
  ('a', encode(sha256('["https://auth.smadja.dev/application/o/rakazo/","sub-un"]'), 'hex'), 'oidc', 'u1'),
  ('b', 'u2', 'credential', 'u2');
INSERT INTO usage_records VALUES (1, 'u1', 2000000000, 5, 70, 3, now() AT TIME ZONE 'UTC'),
  (2, 'u1', 2000000000, NULL, NULL, NULL, now() AT TIME ZONE 'UTC'), (3, 'u2', 1, 1, 1, 1, now() AT TIME ZONE 'UTC'),
  (4, 'u1', 9, 9, 9, 9, now() AT TIME ZONE 'UTC' - interval '3 years');
SQL

# La requête déclarée, jouée comme l'exportateur : son rôle, une transaction en lecture seule.
lire() { # <fichier> <entrée> <base>
  local q
  q="$(queries "$1" | entree="$2" yq -r '.[strenv(entree)].query')"
  PGOPTIONS='-c default_transaction_read_only=on' sql -U cnpg_metrics_exporter -d "$3" -c "$q"
}
stockage="$(lire "$immich/conso.yaml" conso_stockage immich)"
ia="$(lire "$shared/rakazo-conso.yaml" conso_ia rakazo)"
mois="$(sql -U postgres -d postgres -c "SELECT to_char(now() AT TIME ZONE 'Europe/Paris', 'YYYY-MM')")"
un="c-$(printf '%s' '["https://auth.smadja.dev/application/o/rakazo/","sub-un"]' | { sha256sum 2>/dev/null || shasum -a 256; } | cut -c1-12)"

attendu() { grep -qxE "$2" <<<"$1" || fail "reason=total_absent attendu=$2 lu=$1"; }
attendu "$stockage" "immich\|$mois\|$un\|5000000007"
attendu "$stockage" "immich\|$mois\|l-[0-9a-f]{12}\|11"
[ "$(grep -c "|$un|" <<<"$stockage")" = 14 ] || fail "reason=historique_stockage (14 mois attendus)"
[ "$(grep -c "|$un|5000000000$" <<<"$stockage")" = 13 ] || fail "reason=mois_passes"
attendu "$ia" "rakazo\|$mois\|$un\|entree\|4000000003"
attendu "$ia" "rakazo\|$mois\|$un\|sortie\|5"
attendu "$ia" "rakazo\|$mois\|$un\|cache\|70"
[ "$(wc -l <<<"$ia" | tr -d ' ')" = 6 ] || fail "reason=lignes_ia lu=$ia"

# Droits : aucune table lisible, et la fonction n'est ouverte qu'à l'exportateur.
refuse() { # <rôle> <base> <requête>
  if sql -U "$1" -d "$2" -c "$3" >/dev/null 2>"$work/err"; then fail "reason=lecture_permise role=$1 requete=$3"; fi
  grep -q 'permission denied' "$work/err" || fail "reason=refus_inattendu $(cat "$work/err")"
}
refuse cnpg_metrics_exporter immich 'SELECT 1 FROM public."user"'
refuse cnpg_metrics_exporter immich 'SELECT 1 FROM public.asset'
refuse cnpg_metrics_exporter rakazo 'SELECT 1 FROM public.usage_records'
refuse cnpg_metrics_exporter rakazo 'SELECT 1 FROM public.account'
refuse rakazo immich 'SELECT * FROM conso.releve()'

# Une migration de l'application peut changer une colonne lue ; le Job se rejoue ensuite.
sql -U rakazo -d rakazo -c 'ALTER TABLE usage_records ALTER COLUMN "inputTokens" TYPE bigint'
releve "$shared/rakazo-conso.yaml" | sql -U rakazo -d rakazo
[ "$(lire "$shared/rakazo-conso.yaml" conso_ia rakazo | sort)" = "$(sort <<<"$ia")" ] || fail "reason=rejeu"

# Le retour arrière de la documentation ne laisse ni schéma ni droit.
awk '/^```sql$/ {f=1; next} /^```$/ {f=0} f' docs/platform/conso-par-personne.md >"$work/retour.sql"
sed '/^-- Base rakazo/,$d' "$work/retour.sql" | sql -U immich -d immich
sql -U rakazo -d rakazo <"$work/retour.sql"
refuse cnpg_metrics_exporter rakazo 'SELECT 1'
[ "$(sql -U postgres -d immich -c "SELECT count(*) FROM pg_namespace WHERE nspname = 'conso'")" = 0 ] || fail "reason=retour_arriere"

# Chaque requête a sa fenêtre d'un relevé par jour, et chaque Cluster la charge après la liste par défaut.
for case in "$immich/conso.yaml $immich/database.yaml immich" "$shared/rakazo-conso.yaml $shared/cluster.yaml rakazo"; do
  read -r file cluster app <<<"$case"
  while IFS= read -r predicate; do
    [ "$(sql -U postgres -d postgres -c "$predicate" | grep -cxE 't|f')" = 1 ] || fail "reason=fenetre file=$file"
  done < <(queries "$file" | yq -r '.[].predicate_query // "SELECT NULL"')
  [ "$(yq -r 'select(.kind == "Cluster") | .spec.monitoring.customQueriesConfigMap | map(.name) | join(",")' "$cluster")" = \
    "cnpg-default-monitoring,$app-conso-queries" ] || fail "reason=cluster_non_branche file=$cluster"
done
regex="$(yq -r '.spec.podMetricsEndpoints[0].metricRelabelings[0].regex' k8s/infrastructure/monitoring/scrape-targets/cnpg-podmonitor.yaml)"
for metric in cnpg_conso_stockage_octets cnpg_conso_ia_jetons; do
  grep -qxE "$regex" <<<"$metric" || fail "reason=metrique_ecartee metric=$metric"
done
echo "CONSO_PAR_PERSONNE=PASS"
