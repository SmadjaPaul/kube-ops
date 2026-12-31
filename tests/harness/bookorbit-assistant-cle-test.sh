#!/usr/bin/env bash
# k8s/applications/media/bookorbit/assistant/ : le jeton que la passerelle fait calculer (traducteur.py) est celui que le SQL
# inscrit (grants.sql), sur un PostgreSQL jetable (socket Unix, aucun port), et celui que BookOrbit 3.13.0 accepte (format
# et somme CRC32 recopiés de server/src/modules/api-key/api-key-token.ts, recalculés avec Node). Droits posés par le
# propriétaire (`bookorbit`), inscription sous le rôle borné `bookorbit_assistant`. Une clé supprimée par la personne n'est
# jamais recréée ; rien sans graine ; arrêt si le schéma change. Échoue si la version de BookOrbit change : relire alors le
# schéma de api_keys et le format du jeton. Prérequis : binaires serveur PostgreSQL (PG_BINDIR) et node. Absents = FAIL.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../.."
dir=k8s/applications/media/bookorbit
fail() {
  echo "BOOKORBIT_ASSISTANT=FAIL $*" >&2
  exit 1
}

grep -q 'image: ghcr.io/bookorbit/bookorbit:3\.13\.0@' "$dir/app.yaml" ||
  fail "version de BookOrbit changee : relire api_keys, api-key-token.ts, le droit api_keys"
grep -qF "sha256.encode(\"\${BOOKORBIT_ASSISTANT_SEED:-absent}:bookorbit:\" + jwt.sub)" \
  k8s/applications/platform/mcp-gateway/config.yaml || fail "calcul de la passerelle different"
command -v node >/dev/null || fail "reason=node_missing"

# 0. Manifestes : rôle borné, tâches sans entrée et à sortie fermée, TLS vérifié, traducteur sans accès à la base ni à la graine.
python3 -I - "$dir" k8s/infrastructure/network/policies/clusterwide/allow-cluster-essentials.yaml <<'PY' || fail "manifestes"
import re, sys, yaml

docs = [d for f in ("assistant.yaml", "database.yaml") for d in yaml.safe_load_all(open(f"{sys.argv[1]}/{f}")) if d]
docs += [d for d in yaml.safe_load_all(open(sys.argv[2])) if d]
by = {(d["kind"], d["metadata"]["name"]): d for d in docs}
TACHES = {"bookorbit-assistant", "bookorbit-assistant-grants"}
out = []
role = by["Cluster", "bookorbit-postgresql"]["spec"]["managed"]["roles"]
if [(r["name"], r.get("superuser"), r.get("createdb"), r.get("createrole"), r.get("bypassrls", False), r.get("inRoles", [])) for r in role] \
        != [("bookorbit_assistant", False, False, False, False, [])]:
    out.append("role trop puissant")
sql = re.sub(r"--[^\n]*", "", open(f"{sys.argv[1]}/assistant/grants.sql").read())
for stmt in (" ".join(x.split()) for x in sql.split(";")):
    if re.match(r"GRANT ", stmt) and "bookorbit_assistant" in stmt and stmt not in (
            "GRANT CONNECT ON DATABASE bookorbit TO bookorbit_assistant", "GRANT USAGE ON SCHEMA mes_applications TO bookorbit_assistant",
            "GRANT EXECUTE ON FUNCTION mes_applications.synchroniser(text) TO bookorbit_assistant"):
        out.append(f"droit direct : {stmt}")
spec = by["CiliumNetworkPolicy", "bookorbit-assistant"]["spec"]
if spec.get("ingress") != [{}] or spec.get("ingressDeny") or set(spec["endpointSelector"]["matchExpressions"][0]["values"]) != TACHES:
    out.append("entree reseau des taches ouverte")
if [(sorted(e), [p["port"] for t in e["toPorts"] for p in t["ports"]]) for e in spec["egress"]] \
        != [(["toEndpoints", "toPorts"], ["53", "53"]), (["toEndpoints", "toPorts"], ["5432"])]:
    out.append("sortie reseau des taches elargie")
pods = [by["Job", "bookorbit-assistant-grants"]["spec"]["template"], by["CronJob", "bookorbit-assistant"]["spec"]["jobTemplate"]["spec"]["template"]]
for pod in pods:
    env = {e["name"]: e.get("value") for c in pod["spec"]["containers"] for e in c["env"]}
    if env.get("PGSSLMODE") != "verify-full" or env.get("PGSSLROOTCERT") != "/ca/ca.crt":
        out.append(f"TLS non verifie : {env.get('PGSSLMODE')}")
trad = by["CiliumNetworkPolicy", "bookorbit-traducteur"]["spec"]
if [(sorted(e), [p["port"] for t in e["toPorts"] for p in t["ports"]]) for e in trad["egress"]] \
        != [(["toEndpoints", "toPorts"], ["53", "53"]), (["toEndpoints", "toPorts"], ["3000"])]:
    out.append("sortie reseau du traducteur elargie")
if any(e.get("fromEndpoints") and e["fromEndpoints"][0]["matchLabels"].get("k8s:io.kubernetes.pod.namespace") != "mcp-gateway" for e in trad["ingress"]):
    out.append("entree du traducteur : la passerelle seule")
cont = by["Deployment", "bookorbit-traducteur"]["spec"]["template"]["spec"]["containers"][0]
env = json_env = str(cont.get("env"))
if "SEED" in env or "PASSWORD" in env or "secretKeyRef" in env or cont["securityContext"].get("readOnlyRootFilesystem") is not True:
    out.append("traducteur : ni graine, ni secret, systeme de fichiers en lecture seule")
exclus = [v for e in by["CiliumClusterwideNetworkPolicy", "clusterwide-dns-kubeapi"]["spec"]["endpointSelector"]["matchExpressions"]
          if e["key"] == "k8s:app.kubernetes.io/name" and e["operator"] == "NotIn" for v in e["values"]]
if not TACHES | {"bookorbit-traducteur"} <= set(exclus) or {p["metadata"]["labels"]["app.kubernetes.io/name"] for p in pods} != TACHES:
    out.append("sortie clusterwide heritee (DNS *, API Kubernetes, 10.0.0.0/8)")
if out:
    sys.exit("; ".join(out))
PY

# 1. Python (traducteur) et Node (algorithme amont) donnent le même jeton ; la somme est celle que BookOrbit vérifie.
python3 -I - "$dir/assistant/traducteur.py" <<'PY' || fail "jeton du traducteur"
import hashlib, json, subprocess, sys
ns = {"__name__": "traducteur"}
exec(compile(open(sys.argv[1], encoding="utf-8").read(), sys.argv[1], "exec"), ns)
hexes = [hashlib.sha256(str(i).encode()).hexdigest() for i in range(40)] + ["0" * 64, "f" * 64]
js = r"""
const { crc32 } = require('node:zlib');
const B = '0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz';
const b62 = (v, n) => { let o = ''; let r = v; while (r > 0n) { o = B[Number(r % 62n)] + o; r /= 62n; } return o.padStart(n, '0'); };
const token = (h) => { const body = 'bok_' + b62(BigInt('0x' + h), 43); return body + b62(BigInt(crc32(body)), 6); };
const valid = (raw) => raw.length === 53 && /^bok_[0-9A-Za-z]{49}$/.test(raw) && b62(BigInt(crc32(raw.slice(0, -6))), 6) === raw.slice(-6);
const hs = JSON.parse(process.argv[1]);
console.log(JSON.stringify(hs.map((h) => { const t = token(h); return valid(t) ? t : 'INVALIDE'; })));
"""
ref = json.loads(subprocess.check_output(["node", "-e", js, json.dumps(hexes)]))
mine = [ns["jeton"](h) for h in hexes]
if ref != mine or any(t == "INVALIDE" for t in ref):
    sys.exit("jetons differents de l'algorithme amont")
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
work="$(mktemp -d /tmp/bookorbit.XXXXXX)"
as_pg=()
if [ "$(id -u)" = 0 ]; then
  as_pg=(setpriv --reuid=nobody --regid=nogroup --clear-groups)
  chown nobody:nogroup "$work"
fi
pg() { (cd "$work" && ${as_pg[@]+"${as_pg[@]}"} "$@"); }
trap 'pg "$bindir/pg_ctl" -D "$work/data" -m immediate stop >/dev/null 2>&1 || true; rm -rf "$work"' EXIT
trap 'exit 130' INT TERM
pg "$bindir/initdb" -D "$work/data" -U postgres -A trust --no-sync >/dev/null 2>&1 || fail "reason=initdb"
pg "$bindir/pg_ctl" -D "$work/data" -w -l "$work/data/server.log" \
  -o "-k $work -c listen_addresses= -c fsync=off -c log_statement=all -c log_parameter_max_length=0" start >/dev/null
as() {
  local role=$1
  shift
  "$bindir/psql" -X -q -tA -h "$work" -U "$role" -d bookorbit "$@"
}
sql() { as bookorbit -v ON_ERROR_STOP=1 "$@"; }
"$bindir/psql" -X -q -v ON_ERROR_STOP=1 -h "$work" -U postgres -d postgres \
  -c 'CREATE ROLE bookorbit LOGIN' -c 'CREATE ROLE bookorbit_assistant LOGIN' -c 'CREATE DATABASE bookorbit OWNER bookorbit'
cp "$dir/assistant/grants.sql" "$dir/assistant/provision.sql" "$work/"

# Tables telles que le schéma Drizzle de BookOrbit 3.13.0 les déclare, pour les colonnes lues et écrites ici.
sql <<'SQL'
CREATE TABLE users (id serial PRIMARY KEY, username varchar(100) NOT NULL UNIQUE, active boolean NOT NULL DEFAULT true,
  is_superuser boolean NOT NULL DEFAULT false, oidc_subject text, oidc_issuer text);
CREATE TABLE user_permissions (user_id integer NOT NULL REFERENCES users(id) ON DELETE CASCADE, permission_name varchar(100) NOT NULL,
  PRIMARY KEY (user_id, permission_name));
CREATE TABLE api_keys (id serial PRIMARY KEY, user_id integer NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  created_by integer REFERENCES users(id) ON DELETE SET NULL, name varchar(100) NOT NULL, token_hash varchar(64) NOT NULL UNIQUE,
  token_hint varchar(8) NOT NULL, audience varchar(20) NOT NULL DEFAULT 'api', access varchar(10) NOT NULL DEFAULT 'read',
  permissions text[] NOT NULL DEFAULT '{}'::text[], admin boolean NOT NULL DEFAULT false, library_limited boolean NOT NULL DEFAULT false,
  expires_at timestamptz, last_used_at timestamptz, last_used_ip varchar(45), created_at timestamptz NOT NULL DEFAULT now(), revoked_at timestamptz);
CREATE TABLE books (id serial PRIMARY KEY, title text);
INSERT INTO users (username, active, is_superuser, oidc_issuer, oidc_subject)
SELECT n, n <> 'bloque', n = 'chef',
  CASE WHEN n = 'autre-emetteur' THEN 'https://autre.exemple/' ELSE 'https://auth.smadja.dev/application/o/bookorbit/' END,
  CASE WHEN n = 'local' THEN NULL WHEN n ~ '^jumeau' THEN repeat('a', 64) WHEN n = 'court' THEN 'court'
    ELSE encode(sha256(convert_to(n, 'UTF8')), 'hex') END
FROM unnest(ARRAY['alice', 'bob', 'carol', 'chef', 'bloque', 'local', 'court', 'jumeau1', 'jumeau2', 'autre-emetteur']) AS n;
INSERT INTO user_permissions SELECT id, 'library_download' FROM users WHERE username = 'alice';
INSERT INTO api_keys (user_id, name, token_hash, token_hint, access) SELECT id, 'Ma cle', encode(sha256('bok_a-moi'), 'hex'), 'a-moi', 'read' FROM users WHERE username = 'alice';
SQL
grants() { as bookorbit -v ON_ERROR_STOP=1 -f "$work/grants.sql"; }
grants >/dev/null
grants >/dev/null || fail "droits non rejouables"
job() {
  ASSISTANT_KEY_SEED="$1" "$bindir/psql" -X -q -v VERBOSITY=terse -h "$work" -U bookorbit_assistant -d bookorbit -f "$work/provision.sql"
}
own="$(sql -c "SELECT id FROM api_keys")"
rows() { sql -c "SELECT u.username || ' ' || k.token_hash FROM api_keys k JOIN users u ON u.id = k.user_id WHERE k.id <> $own AND k.name = 'Assistant (Mes applications)' ORDER BY 1"; }
who() { rows | cut -d' ' -f1 | tr '\n' ' '; }
want() { # <graine> <personne...> : l'empreinte du jeton que la passerelle fait calculer puis que le traducteur convertit
  python3 -I - "$dir/assistant/traducteur.py" "$@" <<'PY'
import hashlib, sys
ns = {"__name__": "traducteur"}
exec(compile(open(sys.argv[1], encoding="utf-8").read(), sys.argv[1], "exec"), ns)
for name in sys.argv[3:]:
    sub = hashlib.sha256(name.encode()).hexdigest()
    token = ns["jeton"](hashlib.sha256(f"{sys.argv[2]}:bookorbit:{sub}".encode()).hexdigest())
    print(f"{name} {hashlib.sha256(token.encode()).hexdigest()}")
PY
}
s1="$(printf 'S%.0s' {1..48})" s2="$(printf 'R%.0s' {1..48})" s3="$(printf 'T%.0s' {1..48})"

for absent in "" absent "$(printf 'x%.0s' {1..31})"; do
  if job "$absent" >/dev/null 2>&1; then fail "tache acceptee sans graine"; fi
  [ -z "$(rows)" ] || fail "cle inscrite sans graine"
done
job "$s1" >/dev/null || fail "inscription"
[ "$(rows)" = "$(want "$s1" alice bob carol chef)" ] || fail "comptes ou empreintes inattendus : $(who)"
# Cle sans droit propre, en ecriture, sans bibliotheque limitee ni administration ni echeance ; le droit api_keys est pose.
[ "$(sql -c "SELECT DISTINCT access || audience || permissions::text || admin || library_limited || coalesce(expires_at::text, 'jamais') FROM api_keys WHERE name = 'Assistant (Mes applications)'")" = \
  'writeapi{}falsefalsejamais' ] || fail "forme de la cle"
[ "$(sql -c "SELECT count(*) FROM user_permissions p JOIN users u ON u.id = p.user_id WHERE p.permission_name = 'api_keys' AND u.username IN ('alice','bob','carol','chef')")" = 4 ] || fail "droit api_keys"
[ "$(sql -c "SELECT count(*) FROM user_permissions WHERE permission_name = 'library_download'")" = 1 ] || fail "droit de la personne modifie"
before="$(sql -c 'SELECT string_agg(id::text, chr(44) ORDER BY id) FROM api_keys')"
job "$s1" >/dev/null
[ "$(sql -c 'SELECT string_agg(id::text, chr(44) ORDER BY id) FROM api_keys')" = "$before" ] || fail "ligne reecrite sans raison"
[ "$(sql -c "SELECT id FROM api_keys WHERE id = $own AND access = 'read' AND token_hash = encode(sha256('bok_a-moi'), 'hex')")" = "$own" ] || fail "cle de la personne modifiee"

# Cle elargie ou revoquee : remplacee, jamais plus que la forme fixee.
sql -c "UPDATE api_keys SET admin = true, permissions = '{library_delete_books}' FROM users u WHERE u.id = user_id AND u.username = 'alice' AND api_keys.id <> $own"
job "$s1" >/dev/null
[ "$(rows | grep '^alice')" = "$(want "$s1" alice)" ] &&
  [ "$(sql -c "SELECT count(*) FROM api_keys WHERE (admin OR permissions <> '{}') AND id <> $own")" = 0 ] || fail "cle elargie conservee"

# bob supprime sa cle : plus jamais recreee, meme apres deux changements de graine. La rotation suit pour les autres.
sql -c "DELETE FROM api_keys USING users u WHERE u.id = user_id AND u.username = 'bob'"
for s in "$s1" "$s2" "$s3"; do
  job "$s" >/dev/null || fail "tache apres suppression"
  [ "$(who)" = "alice carol chef " ] || fail "cle supprimee recree : $(who)"
done
[ "$(rows)" = "$(want "$s3" alice carol chef)" ] || fail "rotation de la graine"

# Lien retire, compte desactive : la cle suivie disparait. Un compte nouvellement lie en recoit une.
sql -c "UPDATE users SET oidc_subject = NULL WHERE username = 'alice'" -c "UPDATE users SET active = false WHERE username = 'carol'"
job "$s3" >/dev/null
[ "$(who)" = "chef " ] || fail "cle d'un compte delie ou desactive conservee : $(who)"
sql -c "UPDATE users SET oidc_subject = encode(sha256(convert_to('local', 'UTF8')), 'hex') WHERE username = 'local'"
job "$s3" >/dev/null
[ "$(who)" = "chef local " ] || fail "compte nouvellement lie : $(who)"
sql -c "DELETE FROM users WHERE username = 'local'"
job "$s3" >/dev/null || fail "suppression definitive d'un compte"

# Jamais de cle pour : sans lien, sujet court, sujet partage, autre emetteur, compte desactive.
for n in court jumeau1 jumeau2 autre-emetteur bloque; do
  [ "$(sql -c "SELECT count(*) FROM api_keys k JOIN users u ON u.id = k.user_id WHERE u.username = '$n'")" = 0 ] || fail "cle pour $n"
done

# Le role de la tache n'a aucun droit sur les tables.
for denied in "INSERT INTO public.api_keys (user_id, name, token_hash, token_hint) VALUES (1, 'x', 'x', 'x')" "UPDATE public.api_keys SET admin = true" \
  'DELETE FROM public.api_keys' 'SELECT id FROM api_keys' 'SELECT id FROM users' 'INSERT INTO user_permissions VALUES (1, chr(120))' 'SELECT id FROM books' \
  'SELECT * FROM mes_applications.cle_assistant' 'TRUNCATE mes_applications.cle_assistant' 'CREATE TABLE public.x (a int)' 'CREATE TABLE mes_applications.x (a int)'; do
  if as bookorbit_assistant -c "$denied" >/dev/null 2>&1; then fail "le role de la tache peut : $denied"; fi
done

# Schema change : arret sans ecriture. Public ouvert : arret.
sql -c "ALTER TABLE api_keys ADD COLUMN extra int"
before="$(sql -c 'SELECT count(*) FROM api_keys')"
if job "$s3" >/dev/null 2>&1; then fail "schema change accepte"; fi
[ "$(sql -c 'SELECT count(*) FROM api_keys')" = "$before" ] || fail "ecriture malgre un schema change"
sql -c "ALTER TABLE api_keys DROP COLUMN extra"
"$bindir/psql" -X -q -h "$work" -U postgres -d bookorbit -c 'GRANT CREATE ON SCHEMA public TO PUBLIC' >/dev/null
if job "$s3" >/dev/null 2>&1; then fail "public ouvert accepte"; fi
"$bindir/psql" -X -q -h "$work" -U postgres -d bookorbit -c 'REVOKE CREATE ON SCHEMA public FROM PUBLIC' >/dev/null

# Ni la graine ni un jeton dans le journal du serveur.
if grep -qE "$s1|$s2|$s3|bok_[0-9A-Za-z]{40}" "$work/data/server.log"; then fail "graine ou jeton dans le journal du serveur"; fi
echo "BOOKORBIT_ASSISTANT=PASS"
