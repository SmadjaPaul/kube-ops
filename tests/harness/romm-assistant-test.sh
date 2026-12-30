#!/usr/bin/env bash
# k8s/applications/games/romm/assistant.yaml : le SQL du manifeste, joué sur un PostgreSQL jetable (socket Unix, aucun
# port), droits posés par le propriétaire (`romm`) et inscription sous le rôle borné `romm_assistant`.
# La ligne inscrite est celle que RomM 5.5.2 attend pour le jeton que la passerelle calcule (client_tokens.hashed_token =
# sha256 du jeton entier « rmm_ » + sha256(graine:romm:sujet), portées de `droits()`) ; jamais un compte sans lien, au lien
# ambigu, à un autre émetteur ou désactivé ; un jeton supprimé par la personne n'est jamais recréé ; rien sans graine, rien
# au journal du serveur ; arrêt si le schéma change ou si `public` est ouvert. Échoue si la version de RomM change : relire
# alors client_tokens et hash_client_token.
# Prérequis : binaires serveur PostgreSQL (PG_BINDIR, sinon pg_config, sinon /usr/lib/postgresql). Absents = FAIL.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../.."
dir=k8s/applications/games/romm
fail() {
  echo "ROMM_ASSISTANT=FAIL $*" >&2
  exit 1
}

grep -q 'image: ghcr.io/rommapp/romm:5\.5\.2@' "$dir/deployment.yaml" ||
  fail "version de RomM changee : relire client_tokens, hash_client_token, les portees"
grep -qF "'\"rmm_\" + sha256.encode(\"\${ROMM_ASSISTANT_SEED:-absent}:romm:\" + jwt.sub)'" \
  k8s/applications/platform/mcp-gateway/config.yaml || fail "calcul de la passerelle different"
grep -q 'sub_mode: hashed_user_id' k8s/infrastructure/auth/authentik/extra/blueprints/apps-mcp-gateway.yaml || fail "sub_mode de la passerelle"
sub_romm="$(grep -c 'sub_mode' k8s/infrastructure/auth/authentik/extra/blueprints/apps-romm.yaml || true)"
hash_romm="$(grep -c 'sub_mode: hashed_user_id' k8s/infrastructure/auth/authentik/extra/blueprints/apps-romm.yaml || true)"
[ "$sub_romm" = "$hash_romm" ] || fail "sub_mode de RomM (defaut hashed_user_id attendu)"

python3 - "$dir" k8s/infrastructure/network/policies/clusterwide/allow-cluster-essentials.yaml <<'PY' || fail "manifestes"
import re, sys, yaml

docs = [d for f in ("assistant.yaml", "database.yaml") for d in yaml.safe_load_all(open(f"{sys.argv[1]}/{f}")) if d]
docs += [d for d in yaml.safe_load_all(open(sys.argv[2])) if d]
by = {(d["kind"], d["metadata"]["name"]): d for d in docs}
CLES = {"romm-assistant", "romm-assistant-grants"}
out = []
role = by["Cluster", "romm-postgresql"]["spec"]["managed"]["roles"]
if [(r["name"], r.get("superuser"), r.get("createdb"), r.get("createrole"), r.get("bypassrls", False), r.get("inRoles", [])) for r in role] \
        != [("romm_assistant", False, False, False, False, [])]:
    out.append("role trop puissant")
sql = re.sub(r"--[^\n]*", "", by["ConfigMap", "romm-assistant"]["data"]["grants.sql"])
for stmt in (" ".join(x.split()) for x in sql.split(";")):
    if re.match(r"GRANT ", stmt) and "romm_assistant" in stmt and stmt not in (
            "GRANT CONNECT ON DATABASE romm TO romm_assistant", "GRANT USAGE ON SCHEMA mes_applications TO romm_assistant",
            "GRANT EXECUTE ON FUNCTION mes_applications.synchroniser(text) TO romm_assistant"):
        out.append(f"droit direct : {stmt}")
spec = by["CiliumNetworkPolicy", "romm-assistant"]["spec"]
if spec.get("ingress") != [{}] or spec.get("ingressDeny") or set(spec["endpointSelector"]["matchExpressions"][0]["values"]) != CLES:
    out.append("entree reseau ouverte")
if [(sorted(e), [p["port"] for t in e["toPorts"] for p in t["ports"]]) for e in spec["egress"]] \
        != [(["toEndpoints", "toPorts"], ["53", "53"]), (["toEndpoints", "toPorts"], ["5432"])]:
    out.append("sortie reseau elargie")
pods = [by["Job", "romm-assistant-grants"]["spec"]["template"], by["CronJob", "romm-assistant"]["spec"]["jobTemplate"]["spec"]["template"]]
for pod in pods:
    env = {e["name"]: e.get("value") for c in pod["spec"]["containers"] for e in c["env"]}
    if env.get("PGSSLMODE") != "verify-full" or env.get("PGSSLROOTCERT") != "/ca/ca.crt":
        out.append(f"TLS non verifie : {env.get('PGSSLMODE')}")
exclus = [v for e in by["CiliumClusterwideNetworkPolicy", "clusterwide-dns-kubeapi"]["spec"]["endpointSelector"]["matchExpressions"]
          if e["key"] == "k8s:app.kubernetes.io/name" and e["operator"] == "NotIn" for v in e["values"]]
if not CLES <= set(exclus) or {p["metadata"]["labels"]["app.kubernetes.io/name"] for p in pods} != CLES:
    out.append("sortie clusterwide heritee (DNS *, API Kubernetes, 10.0.0.0/8)")
if out:
    sys.exit("; ".join(out))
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
work="$(mktemp -d /tmp/romm.XXXXXX)"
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
  "$bindir/psql" -X -q -tA -h "$work" -U "$role" -d romm "$@"
}
sql() { as romm -v ON_ERROR_STOP=1 "$@"; }
"$bindir/psql" -X -q -v ON_ERROR_STOP=1 -h "$work" -U postgres -d postgres \
  -c 'CREATE ROLE romm LOGIN' -c 'CREATE ROLE romm_assistant LOGIN' -c 'CREATE DATABASE romm OWNER romm'

python3 - "$dir/assistant.yaml" "$work" <<'PY'
import sys, yaml
data = next(d for d in yaml.safe_load_all(open(sys.argv[1])) if d["kind"] == "ConfigMap")["data"]
for name in ("grants.sql", "provision.sql"):
    open(f"{sys.argv[2]}/{name}", "w").write(data[name])
PY

# Tables telles que le code de RomM 5.5.2 les déclare, pour les colonnes lues et écrites ici.
sql <<'SQL'
CREATE TABLE users (id serial PRIMARY KEY, username varchar(255) NOT NULL UNIQUE, email varchar(255), oidc_issuer text, oidc_sub text,
  enabled boolean NOT NULL DEFAULT true, role text NOT NULL DEFAULT 'viewer');
CREATE TABLE client_tokens (id serial PRIMARY KEY, user_id integer NOT NULL REFERENCES users (id) ON DELETE CASCADE, name varchar(255) NOT NULL,
  hashed_token varchar(64) NOT NULL UNIQUE, scopes varchar(1000) NOT NULL, expires_at timestamptz, last_used_at timestamptz, device_id varchar(255),
  created_at timestamptz NOT NULL DEFAULT now(), updated_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE roms (id serial PRIMARY KEY, name text);
INSERT INTO users (username, enabled, role, oidc_issuer, oidc_sub)
SELECT n, n <> 'bloque', CASE WHEN n = 'chef' THEN 'admin' ELSE 'viewer' END,
  CASE WHEN n = 'autre-emetteur' THEN 'https://autre.exemple/' WHEN n = 'local' THEN NULL ELSE 'https://auth.smadja.dev/application/o/romm/' END,
  CASE WHEN n = 'local' THEN NULL WHEN n ~ '^jumeau' THEN repeat('a', 64) WHEN n = 'court' THEN 'court'
    ELSE encode(sha256(convert_to(n, 'UTF8')), 'hex') END
FROM unnest(ARRAY['alice', 'bob', 'carol', 'chef', 'bloque', 'local', 'court', 'jumeau1', 'jumeau2', 'autre-emetteur']) AS n;
INSERT INTO client_tokens (user_id, name, hashed_token, scopes)
  SELECT id, 'Jeton de la personne', encode(sha256('rmm_a-moi'), 'hex'), 'me.read roms.read users.write' FROM users WHERE username = 'alice';
SQL
grants() { as romm -v ON_ERROR_STOP=1 -f "$work/grants.sql"; }
grants >/dev/null
grants >/dev/null || fail "droits non rejouables"
job() { # <graine>
  ASSISTANT_KEY_SEED="$1" "$bindir/psql" -X -q -v VERBOSITY=terse -h "$work" -U romm_assistant -d romm -f "$work/provision.sql"
}
own="$(sql -c "SELECT id FROM client_tokens")"
rows() { sql -c "SELECT u.username || ' ' || k.hashed_token FROM client_tokens k JOIN users u ON u.id = k.user_id WHERE k.id <> $own AND k.name = 'Assistant (Mes applications)' ORDER BY 1"; }
who() { rows | cut -d' ' -f1 | tr '\n' ' '; }
want() { # <graine> <personne...> : la ligne que RomM attend pour le jeton que la passerelle calcule
  python3 - "$@" <<'PY'
import hashlib, sys
for name in sys.argv[2:]:
    sub = hashlib.sha256(name.encode()).hexdigest()
    token = "rmm_" + hashlib.sha256(f"{sys.argv[1]}:romm:{sub}".encode()).hexdigest()
    print(f"{name} {hashlib.sha256(token.encode()).hexdigest()}")
PY
}
s1="$(printf 'S%.0s' {1..48})" s2="$(printf 'R%.0s' {1..48})" s3="$(printf 'T%.0s' {1..48})"

for absent in "" absent "$(printf 'x%.0s' {1..31})"; do
  if job "$absent" >/dev/null 2>&1; then fail "tache acceptee sans graine"; fi
  [ -z "$(rows)" ] || fail "jeton inscrit sans graine"
done
job "$s1" >/dev/null || fail "inscription"
[ "$(rows)" = "$(want "$s1" alice bob carol chef)" ] || fail "comptes ou empreintes inattendus : $(who)"
# Portées fixes : jamais d'écriture sur les jeux, d'utilisateurs ni de tâches ; jeton sans échéance.
[ "$(sql -c "SELECT DISTINCT scopes FROM client_tokens WHERE name = 'Assistant (Mes applications)'")" = \
  'me.read roms.read platforms.read firmware.read collections.read assets.read roms.user.read roms.user.write collections.write assets.write' ] ||
  fail "portees du jeton : $(sql -c "SELECT DISTINCT scopes FROM client_tokens WHERE name = 'Assistant (Mes applications)'")"
[ "$(sql -c "SELECT count(*) FROM client_tokens WHERE name = 'Assistant (Mes applications)' AND expires_at IS NOT NULL")" = 0 ] || fail "echeance"
[ "$(sql -c "SELECT count(*) FROM client_tokens WHERE name = 'Assistant (Mes applications)' AND device_id IS NOT NULL")" = 0 ] || fail "jeton lie a un appareil"
before="$(sql -c 'SELECT string_agg(id::text, chr(44) ORDER BY id) FROM client_tokens')"
job "$s1" >/dev/null
[ "$(sql -c 'SELECT string_agg(id::text, chr(44) ORDER BY id) FROM client_tokens')" = "$before" ] || fail "ligne reecrite sans raison"
[ "$(sql -c "SELECT id FROM client_tokens WHERE id = $own AND scopes = 'me.read roms.read users.write'")" = "$own" ] || fail "jeton de la personne modifie"

# Portées élargies ramenées : le jeton est remplacé (jamais plus que `droits()`).
sql -c "UPDATE client_tokens SET scopes = scopes || ' users.write roms.write' FROM users u WHERE u.id = user_id AND u.username = 'alice' AND client_tokens.id <> $own"
job "$s1" >/dev/null
[ "$(rows | grep '^alice')" = "$(want "$s1" alice)" ] &&
  [ "$(sql -c "SELECT count(*) FROM client_tokens WHERE scopes ~ 'users|roms.write' AND id <> $own")" = 0 ] || fail "portees elargies conservees"

# bob supprime son jeton : plus jamais recréé, même après deux changements de graine. La rotation suit pour les autres.
sql -c "DELETE FROM client_tokens USING users u WHERE u.id = user_id AND u.username = 'bob'"
for s in "$s1" "$s2" "$s3"; do
  job "$s" >/dev/null || fail "tache apres suppression"
  [ "$(who)" = "alice carol chef " ] || fail "jeton supprime recree : $(who)"
done
[ "$(rows)" = "$(want "$s3" alice carol chef)" ] || fail "rotation de la graine"

# Le lien passe à un autre compte : une seule ligne porte le jeton de ce sujet.
sql <<'SQL'
UPDATE users SET oidc_sub = NULL WHERE username = 'alice';
UPDATE users SET oidc_sub = encode(sha256(convert_to('alice', 'UTF8')), 'hex'), oidc_issuer = 'https://auth.smadja.dev/application/o/romm/' WHERE username = 'local';
SQL
job "$s3" >/dev/null
[ "$(who)" = "carol chef local " ] || fail "lien passe a un autre compte : $(who)"
sql -c "UPDATE users SET enabled = false WHERE username = 'local'"
job "$s3" >/dev/null
[ "$(who)" = "carol chef " ] || fail "compte desactive : $(who)"
sql -c "DELETE FROM users WHERE username = 'local'"
job "$s3" >/dev/null || fail "suppression d'un compte"
[ "$(sql -c "SELECT id FROM client_tokens WHERE id = $own AND hashed_token = encode(sha256('rmm_a-moi'), 'hex')")" = "$own" ] || fail "jeton de la personne modifie"

# Jamais de jeton pour : sans lien, sujet court, sujet partagé, autre émetteur, compte désactivé.
for n in local court jumeau1 jumeau2 autre-emetteur bloque; do
  [ "$(sql -c "SELECT count(*) FROM client_tokens k JOIN users u ON u.id = k.user_id WHERE u.username = '$n'")" = 0 ] || fail "jeton pour $n"
done

# Le rôle de la tâche n'a aucun droit sur les tables : il ne crée aucun jeton lui-même.
for denied in "INSERT INTO public.client_tokens (user_id, name, hashed_token, scopes) VALUES (1, 'x', 'x', 'users.write')" \
  "UPDATE public.client_tokens SET scopes = 'users.write'" 'DELETE FROM public.client_tokens' 'TRUNCATE public.client_tokens' 'SELECT id FROM client_tokens' \
  'SELECT id FROM users' "UPDATE users SET role = 'admin'" 'SELECT id FROM roms' 'SELECT * FROM mes_applications.cle_assistant' \
  "INSERT INTO mes_applications.cle_assistant VALUES (1, 1, 'x')" 'TRUNCATE mes_applications.cle_assistant' \
  'DROP TABLE mes_applications.cle_assistant' 'CREATE TABLE public.x (i int)' 'CREATE TABLE mes_applications.x (i int)' \
  "SELECT * FROM mes_applications.eligibles('graine-quelconque')" 'SELECT mes_applications.droits()' 'SET ROLE romm' \
  "CREATE OR REPLACE FUNCTION mes_applications.synchroniser(seed text) RETURNS integer LANGUAGE sql AS 'SELECT 0'"; do
  if as romm_assistant -v ON_ERROR_STOP=1 -c "$denied" >/dev/null 2>&1; then fail "droit en trop : $denied"; fi
done
[ "$(sql -c "SELECT count(*) FROM information_schema.role_table_grants WHERE grantee IN ('romm_assistant', 'PUBLIC') AND table_schema IN ('public', 'mes_applications')")" = 0 ] ||
  fail "droit de table accorde"
[ "$(sql -c "SELECT string_agg(p.proname || '(' || pg_get_function_arguments(p.oid) || ') ' || p.prosecdef::text || ' ' || array_to_string(p.proconfig, ';'), ' | ')
  FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace WHERE n.nspname = 'mes_applications' AND has_function_privilege('romm_assistant', p.oid, 'EXECUTE')")" \
  = 'synchroniser(seed text) true search_path=pg_catalog, pg_temp;lock_timeout=10s' ] || fail "fonctions executables differentes"
# Objets temporaires du même nom et graine piégée : les tables publiques restent les seules touchées.
count="$(sql -c 'SELECT count(*) FROM client_tokens')"
as romm_assistant -v ON_ERROR_STOP=1 -c "CREATE TEMP TABLE users (id int, oidc_sub text)" -c "CREATE TEMP TABLE client_tokens (id int)" \
  -c "SELECT mes_applications.synchroniser(repeat('T', 48))" >/dev/null || fail "objets temporaires"
[ "$(sql -c 'SELECT count(*) FROM client_tokens')" = "$count" ] || fail "objets temporaires pris pour les tables"
job "x'); DELETE FROM client_tokens; --$(printf 'y%.0s' {1..40})" >/dev/null || fail "graine avec apostrophe"
[ "$(sql -c 'SELECT count(*) FROM client_tokens')" = "$count" ] || fail "graine interpretee"

# `public` ouvert (restauration d'une sauvegarde de base) : rien n'est écrit tant que les droits ne sont pas reposés.
sql -c 'GRANT CREATE ON SCHEMA public TO PUBLIC'
if out="$(job "$s3" 2>&1)"; then fail "ecriture avec un schema public ouvert"; fi
grep -q 'schéma public ouvert' <<<"$out" || fail "message apres restauration : $out"
grants >/dev/null 2>&1 || fail "droits apres restauration"
job "$s3" >/dev/null || fail "tache apres restauration"

# Schéma inattendu : rien n'est écrit, la tâche échoue.
sql -c "UPDATE users SET oidc_sub = NULL WHERE username = 'carol'"
for change in 'ALTER TABLE client_tokens ADD COLUMN extra int|ALTER TABLE client_tokens DROP COLUMN extra|client_tokens' \
  'ALTER TABLE users RENAME oidc_sub TO parti|ALTER TABLE users RENAME parti TO oidc_sub|users'; do
  IFS='|' read -r break restore table <<<"$change"
  sql -c "$break"
  snapshot="$(sql -c 'SELECT count(*) FROM client_tokens')"
  if out="$(job "$s3" 2>&1)"; then fail "schema change accepte ($table)"; fi
  grep -q "schéma de $table changé" <<<"$out" || fail "message de schema : $out"
  [ "$(sql -c 'SELECT count(*) FROM client_tokens')" = "$snapshot" ] || fail "ecriture malgre un schema inattendu"
  sql -c "$restore"
done
if grep -qE "$s1|$s2|$s3" "$work/data/server.log"; then fail "graine au journal du serveur"; fi
echo "ROMM_ASSISTANT=PASS"
