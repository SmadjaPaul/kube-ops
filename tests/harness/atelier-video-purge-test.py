#!/usr/bin/env python3
"""PLT-1088: contract of the one-off purge of the atelier-video restore copy, without a cluster.

The Job script runs against an in-memory API. Every request it sends must be granted to the
Job's ServiceAccount by rbac.yaml, through its bindings and with the right apiGroup (the wrapper
passes every document as JSON). The effective grants must equal GRANTS, no more, no less. No
write may happen when any identity check fails.
"""

import copy
import importlib.util
import io
import json
import os
import re
import sys
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "k8s/infrastructure/controllers/atelier-video-restore-purge/purge.py"
DOCS = json.loads(Path(os.environ["PURGE_RBAC_JSON"]).read_text())
JOB = json.loads(Path(os.environ["PURGE_JOB_JSON"]).read_text())
assert sys.flags.dont_write_bytecode, "lancer avec python3 -B : -I ignore PYTHONDONTWRITEBYTECODE"

spec = importlib.util.spec_from_file_location("purge", SCRIPT)
purge = importlib.util.module_from_spec(spec)
spec.loader.exec_module(purge)
purge.POLL = 0
purge.DEADLINE = 0.05

PVC_DATA = purge.path("persistentvolumeclaims", purge.DATA_PVC)
POD_PATH = purge.path("pods", purge.POD)


RBAC_GROUP = "rbac.authorization.k8s.io"
VOLUME = "pvc-4896db0c-29be-469f-ba5b-5b4611dc9344"


def grant(ns, group, resource, names, *verbs):
    return {(ns, group, resource, name, verb) for name in names for verb in verbs}


# Droits effectifs attendus : (namespace ou None pour le cluster, apiGroup, ressource, nom, verbe).
GRANTS = (
    grant("restore-atelier-video", "", "pods", ["atelier-video-58678f7999-zxkk8"], "get", "delete")
    | grant("restore-atelier-video", "", "persistentvolumeclaims",
            ["atelier-video-donnees", "atelier-video-modeles"], "get", "delete")
    | grant("restore-atelier-video", "", "configmaps",
            ["atelier-video-init-5g2kc5g2fm", "atelier-video-modele-v2"], "get", "delete")
    | grant("longhorn-system", "longhorn.io", "volumes", [VOLUME], "get")
    | grant(None, "", "persistentvolumes", [VOLUME], "get", "patch")
)


def effective(docs, job):
    """Droits réellement donnés au ServiceAccount du Job ; AssertionError au moindre écart de forme."""
    meta = job["metadata"]
    me = (job["spec"]["template"]["spec"]["serviceAccountName"], meta["namespace"])
    kinds = {"ServiceAccount", "Role", "ClusterRole", "RoleBinding", "ClusterRoleBinding"}
    assert all(d and d.get("kind") in kinds for d in docs), "document vide ou de type inattendu"
    assert [(d["metadata"]["name"], d["metadata"]["namespace"])
            for d in docs if d["kind"] == "ServiceAccount"] == [me], "ServiceAccount du Job"
    roles = {}
    for d in docs:
        if d["kind"] in ("Role", "ClusterRole"):
            assert d["apiVersion"] == RBAC_GROUP + "/v1", "apiVersion du rôle"
            assert set(d) == {"apiVersion", "kind", "metadata", "rules"} and d["rules"], "rôle sans règle"
            ns = d["metadata"].get("namespace")
            assert (ns is None) == (d["kind"] == "ClusterRole"), "namespace du rôle"
            key = (d["kind"], ns, d["metadata"]["name"])
            assert key not in roles, "rôle en double"
            roles[key] = d["rules"]
    grants, bound = set(), []
    for d in docs:
        if d["kind"] not in ("RoleBinding", "ClusterRoleBinding"):
            continue
        assert d["apiVersion"] == RBAC_GROUP + "/v1", "apiVersion de la liaison"
        ns = d["metadata"].get("namespace")
        assert (ns is None) == (d["kind"] == "ClusterRoleBinding"), "namespace de la liaison"
        assert d["subjects"] == [{"kind": "ServiceAccount", "name": me[0], "namespace": me[1]}], "sujet"
        ref = d["roleRef"]
        assert ref["apiGroup"] == RBAC_GROUP, "apiGroup du roleRef"
        key = (ref["kind"], ns, ref["name"])
        assert key in roles, "roleRef sans rôle"
        bound.append(key)
        for rule in roles[key]:
            assert set(rule) == {"apiGroups", "resources", "resourceNames", "verbs"}, "règle non bornée"
            assert all(rule.values()), "liste vide dans une règle"
            for group in rule["apiGroups"]:
                for resource in rule["resources"]:
                    grants |= grant(ns, group, resource, rule["resourceNames"], *rule["verbs"])
    assert sorted(bound, key=str) == sorted(roles, key=str), "rôle non lié ou lié deux fois"
    return grants


def request(method, url):
    verb = {"GET": "get", "DELETE": "delete", "PATCH": "patch"}[method]
    m = re.fullmatch(r"(?:/api/v1|/apis/([^/]+)/[^/]+)(?:/namespaces/([^/]+))?/([^/]+)/([^/]+)", url)
    group, ns, resource, name = m.groups()
    return ns, group or "", resource, name, verb


def granted(method, url):
    return request(method, url) in effective(DOCS, JOB)


class RbacTest(unittest.TestCase):
    def test_effective_grants_are_exactly_the_expected_ones(self):
        self.assertEqual(effective(DOCS, JOB), GRANTS)

    def test_a_wrong_manifest_is_detected(self):
        def doc(docs, kind, ns=None):
            return next(d for d in docs if d["kind"] == kind and d["metadata"].get("namespace") == ns)

        island, longhorn = "restore-atelier-video", "longhorn-system"
        cases = {
            "mauvais apiGroup": lambda d, j: doc(d, "Role", longhorn)["rules"][0].update(apiGroups=[""]),
            "liaison absente": lambda d, j: d.remove(doc(d, "ClusterRoleBinding")),
            "liaison de l'îlot absente": lambda d, j: d.remove(doc(d, "RoleBinding", island)),
            "autre sujet": lambda d, j: doc(d, "RoleBinding", island)["subjects"][0].update(name="default"),
            "autre namespace de sujet": lambda d, j: doc(d, "ClusterRoleBinding")["subjects"][0].update(
                namespace="atelier-video"),
            "sujet en plus": lambda d, j: doc(d, "ClusterRoleBinding")["subjects"].append(
                {"kind": "Group", "name": "system:serviceaccounts"}),
            "autre roleRef": lambda d, j: doc(d, "RoleBinding", island)["roleRef"].update(name="admin"),
            "roleRef vers un ClusterRole": lambda d, j: doc(d, "RoleBinding", island)["roleRef"].update(
                kind="ClusterRole", name="cluster-admin"),
            "autre compte du Job": lambda d, j: j["spec"]["template"]["spec"].update(
                serviceAccountName="velero"),
            "autre namespace du Job": lambda d, j: j["metadata"].update(namespace="atelier-video"),
            "rôle sans namespace": lambda d, j: doc(d, "Role", island)["metadata"].pop("namespace"),
            "rôle sans règle": lambda d, j: doc(d, "Role", island).pop("rules"),
            "rôle à règles vides": lambda d, j: doc(d, "Role", island).update(rules=[]),
            "règle sans resourceNames": lambda d, j: doc(d, "ClusterRole")["rules"][0].pop("resourceNames"),
            "droit élargi": lambda d, j: doc(d, "ClusterRole")["rules"][0]["verbs"].append("delete"),
            "nom ajouté": lambda d, j: doc(d, "Role", island)["rules"][1]["resourceNames"].append("autre"),
            "document vide": lambda d, j: d.append(None),
            "type inattendu": lambda d, j: d.append({"kind": "Secret", "metadata": {}}),
        }
        for name, change in cases.items():
            with self.subTest(name):
                docs, job = copy.deepcopy(DOCS), copy.deepcopy(JOB)
                change(docs, job)
                try:
                    grants = effective(docs, job)
                except (AssertionError, KeyError):
                    continue
                self.assertNotEqual(grants, GRANTS)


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
