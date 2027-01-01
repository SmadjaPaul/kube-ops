"""PLT-1185 : essai de l'echange de jeton d'Orilue (docs/operations/orilue-mcp.md), dans le vrai Authentik.

Lance par `ak shell -c`, avec le blueprint prepare sur l'entree standard. Tout se passe dans une transaction annulee
a la fin, meme apres une erreur ou une coupure : ni client, ni personne, ni jeton, ni evenement ne reste. Le secret
d'echange est tire ici et disparait avec le processus. Aucun jeton n'est affiche, seulement ses revendications.
"""

import base64
import os
import secrets
import sys
from datetime import timedelta

import jwt
from authentik.blueprints.v1.importer import Importer, transaction_rollback
from authentik.core.models import Group, User
from authentik.providers.oauth2.id_token import IDToken
from authentik.providers.oauth2.models import AccessToken, OAuth2Provider
from django.test import Client
from django.utils import timezone

OWNER = "hermes-personal-t-6e91c2a8-owner"
EXCHANGE = "urn:ietf:params:oauth:grant-type:token-exchange"
NAMES = ["mcp-orilue", "mcp-orilue-echange", "orilue-agent"]
secret = os.environ["MCP_ORILUE_CLIENT_SECRET"] = secrets.token_hex(24)
failures = []


def check(name, passed):
    print(f"{'PASS' if passed else 'FAIL'} {name}")
    if not passed:
        failures.append(name)


def call(client, client_secret, **form):
    basic = base64.b64encode(f"{client}:{client_secret}".encode()).decode()
    answer = Client().post("/application/o/token/", form, secure=True, headers={
        "host": "auth.smadja.dev", "authorization": f"Basic {basic}"})
    return answer.status_code, answer.json()


def signed_in(user, client):
    """Jeton que la route recoit apres la connexion de la personne. La page de connexion n'est pas jouee."""
    provider, now = OAuth2Provider.objects.get(client_id=client), timezone.now()
    token = AccessToken(provider=provider, user=user, auth_time=now, expires=now + timedelta(minutes=5), scope=["openid", "orilue"])
    request = Client().get("/", secure=True, headers={"host": "auth.smadja.dev"}).wsgi_request
    token.id_token = IDToken.new(provider, token, request)
    token.save()
    return token.token


def verified(token):
    """En-tete et revendications, si la cle du client `orilue-agent` a signe ce jeton pour Orilue ; sinon rien."""
    provider = OAuth2Provider.objects.get(client_id="orilue-agent")
    key, _ = provider.jwt_key
    try:
        claims = jwt.decode(token, key.public_key(), algorithms=["RS256"], audience="orilue-agent",
                            issuer="https://auth.smadja.dev/application/o/orilue-agent/")
        return jwt.get_unverified_header(token), claims
    except jwt.PyJWTError:
        return {}, {}


def exchange(subject, client="mcp-orilue-echange", password=secret, audience="orilue-agent"):
    return call(client, password, grant_type=EXCHANGE, audience=audience, scope="orilue.read",
                subject_token=subject, subject_token_type="urn:ietf:params:oauth:token-type:access_token")


def trial(blueprint):
    # Le blueprint dont celui-ci depend est deja applique : ne pas le rejouer.
    importer = Importer.from_string(blueprint)
    importer.blueprint.entries = [e for e in importer.blueprint.entries if e.model != "authentik_blueprints.metaapplyblueprint"]
    applied = importer.apply()
    check("blueprint applique", applied)
    if not applied:
        return
    target = OAuth2Provider.objects.get(client_id="orilue-agent")
    check("orilue-agent sans aucun grant_type", target.grant_types == [])

    group = Group.objects.get(name=OWNER)
    people = [User.objects.create(username=f"essai-orilue-{secrets.token_hex(4)}", name="Essai") for _ in range(2)]
    for person in people:
        person.groups.add(group)
    for person in people:
        status, body = exchange(signed_in(person, "mcp-orilue"))
        check("echange accepte", status == 200)
        header, claims = verified(body.get("access_token", ""))
        check("signature RS256 verifiee, avec kid", bool(claims) and bool(header.get("kid")))
        check("sujet = la personne", claims.get("sub") == person.uid)
        check("acteur = la route", claims.get("act") == {"sub": "mcp-orilue"})
        check("emetteur, audience, client, portee", [claims.get(k) for k in ("iss", "aud", "azp", "scope")] == [
            "https://auth.smadja.dev/application/o/orilue-agent/", "orilue-agent", "orilue-agent", "orilue.read"])
        check("10 minutes au plus", 0 < claims.get("exp", 0) - claims.get("iat", 0) <= 600)

    person, subject = people[0], signed_in(people[0], "mcp-orilue")
    agent_token = exchange(subject)[1].get("access_token", "")
    check("refus : mauvais secret", exchange(subject, password="faux")[0] != 200)
    check("refus : jeton d'un autre client", exchange(agent_token)[0] != 200)
    check("refus : client de la personne", exchange(subject, client="mcp-orilue", password="")[0] != 200)
    for grant in ("client_credentials", "password", "refresh_token", "authorization_code", EXCHANGE):
        status, _ = call("orilue-agent", target.client_secret, grant_type=grant, scope="orilue.read", username=person.username,
                         password="x", subject_token=subject, subject_token_type="urn:ietf:params:oauth:token-type:access_token")
        check(f"refus : orilue-agent par {grant.rsplit(':', 1)[-1]}", status != 200)
    page = Client().get("/application/o/authorize/", {"client_id": "orilue-agent", "response_type": "code", "scope": "orilue.read",
                        "redirect_uri": "https://example.invalid/"}, secure=True, headers={"host": "auth.smadja.dev"})
    check("refus : connexion directe a orilue-agent", "code=" not in page.headers.get("Location", "") and page.status_code != 200)
    person.groups.remove(group)
    check("coupure : hors du groupe, plus d'echange", exchange(subject)[0] != 200)


blueprint = sys.stdin.read()
before = OAuth2Provider.objects.filter(client_id__in=NAMES).count(), User.objects.count()
try:
    with transaction_rollback():
        trial(blueprint)
except Exception as error:  # noqa: BLE001 — le type seul : un message peut citer une valeur
    check(f"essai interrompu par {type(error).__name__}", False)
check("rien ne reste", before == (OAuth2Provider.objects.filter(client_id__in=NAMES).count(), User.objects.count()))
print("ORILUE_AGENT_ESSAI=" + ("FAIL" if failures else "PASS"))
sys.exit(1 if failures else 0)
