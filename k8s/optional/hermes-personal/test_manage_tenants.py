import json
import os
import runpy
import socket
import shutil
import sqlite3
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
    def test_local_chart_mounts_only_the_home_subdirectory(self):
        chart = Path(__file__).parent / "chart"
        deployment = (chart / "templates/deployment.yaml").read_text()
        self.assertIn("subPath: {{ . | quote }}", deployment)
        self.assertTrue((chart / "templates/extra-objects.yaml").is_file())
        doc = json.loads(mod.TEMPLATE.read_text())
        source = doc["spec"]["template"]["spec"]["source"]
        self.assertEqual(source["path"], "k8s/optional/hermes-personal/chart")
        vals = source["helm"]["valuesObject"]
        self.assertEqual(vals["persistence"]["mountPath"], "/opt/data")
        self.assertEqual(vals["persistence"]["subPath"], "hermes-home")
        self.assertEqual(vals["extraInitContainers"][0]["volumeMounts"][0],
                         {"name": "data", "mountPath": "/opt/data"})

    def test_admitted_applicationset_matches_managed_template(self):
        expected = mod.rendered(mod.load_registry())
        self.assertEqual(mod.GENERATED.read_text(), expected)
        generated = json.loads(mod.GENERATED.read_text())
        values = generated["spec"]["template"]["spec"]["source"]["helm"]["valuesObject"]
        self.assertEqual(managed_config_from(values), EXPECTED_MANAGED_CONFIG)
        self.assertEqual(
            {env["name"]: env["value"] for env in values["extraEnv"]},
            {"HERMES_MANAGED_DIR": "/etc/hermes"},
        )
        self.assertEqual(values["extraVolumes"][0]["configMap"]["name"], "hermes-managed-config")
        self.assertEqual(values["extraVolumeMounts"][0]["mountPath"], "/etc/hermes")
        self.assertEqual(values["persistence"]["mountPath"], "/opt/data")
        self.assertEqual(values["persistence"]["subPath"], "hermes-home")
        self.assertFalse(values["bootstrap"]["enabled"])
        self.assertEqual(values["strategy"]["type"], "Recreate")
        self.assertEqual([container["name"] for container in values["extraInitContainers"]],
                         ["seed-hermes-defaults", "migrate-hermes-home"])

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
            {"HERMES_MANAGED_DIR": "/etc/hermes"},
        )
        self.assertEqual(vals["extraVolumes"][0]["name"], "hermes-managed-config")
        self.assertEqual(vals["extraVolumeMounts"], [{
            "name": "hermes-managed-config", "mountPath": "/etc/hermes", "readOnly": True
        }])
        self.assertEqual(vals["persistence"]["mountPath"], "/opt/data")
        self.assertEqual(vals["persistence"]["subPath"], "hermes-home")
        self.assertFalse(vals["bootstrap"]["enabled"])
        self.assertEqual([container["name"] for container in vals["extraInitContainers"]],
                         ["seed-hermes-defaults", "migrate-hermes-home"])
        seed = vals["extraInitContainers"][0]
        self.assertEqual(seed["volumeMounts"], [
            {"name":"data", "mountPath":"/opt/data"},
            {"name":"bootstrap", "mountPath":"/bootstrap", "readOnly":True},
        ])
        migration = vals["extraInitContainers"][1]
        self.assertEqual(migration["name"], "migrate-hermes-home")
        self.assertEqual(migration["image"], vals["image"]["repository"] + ":" + vals["image"]["tag"])
        self.assertEqual(migration["command"], ["python", "/hermes-migration/migrate_home.py"])
        self.assertEqual(migration["volumeMounts"], [
            {"name": "data", "mountPath": "/opt/data"},
            {"name": "hermes-home-migration", "mountPath": "/hermes-migration", "readOnly": True},
        ])
        self.assertIn("hermes-home-migration", {volume["name"] for volume in vals["extraVolumes"]})
        migration_script = mod.MIGRATION_SCRIPT.read_text()
        self.assertIn("refusing existing Hermes home without migration marker", migration_script)
        self.assertIn("os.rename(stage, destination)", migration_script)
        self.assertIn("shutil.copytree", migration_script)
        self.assertIn("ignore_special", migration_script)
        self.assertIn("PRAGMA quick_check", migration_script)
        rendered_values = json.loads(mod.rendered(mod.load_registry()))["spec"]["template"]["spec"]["source"]["helm"]["valuesObject"]
        migration_config = next(obj for obj in rendered_values["extraObjects"]
                                if obj["kind"] == "ConfigMap" and obj["metadata"]["name"] == "hermes-home-migration")
        self.assertEqual(migration_config["data"]["migrate_home.py"], migration_script)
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
            {"HERMES_HOME": "/opt/data", "HOME": "/opt/data/home",
             "HERMES_MANAGED_DIR": "/etc/hermes"},
        )
        self.assertEqual(next(m for m in gateway["volumeMounts"] if m["name"] == "data")["subPath"], "hermes-home")
        self.assertEqual({mount["name"] for mount in gateway["volumeMounts"]},
                         {"data", "tmp", "hermes-managed-config"})
        managed_mount = next(m for m in gateway["volumeMounts"] if m["name"] == "hermes-managed-config")
        self.assertEqual((managed_mount["mountPath"], managed_mount["readOnly"]), ("/etc/hermes", True))
        self.assertEqual(vals["persistence"]["existingClaim"], "hermes-data")

    def test_home_migration_is_idempotent_and_preserves_source(self):
        doc = json.loads(mod.TEMPLATE.read_text())
        values = doc["spec"]["template"]["spec"]["source"]["helm"]["valuesObject"]
        migration = values["extraInitContainers"][1]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "home").mkdir()
            (root / "config.yaml").write_text("model: user-choice\n")
            db = sqlite3.connect(root / "home" / "sessions.db")
            db.execute("CREATE TABLE sessions (id TEXT PRIMARY KEY)")
            db.execute("INSERT INTO sessions VALUES ('synthetic')")
            db.commit()
            db.close()
            socket_path = root / "runtime.sock"
            sock = socket.socket(socket.AF_UNIX)
            try:
                sock.bind(str(socket_path))
                script = mod.MIGRATION_SCRIPT.read_text()
                env = {**os.environ, "HERMES_DATA_DIR": tmp}
                first = subprocess.run(["python3", "-c", script], env=env, capture_output=True, text=True)
                self.assertEqual(first.returncode, 0, first.stderr)
                target = root / "hermes-home"
                self.assertTrue((root / "config.yaml").is_file())
                self.assertEqual((target / "config.yaml").read_text(), "model: user-choice\n")
                self.assertTrue((target / "home" / "sessions.db").is_file())
                self.assertTrue((target / "home").is_dir())
                self.assertEqual(target.stat().st_uid, os.geteuid())
                self.assertFalse((target / "runtime.sock").exists())
                self.assertTrue((target / ".hermes-home-migration-complete").is_file())
                second = subprocess.run(["python3", "-c", script], env=env, capture_output=True, text=True)
                self.assertEqual(second.returncode, 0, second.stderr)
                self.assertEqual((target / "config.yaml").read_text(), "model: user-choice\n")
            finally:
                sock.close()

    def test_seed_defaults_only_fills_missing_files(self):
        doc = json.loads(mod.TEMPLATE.read_text())
        seed = doc["spec"]["template"]["spec"]["source"]["helm"]["valuesObject"]["extraInitContainers"][0]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            bootstrap = root / "bootstrap"
            data = root / "data"
            bootstrap.mkdir()
            data.mkdir()
            (bootstrap / "config.yaml").write_text("default: platform\n")
            (bootstrap / "SOUL.md").write_text("default soul\n")
            (data / "config.yaml").write_text("model: user-choice\n")
            # Rewrite the fixed container mount paths for this isolated probe.
            script = seed["args"][0].replace("/bootstrap", str(bootstrap)).replace("/opt/data", str(data))
            result = subprocess.run(["python3", "-c", script], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual((data / "config.yaml").read_text(), "model: user-choice\n")
            self.assertEqual((data / "SOUL.md").read_text(), "default soul\n")

    def run_migration(self, root, migration):
        return subprocess.run(
            ["python3", "-c", mod.MIGRATION_SCRIPT.read_text()],
            env={**os.environ, "HERMES_DATA_DIR": str(root)},
            capture_output=True, text=True,
        )

    def test_empty_pvc_seeds_defaults_then_creates_hermes_home(self):
        doc = json.loads(mod.TEMPLATE.read_text())
        containers = doc["spec"]["template"]["spec"]["source"]["helm"]["valuesObject"]["extraInitContainers"]
        seed = containers[0]
        migration = containers[1]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            bootstrap = root / "bootstrap"
            data = root / "data"
            bootstrap.mkdir()
            data.mkdir()
            (bootstrap / "config.yaml").write_text("default: managed\n")
            (bootstrap / "SOUL.md").write_text("default soul\n")
            seed_script = seed["args"][0].replace("/bootstrap", str(bootstrap)).replace("/opt/data", str(data))
            result = subprocess.run(["python3", "-c", seed_script], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            result = self.run_migration(data, migration)
            self.assertEqual(result.returncode, 0, result.stderr)
            home = data / "hermes-home"
            self.assertTrue((home / "home").is_dir())
            self.assertEqual((home / "config.yaml").read_text(), "default: managed\n")
            self.assertEqual((home / "SOUL.md").read_text(), "default soul\n")
            self.assertTrue((home / ".hermes-home-migration-complete").is_file())

    def test_home_migration_refuses_unmarked_existing_target_without_touching_data(self):
        doc = json.loads(mod.rendered(mod.load_registry()))
        migration = next(c for c in doc["spec"]["template"]["spec"]["source"]["helm"]["valuesObject"]["extraInitContainers"] if c["name"] == "migrate-hermes-home")
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            target = root / "hermes-home"
            target.mkdir()
            sentinel = target / "user-data"
            sentinel.write_text("preserve")
            result = self.run_migration(root, migration)
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(sentinel.read_text(), "preserve")

    def test_home_migration_rejects_wrong_or_symlinked_marker(self):
        doc = json.loads(mod.rendered(mod.load_registry()))
        migration = next(c for c in doc["spec"]["template"]["spec"]["source"]["helm"]["valuesObject"]["extraInitContainers"] if c["name"] == "migrate-hermes-home")
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            target = root / "hermes-home"
            target.mkdir()
            sentinel = target / "user-data"
            sentinel.write_text("preserve")
            marker = target / ".hermes-home-migration-complete"
            marker.write_text("v1\n")
            result = self.run_migration(root, migration)
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(sentinel.read_text(), "preserve")
            marker.unlink()
            marker.symlink_to(sentinel)
            result = self.run_migration(root, migration)
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(sentinel.read_text(), "preserve")

    def test_home_migration_resumes_after_copy_interruption(self):
        module = runpy.run_path(str(mod.MIGRATION_SCRIPT))
        migrate = module["migrate"]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "home").mkdir()
            (root / "home" / "state.db").write_text("synthetic session state")
            (root / "config.yaml").write_text("model: user-choice\n")
            original_copy2 = shutil.copy2
            copies = 0

            def interrupt_after_one_copy(*args, **kwargs):
                nonlocal copies
                copies += 1
                if copies == 2:
                    raise OSError("simulated interrupted copy")
                return original_copy2(*args, **kwargs)

            with patch.dict(os.environ, {"HERMES_DATA_DIR": str(root)}):
                with patch("shutil.copy2", side_effect=interrupt_after_one_copy):
                    with self.assertRaisesRegex(OSError, "simulated interrupted copy"):
                        migrate()
                stage = root / ".hermes-home-migration"
                self.assertTrue(stage.is_dir())
                self.assertTrue(any(stage.iterdir()))
                self.assertFalse((root / "hermes-home").exists())
                self.assertEqual((root / "config.yaml").read_text(), "model: user-choice\n")
                result = self.run_migration(root, {})
                self.assertEqual(result.returncode, 0, result.stderr)
                home = root / "hermes-home"
                self.assertEqual((home / "config.yaml").read_text(), "model: user-choice\n")
                self.assertEqual((home / "home" / "state.db").read_text(), "synthetic session state")
                self.assertTrue((home / ".hermes-home-migration-complete").is_file())
                self.assertFalse(stage.exists())
                self.assertTrue((root / "config.yaml").is_file())

    def test_home_migration_initializes_empty_home_and_recovers_partial_stage(self):
        doc = json.loads(mod.TEMPLATE.read_text())
        migration = next(c for c in doc["spec"]["template"]["spec"]["source"]["helm"]["valuesObject"]["extraInitContainers"] if c["name"] == "migrate-hermes-home")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / ".hermes-home-migration" / "partial").parent.mkdir()
            (root / ".hermes-home-migration" / "partial").write_text("interrupted")
            result = self.run_migration(root, migration)
            self.assertEqual(result.returncode, 0, result.stderr)
            target = root / "hermes-home"
            self.assertTrue((target / "home").is_dir())
            self.assertTrue((target / ".hermes-home-migration-complete").is_file())
            self.assertFalse((root / ".hermes-home-migration").exists())

    def test_home_migration_rejects_corrupt_sqlite_without_touching_source(self):
        doc = json.loads(mod.TEMPLATE.read_text())
        migration = next(c for c in doc["spec"]["template"]["spec"]["source"]["helm"]["valuesObject"]["extraInitContainers"] if c["name"] == "migrate-hermes-home")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "home").mkdir()
            (root / "home" / "sessions.db").write_bytes(b"SQLite format 3\x00corrupt")
            result = self.run_migration(root, migration)
            self.assertNotEqual(result.returncode, 0)
            self.assertTrue((root / "home" / "sessions.db").is_file())
            self.assertFalse((root / "hermes-home").exists())

    def test_home_migration_preserves_safe_relative_symlink(self):
        doc = json.loads(mod.TEMPLATE.read_text())
        migration = next(c for c in doc["spec"]["template"]["spec"]["source"]["helm"]["valuesObject"]["extraInitContainers"] if c["name"] == "migrate-hermes-home")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "home").mkdir()
            (root / "home" / "target").write_text("kept")
            (root / "home" / "alias").symlink_to("target")
            result = self.run_migration(root, migration)
            self.assertEqual(result.returncode, 0, result.stderr)
            alias = root / "hermes-home" / "home" / "alias"
            self.assertTrue(alias.is_symlink())
            self.assertEqual(alias.read_text(), "kept")

    def test_home_migration_rejects_absolute_or_escaping_symlinks(self):
        doc = json.loads(mod.TEMPLATE.read_text())
        migration = next(c for c in doc["spec"]["template"]["spec"]["source"]["helm"]["valuesObject"]["extraInitContainers"] if c["name"] == "migrate-hermes-home")
        for target in ("/etc/passwd", "../../outside"):
            with self.subTest(target=target), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                (root / "home").mkdir()
                (root / "home" / "unsafe").symlink_to(target)
                result = self.run_migration(root, migration)
                self.assertNotEqual(result.returncode, 0)
                self.assertTrue((root / "home" / "unsafe").is_symlink())
                self.assertFalse((root / "hermes-home").exists())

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
