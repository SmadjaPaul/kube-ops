#!/usr/bin/env python3
"""PLT-1088: contract of the one-off purge of the atelier-video restore copy, without a cluster.

The Job script runs against an in-memory API. Every request it sends must be granted by
rbac.yaml (the wrapper passes the rules as JSON), and no write may happen when any identity
check fails.
"""

import copy
import importlib.util
import io
import json
import os
import re
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "k8s/infrastructure/controllers/atelier-video-restore-purge/purge.py"
RULES = json.loads(Path(os.environ["PURGE_RBAC_JSON"]).read_text())

spec = importlib.util.spec_from_file_location("purge", SCRIPT)
purge = importlib.util.module_from_spec(spec)
spec.loader.exec_module(purge)
purge.POLL = 0
purge.DEADLINE = 0.05

PVC_DATA = purge.path("persistentvolumeclaims", purge.DATA_PVC)
POD_PATH = purge.path("pods", purge.POD)


def granted(method, url):
    verb = {"GET": "get", "DELETE": "delete", "PATCH": "patch"}[method]
    m = (re.fullmatch(r"/api/v1/namespaces/([^/]+)/([^/]+)/([^/]+)", url)
         or re.fullmatch(r"/apis/longhorn\.io/v1beta2/namespaces/([^/]+)/([^/]+)/([^/]+)", url))
    if m:
        ns, resource, name = m.groups()
        kind = "Role"
    else:
        resource, name = re.fullmatch(r"/api/v1/(persistentvolumes)/([^/]+)", url).groups()
        ns, kind = None, "ClusterRole"
    return any(r["kind"] == kind and r["ns"] == ns and resource in r["rule"]["resources"]
               and name in r["rule"]["resourceNames"] and verb in r["rule"]["verbs"] for r in RULES)


class Fake:
    """Objets par chemin ; provisioner simulé : PVC lié supprimé + PV en Delete => PV et volume partent."""

    def __init__(self):
        self.objects = {}
        self.writes = []
        self.requests = []
        self.fail = {}
        for resource, name, uid in purge.OBJECTS:
            obj = {"metadata": {"uid": uid, "labels": {"velero.io/restore-name": purge.RESTORE}}}
            if resource == "pods":
                obj["status"] = {"phase": "Succeeded"}
            if resource == "persistentvolumeclaims":
                obj["spec"] = {"volumeName": purge.PV} if name == purge.DATA_PVC else {}
            self.objects[purge.path(resource, name)] = obj
        self.objects[purge.PV_PATH] = {"spec": {
            "claimRef": {"namespace": purge.NS, "name": purge.DATA_PVC, "uid": purge.DATA_UID},
            "csi": {"driver": "driver.longhorn.io", "volumeHandle": purge.PV},
            "storageClassName": "longhorn-drill", "persistentVolumeReclaimPolicy": "Retain"}}
        self.objects[purge.VOLUME_PATH] = {"status": {"kubernetesStatus": {
            "namespace": purge.NS, "pvcName": purge.DATA_PVC, "pvName": purge.PV}}}

    def call(self, method, url, body=None):
        assert granted(method, url), f"hors RBAC : {method} {url}"
        assert "/namespaces/atelier-video/" not in url, url
        self.requests.append((method, url))
        if (method, url) in self.fail:
            raise purge.Stop(self.fail[(method, url)])
        obj = self.objects.get(url)
        if method == "GET" or obj is None:
            return copy.deepcopy(obj)
        self.writes.append((method, url))
        if method == "PATCH":
            for op in body:
                key = op["path"].split("/")[1:]
                node = obj
                for k in key[:-1]:
                    node = node[k]
                if op["op"] == "test" and node.get(key[-1]) != op["value"]:
                    raise purge.Stop("PATCH: HTTP 422")
                if op["op"] == "replace":
                    node[key[-1]] = op["value"]
            return copy.deepcopy(obj)
        assert body["preconditions"]["uid"] == obj["metadata"]["uid"]
        del self.objects[url]
        pv = self.objects.get(purge.PV_PATH)
        if url == PVC_DATA and pv and pv["spec"]["persistentVolumeReclaimPolicy"] == "Delete":
            del self.objects[purge.PV_PATH]
            self.objects.pop(purge.VOLUME_PATH, None)
        return {}


def run(fake):
    with tempfile.TemporaryDirectory() as tmp, redirect_stdout(io.StringIO()) as out:
        os.environ["TERMINATION_LOG"] = tmp + "/log"
        code = purge.main(fake)
        assert Path(tmp, "log").read_text() == out.getvalue().splitlines()[-1]
    return code, out.getvalue().splitlines()[-1]


class PurgeTest(unittest.TestCase):
    def test_success_then_rerun(self):
        fake = Fake()
        self.assertEqual(run(fake)[0], 0)
        self.assertEqual(fake.objects, {})
        self.assertEqual([u for _, u in fake.writes],
                         [purge.PV_PATH] + [purge.path(r, n) for r, n, _ in purge.OBJECTS])
        fake.writes.clear()
        self.assertEqual(run(fake)[0], 0)
        self.assertEqual(fake.writes, [])

    def test_identity_mismatch_writes_nothing(self):
        cases = {
            "autre claim": lambda o: o[purge.PV_PATH]["spec"]["claimRef"].update(namespace="atelier-video"),
            "autre uid de claim": lambda o: o[purge.PV_PATH]["spec"]["claimRef"].update(uid="x"),
            "autre volume": lambda o: o[purge.PV_PATH]["spec"]["csi"].update(volumeHandle="pvc-x"),
            "autre classe": lambda o: o[purge.PV_PATH]["spec"].update(storageClassName="longhorn-fast"),
            "PVC vers un autre PV": lambda o: o[PVC_DATA]["spec"].update(volumeName="pvc-x"),
            "PV absent, PVC présent": lambda o: o.pop(purge.PV_PATH),
            "PVC recréé": lambda o: o[PVC_DATA]["metadata"].update(uid="x"),
            "sans label": lambda o: o[PVC_DATA]["metadata"].update(labels=None),
            "pod actif": lambda o: o[POD_PATH]["status"].update(phase="Running"),
            "Longhorn ailleurs": lambda o: o[purge.VOLUME_PATH]["status"]["kubernetesStatus"].update(
                namespace="atelier-video"),
        }
        for name, change in cases.items():
            with self.subTest(name):
                fake = Fake()
                change(fake.objects)
                code, verdict = run(fake)
                self.assertEqual((code, fake.writes), (1, []))
                self.assertTrue(verdict.startswith("PURGE=NOT_PASS reason="), verdict)

    def test_failure_before_data_deletion_restores_retain(self):
        fake = Fake()
        fake.fail[("DELETE", POD_PATH)] = "HTTP 403"
        self.assertEqual(run(fake)[0], 1)
        self.assertEqual(fake.objects[purge.PV_PATH]["spec"]["persistentVolumeReclaimPolicy"], "Retain")
        self.assertIn(PVC_DATA, fake.objects)

    def test_failure_after_data_deletion_keeps_delete_and_is_resumable(self):
        fake = Fake()
        url = purge.path("configmaps", "atelier-video-modele-v2")
        fake.fail[("DELETE", url)] = "HTTP 500"
        self.assertEqual(run(fake)[0], 1)
        self.assertNotIn(purge.PV_PATH, fake.objects)
        fake.fail.clear()
        self.assertEqual(run(fake)[0], 0)
        self.assertEqual(fake.objects, {})

    def test_ambiguous_data_delete_keeps_delete(self):
        # L'appel expire alors que l'API a pris la suppression : remettre Retain laisserait un PV orphelin.
        fake = Fake()
        original = fake.call

        def call(method, url, body=None):
            if method == "DELETE" and url == PVC_DATA:
                fake.objects[url]["metadata"]["deletionTimestamp"] = "2026-12-25T00:00:00Z"
                raise purge.Stop("DELETE: TimeoutError")
            return original(method, url, body)

        fake.call = call
        self.assertEqual(run(fake)[0], 1)
        self.assertEqual(fake.objects[purge.PV_PATH]["spec"]["persistentVolumeReclaimPolicy"], "Delete")

    def test_unexpected_error_restores_retain_and_gives_a_verdict(self):
        fake = Fake()
        original = fake.call

        def call(method, url, body=None):
            if method == "DELETE" and url == POD_PATH:
                raise ValueError("contenu-a-ne-pas-recopier")
            return original(method, url, body)

        fake.call = call
        code, verdict = run(fake)
        self.assertEqual((code, verdict), (1, "PURGE=NOT_PASS reason=erreur inattendue: ValueError"))
        self.assertEqual(fake.objects[purge.PV_PATH]["spec"]["persistentVolumeReclaimPolicy"], "Retain")

    def test_volume_naming_another_pv_writes_nothing(self):
        fake = Fake()
        fake.objects[purge.VOLUME_PATH]["status"]["kubernetesStatus"]["pvName"] = "pvc-x"
        code, verdict = run(fake)
        self.assertEqual((code, fake.writes), (1, []))
        self.assertTrue(verdict.startswith("PURGE=NOT_PASS reason="), verdict)

    def test_volume_left_behind_is_not_a_pass(self):
        fake = Fake()
        fake.objects[purge.PV_PATH]["spec"]["persistentVolumeReclaimPolicy"] = "Delete"
        volume = fake.objects[purge.VOLUME_PATH]
        original = fake.call

        def call(method, url, body=None):
            result = original(method, url, body)
            if method == "DELETE":
                fake.objects[purge.VOLUME_PATH] = volume
            return result

        fake.call = call
        code, verdict = run(fake)
        self.assertEqual(code, 1)
        self.assertIn(purge.PV, verdict)


if __name__ == "__main__":
    unittest.main()
