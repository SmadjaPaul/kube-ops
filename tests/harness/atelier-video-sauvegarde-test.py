"""PLT-1088 : sauvegarde et restauration du volume de l'atelier vidéo, sans cluster.

Sans variable : base et fichiers synthétiques, au format de content-factory.
``ATELIER_CODE=<clone de content-factory>`` : en plus, le vrai code de l'atelier (dépôt privé, absent en CI).
"""

import hashlib
import importlib.util
import json
import os
import shutil
import signal
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

sys.dont_write_bytecode = True
SCRIPT = Path(__file__).resolve().parents[2] / "k8s/applications/catalog/atelier-video/init/sauvegarde.py"
spec = importlib.util.spec_from_file_location("sauvegarde", SCRIPT)
sauvegarde = importlib.util.module_from_spec(spec)
spec.loader.exec_module(sauvegarde)
CODE = os.environ.get("ATELIER_CODE")


def lancer(commande, donnees):
    fait = subprocess.run([sys.executable, "-I", str(SCRIPT), commande, str(donnees)], capture_output=True, text=True)
    lignes = fait.stdout.strip().splitlines()
    return fait.returncode, json.loads(lignes[-1]) if lignes else fait.stderr


def copie_fichier_par_fichier(source, cible, entre_base_et_journal=lambda: None):
    """Ce que lit Kopia sans hook : chaque fichier à son tour, la base avant son journal."""
    shutil.copytree(source, cible, ignore=lambda dossier, noms: [
        n for n in noms if Path(dossier) == source / "racine" and n.startswith("atelier.sqlite3")])
    shutil.copy2(source / "racine/atelier.sqlite3", cible / "racine/atelier.sqlite3")
    entre_base_et_journal()
    journal = source / "racine/atelier.sqlite3-wal"
    if journal.exists():
        shutil.copy2(journal, cible / "racine/atelier.sqlite3-wal")


def lignes(base):
    connexion = sqlite3.connect(base)
    try:
        if sauvegarde.integrite(connexion) != ["ok"]:
            return None
        return connexion.execute("select count(*) from entites where kind = 'EditVersion'").fetchone()[0]
    except sqlite3.DatabaseError:
        return None
    finally:
        connexion.close()


class Synthetique(unittest.TestCase):
    def setUp(self):
        dossier = tempfile.TemporaryDirectory()
        self.addCleanup(dossier.cleanup)
        self.tmp = Path(dossier.name).resolve()
        self.donnees = self.tmp / "donnees"
        production = self.donnees / "racine/ws_a/prod_b"
        self.original = self.fichier(production / "originaux", b"video originale", ".mp4")
        self.export = production / "rendus/v1-16x9.mp4"
        self.voix = self.donnees / "racine/ws_a/voix/aa.wav"
        for chemin, contenu in ((self.export, b"export"), (self.voix, b"voix")):
            chemin.parent.mkdir(parents=True, exist_ok=True)
            chemin.write_bytes(contenu)
        transcription = self.fichier(production / "transcriptions", b'{"mots": []}', ".json")
        self.base = self.donnees / "racine/atelier.sqlite3"
        self.ecrivain = sqlite3.connect(self.base, isolation_level=None)
        self.addCleanup(self.ecrivain.close)
        self.ecrivain.execute("pragma journal_mode=wal")
        self.ecrivain.execute("pragma wal_autocheckpoint=0")
        self.ecrivain.execute("create table entites (kind text, id text, revision integer, donnees text,"
                              " primary key (kind, id))")

        def ref(prefixe, chemin):
            return {"bucket": "local", "key": f"{prefixe}/ws_a/prod_b/{chemin.name}"}

        def sha(chemin):
            return hashlib.sha256(chemin.read_bytes()).hexdigest()

        self.ajouter("Production", {})
        self.ajouter("MediaAsset", {"object_ref": ref("originals", self.original),
                                    "provenance": {"sha256": sha(self.original)}})
        self.ajouter("Rendition", {"kind": "transcript", "object_ref": ref("transcripts", transcription),
                                   "sha256": sha(transcription)})
        self.ajouter("Task", {"kind": "render", "state": "succeeded",
                              "output_refs": [{**ref("exports", self.export), "sha256": sha(self.export)}]})
        self.ajouter("EditVersion", {})

    def fichier(self, dossier, contenu, extension):
        dossier.mkdir(parents=True)
        chemin = dossier / (hashlib.sha256(contenu).hexdigest() + extension)
        chemin.write_bytes(contenu)
        return chemin

    def ajouter(self, sorte, entite, texte="x" * 3000):
        self.ecrivain.execute("insert into entites values (?, ?, 1, ?)",
                              (sorte, os.urandom(8).hex(), json.dumps({**entite, "texte": texte})))

    def restaurer(self, source):
        """Copie le volume ailleurs, comme après une restauration Velero."""
        cible = self.tmp / f"ailleurs-{time.monotonic_ns()}"
        shutil.copytree(source, cible)
        return cible

    def test_la_copie_fichier_par_fichier_perd_des_versions_validees(self):
        """Sans le hook : un point de contrôle tombe entre la base et son journal."""
        self.ecrivain.execute("pragma wal_checkpoint(truncate)")
        for _ in range(20):
            self.ajouter("EditVersion", {})
        validees = lignes(self.base)

        def pendant():
            self.ecrivain.execute("pragma wal_checkpoint(truncate)")
            self.ajouter("EditVersion", {})

        cible = self.tmp / "naive"
        copie_fichier_par_fichier(self.donnees, cible, pendant)
        relues = lignes(cible / "racine/atelier.sqlite3")
        self.assertTrue(relues is None or relues < validees, f"copie cohérente inattendue : {relues}/{validees}")

    def test_copie_puis_installation_puis_controle(self):
        for _ in range(20):
            self.ajouter("EditVersion", {})
        code, sortie = lancer("copier", self.donnees)  # l'écrivain reste ouvert
        self.assertEqual(code, 0, sortie)
        # Écriture non terminée au moment de l'arrêt brutal.
        self.ecrivain.execute("begin immediate")
        self.ajouter("EditVersion", {})
        ailleurs = self.tmp / "ailleurs"
        copie_fichier_par_fichier(self.donnees, ailleurs,
                                  lambda: (self.ecrivain.execute("commit"),
                                           self.ecrivain.execute("pragma wal_checkpoint(truncate)")))
        code, sortie = lancer("installer", ailleurs)
        self.assertEqual(code, 0, sortie)
        self.assertEqual(len(list((ailleurs / "racine").glob("atelier.sqlite3.avant-restauration-*"))), 1)
        code, bilan = lancer("verifier", ailleurs)
        self.assertEqual((code, bilan["resultat"], bilan["versions"], bilan["fichiers"]), (0, "PASS", 21, 4), bilan)
        self.assertEqual(lancer("installer", ailleurs)[1], {"installation": "déjà faite"})

    def test_fichiers_manquants_ou_modifies(self):
        lancer("copier", self.donnees)
        self.ecrivain.close()
        cible = self.restaurer(self.donnees)
        relatif = self.original.relative_to(self.donnees / "racine")
        (cible / "racine" / relatif).unlink()
        (cible / "racine" / self.voix.relative_to(self.donnees / "racine")).write_bytes(b"abimee")
        (cible / "racine" / self.export.relative_to(self.donnees / "racine")).unlink()
        code, bilan = lancer("verifier", cible)
        self.assertEqual((code, bilan["resultat"]), (1, "FAIL"), bilan)
        self.assertEqual(bilan["manquants"], [str(relatif)])
        self.assertEqual(bilan["modifies"], ["ws_a/voix/aa.wav"])
        self.assertEqual(bilan["exports_a_refaire"], ["ws_a/prod_b/rendus/v1-16x9.mp4"])

    def test_un_export_perdu_seul_ne_fait_pas_echouer(self):
        self.export.unlink()
        code, bilan = lancer("verifier", self.donnees)
        self.assertEqual((code, len(bilan["exports_a_refaire"])), (0, 1), bilan)

    def test_base_abimee_ou_absente(self):
        self.ecrivain.close()
        self.base.write_bytes(b"pas une base" * 100)
        self.assertEqual(lancer("verifier", self.donnees)[0], 1)
        self.assertNotEqual(lancer("copier", self.donnees)[0], 0)
        self.assertFalse((self.donnees / "sauvegarde/atelier.sqlite3").exists())
        self.base.unlink()
        self.assertNotEqual(lancer("copier", self.donnees)[0], 0)
        self.assertFalse(self.base.exists(), "le hook ne crée jamais une base vide")
        self.assertNotEqual(lancer("installer", self.donnees)[0], 0)


ECRIVAIN = """
import sys, time
from pathlib import Path
sys.path.insert(0, sys.argv[1])
from tests.test_atelier import humain, ouvrir, supprimer
tmp, production = Path(sys.argv[2]), sys.argv[3]
version = 1
while True:
    atelier = ouvrir(tmp, humain("alice"))  # comme le serveur : une ouverture par appel
    fait = (atelier.corriger(production, supprimer(0, 0), "retire un mot", version) if version % 2
            else atelier.revenir_a(production, 1, version_attendue=version))
    atelier.fermer()
    version = fait["version"]
    print(version, flush=True)
"""


@unittest.skipUnless(CODE, "ATELIER_CODE non défini : vrai code de content-factory non joué")
class VraiAtelier(unittest.TestCase):
    def test_atelier_reel_sans_hook_des_versions_validees_sont_perdues(self):
        """Un rendu tient une connexion ouverte : les versions suivantes restent dans le journal WAL."""
        sys.path.insert(0, CODE)
        from tests.test_atelier import creer_espace, humain, ouvrir, supprimer

        with tempfile.TemporaryDirectory() as dossier:
            donnees = Path(dossier).resolve() / "donnees"
            (donnees / "depot").mkdir(parents=True)
            (donnees / "depot/rush.mp4").write_bytes(b"video originale")
            creer_espace(donnees / "racine", "Alice", "alice")
            ouvert = ouvrir(donnees, humain("alice"))  # le travail long en cours
            try:
                production = ouvert.creer_production("Démo")["production_id"]
                ouvert.importer(production, "rush.mp4")
                ouvert.monter(production)
                ouvert.bus.base.lire("pragma wal_checkpoint(truncate)")
                for version in range(1, 30, 2):
                    ouvert.corriger(production, supprimer(0, 0), "retire un mot", version)
                    ouvert.revenir_a(production, 1, version_attendue=version + 1)
                validees = len(ouvert.lister_versions(production))

                def pendant():
                    ouvert.bus.base.lire("pragma wal_checkpoint(truncate)")
                    ouvert.corriger(production, supprimer(0, 0), "encore", validees)

                cible = donnees.parent / "naive"
                copie_fichier_par_fichier(donnees, cible, pendant)
            finally:
                ouvert.fermer()
            try:
                relu = ouvrir(cible, humain("alice"))
                try:
                    relues = len(relu.lister_versions(production))
                finally:
                    relu.fermer()
            except Exception as erreur:  # base illisible : la perte est totale
                relues = f"illisible ({type(erreur).__name__}: {erreur})"
            print(f"sans hook : {validees} versions validées avant la copie, relues : {relues}")
            self.assertNotEqual(relues, validees + 1)
            self.assertTrue(isinstance(relues, str) or relues < validees, f"{relues}/{validees}")

    def test_atelier_reel_ecritures_en_cours_puis_arret_brutal(self):
        sys.path.insert(0, CODE)
        from tests.test_atelier import creer_espace, humain, ouvrir, TEXTES

        with tempfile.TemporaryDirectory() as dossier:
            tmp = Path(dossier).resolve()
            donnees = tmp / "donnees"
            (donnees / "depot").mkdir(parents=True)
            (donnees / "depot/rush.mp4").write_bytes(b"video originale")
            ws = creer_espace(donnees / "racine", "Alice", "alice")
            atelier = ouvrir(donnees, humain("alice"))
            production = atelier.creer_production("Démo")["production_id"]
            atelier.importer(production, "rush.mp4")
            atelier.monter(production)
            export = Path(atelier.exporter(production, "9:16")["chemin"])
            atelier.fermer()
            voix = donnees / "racine" / ws / "voix/essai.wav"  # sans modèle Kokoro : fichier posé à la main
            voix.parent.mkdir()
            voix.write_bytes(b"RIFF voix")

            ecrivain = subprocess.Popen([sys.executable, "-c", ECRIVAIN, CODE, str(donnees), production],
                                        stdout=subprocess.PIPE, text=True)
            try:
                for _ in range(10):
                    validee = int(ecrivain.stdout.readline())
                code, sortie = lancer("copier", donnees)
                self.assertEqual(code, 0, sortie)
                avant = {str(f.relative_to(donnees / "racine")): sauvegarde.empreinte(f)
                         for f in (donnees / "racine").glob("ws_*/prod_*/*/*") if not f.name.startswith(".")}
                ailleurs = tmp / "ailleurs"
                copie_fichier_par_fichier(donnees, ailleurs,
                                          lambda: [ecrivain.stdout.readline() for _ in range(10)])
                os.kill(ecrivain.pid, signal.SIGKILL)
            finally:
                ecrivain.kill()
                ecrivain.communicate()

            self.assertEqual(lancer("installer", ailleurs)[0], 0)
            code, bilan = lancer("verifier", ailleurs)
            self.assertEqual((code, bilan["resultat"], bilan["productions"]), (0, "PASS", 1), bilan)
            self.assertEqual({c: sauvegarde.empreinte(ailleurs / "racine" / c) for c in avant}, avant)
            relu = ouvrir(ailleurs, humain("alice"))
            try:
                self.assertEqual([p["production_id"] for p in relu.lister_productions()], [production])
                versions = [v["version"] for v in relu.lister_versions(production)]
                self.assertGreaterEqual(versions[-1], validee)
                self.assertEqual(versions, list(range(1, versions[-1] + 1)))
                self.assertEqual(len(relu.lire_montage(production)["mots"]), len(TEXTES))
                self.assertTrue(relu.exporter(production, "9:16", version=1)["reutilise"])
                self.assertTrue((ailleurs / "racine" / export.relative_to(donnees / "racine")).is_file())
            finally:
                relu.fermer()


if __name__ == "__main__":
    unittest.main(verbosity=2)
