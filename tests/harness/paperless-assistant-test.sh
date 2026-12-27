#!/usr/bin/env bash
# assistant.py (Paperless) : le jeton calculé pour la personne est celui que la passerelle calcule, jamais pour un
# administrateur, jamais à la place d'un jeton créé par la personne, rien sans graine, rien au journal.
# Échoue si la version de Paperless change : relire alors Token, l'authentification et SocialAccount (documents-assistant.md).
set -euo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$repo"

python3 - <<'PY'
import hashlib, logging, os, sys, types, yaml

text = open("k8s/applications/catalog/paperless/app.yaml").read()
assert "paperless-ngx:3.6.3" in text, "version de Paperless changee : relire Token, authentification et SocialAccount"
share = next(d for d in yaml.safe_load_all(open("k8s/applications/catalog/paperless/agent-share.yaml")) if d and "assistant.py" in d.get("data", {}))


class Row:
    def __init__(self, **kw):
        self.__dict__.update(kw)


TOKENS, BROKEN = {}, set()


class Query:
    def __init__(self, user):
        self.user = user

    def first(self):
        return TOKENS.get(self.user.name)

    def update(self, **kw):
        TOKENS[self.user.name].__dict__.update(kw)


class Manager:
    def filter(self, user=None, created=None):
        if user is None:
            return [t for t in TOKENS.values() if t.created == created]
        return Query(user)

    def create(self, user, key):
        assert len(key) <= 40 and all(t.key != key for t in TOKENS.values()), "cle trop longue ou deja prise"
        if user.name in BROKEN:
            raise RuntimeError("base")
        TOKENS[user.name] = Row(key=key, user_id=user.pk, created="maintenant", delete=lambda: TOKENS.pop(user.name))


SOCIAL = []


class Social:
    def filter(self, provider):
        assert provider == "authentik"
        return types.SimpleNamespace(select_related=lambda *_: list(SOCIAL))


def module(name, **attrs):
    sys.modules[name] = types.ModuleType(name)
    sys.modules[name].__dict__.update(attrs)


import contextlib

module("django.db", transaction=types.SimpleNamespace(atomic=contextlib.nullcontext))
for name in ("django", "allauth", "allauth.socialaccount", "rest_framework", "rest_framework.authtoken"):
    module(name)
module("allauth.socialaccount.models", SocialAccount=types.SimpleNamespace(objects=Social()))
module("rest_framework.authtoken.models", Token=types.SimpleNamespace(objects=Manager()))

assistant = {}
exec(share["data"]["assistant.py"], assistant)


def person(name, uid=None, active=True, superuser=False, staff=False):
    user = Row(name=name, pk=name, is_active=active, is_superuser=superuser, is_staff=staff)
    SOCIAL.append(Row(user=user, uid=f"{name}@exemple.test" if uid is None else uid))
    return user


seed = "s" * 32
alice, bob = person("alice"), person("bob")
person("admin", superuser=True), person("equipe", staff=True), person("parti", active=False)
person("vide", uid=""), person("espace", uid=" a@exemple.test")

for absent in (None, "", "absent", "x" * 31):
    os.environ.pop("ASSISTANT_KEY_SEED", None)
    if absent is not None:
        os.environ["ASSISTANT_KEY_SEED"] = absent
    assistant["provision"]()
    assert not TOKENS, "jeton cree sans graine"

os.environ["ASSISTANT_KEY_SEED"] = seed
seen = []
handler = logging.Handler()
handler.emit = lambda record: seen.append(record.getMessage())
assistant["logger"].addHandler(handler)
assistant["logger"].setLevel(logging.INFO)
assistant["provision"]()
assert set(TOKENS) == {"alice", "bob"}, sorted(TOKENS)
assert seen == ["jetons de l'assistant : 2 provisionnés"], seen
os.environ.pop("ASSISTANT_KEY_SEED")
assistant["provision"]()
assert seen[-1] == "jetons de l'assistant : graine absente ou trop courte"
os.environ["ASSISTANT_KEY_SEED"] = seed
for name in TOKENS:
    # meme calcul que la passerelle : sha256.encode(graine:paperless:adresse).substring(0, 40)
    assert TOKENS[name].key == hashlib.sha256(f"{seed}:paperless:{name}@exemple.test".encode()).hexdigest()[:40]
gateway = open("k8s/applications/platform/mcp-gateway/config.yaml").read()
assert 'sha256.encode("${PAPERLESS_ASSISTANT_SEED:-}:paperless:" + jwt.courriel).substring(0, 40)' in gateway

first = TOKENS["alice"]
assistant["provision"]()
assert TOKENS["alice"] is first, "jeton recree sans raison"

os.environ["ASSISTANT_KEY_SEED"] = "r" * 32  # rotation
assistant["provision"]()
assert TOKENS["alice"].key != first.key

# Le lien d'alice disparaît et son adresse passe à un autre compte : son jeton part, le nouveau compte a le sien.
gone = SOCIAL.pop(0)
assert gone.user is alice
carla = person("carla", uid="alice@exemple.test")
assistant["provision"]()
assert "alice" not in TOKENS and set(TOKENS) == {"bob", "carla"}, sorted(TOKENS)
# Un compte en échec n'arrête pas les autres.
SOCIAL.insert(0, gone)
SOCIAL[0].uid = "alice2@exemple.test"
TOKENS["carla"].delete()
BROKEN.add("alice")
assistant["provision"]()
assert set(TOKENS) == {"bob", "carla"}, sorted(TOKENS)
BROKEN.clear()
assistant["provision"]()
assert set(TOKENS) == {"alice", "bob", "carla"}
# Deux liens sur un compte : aucun jeton.
SOCIAL.append(Row(user=carla, uid="autre@exemple.test"))
assistant["provision"]()
assert set(TOKENS) == {"alice", "bob"}
SOCIAL.pop()
SOCIAL.remove(next(s for s in SOCIAL if s.user is carla))

TOKENS["bob"] = own = Row(key="cree-par-la-personne", user_id="bob", created="hier", delete=lambda: sys.exit("jeton personnel supprime"))
alice.is_superuser = True  # devenue administratrice : son jeton calcule disparait
assistant["provision"]()
assert TOKENS == {"bob": own}

seen.clear()
assert 'post_save.connect(assistant.provision, sender="auth.User"' in share["data"]["apps.py"]
assert "valueFrom: { secretKeyRef: { name: paperless-assistant-seed, key: seed } }" in text


def broken(**_):
    raise RuntimeError(f"secret {seed}")


assistant["_provision"] = broken
assistant["provision"]()
assert seen == ["jetons de l'assistant non provisionnés : RuntimeError"], seen

# La correspondance Authentik : ses gardes, exécutées avec de faux objets.
class Loader(yaml.SafeLoader):
    pass


Loader.add_multi_constructor("!", lambda loader, suffix, node: suffix)
blueprint = yaml.load(open("k8s/infrastructure/auth/authentik/extra/blueprints/apps-mcp-gateway.yaml"), Loader)
mapping = next(e["attrs"] for e in blueprint["entries"] if e.get("id") == "mcp_documents_scope")
assert mapping["scope_name"] == "documents" and "fournisseur de son modèle" in mapping["description"]
world = {"changeable": False, "count": 1, "default": False}
module("authentik")
module("authentik.admin")
module("authentik.admin.utils", get_system_settings=lambda: Row(default_user_change_email=world["default"]))
module("authentik.core")
module("authentik.core.models", USER_ATTRIBUTE_CHANGE_EMAIL="change", User=Row(objects=Row(
    filter=lambda email__iexact: Row(count=lambda: world["count"]))))
body = "def run(user, request):\n" + "".join(f"    {line}\n" for line in mapping["expression"].splitlines())
scope = {}
exec(body, scope)


def claims(email, attributes=None, **over):
    world.update({"count": 1, "default": False}, **over)
    return scope["run"](Row(email=email, group_attributes=lambda _: attributes or {}), Row(http_request=None))


assert claims("a@exemple.test") == {"courriel": "a@exemple.test"}
assert claims("a@exemple.test", {"change": False}, default=True) == {"courriel": "a@exemple.test"}
for refused in (claims(""), claims(" a@exemple.test"), claims("a@exemple.test", count=2), claims("a@exemple.test", default=True),
                claims("a@exemple.test", {"change": True}), scope["run"](None, None)):
    assert refused == {}, refused
print("PAPERLESS_ASSISTANT=PASS")
PY
