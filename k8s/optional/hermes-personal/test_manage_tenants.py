import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import manage_tenants as mod


class TenantContractTest(unittest.TestCase):
    def test_registry_rejects_bad_ids_and_unexpected_personal_fields(self):
        with tempfile.TemporaryDirectory() as tmp:
            p = Path(tmp) / "tenants.json"
            with patch.object(mod, "REGISTRY", p):
                for rows in (
                    [{"id": "alice@example.com"}],
                    [{"id": "t-a1234", "email": "private"}],
                    [{"id": "t-a1234", "secret_key": "credential"}],
                ):
                    p.write_text(json.dumps(rows))
                    with self.assertRaises(ValueError):
                        mod.load_registry()

    def test_empty_registry_does_not_deploy_any_agent(self):
        doc = json.loads(mod.TEMPLATE.read_text())
        self.assertEqual(doc["spec"]["generators"][0]["list"]["elements"], [])
        self.assertEqual(doc["spec"]["template"]["spec"]["source"]["helm"]["valuesObject"]["replicaCount"], 1)
        self.assertEqual(doc["spec"]["template"]["spec"]["source"]["helm"]["valuesObject"]["strategy"]["type"], "Recreate")
        self.assertFalse(doc["spec"]["template"]["spec"]["source"]["helm"]["valuesObject"]["apiServer"]["enabled"])
        self.assertTrue(doc["spec"]["template"]["spec"]["source"]["helm"]["valuesObject"]["externalSecret"]["enabled"])


    def test_official_dashboard_command_and_service_port_match(self):
        """Helm chart defaults to gateway run; dashboard requires explicit command."""
        doc = json.loads(mod.TEMPLATE.read_text())
        vals = doc["spec"]["template"]["spec"]["source"]["helm"]["valuesObject"]
        self.assertEqual(vals["args"], ["dashboard", "--host", "0.0.0.0", "--port", "9119", "--no-open"])
        self.assertEqual(vals["service"]["ports"][0]["port"], 9119)
        self.assertEqual(vals["service"]["ports"][0]["targetPort"], 9119)
        self.assertEqual(vals["config"]["values"]["dashboard"]["public_url"],
                         "https://hermes-{{ .id }}.smadja.dev")
        self.assertNotIn("webapp", vals["config"]["values"])
        self.assertEqual(vals["extraObjects"][1]["spec"]["ingress"][0]["toPorts"][0]["ports"][0]["port"], "9119")
        self.assertEqual(vals["probes"]["readiness"]["httpGet"]["path"], "/api/status")
        gateway = vals["extraContainers"][0]
        self.assertEqual(gateway["name"], "hermes-gateway")
        self.assertEqual(gateway["args"], ["gateway", "run"])
        self.assertEqual(gateway["image"], vals["image"]["repository"] + ":" + vals["image"]["tag"])
        self.assertEqual(gateway["envFrom"][0]["secretRef"]["name"], "hermes-runtime")
        self.assertEqual({mount["name"] for mount in gateway["volumeMounts"]}, {"data", "tmp"})
        self.assertEqual(vals["persistence"]["existingClaim"], "hermes-data")

    def test_personal_model_uses_dedicated_gateway_alias_without_payg_fallback(self):
        doc = json.loads(mod.TEMPLATE.read_text())
        values = doc["spec"]["template"]["spec"]["source"]["helm"]["valuesObject"]
        config = values["config"]["values"]
        self.assertEqual(config["model"]["provider"], "custom")
        self.assertEqual(config["model"]["default"], "personal/default")
        self.assertEqual(config["model"]["base_url"], "http://agentgateway.agentgateway.svc.cluster.local:4000/v1")
        self.assertEqual(config["model"]["key_env"], "OPENAI_API_KEY")
        self.assertNotIn("OPENAI_BASE_URL", values.get("env", {}))
        self.assertTrue(values["externalSecret"]["enabled"])
        self.assertEqual(values["externalSecret"]["secretStoreRef"]["name"], "k8s-agentgateway")
        self.assertEqual(values["externalSecret"]["data"][0]["remoteRef"]["key"], "llm-hermes-t-6e91c2a8")
        self.assertEqual(config["fallback_providers"], [])


if __name__ == "__main__":
    unittest.main()
