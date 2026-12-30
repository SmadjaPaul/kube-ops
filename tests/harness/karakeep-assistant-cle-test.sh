#!/usr/bin/env bash
# Cle de l'agent personnel dans Karakeep (docs/operations/assistants-enrolement.md, route « favoris ») : le vrai script
# cle-assistant.py sur une base SQLite temporaire, avec les tables de Karakeep 0.36.0. Aucun reseau, aucune ecriture ici.
#
#   bash tests/harness/karakeep-assistant-cle-test.sh
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."

python3 -I - <<'PY'
import base64, hashlib, os, re, sqlite3, tempfile

app = "k8s/applications/ai/karakeep"
script = f"{app}/cle-assistant.py"
ns = {"__name__": "cle_assistant"}
with open(script, encoding="utf-8") as f:
    exec(compile(f.read(), script, "exec"), ns)
errors = []


def check(ok, message):
    if not ok:
        errors.append(message)


image = re.search(r"karakeep:([0-9.]+)@sha256", open(f"{app}/web-statefulset.yaml").read())
check(image and image[1] == ns["VERSION_RELUE"], "version de Karakeep differente de la version relue : relire le schema")
check("fullaccess" not in ns["PORTEES"] and not any(p.startswith("admin:") for p in ns["PORTEES"]), "portee totale ou admin")

SCHEMA = """
create table user(id text primary key, name text not null, email text not null unique);
create table account(id text primary key, accountId text not null, providerId text not null, userId text not null references user(id) on delete cascade);
create table apiKey(id text primary key, name text not null, createdAt integer not null, lastUsedAt integer, keyId text not null unique,
  keyHash text not null, scopes text not null, userId text not null references user(id) on delete cascade, unique(name, userId));
"""
sujet_a, sujet_b = "a" * 64, "b" * 64
graine = "g" * 48
tmp = tempfile.mkdtemp()
chemin, etat = f"{tmp}/db.db", f"{tmp}/etat.json"
base = sqlite3.connect(chemin, isolation_level=None)
base.executescript(SCHEMA)
base.executemany("insert into user values (?,?,?)", [("u1", "A", "a@x"), ("u2", "B", "b@x"), ("u3", "C", "c@x")])
base.executemany("insert into account values (?,?,?,?)", [
    ("c1", sujet_a, "custom", "u1"), ("c2", sujet_b, "custom", "u2"), ("c3", "cuid-interne", "credential", "u3")])


def cles():
    return {u: (k, h) for u, k, h in base.execute("select userId, keyId, keyHash from apiKey where name = ?", (ns["NOM"],))}


# 1. La cle que la passerelle calcule (ak2_ + 20 + _ + 32) est celle dont l'empreinte est inscrite, pour chaque compte relie.
ns["passage"](chemin, graine, etat)
h = hashlib.sha256(f"{graine}:karakeep:{sujet_a}".encode()).hexdigest()
check(cles().get("u1") == (h[:20], base64.b64encode(hashlib.sha256(h[20:52].encode()).digest()).decode()), "empreinte de la cle de u1")
check(set(cles()) == {"u1", "u2"}, "un compte sans sujet Authentik a recu une cle")
# 2. Un deuxieme passage ne change rien.
avant = base.execute("select count(*), max(id) from apiKey").fetchone()
ns["passage"](chemin, graine, etat)
check(base.execute("select count(*), max(id) from apiKey").fetchone() == avant, "un passage repete a ecrit")
# 3. Une cle supprimee par la personne le reste.
base.execute("delete from apiKey where userId = 'u2'")
ns["passage"](chemin, graine, etat)
check(set(cles()) == {"u1"}, "une cle supprimee par la personne a ete recreee")
# 4. --rouvrir la rend.
ns["rouvrir"](etat)
ns["passage"](chemin, graine, etat)
check(set(cles()) == {"u1", "u2"}, "la reouverture ne recree pas la cle")
# 5. Un compte qui n'est plus relie perd sa cle.
base.execute("delete from account where userId = 'u2'")
ns["passage"](chemin, graine, etat)
check(set(cles()) == {"u1"}, "un compte delie garde sa cle")
# 6. Une graine absente retire les cles de la tache et ne touche pas aux cles de la personne.
base.execute("insert into apiKey values ('mienne','Ma cle',0,null,'zzz','h','[\"fullaccess\"]','u1')")
try:
    ns["passage"](chemin, "", etat)
    check(False, "graine absente acceptee")
except ns["Refus"]:
    pass
check(not cles() and base.execute("select count(*) from apiKey where id = 'mienne'").fetchone()[0] == 1, "graine absente : cles retirees ou cle de la personne touchee")
# 7. Schema inattendu : rien n'est ecrit.
base.execute("alter table apiKey add column extra text")
try:
    ns["passage"](chemin, graine, etat)
    check(False, "schema inattendu accepte")
except ns["Refus"]:
    pass
check(not cles(), "ecriture sur un schema inattendu")
if errors:
    print("KARAKEEP_ASSISTANT_CLE=FAIL"); print("\n".join(errors)); raise SystemExit(1)
print("KARAKEEP_ASSISTANT_CLE=PASS")
PY
