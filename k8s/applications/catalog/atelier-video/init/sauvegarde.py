"""PLT-1088 : copie cohérente de la base de l'atelier, installation et contrôle après restauration.

``copier``    : hook Velero avant la sauvegarde. Kopia lit les fichiers un par un : la base vivante
                (mode WAL) peut être lue à des instants différents de son journal. La copie passe par
                l'API de sauvegarde en ligne de SQLite et reste immobile pendant que Kopia la lit.
``installer`` : sur un volume restauré, met la copie à la place de la base. L'ancienne base est
                renommée, jamais supprimée. L'atelier doit être arrêté.
``verifier``  : contrôle la base installée et les empreintes des fichiers. Lecture seule.

Usage : sauvegarde.py copier|installer|verifier <dossier des données>
"""

import hashlib
import json
import os
import sqlite3
import sys
import time
from pathlib import Path

BASE, COPIE, VOIX = "atelier.sqlite3", "sauvegarde", "voix.json"
DOSSIERS = {"originals": "originaux", "transcripts": "transcriptions", "exports": "rendus"}


def empreinte(chemin):
    with open(chemin, "rb") as flux:
        return hashlib.file_digest(flux, "sha256").hexdigest()


def ouvrir(chemin, options):
    return sqlite3.connect(f"{chemin.resolve().as_uri()}?{options}", uri=True, timeout=60)


def integrite(connexion):
    return [ligne[0] for ligne in connexion.execute("pragma integrity_check")]


def publier(provisoire, chemin):
    """Écrit sur le disque puis remplace d'un coup."""
    with open(provisoire, "rb") as flux:
        os.fsync(flux.fileno())
    os.replace(provisoire, chemin)
    dossier = os.open(chemin.parent, os.O_RDONLY)
    try:
        os.fsync(dossier)
    finally:
        os.close(dossier)


def cloner(source, cible):
    """Copie SQLite cohérente de ``source`` dans un fichier autonome (sans journal WAL)."""
    provisoire = cible.with_name(cible.name + ".partiel")
    provisoire.unlink(missing_ok=True)
    os.close(os.open(provisoire, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600))
    origine, copie = ouvrir(source, "mode=rw"), sqlite3.connect(provisoire)
    try:
        origine.backup(copie)
        copie.execute("pragma journal_mode=delete")
        if integrite(copie) != ["ok"]:
            raise SystemExit("copie refusée : contrôle d'intégrité en échec")
    finally:
        copie.close()
        origine.close()
    publier(provisoire, cible)


def copier(donnees):
    dossier = donnees / COPIE
    dossier.mkdir(mode=0o700, exist_ok=True)
    cloner(donnees / "racine" / BASE, dossier / BASE)
    # Les voix off ne sont pas enregistrées dans la base : leur liste est la seule trace.
    voix = {str(f.relative_to(donnees / "racine")): empreinte(f)
            for f in sorted((donnees / "racine").glob("ws_*/voix/*.wav")) if not f.name.startswith(".")}
    provisoire = dossier / (VOIX + ".partiel")
    provisoire.write_text(json.dumps({"date": int(time.time()), "fichiers": voix}), "utf-8")
    publier(provisoire, dossier / VOIX)
    print(json.dumps({"copie": "faite", "octets": (dossier / BASE).stat().st_size, "voix": len(voix)}))


def installer(donnees):
    copie, base = donnees / COPIE / BASE, donnees / "racine" / BASE
    if not copie.is_file():
        raise SystemExit("aucune copie dans ce volume : rien n'est changé")
    marque, contenu = donnees / COPIE / "installee", empreinte(copie)
    if marque.is_file() and marque.read_text("utf-8") == contenu:
        print(json.dumps({"installation": "déjà faite"}))
        return
    suffixe = f".avant-restauration-{time.strftime('%Y%m%dT%H%M%SZ', time.gmtime())}"
    # Le journal de l'ancienne base ne doit jamais s'appliquer à la copie.
    for fichier in (base, base.with_name(BASE + "-wal"), base.with_name(BASE + "-shm")):
        if fichier.exists():
            fichier.rename(fichier.with_name(fichier.name + suffixe))
    cloner(copie, base)
    marque.write_text(contenu, "utf-8")
    print(json.dumps({"installation": "faite", "ancienne_base": suffixe}))


def attendus(entites):
    """Chemin relatif -> empreintes admises, d'après la base. Un export refait garde ses anciennes."""
    fichiers = {}

    def noter(reference, sha):
        prefixe, espace, production, nom = reference["key"].split("/")
        fichiers.setdefault(f"{espace}/{production}/{DOSSIERS[prefixe]}/{nom}", set()).add(sha)

    for sorte, entite in entites:
        if sorte == "MediaAsset":
            noter(entite["object_ref"], entite["provenance"]["sha256"])
        elif sorte == "Rendition" and entite["kind"] == "transcript":
            noter(entite["object_ref"], entite["sha256"])
        elif sorte == "Task" and entite["kind"] == "render" and entite["state"] == "succeeded":
            for reference in entite.get("output_refs") or []:
                noter(reference, reference["sha256"])
    return fichiers


def verifier(donnees):
    racine = donnees / "racine"
    bilan = {"controle": "atelier-video", "integrite": [], "productions": 0, "versions": 0,
             "fichiers": 0, "manquants": [], "modifies": [], "exports_a_refaire": []}
    try:
        connexion = ouvrir(racine / BASE, "mode=ro")
        bilan["integrite"] = integrite(connexion)
        entites = [(s, json.loads(d)) for s, d in connexion.execute("select kind, donnees from entites")]
        connexion.close()
        bilan["productions"] = sum(s == "Production" for s, _ in entites)
        bilan["versions"] = sum(s == "EditVersion" for s, _ in entites)
        fichiers = attendus(entites)
        liste = donnees / COPIE / VOIX
        if liste.is_file():
            manifeste = json.loads(liste.read_text("utf-8"))
            bilan["date_de_la_copie"] = manifeste["date"]
            for chemin, sha in manifeste["fichiers"].items():
                fichiers[chemin] = {sha}
        bilan["fichiers"] = len(fichiers)
        for chemin, admises in sorted(fichiers.items()):
            fichier = racine / chemin
            if not fichier.is_file():
                bilan["manquants"].append(chemin)
            elif empreinte(fichier) not in admises:
                bilan["modifies"].append(chemin)
    except (sqlite3.Error, ValueError, KeyError, OSError) as erreur:
        bilan["erreur"] = f"{type(erreur).__name__}: {erreur}"
    # Un export se refait depuis le montage et les originaux : il est signalé sans faire échouer.
    for cle in ("manquants", "modifies"):
        bilan["exports_a_refaire"] += [c for c in bilan[cle] if "/rendus/" in c]
        bilan[cle] = [c for c in bilan[cle] if "/rendus/" not in c]
    bon = (bilan["integrite"] == ["ok"] and "erreur" not in bilan and bilan["productions"] > 0
           and not bilan["manquants"] and not bilan["modifies"])
    bilan["resultat"] = "PASS" if bon else "FAIL"
    print(json.dumps(bilan, ensure_ascii=False), flush=True)
    return 0 if bon else 1


if __name__ == "__main__":
    if len(sys.argv) != 3 or sys.argv[1] not in ("copier", "installer", "verifier"):
        raise SystemExit(__doc__)
    sys.exit({"copier": copier, "installer": installer, "verifier": verifier}[sys.argv[1]](Path(sys.argv[2])) or 0)
