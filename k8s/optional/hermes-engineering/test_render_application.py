"""Offline render contract, independent of Helm and Kubernetes."""
import hashlib
import json
import unittest

from render_application import DEST, render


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


if __name__ == "__main__":
    unittest.main()
