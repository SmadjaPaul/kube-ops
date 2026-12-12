"""Offline staged values checks; no cluster, network or credentials."""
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


if __name__ == "__main__":
    unittest.main()
