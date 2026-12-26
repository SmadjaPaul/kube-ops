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
    sent = sent.replace("&nbsp;", " ")
    for needle in ("{{ user.name }}", "{{ url }}", "{{ expires|timeuntil }}", "{% language 'fr' %}",
                   "de la part de Paul", "Choisir mon mot de passe", "https://ai.smadja.dev",
                   "Bonjour, aide-moi à démarrer. Montre-moi mes applications.",
                   "https://ai.smadja.dev/integrations/setup", "« maison »", "« Rechercher sur integrations.sh »", "« Connecter »", "« Continuer »", "intelligence artificielle extérieur",
                   "Demande à Paul"):
        assert needle in sent, f"{name}: missing {needle}"
    # Apps on the person's devices: official page only, and the person installs (the assistant cannot do it on a phone).
    for needle in ("les films, séries et musique", "Sur ordinateur : ton assistant et la messagerie", "https://rakazo.com/download",
                   "« Aide-moi à préparer mon téléphone. »", "un lien à la fois", "C'est toi qui installes",
                   "Rien n'est infaillible", "seulement en France", "avant de partir", "à Paul, qui décide"):
        assert needle in sent, f"{name}: missing {needle}"
    # Written for people who do not live at Paul's: nothing about his household (« Maison » is the connector's name).
    assert "sur son serveur, chez lui" in sent and not re.search(r"(?i)enceinte|lumière|foyer|à la maison", sent), f"{name}: household wording"
    # The person knows about the outside AI service before the message to copy.
    assert sent.index("intelligence artificielle extérieur") < sent.index("Bonjour, aide-moi à démarrer"), f"{name}: notice after the message"
    # Rakazo sends an account without an assistant away from the setup page: the assistant comes first, the message last.
    steps = [sent.index(s) for s in ("Étape 1.", "te dise bonjour", "Étape 2.", "/integrations/setup", "« maison »",
                                     "« Continuer »", "Bonjour, aide-moi à démarrer")]
    assert steps == sorted(steps), f"{name}: steps out of order"
    # Negative: the person never copies nor types the address of the connector.
    assert "mcp.smadja.dev" not in sent, f"{name}: connector address in the e-mail"

# Negative: the first name is always escaped in HTML.
assert not re.search(r"\|\s*safe|autoescape\s+off|{%\s*include|{%\s*extends", html), "html must keep autoescape"
# Negative: no remote or embedded resource.
assert not re.search(r"<img|<link|<script|<iframe|url\(|@import|\bsrc\s*=", html, flags=re.I)
assert 'name="viewport"' in html
PY

echo 'AUTHENTIK_ACCUEIL_EMAIL=PASS STATIC; DELIVERY AND RENDERING ARE RUNTIME-ONLY'
