#!/usr/bin/env python3
"""PLT-1058 : ordre des chantiers, avec des données fictives. Le sélecteur (jq) et le triage (Python) doivent
rendre le même ordre ; sans liste valide, l'ordre d'avant reste et l'erreur est visible."""
import importlib.util
import json
import os
import pathlib
import random
import shutil
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]
SELECTOR = ROOT / "scripts/optio/select-actions.sh"
LIST = ROOT / "scripts/optio/chantiers.json"
SPEC = importlib.util.spec_from_file_location("triage", ROOT / "scripts/optio/triage.py")
triage = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(triage)
ORDER = ["mesure", "autonomie-sure", "fusion-auto", "selecteur-unique", "factory-fiable",
         "entreprises", "demandes", "amelioration", "donnees", "contenu"]
BAD_LISTS = {
    "illisible": "{pas du json",
    "vide": "",
    "racine": "[]",
    "sans-liste": "{}",
    "liste-vide": '{"chantiers": []}',
    "deux-documents": '{"chantiers":[{"id":"mesure","rang":1}]} {}',
    "rang-double": '{"chantiers":[{"id":"mesure","rang":1},{"id":"contenu","rang":1}]}',
    "id-double": '{"chantiers":[{"id":"mesure","rang":1},{"id":"mesure","rang":2}]}',
    "rang-texte": '{"chantiers":[{"id":"mesure","rang":"1"}]}',
    "rang-booleen": '{"chantiers":[{"id":"mesure","rang":true}]}',
    "rang-zero": '{"chantiers":[{"id":"mesure","rang":0}]}',
    "rang-decimal": '{"chantiers":[{"id":"mesure","rang":1.5}]}',
    "id-invalide": '{"chantiers":[{"id":"Mesure","rang":1}]}',
    "entree-invalide": '{"chantiers":["mesure"]}',
}


def ticket(ident, priority=3, chantier=None, palier=None, unblocks=0, day=1, labels=()):
    names = [{"id": n, "name": n, "parent": None} for n in labels]
    if chantier:
        names.append({"id": chantier, "name": chantier, "parent": {"name": "Chantier"}})
    if palier:
        names.append({"id": palier, "name": palier, "parent": {"name": "Palier"}})
    return {"id": ident, "identifier": ident, "title": f"Titre {ident}", "description": "Texte.\nDépôt: kube-ops",
            "priority": priority, "createdAt": f"2026-12-{day:02d}T00:00:00.000Z", "url": "",
            "state": {"id": "s", "type": "unstarted", "name": "Todo"}, "labels": {"nodes": names}, "assignee": None,
            "relations": {"nodes": [{"type": "blocks", "relatedIssue": {
                "identifier": f"X-{i}", "state": {"type": "backlog", "name": "Backlog"}}} for i in range(unblocks)]},
            "inverseRelations": {"nodes": []}}


def previous_key(issue):
    """L'ordre d'avant PLT-1058, recopié ici : priorité, palier, tickets débloqués, ancienneté."""
    priority = issue["priority"]
    return (priority if priority in (1, 2, 3, 4) else 5, triage.palier_rank(issue),
            -triage.unblocks(issue), issue["createdAt"], issue["identifier"])


def ids(tickets):
    return [t["identifier"] for t in tickets]


class ChantiersTest(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.dir = pathlib.Path(folder.name)

    def select(self, tickets, chantiers=LIST):
        (self.dir / "linear.json").write_text(json.dumps({"data": {"issues": {"nodes": tickets}}}))
        (self.dir / "work.json").write_text("[]")
        done = subprocess.run(
            ["bash", str(SELECTOR), "--linear", str(self.dir / "linear.json"), "--work", str(self.dir / "work.json"),
             "--all-eligible"], capture_output=True, text=True, timeout=60,
            env={"PATH": os.environ["PATH"], "OPTIO_CHANTIERS": str(chantiers)})
        self.assertEqual(0, done.returncode, done.stderr)
        out = json.loads(done.stdout)
        return ids(out["create_tasks"]), out, done.stderr

    def both(self, tickets):
        """L'ordre rendu par le sélecteur, prouvé égal à celui du triage."""
        ranks = triage.parse_chantiers(LIST.read_text(encoding="utf-8"))
        order, _, _ = self.select(tickets)
        self.assertEqual(ids(sorted(tickets, key=lambda t: triage.order_key(t, ranks))), order)
        return order

    def test_the_list_is_the_decided_one(self):
        ranks = triage.parse_chantiers(LIST.read_text(encoding="utf-8"))
        self.assertEqual({name: i for i, name in enumerate(ORDER, 1)}, ranks)

    def test_chantiers_follow_the_list(self):
        tickets = [ticket(f"PLT-{i}", chantier=name) for i, name in enumerate(reversed(ORDER), 1)]
        self.assertEqual([f"PLT-{i}" for i in range(10, 0, -1)], self.both(tickets))

    def test_urgent_then_chantier_then_priority_then_unblocks_then_age(self):
        self.assertEqual(
            ["PLT-9", "PLT-8", "PLT-7", "PLT-6", "PLT-5", "PLT-4", "PLT-3", "PLT-2", "PLT-1"],
            self.both([
                ticket("PLT-1", 2, day=1),                                    # sans chantier : dernier rang
                ticket("PLT-2", 2, "contenu"),
                ticket("PLT-3", 4, "mesure", unblocks=5),
                ticket("PLT-4", 3, "mesure", day=9),
                ticket("PLT-5", 3, "mesure", day=2),
                ticket("PLT-6", 3, "mesure", unblocks=1, day=20),
                ticket("PLT-7", 2, "mesure", day=21),
                ticket("PLT-8", 1),                                           # Urgent sans chantier
                ticket("PLT-9", 1, "contenu")]))                              # Urgent, chantier connu

    def test_palier_does_not_count_inside_a_chantier(self):
        self.assertEqual(["PLT-2", "PLT-1"], self.both([
            ticket("PLT-1", chantier="mesure", palier="J1", day=9), ticket("PLT-2", chantier="mesure", palier="J7", day=2)]))

    def test_without_label_the_previous_order_is_kept(self):
        rng = random.Random(1058)
        tickets = [ticket(f"PLT-{i}", rng.randint(0, 4), None, rng.choice([None, "P0", "J1", "J4", "J7"]),
                          rng.randint(0, 2), rng.randint(1, 28)) for i in range(1, 41)]
        self.assertEqual(ids(sorted(tickets, key=previous_key)), self.both(tickets))

    def test_both_sorts_agree_on_mixed_tickets(self):
        rng = random.Random(4)
        for _ in range(3):
            self.both([ticket(f"PLT-{i}", rng.randint(0, 4), rng.choice([None, "Socle"] + ORDER),
                              rng.choice([None, "P0", "J2", "J7"]), rng.randint(0, 2), rng.randint(1, 5))
                       for i in range(1, 61)])

    def test_label_forms(self):
        other_group = ticket("PLT-3", 2)
        other_group["labels"]["nodes"].append({"id": "d", "name": "donnees", "parent": {"name": "Domaine"}})
        self.assertEqual(["PLT-1", "PLT-2", "PLT-3"], self.both([
            other_group, ticket("PLT-2", 4, labels=["Chantier › donnees"]), ticket("PLT-1", 4, "Mesure")]))

    def test_unknown_chantier_is_last_and_named(self):
        tickets = [ticket("PLT-1", 2, "Socle"), ticket("PLT-2", 4, "contenu")]
        self.assertEqual(["PLT-2", "PLT-1"], self.both(tickets))
        self.assertEqual(["PLT-1 : socle"], self.select(tickets)[1]["chantiers_unknown"])

    def test_bad_list_keeps_the_previous_order_and_shows_the_error(self):
        tickets = [ticket("PLT-1", 4, "mesure"), ticket("PLT-2", 2, "contenu", "J7"), ticket("PLT-3", 2, None, "J1")]
        missing = self.dir / "absent.json"
        paths = [missing]
        for name, text in BAD_LISTS.items():
            path = self.dir / f"{name}.json"
            path.write_text(text)
            paths.append(path)
            with self.subTest(name), self.assertRaises(ValueError):
                triage.parse_chantiers(text)
        for path in paths:
            with self.subTest(path.name):
                order, out, stderr = self.select(tickets, path)
                self.assertEqual(ids(sorted(tickets, key=previous_key)), order)
                self.assertTrue(out["chantiers_error"])
                self.assertIn("chantiers ignorés", stderr)
        self.assertEqual(ids(sorted(tickets, key=previous_key)), ids(sorted(tickets, key=triage.order_key)))

    def triage_reader(self, text):
        folder = self.dir / "copie"
        folder.mkdir()
        shutil.copy(SELECTOR, folder)
        if text is not None:
            (folder / "chantiers.json").write_text(text)
        reader = triage.Triage(triage.parse_args(["--select-actions", str(folder / "select-actions.sh")]), {})
        self.addCleanup(shutil.rmtree, reader.work)
        reader.read_chantiers()
        return reader

    def test_triage_reports_a_bad_list_and_goes_on(self):
        reader = self.triage_reader(BAD_LISTS["rang-double"])
        self.assertEqual(({}, 1), (reader.chantiers, reader.counts["errors"]))
        self.assertIn("rang en double", reader.journal[0])

    def test_triage_reports_a_missing_list_and_goes_on(self):
        reader = self.triage_reader(None)
        self.assertEqual(({}, 1), (reader.chantiers, reader.counts["errors"]))
        self.assertIn("chantiers ignorés", reader.journal[0])

    def test_triage_download_failure_is_reported(self):
        reader = triage.Triage(triage.parse_args([]), {}, transport=lambda *a: (404, ""))
        self.addCleanup(shutil.rmtree, reader.work)
        reader.read_chantiers()
        self.assertEqual(({}, 1), (reader.chantiers, reader.counts["errors"]))

    def test_queries_read_the_group_of_a_label(self):
        pattern = r"labels\(first: \d+\) \{ nodes \{ (?:id )?name parent \{ name \} \} \}"
        self.assertRegex(triage.ISSUES_QUERY, pattern)
        intake = (ROOT / "scripts/optio/dispatch.sh").read_text(encoding="utf-8").split("query OptioIntake", 1)[1]
        self.assertRegex(intake.split("}'", 1)[0], pattern)


if __name__ == "__main__":
    unittest.main()
