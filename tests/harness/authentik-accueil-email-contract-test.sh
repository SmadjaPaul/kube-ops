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
                   "C'est Paul. Je t'ouvre", "À très vite,", "Choisir mon mot de passe", "https://ai.smadja.dev",
                   "Bonjour, aide-moi à démarrer. Montre-moi mes applications.",
                   "https://ai.smadja.dev/integrations/setup", "« mes applications »", "« Rechercher sur integrations.sh »", "« Connecter »", "« Continuer avec Authentik »", "« Continuer »", "réponds-lui en français", "intelligence artificielle extérieur",
                   "je t'en renvoie un"):
        assert needle in sent, f"{name}: missing {needle}"
    # Apps on the person's devices: official page only, and the person installs (the assistant cannot do it on a phone).
    for needle in ("les films, séries et musique", "Sur ordinateur : ton assistant, la messagerie et, sur Mac ou Linux, les fichiers", "https://rakazo.com/download",
                   "« Aide-moi à préparer mon téléphone. »", "un lien à la fois", "C'est toi qui installes",
                   "Rien n'est infaillible", "Si le sujet t'intéresse, parles-en avec ton assistant", "seulement en France", "avant de partir", "il me transmet ta demande",
                   "MiniMax voit ton prénom et lit vos échanges", "n'écris jamais un mot de passe", "ton assistant connaît tout ça, demande-lui"):
        assert needle in sent, f"{name}: missing {needle}"
    # Written for people who do not live at Paul's: nothing about his household.
    assert "sur mon serveur, chez moi" in sent and not re.search(r"(?i)enceinte|lumière|foyer|maison", sent), f"{name}: household wording"
    # Paul writes himself. No technical detail on security: the assistant answers from its own sheet.
    assert not re.search(r"Paul (veut|a |héberge|décide)|pseudonym|anonyme|services de l'État|chiffr|mises à jour|sauvegard", sent), f"{name}: third person or unproven claim"
    # The person knows about the outside AI service before the message to copy.
    assert sent.index("intelligence artificielle extérieur") < sent.index("Bonjour, aide-moi à démarrer"), f"{name}: notice after the message"
    # Rakazo sends an account without an assistant away from the setup page: the assistant comes first, the message last.
    steps = [sent.index(s) for s in ("Étape 1.", "te dise bonjour", "Étape 2.", "/integrations/setup", "« mes applications »",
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
