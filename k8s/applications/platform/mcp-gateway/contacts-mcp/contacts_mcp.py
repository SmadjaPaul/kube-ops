"""Adaptateur MCP de contacts (CardDAV), lecture seule, bibliothèque standard seule.

Appelé par la passerelle MCP uniquement (jeton porteur). Il parle à RustiCal avec le compte et le jeton
d'application de la personne. Compte par requête : en-têtes X-Carddav-User et X-Carddav-Token (posés par la passerelle),
sinon le compte du pod. Outils : list_addressbooks, search_contacts, get_contact. Aucune écriture.
Réponse réduite : nom, organisation, e-mails, téléphones, anniversaire. Ni photo, ni note, ni adresse postale.
Variables : CARDDAV_BASE_URL (carnet d'adresses ou dossier de la personne), CARDDAV_USERNAME, CARDDAV_PASSWORD,
MCP_AUTH_TOKEN, MCP_PORT (défaut 3000). Rien n'est écrit dans le journal.
"""
import base64
import hmac
import json
import os
import re
import sys
import urllib.request
# Source de confiance (RustiCal, réponse plafonnée à 8 Mo) ; expat ne charge aucune entité externe. Pas de defusedxml : image sans pip.
import xml.etree.ElementTree as ET  # nosemgrep: python.lang.security.use-defused-xml
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urljoin, urlsplit

DAV, CARD = "{DAV:}", "{urn:ietf:params:xml:ns:carddav}"
MAX_BYTES = 8 * 1024 * 1024
KEPT = {"FN": "nom", "ORG": "organisation", "BDAY": "anniversaire"}


def vcard_fields(text):
    """vCard 3 ou 4 -> champs gardés. Les lignes pliées sont recollées."""
    lines = re.sub(r"\r?\n[ \t]", "", text).splitlines()
    out = {"emails": [], "telephones": []}
    for line in lines:
        name, _, value = line.partition(":")
        key = name.split(";")[0].upper().rsplit(".", 1)[-1]
        value = value.strip()
        if not value:
            continue
        if key in KEPT:
            out[KEPT[key]] = value.replace(";", " ").strip() if key == "ORG" else value
        elif key == "EMAIL":
            out["emails"].append(value)
        elif key == "TEL":
            out["telephones"].append(value.removeprefix("tel:"))
        elif key == "UID":
            out["uid"] = value
    return out


class CardDav:
    def __init__(self, base, user, password, opener=None):
        self.base = base.rstrip("/") + "/"
        self.auth = "Basic " + base64.b64encode(f"{user}:{password}".encode()).decode()
        self.opener = opener or urllib.request.build_opener()

    def _request(self, method, url, body, depth):
        req = urllib.request.Request(url, data=body.encode(), method=method, headers={
            "Authorization": self.auth, "Depth": depth, "Content-Type": "application/xml; charset=utf-8"})
        with self.opener.open(req, timeout=10) as r:
            data = r.read(MAX_BYTES + 1)
        if len(data) > MAX_BYTES:
            raise ValueError("réponse trop grande")
        return ET.fromstring(data)

    def _allowed(self, href):
        """Un href du serveur reste sur le même hôte et sous la base : pas de redirection vers ailleurs."""
        url = urljoin(self.base, href)
        b, u = urlsplit(self.base), urlsplit(url)
        if (u.scheme, u.netloc) != (b.scheme, b.netloc):
            raise ValueError("adresse hors du serveur")
        return url

    def addressbooks(self):
        body = ('<d:propfind xmlns:d="DAV:"><d:prop><d:resourcetype/><d:displayname/></d:prop></d:propfind>')
        root = self._request("PROPFIND", self.base, body, "1")
        books = []
        for r in root.iter(DAV + "response"):
            if r.find(f".//{DAV}resourcetype/{CARD}addressbook") is None:
                continue
            name = r.findtext(f".//{DAV}displayname") or ""
            books.append({"url": self._allowed(r.findtext(DAV + "href")), "nom": name})
        return books

    def cards(self, book_url):
        body = ('<c:addressbook-query xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:carddav"><d:prop><d:getetag/>'
                '<c:address-data/></d:prop></c:addressbook-query>')
        root = self._request("REPORT", self._allowed(book_url), body, "1")
        found = []
        for r in root.iter(DAV + "response"):
            data = r.findtext(f".//{CARD}address-data")
            if data:
                card = vcard_fields(data)
                card["href"] = self._allowed(r.findtext(DAV + "href"))
                found.append(card)
        return found


TOOLS = [
    {"name": "list_addressbooks", "description": "Liste les carnets d'adresses de la personne.",
     "inputSchema": {"type": "object", "properties": {}, "additionalProperties": False}},
    {"name": "search_contacts", "description": "Cherche des contacts par nom, e-mail, téléphone ou organisation (lecture seule).",
     "inputSchema": {"type": "object", "properties": {
         "query": {"type": "string", "minLength": 1, "maxLength": 100},
         "addressbookUrl": {"type": "string", "maxLength": 500},
         "limit": {"type": "integer", "minimum": 1, "maximum": 50}},
         "required": ["query"], "additionalProperties": False}},
    {"name": "get_contact", "description": "Lit un contact par son adresse (`href`, donnée par search_contacts).",
     "inputSchema": {"type": "object", "properties": {"href": {"type": "string", "maxLength": 500},
                                                      "addressbookUrl": {"type": "string", "maxLength": 500}},
                     "required": ["href", "addressbookUrl"], "additionalProperties": False}},
]


def call_tool(dav, name, args):
    if name == "list_addressbooks":
        return dav.addressbooks()
    if name == "search_contacts":
        q = args["query"].casefold()
        books = [args["addressbookUrl"]] if args.get("addressbookUrl") else [b["url"] for b in dav.addressbooks()]
        hits = []
        for book in books:
            for c in dav.cards(book):
                hay = " ".join([c.get("nom", ""), c.get("organisation", ""), *c["emails"], *c["telephones"]]).casefold()
                if q in hay:
                    hits.append(c)
        return hits[: int(args.get("limit", 20))]
    if name == "get_contact":
        for c in dav.cards(args["addressbookUrl"]):
            if c["href"] == dav._allowed(args["href"]):
                return c
        raise LookupError("contact introuvable")
    raise LookupError("outil inconnu")


def rpc(dav, msg):
    """Une requête JSON-RPC -> réponse, ou None pour une notification."""
    mid, method, params = msg.get("id"), msg.get("method"), msg.get("params") or {}
    if mid is None:
        return None
    ok = lambda result: {"jsonrpc": "2.0", "id": mid, "result": result}
    err = lambda code, text: {"jsonrpc": "2.0", "id": mid, "error": {"code": code, "message": text}}
    if method == "initialize":
        return ok({"protocolVersion": params.get("protocolVersion", "2025-03-26"),
                   "capabilities": {"tools": {}}, "serverInfo": {"name": "contacts-mcp", "version": "1.0.0"}})
    if method == "ping":
        return ok({})
    if method == "tools/list":
        return ok({"tools": TOOLS})
    if method == "tools/call":
        try:
            result = call_tool(dav, params.get("name"), params.get("arguments") or {})
            return ok({"content": [{"type": "text", "text": json.dumps(result, ensure_ascii=False)}]})
        except Exception as e:  # le texte d'une erreur du serveur ne sort pas : il peut porter des données
            text = str(e) if isinstance(e, (LookupError, KeyError)) else "erreur du serveur de contacts"
            return ok({"isError": True, "content": [{"type": "text", "text": text}]})
    return err(-32601, "méthode inconnue")


def handler(dav, token):
    class H(BaseHTTPRequestHandler):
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
            if self.path != "/mcp" or not hmac.compare_digest(given.encode(), f"Bearer {token}".encode()):
                return self._send(401 if self.path == "/mcp" else 404)
            try:
                size = int(self.headers.get("Content-Length", "0"))
                if not 0 < size < 65536:
                    return self._send(413)
                msg = json.loads(self.rfile.read(size))
            except ValueError:
                return self._send(400)
            # Compte par personne (PLT-1155) : la passerelle pose le sujet et le jeton calculé ; sans eux, le compte du pod.
            who, key = self.headers.get("X-Carddav-User"), self.headers.get("X-Carddav-Token")
            use = dav if not (who or key) else CardDav(dav.base, who, key, dav.opener) if who and key else None
            if use is None:
                return self._send(400)
            reply = [r for r in (rpc(use, m) for m in msg) if r] if isinstance(msg, list) else rpc(use, msg)
            self._send(202) if not reply else self._send(200, reply)
    return H


def main():
    env = os.environ
    dav = CardDav(env["CARDDAV_BASE_URL"], env["CARDDAV_USERNAME"], env["CARDDAV_PASSWORD"])
    ThreadingHTTPServer(("0.0.0.0", int(env.get("MCP_PORT", "3000"))), handler(dav, env["MCP_AUTH_TOKEN"])).serve_forever()


if __name__ == "__main__":
    sys.exit(main())
