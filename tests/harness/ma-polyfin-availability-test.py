#!/usr/bin/env python3
"""PRD-158 : diagnostic de disponibilite Polyfin/Jellyfin sur fixtures synthetiques.
Hors ligne : fixtures MA fabriques et faux serveur MA local ; aucun cluster, aucun jeton reel.
"""

import importlib.util
import json
import os
import re
import subprocess
import sys
import threading
import unittest
from http.server import BaseHTTPRequestHandler, HTTPServer

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
SCRIPT = os.path.join(ROOT, "scripts/ma-polyfin-availability.py")
spec = importlib.util.spec_from_file_location("ma_polyfin_availability", SCRIPT)
ma = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ma)

SECRET = "CLE-SECRETE-DE-TEST-9f3a"
BEARER = "JETON-CANARI-ESSAI"
INSTANCE = "jellyfin--0f3a"
OTHER = "jellyfin--autre"
URI = "jellyfin://track/1b2c"
OUTPUT_RE = re.compile(r"\AMA_POLYFIN_AVAILABILITY=[A-Z_]+ reason=[a-z_]+ instance=[A-Za-z0-9._-]+\Z")


def provider(instance=INSTANCE, **overrides):
    """Fournisseur MA : `status` absent ne vaut pas `loaded`."""
    entry = {"domain": "jellyfin", "instance_id": instance, "enabled": True, "status": "loaded", **overrides}
    return {key: value for key, value in entry.items() if value is not None}


def mapping(instance=INSTANCE, **overrides):
    """Mapping de titre : il porte l'URL de flux (apiKey) qui ne doit jamais ressortir."""
    entry = {"item_id": "1b2c", "provider_domain": "jellyfin", "available": True,
             "provider_instance": instance,
             "url": f"http://polyfin.media.svc.cluster.local/Audio/1b2c/stream?apiKey={SECRET}", **overrides}
    return {key: value for key, value in entry.items() if value is not None}


# (nom, document, instance attendue, verdict, categorie)
CASES = [
    ("disponible", {"providers": [provider()], "item": {"provider_mappings": [mapping()]}}, INSTANCE, "AVAILABLE", "available_true"),
    ("indisponible", {"providers": [provider()], "item": {"provider_mappings": [mapping(available=False)]}}, INSTANCE, "UNAVAILABLE", "available_false"),
    ("mapping absent", {"providers": [provider()], "item": {"provider_mappings": [mapping(provider_domain="spotify")]}}, INSTANCE, "ABSENT", "aucun_mapping_attendu"),
    ("mapping autre instance", {"providers": [provider()], "item": {"provider_mappings": [mapping(instance=OTHER)]}}, INSTANCE, "ABSENT", "aucun_mapping_attendu"),
    ("mapping sans instance", {"providers": [provider()], "item": {"provider_mappings": [mapping(None)]}}, INSTANCE, "AMBIGUOUS", "instance_absente_du_mapping"),
    ("mapping ambigu", {"providers": [provider()], "item": {"provider_mappings": [mapping(), mapping(item_id="3d4e")]}}, INSTANCE, "AMBIGUOUS", "plusieurs_mappings"),
    ("available absent", {"providers": [provider()], "item": {"provider_mappings": [mapping(available=None)]}}, INSTANCE, "AMBIGUOUS", "available_absent"),
    ("provider absent", {"providers": [], "item": {"provider_mappings": [mapping()]}}, INSTANCE, "PROVIDER_NOT_LOADED", "instance_absente"),
    ("status absent", {"providers": [provider(status=None)], "item": {}}, INSTANCE, "PROVIDER_NOT_LOADED", "statut_non_prouve"),
    ("deux jellyfin", {"providers": [provider(), provider(instance=OTHER)], "item": {"provider_mappings": [mapping()]}}, INSTANCE, "AVAILABLE", "available_true"),
    ("deux jellyfin, mapping de l'autre", {"providers": [provider(), provider(instance=OTHER)], "item": {"provider_mappings": [mapping(instance=OTHER)]}}, INSTANCE, "ABSENT", "aucun_mapping_attendu"),
    ("instance attendue absente", {"providers": [provider(instance=OTHER)], "item": {"provider_mappings": [mapping()]}}, INSTANCE, "PROVIDER_NOT_LOADED", "instance_absente"),
    ("instance ambigue", {"providers": [provider(), provider()], "item": {"provider_mappings": [mapping()]}}, INSTANCE, "AMBIGUOUS", "instance_ambigue"),
    ("acces refuse", {"error": {"status": 401}}, INSTANCE, "ACCESS_DENIED", "acces_refuse"),
]


class FakeMA:
    """Faux Music Assistant : journalise les commandes lues, repond 200, 401 ou 302."""

    def __init__(self, status=200, payload=None, location=None):
        self.status, self.payload, self.location = status, payload, location
        self.calls, self.auth = [], []
        fake = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_POST(self):
                body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))))
                fake.calls.append(body.get("command"))
                fake.auth.append(self.headers.get("Authorization"))
                payload = [provider()] if body.get("command") == "config/providers" else fake.payload
                self.send_response(fake.status)
                self.send_header("Location", fake.location or "/")
                self.end_headers()
                self.wfile.write(json.dumps(payload).encode())

        self.httpd = HTTPServer(("127.0.0.1", 0), Handler)
        self.url = f"http://127.0.0.1:{self.httpd.server_port}"
        threading.Thread(target=self.httpd.serve_forever, daemon=True).start()

    def close(self):
        self.httpd.shutdown()


class DiagnosticTest(unittest.TestCase):
    def run_cli(self, args, env=None, stdin=None):
        environ = {"PATH": os.environ.get("PATH", ""), **(env or {})}
        return subprocess.run([sys.executable, "-I", SCRIPT] + args, env=environ, input=stdin,
                              capture_output=True, text=True, timeout=30)

    def run_input(self, doc, instance=INSTANCE):
        """Document hors ligne passe sur stdin : aucune ecriture dans le depot."""
        return self.run_cli(["--input", "/dev/stdin", "--instance", instance],
                            stdin=doc if isinstance(doc, str) else json.dumps(doc))

    def run_live(self, fake, token=BEARER, uri=URI):
        try:
            return self.run_cli(["--url", fake.url, "--uri", uri, "--instance", INSTANCE,
                                 "--token-env", "MA_TOKEN"], env={"MA_TOKEN": token} if token else {})
        finally:
            fake.close()

    def assertNoSecret(self, proc):
        """La sortie ne porte ni la cle de test, ni l'apiKey, ni l'identifiant du titre."""
        for needle in (SECRET, "apiKey", "1b2c"):
            self.assertNotIn(needle, proc.stdout + proc.stderr)

    def test_fixtures(self):
        """Chaque fixture synthetique donne le verdict et la categorie attendus."""
        for name, doc, instance, verdict, reason in CASES:
            with self.subTest(case=name):
                self.assertEqual(ma.classify(doc, instance), (verdict, reason))

    def test_offline(self):
        """Verdict, sortie bornee, secret : rien de lu dans l'API ne doit ressortir."""
        proc = self.run_input({"providers": [provider()], "item": {"provider_mappings": [mapping()]}})
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertIn("MA_POLYFIN_AVAILABILITY=AVAILABLE reason=available_true", proc.stdout)
        self.assertRegex(proc.stdout.strip(), OUTPUT_RE)
        proc = self.run_input({"providers": [provider(instance=f"jellyfin--{SECRET}")],
                               "item": {"provider_mappings": [mapping(item_id=f"1b2c?apiKey={SECRET}")]}})
        self.assertNoSecret(proc)
        self.assertRegex(proc.stdout.strip(), OUTPUT_RE)
        proc = self.run_cli(["--input", "/dev/null"])  # l'instance est obligatoire
        self.assertEqual(proc.returncode, 2, proc.stdout + proc.stderr)
        proc = self.run_input({"providers": [provider()], "item": {"provider_mappings": [mapping()]}},
                              instance=f"jellyfin--0f3a?apiKey={SECRET}")  # et bornee
        self.assertEqual(proc.returncode, 2, proc.stdout + proc.stderr)
        self.assertNoSecret(proc)

    def test_live_ok(self):
        """Deux commandes lues, Bearer en entete, uri porteuse d'apiKey jamais reemise."""
        fake = FakeMA(payload={"provider_mappings": [mapping()]})
        proc = self.run_live(fake)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertIn("MA_POLYFIN_AVAILABILITY=AVAILABLE", proc.stdout)
        self.assertEqual(fake.calls, ["config/providers", "music/item_by_uri"])
        self.assertEqual(fake.auth, [f"Bearer {BEARER}", f"Bearer {BEARER}"])
        self.assertNoSecret(proc)
        proc = self.run_live(FakeMA(payload={"provider_mappings": [mapping()]}), uri=f"{URI}?apiKey={SECRET}")
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertNoSecret(proc)

    def test_live_refus(self):
        """401/403 arrete l'appel, une redirection ne transmet pas le Bearer, l'URL est bornee."""
        fake = FakeMA(status=401)
        proc = self.run_live(fake)
        self.assertEqual(proc.returncode, 2, proc.stdout + proc.stderr)
        self.assertIn("MA_POLYFIN_AVAILABILITY=ACCESS_DENIED reason=acces_refuse", proc.stdout)
        self.assertEqual(fake.calls, ["config/providers"])
        autre = FakeMA(payload={"provider_mappings": [mapping()]})
        proc = self.run_live(FakeMA(status=302, location=autre.url + "/api"))
        self.assertEqual(proc.returncode, 2, proc.stdout + proc.stderr)
        self.assertIn("reason=redirection_interdite", proc.stdout)
        self.assertEqual(autre.calls, [])
        self.assertEqual(autre.auth, [])
        autre.close()
        proc = self.run_cli(["--url", "https://music.exemple.invalide", "--uri", URI, "--instance", INSTANCE])
        self.assertEqual(proc.returncode, 2, proc.stdout + proc.stderr)
        self.assertIn("reason=destination_non_autorisee", proc.stdout)
        proc = self.run_cli(["--url", "http://music.smadja.dev", "--uri", URI, "--instance", INSTANCE])
        self.assertEqual(proc.returncode, 2, proc.stdout + proc.stderr)
        self.assertIn("reason=transport_refuse", proc.stdout)
        proc = self.run_live(FakeMA(payload={"provider_mappings": [mapping()]}), token="")
        self.assertEqual(proc.returncode, 2, proc.stdout + proc.stderr)
        self.assertIn("reason=jeton_absent", proc.stdout)


if __name__ == "__main__":
    unittest.main()
