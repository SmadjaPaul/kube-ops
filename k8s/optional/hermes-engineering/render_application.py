#!/usr/bin/env python3
"""Render the dedicated, initially manually synced Argo Application.

Never applies resources, accesses a cluster or reads credentials.
"""
import argparse
import hashlib
import json
from pathlib import Path

HERE = Path(__file__).resolve().parent
DEST = HERE.parents[1] / "bootstrap/argocd-root/hermes-engineering-application.yaml"


def render():
    values = json.loads((HERE / "values.json").read_text())
    cm = next(r for r in values["extraResources"]
              if r["kind"] == "ConfigMap" and r["metadata"]["name"] == "hermes-managed-config")
    values["podAnnotations"]["checksum/hermes-managed-config"] = hashlib.sha256(
        cm["data"]["config.yaml"].encode()).hexdigest()
    return {
        "apiVersion": "argoproj.io/v1alpha1", "kind": "Application",
        "metadata": {"name": "hermes-engineering", "namespace": "argocd",
                     "annotations": {"argocd.argoproj.io/sync-options": "Prune=false"}},
        "spec": {
            "project": "hermes-engineering",
            "source": {"repoURL": "https://jyje.github.io/hermes-agent-helm",
                       "chart": "hermes-agent", "targetRevision": "1.31.0",
                       "helm": {"releaseName": "hermes", "valuesObject": values,
                                "skipCrds": True}},
            "destination": {"server": "https://kubernetes.default.svc",
                            "namespace": "hermes-engineering"},
            "syncPolicy": {
                "syncOptions": ["CreateNamespace=true", "ServerSideApply=true", "PruneLast=true"],
                "managedNamespaceMetadata": {"labels": {
                    "pod-security.kubernetes.io/enforce": "restricted",
                    "pod-security.kubernetes.io/audit": "restricted",
                    "pod-security.kubernetes.io/warn": "restricted",
                    "app.kubernetes.io/part-of": "engineering-platform",
                    "smadja.dev/hermes-engineering": "true"}}
            }
        }
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    doc = render()
    if args.check:
        if not DEST.is_file() or json.loads(DEST.read_text()) != doc:
            parser.error("generated application missing or stale")
        print("HERMES_ENGINEERING_APPLICATION=PASS")
    else:
        print(json.dumps(doc, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()
