#!/usr/bin/env python3
"""PLT-1088: supprime la copie laissée par l'essai atelier-video-essai-1, et elle seule.

Chaque objet est désigné par son nom ET son UID, relevés le 25/12/2026 ; toutes les vérifications
passent avant la première écriture. Le PV porte le nom pvc-<UID du PVC de l'îlot> : son claimRef
(namespace, nom, UID) est aussi un `test` du patch, donc vérifié par l'API au moment d'écrire.
Les suppressions portent une précondition d'UID : un objet recréé sous le même nom n'est pas touché.
Rejouable : un objet déjà absent est accepté. Dernière ligne : PURGE=PASS ou PURGE=NOT_PASS.
"""

import http.client
import json
import os
import ssl
import sys
import time
import urllib.parse

API = "kubernetes.default.svc:443"
SA_DIR = "/var/run/secrets/kubernetes.io/serviceaccount"
NS = "restore-atelier-video"
RESTORE = "atelier-video-essai-1"
DATA_PVC = "atelier-video-donnees"
DATA_UID = "4896db0c-29be-469f-ba5b-5b4611dc9344"
PV = "pvc-" + DATA_UID
POD = "atelier-video-58678f7999-zxkk8"
# Ordre de suppression : le pod d'abord (protection du PVC), le PVC de données ensuite.
OBJECTS = [
    ("pods", POD, "e8ac378c-9cdc-4b1a-ba12-4d06522d528e"),
    ("persistentvolumeclaims", DATA_PVC, DATA_UID),
    ("persistentvolumeclaims", "atelier-video-modeles", "96713eea-f7c7-4f76-bc57-edca0d77fe4d"),
    ("configmaps", "atelier-video-init-5g2kc5g2fm", "3de4a91b-92b8-4ae7-a489-ba7ac367fd18"),
    ("configmaps", "atelier-video-modele-v2", "f58a8cb7-7398-4dcc-b782-9214a6245a83"),
]
DEADLINE = 600.0
POLL = 5.0


class Stop(Exception):
    pass


class Kube:
    def __init__(self, api=API, sa_dir=SA_DIR):
        url = urllib.parse.urlsplit("//" + api)
        self.host, self.port = url.hostname, url.port
        with open(os.path.join(sa_dir, "token"), encoding="utf-8") as f:
            self._token = f.read().strip()
        self._ctx = ssl.create_default_context(cafile=os.path.join(sa_dir, "ca.crt"))

    def call(self, method, path, body=None):
        """Objet JSON, ou None si 404. Toute autre erreur arrête."""
        headers = {"Authorization": "Bearer " + self._token}
        data = None
        if body is not None:
            data = json.dumps(body).encode()
            headers["Content-Type"] = "application/json-patch+json" if method == "PATCH" else "application/json"
        # Python 3.14 (image épinglée), certificat vérifié contre la CA du cluster par self._ctx.
        conn = http.client.HTTPSConnection(self.host, self.port, context=self._ctx, timeout=30)  # nosemgrep: httpsconnection-detected
        try:
            conn.request(method, path, body=data, headers=headers)
            response = conn.getresponse()
            payload = response.read()
        except (OSError, http.client.HTTPException) as e:
            raise Stop(f"{method} {path}: {type(e).__name__}") from None
        finally:
            conn.close()
        if response.status == 404:
            return None
        if not 200 <= response.status < 300:
            raise Stop(f"{method} {path}: HTTP {response.status}")
        return json.loads(payload)


def log(msg):
    print(msg, flush=True)


def path(resource, name):
    return f"/api/v1/namespaces/{NS}/{resource}/{name}"


PV_PATH = "/api/v1/persistentvolumes/" + PV
VOLUME_PATH = "/apis/longhorn.io/v1beta2/namespaces/longhorn-system/volumes/" + PV


def check(kube):
    """Lecture seule. Renvoie les objets présents ; arrête au moindre écart."""
    present = {}
    for resource, name, uid in OBJECTS:
        obj = kube.call("GET", path(resource, name))
        if obj is None:
            continue
        meta = obj["metadata"]
        if meta.get("uid") != uid:
            raise Stop(f"uid inattendu: {resource}/{name}")
        if (meta.get("labels") or {}).get("velero.io/restore-name") != RESTORE:
            raise Stop(f"label de restauration absent: {resource}/{name}")
        if resource == "pods" and obj.get("status", {}).get("phase") not in ("Succeeded", "Failed"):
            raise Stop("le pod de la copie tourne encore")
        present[(resource, name)] = obj
    pv = kube.call("GET", PV_PATH)
    data = present.get(("persistentvolumeclaims", DATA_PVC))
    if data is not None and (data["spec"].get("volumeName") != PV or pv is None):
        raise Stop("le PVC de données ne désigne pas le PV attendu")
    if pv is not None:
        spec = pv["spec"]
        claim = spec.get("claimRef") or {}
        csi = spec.get("csi") or {}
        if (claim.get("namespace"), claim.get("name"), claim.get("uid")) != (NS, DATA_PVC, DATA_UID):
            raise Stop("le PV n'appartient pas au PVC de l'îlot")
        if (csi.get("driver"), csi.get("volumeHandle")) != ("driver.longhorn.io", PV):
            raise Stop("le PV ne désigne pas le volume Longhorn attendu")
        if spec.get("storageClassName") != "longhorn-drill":
            raise Stop("le PV n'est pas en classe longhorn-drill")
    volume = kube.call("GET", VOLUME_PATH)
    if volume is not None:
        status = volume.get("status", {}).get("kubernetesStatus") or {}
        if (status.get("namespace"), status.get("pvcName")) != (NS, DATA_PVC):
            raise Stop("Longhorn attribue ce volume à un autre PVC")
        if status.get("pvName") != PV and (pv is not None or status.get("pvName")):
            raise Stop("Longhorn nomme un autre PV pour ce volume")
    return present, pv


def set_policy(kube, policy):
    """JSON Patch : les `test` et le remplacement sont appliqués ensemble ou pas du tout."""
    claim = {"namespace": NS, "name": DATA_PVC, "uid": DATA_UID}
    ops = [{"op": "test", "path": "/spec/claimRef/" + k, "value": v} for k, v in claim.items()]
    ops.append({"op": "replace", "path": "/spec/persistentVolumeReclaimPolicy", "value": policy})
    pv = kube.call("PATCH", PV_PATH, ops)
    if pv is None or pv["spec"].get("persistentVolumeReclaimPolicy") != policy:
        raise Stop(f"reclaimPolicy {policy} non appliquée")


def wait(kube, what, paths):
    end = time.monotonic() + DEADLINE
    while True:
        left = [p for p in paths if kube.call("GET", p) is not None]
        if not left:
            return
        if time.monotonic() > end:
            raise Stop(f"{what}: encore présent: {', '.join(p.rsplit('/', 1)[-1] for p in left)}")
        # Sondage voulu : la suppression est asynchrone, l'attente est bornée par DEADLINE.
        time.sleep(POLL)  # nosemgrep: arbitrary-sleep


def purge(kube):
    present, pv = check(kube)
    log("vérifications passées: " + (", ".join(f"{r}/{n}" for r, n in present) or "aucun objet restant"))
    previous = pv["spec"].get("persistentVolumeReclaimPolicy") if pv is not None else None
    patched = False
    # Vrai dès que la suppression du PVC de données est tentée : un appel qui expire peut avoir été pris.
    data_attempted = False
    try:
        if previous not in (None, "Delete"):
            patched = True
            set_policy(kube, "Delete")
            log("PV passé en Delete")
        for resource, name, uid in OBJECTS:
            if (resource, name) not in present:
                continue
            data_attempted = data_attempted or name == DATA_PVC
            kube.call("DELETE", path(resource, name),
                      {"apiVersion": "v1", "kind": "DeleteOptions", "preconditions": {"uid": uid}})
            log(f"suppression demandée: {resource}/{name}")
            # Le PVC n'est libéré qu'une fois le pod parti.
            if resource == "pods":
                wait(kube, "pod", [path(resource, name)])
    except Exception:
        # Retain seulement si le PVC de données était là et n'a fait l'objet d'aucune suppression.
        if patched and not data_attempted and ("persistentvolumeclaims", DATA_PVC) in present:
            try:
                set_policy(kube, previous)
                log(f"PV remis en {previous}")
            except Exception as e:
                log(f"PV non remis en {previous}: {type(e).__name__}")
        raise
    wait(kube, "preuve", [path(r, n) for r, n, _ in OBJECTS] + [PV_PATH, VOLUME_PATH])


def main(kube=None):
    try:
        purge(kube or Kube())
        verdict, code = "PURGE=PASS objets=absents pv=absent volume=absent", 0
    except Stop as e:
        verdict, code = f"PURGE=NOT_PASS reason={e}", 1
    except Exception as e:
        # Le type seulement : le message pourrait recopier un contenu reçu.
        verdict, code = f"PURGE=NOT_PASS reason=erreur inattendue: {type(e).__name__}", 1
    log(verdict)
    try:
        with open(os.environ.get("TERMINATION_LOG", "/dev/termination-log"), "w", encoding="utf-8") as f:
            f.write(verdict)
    except OSError:
        pass
    return code


if __name__ == "__main__":
    sys.exit(main())
