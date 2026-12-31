"""Inscription des jetons de l'assistant dans RustiCal : base SQLite fictive, sujets inventes. Aucun reseau."""
import base64, hashlib, importlib.util, os, sqlite3, sys, tempfile

spec = importlib.util.spec_from_file_location("i", "k8s/applications/platform/rustical-pilot/inscription-jetons.py")
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
fails = []
def check(ok, msg):
    if not ok: fails.append(msg)

A, B, C = "a" * 64, "b" * 64, "c" * 64
GRAINE = "g" * 40
def base(path, colonnes="id, principal, token, displayname, created_at, last_used"):
    db = sqlite3.connect(path)
    db.executescript(f"create table principals(id text primary key); create table app_tokens({colonnes});"
                     f"insert into principals values ('{A}'), ('{B}');"
                     f"insert into app_tokens(id, principal, token, displayname) values ('autre', '{B}', 'x', 'Mon telephone');")
    db.commit(); db.close()
def rows(path):
    db = sqlite3.connect(path); r = db.execute("select id, principal, token, displayname from app_tokens order by id").fetchall(); db.close(); return r

with tempfile.TemporaryDirectory() as d:
    p = os.path.join(d, "db.sqlite3"); base(p)
    check(m.passage(p, GRAINE, [A]) == 1, "un jeton ouvert")
    r = rows(p); mine = [x for x in r if x[3] == m.NOM]
    check(len(mine) == 1 and mine[0][1] == A, "ligne de l'assistant pour A")
    check(any(x[0] == "autre" for x in r), "le jeton de la personne reste")
    ident, complet = m.jeton(GRAINE, A)
    check(complet.startswith(ident + "_") and ident == mine[0][0], "identifiant = prefixe du jeton, avant le premier _")
    _, i, l, sel, h = mine[0][2].split("$")[0:1] + mine[0][2].split("$")[1:]
    pad = lambda s: base64.b64decode(s + "=" * (-len(s) % 4))
    check(mine[0][2].startswith("$pbkdf2-sha512$i=1000,l=32$") and hashlib.pbkdf2_hmac("sha512", complet.split("_", 1)[1].encode(), pad(sel), 1000, 32) == pad(h), "PHC PBKDF2-SHA512 verifiable sur le secret seul (comme RustiCal : coupe au premier _)")
    check(hashlib.pbkdf2_hmac("sha512", complet.encode(), pad(sel), 1000, 32) != pad(h), "le jeton complet n'est pas ce qui est haché")
    check(GRAINE not in mine[0][2] and complet not in mine[0][2], "ni graine ni jeton en clair")
    avant = rows(p); m.passage(p, GRAINE, [A]); check(rows(p) == avant, "idempotent")
    check(m.passage(p, GRAINE, [A, C]) == 1 and len(rows(p)) == len(avant), "sujet sans compte : pas de jeton")
    m.passage(p, GRAINE, [A, B]); check(len([x for x in rows(p) if x[3] == m.NOM]) == 2, "deux sujets listes, deux jetons")
    check(m.passage(p, GRAINE, ["*"]) == 2 and len([x for x in rows(p) if x[3] == m.NOM]) == 2, "joker : toute personne ayant un compte")
    m.passage(p, GRAINE, [A]); check(len([x for x in rows(p) if x[3] == m.NOM]) == 1, "sujet retire de la liste : jeton retire")
    m.passage(p, "court", [A]); check([x for x in rows(p) if x[3] == m.NOM] == [] and any(x[0] == "autre" for x in rows(p)), "graine courte : jetons de l'assistant retires, le reste intact")
    m.passage(p, GRAINE, []); check([x for x in rows(p) if x[3] == m.NOM] == [], "liste vide : aucun jeton")
    check(m.jeton(GRAINE, A) != m.jeton(GRAINE, B) and m.jeton("h" * 40, A) != m.jeton(GRAINE, A), "jeton propre a la personne et a la graine")
    q = os.path.join(d, "mauvais.sqlite3"); base(q, "id, principal, token, displayname")
    try: m.passage(q, GRAINE, [A]); check(False, "schema inattendu refuse")
    except m.Refus: check(len(rows(q)) == 1, "schema inattendu : rien n'est ecrit")
    try: m.passage(os.path.join(d, "absente.sqlite3"), GRAINE, [A]); check(False, "jamais de creation de base")
    except sqlite3.OperationalError: check(not os.path.exists(os.path.join(d, "absente.sqlite3")), "base absente non creee")

print("RUSTICAL_INSCRIPTION=" + ("PASS" if not fails else "FAIL " + "; ".join(fails)))
sys.exit(1 if fails else 0)
