"""PLT-1185 : membres et identites pour l'essai d'Orilue (docs/operations/orilue-mcp.md, etape 4), dans Authentik.

Lance par `ak shell -c`, avec un mot sur l'entree standard :
  membres   qui peut se servir de la route, groupes enfants compris. Lecture seule.
  paul      les variables de person_space.py pour le seul membre du groupe. Lecture seule.
  fictive   les memes pour une personne fictive, et son vrai jeton `orilue-agent` (10 minutes). La personne n'existe que
            dans une transaction annulee : aucun compte, aucun membre de plus. Son identifiant fixe garde le meme sujet.
Les lignes ORILUE_ vont dans un fichier aux droits 600, jamais a l'ecran : voir la fiche.
"""

import base64
import os
import sys
from datetime import timedelta

from authentik.blueprints.v1.importer import transaction_rollback
from authentik.core.models import Group, User
from authentik.providers.oauth2.id_token import IDToken
from authentik.providers.oauth2.models import AccessToken, OAuth2Provider
from django.test import Client
from django.utils import timezone

OWNER = "hermes-personal-t-6e91c2a8-owner"
FICTIVE = 2_147_483_001  # loin des vrais identifiants
TOKEN_TYPE = "urn:ietf:params:oauth:token-type:access_token"


def identity(person):
    """Les trois clients ont `hashed_user_id` : le sujet de la personne est le meme partout."""
    for name, value in (("API_ISSUER", "https://auth.smadja.dev/application/o/orilue-api/"), ("API_SUBJECT", person.uid),
                        ("AGENT_ISSUER", "https://auth.smadja.dev/application/o/orilue-agent/"), ("AGENT_SUBJECT", person.uid),
                        ("AGENT", "mcp-orilue")):
        print(f"ORILUE_SPACE_{name}={value}")


def agent_token(person):
    """Le jeton que la passerelle obtiendrait : connexion simulee, puis le vrai echange."""
    provider, now = OAuth2Provider.objects.get(client_id="mcp-orilue"), timezone.now()
    login = AccessToken(provider=provider, user=person, auth_time=now, expires=now + timedelta(minutes=5), scope=["openid", "orilue"])
    login.id_token = IDToken.new(provider, login, Client().get("/", secure=True, headers={"host": "auth.smadja.dev"}).wsgi_request)
    login.save()
    basic = base64.b64encode(f"mcp-orilue-echange:{os.environ['MCP_ORILUE_CLIENT_SECRET']}".encode()).decode()
    answer = Client().post("/application/o/token/", {
        "grant_type": "urn:ietf:params:oauth:grant-type:token-exchange", "audience": "orilue-agent", "scope": "orilue.read",
        "subject_token": login.token, "subject_token_type": TOKEN_TYPE},
        secure=True, headers={"host": "auth.smadja.dev", "authorization": f"Basic {basic}"})
    if answer.status_code != 200:
        sys.exit(f"ECHEC echange refuse : {answer.status_code}")
    return answer.json()["access_token"]


def main(word):
    group = Group.objects.get(name=OWNER)
    if word == "fictive":
        if User.objects.filter(pk=FICTIVE).exists():
            sys.exit("ECHEC l'identifiant fictif est pris")
        with transaction_rollback():
            person = User.objects.create(pk=FICTIVE, username="essai-orilue-fictif", name="Essai")
            person.groups.add(group)
            identity(person)
            print(f"ORILUE_JETON={agent_token(person)}")
        return
    everyone = Group.objects.filter(pk=group.pk).with_descendants()
    members = list(User.objects.filter(groups__in=everyone).distinct())
    if word == "membres":
        for name, kind, active in User.objects.filter(pk__in=[m.pk for m in members]).values_list("username", "type", "is_active"):
            print(f"MEMBRE {name} type={kind} actif={active}")
        print(f"MEMBRES={len(members)}")
    elif word == "paul" and len(members) == 1:
        identity(members[0])
    else:
        sys.exit("ECHEC mot inconnu, ou groupe de plusieurs personnes")


main(sys.stdin.read().strip())
