"""Offline render contract, independent of Helm and Kubernetes."""
import hashlib
import json
import unittest

from render_application import DEST, HERE, render, suivi_prompt


class EngineeringApplicationTest(unittest.TestCase):
    def test_checked_in_application_matches_renderer(self):
        self.assertEqual(json.loads(DEST.read_text(encoding="utf-8")), render())

    def test_manual_sync_only(self):
        app = render()
        self.assertEqual(app["spec"]["project"], "hermes-engineering")
        self.assertEqual(app["spec"]["destination"]["namespace"], "hermes-engineering")
        self.assertNotIn("automated", app["spec"]["syncPolicy"])
        self.assertNotIn("finalizers", app["metadata"])
        labels = app["spec"]["syncPolicy"]["managedNamespaceMetadata"]["labels"]
        self.assertEqual(labels["pod-security.kubernetes.io/enforce"], "restricted")

    def test_config_reload_and_pvc_retention(self):
        v = render()["spec"]["source"]["helm"]["valuesObject"]
        config = next(r["data"]["config.yaml"] for r in v["extraResources"]
                      if r["kind"] == "ConfigMap")
        self.assertEqual(v["podAnnotations"]["checksum/hermes-managed-config"],
                         hashlib.sha256(config.encode()).hexdigest())
        pvc = next(r for r in v["extraResources"] if r["kind"] == "PersistentVolumeClaim")
        self.assertEqual(pvc["metadata"]["annotations"]["argocd.argoproj.io/sync-options"],
                         "Prune=false,Delete=false")
        routes = [r for r in v["extraResources"] if r["kind"] == "HTTPRoute"]
        self.assertEqual(len(routes), 1)
        spec = routes[0]["spec"]
        self.assertEqual(spec["parentRefs"], [{"name": "internal", "namespace": "gateway",
                                               "sectionName": "https-subdomains"}])
        self.assertEqual(spec["hostnames"], ["hermes-engineering.smadja.dev"])

    def test_factory_suivi_files_are_durable_and_derived_from_sources(self):
        """PLT-746 : les deux fichiers du job survivent à une recréation du PVC et ne dérivent pas."""
        v = render()["spec"]["source"]["helm"]["valuesObject"]
        cm = next(r for r in v["extraResources"]
                  if r["kind"] == "ConfigMap" and r["metadata"]["name"] == "hermes-factory-suivi")
        monitor = (HERE / "factory_monitor.py").read_text(encoding="utf-8")
        self.assertEqual(cm["data"], {"factory_monitor.py": monitor,
                                      "factory-suivi-prompt.txt": suivi_prompt()})
        doc = (HERE / "FACTORY-SUIVI.md").read_text(encoding="utf-8")
        self.assertIn(suivi_prompt().strip(), doc)
        self.assertTrue(suivi_prompt().startswith("Tu pilotes les livraisons"))
        self.assertEqual(v["podAnnotations"]["checksum/hermes-factory-suivi"],
                         hashlib.sha256(json.dumps(cm["data"], sort_keys=True).encode()).hexdigest())
        mounts = [m for m in v["extraVolumeMounts"] if m["name"] == "hermes-factory-suivi"]
        self.assertEqual({m["mountPath"]: m["subPath"] for m in mounts}, {
            "/opt/data/hermes-home/scripts/factory_monitor.py": "factory_monitor.py",
            "/opt/data/hermes-home/scripts/factory-suivi-prompt.txt": "factory-suivi-prompt.txt"})
        self.assertTrue(all(m["readOnly"] for m in mounts))
        volume = next(x for x in v["extraVolumes"] if x["name"] == "hermes-factory-suivi")
        self.assertEqual(volume["configMap"]["name"], "hermes-factory-suivi")

    def test_factory_suivi_adds_no_privilege(self):
        v = render()["spec"]["source"]["helm"]["valuesObject"]
        self.assertFalse(v["serviceAccount"]["automountServiceAccountToken"])
        kinds = sorted(r["kind"] for r in v["extraResources"])
        self.assertEqual(kinds, ["CiliumNetworkPolicy", "ConfigMap", "ConfigMap", "ExternalSecret",
                                 "HTTPRoute", "PersistentVolumeClaim"])


if __name__ == "__main__":
    unittest.main()
