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
from unittest import mock

sys.dont_write_bytecode = True
SCRIPT = Path(__file__).resolve().parents[2] / "k8s/applications/catalog/atelier-video/init/sauvegarde.py"
spec = importlib.util.spec_from_file_location("sauvegarde", SCRIPT)
sauvegarde = importlib.util.module_from_spec(spec)
spec.loader.exec_module(sauvegarde)
CODE = os.environ.get("ATELIER_CODE")


def lancer(commande, donnees, *options, env=None):
    if commande == "verifier" and not options:
        options = ("26",)
    fait = subprocess.run([sys.executable, "-I", str(SCRIPT), commande, str(donnees), *options],
                          capture_output=True, text=True, timeout=60, env={**os.environ, **(env or {})})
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
        # Par un autre processus : fermer ici un fichier de la base lâcherait les verrous de l'écrivain.
        subprocess.run(["cp", "-R", str(source), str(cible)], check=True)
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
        self.assertEqual(len([f for f in (ailleurs / "racine").glob("atelier.sqlite3.avant-restauration-*")
                              if not f.name.endswith(("-wal", "-shm"))]), 1)
        code, bilan = lancer("verifier", ailleurs)
        self.assertEqual((code, bilan["resultat"], bilan["versions"], bilan["fichiers"]), (0, "PASS", 21, 4), bilan)
        self.assertEqual(lancer("installer", ailleurs)[1], {"installation": "déjà faite"})

    def volume_a_restaurer(self):
        """Copie de 2 versions, puis une base plus récente (1 version de plus, restée dans son journal)."""
        self.ajouter("EditVersion", {})
        self.assertEqual(lancer("copier", self.donnees)[0], 0)
        self.ajouter("EditVersion", {})
        cible = self.restaurer(self.donnees)
        base = cible / "racine/atelier.sqlite3"
        self.assertTrue(base.with_name("atelier.sqlite3-wal").stat().st_size)
        return cible, base

    def test_disque_plein_a_l_installation_la_base_reste(self):
        cible, base = self.volume_a_restaurer()
        avant = {f.name: f.read_bytes() for f in (cible / "racine").glob("atelier.sqlite3*")}
        vrai = sauvegarde.ouvrir

        class Plein:
            def __init__(self, connexion):
                self.connexion = connexion

            def backup(self, copie):
                raise sqlite3.OperationalError("database or disk is full")

            def close(self):
                self.connexion.close()

        with mock.patch.object(sauvegarde, "ouvrir", lambda *a: Plein(vrai(*a)) if a[1] == "mode=rw" else vrai(*a)):
            with self.assertRaises(sqlite3.OperationalError):
                sauvegarde.installer(cible)
        self.assertEqual({f.name: f.read_bytes() for f in (cible / "racine").glob("atelier.sqlite3*")}, avant)
        self.assertEqual(lancer("installer", cible)[0], 0)

    def test_base_durable_avant_le_marqueur(self):
        cible, base = self.volume_a_restaurer()
        racine = base.parent.stat().st_ino
        gestes = []
        vrai_fsync, vrai_replace, vrai_rename = os.fsync, os.replace, os.rename

        def fsync(descripteur):
            if os.fstat(descripteur).st_ino == racine:
                gestes.append("fsync racine")
            vrai_fsync(descripteur)

        def replace(source, but):
            gestes.append(f"remplace {Path(but).name}")
            vrai_replace(source, but)

        def rename(source, but):
            gestes.append(f"écarte {Path(source).name}")
            vrai_rename(source, but)

        with mock.patch.multiple(sauvegarde.os, fsync=fsync, replace=replace, rename=rename), \
                mock.patch("builtins.print"):
            sauvegarde.installer(cible)
        remplacement = gestes.index("remplace atelier.sqlite3")
        marqueur = gestes.index("remplace installee")
        self.assertIn("fsync racine", gestes[remplacement:marqueur], gestes)
        journal = gestes.index("écarte atelier.sqlite3-wal")
        self.assertIn("fsync racine", gestes[journal:remplacement], gestes)

    def test_copie_precedente_illisible_gardee(self):
        copie = self.donnees / "sauvegarde/atelier.sqlite3"
        copie.parent.mkdir()
        copie.write_bytes(b"illisible" * 512)
        self.ecrivain.close()
        self.base.unlink()
        self.recreer_vide()
        code, sortie = lancer("copier", self.donnees)
        self.assertNotEqual(code, 0, sortie)
        self.assertEqual(copie.read_bytes(), b"illisible" * 512)

    def test_copie_en_echec_le_marqueur_reste(self):
        lancer("copier", self.donnees)
        self.ecrivain.close()
        self.assertEqual(lancer("installer", self.donnees)[1]["installation"], "faite")
        self.base.unlink()
        self.recreer_vide()
        self.assertNotEqual(lancer("copier", self.donnees)[0], 0)
        self.assertTrue((self.donnees / "sauvegarde/installee").is_file())
        # Même volume, même copie : un redémarrage ne réinstalle rien.
        self.assertEqual(lancer("installer", self.donnees)[1]["installation"], "déjà faite")

    def test_marqueur_dans_la_sauvegarde_n_empeche_pas_l_installation(self):
        lancer("copier", self.donnees)
        self.ecrivain.close()
        self.assertEqual(lancer("installer", self.donnees)[1]["installation"], "faite")
        # La sauvegarde emporte le marqueur (hook en échec) ; la base vivante y est illisible.
        cible = self.restaurer(self.donnees)
        self.assertTrue((cible / "sauvegarde/installee").is_file())
        # Fichier par fichier, le lien dur n'existe plus : deux fichiers distincts.
        self.assertFalse(os.path.samefile(cible / "sauvegarde/installee-base", cible / "racine/atelier.sqlite3"))
        (cible / "racine/atelier.sqlite3").write_bytes(b"illisible" * 512)
        self.assertEqual(lancer("installer", cible)[1]["installation"], "faite")
        self.assertEqual(lancer("verifier", cible)[0], 0)

    def installer_puis_ecrire(self):
        """Copie installée, puis une version de plus écrite par l'atelier redémarré."""
        lancer("copier", self.donnees)
        self.ecrivain.close()
        self.assertEqual(lancer("installer", self.donnees)[1]["installation"], "faite")
        avant = lignes(self.base)
        connexion = sqlite3.connect(self.base)
        connexion.execute("insert into entites values ('EditVersion', 'apres', 1, '{}')")
        connexion.commit()
        connexion.close()
        return avant + 1

    def assert_redemarrage_sans_reinstallation(self, attendu):
        self.assertEqual(lancer("installer", self.donnees)[1], {"installation": "déjà faite"})
        self.assertEqual(lignes(self.base), attendu)

    def test_lire_toute_la_copie_ne_reinstalle_pas(self):
        attendu = self.installer_puis_ecrire()
        marque = self.donnees / "sauvegarde/installee"
        contenu = marque.read_text()
        for fichier in self.donnees.rglob("*"):  # comme une sauvegarde : tout lire en entier
            if fichier.is_file():
                fichier.read_bytes()
        self.assertEqual(marque.read_text(), contenu)
        self.assert_redemarrage_sans_reinstallation(attendu)

    def test_chmod_ou_chown_de_la_copie_ne_reinstalle_pas(self):
        attendu = self.installer_puis_ecrire()
        for nom in ("atelier.sqlite3", "installee"):
            fichier = self.donnees / "sauvegarde" / nom
            fichier.chmod(0o640)
            os.chown(fichier, os.getuid(), os.getgid())
        self.assert_redemarrage_sans_reinstallation(attendu)

    def test_copie_reussie_le_marqueur_part(self):
        lancer("copier", self.donnees)
        self.ecrivain.close()
        lancer("installer", self.donnees)
        self.assertEqual(lancer("copier", self.donnees)[0], 0)
        self.assertFalse((self.donnees / "sauvegarde/installee").exists())
        self.assertFalse((self.donnees / "sauvegarde/installee-base").exists())

    def test_base_verrouillee_abandon_borne_et_copie_intacte(self):
        self.assertEqual(lancer("copier", self.donnees)[0], 0)
        copie = self.donnees / "sauvegarde/atelier.sqlite3"
        bonne = copie.read_bytes()
        self.ecrivain.close()
        verrou = sqlite3.connect(self.base, isolation_level=None)
        self.addCleanup(verrou.close)
        verrou.execute("pragma locking_mode=exclusive")
        verrou.execute("begin exclusive")
        verrou.execute("insert into entites values ('Note', 'x', 1, '{}')")
        verrou.execute("commit")
        debut = time.monotonic()
        code, sortie = lancer("copier", self.donnees, env={"ATELIER_DELAI_COPIE_S": "1"})
        self.assertNotEqual(code, 0, sortie)
        self.assertIn("copie abandonnée après 1 s", sortie)
        self.assertLess(time.monotonic() - debut, 30)
        self.assertEqual(copie.read_bytes(), bonne)
        # L'arrêt net laisse le morceau ; la copie suivante le retire.
        verrou.close()
        self.assertEqual(lancer("copier", self.donnees)[0], 0)
        self.assertFalse(list(copie.parent.glob("*.partiel")))

    def test_un_ancien_essai_n_est_pas_compte(self):
        lancer("copier", self.donnees)
        cible = self.restaurer(self.donnees)
        lancer("installer", cible)

        def essai(nom, attendu, sauvegarde="velero-daily-atelier-video-20261225054000"):
            return lancer("verifier", cible, "26", attendu,
                          env={"ATELIER_ESSAI": nom, "ATELIER_SAUVEGARDE": sauvegarde})

        code, bilan = essai("essai-1", "essai-1")
        self.assertEqual((code, bilan["essai"], bilan["sauvegarde"]),
                         (0, "essai-1", "velero-daily-atelier-video-20261225054000"), bilan)
        self.assertEqual(essai("essai-1", "essai-2")[0], 1)
        self.assertEqual(essai("essai-1", "essai-1", "")[0], 1)
        code, bilan = essai("essai-2", "essai-2")
        self.assertEqual((code, bilan["resultat"]), (1, "FAIL"), bilan)
        self.assertIn("essai-1", bilan["erreur_essai"])

    def test_interruption_a_chaque_etape_puis_relance(self):
        class Coupure(BaseException):
            pass

        coupures = 0
        for rang in range(1, 30):
            cible, base = self.volume_a_restaurer()
            appels = []

            def couper(vrai):
                def appel(*args):
                    appels.append(1)
                    if len(appels) == rang:
                        raise Coupure
                    return vrai(*args)
                return appel

            gestes = {nom: couper(getattr(os, nom)) for nom in ("link", "rename", "replace", "fsync")}
            try:
                with mock.patch.multiple(sauvegarde.os, **gestes), mock.patch("builtins.print"):
                    sauvegarde.installer(cible)
                break
            except Coupure:
                coupures += 1
            self.assertTrue(base.is_file(), f"plus de base après la coupure {rang}")
            code, sortie = lancer("installer", cible)
            self.assertEqual(code, 0, (rang, sortie))
            self.assertEqual(lignes(base), lignes(cible / "sauvegarde/atelier.sqlite3"), rang)
            # L'ancienne base reste lisible, journal compris, avec sa version la plus récente.
            gardees = [f for f in (cible / "racine").glob("atelier.sqlite3.avant-restauration-*")
                       if not f.name.endswith(("-wal", "-shm"))]
            self.assertIn(lignes(cible / "sauvegarde/atelier.sqlite3") + 1,
                          [lignes(self.restaurer_fichiers(f)) for f in gardees], rang)
        self.assertGreaterEqual(coupures, 5)

    def restaurer_fichiers(self, base):
        """Copie une base gardée et son journal à part : la lire sans toucher au volume contrôlé."""
        dossier = self.tmp / f"lecture-{time.monotonic_ns()}"
        dossier.mkdir()
        for suffixe in ("", "-wal"):
            source = base.with_name(base.name + suffixe)
            if source.exists():
                shutil.copy2(source, dossier / ("base" + suffixe))
        return dossier / "base"

    def test_copier_ne_remplace_pas_une_bonne_copie_par_une_base_vide(self):
        self.assertEqual(lancer("copier", self.donnees)[0], 0)
        copie = self.donnees / "sauvegarde/atelier.sqlite3"
        bonne = copie.read_bytes()
        self.ecrivain.close()
        for vider in (lambda: self.base.unlink(), lambda: self.recreer_vide()):
            vider()
            code, sortie = lancer("copier", self.donnees)
            self.assertNotEqual(code, 0, sortie)
            self.assertEqual(copie.read_bytes(), bonne)

    def recreer_vide(self):
        connexion = sqlite3.connect(self.base)
        connexion.execute("create table entites (kind text, id text, revision integer, donnees text)")
        connexion.commit()
        connexion.close()

    def test_copie_perimee_ou_sans_date(self):
        lancer("copier", self.donnees)
        liste = self.donnees / "sauvegarde/voix.json"
        manifeste = json.loads(liste.read_text())
        liste.write_text(json.dumps({**manifeste, "date": manifeste["date"] - 27 * 3600}))
        code, bilan = lancer("verifier", self.donnees)
        self.assertEqual((code, bilan["resultat"], bilan["copie_perimee"]), (1, "FAIL", True), bilan)
        self.assertEqual(lancer("verifier", self.donnees, "48")[0], 0)
        liste.unlink()
        self.assertEqual(lancer("verifier", self.donnees)[0], 1)

    def test_volume_neuf_rien_a_installer(self):
        neuf = self.tmp / "neuf"
        neuf.mkdir()
        self.assertEqual(lancer("installer", neuf)[0], 0)
        (neuf / "racine/ws_a").mkdir(parents=True)
        self.assertNotEqual(lancer("installer", neuf)[0], 0)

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
        lancer("copier", self.donnees)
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
