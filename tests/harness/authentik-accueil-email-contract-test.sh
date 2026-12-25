#!/usr/bin/env bash
# PLT-1112: the welcome e-mail is a separate stage with its own templates from
# Git, mounted in server and worker; the neutral password e-mail is unchanged.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
fail() { echo "AUTHENTIK_ACCUEIL_EMAIL=FAIL $*" >&2; exit 1; }

python3 - k8s/infrastructure/auth/authentik <<'PY' || fail "contract"
import re, sys, yaml

class Loader(yaml.SafeLoader):
    pass

def tag(loader, suffix, node):
    if isinstance(node, yaml.SequenceNode):
        return ["!" + suffix, loader.construct_sequence(node, deep=True)]
    if isinstance(node, yaml.MappingNode):
        return ["!" + suffix, loader.construct_mapping(node, deep=True)]
    return ["!" + suffix, loader.construct_scalar(node)]

Loader.add_multi_constructor("!", tag)
root = sys.argv[1]
load = lambda p: yaml.load(open(f"{root}/{p}"), Loader=Loader)
entries = load("extra/blueprints/flows-password-setup.yaml")["entries"]
stages = {e["identifiers"]["name"]: e["attrs"] for e in entries
          if e.get("model") == "authentik_stages_email.emailstage"}

# Negative: the neutral stage keeps the upstream template and subject.
neutral = stages["password-setup-email"]
assert neutral["template"] == "email/password_reset.html", "neutral template changed"
assert neutral["subject"] == "smadja.dev : définissez votre mot de passe", "neutral subject changed"
assert stages["accueil-email"]["template"] == "email/accueil.html"

# Both versions are generated, and no key shadows an upstream template.
generators = {g["name"]: g["files"] for g in load("extra/kustomization.yml")["configMapGenerator"]}
assert sorted(generators["authentik-email-templates"]) == [
    "./email-templates/accueil.html", "./email-templates/accueil.txt",
], "html and txt versions are both required"

# Mounted in every authentik deployment (server and worker).
values = load("values.yaml")["global"]
assert {"name": "email-templates", "mountPath": "/templates/email", "readOnly": True} in values["volumeMounts"]
assert {"name": "email-templates", "configMap": {"name": "authentik-email-templates"}} in values["volumes"]

html = open(f"{root}/extra/email-templates/accueil.html").read()
text = open(f"{root}/extra/email-templates/accueil.txt").read()
for name, body in (("html", html), ("txt", text)):
    sent = re.sub(r"{% comment %}.*?{% endcomment %}", "", body, flags=re.S)
    for needle in ("{{ user.name }}", "{{ url }}", "{{ expires|timeuntil }}", "{% language 'fr' %}",
                   "de la part de Paul", "Choisir mon mot de passe", "https://ai.smadja.dev",
                   "Bonjour, aide-moi à démarrer", "intelligence artificielle extérieur",
                   "Demande à Paul"):
        assert needle in sent, f"{name}: missing {needle}"

# Negative: the first name is always escaped in HTML.
assert not re.search(r"\|\s*safe|autoescape\s+off|{%\s*include|{%\s*extends", html), "html must keep autoescape"
# Negative: no remote or embedded resource.
assert not re.search(r"<img|<link|<script|<iframe|url\(|@import|\bsrc\s*=", html, flags=re.I)
assert 'name="viewport"' in html

# Redirect: after user-login, only behind the welcome policy.
ids = {e["id"]: e for e in entries if "id" in e}
binding = ids["accueil-redirect-binding"]
assert binding["identifiers"]["order"] == 101 and binding["attrs"]["evaluate_on_plan"] is True
assert ids["accueil-redirect"]["attrs"] == {"mode": "static", "target_static": "https://ai.smadja.dev"}
redirects = [e for e in entries if e.get("model") == "authentik_stages_redirect.redirectstage"]
bound = [e for e in entries if e.get("model") == "authentik_flows.flowstagebinding"
         and e["identifiers"]["stage"] == ["!KeyOf", "accueil-redirect"]]
assert len(redirects) == 1 and bound == [binding], "no second, unconditioned redirect"
gates = [e for e in entries if e.get("model") == "authentik_policies.policybinding"
         and e["identifiers"]["target"] == ["!KeyOf", "accueil-redirect-binding"]]
assert len(gates) == 1 and not gates[0]["attrs"].get("negate"), "redirect must stay conditioned"
assert gates[0]["attrs"].get("enabled", True) is True, "a disabled policy binding unconditions the redirect"
assert binding["attrs"].get("re_evaluate_policies") is False, "the policy must be read when the link is created only"
expression = ids[gates[0]["identifiers"]["policy"][1]]["attrs"]["expression"]

# Negative cases, run on the policy text itself.
scope = {}
exec("def policy(request):\n" + "".join(f"    {line}\n" for line in expression.splitlines()), scope)

def lands(attributes, has_password):
    user = type("U", (), {"attributes": attributes, "has_usable_password": lambda self: has_password})()
    return scope["policy"](type("R", (), {"user": user})())

assert lands({"accueil": True}, False), "welcomed account, first password"
for attributes, has_password in (({}, False), ({}, True), ({"accueil": False}, False),
                                 ({"accueil": "false"}, False), ({"accueil": True}, True)):
    assert not lands(attributes, has_password), f"must not redirect: {attributes} {has_password}"
PY

echo 'AUTHENTIK_ACCUEIL_EMAIL=PASS STATIC; DELIVERY AND RENDERING ARE RUNTIME-ONLY'
