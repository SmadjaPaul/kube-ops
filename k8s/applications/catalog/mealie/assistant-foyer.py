"""Lectures de Mealie par l'assistant, au nom de la personne : son foyer, et lui seul.

Mealie n'accepte que des jetons signés par son secret. Ce conteneur, dans le pod de Mealie, traduit donc la clé que la
passerelle calcule, sha256(graine:mealie:adresse signée), en un jeton de session d'une minute du compte de cette
adresse (la règle de la connexion OIDC de Mealie). Mealie applique alors son propre cloisonnement par foyer. Rien n'est écrit (base ouverte en lecture seule),
cinq lectures seulement, et ni clé, ni jeton, ni adresse dans le journal. docs/operations/recettes-assistant.md.
"""

import base64
import hashlib
import hmac
import http.client
import http.server
import json
import os
import re
import sqlite3
import time
import urllib.parse
import uuid

PATHS = re.compile(
    r"/api/(recipes(/[A-Za-z0-9][A-Za-z0-9_-]{0,199})?"
    r"|households/mealplans"
    r"|households/shopping/lists(/[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12})?)"
)
PARAMS = {"search", "page", "perPage", "start_date", "end_date"}
KEY = re.compile(r"Bearer ([0-9a-f]{64})")

SEED = os.environ.get("ASSISTANT_KEY_SEED", "")
NEUTRAL = os.environ.get("ASSISTANT_NEUTRAL_HOUSEHOLD", "")
DATA = os.environ.get("MEALIE_DATA", "/app/data")
UPSTREAM = os.environ.get("MEALIE_UPSTREAM", "127.0.0.1:9000")


def account(presented):
    """Identifiant du compte que la clé désigne, ou None."""
    base = sqlite3.connect(f"file:{DATA}/mealie.db?mode=ro", uri=True, timeout=5)
    try:
        rows = base.execute(
            "SELECT u.id, u.email, h.name FROM users u JOIN households h ON h.id = u.household_id "
            "WHERE u.email IS NOT NULL AND u.email <> ''"
        ).fetchall()
    finally:
        base.close()
    found = set()
    for user_id, email, household in rows:
        for address in {email, email.lower()}:
            expected = hashlib.sha256(f"{SEED}:mealie:{address}".encode()).hexdigest()
            if hmac.compare_digest(expected, presented):
                found.add((user_id, household))
    # Deux comptes pour une clé (même adresse à la casse près) : personne.
    if len(found) != 1:
        return None
    user_id, household = found.pop()
    # Le foyer d'attente réunit des personnes qui ne vivent pas forcément ensemble : rien n'est lu tant que la personne
    # n'est pas placée.
    if not NEUTRAL or household == NEUTRAL:
        return None
    return str(uuid.UUID(user_id))


def session_token(user_id):
    """Jeton de session d'une minute, sous la forme de Mealie (core/security/tokens.py)."""
    with open(f"{DATA}/.secret", encoding="utf-8") as handle:
        secret = handle.read()
    now = int(time.time())

    def encode(raw):
        return base64.urlsafe_b64encode(raw).rstrip(b"=")

    signed = b".".join(
        encode(json.dumps(part, separators=(",", ":")).encode())
        for part in ({"alg": "HS256", "typ": "JWT"}, {"sub": user_id, "iss": "mealie", "iat": now, "exp": now + 60})
    )
    return (signed + b"." + encode(hmac.new(secret.encode(), signed, hashlib.sha256).digest())).decode()


class Handler(http.server.BaseHTTPRequestHandler):
    timeout = 30

    def log_message(self, format, *args):
        pass

    def answer(self, status, body=b'{"detail": "refused"}'):
        self.send_response(status)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        path, _, query = self.path.partition("?")
        if not PATHS.fullmatch(path):
            return self.answer(404)
        key = KEY.fullmatch(self.headers.get("authorization", ""))
        if len(SEED) < 32 or not key:
            return self.answer(401)
        try:
            user_id = account(key.group(1))
            if user_id is None:
                return self.answer(401)
            token = session_token(user_id)
            kept = urllib.parse.urlencode([p for p in urllib.parse.parse_qsl(query) if p[0] in PARAMS])
            upstream = http.client.HTTPConnection(UPSTREAM, timeout=15)
            try:
                upstream.request("GET", path + ("?" + kept if kept else ""), headers={"authorization": "Bearer " + token})
                response = upstream.getresponse()
                body = response.read()
            finally:
                upstream.close()
        except (OSError, sqlite3.Error, ValueError, http.client.HTTPException) as error:
            print(f"lecture en échec : {type(error).__name__}", flush=True)
            return self.answer(502)
        self.answer(response.status, body)


def main():
    http.server.ThreadingHTTPServer(("", int(os.environ.get("PORT", "8090"))), Handler).serve_forever()


if __name__ == "__main__":
    main()
