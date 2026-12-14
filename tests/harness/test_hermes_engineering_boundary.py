#!/usr/bin/env python3
"""Offline boundary assertions for PLT-746; no credentials or runtime access."""
import json
from pathlib import Path
import unittest

import yaml

ROOT = Path(__file__).resolve().parents[2]


class BlueprintLoader(yaml.SafeLoader):
    pass


BlueprintLoader.add_multi_constructor("!", lambda loader, suffix, node:
    loader.construct_sequence(node) if isinstance(node, yaml.SequenceNode)
    else loader.construct_scalar(node))


class EngineeringBoundaryTest(unittest.TestCase):
    def test_owner_only_oidc(self):
        path = ROOT / "k8s/infrastructure/auth/authentik/extra/blueprints/apps-hermes-engineering.yaml"
        entries = yaml.load(path.read_text(), Loader=BlueprintLoader)["entries"]
        providers = [e for e in entries if e["model"].endswith("oauth2provider")]
        self.assertEqual(len(providers), 1)
        attrs = providers[0]["attrs"]
        self.assertEqual(attrs["client_id"], "hermes-engineering")
        self.assertEqual(attrs["client_type"], "public")
        self.assertEqual(attrs["redirect_uris"], [{"url":
            "https://hermes-engineering.smadja.dev/auth/callback", "matching_mode": "strict"}])
        bindings = [e["identifiers"] for e in entries if e["model"].endswith("policybinding")]
        self.assertEqual(bindings, [{"target": "hermes_engineering_application",
                                    "group": "hermes_engineering_owner_group"}])
        self.assertNotIn("authentik-admins", path.read_text())

    def test_projects_disjoint_and_no_admission(self):
        root = ROOT / "k8s/bootstrap/argocd-root"
        personal = json.loads((root / "hermes-tenants-project.yaml").read_text())
        self.assertEqual([x["namespace"] for x in personal["spec"]["destinations"]], ["hermes-t-*"])
        project = yaml.safe_load((root / "hermes-engineering-project.yaml").read_text())
        self.assertEqual([x["namespace"] for x in project["spec"]["destinations"]], ["hermes-engineering"])
        self.assertTrue(all(x["kind"] not in ("Role", "RoleBinding", "ClusterRole", "*")
                            for x in project["spec"]["namespaceResourceWhitelist"]))
        resources = yaml.safe_load((root / "kustomization.yaml").read_text())["resources"]
        self.assertIn("hermes-engineering-project.yaml", resources)
        # Admitted privately: manual sync, no prune, no automated policy, no route.
        self.assertIn("hermes-engineering-application.yaml", resources)
        app = json.loads((root / "hermes-engineering-application.yaml").read_text())
        self.assertNotIn("automated", app["spec"].get("syncPolicy", {}))
        self.assertEqual(app["metadata"]["annotations"]["argocd.argoproj.io/sync-options"], "Prune=false")
        self.assertEqual(app["spec"]["project"], "hermes-engineering")
        values = app["spec"]["source"]["helm"]["valuesObject"]
        self.assertFalse(any(values.get(k) for k in ("ingress", "httpRoute", "route")))

    def test_no_inherited_clusterwide_lan(self):
        path = ROOT / "k8s/infrastructure/network/policies/clusterwide/allow-cluster-essentials.yaml"
        policy = yaml.safe_load(path.read_text())
        rules = policy["spec"]["endpointSelector"]["matchExpressions"]
        self.assertTrue(any(r["key"] == "k8s:io.kubernetes.pod.namespace"
                            and r["operator"] == "NotIn"
                            and "hermes-engineering" in r["values"] for r in rules))


if __name__ == "__main__":
    unittest.main()
