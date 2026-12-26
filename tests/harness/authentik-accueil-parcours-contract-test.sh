#!/usr/bin/env bash
# PLT-1112: the accueil-proche flow is for administrators, asks a second factor
# every time, writes only the invited account, and mails only that account.
# The policy texts run here with stubs.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
fail() { echo "AUTHENTIK_ACCUEIL_PARCOURS=FAIL $*" >&2; exit 1; }

python3 - k8s/infrastructure/auth/authentik/extra <<'PY' || fail "contract"
import html, re, sys, types, unicodedata, yaml

class Loader(yaml.SafeLoader):
    pass

def tag(loader, suffix, node):
    if isinstance(node, yaml.SequenceNode):
        return ["!" + suffix, loader.construct_sequence(node, deep=True)]
    return ["!" + suffix, loader.construct_scalar(node)]

Loader.add_multi_constructor("!", tag)
root = sys.argv[1]
load = lambda p: yaml.load(open(f"{root}/{p}"), Loader=Loader)
files = {g["name"]: g["files"] for g in load("kustomization.yml")["configMapGenerator"]}
assert "./blueprints/flows-accueil-proche.yaml" in files["authentik-blueprints"], "blueprint not mounted"
entries = load("blueprints/flows-accueil-proche.yaml")["entries"]
ids = {e["id"]: e for e in entries if "id" in e}
attrs = lambda i: ids[i]["attrs"]

flow = attrs("accueil-flow")
assert flow["authentication"] == "require_superuser" and flow["designation"] == "stage_configuration"
factor = attrs("accueil-second-facteur")
assert factor["not_configured_action"] == "deny" and factor["last_auth_threshold"] == "seconds=0"
assert sorted(factor["device_classes"]) == ["totp", "webauthn"] and factor["webauthn_user_verification"] == "required"
write = attrs("accueil-creation")
assert write["user_creation_mode"] == "always_create" and write["user_type"] == "internal"
assert write["create_users_group"] == ["!Find", ["authentik_core.group", ["name", "family"]]]
assert attrs("accueil-formulaire")["validation_policies"] == [["!KeyOf", "accueil-verifier"]]
assert attrs("accueil-champ-prenom")["sub_text"].startswith("Prénom seul, sans nom de famille."), "le prenom part vers MiniMax"
assert attrs("accueil-champ-groupe")["placeholder"] == 'return ["family"]'
setup = load("blueprints/flows-password-setup.yaml")["entries"]
mail = [e for e in setup if e.get("id") == "accueil-email"]
# The lifetime is set there only; its value is free.
assert len(mail) == 1 and re.fullmatch(r"days=[1-9]\d*", mail[0]["attrs"]["token_expiry"]), "link lifetime"

# Order of the stages, and the one policy in front of each.
def name(ref):
    return ref[1] if ref[0] == "!KeyOf" else ref[1][1][1]

policies = {}
for e in entries:
    if e["model"] == "authentik_policies.policybinding":
        # A policy that raises refuses its stage; for the end of the flow, it keeps it.
        ends = e["identifiers"]["policy"][1] == "accueil-sans-resume"
        assert e["attrs"] == {"order": 0, "enabled": True, "negate": False, "failure_result": ends}
        assert e["identifiers"]["target"][1] not in policies, "one policy per stage"
        policies[e["identifiers"]["target"][1]] = e["identifiers"]["policy"][1]
plan = []
for e in entries:
    if e["model"] == "authentik_flows.flowstagebinding":
        assert e["attrs"] == {"evaluate_on_plan": False, "re_evaluate_policies": True}, e["identifiers"]
        plan.append((e["identifiers"]["order"], name(e["identifiers"]["stage"]), policies.get(e.get("id"))))
assert sorted(plan) == [
    (10, "accueil-formulaire", None),
    (12, "accueil-recapitulatif", "accueil-resumer"),
    (13, "accueil-fin", "accueil-sans-resume"),
    (15, "accueil-second-facteur", None),
    (20, "accueil-creation", "accueil-a-creer"),
    (30, "accueil-email", "accueil-envoi"),
    (50, "password-setup-prompt", "accueil-reprise"),
    (60, "password-setup-user-write", "accueil-reprise"),
    (100, "password-setup-user-login", "accueil-connexion"),
    (101, "accueil-arrivee", "accueil-connexion"),
    (110, "accueil-fin", None),
], plan

# Stubs: an in-memory account list with the few queries the policies use.
class Account:
    def __init__(self, pk, email, username="x", active=True, admin=False, accueil=True, password=False):
        self.pk, self.email, self.username = pk, email, username
        self.is_active, self.is_superuser, self.password = active, admin, password
        self.attributes = {} if accueil is None else {"accueil": accueil}

    def has_usable_password(self):
        return self.password

class Rows(list):
    first = lambda self: self[0] if self else None
    exists = lambda self: bool(self)

base = []

def query(**kw):
    (key, value), = kw.items()
    field = key.split("__")[0]
    norm = (lambda v: v.lower()) if key.endswith("__iexact") else (lambda v: v)
    return Rows(a for a in base if norm(getattr(a, field)) == norm(value))

def slugify(value):
    value = unicodedata.normalize("NFKD", value).encode("ascii", "ignore").decode().lower()
    return re.sub(r"[-\s]+", "-", re.sub(r"[^\w\s-]", "", value)).strip("-_")

def module(path, **content):
    sys.modules[path] = types.ModuleType(path)
    vars(sys.modules[path]).update(content)

class Apps(list):
    exclude = values = lambda self, *names, **kw: self

def only(rows, **expected):
    def query(**kw):
        assert kw.keys() == expected.keys() and all(v is None or kw[k] == v for k, v in expected.items()), kw
        return Apps(rows)
    return types.SimpleNamespace(objects=types.SimpleNamespace(filter=query))

for path in ("authentik", "authentik.core", "authentik.policies", "django", "django.utils"):
    module(path)
module("authentik.core.models", User=types.SimpleNamespace(objects=types.SimpleNamespace(filter=query)),
       Application=only([types.SimpleNamespace(name=n) for n in ("Photos", "A&B")], pbm_uuid__in=None))
module("authentik.policies.models", PolicyBinding=only([], group__name="family", enabled=True, negate=False))
module("django.utils.text", slugify=slugify)
module("django.conf", settings=types.SimpleNamespace(SECRET_KEY="test"))

def run(policy, context):
    scope = {"ak_message": lambda text: None}
    body = "".join(f"    {line}\n" for line in attrs(policy)["expression"].splitlines())
    exec("def policy(context):\n" + body, scope)
    return scope["policy"](context)

def on_plan(policy, plan):
    return run(policy, {"flow_plan": types.SimpleNamespace(context=plan)})

mine = "a@example.test"
refused = {
    "disabled": dict(active=False), "administrator": dict(admin=True), "not invited": dict(accueil=None),
    "text attribute": dict(accueil="true"), "password already set": dict(password=True),
}

def form(first="Zoé", group="family", email=mine):
    return run("accueil-verifier", {"prompt_data": {"name": first, "email": email, "groupe": group}})

for first in ("Anne-Lou", "D'Arcy", "Éloïse", "E\u0301loïse", "Jean Marc", "a" * 40):
    assert form(first) is True, f"first name refused: {first}"
for first in ("", " ", "<b>x</b>", "{{ user }}", "https://x.test", "a\nb", "a" * 41, "Léa1", "_"):
    assert form(first) is False, f"first name accepted: {first!r}"
assert form(group="authentik-admins") is False
base[:] = [Account(7, mine.upper())]
assert form() is True, "resend to an invited account"
for case, kw in refused.items():
    base[:] = [Account(7, mine, **kw)]
    assert form() is False, f"form accepts: {case}"
base[:] = [Account(7, mine), Account(8, mine)]
assert form() is False, "two accounts with one address"

# Summary: the values that are written and mailed, escaped, for a new and for an invited account.
def summary(first, email):
    plan = {"prompt_data": {"name": first, "email": email}}
    assert on_plan("accueil-sans-resume", plan) is True, "no end without a summary"
    assert on_plan("accueil-resumer", plan) is True
    assert on_plan("accueil-sans-resume", plan) is False
    return plan

field = attrs("accueil-champ-recapitulatif")
assert field["field_key"] == "recapitulatif" and field["initial_value"] == "" and field["initial_value_expression"] is False
assert attrs("accueil-recapitulatif")["fields"] == [["!KeyOf", "accueil-champ-recapitulatif"]]
base[:] = []
plan = summary("E\u0301loïse ", '"<i>"@example.test')
page = plan["prompt_data"]["recapitulatif"]
assert on_plan("accueil-a-creer", plan) is True
for label, key in (("Prénom", "name"), ("Adresse", "email")):
    assert f"{label} : {html.escape(plan['prompt_data'][key])}<br>" in page, page
assert "Groupe : family<br>Applications ouvertes : A&amp;B, Photos.<br>" in page and "<i>" not in page, page
base[:] = [Account(7, mine.upper())]
base[0].name = "Zoé"
page = summary("Max", mine)["prompt_data"]["recapitulatif"]
assert f"Prénom : Zoé<br>Adresse : {mine.upper()}<br>" in page and "Max" not in page and "renvoyé" in page
# Without a summary, nothing is written and no account is picked up for the e-mail.
for base[:] in ([], [Account(7, mine)]):
    plan = {"prompt_data": {"name": "Zoé", "email": mine}}
    assert on_plan("accueil-a-creer", plan) is False and "pending_user" not in plan, "no summary"

# Creation: only the expected keys; an existing account is never written.
base[:] = [Account(1, "admin@example.test", username="zoe", admin=True)]
plan = {"prompt_data": {"name": "Zoé", "email": mine, "groupe": "family", "recapitulatif": "x", "is_superuser": True}}
assert on_plan("accueil-a-creer", plan) is True
unique = plan["prompt_data"].pop("uuid")
assert plan["prompt_data"] == {"name": "Zoé", "email": mine, "username": "zoe2",
                               "attributes": {"accueil": True, "settings": {"locale": "fr"}}}
# One address gives one uuid, whatever the first name; another address gives another.
for first, email, same in (("Max", mine.upper(), True), ("Zoé", "b@example.test", False)):
    plan = {"prompt_data": {"name": first, "email": email, "recapitulatif": "x"}}
    assert on_plan("accueil-a-creer", plan) is True
    assert (plan["prompt_data"]["uuid"] == unique) is same, "uuid follows the address"
base.append(Account(7, mine))
plan = {"prompt_data": {"name": "Zoé", "email": mine, "recapitulatif": "x"}}
assert on_plan("accueil-a-creer", plan) is False and plan["pending_user"].pk == 7

# E-mail: only to the pending invited account.
typed = {"prompt_data": {"email": mine}}
assert on_plan("accueil-envoi", {**typed, "pending_user": base[1]}) is True
assert on_plan("accueil-envoi", {**typed, "pending_user": base[0]}) is False, "administrator targeted"
assert on_plan("accueil-envoi", dict(typed)) is False, "no pending account"
for case, kw in refused.items():
    base[:] = [Account(7, mine, **kw)]
    assert on_plan("accueil-envoi", {**typed, "pending_user": Account(7, mine)}) is False, f"mail sent: {case}"

# Return by the link: the account is read again, only the password is kept.
link = types.SimpleNamespace(user_id=7)
old = lambda: {"is_restored": link, "pending_user": Account(7, mine),
               "prompt_data": {"password": "p", "is_active": True, "attributes": {}}}
base[:] = [Account(7, mine)]
plan = old()
assert on_plan("accueil-reprise", plan) is True
assert plan["prompt_data"] == {"password": "p"} and plan["accueil_ok"] == 7 and plan["pending_user"] is base[0]
base.append(Account(8, "b@example.test"))
for case, change in (("no link", {"is_restored": None}), ("other account", {"pending_user": base[1]}),
                     ("no account", {"pending_user": None})):
    plan = {**old(), **change, "accueil_ok": 7}
    assert on_plan("accueil-reprise", plan) is False and plan["accueil_ok"] is None, case
for case, kw in refused.items():
    base[:] = [Account(7, mine, **kw)]
    plan = {**old(), "accueil_ok": 7}
    assert on_plan("accueil-reprise", plan) is False and plan["accueil_ok"] is None, f"link accepted: {case}"

# Login: only after the password was stored through the link.
base[:] = [Account(7, mine, password=True)]
assert on_plan("accueil-connexion", {"accueil_ok": 7, "pending_user": base[0]}) is True
for plan in ({"pending_user": base[0]}, {"accueil_ok": None, "pending_user": base[0]},
             {"accueil_ok": 7, "pending_user": Account(1, "b@example.test")}):
    assert on_plan("accueil-connexion", plan) is False, "login without the link"
for kw in (dict(password=False), dict(password=True, active=False), dict(password=True, admin=True)):
    base[:] = [Account(7, mine, **kw)]
    assert on_plan("accueil-connexion", {"accueil_ok": 7, "pending_user": base[0]}) is False, kw
PY

echo 'AUTHENTIK_ACCUEIL_PARCOURS=PASS STATIC; THE FLOW ITSELF IS RUNTIME-ONLY'
