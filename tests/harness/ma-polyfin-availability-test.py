#!/usr/bin/env python3
"""PRD-158 : fixtures synthétiques hors ligne et faux serveur local, sans cluster ni jeton réel."""

import importlib.util
import json
import os
import re
import subprocess
import sys
import tempfile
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


def mapping(instance=INSTANCE, leaked=False, **overrides):
    """Mapping de titre : depuis MA 2.11.1 l'URL ne porte plus de jeton ; `leaked` reproduit la fuite."""
    url = (f"http://polyfin.media.svc.cluster.local/Audio/1b2c/stream?apiKey={SECRET}" if leaked
           else "http://polyfin.media.svc.cluster.local/web/#/details?id=1b2c")
    entry = {"item_id": "1b2c", "provider_domain": "jellyfin", "available": True,
             "provider_instance": instance, "url": url, **overrides}
    return {key: value for key, value in entry.items() if value is not None}


# (nom, document, instance attendue, verdict, categorie)
CASES = [
    ("disponible", {"providers": [provider()], "item": {"provider_mappings": [mapping()]}}, INSTANCE, "AVAILABLE", "available_true"),
    ("indisponible", {"providers": [provider()], "item": {"provider_mappings": [mapping(available=False)]}}, INSTANCE, "UNAVAILABLE", "available_false"),
    ("autre provider et instance", {"providers": [provider()], "item": {"provider_mappings": [mapping(provider_domain="spotify"), mapping(instance=OTHER)]}}, INSTANCE, "ABSENT", "aucun_mapping_attendu"),
    ("mapping sans instance", {"providers": [provider()], "item": {"provider_mappings": [mapping(None)]}}, INSTANCE, "AMBIGUOUS", "instance_absente_du_mapping"),
    ("mapping ambigu", {"providers": [provider()], "item": {"provider_mappings": [mapping(), mapping(item_id="3d4e")]}}, INSTANCE, "AMBIGUOUS", "plusieurs_mappings"),
    ("available absent", {"providers": [provider()], "item": {"provider_mappings": [mapping(available=None)]}}, INSTANCE, "AMBIGUOUS", "available_absent"),
    ("provider absent", {"providers": [], "item": {"provider_mappings": [mapping()]}}, INSTANCE, "PROVIDER_NOT_LOADED", "instance_absente"),
    ("status absent", {"providers": [provider(status=None)], "item": {}}, INSTANCE, "PROVIDER_NOT_LOADED", "statut_non_prouve"),
    ("deux jellyfin", {"providers": [provider(), provider(instance=OTHER)], "item": {"provider_mappings": [mapping()]}}, INSTANCE, "AVAILABLE", "available_true"),
    ("fuite api_key", {"providers": [provider()], "item": {"provider_mappings": [mapping(leaked=True)]}}, INSTANCE, "API_KEY_LEAK", "api_key_dans_provider_mapping"),
    ("fuite api_key, fournisseur en erreur", {"providers": [provider(last_error="echec de chargement")], "item": {"provider_mappings": [mapping(leaked=True)]}}, INSTANCE, "API_KEY_LEAK", "api_key_dans_provider_mapping"),
    ("fuite api_key, statut non prouve", {"providers": [provider(status="failed")], "item": {"provider_mappings": [mapping(leaked=True)]}}, INSTANCE, "API_KEY_LEAK", "api_key_dans_provider_mapping"),
    ("fuite api_key, fournisseur absent", {"providers": [], "item": {"provider_mappings": [mapping(leaked=True)]}}, INSTANCE, "API_KEY_LEAK", "api_key_dans_provider_mapping"),
    ("instance ambigue", {"providers": [provider(), provider()], "item": {"provider_mappings": [mapping()]}}, INSTANCE, "AMBIGUOUS", "instance_ambigue"),
    ("acces refuse", {"error": {"status": 401}}, INSTANCE, "ACCESS_DENIED", "acces_refuse"),
]


class FakeMA:
    """Faux Music Assistant local ; journalise les commandes et Bearer reçus."""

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
        self.httpd.shutdown(); self.httpd.server_close()


class DiagnosticTest(unittest.TestCase):
    def run_cli(self, args, env=None, stdin=None, expected=INSTANCE):
        environ = {"PATH": os.environ.get("PATH", ""), **(env or {})}
        with tempfile.TemporaryDirectory() as folder:
            desired = os.path.join(folder, "desired.json")
            with open(desired, "w", encoding="utf-8") as handle:
                json.dump({"providers": [{"domain": "jellyfin", "expected_instance_id": expected}]}, handle)
            return subprocess.run([sys.executable, "-I", SCRIPT] + args + ["--desired", desired], env=environ,
                                  input=stdin, capture_output=True, text=True, timeout=30)

    def run_input(self, doc, instance=INSTANCE, expected=INSTANCE):
        return self.run_cli(["--input", "/dev/stdin", "--instance", instance], stdin=doc if isinstance(doc, str) else json.dumps(doc), expected=expected)

    def run_live(self, fake, token=BEARER, uri=URI):
        try:
            return self.run_cli(["--url", fake.url, "--uri", uri, "--instance", INSTANCE, "--token-env", "MA_TOKEN"], env={"MA_TOKEN": token} if token else {})
        finally:
            fake.close()

    def assertNoSecret(self, proc):
        """La sortie ne porte ni la cle de test, ni l'apiKey, ni l'identifiant du titre."""
        for needle in (SECRET, "apiKey", "1b2c"):
            self.assertNotIn(needle, proc.stdout + proc.stderr)

    def test_fixtures(self):
        for name, doc, instance, verdict, reason in CASES:
            with self.subTest(case=name):
                self.assertEqual(ma.classify(doc, instance), (verdict, reason))
        self.assertEqual((ma.instance_problem(ma.DEFAULT_DESIRED, INSTANCE), ma.instance_problem("/absent/desired.json", INSTANCE)), ("instance_attendue_absente", "instance_attendue_absente"))

    def test_offline(self):
        proc = self.run_input({"providers": [provider()], "item": {"provider_mappings": [mapping()]}})
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertRegex(proc.stdout.strip(), OUTPUT_RE)
        # PRD-98 : une URL de mapping qui porte un jeton est signalee sans que la valeur sorte.
        leak = self.run_input({"providers": [provider()], "item": {"provider_mappings": [mapping(leaked=True)]}})
        self.assertEqual(leak.returncode, 1, leak.stdout + leak.stderr)
        self.assertIn("reason=api_key_dans_provider_mapping", leak.stdout)
        self.assertNoSecret(leak)
        # PRD-98 : l'etat du fournisseur (erreur, statut non prouve, fournisseur absent)
        # ne doit pas masquer une fuite presente dans son mapping.
        for masked_doc in ({"providers": [provider(last_error="echec de chargement")], "item": {"provider_mappings": [mapping(leaked=True)]}},
                           {"providers": [provider(status="failed")], "item": {"provider_mappings": [mapping(leaked=True)]}},
                           {"providers": [], "item": {"provider_mappings": [mapping(leaked=True)]}}):
            masked = self.run_input(masked_doc)
            self.assertEqual(masked.returncode, 1, masked.stdout + masked.stderr)
            self.assertIn("reason=api_key_dans_provider_mapping", masked.stdout)
            self.assertNoSecret(masked)
        proc = self.run_input({"providers": [provider()], "item": {"provider_mappings": [mapping()]}}, instance=OTHER)
        self.assertEqual((proc.returncode, "reason=instance_non_attendue" in proc.stdout), (1, True))
        proc = self.run_cli(["--input", "/dev/null", "--instance", INSTANCE], expected=None)
        self.assertEqual(proc.returncode, 1, proc.stdout + proc.stderr)
        self.assertIn("reason=instance_attendue_absente", proc.stdout)
        proc = self.run_input({"providers": [provider(instance=f"jellyfin--{SECRET}")],
                               "item": {"provider_mappings": [mapping(item_id=f"1b2c?apiKey={SECRET}")]}})
        self.assertNoSecret(proc)
        self.assertRegex(proc.stdout.strip(), OUTPUT_RE)
        proc = self.run_input({"providers": [provider()], "item": {"provider_mappings": [mapping()]}},
                              instance=f"jellyfin--0f3a?apiKey={SECRET}")  # et bornee
        self.assertEqual(proc.returncode, 2, proc.stdout + proc.stderr)
        self.assertNoSecret(proc)

    def test_live_ok(self):
        """Deux lectures attendues, Bearer borné et aucune valeur sensible en sortie."""
        fake = FakeMA(payload={"provider_mappings": [mapping()]})
        proc = self.run_live(fake)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertEqual((fake.calls, fake.auth), (["config/providers", "music/item_by_uri"], [f"Bearer {BEARER}"] * 2))
        self.assertNoSecret(proc)

    def test_live_refus(self):
        fake = FakeMA(status=401)
        proc = self.run_live(fake)
        self.assertEqual((proc.returncode, fake.calls), (2, ["config/providers"]))
        self.assertIn("reason=acces_refuse", proc.stdout)
        autre = FakeMA(payload={"provider_mappings": [mapping()]})
        proc = self.run_live(FakeMA(status=302, location=autre.url + "/api"))
        self.assertIn("reason=redirection_interdite", proc.stdout)
        self.assertEqual((autre.calls, autre.auth), ([], []))
        autre.close()
        for url, reason, code in (("https://music.exemple.invalide", "destination_non_autorisee", 2),
                                  ("http://music.smadja.dev", "transport_refuse", 2),
                                  ("https://music.smadja.dev:8443", "destination_non_autorisee", 2),
                                  ("https://user@music.smadja.dev", "destination_non_autorisee", 2),
                                  ("https://music.smadja.dev", "source_canonique_requise", 1)):
            proc = self.run_cli(["--url", url, "--uri", URI, "--instance", INSTANCE])
            self.assertEqual((proc.returncode, f"reason={reason}" in proc.stdout), (code, True))
        proc = self.run_live(FakeMA(payload={"provider_mappings": [mapping()]}), token="")
        self.assertEqual((proc.returncode, "reason=jeton_absent" in proc.stdout), (2, True))


if __name__ == "__main__":
    unittest.main()
