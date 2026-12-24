"""PLT-746 : le plafond de la file compte les tickets actifs, pas tous les ouverts."""
import unittest

from factory_monitor import active_queue, linear_tickets


def issue(identifier, status="Todo", labels=()):
    return {"id": "uuid", "identifier": identifier, "status": status,
            "labels": [{"id": "uuid", "name": name} for name in labels]}


def answer(issues, has_more=False):
    return {"page": {"offset": 0, "count": len(issues), "hasMore": has_more}, "issues": issues}


class LinearTicketsTest(unittest.TestCase):
    """Relevé par ListIssues : toutes les pages, et une forme inattendue échoue (jamais « aucun ticket »)."""

    def read(self, *pages):
        self.calls = []
        queue = list(pages)

        def call(name, arguments):
            self.calls.append((name, arguments))
            return queue.pop(0)

        return linear_tickets(call)

    def test_reads_every_page(self):
        tickets = self.read(answer([issue("PLT-1", "In Progress", ["wip:optio", "Palier › J5"])], True),
                            answer([issue("PRD-2")]))
        self.assertEqual(tickets, [("PLT-1", "In Progress", ["J5", "wip:optio"]), ("PRD-2", "Todo", [])])
        self.assertEqual([name for name, _ in self.calls], ["linear_ListIssues"] * 2)
        self.assertEqual([arguments["skip"] for _, arguments in self.calls], [0, 1])
        arguments = self.calls[0][1]
        self.assertEqual(arguments["filter"], {"statusType": {"$is": ["unstarted", "started"]}})
        self.assertEqual(arguments["limit"], 50)
        # La passerelle refuse toute sélection imbriquée.
        self.assertEqual(arguments["select"], {"identifier": True, "status": True, "labels": True})

    def test_grouped_label_keeps_its_leaf_name(self):
        [(_, status, labels)] = self.read(answer([issue("PLT-1", labels=["Exec › wip:optio"])]))
        self.assertEqual(active_queue([(status, labels)]), 1)

    def test_other_teams_are_ignored(self):
        self.assertEqual(self.read(answer([issue("PLT-1"), issue("ABC-1")])), [("PLT-1", "Todo", [])])

    def test_empty_answer_is_valid(self):
        self.assertEqual(self.read(answer([])), [])

    def test_unexpected_shape_fails(self):
        bad = (
            [], {}, {"issues": []}, {"page": {"hasMore": False}},
            {"page": {}, "issues": []},
            {"page": {"hasMore": False}, "issues": {}},
            answer(["PLT-1"]),
            answer([{"id": "uuid", "status": "Todo", "labels": []}]),
            answer([{"identifier": "PLT-1", "labels": []}]),
            answer([{"identifier": "PLT-1", "status": "Todo"}]),
            answer([{"identifier": "PLT-1", "status": "Todo", "labels": ["wip:optio"]}]),
            answer([], True),
            answer([issue("ABC-1")]),
        )
        for page in bad:
            with self.subTest(page=page), self.assertRaises(SystemExit):
                self.read(page)

    def test_too_many_pages_fails_instead_of_truncating(self):
        with self.assertRaises(SystemExit):
            self.read(*[answer([issue(f"PLT-{n}")], True) for n in range(100)])


class ActiveQueueTest(unittest.TestCase):
    def test_counts_only_active_wip_optio(self):
        tickets = [
            ("Todo", ["wip:optio"]),
            ("In Progress", ["wip:optio", "J3"]),
            ("In Review", ["wip:optio", "Needs-operator"]),
            ("Todo", ["wip:optio", "Needs-operator"]),
            ("Done", ["wip:optio"]),
            ("Canceled", ["wip:optio"]),
            ("Todo", ["Needs-operator"]),
            ("Todo", []),
        ]
        self.assertEqual(active_queue(tickets), 2)

    def test_empty(self):
        self.assertEqual(active_queue([]), 0)


if __name__ == "__main__":
    unittest.main()
