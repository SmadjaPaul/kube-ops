"""Serveur MCP d'essai (PLT-1190) : une question à choix dans la conversation. Données fictives, bibliothèque standard seule.

Un seul outil, `proposer_creneau` : il propose trois créneaux inventés et rend le choix. Il n'écrit rien et n'appelle personne.
La question passe par l'elicitation MCP, version 2026-07-28 : premier appel -> `input_required` ; le client affiche la
question, puis rappelle l'outil avec la réponse. Sans état : `requestState` est signé (HMAC) et expire. Client sans
elicitation : le résultat est la liste en texte.
Variables : MCP_AUTH_TOKEN (jeton porteur de la passerelle), MCP_PORT (défaut 3000). Rien n'est écrit dans le journal.
"""
import base64
import hashlib
import hmac
import json
import os
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

VERSION = "2026-07-28"
LEGACY = ("2025-11-25", "2025-06-18", "2025-03-26")
META = "io.modelcontextprotocol/"
INFO = {"name": "essai-cartes", "version": "1.0.0"}
STATE_SECONDS = 1800
SLOTS = {"mardi-10h": "Mardi à 10 h", "mercredi-14h": "Mercredi à 14 h 30", "vendredi-9h": "Vendredi à 9 h"}
NONE = "aucun"
TOOLS = [{
    "name": "proposer_creneau",
    "description": "Essai, données fictives : demande à la personne de choisir un créneau de rendez-vous inventé. "
                   "La question s'affiche dans la conversation ; ne la répète pas en texte. Rien n'est réservé.",
    "inputSchema": {"type": "object", "properties": {
        "sujet": {"type": "string", "maxLength": 80, "description": "Sujet du rendez-vous fictif."}},
        "additionalProperties": False},
    "annotations": {"readOnlyHint": True, "destructiveHint": False, "idempotentHint": True, "openWorldHint": False}}]


class BadParams(ValueError):
    """Paramètres refusés : erreur JSON-RPC -32602."""


def seal(key, subject, now):
    body = base64.urlsafe_b64encode(json.dumps({"sujet": subject, "exp": int(now) + STATE_SECONDS}).encode()).decode()
    return body + "." + hmac.new(key, body.encode(), hashlib.sha256).hexdigest()


def check_state(key, state, subject, now):
    body, _, mac = state.partition(".") if isinstance(state, str) else ("", "", "")
    if not hmac.compare_digest(mac.encode(), hmac.new(key, body.encode(), hashlib.sha256).hexdigest().encode()):
        raise BadParams("requestState refusé")
    data = json.loads(base64.urlsafe_b64decode(body))
    if data["exp"] < now or data["sujet"] != subject:
        raise BadParams("requestState expiré ou d'un autre appel")


def text(message, **structured):
    return {"content": [{"type": "text", "text": message}], **({"structuredContent": structured} if structured else {})}


def propose(key, params, can_ask, now):
    args = params.get("arguments") or {}
    subject = args.get("sujet", "Rendez-vous d'essai") if isinstance(args, dict) else None
    if not isinstance(subject, str) or len(subject) > 80 or set(args) - {"sujet"}:
        raise BadParams("arguments refusés")
    answers = params.get("inputResponses")
    if answers is None:
        if not can_ask:
            return text("Cette application n'affiche pas la question. Créneaux fictifs, à proposer en texte : "
                        + ", ".join(SLOTS.values()) + ". Rien n'est réservé.")
        choices = [{"const": k, "title": v} for k, v in SLOTS.items()] + [{"const": NONE, "title": "Aucun ne convient"}]
        return {"resultType": "input_required", "requestState": seal(key, subject, now), "inputRequests": {"creneau": {
            "method": "elicitation/create", "params": {
                "mode": "form", "message": f"{subject} : quel créneau te convient ? (essai, rien n'est réservé)",
                "requestedSchema": {"type": "object", "required": ["creneau"], "properties": {
                    "creneau": {"type": "string", "title": "Créneau", "oneOf": choices}}}}}}}
    check_state(key, params.get("requestState"), subject, now)
    answer = answers.get("creneau") if isinstance(answers, dict) else None
    action = answer.get("action") if isinstance(answer, dict) else None
    if action in ("decline", "cancel"):
        return text("La personne n'a pas répondu à la question. Ne la repose pas sans son accord.", choix=None)
    content = answer.get("content") if action == "accept" else None
    choice = content.get("creneau") if isinstance(content, dict) else None
    if choice == NONE:
        return text("Aucun créneau ne convient. Demande à la personne ce qui l'arrange.", choix=NONE)
    if not isinstance(choice, str) or choice not in SLOTS:
        raise BadParams("réponse refusée")
    return text(f"Créneau choisi : {SLOTS[choice]}. C'est un essai : rien n'est réservé.", choix=choice)


def rpc(key, msg, now=None):
    """Une requête JSON-RPC -> (code HTTP, réponse), ou (202, None) pour une notification."""
    if not isinstance(msg, dict):
        return 400, None
    mid, method, params = msg.get("id"), msg.get("method"), msg.get("params") or {}
    if mid is None:
        return 202, None
    err = lambda code, message, http=200, **extra: (http, {"jsonrpc": "2.0", "id": mid, "error": {
        "code": code, "message": message, **extra}})
    if not isinstance(params, dict) or not isinstance(params.get("_meta") or {}, dict):
        return err(-32602, "paramètres refusés")
    meta = params.get("_meta") or {}
    version = meta.get(META + "protocolVersion")
    if version not in (None, VERSION):
        return err(-32022, "version non prise en charge", 400, data={"supported": [VERSION], "requested": version})
    modern = version == VERSION
    ok = lambda result: (200, {"jsonrpc": "2.0", "id": mid, "result": {
        **({"resultType": "complete", "_meta": {META + "serverInfo": INFO}} if modern else {}), **result}})
    cache = {"ttlMs": 60000, "cacheScope": "public"} if modern else {}
    if method == "server/discover":
        return ok({"supportedVersions": [VERSION], "capabilities": {"tools": {}}, **cache})
    if method == "initialize":
        asked = params.get("protocolVersion")
        return ok({"protocolVersion": asked if asked in LEGACY else LEGACY[0], "capabilities": {"tools": {}}, "serverInfo": INFO})
    if method == "ping":
        return ok({})
    if method == "tools/list":
        return ok({"tools": TOOLS, **cache})
    if method == "tools/call":
        if params.get("name") != TOOLS[0]["name"]:
            return err(-32602, "outil inconnu")
        # `{}` vaut « formulaire » ; `{"url": {}}` seul ne le vaut pas.
        caps = meta.get(META + "clientCapabilities")
        asks = caps.get("elicitation") if isinstance(caps, dict) else None
        can_ask = modern and isinstance(asks, dict) and (not asks or "form" in asks)
        try:
            return ok(propose(key, params, can_ask, time.time() if now is None else now))
        except BadParams as e:
            return err(-32602, str(e))
    return err(-32601, "méthode inconnue", 404 if modern else 200)


def handler(token):
    key = hashlib.sha256(b"essai-cartes-etat:" + token.encode()).digest()

    class H(BaseHTTPRequestHandler):
        timeout = 15

        def log_message(self, *a):
            pass

        def _send(self, code, obj=None):
            body = b"" if obj is None else json.dumps(obj).encode()
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def do_GET(self):
            self._send(200, {"status": "ok"}) if self.path == "/health" else self._send(405)

        def do_POST(self):
            given = self.headers.get("Authorization", "")
            if self.path != "/mcp":
                return self._send(404)
            if not hmac.compare_digest(given.encode(), f"Bearer {token}".encode()):
                return self._send(401)
            try:
                size = int(self.headers.get("Content-Length", "0"))
                if not 0 < size < 65536:
                    return self._send(413)
                msg = json.loads(self.rfile.read(size))
            except ValueError:
                return self._send(400)
            self._send(*rpc(key, msg))
    return H


def main():
    token = os.environ["MCP_AUTH_TOKEN"]
    if len(token) < 32:
        return "MCP_AUTH_TOKEN trop court"
    ThreadingHTTPServer(("0.0.0.0", int(os.environ.get("MCP_PORT", "3000"))), handler(token)).serve_forever()


if __name__ == "__main__":
    sys.exit(main())
