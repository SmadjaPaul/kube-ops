"""Synthetic configuration only; does not import the Hermes package."""
import json
import unittest

from effective_config_report import summarize


class EffectiveConfigReportTest(unittest.TestCase):
    def test_managed_mcp_visible_only_after_merge(self):
        managed = {"mcp_servers": {"home_assistant": {"url": "private-url",
                   "headers": {"Authorization": "synthetic-secret"}}}}
        config = {"mcp_servers": managed["mcp_servers"],
                  "agent": {"disabled_toolsets": ["terminal", "code_execution", "browser"]}}
        report = summarize(config, managed, ["home_assistant"])
        self.assertEqual(report["expected"]["home_assistant"],
                         {"managed": True, "effective": True})
        self.assertTrue(report["terminal_disabled"])
        self.assertEqual(report["tools_list_and_call"], "NOT_PROVEN")
        for value in ("private-url", "Authorization", "synthetic-secret"):
            self.assertNotIn(value, json.dumps(report))

    def test_missing_and_unknown_connector(self):
        report = summarize({"mcp_servers": {"private-name": {}}},
                           {"mcp_servers": {"home_assistant": {}}}, ["home_assistant"])
        self.assertEqual(report["expected"]["home_assistant"],
                         {"managed": True, "effective": False})
        self.assertEqual(report["effective_mcp_count"], 1)
        self.assertNotIn("private-name", json.dumps(report))

    def test_no_configuration(self):
        report = summarize({}, {}, ["engineering"])
        self.assertFalse(report["managed_loaded"])
        self.assertEqual(report["expected"]["engineering"],
                         {"managed": False, "effective": False})


if __name__ == "__main__":
    unittest.main()
