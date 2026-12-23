#!/usr/bin/env python3
"""PLT-1058 : scripts/optio/next-ticket.py, données fictives, aucun réseau hors de la boucle locale."""
import contextlib
import http.server
import importlib.util
import io
import json
import os
import pathlib
import subprocess
import tempfile
import threading
import unittest
from unittest import mock

ROOT = pathlib.Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location("next_ticket", ROOT / "scripts/optio/next-ticket.py")
tool = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(tool)
KEY = "fake-linear-key"


def ticket(ident, priority=3, labels=(), state="unstarted", day=1, **extra):
    return {"identifier": ident, "title": f"Titre {ident}", "description": "Texte.\nDépôt: kube-ops",
            "priority": priority, "createdAt": f"2026-12-{day:02d}T00:00:00.000Z", "url": f"https://example.test/{ident}",
            "state": {"type": state, "name": state}, "labels": {"nodes": [{"name": n} for n in labels]},
            "assignee": None, "children": {"nodes": []}, "relations": {"nodes": []},
            "inverseRelations": {"nodes": []}, **extra}


class NextTicketTest(unittest.TestCase):
    def run_tool(self, *pages, argv=(), env=None, status=200, text=None):
        self.calls = []

        def transport(method, url, headers, body):
            self.calls.append((method, url, headers, json.loads(body)))
            index = len(self.calls) - 1
            page = {"nodes": pages[index] if index < len(pages) else [],
                    "pageInfo": {"hasNextPage": index + 1 < len(pages), "endCursor": f"c{index}"}}
            return status, text if text is not None else json.dumps({"data": {"issues": page}})

        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = tool.main(list(argv), {"LINEAR_API_KEY": KEY} if env is None else env, transport)
        self.assertNotIn(KEY, out.getvalue() + err.getvalue())
        return code, json.loads(out.getvalue()) if out.getvalue() else None, err.getvalue()

    def names(self, *pages, limit=50):
        code, out, _ = self.run_tool(*pages, argv=["--limit", str(limit)])
        self.assertEqual(0, code)
        return [t["identifier"] for t in out["next"]]

    def test_one_ticket_by_default(self):
        code, out, _ = self.run_tool([ticket("PLT-1"), ticket("PLT-2", 1)])
        self.assertEqual((0, 0), (code, out["skipped"]))
        self.assertEqual([{"identifier": "PLT-2", "repo": "kube-ops", "priority": 1, "title": "Titre PLT-2",
                           "url": "https://example.test/PLT-2"}], out["next"])

    def test_only_free_tickets(self):
        blocker = {"nodes": [{"type": "blocks", "issue": {"identifier": "X", "state": {"type": "started", "name": "x"}}}]}
        child = {"nodes": [{"identifier": "Y", "state": {"type": "backlog"}}]}
        tickets = [
            ticket("PLT-1", labels=["wip:optio"]), ticket("PLT-2", labels=["wip:claude-x"]),
            ticket("PLT-3", state="started"), ticket("PLT-4", assignee={"id": "u"}),
            ticket("PLT-5", labels=["Needs-operator"]), ticket("PLT-6", inverseRelations=blocker),
            ticket("PLT-7", children=child), ticket("PLT-8", description="sans dépôt"),
            ticket("PLT-12", 1, labels=["Research"]), ticket("PLT-10", labels=["Différé"]), ticket("PLT-11", labels=["Attend:tiers"]), ticket("PLT-9", 4)]
        self.assertEqual(["PLT-9"], self.names(tickets))
        for position, blocked in enumerate(tickets[:-1]):  # rangé tout en haut, un ticket pris ou bloqué le reste
            blocked["labels"]["nodes"].append({"name": "Rangé"})
            blocked["sortOrder"] = position - 999
        self.assertEqual(["PLT-9"], self.names(tickets))

    def test_order_is_the_selector_order(self):
        tickets = [ticket(f"PLT-{i}", i % 5, [["J2"], ["Rangé"], []][i % 3], day=1 + i % 7, sortOrder=-i) for i in range(1, 30)]
        with tempfile.TemporaryDirectory() as folder:
            linear, work = pathlib.Path(folder, "l.json"), pathlib.Path(folder, "w.json")
            linear.write_text(json.dumps({"data": {"issues": {"nodes": tickets}}}))
            work.write_text("[]")
            done = subprocess.run(["bash", str(ROOT / "scripts/optio/select-actions.sh"), "--linear", str(linear),
                                   "--work", str(work), "--all-eligible"], capture_output=True, text=True, check=True)
        self.assertEqual([t["identifier"] for t in json.loads(done.stdout)["create_tasks"]], self.names(tickets))

    def test_every_page_is_read_and_nothing_is_written(self):
        self.assertEqual(["PLT-2", "PLT-1"], self.names([ticket("PLT-1", 4)], [ticket("PLT-2", 2)]))
        self.assertEqual([None, "c0"], [call[3]["variables"]["after"] for call in self.calls])
        for method, url, _, body in self.calls:
            self.assertEqual(("POST", tool.triage.LINEAR_URL), (method, url))
            self.assertTrue(body["query"].startswith("query "))
            self.assertNotIn("mutation", body["query"])

    def test_a_ticket_seen_on_two_pages_is_given_once(self):
        self.assertEqual(["PLT-1", "PLT-2"], self.names([ticket("PLT-1", 2)], [ticket("PLT-1", 2), ticket("PLT-2", 4)]))

    def test_malformed_decision_is_reported_without_a_traceback(self):
        original = tool.select
        self.addCleanup(setattr, tool, "select", original)
        for decision in ([], {}, {"create_tasks": None}, {"create_tasks": [{}]}):
            with self.subTest(decision=decision):
                tool.select = lambda issues, decision=decision: decision
                code, out, err = self.run_tool([ticket("PLT-1")])
                self.assertEqual((1, None), (code, out))
                self.assertIn("optio-next-ticket:", err)

    def test_no_ticket_is_a_success(self):
        self.assertEqual([], self.names([]))

    def test_failed_or_partial_read_gives_no_ticket(self):
        for status, text in ((401, "{}"), (200, "pas du json"), (200, '{"errors":[{"message":"x"}]}'), (200, "[]"),
                             (200, '{"data":{"autre":1}}')):
            with self.subTest(text=text):
                code, out, err = self.run_tool([ticket("PLT-1")], status=status, text=text)
                self.assertEqual((1, None), (code, out))
                self.assertIn("optio-next-ticket:", err)
        code, out, _ = self.run_tool(*[[ticket(f"PLT-{i}")] for i in range(tool.MAX_PAGES + 1)])
        self.assertEqual((1, None), (code, out))

    def serve(self, reply):
        class Handler(http.server.BaseHTTPRequestHandler):
            def do_POST(self):
                self.rfile.read(int(self.headers.get("Content-Length") or 0))
                reply(self)

            do_GET = do_POST

            def log_message(self, *args):
                pass

        server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        return f"http://127.0.0.1:{server.server_port}/"

    @mock.patch.dict(os.environ, {"no_proxy": "127.0.0.1", "NO_PROXY": "127.0.0.1"})
    def test_redirect_never_gets_the_key(self):
        """Transport réel : l'adresse d'origine reçoit la clé, la cible d'une redirection jamais.

        no_proxy neutralise un http_proxy de l'environnement pendant ce test seulement.
        """
        origin, target = [], []

        def answer(handler):
            target.append((handler.path, str(handler.headers)))
            handler.send_response(200)
            handler.end_headers()
            handler.wfile.write(b"{}")

        target_url = self.serve(answer)
        for status, followed in ((301, True), (302, True), (303, True), (307, False), (308, False)):
            def redirect(handler, status=status):
                origin.append(handler.headers.get("Authorization"))
                handler.send_response(status)
                handler.send_header("Location", target_url)
                handler.end_headers()

            with self.subTest(status=status):
                origin.clear()
                target.clear()
                err = io.StringIO()
                with mock.patch.object(tool.triage, "LINEAR_URL", self.serve(redirect)), \
                        contextlib.redirect_stderr(err):
                    self.assertEqual(1, tool.main([], {"LINEAR_API_KEY": KEY}, tool.triage.http))
                self.assertEqual([KEY], origin)
                self.assertEqual(followed, bool(target))
                self.assertNotIn(KEY, str(target) + err.getvalue())

    def test_missing_key_or_bad_limit(self):
        self.assertEqual(2, self.run_tool([], env={})[0])
        self.assertEqual(2, self.run_tool([], argv=["--limit", "0"])[0])
        self.assertEqual([], self.calls)


if __name__ == "__main__":
    unittest.main()
