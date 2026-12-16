#!/usr/bin/env python3
"""PRD-205 : releve des echeances et des rappels des jetons HA / MA.

Hors ligne : registre et regles en fixtures (mkdtemp), faux serveur Music Assistant local
(doublure) ; aucun cluster, aucun jeton reel, aucune rotation declenchee.
"""

import json
import os
import socket
import subprocess
import sys
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, HTTPServer

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
TOOL = os.path.join(ROOT, "scripts/token-deadlines.py")
CHECK = os.path.join(ROOT, "scripts/ma-admin-token-check.sh")
TOKEN = "jeton-de-test-faux-0000"


def entry(instance, expires_at, days=30, alert=None):
    return {"instance": instance, "expires_at": expires_at, "reminder_days": days, "alert": alert}


def rule_yaml(alert, epoch, days=30):
    """Regle de rappel au meme dialecte que la regle PRD-137."""
    return (f"apiVersion: monitoring.coreos.com/v1\nkind: PrometheusRule\nmetadata:\n"
            f"  name: fixtures\nspec:\n  groups:\n    - name: fixtures\n      rules:\n"
            f"        - alert: {alert}\n          expr: |-\n            vector({epoch} - time()) <= {days} * 86400\n"
            f"          labels:\n            severity: warning\n")


class Fixture:
    """Registre et regles de rappel synthetiques, dans un bac a sable."""

    def __init__(self, entries, rules=()):
        self.dir = tempfile.mkdtemp(prefix="token-deadlines-")
        with open(os.path.join(self.dir, "token-deadlines.json"), "w", encoding="utf-8") as handle:
            json.dump({"instances": entries}, handle)
        for name, content in rules:
            with open(os.path.join(self.dir, name), "w", encoding="utf-8") as handle:
                handle.write(content)


class ReleveTest(unittest.TestCase):
    """Cas : echeance presente (rappel arme, regle absente, rappel derive), echeance
    absente, registre invalide."""

    def run_cli(self, fixture):
        return subprocess.run([sys.executable, "-I", TOOL, "--root", fixture.dir],
                              capture_output=True, text=True, timeout=30)

    def test_cas(self):
        armee = ("rules.yaml", rule_yaml("MaTokenExpiring", 1827014400))
        derivee = ("rules.yaml", rule_yaml("MaTokenExpiring", 1827014400, days=45))
        jeton = [entry("ma-ha-token", "2027-11-24", alert="MaTokenExpiring")]
        cases = [
            ("echeance presente et rappel arme", jeton, [armee], "REMINDER_SET", 0),
            ("echeance presente, regle absente", jeton, [], "REMINDER_MISSING", 1),
            ("rappel derive", jeton, [derivee], "REMINDER_DRIFT", 1),
            ("expression etendue", jeton, [("rules.yaml", armee[1].replace("86400\n", "86400 or vector(1)\n"))], "REMINDER_MISSING", 1),
            ("echeance absente", [entry("ma-admin-token", None)], [], "NO_DEADLINE", 0),
        ]
        for name, entries, rules, status, code in cases:
            with self.subTest(case=name):
                proc = self.run_cli(Fixture(entries, rules))
                self.assertEqual(proc.returncode, code, proc.stdout + proc.stderr)
                self.assertIn(f"status={status}", proc.stdout)
                self.assertIn("TOKEN_DEADLINES=OK" if code == 0 else "TOKEN_DEADLINES=FAIL", proc.stdout)
        # La date du rappel est l'echeance moins le delai declare.
        proc = self.run_cli(Fixture(jeton, [armee]))
        self.assertIn("reminder=2027-10-25", proc.stdout)

    def test_registre_invalide(self):
        fixture = Fixture([entry("ma-ha-token", "2027-11-24")])
        with open(os.path.join(fixture.dir, "token-deadlines.json"), "w", encoding="utf-8") as handle:
            handle.write("{ instances: [")
        proc = self.run_cli(fixture)
        self.assertEqual(proc.returncode, 2, proc.stdout + proc.stderr)
        self.assertIn("TOKEN_DEADLINES=ERROR", proc.stdout)

    def test_depot(self):
        """Le registre et les regles du depot doivent rester coherents."""
        proc = subprocess.run([sys.executable, "-I", TOOL], capture_output=True, text=True, timeout=30)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertIn("TOKEN_DEADLINES=OK", proc.stdout)
        self.assertIn("instance=ha-reconciler-token", proc.stdout)
        self.assertIn("instance=ma-admin-token", proc.stdout)
        self.assertIn("status=NO_DEADLINE", proc.stdout)
        self.assertIn("status=REMINDER_SET", proc.stdout)


def fake_ma(status=200, user=None):
    """-> (url, calls, httpd) : faux Music Assistant local qui journalise les commandes."""
    calls = []

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_POST(self):
            calls.append(json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0)))).get("command"))
            self.send_response(status)
            self.end_headers()
            self.wfile.write(json.dumps(user).encode())

    httpd = HTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=httpd.serve_forever, daemon=True).start()
    return f"http://127.0.0.1:{httpd.server_port}", calls, httpd


def closed_port():
    """-> port libre (sans rien a l'ecoute) pour le test d'echec reseau."""
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        return probe.getsockname()[1]


class AdminTokenTest(unittest.TestCase):
    """Le renouvellement du jeton administrateur se qualifie sur doublures, sans rotation."""

    def run_check(self, url, token=TOKEN):
        env = {"PATH": os.environ.get("PATH", "")}
        if token is not None:
            env["APP_MA_RECONCILE_TOKEN"] = token
        return subprocess.run(["bash", CHECK, url], capture_output=True, text=True, timeout=30, env=env)

    def test_verdicts(self):
        """OK pour le seul admin svc-ma-reconcile (role service refuse) ; la seule commande est une lecture."""
        admin = {"role": "admin", "username": "svc-ma-reconcile"}
        for status, user, verdict, code in ((200, admin, "OK", 0), (401, None, "REFUSE", 1), (200, None, "REFUSE", 1),
                (200, {**admin, "role": "service"}, "REFUSE", 1), (200, {**admin, "username": "autre"}, "REFUSE", 1)):
            with self.subTest(statut=status, user=user):
                url, calls, httpd = fake_ma(status, user)
                try:
                    proc = self.run_check(url)
                finally:
                    httpd.shutdown()
                    httpd.server_close()
                self.assertEqual(proc.returncode, code, proc.stdout + proc.stderr)
                self.assertIn(f"MA_ADMIN_TOKEN={verdict}", proc.stdout)
                self.assertEqual(calls, ["auth/me"])
                self.assertNotIn(TOKEN, proc.stdout + proc.stderr)

    def test_jeton_absent_ou_ma_injoignable(self):
        for token in (TOKEN, None):
            proc = self.run_check(f"http://127.0.0.1:{closed_port()}", token=token)
            self.assertEqual(proc.returncode, 2, proc.stdout + proc.stderr)
            self.assertIn("MA_ADMIN_TOKEN=ERROR", proc.stdout)

    def test_destination_refusee(self):
        for url in ("https://music.exemple.invalide", "http://127.0.0.1:@exemple.invalide/"):
            proc = self.run_check(url)
            self.assertEqual(proc.returncode, 2, proc.stdout + proc.stderr)
            self.assertIn("reason=destination_refusee", proc.stdout)


if __name__ == "__main__":
    unittest.main()
