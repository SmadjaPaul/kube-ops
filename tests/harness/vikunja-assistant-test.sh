#!/usr/bin/env bash
# k8s/applications/catalog/vikunja/assistant.yaml : le SQL du manifeste, joué sur un PostgreSQL jetable (socket Unix, aucun
# port), droits posés par le propriétaire (`vikunja`) et inscription sous le rôle borné `vikunja_assistant`.
# La ligne inscrite est celle que Vikunja 2.8.0 attend pour le jeton que la passerelle calcule (token_sha256 = sha256 du
# jeton entier « tk_ » + sha256(graine:vikunja:sujet)) ; jamais un compte sans lien, au lien ambigu, inactif ou robot ;
# un jeton supprimé par la personne n'est jamais recréé ; rien sans graine, rien au journal du serveur ; arrêt si le schéma
# change ou si `public` est ouvert. Échoue si la version de Vikunja change : relire alors api_tokens et ses droits.
# Prérequis : binaires serveur PostgreSQL (PG_BINDIR, sinon pg_config, sinon /usr/lib/postgresql). Absents = FAIL.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../.."
dir=k8s/applications/catalog/vikunja
fail() {
  echo "VIKUNJA_ASSISTANT=FAIL $*" >&2
  exit 1
}

grep -q 'image: vikunja/vikunja:2\.8\.0@' "$dir/deployment.yaml" ||
  fail "version de Vikunja changee : relire api_tokens, HashAPIToken, les groupes de droits"
grep -qF "'sha256.encode(\"\${VIKUNJA_ASSISTANT_SEED:-absent}:vikunja:\" + jwt.sub)'" \
  k8s/applications/platform/mcp-gateway/config.yaml || fail "calcul de la passerelle different"
grep -q 'sub_mode: hashed_user_id' k8s/infrastructure/auth/authentik/extra/blueprints/apps-mcp-gateway.yaml || fail "sub_mode de la passerelle"
sub_vikunja="$(grep -c 'sub_mode' k8s/infrastructure/auth/authentik/extra/blueprints/apps-vikunja.yaml || true)"
hash_vikunja="$(grep -c 'sub_mode: hashed_user_id' k8s/infrastructure/auth/authentik/extra/blueprints/apps-vikunja.yaml || true)"
[ "$sub_vikunja" = "$hash_vikunja" ] || fail "sub_mode de Vikunja (defaut hashed_user_id attendu)"

python3 - "$dir" k8s/infrastructure/network/policies/clusterwide/allow-cluster-essentials.yaml <<'PY' || fail "manifestes"
import re, sys, yaml

docs = [d for f in ("assistant.yaml", "database.yaml") for d in yaml.safe_load_all(open(f"{sys.argv[1]}/{f}")) if d]
docs += [d for d in yaml.safe_load_all(open(sys.argv[2])) if d]
by = {(d["kind"], d["metadata"]["name"]): d for d in docs}
TACHES = {"vikunja-assistant", "vikunja-assistant-grants"}
out = []
role = by["Cluster", "vikunja-postgresql"]["spec"]["managed"]["roles"]
if [(r["name"], r.get("superuser"), r.get("createdb"), r.get("createrole"), r.get("bypassrls", False), r.get("inRoles", [])) for r in role] \
        != [("vikunja_assistant", False, False, False, False, []), ("orilue_lecture", False, False, False, False, [])]:
    out.append("role trop puissant")
sql = re.sub(r"--[^\n]*", "", by["ConfigMap", "vikunja-assistant"]["data"]["grants.sql"])
for stmt in (" ".join(x.split()) for x in sql.split(";")):
    if re.match(r"GRANT ", stmt) and "vikunja_assistant" in stmt and stmt not in (
            "GRANT CONNECT ON DATABASE vikunja TO vikunja_assistant", "GRANT USAGE ON SCHEMA mes_applications TO vikunja_assistant",
            "GRANT EXECUTE ON FUNCTION mes_applications.synchroniser(text) TO vikunja_assistant"):
        out.append(f"droit direct : {stmt}")
spec = by["CiliumNetworkPolicy", "vikunja-assistant"]["spec"]
if spec.get("ingress") != [{}] or spec.get("ingressDeny") or set(spec["endpointSelector"]["matchExpressions"][0]["values"]) != TACHES:
    out.append("entree reseau ouverte")
if [(sorted(e), [p["port"] for t in e["toPorts"] for p in t["ports"]]) for e in spec["egress"]] \
        != [(["toEndpoints", "toPorts"], ["53", "53"]), (["toEndpoints", "toPorts"], ["5432"])]:
    out.append("sortie reseau elargie")
pods = [by["Job", "vikunja-assistant-grants"]["spec"]["template"], by["CronJob", "vikunja-assistant"]["spec"]["jobTemplate"]["spec"]["template"]]
for pod in pods:
    env = {e["name"]: e.get("value") for c in pod["spec"]["containers"] for e in c["env"]}
    if env.get("PGSSLMODE") != "verify-full" or env.get("PGSSLROOTCERT") != "/ca/ca.crt":
        out.append(f"TLS non verifie : {env.get('PGSSLMODE')}")
exclus = [v for e in by["CiliumClusterwideNetworkPolicy", "clusterwide-dns-kubeapi"]["spec"]["endpointSelector"]["matchExpressions"]
          if e["key"] == "k8s:app.kubernetes.io/name" and e["operator"] == "NotIn" for v in e["values"]]
if not TACHES <= set(exclus) or {p["metadata"]["labels"]["app.kubernetes.io/name"] for p in pods} != TACHES:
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
work="$(mktemp -d /tmp/vikunja.XXXXXX)"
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
  "$bindir/psql" -X -q -tA -h "$work" -U "$role" -d vikunja "$@"
}
sql() { as vikunja -v ON_ERROR_STOP=1 "$@"; }
"$bindir/psql" -X -q -v ON_ERROR_STOP=1 -h "$work" -U postgres -d postgres \
  -c 'CREATE ROLE vikunja LOGIN' -c 'CREATE ROLE vikunja_assistant LOGIN' -c 'CREATE DATABASE vikunja OWNER vikunja'

python3 - "$dir/assistant.yaml" "$work" <<'PY'
import sys, yaml
data = next(d for d in yaml.safe_load_all(open(sys.argv[1])) if d["kind"] == "ConfigMap")["data"]
for name in ("grants.sql", "provision.sql"):
    open(f"{sys.argv[2]}/{name}", "w").write(data[name])
PY

# Tables telles que le code de Vikunja 2.8.0 les déclare (xorm), pour les colonnes lues et écrites ici.
sql <<'SQL'
CREATE TABLE users (id bigserial PRIMARY KEY, username varchar(250) NOT NULL UNIQUE, email varchar(250), status int DEFAULT 0,
  is_admin boolean NOT NULL DEFAULT false, issuer text, subject text, bot_owner_id bigint, deletion_scheduled_at timestamp);
CREATE TABLE api_tokens (id bigserial PRIMARY KEY, title text NOT NULL, token_salt text, token_hash text UNIQUE, token_last_eight varchar(8),
  token_sha256 varchar(64) UNIQUE, permissions json NOT NULL, expires_at timestamp NOT NULL, owner_id bigint NOT NULL, created timestamp NOT NULL);
CREATE TABLE tasks (id bigserial PRIMARY KEY, title text);
INSERT INTO users (username, status, is_admin, issuer, subject, bot_owner_id, deletion_scheduled_at)
SELECT n, CASE WHEN n = 'bloque' THEN 2 ELSE 0 END, n = 'chef',
  CASE WHEN n = 'autre-emetteur' THEN 'https://autre.exemple/' ELSE 'https://auth.smadja.dev/application/o/vikunja/' END,
  CASE WHEN n = 'local' THEN NULL WHEN n ~ '^jumeau' THEN repeat('a', 64) WHEN n = 'court' THEN 'court'
    ELSE encode(sha256(convert_to(n, 'UTF8')), 'hex') END,
  CASE WHEN n = 'robot' THEN 1 END, CASE WHEN n = 'parti' THEN now() + interval '30 days' END
FROM unnest(ARRAY['alice', 'bob', 'carol', 'chef', 'bloque', 'local', 'court', 'jumeau1', 'jumeau2', 'autre-emetteur', 'robot', 'parti']) AS n;
INSERT INTO api_tokens (title, token_sha256, permissions, expires_at, owner_id, created)
  SELECT 'Jeton de la personne', encode(sha256('tk_a-moi'), 'hex'), '{"tasks":["read_all","update","delete"]}'::json, now() + interval '1 year', id, now()
  FROM users WHERE username = 'alice';
SQL
grants() { as vikunja -v ON_ERROR_STOP=1 -f "$work/grants.sql"; }
grants >/dev/null
grants >/dev/null || fail "droits non rejouables"
job() { # <graine>
  ASSISTANT_KEY_SEED="$1" "$bindir/psql" -X -q -v VERBOSITY=terse -h "$work" -U vikunja_assistant -d vikunja -f "$work/provision.sql"
}
own="$(sql -c "SELECT id FROM api_tokens")"
rows() { sql -c "SELECT u.username || ' ' || k.token_sha256 FROM api_tokens k JOIN users u ON u.id = k.owner_id WHERE k.id <> $own AND k.title = 'Assistant (Mes applications)' ORDER BY 1"; }
who() { rows | cut -d' ' -f1 | tr '\n' ' '; }
want() { # <graine> <personne...> : la ligne que Vikunja attend pour le jeton que la passerelle calcule
  python3 - "$@" <<'PY'
import hashlib, sys
for name in sys.argv[2:]:
    sub = hashlib.sha256(name.encode()).hexdigest()
    token = "tk_" + hashlib.sha256(f"{sys.argv[1]}:vikunja:{sub}".encode()).hexdigest()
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
# Droits fixes : lecture, création et mise à jour des tâches, jamais de suppression, et une échéance lointaine.
[ "$(sql -c "SELECT DISTINCT permissions::jsonb::text FROM api_tokens WHERE title = 'Assistant (Mes applications)'")" = \
  '{"tasks": ["read_all", "read_one", "create", "update"], "labels": ["read_all", "create"], "projects": ["read_all", "read_one", "create"], "tasks_labels": ["read_all", "create"], "tasks_comments": ["read_all", "create"]}' ] ||
  fail "droits du jeton : $(sql -c "SELECT DISTINCT permissions::text FROM api_tokens WHERE title = 'Assistant (Mes applications)'")"
[ "$(sql -c "SELECT count(*) FROM api_tokens WHERE title = 'Assistant (Mes applications)' AND expires_at < now() + interval '50 years'")" = 0 ] || fail "echeance"
before="$(sql -c 'SELECT string_agg(id::text, chr(44) ORDER BY id) FROM api_tokens')"
job "$s1" >/dev/null
[ "$(sql -c 'SELECT string_agg(id::text, chr(44) ORDER BY id) FROM api_tokens')" = "$before" ] || fail "ligne reecrite sans raison"
[ "$(sql -c "SELECT id FROM api_tokens WHERE id = $own AND permissions::jsonb = '{\"tasks\":[\"read_all\",\"update\",\"delete\"]}'::jsonb")" = "$own" ] || fail "jeton de la personne modifie"

# Droits élargis ramenés ; jeton aux droits ramenés remplacé (jamais plus que `droits()`).
sql -c "UPDATE api_tokens SET permissions = '{\"tasks\":[\"delete\"]}'::json FROM users u WHERE u.id = owner_id AND u.username = 'alice' AND api_tokens.id <> $own"
job "$s1" >/dev/null
[ "$(rows | grep '^alice')" = "$(want "$s1" alice)" ] &&
  [ "$(sql -c "SELECT count(*) FROM api_tokens WHERE permissions::text ~ 'delete' AND id <> $own")" = 0 ] || fail "droits elargis conserves"

# bob supprime son jeton : plus jamais recréé, même après deux changements de graine. La rotation suit pour les autres.
sql -c "DELETE FROM api_tokens USING users u WHERE u.id = owner_id AND u.username = 'bob'"
for s in "$s1" "$s2" "$s3"; do
  job "$s" >/dev/null || fail "tache apres suppression"
  [ "$(who)" = "alice carol chef " ] || fail "jeton supprime recree : $(who)"
done
[ "$(rows)" = "$(want "$s3" alice carol chef)" ] || fail "rotation de la graine"

# Le lien passe à un autre compte : une seule ligne porte le jeton de ce sujet.
sql <<'SQL'
UPDATE users SET subject = NULL WHERE username = 'alice';
UPDATE users SET subject = encode(sha256(convert_to('alice', 'UTF8')), 'hex') WHERE username = 'local';
SQL
job "$s3" >/dev/null
[ "$(who)" = "carol chef local " ] || fail "lien passe a un autre compte : $(who)"
sql -c "UPDATE users SET status = 2 WHERE username = 'local'"
job "$s3" >/dev/null
[ "$(who)" = "carol chef " ] || fail "compte bloque : $(who)"
sql -c "UPDATE users SET status = 0, deletion_scheduled_at = now() + interval '1 day' WHERE username = 'local'"
job "$s3" >/dev/null
[ "$(who)" = "carol chef " ] || fail "suppression programmee : $(who)"
sql -c "DELETE FROM users WHERE username = 'local'"
job "$s3" >/dev/null || fail "suppression definitive d'un compte"
[ "$(sql -c "SELECT id FROM api_tokens WHERE id = $own AND token_sha256 = encode(sha256('tk_a-moi'), 'hex')")" = "$own" ] || fail "jeton de la personne modifie"

# Jamais de jeton pour : sans lien, sujet court, sujet partagé, autre émetteur, robot, compte bloqué, suppression programmée.
for n in local court jumeau1 jumeau2 autre-emetteur robot bloque parti; do
  [ "$(sql -c "SELECT count(*) FROM api_tokens k JOIN users u ON u.id = k.owner_id WHERE u.username = '$n'")" = 0 ] || fail "jeton pour $n"
done

# Le rôle de la tâche n'a aucun droit sur les tables : il ne crée aucun jeton lui-même.
for denied in "INSERT INTO public.api_tokens (title, token_sha256, permissions, expires_at, owner_id, created) VALUES ('x', 'x', '{}', now(), 1, now())" \
  "UPDATE public.api_tokens SET permissions = '{}'" 'DELETE FROM public.api_tokens' 'TRUNCATE public.api_tokens' 'SELECT id FROM api_tokens' \
  'SELECT id FROM users' 'UPDATE users SET is_admin = true' 'SELECT id FROM tasks' 'SELECT * FROM mes_applications.cle_assistant' \
  "INSERT INTO mes_applications.cle_assistant VALUES (1, 1, 'x')" 'TRUNCATE mes_applications.cle_assistant' \
  'DROP TABLE mes_applications.cle_assistant' 'CREATE TABLE public.x (i int)' 'CREATE TABLE mes_applications.x (i int)' \
  "SELECT * FROM mes_applications.eligibles('graine-quelconque')" 'SELECT mes_applications.droits()' 'SET ROLE vikunja' \
  "CREATE OR REPLACE FUNCTION mes_applications.synchroniser(seed text) RETURNS integer LANGUAGE sql AS 'SELECT 0'"; do
  if as vikunja_assistant -v ON_ERROR_STOP=1 -c "$denied" >/dev/null 2>&1; then fail "droit en trop : $denied"; fi
done
[ "$(sql -c "SELECT count(*) FROM information_schema.role_table_grants WHERE grantee IN ('vikunja_assistant', 'PUBLIC') AND table_schema IN ('public', 'mes_applications')")" = 0 ] ||
  fail "droit de table accorde"
[ "$(sql -c "SELECT string_agg(p.proname || '(' || pg_get_function_arguments(p.oid) || ') ' || p.prosecdef::text || ' ' || array_to_string(p.proconfig, ';'), ' | ')
  FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace WHERE n.nspname = 'mes_applications' AND has_function_privilege('vikunja_assistant', p.oid, 'EXECUTE')")" \
  = 'synchroniser(seed text) true search_path=pg_catalog, pg_temp;lock_timeout=10s' ] || fail "fonctions executables differentes"
# Objets temporaires du même nom et graine piégée : les tables publiques restent les seules touchées.
count="$(sql -c 'SELECT count(*) FROM api_tokens')"
as vikunja_assistant -v ON_ERROR_STOP=1 -c "CREATE TEMP TABLE users (id bigint, subject text)" -c "CREATE TEMP TABLE api_tokens (id bigint)" \
  -c "SELECT mes_applications.synchroniser(repeat('T', 48))" >/dev/null || fail "objets temporaires"
[ "$(sql -c 'SELECT count(*) FROM api_tokens')" = "$count" ] || fail "objets temporaires pris pour les tables"
job "x'); DELETE FROM api_tokens; --$(printf 'y%.0s' {1..40})" >/dev/null || fail "graine avec apostrophe"
[ "$(sql -c 'SELECT count(*) FROM api_tokens')" = "$count" ] || fail "graine interpretee"

# `public` ouvert (restauration d'une sauvegarde de base) : rien n'est écrit tant que les droits ne sont pas reposés.
sql -c 'GRANT CREATE ON SCHEMA public TO PUBLIC'
if out="$(job "$s3" 2>&1)"; then fail "ecriture avec un schema public ouvert"; fi
grep -q 'schéma public ouvert' <<<"$out" || fail "message apres restauration : $out"
grants >/dev/null 2>&1 || fail "droits apres restauration"
job "$s3" >/dev/null || fail "tache apres restauration"

# Schéma inattendu : rien n'est écrit, la tâche échoue.
sql -c "UPDATE users SET subject = NULL WHERE username = 'carol'"
for change in 'ALTER TABLE api_tokens ADD COLUMN extra int|ALTER TABLE api_tokens DROP COLUMN extra|api_tokens' \
  'ALTER TABLE users RENAME deletion_scheduled_at TO parti|ALTER TABLE users RENAME parti TO deletion_scheduled_at|users'; do
  IFS='|' read -r break restore table <<<"$change"
  sql -c "$break"
  snapshot="$(sql -c 'SELECT count(*) FROM api_tokens')"
  if out="$(job "$s3" 2>&1)"; then fail "schema change accepte ($table)"; fi
  grep -q "schéma de $table changé" <<<"$out" || fail "message de schema : $out"
  [ "$(sql -c 'SELECT count(*) FROM api_tokens')" = "$snapshot" ] || fail "ecriture malgre un schema inattendu"
  sql -c "$restore"
done
if grep -qE "$s1|$s2|$s3" "$work/data/server.log"; then fail "graine au journal du serveur"; fi
echo "VIKUNJA_ASSISTANT=PASS"
