"""Offline staged values checks; no cluster, network or credentials."""
from pathlib import Path
import tempfile
from unittest import mock
import sys
import runpy
import os
import json
import pathlib
import unittest

VALUES = pathlib.Path(__file__).with_name("values.json")


class EngineeringValuesTest(unittest.TestCase):
    def setUp(self):
        self.raw = VALUES.read_text()
        self.v = json.loads(self.raw)
        self.resources = self.v["extraResources"]
        self.cfg = next(r["data"]["config.yaml"] for r in self.resources
                        if r["kind"] == "ConfigMap")

    def test_isolated_credentials(self):
        self.assertEqual(self.v["extraEnvFrom"], [
            {"secretRef": {"name": "hermes-engineering-runtime"}}])
        for private in ("t-6e91c2a8", "personal/default", "hermes-notifications",
                        "paul-hermes", "HERMES_PERSONAL_"):
            self.assertNotIn(private, self.raw)
        self.assertIn("default: engineering/default", self.cfg)
        # PLT-607 : seuil absolu ; 0,5 x context_length (1M) ne compactait jamais.
        self.assertIn("compression:\n  threshold_tokens: 60000\n  proactive_prune_tokens: 40000\n", self.cfg)
        self.assertIn("fallback_providers: []", self.cfg)
        self.assertIn("https://mcp.smadja.dev/engineering/mcp", self.cfg)
        self.assertIn("client_id: mcp-engineering", self.cfg)
        secret = next(r for r in self.resources if r["kind"] == "ExternalSecret")
        self.assertEqual(secret["spec"]["secretStoreRef"]["name"], "k8s-agentgateway")
        self.assertEqual(secret["spec"]["data"], [{"secretKey": "OPENAI_API_KEY", "remoteRef":
            {"key": "llm-hermes-engineering", "property": "HERMES_ENGINEERING_AGENTGATEWAY_KEY"}}])

    def test_no_privileged_runtime(self):
        self.assertFalse(self.v["serviceAccount"]["automountServiceAccountToken"])
        self.assertFalse(self.v["securityContext"]["allowPrivilegeEscalation"])
        self.assertTrue(self.v["securityContext"]["readOnlyRootFilesystem"])
        self.assertEqual(self.v["securityContext"]["capabilities"]["drop"], ["ALL"])
        self.assertTrue(self.v["podSecurityContext"]["runAsNonRoot"])
        for toolset in ("terminal", "code_execution", "browser"):
            self.assertIn("  - " + toolset + "\n", self.cfg)
        self.assertNotIn("extraInitContainers", self.v)
        self.assertEqual({r["kind"] for r in self.resources},
                         {"ConfigMap", "PersistentVolumeClaim", "CiliumNetworkPolicy", "ExternalSecret",
                          "HTTPRoute"})

    def test_egress_does_not_inherit_personal_routes(self):
        net = next(r["spec"] for r in self.resources if r["kind"] == "CiliumNetworkPolicy")
        self.assertEqual(net["ingress"], [{"fromEntities": ["ingress"],
            "toPorts": [{"ports": [{"port": "9119", "protocol": "TCP"}]}]}])
        for rule in net["egress"]:
            self.assertFalse({"toEntities", "toCIDR", "toCIDRSet"} & rule.keys())
            for endpoint in rule.get("toEndpoints", []):
                self.assertIn(endpoint["matchLabels"]["k8s:io.kubernetes.pod.namespace"],
                              {"auth", "agentgateway", "kube-system", "mcp-gateway"})
        names = {entry["matchName"] for rule in net["egress"]
                 for entry in rule.get("toFQDNs", [])}
        self.assertEqual(names, {"auth.smadja.dev", "mcp.smadja.dev"})
        self.assertFalse(self.v["apiServer"]["enabled"])
        self.assertFalse(self.v["dashboard"]["enabled"])
        self.assertIn("client_id: hermes-engineering", self.cfg)



class ConfigGuardTest(unittest.TestCase):
    """Garde de config.yaml (PLT-639) : cas negatifs, sur le script reellement deploye."""

    BROKEN = "model:\n  # commentaire\n{}\nkanban:\n  a: 1\n"

    def setUp(self):
        values = json.loads((Path(__file__).parent / "values.json").read_text(encoding="utf-8"))
        self.script = next(e["value"] for e in values["extraEnv"] if e["name"] == "CONFIG_CHECK")
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name)
        (self.home / "backups" / "config").mkdir(parents=True)
        self.config = self.home / "config.yaml"

    def run_guard(self, *args):
        path = self.home / "guard.py"
        path.write_text(self.script, encoding="utf-8")
        with mock.patch.object(sys, "argv", [str(path), *args]), \
                mock.patch.dict(os.environ, {"CONFIG_GUARD_HOME": str(self.home)}):
            try:
                runpy.run_path(str(path), run_name="__main__")
            except SystemExit as stop:
                return 0 if stop.code in (0, None) else 1
        return 0

    def backup(self, name, text):
        (self.home / "backups" / "config" / ("config.yaml.good." + name)).write_text(text, encoding="utf-8")

    def test_probe_fails_on_invalid_syntax_or_structure_and_writes_nothing(self):
        for text in (self.BROKEN, "- a\n", "mcp_servers: texte\n"):
            self.config.write_text(text, encoding="utf-8")
            self.assertEqual(1, self.run_guard(), text)
            self.assertEqual(text, self.config.read_text(encoding="utf-8"))

    def test_valid_empty_or_absent_file_is_left_alone(self):
        self.assertEqual(0, self.run_guard("restore"))
        for text in ("", "model:\nkanban: {}\n", "model: engineering/default\nmcp_servers: {}\n"):
            self.config.write_text(text, encoding="utf-8")
            self.assertEqual(0, self.run_guard("restore"), text)
            self.assertEqual(text, self.config.read_text(encoding="utf-8"))

    def test_restores_newest_valid_backup_and_keeps_the_broken_file(self):
        self.backup("20260101-000000", "model: {default: engineering/default}\nmcp_servers: {engineering: {enabled: true}}\n")
        self.backup("20260102-000000", "- invalide\n")
        self.config.write_text(self.BROKEN, encoding="utf-8")
        self.assertEqual(0, self.run_guard("restore"))
        self.assertEqual("model: {default: engineering/default}\nmcp_servers: {engineering: {enabled: true}}\n", self.config.read_text(encoding="utf-8"))
        kept = list(self.home.glob("config.yaml.invalid-*"))
        self.assertEqual([self.BROKEN], [p.read_text(encoding="utf-8") for p in kept])
        self.assertFalse((self.home / "config.yaml.tmp").exists())

    def test_without_valid_backup_the_probe_passes_after_one_start(self):
        self.config.write_text(self.BROKEN, encoding="utf-8")
        self.assertEqual(0, self.run_guard("restore"))
        self.assertEqual(0, self.run_guard())

if __name__ == "__main__":
    unittest.main()
