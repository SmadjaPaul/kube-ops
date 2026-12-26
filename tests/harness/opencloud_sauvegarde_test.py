"""Comportement de la sauvegarde OpenCloud : le service est toujours relancé, un écart est toujours vu.

Aucun cluster, aucun dépôt restic : API et copies factices, attributs étendus en mémoire.
"""
import hashlib
import http.client
import http.server
import importlib.util
import itertools
import json
import os
import pathlib
import signal
import ssl
import subprocess
import tempfile
import threading
import time
import unittest
import urllib.error
from unittest import mock

RACINE = pathlib.Path(__file__).resolve().parents[2]
SCRIPT = RACINE / "k8s/optional/opencloud/restic-backup/sauvegarde.py"
spec = importlib.util.spec_from_file_location("sauvegarde", SCRIPT)
s = importlib.util.module_from_spec(spec)
spec.loader.exec_module(s)


class Nuit(unittest.TestCase):
    def setUp(self):
        self.journal, self.replicas, self.restes, self.index = [], 1, [], []
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        source = pathlib.Path(self.tmp.name, "data")
        source.mkdir()
        (source / "a").write_text("x")
        env = {"SOURCES": str(source), "MANIFEST_DIR": self.tmp.name, "RESTIC_HOST": "h"}
        self.addCleanup(signal.signal, signal.SIGTERM, signal.getsignal(signal.SIGTERM))
        for p in (
            mock.patch.dict(os.environ, env),
            mock.patch.object(s, "api", self.api),
            mock.patch.object(s, "journal", lambda m: None),
            mock.patch.object(s, "empreinte_attributs", lambda c: (1, "e")),
            mock.patch.object(s, "pause", lambda n: None),
            mock.patch.object(s, "copier", self.copie_factice),
            mock.patch.object(s.subprocess, "run", self.oubli_factice),
        ):
            p.start()
            self.addCleanup(p.stop)
        self.echec = lambda etape: None

    def api(self, methode, chemin, corps=None):
        if methode == "PATCH":
            self.assertEqual(chemin, "/apis/apps/v1/namespaces/opencloud/deployments/opencloud/scale")
            self.replicas = corps["spec"]["replicas"]
            self.journal.append(f"replicas={self.replicas}")
            return {}
        if "/pods?" in chemin:
            return {"items": [{"status": {"phase": "Running"}}] * self.replicas + self.restes}
        return {"status": {"readyReplicas": self.replicas}}

    def copie_factice(self, env, delai):
        self.journal.append(env["APP"])
        self.index.append(env.get("INDEX_TAG"))
        self.echec(env["APP"])

    def oubli_factice(self, commande, **_):
        if commande == ["restic", "unlock"]:  # exactement : jamais --remove-all
            self.journal.append("verrous périmés")
            return
        self.assertEqual(commande[:2], ["restic", "forget"])
        self.journal.append("oubli")

    def test_ordre(self):
        s.sauvegarder()
        self.assertEqual(self.journal, ["replicas=1", "opencloud-chaud", "replicas=0", "opencloud", "replicas=1",
                                        "verrous périmés", "oubli"])
        # La copie finale reprend l'index de la copie à chaud : sans lui, la coupure relit tout.
        self.assertEqual(self.index, [None, "opencloud-chaud-files"])
        self.assertTrue(pathlib.Path(self.tmp.name, "XATTRS.jsonl").read_text())

    def test_copie_a_chaud_en_echec_sans_coupure(self):
        def echec(etape):
            raise subprocess.CalledProcessError(1, etape)
        self.echec = echec
        with self.assertRaises(RuntimeError):
            s.sauvegarder()
        self.assertEqual(self.journal, ["replicas=1"] + ["opencloud-chaud"] * 3)
        self.assertEqual(self.replicas, 1)

    def test_reprise_apres_panne_du_noeud_sans_r2(self):
        def echec(etape):
            raise subprocess.CalledProcessError(1, etape)
        self.replicas, self.echec = 0, echec  # le Job précédent est mort pendant la coupure
        with self.assertRaises(RuntimeError):
            s.sauvegarder()
        self.assertEqual(self.replicas, 1)

    def test_relance_attend_le_retour_de_l_api(self):
        pannes = [ConnectionRefusedError(), http.client.IncompleteRead(b""), ValueError()]

        def api(*a):
            if pannes:
                raise pannes.pop()
            return self.api(*a)
        self.replicas = 0
        with mock.patch.object(s, "api", api):
            s.relancer()
        self.assertEqual(self.replicas, 1)

    def test_pods_termines_ne_bloquent_pas_l_arret(self):
        self.restes = [{"status": {"phase": "Failed", "reason": "Evicted"}}, {"status": {"phase": "Succeeded"}}]
        with mock.patch.object(s.time, "monotonic", itertools.count(step=100).__next__):
            s.sauvegarder()
        self.assertIn("opencloud", self.journal)

    def test_pod_encore_vivant_bloque_la_copie_finale(self):
        for phase in ("Running", "Pending", "Unknown"):
            with self.subTest(phase=phase):
                self.journal.clear()
                self.restes = [{"status": {"phase": phase}}]
                with mock.patch.object(s.time, "monotonic", itertools.count(step=100).__next__), \
                        self.assertRaises(TimeoutError):
                    s.sauvegarder()
                self.assertNotIn("opencloud", self.journal)
                self.assertEqual(self.replicas, 1)

    def test_signal_pendant_la_relance(self):
        appels = []

        def api(methode, chemin, corps=None):
            if corps == {"spec": {"replicas": 1}} and self.replicas == 0 and not appels:
                appels.append(1)
                os.kill(os.getpid(), signal.SIGTERM)
            return self.api(methode, chemin, corps)
        with mock.patch.object(s, "api", api):
            s.sauvegarder()
        self.assertEqual((appels, self.replicas), ([1], 1))

    def test_relance_apres_echec_delai_ou_signal(self):
        def echoue(e):
            raise subprocess.CalledProcessError(1, e)

        def depasse(e):
            raise subprocess.TimeoutExpired(e, 1)

        for cause, attendu in ((echoue, subprocess.CalledProcessError), (depasse, subprocess.TimeoutExpired),
                               (lambda e: os.kill(os.getpid(), signal.SIGTERM), SystemExit)):
            with self.subTest(attendu=attendu.__name__):
                self.journal.clear()
                self.echec = lambda e, c=cause: c(e) if e == "opencloud" else None
                with self.assertRaises(attendu):
                    s.sauvegarder()
                self.assertEqual(self.journal[-1], "replicas=1")
                self.assertEqual(self.replicas, 1)

    def test_attributs_illisibles(self):
        with mock.patch.object(s, "empreinte_attributs", lambda c: (0, "vide")), self.assertRaises(RuntimeError):
            s.sauvegarder()
        self.assertEqual(self.replicas, 1)
        self.assertNotIn("opencloud", self.journal)


class Attente(unittest.TestCase):
    def test_signal_coupe_l_attente(self):
        def arret(*_):
            raise SystemExit(143)
        self.addCleanup(signal.signal, signal.SIGTERM, signal.signal(signal.SIGTERM, arret))
        minuterie = threading.Timer(0.3, os.kill, (os.getpid(), signal.SIGTERM))
        minuterie.start()
        self.addCleanup(minuterie.join)
        debut = time.monotonic()
        with self.assertRaises(SystemExit):
            s.pause(20)
        self.assertLess(time.monotonic() - debut, 5)

    def test_signal_ignore_ne_raccourcit_pas_l_attente(self):
        # Pendant la relance : sinon, l'API absente serait appelée en boucle serrée.
        self.addCleanup(signal.signal, signal.SIGTERM, signal.signal(signal.SIGTERM, signal.SIG_IGN))
        os.kill(os.getpid(), signal.SIGTERM)
        debut = time.monotonic()
        s.pause(0.3)
        self.assertGreaterEqual(time.monotonic() - debut, 0.29)


class Api(unittest.TestCase):
    """Vrai serveur HTTPS local, certificat jetable."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        compte = pathlib.Path(self.tmp.name)
        (compte / "token").write_text("jeton-factice\n")
        cle = compte / "cle.pem"
        subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
                        "-subj", "/CN=localhost", "-addext", "subjectAltName=DNS:localhost", "-keyout", cle, "-out", compte / "ca.crt"],
                       check=True, stderr=subprocess.DEVNULL)
        recu = self.recu = []

        class Reponse(http.server.BaseHTTPRequestHandler):
            def do_PATCH(self):
                corps = self.rfile.read(int(self.headers["Content-Length"]))
                recu.append((self.path, self.headers["Authorization"], self.headers["Content-Type"], json.loads(corps)))
                self.repondre(200)

            def do_GET(self):
                recu.append(self.path)
                self.repondre(int(self.path.rsplit("/", 1)[1]))

            def repondre(self, code):
                self.send_response(code)
                if code == 302:
                    self.send_header("Location", "/200")
                self.send_header("Content-Length", "11")
                self.end_headers()
                self.wfile.write(b'{"ok": "1"}')

            def log_message(self, *_):
                pass

        serveur = http.server.HTTPServer(("127.0.0.1", 0), Reponse)
        contexte = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        contexte.load_cert_chain(compte / "ca.crt", cle)
        serveur.socket = contexte.wrap_socket(serveur.socket, server_side=True)
        fil = threading.Thread(target=serveur.serve_forever, daemon=True)
        fil.start()
        for fin in (serveur.server_close, fil.join, serveur.shutdown):
            self.addCleanup(fin)
        self.port = serveur.server_port
        for p in (mock.patch.object(s, "COMPTE", compte),
                  mock.patch.object(s, "API", f"https://localhost:{self.port}")):
            p.start()
            self.addCleanup(p.stop)

    def test_demande(self):
        self.assertEqual(s.api("PATCH", "/scale", {"spec": {"replicas": 0}}), {"ok": "1"})
        self.assertEqual(self.recu, [("/scale", "Bearer jeton-factice", "application/merge-patch+json",
                                      {"spec": {"replicas": 0}})])
        self.assertEqual(s.api("GET", "/200"), {"ok": "1"})

    def test_refus_leve_une_erreur_sans_suivre_de_redirection(self):
        for code in (302, 403, 500):
            with self.subTest(code=code), self.assertRaises(urllib.error.HTTPError) as erreur:
                s.api("GET", f"/{code}")
            erreur.exception.close()
        self.assertEqual(self.recu, ["/302", "/403", "/500"])

    def test_nom_du_serveur_verifie(self):
        with mock.patch.object(s, "API", f"https://127.0.0.1:{self.port}"), self.assertRaises(urllib.error.URLError):
            s.api("GET", "/200")
        self.assertEqual(self.recu, [])

    def test_fichier_local_refuse(self):
        with mock.patch.object(s, "API", "file://"), self.assertRaises(urllib.error.URLError):
            s.api("GET", str(s.COMPTE / "token"))


class Copie(unittest.TestCase):
    def interrompue(self, script, grace):
        vrai = subprocess.Popen
        with mock.patch.object(s.subprocess, "Popen", lambda _, **k: vrai(["/bin/sh", "-c", script], **k)), \
                mock.patch.object(s, "GRACE", grace, create=True), self.assertRaises(subprocess.TimeoutExpired):
            s.copier(dict(os.environ), 0.5)

    def test_delai_depasse_tue_aussi_restic(self):
        # Même s'il ignore SIGTERM.
        with tempfile.TemporaryDirectory() as d:
            trace = pathlib.Path(d, "trace")
            self.interrompue(f"(trap '' TERM; sleep 3; echo fini >\"{trace}\") & wait", 0.5)
            time.sleep(3)
            self.assertFalse(trace.exists())

    def test_delai_depasse_laisse_restic_retirer_son_verrou(self):
        # Le shell meurt aussitôt ; son enfant met une seconde à retirer le verrou.
        with tempfile.TemporaryDirectory() as d:
            verrou = pathlib.Path(d, "verrou")
            verrou.touch()
            debut = time.monotonic()
            # Boucle bornée : un mauvais arrêt fait échouer le test, sans laisser de processus.
            boucle = "i=0; while [ $i -lt 60 ]; do i=$((i+1)); sleep 0.1; done"
            self.interrompue(f"(trap 'sleep 1; rm \"{verrou}\"; exit' TERM; {boucle}) & wait", 20)
            self.assertFalse(verrou.exists())
            self.assertLess(time.monotonic() - debut, 10)  # pas d'attente une fois le groupe vide

    def test_echec_rendu(self):
        vrai = subprocess.Popen
        with mock.patch.object(s.subprocess, "Popen", lambda _, **k: vrai(["/bin/sh", "-c", "exit 3"], **k)), \
                self.assertRaises(subprocess.CalledProcessError):
            s.copier(dict(os.environ), 5)


class Restauration(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.cible = pathlib.Path(self.tmp.name)
        self.fichier = self.cible / "source/data/été.txt"
        self.fichier.parent.mkdir(parents=True)
        self.fichier.write_text("bonjour")
        self.attributs = {str(self.fichier): {"user.oc.id": b"1", "user.oc.grants.u:x": b"lecture", "security.x": b"n"}}
        self.acces = {"lister": lambda c: list(self.attributs.get(c, {})), "lire": lambda c, n: self.attributs[c][n]}
        self.manifeste = self.cible / "manifest"
        self.manifeste.mkdir()
        somme = hashlib.sha256(b"bonjour").hexdigest()
        (self.manifeste / "SHA256SUMS").write_text(f"{somme}  source/data/été.txt\n", encoding="utf-8")
        lignes = s.inventaire([str(self.fichier.parent)], base=str(self.cible), **self.acces)
        (self.manifeste / "XATTRS.jsonl").write_text("".join(json.dumps(li) + "\n" for li in lignes))

    def ecarts(self):
        return s.comparer(self.cible, self.manifeste, **self.acces)[2]

    def test_copie_fidele(self):
        self.assertEqual(s.comparer(self.cible, self.manifeste, **self.acces), (1, 2, 0))

    def test_contenu_change(self):
        self.fichier.write_text("bonsoir")
        self.assertEqual(self.ecarts(), 1)

    def test_partage_perdu(self):
        del self.attributs[str(self.fichier)]["user.oc.grants.u:x"]
        self.assertEqual(self.ecarts(), 1)

    def test_identifiant_change(self):
        self.attributs[str(self.fichier)]["user.oc.id"] = b"2"
        self.assertEqual(self.ecarts(), 1)

    def test_fichier_absent(self):
        self.fichier.unlink()
        self.attributs.clear()
        self.assertGreaterEqual(self.ecarts(), 2)

    def test_manifeste_vide_refuse(self):
        (self.manifeste / "SHA256SUMS").write_text("")
        with self.assertRaises(RuntimeError):
            self.ecarts()


if __name__ == "__main__":
    unittest.main()
