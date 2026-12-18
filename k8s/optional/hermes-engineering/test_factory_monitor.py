"""PLT-746 : le plafond de la file compte les tickets actifs, pas tous les ouverts."""
import unittest

from factory_monitor import active_queue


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
