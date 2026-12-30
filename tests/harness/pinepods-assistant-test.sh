#!/usr/bin/env bash
# k8s/applications/web/pinepods/assistant.yaml : le SQL du manifeste, joué sur un PostgreSQL jetable (socket Unix, aucun
# port), droits posés par le propriétaire (`app`) et inscription sous le rôle borné `pinepods_assistant`.
# La ligne inscrite est celle que PinePods 0.9.2 attend (APIKeys.apikey, en clair) pour la clé que la passerelle calcule
# (sha256(graine:pinepods:adresse signée), deux formes quand l'adresse a des majuscules) ; jamais pour `background_tasks`, une
# adresse vide, avec espaces ou partagée (casse ignorée) ; une clé supprimée par la personne n'est jamais recréée, même après
# un changement de graine ; la clé propre de la personne n'est jamais touchée ; rien sans graine, rien au journal du serveur ;
# arrêt si le schéma change ou si `public` est ouvert. Échoue si la version de PinePods change : relire alors APIKeys.
# Prérequis : binaires serveur PostgreSQL (PG_BINDIR, sinon pg_config, sinon /usr/lib/postgresql). Absents = FAIL.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../.."
dir=k8s/applications/web/pinepods
fail() {
  echo "PINEPODS_ASSISTANT=FAIL $*" >&2
  exit 1
}

grep -q 'image: madeofpendletonwool/pinepods:0\.9\.2@' "$dir/deployment.yaml" ||
  fail "version de PinePods changee : relire APIKeys, verify_api_key, get_user_by_email"
grep -qF "'sha256.encode(\"\${PINEPODS_ASSISTANT_SEED:-absent}:pinepods:\" + jwt.courriel_podcasts)'" \
  k8s/applications/platform/mcp-gateway/config.yaml || fail "calcul de la passerelle different"
grep -q 'return {"courriel_podcasts": email}' k8s/infrastructure/auth/authentik/extra/blueprints/apps-mcp-gateway.yaml || fail "portee podcasts de la passerelle"
grep -q 'mcp_podcasts_scope' k8s/infrastructure/auth/authentik/extra/blueprints/apps-mcp-gateway.yaml || fail "portee podcasts non reliee"

python3 - "$dir" k8s/infrastructure/network/policies/clusterwide/allow-cluster-essentials.yaml <<'PY' || fail "manifestes"
import re, sys, yaml

docs = [d for f in ("assistant.yaml", "database.yaml") for d in yaml.safe_load_all(open(f"{sys.argv[1]}/{f}")) if d]
docs += [d for d in yaml.safe_load_all(open(sys.argv[2])) if d]
by = {(d["kind"], d["metadata"]["name"]): d for d in docs}
PODCASTS = {"pinepods-assistant", "pinepods-assistant-grants"}
out = []
role = by["Cluster", "pinepods-db"]["spec"]["managed"]["roles"]
if [(r["name"], r.get("superuser"), r.get("createdb"), r.get("createrole"), r.get("bypassrls", False), r.get("inRoles", [])) for r in role] \
        != [("pinepods_assistant", False, False, False, False, [])]:
    out.append("role trop puissant")
sql = re.sub(r"--[^\n]*", "", by["ConfigMap", "pinepods-assistant"]["data"]["grants.sql"])
for stmt in (" ".join(x.split()) for x in sql.split(";")):
    if re.match(r"GRANT ", stmt) and "pinepods_assistant" in stmt and stmt not in (
            "GRANT CONNECT ON DATABASE app TO pinepods_assistant", "GRANT USAGE ON SCHEMA mes_applications TO pinepods_assistant",
            "GRANT EXECUTE ON FUNCTION mes_applications.synchroniser(text) TO pinepods_assistant"):
        out.append(f"droit direct : {stmt}")
spec = by["CiliumNetworkPolicy", "pinepods-assistant"]["spec"]
if spec.get("ingress") != [{}] or spec.get("ingressDeny") or set(spec["endpointSelector"]["matchExpressions"][0]["values"]) != PODCASTS:
    out.append("entree reseau ouverte")
if [(sorted(e), [p["port"] for t in e["toPorts"] for p in t["ports"]]) for e in spec["egress"]] \
        != [(["toEndpoints", "toPorts"], ["53", "53"]), (["toEndpoints", "toPorts"], ["5432"])]:
    out.append("sortie reseau elargie")
pods = [by["Job", "pinepods-assistant-grants"]["spec"]["template"], by["CronJob", "pinepods-assistant"]["spec"]["jobTemplate"]["spec"]["template"]]
for pod in pods:
    env = {e["name"]: e.get("value") for c in pod["spec"]["containers"] for e in c["env"]}
    if env.get("PGSSLMODE") != "verify-full" or env.get("PGSSLROOTCERT") != "/ca/ca.crt":
        out.append(f"TLS non verifie : {env.get('PGSSLMODE')}")
exclus = [v for e in by["CiliumClusterwideNetworkPolicy", "clusterwide-dns-kubeapi"]["spec"]["endpointSelector"]["matchExpressions"]
          if e["key"] == "k8s:app.kubernetes.io/name" and e["operator"] == "NotIn" for v in e["values"]]
if not PODCASTS <= set(exclus) or {p["metadata"]["labels"]["app.kubernetes.io/name"] for p in pods} != PODCASTS:
    out.append("sortie clusterwide heritee (DNS *, API Kubernetes, 10.0.0.0/8)")
if out:
    sys.exit("; ".join(out))
PY

# Le script du Job des droits passe par un shell : les guillemets de "APIKeys" doivent arriver intacts à psql (sinon la boucle d'attente ne finit jamais).
python3 - "$dir/assistant.yaml" "$(mktemp -d)" <<'PY' || fail "script du Job des droits"
import os, subprocess, sys, yaml
job = next(d for d in yaml.safe_load_all(open(sys.argv[1])) if d and d["kind"] == "Job")
script = job["spec"]["template"]["spec"]["containers"][0]["args"][0]
tmp = sys.argv[2]
open(f"{tmp}/psql", "w").write('#!/bin/sh\ncase "$*" in *-f*) exit 0;; esac\nprintf "%s" "$*" > "' + tmp + '/query"\necho 1\n')
os.chmod(f"{tmp}/psql", 0o755)
subprocess.run(["sh", "-ec", script], check=True, timeout=30, env={"PATH": f"{tmp}:/usr/bin:/bin"})
if 'to_regclass(\'public."APIKeys"\')' not in open(f"{tmp}/query").read():
    sys.exit("guillemets de APIKeys perdus : " + open(f"{tmp}/query").read())
PY

bindir="${PG_BINDIR:-}"
if [ -z "$bindir" ] && command -v pg_config >/dev/null 2>&1; then
  bindir="$(pg_config --bindir)"
fi
if [ ! -x "$bindir/initdb" ]; then
  bindir="$(find /usr/lib/postgresql -maxdepth 3 -name initdb 2>/dev/null | sort -V | tail -1)"
  bindir="${bindir%/initdb}"
fi
[ -x "$bindir/initdb" ] || fail "reason=postgresql_server_binaries_missing (PG_BINDIR)"
unset LC_ALL
export LC_MESSAGES=C

# /tmp en dur : le chemin d'une socket Unix est limité à ~100 caractères.
work="$(mktemp -d /tmp/pinepods.XXXXXX)"
as_pg=()
if [ "$(id -u)" = 0 ]; then
  as_pg=(setpriv --reuid=nobody --regid=nogroup --clear-groups)
  chown nobody:nogroup "$work"
fi
pg() { (cd "$work" && ${as_pg[@]+"${as_pg[@]}"} "$@"); }
trap 'pg "$bindir/pg_ctl" -D "$work/data" -m immediate stop >/dev/null 2>&1 || true; rm -rf "$work"' EXIT
trap 'exit 130' INT TERM
pg "$bindir/initdb" -D "$work/data" -U postgres -A trust --no-sync >/dev/null 2>&1 || fail "reason=initdb"
# log_statement=all : le journal du serveur ne doit montrer ni la graine ni un jeton calculé dans le texte.
pg "$bindir/pg_ctl" -D "$work/data" -w -l "$work/data/server.log" \
  -o "-k $work -c listen_addresses= -c fsync=off -c log_statement=all -c log_parameter_max_length=0" start >/dev/null
as() { # <rôle> <arguments psql...>
  local role=$1
  shift
  "$bindir/psql" -X -q -tA -h "$work" -U "$role" -d app "$@"
}
sql() { as app -v ON_ERROR_STOP=1 "$@"; }
"$bindir/psql" -X -q -v ON_ERROR_STOP=1 -h "$work" -U postgres -d postgres \
  -c 'CREATE ROLE app LOGIN' -c 'CREATE ROLE pinepods_assistant LOGIN' -c 'CREATE DATABASE app OWNER app'

python3 - "$dir/assistant.yaml" "$work" <<'PY'
import sys, yaml
data = next(d for d in yaml.safe_load_all(open(sys.argv[1])) if d["kind"] == "ConfigMap")["data"]
for name in ("grants.sql", "provision.sql"):
    open(f"{sys.argv[2]}/{name}", "w").write(data[name])
PY

# Tables telles que le code de PinePods 0.9.2 les déclare (migration_definitions.py), pour les colonnes lues et écrites ici.
sql <<'SQL'
CREATE TABLE "Users" (UserID SERIAL PRIMARY KEY, Fullname varchar(255), Username varchar(255) UNIQUE, Email varchar(255), Hashed_PW varchar(500), IsAdmin boolean);
CREATE TABLE "APIKeys" (APIKeyID SERIAL PRIMARY KEY, UserID int REFERENCES "Users" (UserID) ON DELETE CASCADE, APIKey text, Created timestamp DEFAULT CURRENT_TIMESTAMP);
CREATE TABLE "UserStats" (userid int);
INSERT INTO "Users" (username, email, isadmin) VALUES
  ('alice', 'Alice@Exemple.fr', false), ('bob', 'bob@exemple.fr', false), ('carol', 'carol@exemple.fr', false), ('chef', 'chef@exemple.fr', true),
  ('background_tasks', 'bt@local', true), ('vide', '', false), ('sans', NULL, false), ('espace', ' espace@exemple.fr', false),
  ('jumeau1', 'jumeau@exemple.fr', false), ('jumeau2', 'JUMEAU@exemple.fr', false);
-- La clé que PinePods crée pour chaque compte (create_api_key) : jamais touchée.
INSERT INTO "APIKeys" (userid, apikey) SELECT userid, 'cle-propre-' || username FROM "Users";
SQL
grants() { as app -v ON_ERROR_STOP=1 -f "$work/grants.sql"; }
grants >/dev/null
grants >/dev/null || fail "droits non rejouables"
job() { # <graine>
  ASSISTANT_KEY_SEED="$1" "$bindir/psql" -X -q -v VERBOSITY=terse -h "$work" -U pinepods_assistant -d app -f "$work/provision.sql"
}
rows() { sql -c "SELECT u.username || ' ' || k.apikey FROM \"APIKeys\" k JOIN \"Users\" u ON u.userid = k.userid WHERE k.apikey !~ '^cle-propre-' ORDER BY 1" | LC_ALL=C sort; }
who() { rows | cut -d' ' -f1 | uniq | tr '\n' ' '; }
own() { sql -c "SELECT count(*) FROM \"APIKeys\" WHERE apikey ~ '^cle-propre-'"; }
want() { # <graine> <personne:adresse...> : les clés que la passerelle calcule (adresse telle quelle, puis en minuscules si elle diffère)
  python3 - "$@" <<'PY' | LC_ALL=C sort
import hashlib, sys
for item in sys.argv[2:]:
    name, mail = item.split(":", 1)
    for form in sorted({mail, mail.lower()}):
        print(f"{name} {hashlib.sha256(f'{sys.argv[1]}:pinepods:{form}'.encode()).hexdigest()}")
PY
}
s1="$(printf 'S%.0s' {1..48})" s2="$(printf 'R%.0s' {1..48})" s3="$(printf 'T%.0s' {1..48})"
base='alice:Alice@Exemple.fr bob:bob@exemple.fr carol:carol@exemple.fr chef:chef@exemple.fr'

for absent in "" absent "$(printf 'x%.0s' {1..31})"; do
  if job "$absent" >/dev/null 2>&1; then fail "tache acceptee sans graine"; fi
  [ -z "$(rows)" ] || fail "cle inscrite sans graine"
done
job "$s1" >/dev/null || fail "inscription"
# shellcheck disable=SC2086
[ "$(rows)" = "$(want "$s1" $base)" ] || fail "comptes ou cles inattendus : $(who)"
[ "$(own)" = 10 ] || fail "cle propre d'un compte modifiee"
before="$(sql -c 'SELECT string_agg(apikeyid::text, chr(44) ORDER BY apikeyid) FROM "APIKeys"')"
job "$s1" >/dev/null
[ "$(sql -c 'SELECT string_agg(apikeyid::text, chr(44) ORDER BY apikeyid) FROM "APIKeys"')" = "$before" ] || fail "ligne reecrite sans raison"

# bob supprime sa clé : plus jamais recréée, même après deux changements de graine. La rotation suit pour les autres.
sql -c "DELETE FROM \"APIKeys\" k USING \"Users\" u WHERE u.userid = k.userid AND u.username = 'bob' AND k.apikey !~ '^cle-propre-'"
for s in "$s1" "$s2" "$s3"; do
  job "$s" >/dev/null || fail "tache apres suppression"
  [ "$(who)" = "alice carol chef " ] || fail "cle supprimee recreee : $(who)"
done
[ "$(rows)" = "$(want "$s3" alice:Alice@Exemple.fr carol:carol@exemple.fr chef:chef@exemple.fr)" ] || fail "rotation de la graine"
[ "$(own)" = 10 ] || fail "cle propre perdue a la rotation"

# L'adresse change : l'ancienne clé est retirée, la nouvelle posée. Une adresse prise par un autre compte retire les deux comptes.
sql -c "UPDATE \"Users\" SET email = 'carol2@exemple.fr' WHERE username = 'carol'"
job "$s3" >/dev/null
[ "$(rows)" = "$(want "$s3" alice:Alice@Exemple.fr carol:carol2@exemple.fr chef:chef@exemple.fr)" ] || fail "adresse changee : $(who)"
sql -c "UPDATE \"Users\" SET email = 'CAROL2@exemple.fr' WHERE username = 'chef'"
job "$s3" >/dev/null
[ "$(who)" = "alice " ] || fail "adresse partagee : $(who)"
sql -c "UPDATE \"Users\" SET email = 'chef@exemple.fr' WHERE username = 'chef'"
job "$s3" >/dev/null
[ "$(rows)" = "$(want "$s3" alice:Alice@Exemple.fr carol:carol2@exemple.fr chef:chef@exemple.fr)" ] || fail "adresse retrouvee : $(who)"
sql -c "DELETE FROM \"Users\" WHERE username = 'carol'"
job "$s3" >/dev/null || fail "suppression d'un compte"
[ "$(who)" = "alice chef " ] || fail "compte supprime : $(who)"
[ "$(sql -c 'SELECT count(*) FROM mes_applications.cle_assistant c WHERE NOT EXISTS (SELECT 1 FROM "Users" u WHERE u.userid = c.user_id)')" = 0 ] || fail "suivi d'un compte supprime conserve"

# Jamais de clé pour : tâches de fond, adresse vide, absente, avec espace, partagée.
for n in background_tasks vide sans espace jumeau1 jumeau2; do
  [ "$(sql -c "SELECT count(*) FROM \"APIKeys\" k JOIN \"Users\" u ON u.userid = k.userid WHERE u.username = '$n' AND k.apikey !~ '^cle-propre-'")" = 0 ] || fail "cle pour $n"
done

# Le rôle de la tâche n'a aucun droit sur les tables : il ne crée aucune clé lui-même.
for denied in "INSERT INTO public.\"APIKeys\" (userid, apikey) VALUES (1, 'x')" "UPDATE public.\"APIKeys\" SET apikey = 'x'" 'DELETE FROM public."APIKeys"' \
  'TRUNCATE public."APIKeys"' 'SELECT apikey FROM "APIKeys"' 'SELECT email FROM "Users"' 'UPDATE "Users" SET isadmin = true' 'SELECT * FROM "UserStats"' \
  'SELECT * FROM mes_applications.cle_assistant' "INSERT INTO mes_applications.cle_assistant VALUES (1, 1, 'x')" 'TRUNCATE mes_applications.cle_assistant' \
  'DROP TABLE mes_applications.cle_assistant' 'CREATE TABLE public.x (i int)' 'CREATE TABLE mes_applications.x (i int)' \
  "SELECT * FROM mes_applications.eligibles('graine-quelconque')" 'SET ROLE app' \
  "CREATE OR REPLACE FUNCTION mes_applications.synchroniser(seed text) RETURNS integer LANGUAGE sql AS 'SELECT 0'"; do
  if as pinepods_assistant -v ON_ERROR_STOP=1 -c "$denied" >/dev/null 2>&1; then fail "droit en trop : $denied"; fi
done
[ "$(sql -c "SELECT count(*) FROM information_schema.role_table_grants WHERE grantee IN ('pinepods_assistant', 'PUBLIC') AND table_schema IN ('public', 'mes_applications')")" = 0 ] ||
  fail "droit de table accorde"
[ "$(sql -c "SELECT string_agg(p.proname || '(' || pg_get_function_arguments(p.oid) || ') ' || p.prosecdef::text || ' ' || array_to_string(p.proconfig, ';'), ' | ')
  FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace WHERE n.nspname = 'mes_applications' AND has_function_privilege('pinepods_assistant', p.oid, 'EXECUTE')")" \
  = 'synchroniser(seed text) true search_path=pg_catalog, pg_temp;lock_timeout=10s' ] || fail "fonctions executables differentes"
# Objets temporaires du même nom et graine piégée : les tables publiques restent les seules touchées.
count="$(sql -c 'SELECT count(*) FROM "APIKeys"')"
as pinepods_assistant -v ON_ERROR_STOP=1 -c 'CREATE TEMP TABLE "Users" (userid int, email text)' -c 'CREATE TEMP TABLE "APIKeys" (apikeyid int)' \
  -c "SELECT mes_applications.synchroniser(repeat('T', 48))" >/dev/null || fail "objets temporaires"
[ "$(sql -c 'SELECT count(*) FROM "APIKeys"')" = "$count" ] || fail "objets temporaires pris pour les tables"
job "x'); DELETE FROM \"APIKeys\"; --$(printf 'y%.0s' {1..40})" >/dev/null || fail "graine avec apostrophe"
[ "$(sql -c 'SELECT count(*) FROM "APIKeys"')" = "$count" ] || fail "graine interpretee"
[ "$(own)" = "$(sql -c "SELECT count(*) FROM \"Users\"")" ] || fail "cle propre perdue apres graine piegee"

# `public` ouvert (restauration d'une sauvegarde de base) : rien n'est écrit tant que les droits ne sont pas reposés.
sql -c 'GRANT CREATE ON SCHEMA public TO PUBLIC'
if out="$(job "$s3" 2>&1)"; then fail "ecriture avec un schema public ouvert"; fi
grep -q 'schéma public ouvert' <<<"$out" || fail "message apres restauration : $out"
grants >/dev/null 2>&1 || fail "droits apres restauration"
job "$s3" >/dev/null || fail "tache apres restauration"

# Schéma inattendu : rien n'est écrit, la tâche échoue.
for change in 'ALTER TABLE "APIKeys" ADD COLUMN extra int|ALTER TABLE "APIKeys" DROP COLUMN extra|APIKeys' \
  'ALTER TABLE "Users" RENAME email TO parti|ALTER TABLE "Users" RENAME parti TO email|Users'; do
  IFS='|' read -r break restore table <<<"$change"
  sql -c "$break"
  snapshot="$(sql -c 'SELECT count(*) FROM "APIKeys"')"
  if out="$(job "$s2" 2>&1)"; then fail "schema change accepte ($table)"; fi
  grep -q "schéma de $table changé" <<<"$out" || fail "message de schema : $out"
  [ "$(sql -c 'SELECT count(*) FROM "APIKeys"')" = "$snapshot" ] || fail "ecriture malgre un schema inattendu"
  sql -c "$restore"
done
if grep -qE "$s1|$s2|$s3" "$work/data/server.log"; then fail "graine au journal du serveur"; fi
echo "PINEPODS_ASSISTANT=PASS"
