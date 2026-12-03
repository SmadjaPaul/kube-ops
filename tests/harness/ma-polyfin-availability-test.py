#!/usr/bin/env python3
"""PRD-158 : diagnostic de disponibilite Polyfin/Jellyfin sur fixtures synthetiques.
Hors ligne : fixtures MA fabriques et faux serveur MA local (port ephemere) ; aucun cluster, aucun jeton reel, aucune URL de flux affichee.
"""

import importlib.util
import json
import os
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

STREAM_KEY = "CLE-SECRETE-DE-TEST-9f3a"
BEARER = "JETON-CANARI-ESSAI"
INSTANCE = "jellyfin--0f3a"
URI = "jellyfin://track/1b2c"


def provider(**overrides):
    entry = {"domain": "jellyfin", "instance_id": INSTANCE, "enabled": True}
    entry.update(overrides)
    return entry


def mapping(**overrides):
    entry = {"item_id": "1b2c", "provider_domain": "jellyfin", "provider_instance": INSTANCE,
             "available": True,
             "url": f"http://polyfin.media.svc.cluster.local/Audio/1b2c/stream?apiKey={STREAM_KEY}"}
    entry.update(overrides)
    return entry


def item(*mappings):
    return {"provider_mappings": list(mappings)}


# (nom, document, verdict, raison)
CASES = [
    ("disponible", {"providers": [provider()], "item": item(mapping())}, "AVAILABLE", "available_true"),
    ("indisponible", {"providers": [provider()], "item": item(mapping(available=False))}, "UNAVAILABLE", "available_false"),
    ("mapping absent", {"providers": [provider()], "item": item(mapping(provider_domain="spotify"))}, "ABSENT", "aucun_mapping_attendu"),
    ("autre instance", {"providers": [provider()], "item": item(mapping(provider_instance="jellyfin--autre"))}, "ABSENT", "mapping_autre_instance"),
    ("mapping ambigu", {"providers": [provider()], "item": item(mapping(), mapping(item_id="3d4e"))}, "AMBIGUOUS", "plusieurs_mappings"),
    ("champ available absent", {"providers": [provider()], "item": item({k: v for k, v in mapping().items() if k != "available"})}, "AMBIGUOUS", "available_absent"),
    ("provider_mappings absent", {"providers": [provider()], "item": {}}, "AMBIGUOUS", "provider_mappings_absents"),
    ("provider absent", {"providers": [], "item": item(mapping())}, "PROVIDER_NOT_LOADED", "fournisseur_absent"),
    ("provider en erreur", {"providers": [provider(last_error="auth_required")], "item": item()}, "PROVIDER_NOT_LOADED", "fournisseur_en_erreur"),
    ("acces refuse", {"error": {"status": 401}}, "ACCESS_DENIED", "http_401"),
    ("document invalide", [], "ERROR", "document_invalide"),
]


class FakeMA:
    """Faux Music Assistant : journalise les commandes lues, repond 200 ou 401."""

    def __init__(self, status=200, payload=None):
        self.status, self.payload, self.calls, self.auth = status, payload, [], []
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
                self.end_headers()
                raw = b'{"error":"unauthorized"}' if fake.status != 200 else json.dumps(payload).encode()
                self.wfile.write(raw)

        self.httpd = HTTPServer(("127.0.0.1", 0), Handler)
        self.url = f"http://127.0.0.1:{self.httpd.server_port}"
        threading.Thread(target=self.httpd.serve_forever, daemon=True).start()

    def close(self):
        self.httpd.shutdown()


class ClassifyTest(unittest.TestCase):
    def test_cases(self):
        for name, doc, verdict, reason in CASES:
            with self.subTest(case=name):
                got = ma.classify(doc)
                self.assertEqual((got[0], got[1]), (verdict, reason))

    def test_expected_mapping_is_named(self):
        _verdict, _reason, expected, ref = ma.classify({"providers": [provider()], "item": item(mapping())})
        self.assertEqual(expected, f"jellyfin/{INSTANCE}")
        self.assertEqual(ref, f"jellyfin/{INSTANCE}/1b2c")

    def test_api_key_never_surfaced(self):
        verdict, reason, expected, ref = ma.classify({"providers": [provider()], "item": item(mapping())})
        joined = f"{verdict} {reason} {expected} {ref}"
        self.assertNotIn(STREAM_KEY, joined)
        self.assertNotIn("stream?", joined)


class CliTest(unittest.TestCase):
    def run_cli(self, args, env=None):
        environ = {"PATH": os.environ.get("PATH", "")}
        environ.update(env or {})
        return subprocess.run([sys.executable, "-I", SCRIPT] + args, env=environ, capture_output=True, text=True, timeout=30)

    def run_input(self, doc):
        """Ecrit le document hors ligne dans un bac a sable, rend la sortie du script."""
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "case.json")
            with open(path, "w", encoding="utf-8") as handle:
                handle.write(doc if isinstance(doc, str) else json.dumps(doc))
            return self.run_cli(["--input", path])

    def run_live(self, fake, token=BEARER):
        try:
            return self.run_cli(["--url", fake.url, "--uri", URI, "--token-env", "MA_TOKEN"],
                                env={"MA_TOKEN": token} if token else {})
        finally:
            fake.close()

    def test_offline_input(self):
        proc = self.run_input({"providers": [provider()], "item": item(mapping())})
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertIn("MA_POLYFIN_AVAILABILITY=AVAILABLE", proc.stdout)
        self.assertIn(f"mapping=jellyfin/{INSTANCE}/1b2c", proc.stdout)
        self.assertNotIn(STREAM_KEY, proc.stdout + proc.stderr)
        self.assertNotIn("stream?", proc.stdout + proc.stderr)

    def test_offline_input_unreadable(self):
        proc = self.run_input("{pas du json")
        self.assertEqual(proc.returncode, 2, proc.stdout + proc.stderr)
        self.assertIn("MA_POLYFIN_AVAILABILITY=ERROR", proc.stdout)

    def test_live_reads_two_commands_only(self):
        fake = FakeMA(payload=item(mapping()))
        proc = self.run_live(fake)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertIn("MA_POLYFIN_AVAILABILITY=AVAILABLE", proc.stdout)
        self.assertEqual(fake.calls, ["config/providers", "music/item_by_uri"])
        self.assertEqual(fake.auth, [f"Bearer {BEARER}", f"Bearer {BEARER}"])
        self.assertNotIn(BEARER, proc.stdout + proc.stderr)
        self.assertNotIn(STREAM_KEY, proc.stdout + proc.stderr)

    def test_live_access_denied(self):
        proc = self.run_live(FakeMA(status=401))
        self.assertEqual(proc.returncode, 2, proc.stdout + proc.stderr)
        self.assertIn("MA_POLYFIN_AVAILABILITY=ACCESS_DENIED", proc.stdout)
        self.assertNotIn(BEARER, proc.stdout + proc.stderr)

    def test_live_without_token(self):
        proc = self.run_live(FakeMA(payload=item(mapping())), token="")
        self.assertEqual(proc.returncode, 2, proc.stdout + proc.stderr)
        self.assertIn("reason=jeton_absent", proc.stdout)


if __name__ == "__main__":
    unittest.main()
