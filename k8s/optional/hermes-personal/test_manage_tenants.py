import json
import os
import socket
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import manage_tenants as mod


def managed_config_from(values):
    return next(
        obj["data"]["config.yaml"]
        for obj in values["extraObjects"]
        if obj["kind"] == "ConfigMap" and obj["metadata"]["name"] == "hermes-managed-config"
    )


EXPECTED_MANAGED_CONFIG = (
    "model:\n  default: personal/default\n  provider: custom\n"
    "  base_url: http://agentgateway.agentgateway.svc.cluster.local:4000/v1\n"
    "  key_env: OPENAI_API_KEY\n  context_length: 1000000\n"
    "  api_mode: chat_completions\nfallback_providers: []\n"
    "dashboard:\n  trusted_proxies:\n    - 10.244.0.34/32\n"
)


class TenantContractTest(unittest.TestCase):
    def test_admitted_applicationset_matches_managed_template(self):
        expected = mod.rendered(mod.load_registry())
        self.assertEqual(mod.GENERATED.read_text(), expected)
        generated = json.loads(mod.GENERATED.read_text())
        values = generated["spec"]["template"]["spec"]["source"]["helm"]["valuesObject"]
        self.assertEqual(managed_config_from(values), EXPECTED_MANAGED_CONFIG)
        self.assertEqual(values["extraEnv"], [{"name": "HERMES_MANAGED_DIR", "value": "/etc/hermes"}])
        self.assertEqual(values["extraVolumes"][0]["configMap"]["name"], "hermes-managed-config")
        self.assertEqual(values["extraVolumeMounts"][0]["mountPath"], "/etc/hermes")

    def test_registry_rejects_bad_ids_and_unexpected_personal_fields(self):
        with tempfile.TemporaryDirectory() as tmp:
            p = Path(tmp) / "tenants.json"
            with patch.object(mod, "REGISTRY", p):
                for rows in (
                    [{"id": "alice@example.com"}],
                    [{"id": "t-a1234", "dailyTokenBudget": 5000000, "email": "private"}],
                    [{"id": "t-a1234", "dailyTokenBudget": 5000000, "secret_key": "credential"}],
                    [{"id": "t-a1234", "dailyTokenBudget": True}],
                    [{"id": "t-a1234", "dailyTokenBudget": 0}],
                    [{"id": "t-a1234", "dailyTokenBudget": 1000000001}],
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
        self.assertTrue(doc["spec"]["template"]["spec"]["source"]["helm"]["skipCrds"])
        self.assertFalse(doc["spec"]["template"]["spec"]["source"]["helm"]["valuesObject"]["externalSecret"]["enabled"])


    def test_official_dashboard_command_and_service_port_match(self):
        """Helm chart defaults to gateway run; dashboard requires explicit command."""
        doc = json.loads(mod.TEMPLATE.read_text())
        vals = doc["spec"]["template"]["spec"]["source"]["helm"]["valuesObject"]
        self.assertEqual(vals["command"], ["/bin/sh", "-c"])
        self.assertEqual(vals["podSecurityContext"]["runAsUser"], 10000)
        self.assertEqual(vals["podSecurityContext"]["runAsGroup"], 10000)
        self.assertEqual(vals["podSecurityContext"]["fsGroup"], 10000)
        self.assertTrue(vals["podSecurityContext"]["runAsNonRoot"])
        self.assertFalse(vals["bootstrap"]["overwrite"])
        self.assertEqual(
            {env["name"]: env["value"] for env in vals["extraEnv"]},
            {"HERMES_HOME": "/opt/data/hermes-home", "HOME": "/opt/data/hermes-home/home",
             "HERMES_MANAGED_DIR": "/etc/hermes"},
        )
        self.assertEqual(vals["extraVolumes"][0]["name"], "hermes-managed-config")
        self.assertEqual(vals["extraVolumeMounts"], [{
            "name": "hermes-managed-config", "mountPath": "/etc/hermes", "readOnly": True
        }])
        migration = vals["extraInitContainers"][0]
        self.assertEqual(migration["name"], "migrate-hermes-home")
        self.assertEqual(migration["image"], vals["image"]["repository"] + ":" + vals["image"]["tag"])
        self.assertEqual(migration["volumeMounts"], [{"name": "data", "mountPath": "/opt/data"}])
        self.assertIn("refusing existing Hermes home without migration marker", migration["args"][0])
        self.assertIn("os.rename(stage, dst)", migration["args"][0])
        self.assertIn("shutil.copytree", migration["args"][0])
        self.assertIn("ignore_special", migration["args"][0])
        self.assertIn("entrypoint-dispatch.sh dashboard --host 0.0.0.0 --port 9119 --no-open", vals["args"][0])
        self.assertNotIn("export HERMES_HOME", vals["args"][0])
        self.assertEqual(vals["service"]["ports"][0]["port"], 9119)
        self.assertEqual(vals["service"]["ports"][0]["targetPort"], 9119)
        self.assertEqual(vals["config"]["values"]["dashboard"]["public_url"],
                         "https://hermes-{{ .id }}.smadja.dev")
        self.assertNotIn("webapp", vals["config"]["values"])
        cilium = next(obj for obj in vals["extraObjects"] if obj["kind"] == "CiliumNetworkPolicy")
        self.assertEqual(cilium["spec"]["ingress"][0]["toPorts"][0]["ports"][0]["port"], "9119")
        egress = cilium["spec"]["egress"]
        self.assertIn(
            {"toCIDRSet": [{"cidr": "10.0.20.192/32"}], "toPorts": [{"ports": [{"port": "443", "protocol": "TCP"}]}]},
            egress,
        )
        self.assertIn(
            {
                "toEndpoints": [{"matchLabels": {
                    "k8s:io.kubernetes.pod.namespace": "auth",
                    "app.kubernetes.io/name": "authentik",
                    "app.kubernetes.io/component": "server",
                }}],
                "toPorts": [{"ports": [{"port": "9000", "protocol": "TCP"}]}],
            },
            egress,
        )
        self.assertEqual(vals["probes"]["readiness"]["httpGet"]["path"], "/api/status")
        gateway = vals["extraContainers"][0]
        self.assertEqual(gateway["name"], "hermes-gateway")
        self.assertEqual(gateway["command"], ["/bin/sh", "-c"])
        self.assertIn("entrypoint-dispatch.sh gateway run", gateway["args"][0])
        self.assertEqual(gateway["image"], vals["image"]["repository"] + ":" + vals["image"]["tag"])
        self.assertEqual(gateway["envFrom"][0]["secretRef"]["name"], "hermes-runtime")
        self.assertEqual(
            {env["name"]: env["value"] for env in gateway["env"]},
            {"HERMES_HOME": "/opt/data/hermes-home", "HOME": "/opt/data/hermes-home/home",
             "HERMES_MANAGED_DIR": "/etc/hermes"},
        )
        self.assertEqual({mount["name"] for mount in gateway["volumeMounts"]},
                         {"data", "tmp", "hermes-managed-config"})
        managed_mount = next(m for m in gateway["volumeMounts"] if m["name"] == "hermes-managed-config")
        self.assertEqual((managed_mount["mountPath"], managed_mount["readOnly"]), ("/etc/hermes", True))
        self.assertEqual(vals["persistence"]["existingClaim"], "hermes-data")

    def test_home_migration_is_idempotent_and_preserves_source(self):
        doc = json.loads(mod.TEMPLATE.read_text())
        values = doc["spec"]["template"]["spec"]["source"]["helm"]["valuesObject"]
        migration = values["extraInitContainers"][0]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "home").mkdir()
            (root / "config.yaml").write_text("model: user-choice\n")
            (root / "home" / "sessions.db").write_bytes(b"synthetic-session")
            socket_path = root / "runtime.sock"
            sock = socket.socket(socket.AF_UNIX)
            try:
                sock.bind(str(socket_path))
                script = migration["args"][0]
                env = {**os.environ, "HERMES_DATA_DIR": tmp}
                first = subprocess.run(["python3", "-c", script], env=env, capture_output=True, text=True)
                self.assertEqual(first.returncode, 0, first.stderr)
                target = root / "hermes-home"
                self.assertTrue((root / "config.yaml").is_file())
                self.assertEqual((target / "config.yaml").read_text(), "model: user-choice\n")
                self.assertEqual((target / "home" / "sessions.db").read_bytes(), b"synthetic-session")
                self.assertFalse((target / "runtime.sock").exists())
                self.assertTrue((target / ".hermes-home-migration-complete").is_file())
                second = subprocess.run(["python3", "-c", script], env=env, capture_output=True, text=True)
                self.assertEqual(second.returncode, 0, second.stderr)
                self.assertEqual((target / "config.yaml").read_text(), "model: user-choice\n")
            finally:
                sock.close()

    def test_personal_model_uses_dedicated_gateway_alias_without_payg_fallback(self):
        doc = json.loads(mod.TEMPLATE.read_text())
        values = doc["spec"]["template"]["spec"]["source"]["helm"]["valuesObject"]
        config = values["config"]["values"]
        self.assertEqual(config["model"]["provider"], "custom")
        self.assertEqual(config["model"]["default"], "personal/default")
        self.assertEqual(config["model"]["context_length"], 1000000)
        self.assertEqual(config["model"]["base_url"], "http://agentgateway.agentgateway.svc.cluster.local:4000/v1")
        self.assertEqual(config["model"]["key_env"], "OPENAI_API_KEY")
        self.assertNotIn("OPENAI_BASE_URL", values.get("env", {}))
        self.assertFalse(values["externalSecret"]["enabled"])
        self.assertEqual(values["secrets"]["existingSecret"], "hermes-runtime")
        external_secret = values["extraObjects"][-1]
        self.assertEqual(external_secret["apiVersion"], "external-secrets.io/v1")
        self.assertEqual(external_secret["kind"], "ExternalSecret")
        self.assertEqual(external_secret["spec"]["secretStoreRef"]["name"], "k8s-agentgateway")
        remote_ref = external_secret["spec"]["data"][0]["remoteRef"]
        self.assertEqual(remote_ref["key"], "{{ .agentgatewaySecretName }}")
        self.assertEqual(remote_ref["property"], "{{ .agentgatewaySecretProperty }}")
        self.assertEqual(config["fallback_providers"], [])
        self.assertEqual(managed_config_from(values), EXPECTED_MANAGED_CONFIG)

    def test_application_set_uses_isolated_secret_name_and_property_per_tenant(self):
        rows = [
            {"id": "t-6e91c2a8", "dailyTokenBudget": 5000000},
            {"id": "t-b1234", "dailyTokenBudget": 5000000},
        ]
        doc = json.loads(mod.rendered(rows))
        elements = doc["spec"]["generators"][0]["list"]["elements"]
        secrets = {
            row["id"]: (row["agentgatewaySecretName"], row["agentgatewaySecretProperty"])
            for row in elements
        }
        self.assertEqual(
            secrets["t-6e91c2a8"],
            ("llm-hermes-t-6e91c2a8", "HERMES_PERSONAL_T6E91C2A8_AGENTGATEWAY_KEY"),
        )
        self.assertEqual(
            secrets["t-b1234"],
            ("llm-hermes-t-b1234", "HERMES_PERSONAL_TB1234_AGENTGATEWAY_KEY"),
        )
        self.assertEqual(len(set(secrets.values())), len(rows))

    def test_tenant_budget_command_updates_registry_application_set_and_gateway(self):
        tenant = {"id": "t-6e91c2a8", "dailyTokenBudget": 5000000}
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            registry = root / "tenants.json"
            generated = root / "applicationset.json"
            gateway = root / "resources.yaml"
            registry.write_text(json.dumps([tenant]))
            generated.write_text(mod.rendered([tenant]))
            gateway.write_text(mod.AGENTGATEWAY_CONFIG.read_text())
            with patch.object(mod, "REGISTRY", registry), \
                    patch.object(mod, "GENERATED", generated), \
                    patch.object(mod, "AGENTGATEWAY_CONFIG", gateway), \
                    patch("sys.argv", ["manage_tenants.py", "budget", tenant["id"], "7000000"]):
                mod.main()
            updated = json.loads(registry.read_text())
            self.assertEqual(updated[0]["dailyTokenBudget"], 7000000)
            self.assertIn('"dailyTokenBudget": 7000000', generated.read_text())
            self.assertIn("amount: 7000000", gateway.read_text())
            self.assertNotIn("amount: 5000000", gateway.read_text())


if __name__ == "__main__":
    unittest.main()
