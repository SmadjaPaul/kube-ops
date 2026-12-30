#!/usr/bin/env bash
# k8s/applications/media/polyfin/assistant.yaml : le SQL du manifeste, joué sur un PostgreSQL jetable (socket Unix, aucun
# port), droits posés par le propriétaire (`polyfin`) et inscription sous le rôle borné `polyfin_assistant`.
# La ligne inscrite est celle que Polyfin 0.174.0 attend pour le mot de passe d'application que la passerelle calcule
# (app_links.secret_hash = sha256 des 16 premiers caractères hexadécimaux de sha256(graine:polyfin:sujet)) ; jamais un compte
# sans lien, au lien ambigu, désactivé ou sans le droit `subsonic_apps` ; un lien supprimé par la personne n'est jamais
# recréé, mais un droit retiré puis rendu réinscrit ; rien sans graine, rien au journal du serveur ; arrêt si le schéma
# change ou si `public` est ouvert. Échoue si la version de Polyfin change : relire app_links, AppLinkByToken, MayLinkApps.
# Prérequis : binaires serveur PostgreSQL (PG_BINDIR, sinon pg_config, sinon /usr/lib/postgresql). Absents = FAIL.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../.."
dir=k8s/applications/media/polyfin
fail() {
  echo "POLYFIN_ASSISTANT=FAIL $*" >&2
  exit 1
}

grep -q 'image: ghcr.io/moodiness/polyfin:0\.174\.' "$dir/deployment.yaml" ||
  fail "version de Polyfin changee : relire app_links, CanonicalAppPassword, AppLinkByToken, MayLinkApps"
grep -qF "'sha256.encode(\"\${POLYFIN_ASSISTANT_SEED:-absent}:polyfin:\" + jwt.sub).substring(0, 16)'" \
  k8s/applications/platform/mcp-gateway/config.yaml || fail "calcul de la passerelle different"
grep -q 'sub_mode: hashed_user_id' k8s/infrastructure/auth/authentik/extra/blueprints/apps-mcp-gateway.yaml || fail "sub_mode de la passerelle"
grep -q 'sub_mode: hashed_user_id' k8s/infrastructure/auth/authentik/extra/blueprints/apps-polyfin.yaml || fail "sub_mode de Polyfin"

python3 - "$dir" k8s/infrastructure/network/policies/clusterwide/allow-cluster-essentials.yaml <<'PY' || fail "manifestes"
import re, sys, yaml

docs = [d for f in ("assistant.yaml", "cluster.yaml") for d in yaml.safe_load_all(open(f"{sys.argv[1]}/{f}")) if d]
docs += [d for d in yaml.safe_load_all(open(sys.argv[2])) if d]
by = {(d["kind"], d["metadata"]["name"]): d for d in docs}
TACHES = {"polyfin-assistant", "polyfin-assistant-grants"}
out = []
role = by["Cluster", "polyfin-db"]["spec"]["managed"]["roles"]
if [(r["name"], r.get("superuser"), r.get("createdb"), r.get("createrole"), r.get("bypassrls", False), r.get("inRoles", [])) for r in role] \
        != [("polyfin_assistant", False, False, False, False, [])]:
    out.append("role trop puissant")
sql = re.sub(r"--[^\n]*", "", by["ConfigMap", "polyfin-assistant"]["data"]["grants.sql"])
for stmt in (" ".join(x.split()) for x in sql.split(";")):
    if re.match(r"GRANT ", stmt) and "polyfin_assistant" in stmt and stmt not in (
            "GRANT CONNECT ON DATABASE polyfin TO polyfin_assistant", "GRANT USAGE ON SCHEMA mes_applications TO polyfin_assistant",
            "GRANT EXECUTE ON FUNCTION mes_applications.synchroniser(text) TO polyfin_assistant"):
        out.append(f"droit direct : {stmt}")
spec = by["CiliumNetworkPolicy", "polyfin-assistant"]["spec"]
if spec.get("ingress") != [{}] or spec.get("ingressDeny") or set(spec["endpointSelector"]["matchExpressions"][0]["values"]) != TACHES:
    out.append("entree reseau ouverte")
if [(sorted(e), [p["port"] for t in e["toPorts"] for p in t["ports"]]) for e in spec["egress"]] \
        != [(["toEndpoints", "toPorts"], ["53", "53"]), (["toEndpoints", "toPorts"], ["5432"])]:
    out.append("sortie reseau elargie")
pods = [by["Job", "polyfin-assistant-grants"]["spec"]["template"], by["CronJob", "polyfin-assistant"]["spec"]["jobTemplate"]["spec"]["template"]]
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
work="$(mktemp -d /tmp/polyfin.XXXXXX)"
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
  "$bindir/psql" -X -q -tA -h "$work" -U "$role" -d polyfin "$@"
}
sql() { as polyfin -v ON_ERROR_STOP=1 "$@"; }
"$bindir/psql" -X -q -v ON_ERROR_STOP=1 -h "$work" -U postgres -d postgres \
  -c 'CREATE ROLE polyfin LOGIN' -c 'CREATE ROLE polyfin_assistant LOGIN' -c 'CREATE DATABASE polyfin OWNER polyfin'

python3 - "$dir/assistant.yaml" "$work" <<'PY'
import sys, yaml
data = next(d for d in yaml.safe_load_all(open(sys.argv[1])) if d["kind"] == "ConfigMap")["data"]
for name in ("grants.sql", "provision.sql"):
    open(f"{sys.argv[2]}/{name}", "w").write(data[name])
PY

# Tables telles que Polyfin 0.174.0 les déclare (migrations 0002, 0170, 0305, 0312), pour les colonnes lues et écrites ici.
sql <<'SQL'
CREATE TABLE settings (singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton), subsonic_apps boolean NOT NULL DEFAULT false);
INSERT INTO settings DEFAULT VALUES;
CREATE TABLE users (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), name text NOT NULL UNIQUE, is_disabled boolean NOT NULL DEFAULT false,
  subsonic_apps boolean NOT NULL DEFAULT false, provider_issuer text, provider_subject text,
  CONSTRAINT users_provider_check CHECK ((provider_issuer IS NULL) = (provider_subject IS NULL)));
CREATE TABLE app_links (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), user_id uuid NOT NULL REFERENCES users (id) ON DELETE CASCADE,
  kind text NOT NULL CHECK (kind IN ('iptv', 'stremio', 'subsonic', 'xtream')), name text NOT NULL CHECK (name <> '' AND char_length(name) <= 64),
  secret_hash bytea NOT NULL CHECK (length(secret_hash) = 32), created_at timestamptz NOT NULL DEFAULT now(), last_used_at timestamptz,
  password text, user_name text,
  CONSTRAINT app_links_password_check CHECK ((kind = 'subsonic') = (password IS NOT NULL AND password <> '')),
  CONSTRAINT app_links_user_name_check CHECK ((kind = 'xtream') = (user_name IS NOT NULL AND user_name <> '')));
CREATE UNIQUE INDEX app_links_subsonic_secret ON app_links (secret_hash) WHERE kind = 'subsonic';
CREATE TABLE media (id bigserial PRIMARY KEY, title text);
INSERT INTO users (name, is_disabled, subsonic_apps, provider_issuer, provider_subject)
SELECT n, n = 'bloque', n NOT IN ('sans-droit', 'jumeau-droit'),
  CASE WHEN n = 'local' THEN NULL WHEN n = 'autre-emetteur' THEN 'https://autre.exemple/' ELSE 'https://auth.smadja.dev/application/o/polyfin/' END,
  CASE WHEN n = 'local' THEN NULL WHEN n ~ '^jumeau' THEN repeat('a', 64) WHEN n = 'court' THEN 'court'
    ELSE encode(sha256(convert_to(n, 'UTF8')), 'hex') END
FROM unnest(ARRAY['alice', 'bob', 'carol', 'chef', 'bloque', 'local', 'court', 'jumeau1', 'jumeau2', 'autre-emetteur', 'sans-droit']) AS n;
-- Le lien de la personne elle-même (un mot de passe d'application qu'elle a fait) : jamais touché.
INSERT INTO app_links (user_id, kind, name, secret_hash, password)
  SELECT id, 'subsonic', 'Mon telephone', sha256('abcdefgh12345678'), 'scelle' FROM users WHERE name = 'alice';
SQL
grants() { as polyfin -v ON_ERROR_STOP=1 -f "$work/grants.sql"; }
grants >/dev/null
grants >/dev/null || fail "droits non rejouables"
job() { # <graine>
  ASSISTANT_KEY_SEED="$1" "$bindir/psql" -X -q -v VERBOSITY=terse -h "$work" -U polyfin_assistant -d polyfin -f "$work/provision.sql"
}
rows() { sql -c "SELECT u.name || ' ' || encode(l.secret_hash, 'hex') FROM app_links l JOIN users u ON u.id = l.user_id WHERE l.name = 'Assistant (Mes applications)' ORDER BY 1"; }
who() { rows | cut -d' ' -f1 | tr '\n' ' '; }
want() { # <graine> <personne...> : la ligne que Polyfin attend pour le mot de passe que la passerelle calcule
  python3 - "$@" <<'PY'
import hashlib, sys
for name in sys.argv[2:]:
    sub = hashlib.sha256(name.encode()).hexdigest()
    password = hashlib.sha256(f"{sys.argv[1]}:polyfin:{sub}".encode()).hexdigest()[:16]
    print(f"{name} {hashlib.sha256(password.encode()).hexdigest()}")
PY
}
s1="$(printf 'S%.0s' {1..48})" s2="$(printf 'R%.0s' {1..48})" s3="$(printf 'T%.0s' {1..48})"

# Réglage du serveur fermé (défaut) : aucun lien, même pour qui a le droit.
for absent in "" absent "$(printf 'x%.0s' {1..31})"; do
  if job "$absent" >/dev/null 2>&1; then fail "tache acceptee sans graine"; fi
  [ -z "$(rows)" ] || fail "lien inscrit sans graine"
done
job "$s1" >/dev/null || fail "tache serveur ferme"
[ -z "$(rows)" ] || fail "lien inscrit alors que les applications de musique sont fermees"
sql -c "UPDATE settings SET subsonic_apps = true"
job "$s1" >/dev/null || fail "inscription"
[ "$(rows)" = "$(want "$s1" alice bob carol chef)" ] || fail "comptes ou empreintes inattendus : $(who)"
# Forme du mot de passe : 16 symboles de l'alphabet de Polyfin (CanonicalAppPassword), sans i, l, o, u.
python3 - "$s1" <<'PY' || fail "le mot de passe calcule n'est pas un mot de passe d'application valide"
import hashlib, re, sys
sub = hashlib.sha256(b"alice").hexdigest()
pw = hashlib.sha256(f"{sys.argv[1]}:polyfin:{sub}".encode()).hexdigest()[:16]
assert re.fullmatch(r"[0-9abcdefghjkmnpqrstvwxyz]{16}", pw) and len(pw) == 16
PY
[ "$(sql -c "SELECT count(*) FROM app_links WHERE name = 'Assistant (Mes applications)' AND (kind <> 'subsonic' OR user_name IS NOT NULL OR password IS NULL OR password = '')")" = 0 ] || fail "ligne mal formee"
before="$(sql -c 'SELECT string_agg(id::text, chr(44) ORDER BY id) FROM app_links')"
job "$s1" >/dev/null
[ "$(sql -c 'SELECT string_agg(id::text, chr(44) ORDER BY id) FROM app_links')" = "$before" ] || fail "ligne reecrite sans raison"
[ "$(sql -c "SELECT count(*) FROM app_links WHERE name = 'Mon telephone' AND secret_hash = sha256('abcdefgh12345678')")" = 1 ] || fail "lien de la personne modifie"

# bob supprime son lien : plus jamais recréé, même après deux changements de graine. La rotation suit pour les autres.
sql -c "DELETE FROM app_links USING users u WHERE u.id = user_id AND u.name = 'bob' AND app_links.name = 'Assistant (Mes applications)'"
for s in "$s1" "$s2" "$s3"; do
  job "$s" >/dev/null || fail "tache apres suppression"
  [ "$(who)" = "alice carol chef " ] || fail "lien supprime recree : $(who)"
done
[ "$(rows)" = "$(want "$s3" alice carol chef)" ] || fail "rotation de la graine"

# Droit retiré : Polyfin supprime les liens de la personne ; le droit rendu, le lien est réinscrit.
sql -c "UPDATE users SET subsonic_apps = false WHERE name = 'carol'; DELETE FROM app_links USING users u WHERE u.id = user_id AND u.name = 'carol'"
job "$s3" >/dev/null
[ "$(who)" = "alice chef " ] || fail "droit retire : $(who)"
sql -c "UPDATE users SET subsonic_apps = true WHERE name = 'carol'"
job "$s3" >/dev/null
[ "$(who)" = "alice carol chef " ] || fail "droit rendu non reinscrit : $(who)"
# Droit retiré mais lien encore là : retiré par la tâche.
sql -c "UPDATE users SET subsonic_apps = false WHERE name = 'chef'"
job "$s3" >/dev/null
[ "$(who)" = "alice carol " ] || fail "lien d'un compte sans droit conserve : $(who)"
sql -c "UPDATE users SET subsonic_apps = true WHERE name = 'chef'"
job "$s3" >/dev/null
[ "$(who)" = "alice carol chef " ] || fail "chef non reinscrit"

# Le lien passe à un autre compte : une seule ligne porte le mot de passe de ce sujet.
sql <<'SQL'
UPDATE users SET provider_issuer = NULL, provider_subject = NULL WHERE name = 'alice';
UPDATE users SET provider_issuer = 'https://auth.smadja.dev/application/o/polyfin/', provider_subject = encode(sha256(convert_to('alice', 'UTF8')), 'hex'),
  subsonic_apps = true WHERE name = 'local';
SQL
job "$s3" >/dev/null
[ "$(who)" = "carol chef local " ] || fail "lien passe a un autre compte : $(who)"
sql -c "UPDATE users SET is_disabled = true WHERE name = 'local'"
job "$s3" >/dev/null
[ "$(who)" = "carol chef " ] || fail "compte desactive : $(who)"
sql -c "DELETE FROM users WHERE name = 'local'"
job "$s3" >/dev/null || fail "suppression definitive d'un compte"

# Jamais de lien pour : sans lien, sujet court, sujet partagé, autre émetteur, compte désactivé, sans droit.
for n in local court jumeau1 jumeau2 autre-emetteur bloque sans-droit; do
  [ "$(sql -c "SELECT count(*) FROM app_links l JOIN users u ON u.id = l.user_id WHERE u.name = '$n'")" = 0 ] || fail "lien pour $n"
done

# Le rôle de la tâche n'a aucun droit sur les tables : il ne crée aucun lien lui-même.
for denied in "INSERT INTO public.app_links (user_id, kind, name, secret_hash, password) SELECT id, 'subsonic', 'x', sha256('x'), 'x' FROM users LIMIT 1" \
  "UPDATE public.app_links SET name = 'x'" 'DELETE FROM public.app_links' 'TRUNCATE public.app_links' 'SELECT id FROM app_links' \
  'SELECT id FROM users' 'UPDATE settings SET subsonic_apps = true' 'UPDATE users SET subsonic_apps = true' 'SELECT id FROM media' 'SELECT * FROM mes_applications.cle_assistant' \
  "INSERT INTO mes_applications.cle_assistant VALUES (gen_random_uuid(), gen_random_uuid(), 'x')" 'TRUNCATE mes_applications.cle_assistant' \
  'DROP TABLE mes_applications.cle_assistant' 'CREATE TABLE public.x (i int)' 'CREATE TABLE mes_applications.x (i int)' \
  "SELECT * FROM mes_applications.eligibles('graine-quelconque')" 'SET ROLE polyfin' \
  "CREATE OR REPLACE FUNCTION mes_applications.synchroniser(seed text) RETURNS integer LANGUAGE sql AS 'SELECT 0'"; do
  if as polyfin_assistant -v ON_ERROR_STOP=1 -c "$denied" >/dev/null 2>&1; then fail "droit en trop : $denied"; fi
done
[ "$(sql -c "SELECT count(*) FROM information_schema.role_table_grants WHERE grantee IN ('polyfin_assistant', 'PUBLIC') AND table_schema IN ('public', 'mes_applications')")" = 0 ] ||
  fail "droit de table accorde"
[ "$(sql -c "SELECT string_agg(p.proname || '(' || pg_get_function_arguments(p.oid) || ') ' || p.prosecdef::text || ' ' || array_to_string(p.proconfig, ';'), ' | ')
  FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace WHERE n.nspname = 'mes_applications' AND has_function_privilege('polyfin_assistant', p.oid, 'EXECUTE')")" \
  = 'synchroniser(seed text) true search_path=pg_catalog, pg_temp;lock_timeout=10s' ] || fail "fonctions executables differentes"
# Objets temporaires du même nom et graine piégée : les tables publiques restent les seules touchées.
count="$(sql -c 'SELECT count(*) FROM app_links')"
as polyfin_assistant -v ON_ERROR_STOP=1 -c "CREATE TEMP TABLE users (id uuid, provider_subject text)" -c "CREATE TEMP TABLE app_links (id uuid)" \
  -c "SELECT mes_applications.synchroniser(repeat('T', 48))" >/dev/null || fail "objets temporaires"
[ "$(sql -c 'SELECT count(*) FROM app_links')" = "$count" ] || fail "objets temporaires pris pour les tables"
job "x'); DELETE FROM app_links; --$(printf 'y%.0s' {1..40})" >/dev/null || fail "graine avec apostrophe"
[ "$(sql -c 'SELECT count(*) FROM app_links')" = "$count" ] || fail "graine interpretee"

# `public` ouvert (restauration d'une sauvegarde de base) : rien n'est écrit tant que les droits ne sont pas reposés.
sql -c 'GRANT CREATE ON SCHEMA public TO PUBLIC'
if out="$(job "$s3" 2>&1)"; then fail "ecriture avec un schema public ouvert"; fi
grep -q 'schéma public ouvert' <<<"$out" || fail "message apres restauration : $out"
grants >/dev/null 2>&1 || fail "droits apres restauration"
job "$s3" >/dev/null || fail "tache apres restauration"

# Schéma inattendu : rien n'est écrit, la tâche échoue.
sql -c "UPDATE users SET provider_issuer = NULL, provider_subject = NULL WHERE name = 'carol'"
for change in 'ALTER TABLE app_links RENAME secret_hash TO empreinte|ALTER TABLE app_links RENAME empreinte TO secret_hash' \
  'ALTER TABLE users RENAME subsonic_apps TO droit|ALTER TABLE users RENAME droit TO subsonic_apps'; do
  IFS='|' read -r break restore <<<"$change"
  sql -c "$break"
  snapshot="$(sql -c 'SELECT count(*) FROM app_links')"
  if out="$(job "$s3" 2>&1)"; then fail "schema change accepte"; fi
  grep -q "schéma de Polyfin changé" <<<"$out" || fail "message de schema : $out"
  [ "$(sql -c 'SELECT count(*) FROM app_links')" = "$snapshot" ] || fail "ecriture malgre un schema inattendu"
  sql -c "$restore"
done
if grep -qE "$s1|$s2|$s3" "$work/data/server.log"; then fail "graine au journal du serveur"; fi
echo "POLYFIN_ASSISTANT=PASS"
