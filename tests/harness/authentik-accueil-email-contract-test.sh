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
                   "C'est Paul. Je t'ouvre", "À très vite,", "Choisis ton mot de passe", "« Continuer avec Authentik »",
                   "Il connaît tes applications et leur état, me transmet tes demandes et te guide pour tout",
                   "Ne lui donne aucun mot de passe", "Dis-le-moi"):
        assert needle in sent, f"{name}: missing {needle}"
    # Short on purpose: 200 words at most. Devices, travel, security and approach are told by the assistant.
    words = re.sub(r"{%.*?%}", "", text, flags=re.S).split()
    assert len([w for w in words if re.search(r"\w", w)]) <= 200, f"{name}: {len(words)} words"
    # D-2026-12-25-02: the person knows and accepts the outside AI service before anything reaches it. Opening Rakazo already
    # sends the first name, so the notice comes before that address, and before the message to copy.
    notice = sent.index("Il s'appuie sur MiniMax, un service extérieur qui lit ce que tu lui écris et connaît ton prénom : l'utiliser, c'est l'accepter.")
    assert notice < sent.index("https://ai.smadja.dev") and notice < sent.index("Bonjour, aide-moi à démarrer"), f"{name}: notice after the message"
    # Written for people who do not live at Paul's, by Paul himself.
    assert not re.search(r"(?i)enceinte|lumière|foyer|maison|Paul (veut|a |héberge|décide)|pseudonym|anonyme|services de l'État|chiffr|mises à jour|sauvegard", sent), f"{name}: wording"
    # Not connected today: the e-mail never says that the assistant reads files or passwords.
    assert not re.search(r"(?i)tes (fichiers|photos|documents|mots de passe)", sent), f"{name}: promises an access that does not exist"
    # Rakazo sends an account without an assistant away from the setup page: the assistant comes first, the message last.
    # Every press counts on the setup page (seen on screen): nothing shows up before the search button, and the last
    # « Continuer » is active too early, so the person waits for « Connecté ».
    at = 0
    for step in ("Choisis ton mot de passe", "« Continuer avec Authentik »", "te dit bonjour", "/integrations/setup",
                 "écris « mes applications »", "« Rechercher sur integrations.sh »", "« Connecter »", "« Continuer »",
                 "Quand tu vois « Connecté »", "appuie encore sur « Continuer »",
                 "« Bonjour, aide-moi à démarrer. Montre-moi mes applications. »"):
        assert step in sent[at:], f"{name}: step missing or out of order: {step}"
        at = sent.index(step, at) + len(step)
    # Negative: the person never copies nor types the address of the connector.
    assert "mcp.smadja.dev" not in sent, f"{name}: connector address in the e-mail"

# Negative: the first name is always escaped in HTML.
assert not re.search(r"\|\s*safe|autoescape\s+off|{%\s*include|{%\s*extends", html), "html must keep autoescape"
# Negative: no remote or embedded resource.
assert not re.search(r"<img|<link|<script|<iframe|url\(|@import|\bsrc\s*=", html, flags=re.I)
assert 'name="viewport"' in html
PY

echo 'AUTHENTIK_ACCUEIL_EMAIL=PASS STATIC; DELIVERY AND RENDERING ARE RUNTIME-ONLY'
