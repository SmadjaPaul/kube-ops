import json
import os
import runpy
import shutil
import sqlite3
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import yaml

import manage_tenants as mod


def values_from(document):
    return document["spec"]["template"]["spec"]["source"]["helm"]["valuesObject"]


def managed_config_from(values):
    return next(
        obj["data"]["config.yaml"]
        for obj in values["extraResources"]
        if obj["kind"] == "ConfigMap" and obj["metadata"]["name"] == "hermes-managed-config"
    )


def resource_from(values, kind, name):
    return next(obj for obj in values["extraResources"]
                if obj.get("kind") == kind and obj.get("metadata", {}).get("name") == name)


class TenantContractTest(unittest.TestCase):
    def test_upstream_chart_is_version_and_image_pinned(self):
        document = json.loads(mod.TEMPLATE.read_text())
        source = document["spec"]["template"]["spec"]["source"]
        self.assertEqual(source["repoURL"], "https://jyje.github.io/hermes-agent-helm")
        self.assertEqual(source["chart"], "hermes-agent")
        self.assertEqual(source["targetRevision"], "1.31.0")
        values = values_from(document)
        # PLT-952: le chart rend sinon un Job de test PostSync (hermes-test) qui échoue (config.yaml absent).
        self.assertEqual(values["tests"], {"enabled": False})
        self.assertEqual(values["image"]["repository"], "nousresearch/hermes-agent")
        self.assertEqual(values["image"]["tag"],
                         "v0.23.6@sha256:0baca7f8fc79c3cac0b06d3537e8d2e98b5ee1283f2d7d73a763d42cabfa579b")

    def test_argocd_project_allows_only_the_pinned_chart_repository(self):
        project = json.loads((mod.ROOT.parents[1] / "bootstrap/argocd-root/hermes-tenants-project.yaml").read_text())
        self.assertEqual(project["spec"]["sourceRepos"], ["https://jyje.github.io/hermes-agent-helm"])

    def test_admitted_applicationset_matches_managed_template(self):
        expected = mod.rendered(mod.load_registry())
        self.assertEqual(mod.GENERATED.read_text(), expected)
        expected_document = json.loads(expected)
        values = values_from(expected_document)
        self.assertEqual(values["controller"]["type"], "deployment")
        self.assertEqual(values["command"], ["/bin/sh", "-c"])
        self.assertEqual(values["args"], [
            "set -eu\n/opt/hermes/docker/entrypoint-dispatch.sh gateway run &\nchild=$!\ntrap 'kill -TERM \"$child\" 2>/dev/null || true' TERM INT\nwait \"$child\""
        ])
        self.assertFalse(values["bootstrap"]["enabled"])
        self.assertFalse(values["bootstrap"]["overwrite"])
        self.assertFalse(values["tests"]["enabled"])
        self.assertFalse(values["dashboard"]["enabled"])
        self.assertEqual(values["persistence"]["existingClaim"], "hermes-data")
        self.assertEqual(values["persistence"]["subPath"], "hermes-home")
        self.assertEqual(values["persistence"]["mountPath"], "/opt/data/hermes-home")
        self.assertEqual(values["podSecurityContext"]["runAsUser"], 10000)
        self.assertEqual(values["podSecurityContext"]["runAsGroup"], 10000)
        self.assertEqual(values["podSecurityContext"]["fsGroup"], 10000)
        self.assertEqual(values["securityContext"]["runAsUser"], 10000)
        self.assertTrue(values["securityContext"]["readOnlyRootFilesystem"])
        self.assertEqual({e["name"]: e["value"] for e in values["extraEnv"]}, {
            "HOME": "/opt/data/hermes-home/home",
            "HERMES_MANAGED_DIR": "/etc/hermes",
            "SEARXNG_URL": "http://keda-add-ons-http-interceptor-proxy.keda.svc.cluster.local:8080",
            "NTFY_SERVER_URL": "https://ntfy.smadja.dev",
            "NTFY_PUBLISH_TOPIC": "hermes-t-6e91c2a8",
            "NTFY_HOME_CHANNEL": "hermes-t-6e91c2a8"})
        self.assertEqual(values["extraVolumeMounts"], [{
            "name": "hermes-managed-config", "mountPath": "/etc/hermes", "readOnly": True}])
        self.assertEqual(values["podAnnotations"]["backup.velero.io/backup-volumes"], "data")
        self.assertEqual(values["podAnnotations"]["secret.reloader.stakater.com/reload"],
                         "hermes-notifications")
        self.assertIn("checksum/hermes-managed-config", values["podAnnotations"])
        self.assertIn("checksum/hermes-home-migration", values["podAnnotations"])
        self.assertEqual([container["name"] for container in values["extraInitContainers"]],
                         ["migrate-hermes-home"])
        migration = values["extraInitContainers"][0]
        self.assertEqual(migration["command"], [
            "/opt/hermes/.venv/bin/python", "/hermes-migration/migrate_home.py"])
        self.assertEqual(migration["env"], [{"name": "HERMES_DATA_DIR", "value": "/pvc"}])
        self.assertEqual(migration["volumeMounts"], [
            {"name": "data", "mountPath": "/pvc"},
            {"name": "hermes-home-migration", "mountPath": "/hermes-migration", "readOnly": True}])
        self.assertEqual(values["service"]["ports"], [{
            "name": "webapp", "port": 9119, "targetPort": 9119, "protocol": "TCP"}])
        self.assertEqual(values["probes"]["readiness"], {
            "httpGet": {"path": "/api/status", "port": "webapp", "scheme": "HTTP"},
            "periodSeconds": 10,
            "timeoutSeconds": 3, "failureThreshold": 3})
        managed_config = resource_from(values, "ConfigMap", "hermes-managed-config")
        self.assertEqual(values["podAnnotations"]["checksum/hermes-managed-config"],
                         "{{ .managedConfigChecksum }}")
        for element in expected_document["spec"]["generators"][0]["list"]["elements"]:
            rendered_data = {
                key: value.replace("{{ .id }}", element["id"])
                for key, value in managed_config["data"].items()
            }
            self.assertEqual(element["managedConfigChecksum"], mod.configmap_checksum(rendered_data))
        migration_config = resource_from(values, "ConfigMap", "hermes-home-migration")
        self.assertEqual(values["podAnnotations"]["checksum/hermes-home-migration"],
                         mod.configmap_checksum(migration_config["data"]))

    def test_config_contract_uses_managed_overlay_and_native_webapp(self):
        document = json.loads(mod.TEMPLATE.read_text())
        values = values_from(document)
        config = yaml.safe_load(managed_config_from(values))
        self.assertEqual(config["model"]["default"], "personal/default")
        self.assertEqual(config["model"]["provider"], "custom")
        self.assertEqual(config["model"]["base_url"], "http://agentgateway.agentgateway.svc.cluster.local:4000/v1")
        self.assertEqual(config["model"]["key_env"], "OPENAI_API_KEY")
        self.assertEqual(config["model"]["api_mode"], "chat_completions")
        self.assertEqual(config["fallback_providers"], [])
        self.assertEqual(config["dashboard"]["oauth"]["self_hosted"]["issuer"],
                         "https://auth.smadja.dev/application/o/hermes-{{ .id }}/")
        self.assertEqual(config["dashboard"]["trusted_proxies"], ["10.244.0.34/32"])
        self.assertEqual(config["mcp_servers"]["home_assistant"], {
            "url": "https://mcp.smadja.dev/paul-hermes/mcp",
            "auth": "oauth", "oauth": {"client_id": "mcp-paul-hermes"},
            "timeout": 60, "connect_timeout": 30})
        self.assertEqual(config["web"]["backend"], "searxng")
        self.assertFalse(config["web"]["keyless_fallback"])
        self.assertFalse(config["web"]["keyless_rescue"])
        self.assertEqual(config["webapp"], {
            "enabled": True, "host": "0.0.0.0", "port": 9119,
            "public_url": "https://hermes-{{ .id }}.smadja.dev"})
        self.assertEqual(values["extraEnv"][1], {"name": "HERMES_MANAGED_DIR", "value": "/etc/hermes"})

    def test_personal_model_secret_and_alias_are_tenant_scoped(self):
        document = json.loads(mod.TEMPLATE.read_text())
        values = values_from(document)
        self.assertFalse(values["externalSecret"]["enabled"])
        self.assertEqual(values["extraEnvFrom"], [
            {"secretRef": {"name": "hermes-runtime"}},
            {"secretRef": {"name": "hermes-notifications"}}])
        secret = resource_from(values, "ExternalSecret", "hermes")
        self.assertEqual(secret["spec"]["target"]["name"], "hermes-runtime")
        self.assertEqual(secret["spec"]["secretStoreRef"]["name"], "k8s-agentgateway")
        self.assertEqual(secret["spec"]["data"][0]["secretKey"], "OPENAI_API_KEY")
        self.assertEqual(secret["spec"]["data"][0]["remoteRef"], {
            "key": "{{ .agentgatewaySecretName }}", "property": "{{ .agentgatewaySecretProperty }}"})
        self.assertEqual(values["config"], {})
        self.assertNotIn("OPENAI_BASE_URL", values)
        self.assertFalse(values["bootstrap"]["enabled"])
        self.assertFalse(values["bootstrap"]["overwrite"])
        self.assertFalse(values["tests"]["enabled"])
        self.assertEqual(values["extraEnvFrom"], [
            {"secretRef": {"name": "hermes-runtime"}},
            {"secretRef": {"name": "hermes-notifications"}}])
        notifications = resource_from(values, "ExternalSecret", "hermes-notifications")
        self.assertEqual(notifications["spec"]["target"]["name"], "hermes-notifications")
        self.assertEqual(notifications["spec"]["data"][0]["remoteRef"]["key"],
                         "APP_HERMES_PERSONAL_T_6E91C2A8_NTFY_PASSWORD")
        self.assertEqual(notifications["spec"]["target"]["template"]["data"]["NTFY_TOKEN"],
                         r'hermes-t-6e91c2a8-publisher:{{ `{{ "{{ .publisher_password }}" }}` }}')
        cilium = resource_from(values, "CiliumNetworkPolicy", "hermes-personal")
        self.assertEqual(cilium["spec"]["ingress"][0]["toPorts"][0]["ports"][0]["port"], "9119")
        egress = cilium["spec"]["egress"]
        self.assertFalse(any(
            any(endpoint.get("matchLabels", {}).get("k8s:io.kubernetes.pod.namespace") == "mcp-gateway"
                for endpoint in rule.get("toEndpoints", []))
            for rule in egress), "Hermes must reach MCP only through the authenticated Gateway route")
        self.assertFalse(any(
            dns.get("matchName") == "mcp-gateway.mcp-gateway.svc.cluster.local"
            for rule in egress for target in rule.get("toPorts", [])
            for dns in target.get("rules", {}).get("dns", [])),
            "the direct MCP Service DNS path must remain unavailable")
        for hostname in ("mcp.smadja.dev", "ntfy.smadja.dev"):
            self.assertTrue(any(
                {"matchName": hostname} in rule.get("toFQDNs", [])
                and any(port.get("port") == "443" for target in rule.get("toPorts", [])
                        for port in target.get("ports", []))
                for rule in egress))
        self.assertTrue(any(
            any(endpoint.get("matchLabels", {}).get("k8s:io.kubernetes.pod.namespace") == "keda"
                for endpoint in rule.get("toEndpoints", []))
            and any(http.get("host") ==
                    "^keda-add-ons-http-interceptor-proxy\\.keda\\.svc\\.cluster\\.local(?::8080)?$"
                    for target in rule.get("toPorts", [])
                    for http in target.get("rules", {}).get("http", []))
            for rule in egress))
        self.assertTrue(any(
            any(target.get("rules", {}).get("dns") == [
                    {"matchName": "auth.smadja.dev"},
                    {"matchName": "agentgateway.agentgateway.svc.cluster.local"},
                    {"matchName": "keda-add-ons-http-interceptor-proxy.keda.svc.cluster.local"},
                    {"matchName": "mcp.smadja.dev"},
                    {"matchName": "ntfy.smadja.dev"},
                ]
                for target in rule.get("toPorts", []))
            for rule in egress))
        route = resource_from(values, "HTTPRoute", "hermes")
        self.assertEqual(route["spec"]["rules"][0]["backendRefs"][0]["port"], 9119)
        document = json.loads(mod.TEMPLATE.read_text())
        # Sans cette garde, retirer le tenant ou l'ApplicationSet supprime le PVC hermes-data (PLT-776).
        self.assertIs(document["spec"]["syncPolicy"]["preserveResourcesOnDeletion"], True)
        self.assertNotIn("finalizers", document["spec"]["template"]["metadata"])
        namespace_labels = document["spec"]["template"]["spec"]["syncPolicy"]["managedNamespaceMetadata"]["labels"]
        self.assertEqual(namespace_labels["smadja.dev/hermes-personal"], "true")
        root = mod.ROOT.parents[2]
        clusterwide = yaml.safe_load((root / "k8s/infrastructure/network/policies/clusterwide/allow-cluster-essentials.yaml").read_text())
        selectors = clusterwide["spec"]["endpointSelector"]["matchExpressions"]
        self.assertTrue(any(
            item.get("key") == "k8s:io.cilium.k8s.namespace.labels.smadja.dev/hermes-personal"
            and item.get("operator") == "NotIn" and item.get("values") == ["true"]
            for item in selectors))

    def test_ntfy_publisher_is_tenant_scoped_and_write_only(self):
        """Use Hermes's standalone sender so its read/write adapter is never enabled."""
        root = mod.ROOT.parents[2]
        external_secret = yaml.safe_load((root / "k8s/applications/catalog/ntfy/externalsecret.yaml").read_text())
        self.assertEqual(external_secret["spec"]["target"]["name"], "ntfy-runtime")
        remote_keys = {item["remoteRef"]["key"] for item in external_secret["spec"]["data"]}
        self.assertIn("APP_NTFY_ADMIN_PASSWORD", remote_keys)
        self.assertIn("APP_HERMES_PERSONAL_T_6E91C2A8_NTFY_PASSWORD", remote_keys)
        app_docs = list(yaml.safe_load_all((root / "k8s/applications/catalog/ntfy/app.yaml").read_text()))
        deployment = next(doc for doc in app_docs if doc and doc.get("kind") == "Deployment")
        init_script = deployment["spec"]["template"]["spec"]["initContainers"][0]["args"][0]
        self.assertIn("ntfy user add --role=user --ignore-exists hermes-t-6e91c2a8-publisher", init_script)
        self.assertIn("ntfy access hermes-t-6e91c2a8-publisher hermes-t-6e91c2a8 write", init_script)
        self.assertNotIn("read-write", init_script)
        env = {item["name"]: item.get("value") for item in values_from(json.loads(mod.TEMPLATE.read_text()))["extraEnv"]}
        self.assertNotIn("NTFY_TOPIC", env, "do not start Hermes's inbound ntfy subscriber")
        self.assertEqual(env["NTFY_PUBLISH_TOPIC"], "hermes-t-6e91c2a8")
        self.assertEqual(env["NTFY_HOME_CHANNEL"], "hermes-t-6e91c2a8")
        self.assertIn("secret.reloader.stakater.com/reload", deployment["spec"]["template"]["metadata"]["annotations"])
        self.assertEqual(next(doc for doc in app_docs if doc and doc.get("kind") == "PersistentVolumeClaim")["metadata"]["name"], "ntfy-data")

    def test_mcp_oauth_callback_and_searxng_deadline_contract(self):
        root = mod.ROOT.parents[2]
        blueprint = (root / "k8s/infrastructure/auth/authentik/extra/blueprints/apps-mcp-gateway.yaml").read_text()
        self.assertIn('url: "http://127.0.0.1:8457/callback", matching_mode: strict', blueprint)
        self.assertIn('url: "https://hermes-t-6e91c2a8.smadja.dev/api/mcp/oauth/callback/home_assistant", matching_mode: strict', blueprint)
        mcp_policy = yaml.safe_load((root / "k8s/applications/platform/mcp-gateway/network-policy.yaml").read_text())
        mcp_ingress = mcp_policy["spec"]["ingress"]
        self.assertTrue(any(
            rule.get("fromEntities") == ["ingress"]
            and any(port.get("port") == "3000" for target in rule.get("toPorts", [])
                    for port in target.get("ports", []))
            for rule in mcp_ingress), "MCP Service remains reachable through the ingress Gateway identity")
        route = yaml.safe_load((root / "k8s/applications/platform/mcp-gateway/http-route.yaml").read_text())
        self.assertIn("mcp.smadja.dev", route["spec"]["hostnames"])
        self.assertTrue(any(
            backend.get("name") == "mcp-gateway" and backend.get("port") == 3000
            for rule in route["spec"]["rules"] for backend in rule.get("backendRefs", [])))
        mcp_config = yaml.safe_load((root / "k8s/applications/platform/mcp-gateway/config.yaml").read_text())
        hermes_route = next(
            item for item in mcp_config["binds"][0]["listeners"][0]["routes"]
            if item["name"] == "paul-hermes")
        auth = hermes_route["policies"]["mcpAuthentication"]
        self.assertEqual(auth["mode"], "strict")
        self.assertEqual(auth["clientId"], "mcp-paul-hermes")
        self.assertEqual(auth["audiences"], ["mcp-paul-hermes"])
        self.assertEqual(auth["resourceMetadata"]["scopesSupported"], ["openid", "offline_access"])
        searx_docs = list(yaml.safe_load_all((root / "k8s/applications/catalog/searxng/interceptorroute.yaml").read_text()))
        interceptor = next(doc for doc in searx_docs if doc and doc.get("kind") == "InterceptorRoute")
        self.assertEqual(interceptor["spec"]["timeouts"]["readiness"], "120s")
        self.assertEqual(interceptor["spec"]["timeouts"]["responseHeader"], "60s")
        scaler = next(doc for doc in searx_docs if doc and doc.get("kind") == "ScaledObject")
        self.assertEqual(scaler["spec"]["minReplicaCount"], 1)

    def test_rendered_checksums_change_with_managed_config_and_migration(self):
        first = json.loads(mod.rendered(mod.load_registry()))
        v1 = values_from(first)
        first_elements = first["spec"]["generators"][0]["list"]["elements"]
        original = mod.MIGRATION_SCRIPT.read_text()
        original_template = mod.TEMPLATE.read_text()
        try:
            mod.MIGRATION_SCRIPT.write_text(original + "\n# test-only checksum change\n")
            template = json.loads(original_template)
            config = resource_from(values_from(template), "ConfigMap", "hermes-managed-config")
            config["data"]["config.yaml"] += "\nagent:\n  max_turns: 46\n"
            mod.TEMPLATE.write_text(json.dumps(template, ensure_ascii=False, indent=2) + "\n")
            second = json.loads(mod.rendered(mod.load_registry()))
        finally:
            mod.MIGRATION_SCRIPT.write_text(original)
            mod.TEMPLATE.write_text(original_template)
        v2 = values_from(second)
        checksums1 = {k: v for k, v in v1["podAnnotations"].items() if k.startswith("checksum/")}
        checksums2 = {k: v for k, v in v2["podAnnotations"].items() if k.startswith("checksum/")}
        self.assertNotEqual(checksums1["checksum/hermes-home-migration"],
                            checksums2["checksum/hermes-home-migration"])
        self.assertEqual(checksums1["checksum/hermes-managed-config"],
                         checksums2["checksum/hermes-managed-config"])
        second_elements = second["spec"]["generators"][0]["list"]["elements"]
        self.assertNotEqual(first_elements[0]["managedConfigChecksum"],
                            second_elements[0]["managedConfigChecksum"])

    def test_registry_rejects_bad_ids_and_personal_fields(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "tenants.json"
            with patch.object(mod, "REGISTRY", path):
                for rows in ([{"id": "alice@example.com"}],
                             [{"id": "t-a1234", "dailyTokenBudget": 5000000, "email": "private"}],
                             [{"id": "t-a1234", "dailyTokenBudget": True}],
                             [{"id": "t-a1234", "dailyTokenBudget": 0}],
                             [{"id": "t-a1234", "dailyTokenBudget": 1000000001}]):
                    path.write_text(json.dumps(rows))
                    with self.assertRaises(ValueError):
                        mod.load_registry()

    def test_renderer_rejects_unvalidated_registry_rows(self):
        with self.assertRaises(ValueError):
            mod.rendered([{"id": "t-a1234", "dailyTokenBudget": 5000000, "email": "private"}])

    def test_tenant_secret_names_are_distinct(self):
        rows = [{"id": "t-6e91c2a8", "dailyTokenBudget": 5000000},
                {"id": "t-b1234", "dailyTokenBudget": 5000000}]
        doc = json.loads(mod.rendered(rows))
        elements = doc["spec"]["generators"][0]["list"]["elements"]
        generated = {row["id"]: (row["agentgatewaySecretName"], row["agentgatewaySecretProperty"])
                     for row in elements}
        self.assertEqual(generated["t-6e91c2a8"],
                         ("llm-hermes-t-6e91c2a8", "HERMES_PERSONAL_T6E91C2A8_AGENTGATEWAY_KEY"))
        self.assertEqual(generated["t-b1234"],
                         ("llm-hermes-t-b1234", "HERMES_PERSONAL_TB1234_AGENTGATEWAY_KEY"))
        self.assertEqual(len(set(generated.values())), len(rows))


class HomeMigrationTest(unittest.TestCase):
    def run_migration(self, root):
        return subprocess.run(
            ["python3", "-c", mod.MIGRATION_SCRIPT.read_text()],
            env={**os.environ, "HERMES_DATA_DIR": str(root)}, capture_output=True, text=True)

    def test_empty_pvc_with_chart_created_home_and_existing_data(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            target = root / "hermes-home"
            target.mkdir(mode=0o700)  # upstream prepare-hermes-home init creates it
            (root / "config.yaml").write_text("model: user-choice\n")
            (root / "sessions").mkdir()
            (root / "sessions" / "state.jsonl").write_text("session\n")
            result = self.run_migration(root)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual((target / "config.yaml").read_text(), "model: user-choice\n")
            self.assertEqual((target / "sessions" / "state.jsonl").read_text(), "session\n")
            self.assertEqual((target / ".hermes-home-migration-complete").read_text(), "v2\n")
            self.assertEqual((target / "home").stat().st_mode & 0o777, 0o700)
            self.assertTrue((root / "config.yaml").exists())
            self.assertEqual(self.run_migration(root).returncode, 0)

    def test_migration_refuses_nonempty_unmarked_destination_without_touching_data(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            target = root / "hermes-home"
            target.mkdir()
            sentinel = target / "user-data"
            sentinel.write_text("preserve")
            result = self.run_migration(root)
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(sentinel.read_text(), "preserve")
            self.assertFalse((root / ".hermes-home-migration").exists())

    def test_migration_refuses_unmarked_stage_without_deleting_data(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            target = root / "hermes-home"
            target.mkdir()
            stage = root / ".hermes-home-migration"
            stage.mkdir()
            sentinel = stage / "user-data"
            sentinel.write_text("preserve")
            result = self.run_migration(root)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("unmarked Hermes migration stage", result.stderr)
            self.assertEqual(sentinel.read_text(), "preserve")

    def test_migration_refuses_marked_stage_with_data_not_from_source(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            target = root / "hermes-home"
            target.mkdir()
            (root / "config.yaml").write_text("source config\n")
            stage = root / ".hermes-home-migration"
            stage.mkdir(mode=0o700)
            (stage / ".hermes-home-migration-in-progress").write_text("v1\n")
            sentinel = stage / "unexpected-user-data"
            sentinel.write_text("preserve")
            result = self.run_migration(root)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("absent from source", result.stderr)
            self.assertEqual(sentinel.read_text(), "preserve")

    def test_migration_preserves_marked_stage_when_source_sqlite_is_invalid(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "hermes-home").mkdir()
            (root / "state.db").write_bytes(b"SQLite format 3\x00broken")
            stage = root / ".hermes-home-migration"
            stage.mkdir(mode=0o700)
            (stage / ".hermes-home-migration-in-progress").write_text("v1\n")
            sentinel = stage / "state.db"
            sentinel.write_bytes(b"SQLite format 3\x00partial")
            result = self.run_migration(root)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("SQLite integrity check failed", result.stderr)
            self.assertEqual(sentinel.read_bytes(), b"SQLite format 3\x00partial")

    def test_migration_refuses_to_overwrite_reserved_source_marker_data(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "hermes-home").mkdir()
            marker_data = root / ".hermes-home-migration-complete"
            marker_data.write_text("user data\n")
            result = self.run_migration(root)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("reserved migration marker", result.stderr)
            self.assertEqual(marker_data.read_text(), "user data\n")

    def test_invalid_destination_fails_before_deleting_valid_marked_stage(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            target = root / "hermes-home"
            target.mkdir()
            (target / "user-data").write_text("preserve destination")
            stage = root / ".hermes-home-migration"
            stage.mkdir(mode=0o700)
            (stage / ".hermes-home-migration-in-progress").write_text("v1\n")
            staged = stage / "partial-copy"
            staged.write_text("preserve stage")
            result = self.run_migration(root)
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual((target / "user-data").read_text(), "preserve destination")
            self.assertEqual(staged.read_text(), "preserve stage")

    def test_migration_rejects_wrong_marker_and_symlinked_destination(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            target = root / "hermes-home"
            target.mkdir()
            (target / ".hermes-home-migration-complete").write_text("v1\n")
            result = self.run_migration(root)
            self.assertNotEqual(result.returncode, 0)
            shutil.rmtree(target)
            target.symlink_to(root)
            result = self.run_migration(root)
            self.assertNotEqual(result.returncode, 0)
            self.assertTrue(target.is_symlink())

    def test_copy_interruption_is_retried_from_preserved_source(self):
        migrate = runpy.run_path(str(mod.MIGRATION_SCRIPT))["migrate"]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            target = root / "hermes-home"
            target.mkdir()
            (root / "config.yaml").write_text("model: retained\n")
            (root / "SOUL.md").write_text("second copy item\n")
            connection = sqlite3.connect(root / "state.db")
            connection.execute("CREATE TABLE retained (value TEXT)")
            connection.execute("INSERT INTO retained VALUES ('source intact')")
            connection.commit()
            connection.close()
            source_before = {name: (root / name).read_bytes()
                             for name in ("config.yaml", "SOUL.md", "state.db")}
            original_copy2 = shutil.copy2
            copies = 0

            def interrupted_copy(*args, **kwargs):
                nonlocal copies
                copies += 1
                if copies == 2:
                    source_path, target_path = Path(args[0]), Path(args[1])
                    with source_path.open("rb") as source_stream, target_path.open("wb") as target_stream:
                        target_stream.write(source_stream.read(5))
                    raise OSError("simulated interrupted copy")
                return original_copy2(*args, **kwargs)

            with patch.dict(os.environ, {"HERMES_DATA_DIR": str(root)}):
                with patch("shutil.copy2", side_effect=interrupted_copy):
                    with self.assertRaisesRegex(OSError, "simulated interrupted copy"):
                        migrate()
                self.assertTrue((root / ".hermes-home-migration").is_dir())
                self.assertEqual(
                    (root / ".hermes-home-migration" / ".hermes-home-migration-in-progress").read_text(),
                    "v1\n")
                partial_name = sorted(source_before)[1]
                self.assertEqual((root / ".hermes-home-migration" / partial_name).read_bytes(),
                                 source_before[partial_name][:5])
                self.assertFalse((target / ".hermes-home-migration-complete").exists())
                self.assertEqual(list(target.iterdir()), [])
                self.assertEqual({name: (root / name).read_bytes() for name in source_before}, source_before)
                self.assertEqual(self.run_migration(root).returncode, 0)
                self.assertEqual((target / "config.yaml").read_text(), "model: retained\n")
                self.assertEqual((target / "SOUL.md").read_text(), "second copy item\n")
                connection = sqlite3.connect(target / "state.db")
                self.assertEqual(connection.execute("SELECT value FROM retained").fetchone()[0], "source intact")
                connection.close()
                self.assertEqual({name: (root / name).read_bytes() for name in source_before}, source_before)
                self.assertFalse((root / ".hermes-home-migration").exists())

    def test_source_change_after_interrupted_copy_never_promotes_stale_stage(self):
        migrate = runpy.run_path(str(mod.MIGRATION_SCRIPT))["migrate"]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            target = root / "hermes-home"
            target.mkdir()
            source_data = root / "SOUL.md"
            source_data.write_text("old source\n")
            (root / "config.yaml").write_text("another source file\n")
            copies = 0
            original_copy2 = shutil.copy2

            def interrupted_copy(*args, **kwargs):
                nonlocal copies
                copies += 1
                if copies == 2:
                    source_path, target_path = Path(args[0]), Path(args[1])
                    with source_path.open("rb") as source_stream, target_path.open("wb") as target_stream:
                        target_stream.write(source_stream.read(5))
                    raise OSError("simulated interruption")
                return original_copy2(*args, **kwargs)

            with patch.dict(os.environ, {"HERMES_DATA_DIR": str(root)}):
                with patch("shutil.copy2", side_effect=interrupted_copy):
                    with self.assertRaisesRegex(OSError, "simulated interruption"):
                        migrate()
                staged_data = root / ".hermes-home-migration" / "SOUL.md"
                self.assertEqual(staged_data.read_text(), "old source\n")
                source_data.write_text("new source\n")
                result = self.run_migration(root)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("changed file in Hermes migration stage", result.stderr)
            self.assertEqual(source_data.read_text(), "new source\n")
            self.assertEqual(staged_data.read_text(), "old source\n")
            self.assertEqual(list(target.iterdir()), [])

    def test_generated_home_survives_interruption_before_completion_marker(self):
        migrate = runpy.run_path(str(mod.MIGRATION_SCRIPT))["migrate"]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            target = root / "hermes-home"
            target.mkdir()
            (root / "config.yaml").write_text("source config\n")
            original_write_text = Path.write_text

            def interrupted_marker(path, data, *args, **kwargs):
                if path.name == ".hermes-home-migration-complete":
                    raise OSError("simulated completion marker interruption")
                return original_write_text(path, data, *args, **kwargs)

            with patch.dict(os.environ, {"HERMES_DATA_DIR": str(root)}):
                with patch.object(Path, "write_text", new=interrupted_marker):
                    with self.assertRaisesRegex(OSError, "completion marker interruption"):
                        migrate()
                stage = root / ".hermes-home-migration"
                self.assertTrue((stage / "home").is_dir())
                self.assertFalse((root / "home").exists())
                self.assertFalse((stage / ".hermes-home-migration-complete").exists())
                self.assertEqual((stage / "config.yaml").read_text(), "source config\n")
                self.assertEqual(self.run_migration(root).returncode, 0)
            self.assertEqual((target / "home").stat().st_mode & 0o777, 0o700)
            self.assertEqual((target / "config.yaml").read_text(), "source config\n")
            self.assertTrue((root / "config.yaml").exists())

    def test_completion_marker_and_atomic_rename_are_restart_safe(self):
        migrate = runpy.run_path(str(mod.MIGRATION_SCRIPT))["migrate"]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            target = root / "hermes-home"
            target.mkdir()
            (root / "config.yaml").write_text("source config\n")
            original_rename = os.rename

            def interrupted_rename(source, destination):
                if Path(source).name == ".hermes-home-migration":
                    raise OSError("simulated pre-rename interruption")
                return original_rename(source, destination)

            with patch.dict(os.environ, {"HERMES_DATA_DIR": str(root)}):
                with patch("os.rename", side_effect=interrupted_rename):
                    with self.assertRaisesRegex(OSError, "pre-rename interruption"):
                        migrate()
                stage = root / ".hermes-home-migration"
                self.assertEqual((stage / ".hermes-home-migration-complete").read_text(), "v2\n")
                self.assertTrue((stage / "home").is_dir())
                self.assertEqual(self.run_migration(root).returncode, 0)
            self.assertEqual((target / "config.yaml").read_text(), "source config\n")
            self.assertTrue((target / ".hermes-home-migration-complete").is_file())

    def test_restart_after_atomic_rename_cleans_progress_marker(self):
        migrate = runpy.run_path(str(mod.MIGRATION_SCRIPT))["migrate"]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            target = root / "hermes-home"
            target.mkdir()
            (root / "config.yaml").write_text("source config\n")
            original_unlink = Path.unlink

            def interrupted_unlink(path, *args, **kwargs):
                if path == target / ".hermes-home-migration-in-progress":
                    raise OSError("simulated post-rename interruption")
                return original_unlink(path, *args, **kwargs)

            with patch.dict(os.environ, {"HERMES_DATA_DIR": str(root)}):
                with patch.object(Path, "unlink", new=interrupted_unlink):
                    with self.assertRaisesRegex(OSError, "post-rename interruption"):
                        migrate()
                self.assertTrue((target / ".hermes-home-migration-in-progress").exists())
                self.assertEqual(self.run_migration(root).returncode, 0)
            self.assertFalse((target / ".hermes-home-migration-in-progress").exists())
            self.assertEqual((target / "config.yaml").read_text(), "source config\n")

    def test_migration_checks_sqlite_integrity(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            target = root / "hermes-home"
            target.mkdir()
            (root / "state.db").write_bytes(b"SQLite format 3\x00corrupt")
            result = self.run_migration(root)
            self.assertNotEqual(result.returncode, 0)
            self.assertTrue((root / "state.db").is_file())
            self.assertFalse((target / ".hermes-home-migration-complete").exists())

    def test_migration_preserves_safe_relative_symlink(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "hermes-home").mkdir()
            (root / "target").write_text("kept")
            (root / "alias").symlink_to("target")
            result = self.run_migration(root)
            self.assertEqual(result.returncode, 0, result.stderr)
            alias = root / "hermes-home" / "alias"
            self.assertTrue(alias.is_symlink())
            self.assertEqual(alias.read_text(), "kept")

    def test_migration_rejects_absolute_or_escaping_symlinks(self):
        for link_target in ("/etc/passwd", "../../outside"):
            with self.subTest(target=link_target), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                (root / "hermes-home").mkdir()
                (root / "unsafe").symlink_to(link_target)
                result = self.run_migration(root)
                self.assertNotEqual(result.returncode, 0)
                self.assertTrue((root / "unsafe").is_symlink())
                self.assertFalse((root / "hermes-home" / ".hermes-home-migration-complete").exists())


class BudgetCommandTest(unittest.TestCase):
    def test_budget_command_updates_registry_application_set_and_gateway(self):
        tenant = {"id": "t-6e91c2a8", "dailyTokenBudget": 5000000}
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            registry, generated, gateway = root / "tenants.json", root / "applicationset.json", root / "resources.yaml"
            registry.write_text(json.dumps([tenant]))
            generated.write_text(mod.rendered([tenant]))
            gateway.write_text(mod.AGENTGATEWAY_CONFIG.read_text())
            with patch.object(mod, "REGISTRY", registry), patch.object(mod, "GENERATED", generated), \
                    patch.object(mod, "AGENTGATEWAY_CONFIG", gateway), \
                    patch("sys.argv", ["manage_tenants.py", "budget", tenant["id"], "7000000"]):
                mod.main()
            self.assertEqual(json.loads(registry.read_text())[0]["dailyTokenBudget"], 7000000)
            self.assertIn('"dailyTokenBudget": 7000000', generated.read_text())
            # Seul le budget de ce locataire change : un autre agent peut avoir le même montant.
            head, name, tail = mod.AGENTGATEWAY_CONFIG.read_text().partition(
                f"name: hermes-personal-{tenant['id']}-daily-tokens")
            self.assertIn("amount: 5000000", tail)
            self.assertEqual(gateway.read_text(),
                             head + name + tail.replace("amount: 5000000", "amount: 7000000", 1))


if __name__ == "__main__":
    unittest.main()
