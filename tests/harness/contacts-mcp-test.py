"""Adaptateur contacts : serveur CardDAV fictif local, données inventées. PASS = outils lecture seule corrects."""
import importlib.util, json, sys, threading, urllib.request, urllib.error
from http.server import BaseHTTPRequestHandler, HTTPServer

spec = importlib.util.spec_from_file_location("c", "k8s/applications/platform/mcp-gateway/contacts-mcp/contacts_mcp.py")
c = importlib.util.module_from_spec(spec); spec.loader.exec_module(c)

CARDS = {
 "/b/ada.vcf": "BEGIN:VCARD\r\nVERSION:3.0\r\nUID:u1\r\nFN:Ada Exemple\r\nORG:Atelier;Test\r\nEMAIL;TYPE=work:ada@example.invalid\r\nTEL:+33 0 00 00 00 01\r\nPHOTO:AAAA\r\nNOTE:secret\r\nADR:;;1 rue Fictive\r\nEND:VCARD\r\n",
 "/b/bob.vcf": "BEGIN:VCARD\r\nVERSION:4.0\r\nFN:Bob\r\n Fictif\r\nTEL;VALUE=uri:tel:+33100000002\r\nEND:VCARD\r\n",
}
seen = []
class Fake(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_PROPFIND(self):
        seen.append(self.headers["Authorization"])
        body = ('<d:multistatus xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:carddav">'
                '<d:response><d:href>/</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop></d:propstat></d:response>'
                '<d:response><d:href>/b/</d:href><d:propstat><d:prop><d:displayname>Famille</d:displayname><d:resourcetype><d:collection/><c:addressbook/></d:resourcetype></d:prop></d:propstat></d:response>'
                '</d:multistatus>').encode()
        self.send_response(207); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
    def do_REPORT(self):
        rs = "".join(f'<d:response><d:href>{h}</d:href><d:propstat><d:prop><c:address-data>{v.replace("&","&amp;")}</c:address-data></d:prop></d:propstat></d:response>' for h, v in CARDS.items())
        body = f'<d:multistatus xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:carddav">{rs}</d:multistatus>'.encode()
        self.send_response(207); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
    def do_PUT(self): self.send_response(500); self.end_headers(); raise SystemExit("ecriture interdite")

fake = HTTPServer(("127.0.0.1", 0), Fake); threading.Thread(target=fake.serve_forever, daemon=True).start()
dav = c.CardDav(f"http://127.0.0.1:{fake.server_port}/", "u", "tok")
srv = HTTPServer(("127.0.0.1", 0), c.handler(dav, "bear")); threading.Thread(target=srv.serve_forever, daemon=True).start()
url = f"http://127.0.0.1:{srv.server_port}"

def post(msg, token="bear", path="/mcp"):
    r = urllib.request.Request(url + path, json.dumps(msg).encode(), {"Authorization": f"Bearer {token}", "Content-Length": str(len(json.dumps(msg)))}, method="POST")
    try:
        with urllib.request.urlopen(r) as x: return x.status, (json.loads(x.read() or b"null"))
    except urllib.error.HTTPError as e: return e.code, None
def tool(name, **a):
    s, r = post({"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": name, "arguments": a}})
    assert s == 200, s
    return r["result"], json.loads(r["result"]["content"][0]["text"]) if not r["result"].get("isError") else r["result"]["content"][0]["text"]

fails = []
def check(ok, msg):
    if not ok: fails.append(msg)

check(post({"jsonrpc": "2.0", "id": 1, "method": "ping"}, token="mauvais")[0] == 401, "jeton refuse")
check(post({"jsonrpc": "2.0", "id": 1, "method": "ping"}, path="/x")[0] in (401, 404), "chemin inconnu")
check(post({"jsonrpc": "2.0", "method": "notifications/initialized"})[0] == 202, "notification 202")
s, r = post({"jsonrpc": "2.0", "id": 1, "method": "tools/list"})
check(sorted(t["name"] for t in r["result"]["tools"]) == ["get_contact", "list_addressbooks", "search_contacts"], "trois outils, lecture seule")
_, books = tool("list_addressbooks")
check(len(books) == 1 and books[0]["nom"] == "Famille" and books[0]["url"].endswith("/b/"), "un carnet")
_, hits = tool("search_contacts", query="ada")
check(len(hits) == 1 and hits[0]["emails"] == ["ada@example.invalid"] and hits[0]["organisation"] == "Atelier Test", "recherche par nom")
check("PHOTO" not in json.dumps(hits) and "secret" not in json.dumps(hits) and "Fictive" not in json.dumps(hits), "ni photo, ni note, ni adresse")
_, hits = tool("search_contacts", query="3310000")
check(len(hits) == 1 and hits[0]["nom"] == "BobFictif" and hits[0]["telephones"] == ["+33100000002"], "recherche par telephone, ligne pliee")
check(tool("search_contacts", query="zzz")[1] == [], "aucun resultat")
_, one = tool("get_contact", href=hits[0]["href"], addressbookUrl=books[0]["url"])
check(one["nom"] == "BobFictif", "get_contact")
check(tool("get_contact", href="http://evil.invalid/x", addressbookUrl=books[0]["url"])[0].get("isError"), "href hors serveur refuse")
check(tool("create_contact")[0].get("isError"), "aucune ecriture")
check(all(a.startswith("Basic ") for a in seen) and seen, "compte du serveur transmis")
# Compte par requete : en-tetes poses par la passerelle ; un seul des deux est refuse.
def post_h(extra):
    h = {"Authorization": "Bearer bear", **extra}
    body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "list_addressbooks", "arguments": {}}}).encode()
    try:
        return urllib.request.urlopen(urllib.request.Request(url + "/mcp", body, {**h, "Content-Length": str(len(body))}, method="POST")).status
    except urllib.error.HTTPError as e: return e.code
seen.clear()
check(post_h({"X-Carddav-User": "sujet", "X-Carddav-Token": "jeton"}) == 200, "compte par requete")
import base64
check(seen and seen[-1] == "Basic " + base64.b64encode(b"sujet:jeton").decode(), "le compte de la requete est celui transmis a CardDAV")
check(post_h({"X-Carddav-User": "sujet"}) == 400, "un seul en-tete de compte refuse")
print("CONTACTS_MCP=" + ("PASS" if not fails else "FAIL " + "; ".join(fails)))
sys.exit(1 if fails else 0)
