"""Traducteur de clé BookOrbit : entre la passerelle MCP et BookOrbit (D-2026-12-28-03).

La passerelle calcule sha256(graine:bookorbit:sujet) en hexadécimal (64 caractères) et l'envoie dans X-Api-Key. BookOrbit
n'accepte qu'un jeton « bok_ » + 43 caractères base 62 + somme CRC32 en 6 caractères base 62 (api-key-token.ts, 3.13.0) : le
CEL de la passerelle n'a ni CRC32 ni base 62. Ce service fait la conversion, sans graine ni accès à la base, puis relaie la
requête vers BookOrbit. Même calcul que mes_applications.jeton() de grants.sql.
"""
import http.client
import os
import re
import sys
import zlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

BASE62 = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
HEX64 = re.compile(r"^[0-9a-f]{64}$")
CIBLE = os.environ.get("CIBLE", "bookorbit.media.svc.cluster.local:3000")
PORT = int(os.environ.get("PORT", "8080"))
SANS_RELAIS = {"connection", "keep-alive", "proxy-authenticate", "proxy-authorization", "te", "trailers",
               "transfer-encoding", "upgrade", "host", "content-length", "x-api-key", "authorization", "cookie"}


def base62(valeur, longueur):
    sortie = ""
    while valeur > 0:
        valeur, reste = divmod(valeur, 62)
        sortie = BASE62[reste] + sortie
    return sortie.rjust(longueur, "0")


def jeton(hexa):
    if not HEX64.match(hexa):
        raise ValueError("valeur de départ invalide")
    corps = "bok_" + base62(int(hexa, 16), 43)
    return corps + base62(zlib.crc32(corps.encode()), 6)


class Relais(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_):
        pass

    def repondre(self, code, texte):
        corps = texte.encode()
        self.send_response(code)
        self.send_header("Content-Type", "text/plain; charset=utf-8")
        self.send_header("Content-Length", str(len(corps)))
        self.end_headers()
        self.wfile.write(corps)

    def relayer(self):
        if self.path == "/ready":
            return self.repondre(200, "ok")
        longueur = int(self.headers.get("Content-Length") or 0)
        donnees = self.rfile.read(longueur) if longueur else None
        try:
            clef = jeton(self.headers.get("X-Api-Key", ""))
        except ValueError:
            return self.repondre(401, "clé absente ou mal formée")
        entetes = {k: v for k, v in self.headers.items() if k.lower() not in SANS_RELAIS}
        entetes["X-Api-Key"] = clef
        try:
            liaison = http.client.HTTPConnection(CIBLE.split(":")[0], int(CIBLE.split(":")[1]), timeout=25)
            liaison.request(self.command, self.path, body=donnees, headers=entetes)
            reponse = liaison.getresponse()
            contenu = reponse.read()
        except OSError:
            return self.repondre(502, "BookOrbit injoignable")
        self.send_response(reponse.status)
        for nom, valeur in reponse.getheaders():
            if nom.lower() not in SANS_RELAIS:
                self.send_header(nom, valeur)
        self.send_header("Content-Length", str(len(contenu)))
        self.end_headers()
        self.wfile.write(contenu)
        liaison.close()

    do_GET = do_POST = do_PUT = do_PATCH = do_DELETE = do_HEAD = relayer


if __name__ == "__main__":
    print(f"traducteur BookOrbit sur :{PORT} vers {CIBLE}", file=sys.stderr, flush=True)
    ThreadingHTTPServer(("0.0.0.0", PORT), Relais).serve_forever()
