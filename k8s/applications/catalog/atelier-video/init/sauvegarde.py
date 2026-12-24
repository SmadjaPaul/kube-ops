"""PLT-1088 : copie cohérente de la base de l'atelier, installation et contrôle après restauration.

``copier``    : hook Velero avant la sauvegarde. Kopia lit les fichiers un par un : la base vivante
                (mode WAL) peut être lue à des instants différents de son journal. La copie passe par
                l'API de sauvegarde en ligne de SQLite et reste immobile pendant que Kopia la lit.
``installer`` : sur un volume restauré, met la copie à la place de la base. La copie est préparée et
                contrôlée à côté avant tout geste sur l'ancienne base, qui est gardée sous un autre
                nom, jamais supprimée. L'atelier doit être arrêté.
``verifier``  : contrôle la base installée, les empreintes des fichiers et l'âge de la copie. Avec un nom
                d'essai, refuse un volume déjà contrôlé par un autre essai.

Usage : sauvegarde.py copier|installer <dossier des données>
        sauvegarde.py verifier <dossier des données> <âge maximal de la copie, en heures> [<essai attendu>]
"""

import hashlib
import json
import os
import sqlite3
import sys
import threading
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


def synchroniser(dossier):
    """Rend durables les créations et les renommages faits dans ``dossier``."""
    descripteur = os.open(dossier, os.O_RDONLY)
    try:
        os.fsync(descripteur)
    finally:
        os.close(descripteur)


def publier(provisoire, chemin):
    """Écrit sur le disque puis remplace d'un coup."""
    with open(provisoire, "rb") as flux:
        os.fsync(flux.fileno())
    os.replace(provisoire, chemin)
    synchroniser(chemin.parent)


def garde(secondes):
    """Arrête le processus au-delà du délai, même bloqué dans SQLite (un signal n'arrête pas le PID 1)."""
    def abandonner():
        os.write(2, f"copie abandonnée après {secondes:g} s : base verrouillée ou disque trop lent\n".encode())
        os._exit(1)

    minuteur = threading.Timer(secondes, abandonner)
    minuteur.daemon = True
    minuteur.start()
    return minuteur


def cloner(source, cible):
    """Copie SQLite cohérente de ``source`` dans un fichier autonome (sans journal WAL)."""
    provisoire = cible.with_name(cible.name + ".partiel")
    provisoire.unlink(missing_ok=True)
    os.close(os.open(provisoire, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600))
    try:
        origine, copie = ouvrir(source, "mode=rw"), sqlite3.connect(provisoire)
        # SQLite réessaie sans fin une base verrouillée : borne, sous le `timeout: 5m` du hook.
        minuteur = garde(float(os.environ.get("ATELIER_DELAI_COPIE_S", "240")))
        try:
            origine.backup(copie)
            copie.execute("pragma journal_mode=delete")
            if integrite(copie) != ["ok"]:
                raise SystemExit("copie refusée : contrôle d'intégrité en échec")
        finally:
            minuteur.cancel()
            copie.close()
            origine.close()
        publier(provisoire, cible)
    finally:
        provisoire.unlink(missing_ok=True)  # disque plein : ne pas garder un morceau


def productions(base):
    """Nombre de productions : 0 si la base est absente, None si elle est illisible."""
    if not base.is_file():
        return 0
    try:
        connexion = ouvrir(base, "mode=ro")
        try:
            return connexion.execute("select count(*) from entites where kind = 'Production'").fetchone()[0]
        finally:
            connexion.close()
    except sqlite3.Error:
        return None


def copier(donnees):
    dossier = donnees / COPIE
    dossier.mkdir(mode=0o700, exist_ok=True)
    # Ne décrit que l'îlot d'essai : jamais dans une sauvegarde.
    (dossier / "essai-verifie").unlink(missing_ok=True)
    nouvelle = dossier / (BASE + ".nouvelle")
    try:
        cloner(donnees / "racine" / BASE, nouvelle)
        # Une base recréée vide ne doit jamais effacer la dernière bonne copie : le hook échoue.
        # Une copie précédente illisible compte comme bonne : dans le doute, elle reste.
        # Toutes les productions supprimées exprès : le hook échoue aussi, jusqu'à la suivante
        # (docs/operations/atelier-video-restauration.md).
        if not productions(nouvelle) and productions(dossier / BASE) != 0:
            raise SystemExit("copie refusée : la base n'a aucune production, la copie précédente reste")
        publier(nouvelle, dossier / BASE)
        # Retirés seulement après une copie réussie : après un échec, la copie installée reste installée.
        for marque in ("installee", "installee-base"):
            (dossier / marque).unlink(missing_ok=True)
    finally:
        nouvelle.unlink(missing_ok=True)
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
        racine = donnees / "racine"
        if not base.exists() and not (donnees / COPIE).exists() and not list(racine.glob("ws_*")):
            print(json.dumps({"installation": "volume neuf, rien à installer"}))
            return
        raise SystemExit("aucune copie dans ce volume : rien n'est changé")
    # Déjà faite si la même copie a été posée sur CE volume : la base est encore le fichier posé (lien dur
    # `installee-base`, insensible à une lecture, un chmod ou un chown), ou la copie a gardé sa date
    # d'inode (ctime). Kopia restaure fichier par fichier, sans liens durs et avec une ctime neuve : la
    # copie est alors installée. Une restauration par blocs (Longhorn) garde les deux, comme le reste.
    marque, temoin = donnees / COPIE / "installee", donnees / COPIE / "installee-base"
    somme, date = empreinte(copie), str(copie.stat().st_ctime_ns)
    note = marque.read_text("utf-8").split() if marque.is_file() else []
    if base.is_file() and note[:1] == [somme] and (
            note[1:] == [date] or (temoin.is_file() and os.path.samefile(base, temoin))):
        print(json.dumps({"installation": "déjà faite"}))
        return
    # D'abord préparer et contrôler à côté : un disque plein laisse la base en place.
    base.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    nouvelle = base.with_name(BASE + ".nouvelle")
    cloner(copie, nouvelle)
    ancienne = base.with_name(f"{BASE}.avant-restauration-{time.time_ns()}")
    # Un lien, pas un renommage : la base ne disparaît à aucun instant.
    if base.exists():
        os.link(base, ancienne)
    # Le journal suit l'ancienne base et ne doit jamais s'appliquer à la copie. Coupé ici, la base
    # reste sans son journal : relancer `installer` avant de rendre la main à l'atelier.
    for suffixe in ("-wal", "-shm"):
        journal = base.with_name(BASE + suffixe)
        if journal.exists():
            os.rename(journal, ancienne.with_name(ancienne.name + suffixe))
    # Ordre durable : journaux écartés, puis base remplacée, puis seulement le marqueur.
    synchroniser(donnees)
    synchroniser(base.parent)
    os.replace(nouvelle, base)
    synchroniser(base.parent)
    temoin.unlink(missing_ok=True)
    os.link(base, temoin)
    provisoire = marque.with_name(marque.name + ".partiel")
    provisoire.write_text(f"{somme} {date}", "utf-8")
    publier(provisoire, marque)
    print(json.dumps({"installation": "faite", "ancienne_base": ancienne.name}))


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


def verifier(donnees, age_max_heures, essai_attendu=None):
    racine = donnees / "racine"
    bilan = {"controle": "atelier-video", "integrite": [], "productions": 0, "versions": 0,
             "fichiers": 0, "manquants": [], "modifies": [], "exports_a_refaire": [],
             "age_de_la_copie_h": None,
             # Labels posés par Velero sur le pod restauré (API descendante).
             "essai": os.environ.get("ATELIER_ESSAI"), "sauvegarde": os.environ.get("ATELIER_SAUVEGARDE")}
    if essai_attendu:
        marque = donnees / COPIE / "essai-verifie"
        ancien = marque.read_text("utf-8") if marque.is_file() else essai_attendu
        if bilan["essai"] != essai_attendu or not bilan["sauvegarde"]:
            bilan["erreur_essai"] = f"essai ou sauvegarde inattendus (essai attendu : {essai_attendu})"
        elif ancien != essai_attendu:
            bilan["erreur_essai"] = f"volume déjà contrôlé par l'essai {ancien} : vider l'îlot puis rejouer"
        elif marque.parent.is_dir():
            marque.write_text(essai_attendu, "utf-8")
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
            bilan["age_de_la_copie_h"] = round((time.time() - manifeste["date"]) / 3600, 1)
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
    age = bilan["age_de_la_copie_h"]
    bilan["copie_perimee"] = age is None or age > age_max_heures
    bon = (bilan["integrite"] == ["ok"] and "erreur" not in bilan and bilan["productions"] > 0
           and not bilan["copie_perimee"] and "erreur_essai" not in bilan
           and not bilan["manquants"] and not bilan["modifies"])
    bilan["resultat"] = "PASS" if bon else "FAIL"
    print(json.dumps(bilan, ensure_ascii=False), flush=True)
    return 0 if bon else 1


if __name__ == "__main__":
    geste, arguments = (sys.argv[1:2] or [""])[0], sys.argv[2:]
    if geste == "verifier" and len(arguments) in (2, 3):
        sys.exit(verifier(Path(arguments[0]), float(arguments[1]), *arguments[2:]))
    if geste not in ("copier", "installer") or len(arguments) != 1:
        raise SystemExit(__doc__)
    {"copier": copier, "installer": installer}[geste](Path(arguments[0]))
